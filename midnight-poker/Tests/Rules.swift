import Foundation

@main struct Rules {
    static func ranking() {
        let examples = Category.allCases.map { Hand.best($0.example) }
        precondition(examples.map(\.kind) == Category.allCases && examples.sorted() == examples)
        let wheel = Hand.best([12,13,27,41,3,22,9].map(Card.init))
        precondition(wheel.kind == .straight && wheel.cards.first?.rank == 5)
        let boat = Hand.best([12,25,38,10,23,36,0].map(Card.init))
        precondition(boat.kind == .full && boat.cards.map(\.rank) == [14,14,14,12,12])
        for _ in 0..<120 {
            let a = Array(Card.deck.shuffled().prefix(7))
            var choices = [Hand]()
            for i in 0..<6 { for j in i+1..<7 { choices.append(Hand.best(a.indices.filter { $0 != i && $0 != j }.map { a[$0] })) } }
            precondition(Hand.best(a) == choices.max()!)
        }
    }
    static func pots() {
        var t = Table(Options(seats:3))
        t.board = [0,14,32,47,9].map(Card.init)
        for i in 0..<3 {
            t.players[i].hole = [Card(12-i),Card(25-i)]
            t.players[i].paid = [100,250,400][i]
            t.players[i].stack = 0
        }
        t.settle(); t.settle()
        precondition(t.won == [300,300,0] && t.refunds == [0,0,150])
        t.finished = false; t.board = (47...51).map(Card.init)
        precondition(Set(t.board + t.players.flatMap(\.hole)).count == 11)
        t.won = [0,0,0]; t.refunds = t.won
        for i in 0..<3 { t.players[i].paid = 5 }
        t.players[2].folded = true
        t.settle(); precondition(t.won == [7,8,0])
    }
    static func bets() {
        var t = Table(Options(seats:3,blind:5))
        t.players[2].stack = 25
        precondition(t.actor == 0 && !t.move(.raiseTo(19)))
        precondition(t.move(.raiseTo(30)) && t.move(.call) && t.move(.raiseTo(35)))
        precondition(!t.mayRaise(0) && t.due(0) == 5)
        var heads = Table(Options(mode:.duel))
        precondition(heads.actor == heads.dealer && heads.sb == heads.dealer)
        heads.move(.call); heads.move(.call); heads.advance()
        precondition(heads.actor == heads.bb && heads.board.count == 3)
        heads.move(.raiseTo(heads.maxBet(heads.bb))); heads.move(.fold)
        precondition(heads.refunds[heads.bb] > 0)
    }
    static func feedback() {
        var t = Table(Options(seats:3))
        precondition(t.referenceHand == nil && t.encouragements().isEmpty)
        t.players[0].hole = [12,25].map(Card.init)
        t.board = [3,6,15].map(Card.init)
        precondition(t.referenceHand == .pair)
        t.board.append(Card(38)); precondition(t.referenceHand == .trips)
        t.board.append(Card(51)); precondition(t.referenceHand == .quads)
        var fold = Table(Options(seats:3))
        fold.move(.fold); fold.move(.fold)
        precondition(fold.finished && fold.encouragements().count == 3 && !fold.showdown)
        fold.start()
        precondition(fold.encouragements().isEmpty)
        var tournament = Table(Options(mode:.tournament,seats:3))
        tournament.players[2].hole = []
        tournament.players[2].stack = 0
        tournament.players[1].stack = 0
        tournament.players[0].hole = [0,1].map(Card.init)
        tournament.players[1].hole = [2,3].map(Card.init)
        tournament.board = (47...51).map(Card.init)
        for i in 0...2 { tournament.players[i].paid = i == 2 ? 0 : 100 }
        tournament.settle()
        precondition(tournament.encouragements() == [0:"平分秋色！",1:"平分秋色！"])
        tournament.players[1].stack = 0
        precondition(["Well played!", "虽败犹荣！", "下场再战！"].contains(tournament.encouragements()[1]!))
    }
    static func simulate() throws {
        var count = 0
        for n in 2...9 {
            for mode in [Mode.free,.tournament] {
                var t = Table(Options(mode:mode,seats:n,stack:500,blind:5))
                var stats = Stats()
                for round in 0..<40 {
                    let total = t.players.reduce(t.pot) { $0 + $1.stack }
                    var turns = 0
                    while !t.finished {
                        turns += 1; precondition(turns < 600)
                        if let a = t.actor {
                            let move: Move
                            if round == 0 { move = Opponent(t,stats).decide() }
                            else if t.mayRaise(a) && Int.random(in:0...4) == 0 { move = .raiseTo(min(t.minRaise,t.maxBet(a))) }
                            else { move = Int.random(in:0...4) == 0 ? .fold : .call }
                            precondition(t.move(move))
                        } else { t.advance() }
                        if turns == 3 { t = try JSONDecoder().decode(Table.self,from:JSONEncoder().encode(t)) }
                    }
                    precondition(t.players.reduce(0) { $0 + $1.stack } == total)
                    precondition(t.won.reduce(0,+) + t.refunds.reduce(0,+) == t.pot)
                    precondition(t.players.allSatisfy { $0.stack >= 0 })
                    stats.record(t); count += 1
                    if mode == .free {
                        let summary = t.settlement!
                        precondition(summary.rows.reduce(0) { $0 + $1.net } == 0)
                        precondition(t.balance(0)?.net == stats.net)
                    }
                    if t.over { break }; t.start()
                }
            }
        }
        print("PASS: \(count) hands, 2...9 seats, conservation and restore")
    }
    static func main() throws {
        ranking(); pots(); bets(); feedback(); try simulate()
        try loanAmounts(); allInIsNotBankruptcy(); repaymentRanking(); legacyBaseline()
        print("PASS: full and partial loans, no duplicate borrowing, all-in, tournament, residuals, ties and legacy")
        print("PASS: ten categories, best five, side pots, odd chips, short raises, heads-up")
    }
    static func loanAmounts() throws {
        var t = Table(Options(seats:3))
        precondition(t.topUp(0) == 0)
        t.finished = true
        t.players[0].stack = 3000
        t.players[1].stack = 0
        t.players[2].stack = 27000
        precondition(t.topUp(0) == 7000 && t.topUp(0) == 0)
        precondition(t.players[0].funding == Funding(opening:10000,borrowed:7000))
        t.start()
        precondition(t.players[1].funding == Funding(opening:10000,borrowed:10000,bankruptcies:1))
        precondition(t.settledStack(1) == 10000 && t.balance(0)?.net == -7000)
        precondition(t.balance(1)?.net == -10000 && t.balance(2)?.net == 17000)
        let decoded = try JSONDecoder().decode(Table.self,from:JSONEncoder().encode(t))
        precondition(decoded.players.map(\.funding) == t.players.map(\.funding))
        t.finished = true
        t.players[1].stack = 0
        precondition(t.topUp(1) == 10000)
        t.start()
        precondition(t.players[1].funding == Funding(opening:10000,borrowed:20000,bankruptcies:2))
    }

