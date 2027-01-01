import Foundation

enum Mode: String, CaseIterable, Codable { case free = "自由牌局", tournament = "锦标赛", duel = "单挑" }
struct Options: Codable, Equatable {
    var mode: Mode = .free
    var seats = 6
    var stack = 10_000
    var blind = 0 // small blind, zero follows the buy-in
    var difficulty = 1
    var opponent = 1
    var hints = true
    var audio = true
    var fast = false
    var count: Int { mode == .duel ? 2 : seats }
    var small: Int { blind == 0 ? max(1, stack / 200) : blind }
    var valid: Bool { (100...10_000_000).contains(stack) && (2...9).contains(count) && (0...stack/2).contains(blind) && (0...2).contains(difficulty) && (1...8).contains(opponent) }
}
struct Funding: Codable, Equatable {
    let opening: Int
    var borrowed = 0
    var bankruptcies = 0
}

// Immutable closing figures. Paying back the available chips and writing off
// the shortfall gives the same net as summing the individual hands.
struct PlayerBalance: Codable, Identifiable {
    let id: Int
    let stack: Int
    let funding: Funding
    var name: String { Seat(id:id,stack:stack).name }
    var repayment: Int { min(stack, funding.borrowed) }
    var residual: Int { stack - repayment }
    var shortfall: Int { funding.borrowed - repayment }
    var net: Int { residual - funding.opening - shortfall }
    var netText: String { (net > 0 ? "+" : "") + net.chips }
}

struct TableSettlement: Codable {
    let rows: [PlayerBalance]
    let hands: Int
    let migratedFromHand: Int?
    let mode: Mode
    var totalBorrowed: Int { rows.reduce(0) { $0 + $1.funding.borrowed } }
    var totalRepaid: Int { rows.reduce(0) { $0 + $1.repayment } }
    var totalShortfall: Int { totalBorrowed - totalRepaid }
    func rank(_ row: PlayerBalance) -> Int { 1 + rows.filter { $0.net > row.net }.count }
}

struct Seat: Codable {
    let id: Int
    var stack: Int
    var funding: Funding?
    var hole = [Card]()
    var folded = false
    var bet = 0
    var paid = 0
    var actedAt: Int?
    var label = ""
    var name: String { ["你","赤狐","灰狼","熊猫","白鲨","金狮","雪鸮","黑豹","麋鹿"][id] }
    var style: String { ["本地玩家","擅长埋伏","频繁施压","谨慎入池","注重赔率","大胆跟注","等待时机","喜欢偷盲","稳健均衡"][id] }
    var live: Bool { !folded && !hole.isEmpty }
    var canAct: Bool { live && stack > 0 }
    mutating func pay(_ n: Int) {
        precondition(n >= 0 && n <= stack)
        stack -= n; bet += n; paid += n
    }
}
struct Moment: Codable {
    let board: [Card]
    let pot: Int
    let text: String
}
struct Record: Codable {
    let number: Int
    let hole: [Card]
    var events = [Moment]()
    var result = ""
    var net = 0
}
struct Stats: Codable {
    var hands = 0, wins = 0, net = 0, biggest = 0, folds = 0, raises = 0
    var recent = [Record]()
    mutating func record(_ table: Table) {
        hands += 1
        if table.players[0].folded { folds += 1 }
        if table.heroRaised { raises += 1 }
        if table.won[0] > 0 { wins += 1; biggest = max(biggest,table.won[0]) }
        net += table.log.net
        recent = Array(([table.log] + recent).prefix(40))
    }
}
enum Move { case fold, call, raiseTo(Int) }
struct Table: Codable {
    var config: Options
    var players: [Seat]
    var deck = [Card]()
    var board = [Card]()
    var number = 0, dealer = 0, sb = 0, bb = 0
    var actor: Int?
    var price = 0, increment = 0
    var won = [Int]()
    var refunds = [Int]()
    var log = Record(number: 0, hole: [])
    var finished = false, showdown = false, heroRaised = false
    var migratedFromHand: Int?
    var small: Int {
        guard config.mode == .tournament else { return config.small }
        let factor = 1 << min(22,max(0,number-1)/6)
        return min(config.stack * config.count,config.small * factor)
    }
    var big: Int { small * 2 }
    var pot: Int { players.reduce(0) { $0 + $1.paid } }
    var stage: String { finished ? "结算" : [0:"翻牌前",3:"翻牌圈",4:"转牌圈",5:"河牌圈"][board.count] ?? "发牌" }
    var active: [Int] { players.indices.filter { players[$0].live } }
    var over: Bool { finished && config.mode == .tournament && (players[0].stack == 0 || players.filter { $0.stack > 0 }.count == 1) }
    var showing: Bool { showdown || (!finished && actor == nil && active.count > 1 && active.filter { players[$0].canAct }.count < 2) }
    init(_ options: Options) {
        precondition(options.valid)
        config = options
        let ids = options.mode == .duel ? [options.opponent] : Array((1...8).shuffled().prefix(options.count-1))
        let account = options.mode == .tournament ? nil : Funding(opening:options.stack)
        players = ([0]+ids).map { Seat(id:$0,stack:options.stack,funding:account) }
        start()
    }

