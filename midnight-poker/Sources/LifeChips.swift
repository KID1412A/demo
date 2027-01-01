import SwiftUI

/// Positions are in Felt's 1100 x 535 table space, not window pixels.
/// Each new layer starts at the left; the face and edges stay in the seat lane.
struct LifeRack {
    let count: Int
    let center: CGPoint
    var columns: Int { count <= 10 ? 5 : 8 }
    var diameter: CGFloat { count <= 5 ? 30 : (count <= 10 ? 22 : 17) }
    var chipSize: CGSize { CGSize(width: diameter, height: diameter * 0.9) }
    var span: CGFloat { count <= 5 ? CGFloat(count) * 29 + 5 : 152 }
    init(count: Int, seat: CGPoint, hero: Bool) {
        self.count = max(0, count)
        let rowShift: CGFloat = count > 5 ? 2 : 0
        center = CGPoint(x: seat.x, y: seat.y + (hero ? 9.5 : -0.5) - rowShift)
    }
    var width: Int { min(count, columns) }
    func depth(_ column: Int) -> Int {
        guard (0..<width).contains(column) else { return 0 }
        return 1 + (count - 1 - column) / columns
    }
    func point(column: Int, layer: Int) -> CGPoint {
        let stride: CGFloat = count <= 5 ? 29 : (count <= 10 ? 28 : 17.5)
        let middle = CGFloat(width - 1) / 2
        // Stagger the front row half a pitch so both skulls can be counted.
        let row: CGFloat = count <= 5 ? 0 : (layer == 0 ? -1 : 1)
        let lift = CGFloat(min(3, max(0, layer-1)))
        let dx = (CGFloat(column) - middle + row/4) * stride
        return CGPoint(x:center.x + dx + lift * 0.5, y:center.y + row * 6 - lift)
    }
    var arrival: CGPoint {
        let newest = max(0, count - 1)
        return point(column:newest % columns, layer:newest / columns)
    }
}

// All the line work is drawn at the final display scale, including the small teeth.
struct SkullChip: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.scaleBy(x:size.width/120, y:size.height/108)
            func disc(_ inset:CGFloat, drop:CGFloat = 0) -> Path {
                Path(ellipseIn:CGRect(x:inset,y:inset+drop,width:120-2*inset,height:98-2*inset))
            }
            func metal(_ rgb:[Int]) -> GraphicsContext.Shading {
                .linearGradient(Gradient(colors:rgb.map(Color.init(rgb:))),startPoint:CGPoint(x:30,y:4),endPoint:CGPoint(x:78,y:99))
            }
            let gold = metal([0xFFF9BB,0xFAD074,0xC88837,0xFFE28C])
            let dark = Color(rgb:0x090910)
            ctx.fill(disc(0,drop:10),with:.color(dark))
            ctx.fill(disc(0,drop:7),with:metal([0x8A363F,0x4A111E,0xA67230]))
            ctx.fill(disc(0,drop:4),with:.color(Color(rgb:0x480D18)))
            ctx.fill(disc(0),with:metal([0x484449,0x141319,0x040509]))
            ctx.stroke(disc(2),with:gold,lineWidth:3)
            ctx.stroke(disc(9),with:.color(Color(rgb:0x901F32)),lineWidth:10)
            ctx.stroke(disc(9),with:gold,style:StrokeStyle(lineWidth:9,dash:[9,27]))
            ctx.stroke(disc(16),with:.color(Color(rgb:0xDF9B49)),lineWidth:2)
            var skull = Path()
            skull.move(to:CGPoint(x:30,y:47))
            skull.addCurve(to:CGPoint(x:90,y:47),control1:CGPoint(x:28,y:12),control2:CGPoint(x:92,y:12))
            skull.addLine(to:CGPoint(x:86,y:61))
            skull.addLine(to:CGPoint(x:76,y:65))
            skull.addLine(to:CGPoint(x:74,y:77))
            skull.addLine(to:CGPoint(x:46,y:77))
            skull.addLine(to:CGPoint(x:44,y:65))
            skull.addLine(to:CGPoint(x:34,y:61))
            skull.closeSubpath()
            ctx.stroke(skull,with:.color(Color(rgb:0x805025)),lineWidth:4)
            ctx.fill(skull,with:gold)
            ctx.stroke(skull,with:.color(Color(rgb:0xFFF2AC)),lineWidth:1.8)
            for x: CGFloat in [37,65] {
                ctx.fill(Path(ellipseIn:CGRect(x:x,y:41,width:18,height:16)),with:.color(dark))
            }
            var cuts = Path()
            cuts.move(to:CGPoint(x:60,y:54));cuts.addLine(to:CGPoint(x:54,y:64));cuts.addLine(to:CGPoint(x:66,y:64));cuts.closeSubpath()
            for x:CGFloat in [52,60,68] { cuts.addRect(CGRect(x:x-1.5,y:68,width:3,height:10)) }
            ctx.fill(cuts,with:.color(dark))
        }.aspectRatio(120.0/108.0,contentMode:.fit).accessibilityHidden(true)
    }
}

struct LifeMarkers: View {
    let rack: LifeRack
    let landing: Bool
    let detail: String
    var body: some View {
        ForEach(0..<rack.width,id:\.self) { column in
            let isLast = column == (rack.count - 1) % rack.columns
            let height = rack.depth(column) - (isLast && landing ? 1 : 0)
            if height > 0 {
                // Deeper layers share a projected position. Keep the full count in
                // the seat's account and tooltip, not a growing list of hidden views.
                ForEach(0..<min(5,height),id:\.self) { layer in
                    SkullChip().frame(width:rack.chipSize.width,height:rack.chipSize.height)
                        .shadow(color:.black.opacity(0.65),radius:1,y:1.5)
                        .position(rack.point(column:column,layer:layer))
                }
            }
        }
        .allowsHitTesting(false)
        Color.clear.frame(width:rack.span,height:rack.count > 5 ? 32 : 28)
            .contentShape(Rectangle()).help(detail)
            .accessibilityElement(children:.ignore).accessibilityLabel(detail)
            .position(rack.center)
    }
}

/// Only an observed increment triggers a delivery. Initial view construction,
/// resuming, lending a partial amount and re-rendering never create one.
struct LifeDelivery: Identifiable {
    let id = UUID()
    let started = Date()
    let seats: [Int]
    let duration: Double
    init?(previous: [Int], current: [Int], fast: Bool) {
        guard previous.count == current.count else { return nil }
        let changed = current.indices.filter { current[$0] > previous[$0] }
        guard !changed.isEmpty else { return nil }
        seats = changed
        duration = fast ? 0.18 : 0.36
    }
    func position(at elapsed: Double, to end: CGPoint) -> CGPoint {
        let p = max(0,min(1,elapsed / duration))
        let b = max(0,min(1,(elapsed-duration)/0.16))
        let bounce = 6*sin(.pi*b)*(1-b)
        return CGPoint(x:550+(end.x-550)*p, y:183+(end.y-183)*p - 48*sin(.pi*p) - bounce)
    }
}
