import Foundation

struct Card: Codable, Hashable, Identifiable {
    let id: Int
    init(_ id: Int) { self.id = id }
    var rank: Int { id % 13 + 2 }
    var suit: Int { id / 13 }
    var pip: String { ["♠","♥","♣","♦"][suit] }
    var red: Bool { suit % 2 == 1 }
    var face: String { Self.faces[rank] }
    static let faces = ["","","2","3","4","5","6","7","8","9","10","J","Q","K","A"]
    static let deck = (0..<52).map(Card.init)
}

enum Category: Int, CaseIterable, Codable {
    case high, pair, two, trips, straight, flush, full, quads, straightFlush, royal
    var title: String { ["高牌","一对","两对","三条","顺子","同花","葫芦","四条","同花顺","皇家同花顺"][rawValue] }
    var rule: String { ["从最大的一张起依次比较。","先比对子，再依次比三张单牌。","先比大对，再比小对，最后比单牌。","先比三张相同的牌，再比两张单牌。","五张连续，比较最高牌。A2345 最小。","五张同花色，从大到小逐张比较。","三张加一对，先比三张再比对子。","四张同点数，先比四条再比单牌。","同花色的顺子，比较最高牌。","同花色的 10 到 A，最大的同花顺。"][rawValue] }
    var example: [Card] {
        let examples = [[12,22,32,42,0],[9,22,33,43,0],[12,25,37,50,3],[10,23,36,46,1],[7,19,31,43,3],[51,48,45,42,39],[11,24,37,45,19],[12,25,38,51,11],[20,19,18,17,16],[12,11,10,9,8]]
        return examples[rawValue].map(Card.init)
    }
}

struct Hand: Comparable {
    let kind: Category
    let cards: [Card]
    var title: String { kind.title + " · " + cards.map(\.face).joined(separator: " ") }
    static func == (a: Self, b: Self) -> Bool { a.kind == b.kind && a.cards.map(\.rank) == b.cards.map(\.rank) }
    static func < (a: Self, b: Self) -> Bool {
        if a.kind != b.kind { return a.kind.rawValue < b.kind.rawValue }
        return a.cards.map(\.rank).lexicographicallyPrecedes(b.cards.map(\.rank))
    }
    // The returned order is the comparison order, including the low ace in a wheel.
    static func best(_ cards: [Card]) -> Hand {
        let sorted = cards.sorted { $0.rank > $1.rank }
        var groups = [[Card]](repeating: [], count: 15)
        var suits = [[Card]](repeating: [], count: 4)
        for c in sorted { groups[c.rank].append(c); suits[c.suit].append(c) }
        let ranks = groups.reversed().filter { !$0.isEmpty }
        func run(_ list: [Card]) -> [Card]? {
            guard list.count >= 5 else { return nil }
            var result = [Card]()
            for c in list {
                if let last = result.last, last.rank != c.rank + 1 { result.removeAll(keepingCapacity: true) }
                result.append(c)
                if result.count == 5 { return result }
            }
            if result.count == 4, result.last?.rank == 2, list[0].rank == 14 { return result + [list[0]] }
            return nil
        }
        let flush = suits.first { $0.count >= 5 }
        if let flush, let line = run(flush) { return Hand(kind: line[0].rank == 14 ? .royal : .straightFlush, cards: line) }
        func withKickers(_ made: [Card]) -> [Card] { made + sorted.filter { !made.contains($0) }.prefix(5 - made.count) }
        if let four = ranks.first(where: { $0.count == 4 }) { return Hand(kind: .quads, cards: withKickers(four)) }
        let pairs = ranks.filter { $0.count >= 2 }
        let three = pairs.first { $0.count == 3 }
        if let three, let pair = pairs.first(where: { $0 != three }) { return Hand(kind: .full, cards: three + pair.prefix(2)) }
        if let flush { return Hand(kind: .flush, cards: Array(flush.prefix(5))) }
        if let line = run(ranks.map { $0[0] }) { return Hand(kind: .straight, cards: line) }
        if let three { return Hand(kind: .trips, cards: withKickers(three)) }
        if pairs.count > 1 { return Hand(kind: .two, cards: withKickers(pairs[0] + pairs[1])) }
        if let pair = pairs.first { return Hand(kind: .pair, cards: withKickers(pair)) }
        return Hand(kind: .high, cards: Array(sorted.prefix(5)))
    }
}

extension Int {
    var chips: String { formatted(.number.locale(Locale(identifier: "en_US"))) }
}