    // Exclude unsettled bets from the score, not from the player's money.
    // A finished hand has already distributed its pots and any refunds.
    func settledStack(_ i: Int) -> Int {
        players[i].stack + (finished ? 0 : players[i].paid)
    }

    mutating func migrateLegacyFunding() {
        guard config.mode != .tournament, players.allSatisfy({ $0.funding == nil }) else { return }
        migratedFromHand = finished ? number + 1 : number
        for i in players.indices {
            let opening = settledStack(i)
            players[i].funding = Funding(opening:opening)
        }
    }

    func balance(_ i: Int) -> PlayerBalance? {
        guard let account = players[i].funding else { return nil }
        return PlayerBalance(id:players[i].id,stack:settledStack(i),funding:account)
    }

    var settlement: TableSettlement? {
        guard config.mode != .tournament else { return nil }
        let rows = players.indices.compactMap { balance($0) }.sorted {
            $0.net == $1.net ? $0.id < $1.id : $0.net > $1.net
        }
        guard rows.count == players.count else { return nil }
        let completed = number - (finished ? 0 : 1)
        return TableSettlement(rows:rows,hands:max(0,completed - (migratedFromHand ?? 1) + 1),
                               migratedFromHand:migratedFromHand,mode:config.mode)
    }

    @discardableResult mutating func topUp(_ i: Int) -> Int {
        guard finished, config.mode != .tournament, players.indices.contains(i),
              players[i].stack < config.stack, var account = players[i].funding else { return 0 }
        let loan = config.stack - players[i].stack
        if players[i].stack == 0 { account.bankruptcies += 1 }
        account.borrowed += loan
        players[i].funding = account
        players[i].stack = config.stack
        return loan
    }
    func ring(after position: Int) -> [Int] { (1...players.count).map { (position + $0) % players.count } }
    mutating func start() {
        guard number == 0 || (finished && !over) else { return }
        let lastBig = bb
        for i in players.indices {
            if players[i].stack == 0 { topUp(i) }
            let old = players[i]
            players[i] = Seat(id:old.id,stack:old.stack,funding:old.funding)
        }
        let funded = players.indices.filter { players[$0].stack > 0 }
        if number > 0 {
            dealer = ring(after:dealer).first { funded.contains($0) }!
            if funded.count == 2, funded.contains(lastBig) { dealer = lastBig }
        }
        number += 1; finished = false; showdown = false; heroRaised = false
        board = []; deck = Card.deck.shuffled(); actor = nil
        won = Array(repeating:0,count:players.count); refunds = won
        let order = ring(after:dealer).filter { funded.contains($0) }
        for _ in 0..<2 { for i in order { players[i].hole.append(deck.removeLast()) } }
        sb = order.count == 2 ? dealer : order[0]; bb = order.count == 2 ? order[0] : order[1]
        price = big; increment = big
        log = Record(number:number,hole:players[0].hole)
        for i in [sb,bb] {
            let n = min(players[i].stack,i == sb ? small : big)
            players[i].pay(n); players[i].label = (i == sb ? "小盲 " : "大盲 ") + n.chips
            note(players[i].name + " · " + players[i].label)
        }
        pick(after:bb)
    }
    mutating func note(_ text: String) { log.events.append(Moment(board:board,pot:pot,text:text)) }
    func due(_ i: Int) -> Int { min(players[i].stack,max(0,price - players[i].bet)) }
    var minRaise: Int { price + increment }
    func maxBet(_ i: Int) -> Int { players[i].bet + players[i].stack }
    func mayRaise(_ i: Int) -> Bool {
        guard actor == i, maxBet(i) > price, players.indices.contains(where: { $0 != i && players[$0].canAct }) else { return false }
        if let last = players[i].actedAt { return price - last >= increment }
        return true
    }
    // Only an uncalled commitment can require action when everyone else is all-in.
    mutating func pick(after i: Int) {
        let able = active.filter { players[$0].canAct }
        if able.count < 2 {
            let actual = active.map { players[$0].bet }.max() ?? 0
            price = actual
            actor = able.first { players[$0].bet < actual }
        } else {
            actor = ring(after:i).first { players[$0].canAct && (players[$0].actedAt == nil || players[$0].bet < price) }
        }
    }
    @discardableResult mutating func move(_ move: Move) -> Bool {
        guard let i = actor, !finished else { return false }
        let cost = due(i)
        switch move {
        case .fold:
            players[i].folded = true; players[i].label = "弃牌"
        case .call:
            players[i].pay(cost)
            players[i].label = cost == 0 ? "过牌" : "跟注 \(cost.chips)"
        case .raiseTo(let amount):
            guard mayRaise(i), amount > price, amount <= maxBet(i), amount >= minRaise || amount == maxBet(i) else { return false }
            if i == 0 { heroRaised = true }
            let delta = amount - players[i].bet
            players[i].pay(delta)
            players[i].label = (price == 0 ? "下注 " : "加到 ") + amount.chips
            increment = max(increment,amount-price); price = amount
        }
        if players[i].stack == 0 { players[i].label = "全押 " + players[i].bet.chips }
        players[i].actedAt = price
        note(players[i].name + " · " + players[i].label)
        if active.count == 1 { settle() } else { pick(after:i) }
        return true
    }
    mutating func advance() {
        guard actor == nil, !finished else { return }
        if board.count == 5 { settle(); return }
        _ = deck.popLast()
        for _ in 0..<(board.isEmpty ? 3 : 1) { board.append(deck.removeLast()) }
        price = 0; increment = big
        for i in players.indices {
            players[i].bet = 0; players[i].actedAt = nil
            if players[i].live { players[i].label = players[i].stack == 0 ? "全押" : "" }
        }
        note(stage); pick(after:dealer)
    }
    var explanation: String {
        guard showdown, players[0].live else { return players[0].folded ? "你已弃牌，不参与分池。" : "其余玩家弃牌，无需摊牌。" }
        let mine = Hand.best(players[0].hole + board)
        let rivals = active.filter { $0 != 0 }.map { ($0,Hand.best(players[$0].hole + board)) }
        guard let (id,other) = rivals.max(by:{ $0.1 < $1.1 }) else { return "" }
        let name = players[id].name
        let lead = "你的" + mine.kind.title
        if mine == other { return lead + "与" + name + "的最佳五张点数相同，平分共同参与的底池，花色不分大小。" }
        let prefix = mine > other ? "你胜过\(name)：" : "\(name)胜过你："
        if mine.kind != other.kind { return prefix + max(mine,other).kind.title + " 大于 " + min(mine,other).kind.title + "。你的最佳五张：" + mine.title }
        guard let at = mine.cards.indices.first(where: { mine.cards[$0].rank != other.cards[$0].rank }) else { return lead }
        let mainCount = [0,2,4,3,5,5,5,4,5,5][mine.kind.rawValue]
        let by = at >= mainCount && mainCount != 0 ? "踢脚牌" : "第\(at + 1)张"
        return prefix + "同为\(mine.kind.title)，比\(by)，\(max(mine,other).cards[at].face) 大于 \(min(mine,other).cards[at].face)。"
    }
    var referenceHand: Category? {
        guard board.count >= 3, players[0].live else { return nil }
        return Hand.best(players[0].hole + board).kind
    }