    static func allInIsNotBankruptcy() {
        for mode in [Mode.duel, .tournament] {
            var t = Table(Options(mode:mode,seats:2,stack:100,blind:50))
            precondition(t.players[1].stack == 0 && t.topUp(1) == 0)
            precondition(t.move(.call))
            t.players[0].hole = [12,25].map(Card.init)
            t.players[1].hole = [0,13].map(Card.init)
            t.board = [1,19,34,49,11].map(Card.init)
            t.advance()
            precondition(t.players[0].stack == 200 && t.players[1].stack == 0)
            if mode == .tournament {
                precondition(t.over && t.topUp(1) == 0 && t.settlement == nil)
                t.start(); precondition(t.number == 1)
            } else {
                precondition(t.players.allSatisfy { $0.funding?.bankruptcies == 0 })
                t.start()
                precondition(t.balance(0)?.funding.borrowed == 0 && t.balance(1)?.funding.borrowed == 100)
                precondition(t.balance(1)?.funding.bankruptcies == 1)
            }
        }
    }

    static func repaymentRanking() {
        var t = Table(Options(seats:6))
        t.finished = true
        let finalChips = [16000,25000,3000,2000,36000,18000]
        let failures = [0,2,1,1,0,0]
        for i in t.players.indices {
            t.players[i].stack = finalChips[i]
            t.players[i].funding = Funding(opening:10000,borrowed:10000 * failures[i],bankruptcies:failures[i])
        }
        let report = t.settlement!
        precondition(report.rows.map(\.net) == [26000,8000,6000,-5000,-17000,-18000])
        precondition(report.rows.map(\.residual) == [36000,18000,16000,5000,0,0])
        precondition(report.totalBorrowed == 40000 && report.totalRepaid == 25000 && report.totalShortfall == 15000)
        precondition(report.rows.reduce(0) { $0 + $1.net } == 0)
        precondition(t.players.map(\.stack) == finalChips)
        t.players[2].stack = 2000
        let tie = t.settlement!
        precondition(tie.rank(tie.rows[4]) == 5 && tie.rank(tie.rows[5]) == 5)
    }

    static func legacyBaseline() {
        var t = Table(Options(seats:3))
        for i in t.players.indices { t.players[i].funding = nil }
        t.players[0].stack += 7000
        t.migrateLegacyFunding()
        precondition(t.settlement!.rows.allSatisfy { $0.net == 0 && $0.funding.borrowed == 0 })
        precondition(t.migratedFromHand == 1 && t.balance(0)?.funding.opening == 17000)
        t.move(.fold); t.move(.fold)
        precondition(t.balance(t.sb)?.net == -t.small)
        for i in t.players.indices { t.players[i].funding = nil }
        t.migrateLegacyFunding()
        precondition(t.migratedFromHand == 2 && t.settlement!.hands == 0 && t.balance(t.sb)?.net == 0)
        let amount = t.topUp(t.sb)
        t.migrateLegacyFunding()
        precondition(amount == t.small && t.balance(t.sb)?.funding.borrowed == amount)
    }
}
