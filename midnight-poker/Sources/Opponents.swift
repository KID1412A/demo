import Foundation

// Only public information and this seat's cards cross this boundary.
struct Opponent {
    let seat: Seat
    let board: [Card]
    let opponents: Int, price: Int, pot: Int, big: Int, minimum: Int, level: Int
    let reopened: Bool, late: Bool
    let aggression: Double, heroFolds: Double
    init(_ t: Table, _ stats: Stats) {
        let i = t.actor!
        seat = t.players[i]; board = t.board; opponents = t.active.count-1
        price = t.price; pot = t.pot; big = t.big; minimum = t.minRaise
        level = t.config.difficulty; reopened = t.mayRaise(i)
        late = t.dealer == i || t.ring(after:i).first { t.players[$0].live } == t.dealer
        aggression = Double(stats.raises+2)/Double(stats.hands+8)
        heroFolds = Double(stats.folds+4)/Double(stats.hands+8)
    }
    func equity() -> Double {
        var pool = Card.deck.filter { !board.contains($0) && !seat.hole.contains($0) }
        let samples = [16,48,100][level]
        var score = 0.0
        let rivals = min(3,opponents)
        for _ in 0..<samples {
            let missing = 5-board.count
            for k in 0..<(missing + 2*rivals) { pool.swapAt(k,Int.random(in:k..<pool.count)) }
            let shared = board + pool.prefix(missing)
            let mine = Hand.best(seat.hole + shared)
            var tied = 1
            for j in 0..<rivals {
                let n = missing+2*j
                let other = Hand.best(shared + [pool[n],pool[n+1]])
                if mine < other { tied = 0; break }
                if mine == other { tied += 1 }
            }
            if tied > 0 { score += 1/Double(tied) }
        }
        return score/Double(samples)
    }
    func decide() -> Move {
        let loose = [0.0,-0.01,0.04,-0.10,0,0.09,-0.055,0.01,0.0][seat.id]
        let attack = [0.0,0.30,0.68,0.16,0.39,0.43,0.24,0.53,0.32][seat.id]
        let error = [0.18,0.09,0.035][level]
        let power = equity() + loose + Double.random(in: -error...error) + (late ? 0.045 : 0)
        let call = min(seat.stack,max(0,price-seat.bet))
        let odds = Double(call)/Double(max(1,pot+call))
        let bluff = Double.random(in:0..<1) < attack*(0.08 + heroFolds*0.16)/Double(opponents)
        if call > 0 && power + aggression*0.06 < odds + 0.04 && !bluff { return .fold }
        let trap = seat.id == 1 && board.count < 5 && power > 0.73
        let threshold = 1.0/Double(min(4,opponents+1)) + 0.105
        if reopened && (bluff || (power > threshold && Double.random(in:0..<1) < attack + (power > 0.78 ? 0.32 : 0))) && !trap {
            let fraction = Double.random(in:0.36...0.84)
            let target = max(minimum,price + max(big,Int(Double(pot+call)*fraction)))
            let cap = seat.stack+seat.bet
            if target < cap || power > 0.63 || bluff { return .raiseTo(min(target,cap)) }
        }
        return .call
    }
}
