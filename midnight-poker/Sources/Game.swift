import SwiftUI
import AppKit
import SpriteKit

struct Archive: Codable {
    var options = Options()
    var table: Table?
    var stats = Stats()
    var quickReference: Bool? // nil in earlier saves means enabled
    var venueID: String?
    var ambientMotion: Bool?
    // Older saves omit these settings. Never persist an in-progress timer.
    var autoNextHand: Bool?
    var nextHandDelay: Int?
    var lastSettlement: TableSettlement?
}
enum Panel {
    case rules, history, pause, confirm, replace, topUp, venues
    case settlement, settleAndReplace, lastSettlement
}

@MainActor final class Game: ObservableObject {
    @Published private(set) var save = Archive()
    @Published var lobby = true
    @Published var panel: Panel?
    @Published var amount = 0
    @Published var warning = ""
    @Published var rushing = false
    @Published var dealID = 0
    @Published var flight: Flight?
    @Published private(set) var cheers = [Int:String]()
    var venue: Venue { save.venueID.flatMap(Venue.init(rawValue:)) ?? .casino }
    var ambient: Bool { save.ambientMotion ?? true }
    func choose(_ newVenue: Venue) {
        guard panel == .venues else { return }
        if newVenue != venue {
            save.venueID = newVenue.rawValue
            persist()
        }
        close()
    }
    func setAmbient(_ enabled: Bool) {
        guard enabled != ambient else { return }
        save.ambientMotion = enabled
        persist()
    }
    var referenceVisible: Bool { save.quickReference ?? true }
    func toggleReference() {
        guard !lobby, panel == nil else { return }
        save.quickReference = !referenceVisible
        persist()
    }
    static let nextHandDelays = [2, 3, 5, 10]
    var autoNextHand: Bool { save.autoNextHand ?? false }
    var nextHandDelay: Int {
        guard let delay = save.nextHandDelay, Self.nextHandDelays.contains(delay) else { return 5 }
        return delay
    }
    @Published private(set) var countdown: Int?
    private var foreground = true

    func setAutoNextHand(_ enabled: Bool) {
        guard enabled != autoNextHand else { return }
        save.autoNextHand = enabled
        persist()
        if table?.finished == true { schedule() }
    }