    // Call only at settlement. No concealed cards or inferred bluffs enter the messages.
    func encouragements() -> [Int:String] {
        guard finished else { return [:] }
        let folds = ["Nice fold!", "静候良机！", "收放自如！", "稳住节奏！", "耐心等牌！", "留力再战！", "再等一手！", "伺机而动！", "从容收手！"]
        let wins = ["Nice hand!", "妙招！", "气势十足！", "稳稳拿下！", "好判断！", "漂亮！", "一击即中！", "干净利落！", "好节奏！"]
        let losses = ["Next hand!", "下手再来！", "越战越勇！", "别急，慢慢来", "稳住心态！", "再战一轮！", "机会还多！", "再接再厉！", "保持节奏！"]
        var messages = [Int:String]()
        let winners = active.filter { won[$0] > 0 }
        for i in players.indices where !players[i].hole.isEmpty {
            let seat = players[i]
            let kind: Hand? = showdown && seat.live ? Hand.best(seat.hole + board) : nil
            let phrase: String
            if config.mode == .tournament && seat.stack == 0 {
                messages[i] = ["Well played!", "虽败犹荣！", "下场再战！"].randomElement()
                continue
            } else if seat.folded {
                phrase = folds[seat.id]
            } else if won[i] == 0 {
                phrase = losses[seat.id]
            } else if let kind, winners.contains(where: { $0 != i && Hand.best(players[$0].hole + board) == kind }) {
                phrase = "平分秋色！"
            } else if seat.stack == won[i] + refunds[i] {
                phrase = "全押得手！"
            } else if let kind, kind.kind.rawValue >= Category.full.rawValue {
                phrase = "Monster hand!"
            } else if seat.label.hasPrefix("跟注") {
                phrase = "Nice call!"
            } else {
                phrase = wins[seat.id]
            }
            let choices = seat.folded ? folds : (won[i] > 0 ? wins : losses)
            if !choices.contains(phrase) { messages[i] = phrase; continue }
            let alternate = choices.filter { !messages.values.contains($0) }.randomElement()
            messages[i] = (messages.values.contains(phrase) || Int.random(in: 0..<4) == 0) ? (alternate ?? phrase) : phrase
        }
        return messages
    }

