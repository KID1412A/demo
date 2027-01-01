import SwiftUI

struct QuickReference: View {
    let current: Category?
    let close: () -> Void

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 1120
            let cardWidth: CGFloat = min(22, max(13, ((geo.size.width - 205) / 50).rounded(.down)))
            HStack(spacing: 3) {
                ForEach(Category.allCases.reversed(), id: \.rawValue) { kind in
                    RankSample(kind: kind, selected: kind == current, compact: compact, cardWidth: cardWidth)
                }
                Button(action: close) { Image(systemName: "xmark.circle.fill").frame(width: 28, height: 32) }
                    .buttonStyle(.plain).foregroundStyle(Color.smoke).help("收起牌型速查  P").accessibilityLabel("收起牌型速查")
            }.padding(.horizontal, 8).frame(width: geo.size.width, height: geo.size.height)
        }.frame(height: 68).frame(maxWidth: 1380).background(Color.pine.opacity(0.88))
    }
}

private struct RankSample: View {
    let kind: Category
    let selected: Bool
    let compact: Bool
    let cardWidth: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 3) {
                Text("\(10 - kind.rawValue)").monospacedDigit().opacity(0.8)
                Text(kind.title).fontWeight(.semibold)
            }.font(.system(size: compact ? 12 : 13)).lineLimit(1)
                .foregroundStyle(selected ? Color.midnight : Color.pearl)
            HStack(spacing: 1) {
                ForEach(kind.example) { card in miniCard(card) }
            }
        }.padding(.vertical, 5).frame(maxWidth: .infinity)
            .background(selected ? Color.brass : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle()).help(kind.title + " · " + kind.rule)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((selected ? "当前牌型，" : "") + "第\(10 - kind.rawValue)名，" + kind.title + "。" + kind.rule)
    }

    func miniCard(_ card: Card) -> some View {
        VStack(spacing: -2) {
            Text(card.face).font(.system(size: compact ? 11 : 12, weight: .bold)).lineLimit(1).minimumScaleFactor(0.8)
            Text(card.pip).font(.system(size: compact ? 12 : 14))
        }.foregroundStyle(card.red ? Color(rgb:0xB72438) : Color.midnight)
            .frame(width: cardWidth, height: compact ? 26 : 30)
            .background(Color(rgb:0xFFF8E9), in: RoundedRectangle(cornerRadius: 2))
    }
}

struct CheerBubble: View {
    let message: String
    let index: Int
    let seat: CGPoint
    let reduced: Bool
    @State private var visible = false

    // Top seats speak below their badges. Elsewhere reuse the empty bet area.
    static func topAnchor(_ seat: CGPoint) -> CGPoint {
        let inward: CGFloat = seat.x < 550 ? 1 : -1
        let shift: CGFloat = seat.x == 550 ? 0 : (abs(seat.x - 550) < 200 ? 42 : -22)
        return CGPoint(x: seat.x + shift * inward, y: seat.y + 80)
    }
    var anchor: CGPoint {
        if seat.y < 125 { return Self.topAnchor(seat) }
        if index == 0 { return CGPoint(x: 550, y: 359) }
        return CGPoint(x: seat.x + (seat.x < 550 ? 158 : -158), y: seat.y - 15)
    }
    var body: some View {
        let above = seat.y < 125
        let side: CGFloat = seat.x < 550 && index != 0 ? -1 : 1
        ZStack {
            Rectangle().fill(Color.pearl).frame(width: 12, height: 12).rotationEffect(.degrees(45))
                .offset(x: above || index == 0 ? 0 : side * 65, y: above ? -15 : (index == 0 ? 15 : 0))
            Text(message).font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(Color.midnight).lineLimit(1).minimumScaleFactor(0.82)
                .frame(width: 132, height: 32).background(Color.pearl, in: Capsule())
        }.shadow(color: .black.opacity(0.36), radius: 4, y: 3).position(anchor)
            .opacity(visible ? 1 : 0).allowsHitTesting(false).accessibilityHidden(!visible)
            .task {
                do {
                    if !reduced { try await Task.sleep(for: .milliseconds(100 * index)) }
                    withAnimation(reduced ? nil : .easeOut(duration: 0.18)) { visible = true }
                    try await Task.sleep(for: .seconds(3))
                    withAnimation(reduced ? nil : .easeIn(duration: 0.2)) { visible = false }
                } catch { visible = false }
            }
    }
}