    func setNextHandDelay(_ seconds: Int) {
        guard Self.nextHandDelays.contains(seconds), seconds != nextHandDelay else { return }
        save.nextHandDelay = seconds
        persist()
        if table?.finished == true { schedule() }
    }

    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        guard !lobby, panel == nil else { return }
        if active {
            schedule()
        } else if autoNextHand, let t = table, t.finished, !t.over {
            cancelTimer()
        } else {
            open(.pause)
        }
    }

    var table: Table? { save.table }
    var settings: Options { save.options }
    var proposed = Options()
    let file: URL?
    private var timer: Task<Void,Never>?
    private var readable = true
    private var locked = false
    var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var ourTurn: Bool { !lobby && panel == nil && table?.actor == 0 }
    init(file: URL?) {
        self.file = file
        guard let file, FileManager.default.fileExists(atPath:file.path) else { return }
        do {
            var archive = try JSONDecoder().decode(Archive.self,from:Data(contentsOf:file))
            archive.table?.migrateLegacyFunding()
            guard archive.options.valid, archive.table.map({ t in
                t.config.valid && t.players.count == t.config.count && t.won.count == t.players.count &&
                t.players.allSatisfy { (0...8).contains($0.id) } && t.actor.map(t.players.indices.contains) != false &&
                (t.config.mode == .tournament || t.players.allSatisfy { $0.funding != nil })
            }) != false else { throw CocoaError(.fileReadCorruptFile) }
            save = archive
        } catch { readable = false; warning = "原存档读取失败，已保留原文件，本次仅在内存中游玩。" }
    }
    func persist() { _ = writeArchive(save) }
    private func writeArchive(_ snapshot: Archive) -> Bool {
        guard let file else { return true }
        guard readable else { return false }
        do {
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONEncoder().encode(snapshot).write(to:file,options:.atomic)
            warning = ""
            return true
        } catch {
            warning = "未能保存进度，请检查磁盘空间和目录权限。"
            return false
        }
    }
    func toggle(_ key: WritableKeyPath<Options,Bool>) {
        save.options[keyPath:key].toggle(); save.table?.config[keyPath:key] = settings[keyPath:key]; persist()
    }
    func create(_ options: Options) {
        guard options.valid else { return }
        proposed = options
        if let t = table, t.config.mode != .tournament { open(.settleAndReplace) }
        else if let t = table, !t.finished { open(.replace) }
        else { begin() }
    }
    func begin() {
        save.options = proposed; save.table = Table(proposed); persist(); resume(newHand:true)
    }
    func resume(newHand: Bool = false) {
        guard table != nil else { return }
        lobby = false; panel = nil; rushing = false; flight = nil
        cheers = [:]
        if newHand { dealID += 1; sound("Tink") }
        prepare(); schedule(dealing:newHand)
    }
    func home() { cancelTimer(); panel = nil; lobby = true; rushing = false; flight = nil; persist() }
    func open(_ item: Panel) { cancelTimer(); panel = item }
    func close() { panel = nil; schedule() }
    func next() {
        guard foreground, !lobby, panel == nil, let t = table, t.finished, !t.over else { return }
        save.table?.start(); persist(); resume(newHand:true)
    }
    func refill() {
        guard !lobby, panel == .topUp else { return }
        var updated = save
        guard let loan = updated.table?.topUp(0), loan > 0, writeArchive(updated) else { return }
        save = updated
        close()
    }

    func finishTable() {
        let replacing = panel == .settleAndReplace && lobby && proposed.valid
        guard let t = table, let report = t.settlement,
              replacing || (panel == .settlement && !lobby && t.finished) else { return }
        cancelTimer()
        var updated = save
        // Close the table once. Stats.net already contains every settled hand.
        updated.lastSettlement = report
        updated.table = replacing ? Table(proposed) : nil
        if replacing { updated.options = proposed }
        guard writeArchive(updated) else { return }
        save = updated
        if replacing {
            resume(newHand:true)
        } else {
            lobby = true; panel = .lastSettlement; rushing = false
            flight = nil; cheers = [:]
        }
    }
    func skip() { if table?.players[0].folded == true { rushing = true; schedule() } }
    func prepare() {
        guard let t = table, t.actor == 0 else { return }
        amount = min(t.minRaise,t.maxBet(0))
    }
    private var soundEnabled: Bool { file != nil && settings.audio && !rushing }
    func sound(_ name: String) {
        if soundEnabled { NSSound(named:NSSound.Name(name))?.play() }
    }
    func chipSound() {
        guard soundEnabled, foreground, panel == nil, !lobby else { return }
        Self.chipClack?.play()
    }

    // A dry impact followed by the much quieter tick of the bounce. Mono PCM, 110 ms.
    static let chipClack: NSSound? = {
        let rate = 24000, frames = 2640
        var wave = Data()
        func tag(_ s: String) { wave.append(contentsOf:s.utf8) }
        func word(_ n: Int) { wave.append(UInt8(truncatingIfNeeded:n)); wave.append(UInt8(truncatingIfNeeded:n >> 8)) }
        func dword(_ n: Int) { word(n); word(n >> 16) }
        tag("RIFF"); dword(36 + frames*2); tag("WAVEfmt "); dword(16)
        word(1); word(1); dword(rate); dword(rate*2); word(2); word(16)
        tag("data"); dword(frames*2)
        var seed: UInt32 = 83
        for frame in 0..<frames {
            seed = seed &* 1664525 &+ 1013904223
            let noise = Double(seed)/Double(UInt32.max) * 2 - 1
            let tick = frame >= 1296
            let t = Double(tick ? frame-1296 : frame)/Double(rate)
            let snap = noise * exp(-600*t) * 0.32
            let ring = (sin(15900*t) * 0.36 + sin(25800*t) * 0.21) * exp(-138*t)
            word(Int((snap + ring) * (tick ? 5100 : 15200)))
        }
        return NSSound(data:wave)
    }()
    func act(_ m: Move, confirmed: Bool = false) {
        guard let t = table, !locked, t.actor == 0, !lobby, (panel == nil || (confirmed && panel == .confirm)) else { return }
        if !confirmed {
            switch m {
            case .call where t.due(0) == t.players[0].stack: open(.confirm); return
            case .raiseTo(let n) where n == t.maxBet(0): open(.confirm); return
            default: break
            }
        }
        panel = nil; locked = true; step(m); locked = false
    }
    func allIn(_ yes: Bool = false) {
        guard let t = table else { return }
        if t.mayRaise(0) { act(.raiseTo(t.maxBet(0)),confirmed:yes) }
        else if t.due(0) == t.players[0].stack { act(.call,confirmed:yes) }
    }
    func step(_ m: Move?) {
        guard var t = table, !t.finished else { return }
        let before = t.pot, previous = t.actor
        if let m { guard t.move(m) else { return } } else { t.advance() }
        if t.finished {
            cheers = t.encouragements()
            save.stats.record(t); sound(t.won[0] > 0 ? "Glass" : "Pop")
        } else if t.pot > before { sound("Pop") } else if m == nil { sound("Tink") }
        if !rushing && !reduce {
            if t.finished { flight = Flight(seats:t.won.indices.filter { t.won[$0]>0 },win:true) }
            else if t.pot > before, let previous { flight = Flight(seats:[previous],win:false) }
        }
        save.table = t; persist(); prepare(); schedule()
    }
    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        if countdown != nil { countdown = nil }
    }

    // Bot actions and the post-hand timer are mutually exclusive. All ways out
    // of a result screen cancel the same task, including manually dealing early.
    private func countDownToNextHand(_ handNumber: Int) {
        let seconds = nextHandDelay
        let start = ContinuousClock.now
        countdown = seconds
        timer = Task { [weak self] in
            for tick in 1...seconds {
                do {
                    try await Task.sleep(until: start + .seconds(tick), clock: .continuous)
                } catch { return }
                guard !Task.isCancelled, let self, self.foreground, !self.lobby,
                      self.panel == nil, self.autoNextHand, let current = self.table,
                      current.number == handNumber, current.finished, !current.over else { return }
                if tick == seconds {
                    self.next()
                } else {
                    self.countdown = seconds - tick
                }
            }
        }
    }

    func schedule(dealing: Bool = false) {
        cancelTimer()
        guard foreground, !lobby, panel == nil, let t = table else { return }
        if t.finished {
            if autoNextHand && !t.over { countDownToNextHand(t.number) }
            return
        }
        guard t.actor != 0 else { return }
        let wait = rushing ? 12 : settings.fast ? 125 : (dealing ? 1050 : t.actor == nil ? 850 : Int.random(in:580...940))
        timer = Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(wait))
            guard !Task.isCancelled, let self, self.panel == nil, !self.lobby else { return }
            let m = t.actor == nil ? nil : Opponent(t,self.save.stats).decide()
            self.step(m)
        }
    }
    func key(_ k: String) -> Bool {
        if k == "\u{1b}" { if panel != nil { close() } else if !lobby { open(.pause) }; return true }
        if k == "h" { if panel == .rules { close() } else if panel == nil { open(.rules) }; return true }
        if k == "s", panel == nil || panel == .venues {
            if panel == .venues { close() } else { open(.venues) }
            return true
        }
        guard !lobby, panel == nil, let t = table else { return false }
        if k == "p" { toggleReference(); return true }
        if k == " " && t.finished { if t.over { home() } else { next() }; return true }
        guard ourTurn else { return false }
        switch k {
        case "f": act(.fold)
        case "c": act(.call)
        case "r" where t.mayRaise(0): act(.raiseTo(amount))
        case "a": allIn()
        default: return false
        }
        return true
    }
}