    mutating func settle() {
        guard !finished else { return }
        actor = nil; finished = true; showdown = active.count > 1
        let hands = players.map { Hand.best($0.hole + board) }
        var lower = 0, part = 0
        var lines = [String]()
        // Each distinct contribution caps one layer. Folded money remains in its layer.
        for cap in Set(players.map(\.paid)).sorted() where cap > 0 {
            let paid = players.indices.filter { players[$0].paid >= cap }
            let value = (cap - lower) * paid.count; lower = cap
            let eligible = ring(after:dealer).filter { paid.contains($0) && players[$0].live }
            if paid.count == 1 || eligible.isEmpty {
                for i in paid { refunds[i] += value / paid.count }
                continue
            }
            let best = eligible.map { hands[$0] }.max()!
            let winners = eligible.filter { hands[$0] == best }
            for (k,i) in winners.enumerated() { won[i] += value / winners.count + (k < value % winners.count ? 1 : 0) }
            let who = winners.map { players[$0].name }.joined(separator:"、")
            let what = showdown ? best.title : "其余玩家弃牌"
            let line = (part == 0 ? "主池 " : "边池\(part) ") + value.chips + "  ·  " + who + (winners.count > 1 ? " 平分" : " 获胜") + "  ·  " + what
            part += 1; lines.append(line); note(line)
        }
        for i in players.indices {
            players[i].stack += won[i] + refunds[i]
            if refunds[i] > 0 { note("退还\(players[i].name)未被跟注的 \(refunds[i].chips)") }
            if showdown && players[i].live { note(players[i].name + " · " + players[i].hole.map { $0.face+$0.pip }.joined(separator:" ") + " → " + hands[i].title) }
        }
        log.net = won[0] + refunds[0] - players[0].paid
        log.result = lines.joined(separator:"\n")
        if showdown && players[0].live { note(explanation) }
    }
}
