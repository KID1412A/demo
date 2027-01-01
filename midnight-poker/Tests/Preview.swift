import AppKit
import SwiftUI

@main struct Preview {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named:.darkAqua)
        let folder = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        func draw(_ name:String, _ game:Game, _ w:Int = 1160, _ h:Int = 768) throws {
            let view = NSHostingView(rootView:Club(game:game))
            view.frame = NSRect(x:0,y:0,width:w,height:h)
            let window = NSWindow(contentRect:view.frame,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false; window.contentView = view
            window.displayIfNeeded();view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until:Date(timeIntervalSinceNow:name == "showdown" ? 1.55 : 0.08))
            if name == "life-manual" || name == "life-auto" {
                if name == "life-manual" { game.refill() } else { game.next() }
                RunLoop.main.run(until:Date(timeIntervalSinceNow:0.20))
                let mid = view.bitmapImageRepForCachingDisplay(in:view.bounds)!
                view.cacheDisplay(in:view.bounds,to:mid)
                try mid.representation(using:.png,properties:[:])!.write(to:folder.appending(path:name+"-flight.png"))
                RunLoop.main.run(until:Date(timeIntervalSinceNow:0.40))
            }
            let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
            view.cacheDisplay(in:view.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appending(path:name+".png"))
            window.close()
        }
        let g = Game(file:nil)
        precondition(g.venue == .casino && g.ambient)
        try draw("home",g)
        precondition(g.key("s") && g.panel == .venues)
        try draw("venues",g,980,695)
        g.choose(.forest)
        precondition(g.lobby && g.venue == .forest && g.panel == nil)
        try draw("forest-lobby",g)
        precondition(g.key("s") && g.key("\u{1b}") && g.venue == .forest)
        precondition(Set(Venue.allCases.map(\.rawValue)).count == 6)
        for place in Venue.allCases {
            func frame(_ time:Double) -> Data {
                let art = VenueArt.Details(venue:place,time:time).frame(width:420,height:196)
                // Fix size, format, backing colour and stride for byte comparisons.
                let width = 420, height = 196, stride = 420 * 4
                let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                    bytesPerRow:stride,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                    bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.setFillColor(CGColor(gray:0,alpha:1))
                context.fill(CGRect(x:0,y:0,width:width,height:height))
                ImageRenderer(content:art).render { _, draw in draw(context) }
                context.flush()
                return Data(bytes:context.data!,count:height*stride)
            }
            let still = frame(0)
            let later = frame(1.75)
            let drift = (0..<3).map { _ in zip(still,frame(0)).filter { $0.0 != $0.1 }.count }.max()!
            let change = zip(still,later).filter { $0.0 != $0.1 }.count
            precondition(drift == 0,"\(place.rawValue) static frame changed: \(drift) bytes")
            precondition(change > 100,"\(place.rawValue) motion missing: \(change) bytes")
            print("\(place.rawValue) static delta=\(drift), moving delta=\(change)")
        }
        print("PASS: six distinct scene IDs, picker, static and moving frames")
        for n in 2...9 {
            let seats = Felt.positions(n)
            precondition(seats.count == n)
            checkBlindLayout(seats)
            var bubbles: [CGRect] = []
            for (index, seat) in seats.enumerated() {
                let center = CheerBubble(message:"", index:index, seat:seat, reduced:true).anchor
                let rect = CGRect(x:center.x-74, y:center.y-23, width:148, height:46)
                precondition(!bubbles.contains { $0.intersects(rect) })
                bubbles.append(rect)
            }
            g.proposed = Options(seats:n,stack:n == 9 ? 10_000_000 : 10000,fast:true)
            g.begin(); g.open(.pause)
            while g.table!.board.count < 3 || g.table!.actor != 0 {
                if g.table!.actor == nil { g.step(nil) } else { g.step(.call) }
            }
            g.close()
            if [2,6,9].contains(n) { try draw("table\(n)",g,n == 9 ? 980 : 1160,n == 9 ? 695 : 768) }
            precondition(g.ourTurn && g.referenceVisible && g.cheers.isEmpty)
            if n == 9 {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let before = try encoder.encode(g.table!)
                let stake = g.amount
                for place in Venue.allCases {
                    precondition(g.key("s") && g.panel == .venues && !g.ourTurn)
                    precondition(!g.key("f"))
                    g.choose(place)
                    let after = try encoder.encode(g.table!)
                    precondition(g.ourTurn && g.venue == place && before == after && stake == g.amount)
                    try draw(place.rawValue,g,980,695)
                }
                precondition(g.key("s"))
                try draw("venues-live",g)
                g.close()
            }
            let prior = g.table!.pot
            precondition(g.key("p") && !g.referenceVisible && g.ourTurn)
            if n == 9 { try draw("collapsed",g,980,695) }
            precondition(g.key("p") && g.referenceVisible && g.table!.pot == prior && g.ourTurn)
            _ = g.key("h"); precondition(g.panel == .rules && !g.ourTurn)
            if n == 9 { try draw("guide",g,980,695) }
            _ = g.key("h"); _ = g.key("a"); precondition(g.panel == .confirm)
            _ = g.key("\u{1b}"); precondition(g.ourTurn); g.allIn(); g.allIn(true); g.open(.pause)
            while !g.table!.finished { g.step(g.table!.actor == nil ? nil : .call) }
            precondition(g.save.stats.hands == n-1 && g.table!.showdown)
            precondition(g.cheers.count == n)
            if n == 9 {
                g.close(); try draw("showdown",g,980,695)
                g.setAutoNextHand(true)
                try draw("auto-next",g,980,695)
                g.open(.pause)
                try draw("auto-settings",g,980,695)
                g.setNextHandDelay(10); g.close()
                precondition(g.countdown == 10)
                g.setAutoNextHand(false)
                g.open(.history);try draw("history",g); g.close()
                g.next()
                precondition(g.cheers.isEmpty && g.table?.number == 2)
                g.open(.pause)
            }
        }
        let file = folder.appending(path:"isolated-\(UUID().uuidString).json")
        let first = Game(file:file)
        first.create(Options(mode:.duel,stack:7500,blind:25,audio:false,fast:true))
        precondition(first.referenceVisible)
        first.act(.call); first.open(.pause)
        // No key in this archive: this also exercises pre-reference save decoding.
        let legacy = try JSONSerialization.jsonObject(with: Data(contentsOf:file)) as! [String:Any]
        let oldSave = Game(file:file)
        precondition(legacy["quickReference"] == nil && oldSave.referenceVisible)
        precondition(legacy["venueID"] == nil && oldSave.venue == .casino && oldSave.ambient)
        first.close()
        precondition(first.key("s"))
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.28))
        precondition(first.table?.actor == 1 && first.table?.pot == 100)
        first.setAmbient(false)
        first.choose(.yacht)
        first.open(.pause)
        let chosen = Game(file:file)
        precondition(chosen.venue == .yacht && !chosen.ambient)
        precondition(chosen.table?.actor == 1 && chosen.table?.pot == 100)
        first.close()
        precondition(first.key("p") && !first.referenceVisible)
        first.open(.pause)
        let restored = Game(file:file)
        precondition(!restored.referenceVisible && restored.table?.deck == first.table?.deck && restored.table?.pot == 100)
        precondition(restored.settings.stack == 7500 && restored.table?.actor == 1)
        restored.resume()
        precondition(restored.venue == .yacht && !restored.ambient)
        restored.open(.venues); restored.setAmbient(true); restored.choose(.desert)
        precondition(restored.venue == .desert && restored.ambient)
        restored.toggle(\.hints); restored.open(.rules)
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.3))
        precondition(restored.table?.actor == 1 && !restored.settings.hints)
        restored.close()
        RunLoop.main.run(until:Date(timeIntervalSinceNow:1.5))
        precondition(restored.table!.log.events.count > first.table!.log.events.count)
        restored.home()
        let finalState = Game(file:file)
        precondition(finalState.venue == .desert && finalState.ambient)
        print("PASS: scenes, legacy save, preferences and unchanged table while switching")
        print("PASS: all player counts, help, cancellation, all-in, settlement, history, disk restore, bot pause/resume")
        try checkBlindRotation(draw)
        try verifyLifeChips(folder,draw:draw)
        try verifyAccounting(folder,draw:draw)
        try verifyPreferences(folder)
        verifyInterruptions()
        verifyCountdowns()
    }
    @MainActor static func settledGame(_ seconds: Int) -> Game {
        let game = Game(file:nil)
        game.create(Options(mode:.duel,audio:false))
        game.setNextHandDelay(seconds)
        game.setAutoNextHand(true)
        precondition(game.ourTurn && game.countdown == nil)
        game.act(.fold)
        precondition(game.table?.finished == true && game.countdown == seconds)
        return game
    }

    @MainActor static func verifyCountdowns() {
        // Observe all four real deadlines in parallel. Stop each new hand before a bot acts.
        let delays = Game.nextHandDelays
        precondition(delays == [2,3,5,10])
        let games = delays.map { settledGame($0) }
        let start = ContinuousClock.now
        for tick in 1...10 {
            let until = start + .milliseconds(1000 * tick + 180)
            while ContinuousClock.now < until { RunLoop.main.run(until: Date(timeIntervalSinceNow:0.02)) }
            for (seconds, game) in zip(delays,games) {
                if seconds > tick {
                    precondition(game.countdown == seconds - tick && game.table?.number == 1)
                } else {
                    precondition(game.countdown == nil && game.table?.number == 2)
                    precondition(game.save.stats.hands == 1 && game.dealID == 2)
                    if seconds == tick { game.open(.pause) }
                }
            }
        }
        print("PASS: 2/3/5/10 s countdown ticks, exactly one deal and one recorded hand")
    }

    @MainActor static func verifyInterruptions() {
        let off = settledGame(2), early = settledGame(2), inactive = settledGame(2)
        let waiting = settledGame(2), home = settledGame(2)
        let panels: [Panel] = [.rules,.history,.venues,.pause,.topUp]
        let paused = panels.map { _ in settledGame(2) }
        off.setAutoNextHand(false)
        home.home()
        waiting.next()
        waiting.step(.call)
        precondition(waiting.ourTurn && !waiting.table!.finished)
        RunLoop.main.run(until:Date(timeIntervalSinceNow:1.1))
        for (game,panel) in zip(paused,panels) { game.open(panel); precondition(game.countdown == nil) }
        inactive.setForeground(false)
        precondition(inactive.countdown == nil)
        precondition(early.key(" ") && early.table?.number == 2)
        early.next()
        precondition(early.table?.number == 2 && early.countdown == nil)
        early.step(.fold) // settle the second hand before the original deadline
        precondition(early.countdown == 2)
        RunLoop.main.run(until:Date(timeIntervalSinceNow:1.2))
        precondition(early.table?.number == 2 && early.countdown == 1 && early.save.stats.hands == 2)
        early.home()
        precondition(off.countdown == nil && off.table?.number == 1)
        precondition(home.lobby && home.countdown == nil && home.table?.number == 1)
        precondition(waiting.ourTurn && waiting.table?.number == 2 && waiting.countdown == nil)
        precondition(inactive.table?.number == 1 && inactive.countdown == nil)
        inactive.setForeground(true)
        precondition(inactive.countdown == 2)
        inactive.home()
        for (game,panel) in zip(paused,panels) {
            precondition(game.table?.number == 1 && game.panel == panel)
            if panel == .venues { game.choose(.ocean) } else { game.close() }
            precondition(game.countdown == 2 && game.table?.number == 1)
            game.home()
        }
        print("PASS: off, manual next, stale deadline, no player action, background, panels, home")
    }

    @MainActor static func verifyPreferences(_ folder:URL) throws {
        let file = folder.appending(path:"preferences-\(UUID().uuidString).json")
        let game = Game(file:file)
        game.create(Options(mode:.duel,audio:false))
        game.act(.fold)
        let legacy = Game(file:file)
        precondition(!legacy.autoNextHand && legacy.nextHandDelay == 5 && legacy.countdown == nil)
        game.setAutoNextHand(true)
        precondition(game.countdown == 5)
        game.open(.pause)
        game.setNextHandDelay(10)
        game.setNextHandDelay(0)
        precondition(game.nextHandDelay == 10 && game.countdown == nil)
        game.home()
        let restored = Game(file:file)
        precondition(restored.autoNextHand && restored.nextHandDelay == 10 && restored.countdown == nil)
        restored.resume()
        precondition(restored.countdown == 10)
        restored.setAutoNextHand(false)
        precondition(!Game(file:file).autoNextHand && restored.countdown == nil)
        var archive = restored.save
        archive.nextHandDelay = -5
        archive.autoNextHand = true
        var t = Table(Options(mode:.tournament,seats:2,stack:100,blind:50,audio:false))
        precondition(t.move(.call))
        t.players[0].hole = [0,13].map(Card.init)
        t.players[1].hole = [12,25].map(Card.init)
        t.board = [1,19,34,49,11].map(Card.init)
        let used = Set(t.board + t.players.flatMap(\.hole))
        precondition(used.count == 9)
        t.deck = Card.deck.filter { !used.contains($0) }
        t.advance()
        precondition(t.over && t.players[0].stack == 0)
        archive.options = t.config; archive.table = t
        try JSONEncoder().encode(archive).write(to:file,options:.atomic)
        let ended = Game(file:file)
        ended.resume()
        precondition(ended.autoNextHand && ended.nextHandDelay == 5 && ended.countdown == nil)
        ended.next()
        precondition(ended.table?.over == true && ended.table?.number == 1)
        print("PASS: defaults, persistence, legacy saves, invalid delay, tournament stop")
    }
    @MainActor static func verifyAccounting(_ dir:URL, draw:(String,Game,Int,Int) throws -> Void) throws {
        let file = dir.appending(path:"loans-\(UUID().uuidString).json")
        let started = Game(file:file)
        started.create(Options(mode:.duel,stack:10000,blind:50,audio:false))
        started.act(.fold)
        started.setAutoNextHand(true)
        started.open(.topUp)
        precondition(started.countdown == nil)
        try draw("borrow",started,980,695)
        started.refill()
        precondition(started.table?.balance(0)?.funding == Funding(opening:10000,borrowed:50))
        precondition(started.save.stats.net == -50 && started.countdown == 5)
        started.home()
        let resumed = Game(file:file)
        resumed.resume()
        precondition(resumed.table?.balance(0)?.net == -50)
        resumed.open(.settlement)
        precondition(resumed.countdown == nil)
        resumed.close()
        precondition(resumed.countdown == 5 && resumed.table != nil)
        resumed.open(.settlement)
        resumed.finishTable()
        resumed.finishTable()
        precondition(resumed.table == nil && resumed.lobby && resumed.panel == .lastSettlement)
        precondition(resumed.save.lastSettlement?.totalRepaid == 50 && resumed.save.stats.net == -50)
        let reopened = Game(file:file)
        precondition(reopened.table == nil && reopened.save.lastSettlement?.totalBorrowed == 50)
        reopened.create(Options(mode:.duel,audio:false))
        precondition(reopened.table?.balance(0)?.funding.borrowed == 0)
        reopened.home()
        reopened.create(Options(seats:4,audio:false))
        precondition(reopened.panel == .settleAndReplace)
        reopened.close(); precondition(reopened.table?.players.count == 2)
        reopened.create(Options(seats:4,audio:false))
        reopened.finishTable()
        precondition(reopened.save.lastSettlement!.rows.allSatisfy { $0.net == 0 })
        precondition(reopened.table?.players.count == 4 && reopened.save.stats.net == -50)
        reopened.home()

        // A fully occupied table with very large stacks, partial loans and shortfalls.
        var table = Table(Options(seats:9,stack:10000000,fast:true))
        while !table.finished {
            if table.actor == nil { table.advance() } else { table.move(.call) }
        }
        table.number = 63
        let loans = [2,1,0,4,0,1,1,0,3]
        let changes = [-5,11,22,-28,-3,-12,1,13,1]
        for i in table.players.indices {
            let amount = loans[i]*10000000 + (i == 6 ? 500000 : 0)
            table.players[i].funding = Funding(opening:10000000,borrowed:amount,bankruptcies:loans[i])
            table.players[i].stack = 10000000 + amount + changes[i]*1000000
        }
        let other = dir.appending(path:"full-\(UUID().uuidString).json")
        let archive = Archive(options:table.config,table:table)
        try JSONEncoder().encode(archive).write(to:other)
        let full = Game(file:other)
        full.resume()
        try draw("badges",full,980,695)
        full.open(.settlement)
        try draw("statement",full,980,695)
        full.finishTable()
        precondition(full.save.lastSettlement!.rows.reduce(0) { $0 + $1.net } == 0)
        try draw("receipt",full,980,695)

        var legacy = table
        for i in legacy.players.indices { legacy.players[i].funding = nil }
        try JSONEncoder().encode(Archive(options:legacy.config,table:legacy)).write(to:other)
        let old = Game(file:other)
        precondition(old.table?.migratedFromHand == 64)
        old.resume()
        old.next()
        precondition(old.table?.number == 64 && old.table?.balance(0)?.net == 0)
        old.open(.pause)
        try draw("cash-pause",old,980,695)
        old.home()
        old.create(Options(mode:.duel))
        try draw("replace",old,980,695)
        old.close()
        let restored = Game(file:other)
        precondition(restored.table?.migratedFromHand == 64)
        print("PASS: loan, manual and auto hand, archive, settlement once, ranking, cancelled preview, replacement, legacy")
    }
    @MainActor static func verifyLifeChips(_ folder:URL,draw:(String,Game,Int,Int) throws -> Void) throws {
        guard let sound = Game.chipClack else { preconditionFailure("Invalid chip sound") }
        precondition(abs(sound.duration-0.11) < 0.01)
        let delivery = LifeDelivery(previous:[0,1,7],current:[1,1,8],fast:false)!
        precondition(delivery.seats == [0,2])
        precondition(LifeDelivery(previous:[3],current:[3],fast:true) == nil)
        precondition(LifeDelivery(previous:[3],current:[0],fast:false) == nil)
        precondition(LifeDelivery(previous:[],current:[2,3],fast:false) == nil)
        for count in Array(0...28)+[200] {
            let rack = LifeRack(count:count,seat:CGPoint(x:550,y:451),hero:true)
            precondition(rack.width == min(count <= 10 ? 5 : 8,count))
            precondition((0..<rack.width).reduce(0) { $0+rack.depth($1) } == count)
            if count == 0 { continue }
            var centers = Set<String>()
            for col in 0..<rack.width {
                for layer in 0..<rack.depth(col) {
                    let p = rack.point(column:col,layer:layer)
                    precondition(abs(p.x - rack.center.x)+rack.chipSize.width/2 <= 77)
                    precondition(abs(p.y - rack.center.y)+rack.chipSize.height/2 <= 16)
                    centers.insert(String(describing:p))
                }
            }
            if count <= 16 { precondition(centers.count == count) }
            let end = rack.arrival
            precondition(delivery.position(at:0,to:end) == CGPoint(x:550,y:183))
            precondition(abs(delivery.position(at:delivery.duration,to:end).y-end.y) < 0.01)
            precondition(delivery.position(at:delivery.duration+0.06,to:end).y < end.y)
            precondition(abs(delivery.position(at:1,to:end).y-end.y) < 0.01)
        }
        let path = folder.appending(path:"markers-\(UUID().uuidString).json")
        var table = Table(Options(seats:9,stack:10000,blind:50,audio:false))
        while !table.finished { if table.actor == nil { table.advance() } else { table.move(.call) } }
        let counts = [5,4,2,0,1,3,6,9,14]
        for i in table.players.indices {
            let borrowed = counts[i]*10000 + (i == 3 ? 7000 : 0)
            table.players[i].funding = Funding(opening:10000,borrowed:borrowed,bankruptcies:counts[i])
            table.players[i].stack = 10000 + borrowed
        }
        table.number = 81
        table.players[4].stack += table.players[0].stack + table.players[2].stack + table.players[3].stack
        for i in [0,2,3] { table.players[i].stack = 0 }
        try JSONEncoder().encode(Archive(options:table.config,table:table)).write(to:path)
        let game = Game(file:path)
        game.resume()
        precondition(game.table!.players.map { $0.funding!.bankruptcies } == counts)
        try draw("life-racks",game,980,695)
        game.open(.topUp)
        try draw("life-manual",game,1160,768)
        precondition(game.table!.balance(0)?.funding.bankruptcies == 6)
        precondition(game.table!.balance(0)?.funding.borrowed == 60000)
        try draw("life-auto",game,1160,768)
        let after = [6,4,3,1,1,3,6,9,14]
        precondition(game.table!.players.map { $0.funding!.bankruptcies } == after)
        precondition(game.table!.players[3].funding!.borrowed == 17000)
        precondition(game.table!.settlement!.rows.reduce(0) { $0 + $1.net } == 0)
        game.home()
        let loaded = Game(file:path)
        loaded.resume()
        precondition(loaded.table!.players.map { $0.funding!.bankruptcies } == after)
        try draw("life-resumed",loaded,980,695)
        loaded.home()
        print("PASS: chip counts, stacks, partial loan, landing, multiple rebuys, audio format and persisted chips")
    }

    @MainActor static func checkBlindLayout(_ seats: [CGPoint]) {
        let centerCards = CGRect(x:368,y:214,width:364,height:96)
        let pot = CGRect(x:410,y:167,width:280,height:39)
        let action = CGRect(x:445,y:313,width:210,height:24)
        let markers = seats.map { p -> CGRect in
            let center = Felt.blindPoint(p)
            return CGRect(x:center.x-26,y:center.y-22,width:52,height:48)
        }
        for (i, marker) in markers.enumerated() {
            precondition(!centerCards.intersects(marker) && !pot.intersects(marker) && !action.intersects(marker))
            for (j,seat) in seats.enumerated() {
                let area = CGRect(x:seat.x-(j == 0 ? 109 : 79), y:seat.y-(j == 0 ? 74 : 65),
                                  width:j == 0 ? 218 : 158, height:j == 0 ? 148 : 130)
                let bet = Felt.betPoint(seat)
                let bubble = CheerBubble(message:"",index:j,seat:seat,reduced:true).anchor
                let betArea = CGRect(x:bet.x-60,y:bet.y-13,width:120,height:26)
                let bubbleArea = CGRect(x:bubble.x-74,y:bubble.y-23,width:148,height:46)
                let rack = LifeRack(count:27,seat:seat,hero:j == 0)
                let tray = CGRect(x:rack.center.x-74,y:rack.center.y-18,width:152,height:36)
                precondition(area.contains(tray) && !tray.intersects(centerCards) && !tray.intersects(pot))
                precondition(i == j || !marker.intersects(markers[j]),"blind buttons overlap")
                precondition(!marker.intersects(area),"seat \(j) covers blind \(i) at \(seats.count) seats")
                precondition(!marker.intersects(betArea) && !marker.intersects(bubbleArea),
                             "bet or message \(j) covers blind \(i) at \(seats.count) seats")
            }
        }
    }

    @MainActor static func checkBlindRotation(_ draw:(String,Game,Int,Int) throws -> Void) throws {
        let game = Game(file:nil)
        for n in 2...9 {
            let longAmounts = n == 9
            game.proposed = Options(seats:n,stack:longAmounts ? 10_000_000 : 10_000,blind:longAmounts ? 1_000_000 : 50,audio:false,fast:true)
            game.begin()
            for hand in 0..<n {
                let t = game.table!
                precondition(t.dealer == hand)
                precondition(t.sb == (n == 2 ? hand : (hand+1)%n) && t.bb == (t.sb+1)%n)
                if n == 9 && [0,2,3,7].contains(hand) {
                    // Freeze the timer, not the table, during the off-screen capture.
                    game.setForeground(false)
                    game.close()
                    try draw("blinds-\(hand)",game,980,695)
                    game.setForeground(true)
                }
                game.open(.pause)
                while !game.table!.finished { game.step(.fold) }
                precondition(game.table!.sb == t.sb && game.table!.bb == t.bb)
                game.close()
                if hand < n-1 { game.next() }
            }
            game.home()
        }
        print("PASS: all blind positions, chips, bubbles, rotation, heads-up and folded seats")
    }
}