struct Flight: Identifiable { let id = UUID(); let seats: [Int]; let win: Bool }

@MainActor final class ChipScene: SKScene {
    override func didMove(to view: SKView) { view.allowsTransparency = true; backgroundColor = .clear }
    func fly(_ flight: Flight, points: [CGPoint], pot: CGPoint) {
        for index in flight.seats where points.indices.contains(index) {
            for j in 0..<5 {
                let chip = SKShapeNode(ellipseOf:CGSize(width:21,height:14))
                chip.fillColor = j%2 == 0 ? .systemRed : .systemTeal; chip.strokeColor = .white; chip.lineWidth = 1.4
                let ring = SKShapeNode(ellipseOf:CGSize(width:13,height:8)); ring.lineWidth = 1; chip.addChild(ring)
                let p = points[index], start = flight.win ? pot : p, end = flight.win ? p : pot
                chip.position = CGPoint(x:start.x,y:size.height-start.y); chip.alpha = 0; addChild(chip)
                let to = CGPoint(x:end.x+CGFloat(j*3)-6,y:size.height-end.y+CGFloat(j*2))
                let slide = SKAction.move(to:to,duration:0.29); slide.timingMode = .easeOut
                chip.run(.sequence([.wait(forDuration:Double(j)*0.038),.fadeIn(withDuration:0.04),slide,.fadeOut(withDuration:0.07),.removeFromParent()]))
            }
        }
    }
}
