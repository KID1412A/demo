import SwiftUI

struct ClubButton: ButtonStyle {
    var main = false
    var danger = false
    var height: CGFloat = 38
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        LabelView(configuration:configuration,style:self).opacity(enabled ? 1 : 0.42)
    }
    private struct LabelView: View {
        let configuration: ButtonStyleConfiguration
        let style: ClubButton
        @State private var hover = false
        var body: some View {
            let fill: [Color] = style.main ? [Color.pearl,Color.brass] : style.danger ? [Color(rgb:0x74383B),Color(rgb:0x4A2228)] : [Color.white.opacity(hover ? 0.18 : 0.105),Color.white.opacity(0.045)]
            configuration.label.font(.system(size:14,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.76)
                .foregroundStyle(style.main ? Color.midnight : Color.pearl)
                .padding(.horizontal,12).frame(height:style.height)
                .background(LinearGradient(colors:fill,startPoint:.top,endPoint:.bottom),in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(Color.brass.opacity(hover ? 0.78 : 0.19)))
                .brightness(configuration.isPressed ? -0.15 : hover ? 0.06 : 0)
                .scaleEffect(configuration.isPressed ? 0.98 : 1).onHover { hover = $0 }
        }
    }
}
struct CardView: View {
    var card: Card?
    var w: CGFloat
    var gold = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius:w*0.095,style:.continuous)
        ZStack {
            if let c = card {
                shape.fill(LinearGradient(colors:[.white,Color(rgb:0xF5EBD5)],startPoint:.topLeading,endPoint:.bottomTrailing))
                let color = c.red ? Color(rgb:0xC42F3C) : Color(rgb:0x12202A)
                Text(c.face).font(.system(size:w*0.42,weight:.bold,design:.serif)).offset(x:-w*0.17,y:-w*0.37)
                    .foregroundStyle(color)
                Text(c.pip).font(.system(size:w*0.77)).foregroundStyle(color).offset(x:w*0.055,y:w*0.19)
            } else {
                shape.fill(Color(rgb:0x591D2C))
                Canvas { g,size in
                    for i in -6...6 {
                        let x = CGFloat(i)*size.width/3
                        for d:CGFloat in [-1,1] {
                            var p = Path();p.move(to:CGPoint(x:x,y:0));p.addLine(to:CGPoint(x:x+d*size.height,y:size.height))
                            g.stroke(p,with:.color(Color.brass.opacity(0.52)),lineWidth:0.7)
                        }
                    }
                }.clipShape(shape)
                shape.inset(by:w*0.08).stroke(Color.brass,lineWidth:max(0.65,w*0.025))
                Text("♠").font(.system(size:w*0.45)).foregroundStyle(Color.brass).background(Circle().fill(Color.midnight).frame(width:w*0.61,height:w*0.61))
            }
        }.frame(width:w,height:w*1.39).overlay(shape.stroke(gold ? Color.brass : Color.pearl.opacity(0.75),lineWidth:gold ? 3 : 1))
        .shadow(color:gold ? Color.brass.opacity(0.55) : .black.opacity(0.36),radius:gold ? 7 : 3,y:2)
        .accessibilityElement(children:.ignore).accessibilityLabel(card.map { $0.face+$0.pip } ?? "暗牌")
    }
}
struct Chip: View {
    var tint: Color = Color(rgb:0xC54340)
    var body: some View {
        Circle().fill(tint).overlay(Circle().inset(by:2).stroke(Color.pearl,style:StrokeStyle(lineWidth:3.4,dash:[4,4])))
            .overlay(Circle().inset(by:5).stroke(Color.pearl.opacity(0.75),lineWidth:0.9)).shadow(color:.black.opacity(0.6),radius:1,y:2)
    }
}
struct Crest: View {
    var body: some View {
        HStack(spacing:9) {
            Image(systemName:"suit.spade.fill").font(.system(size:23)).foregroundStyle(Color.brass)
            Text("MIDNIGHT").tracking(2).font(.system(size:17,weight:.bold,design:.serif))
            Text("POKER").tracking(1.5).font(.system(size:12,weight:.medium)).foregroundStyle(Color.brass)
        }
    }
}
struct Grain: View {
    // The same tile is drawn once and repeated, rather than recomputing noise every frame.
    static let tile: CGImage = {
        var seed: UInt64 = 27
        var bytes = [UInt8]()
        for _ in 0..<16384 {
            seed = seed &* 6364136223846793005 &+ 1
            bytes.append(UInt8(seed >> 56))
        }
        let data = CGDataProvider(data:Data(bytes) as CFData)!
        return CGImage(width:128,height:128,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:128,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:0),provider:data,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
    }()
    var body: some View { Rectangle().fill(ImagePaint(image:Image(decorative:Self.tile,scale:1),scale:0.8)).blendMode(.overlay).opacity(0.13).allowsHitTesting(false) }
}
struct Backdrop: View {
    let venue: Venue
    let motion: Bool
    let lobby: Bool
    var body: some View {
        ZStack {
            VenueArt(venue:venue,motion:motion)
            Color.midnight.opacity(lobby ? 0.58 : 0.24)
            if lobby {
                RadialGradient(colors:[Color.midnight.opacity(0.76),.clear],center:UnitPoint(x:0.28,y:0.5),startRadius:170,endRadius:535)
            }
            LinearGradient(colors:[.black.opacity(0.27),.clear,.black.opacity(0.33)],startPoint:.top,endPoint:.bottom)
        }.allowsHitTesting(false)
    }
}
struct Header: View {
    @ObservedObject var game: Game
    var body: some View {
        GeometryReader { g in
            toolbar(compact:g.size.width < 1150 && !game.lobby && game.panel != .rules)
        }.frame(height:60)
    }
    private func toolbar(compact:Bool) -> some View {
        HStack(spacing:10) {
            if compact {
                Image(systemName:"suit.spade.fill").font(.system(size:23)).foregroundStyle(Color.brass)
            } else {
                Crest().fixedSize()
            }
            if let t = game.table, !game.lobby, game.panel != .rules {
                Divider().frame(height:17).padding(.horizontal,5)
                let mode = "\(t.config.mode.rawValue)　#\(t.number)"
                let blinds = "小盲 \(t.small.chips) / 大盲 \(t.big.chips)"
                ViewThatFits(in:.horizontal) {
                    Text(mode + "　" + blinds).fixedSize()
                    VStack(alignment:.leading,spacing:2) {
                        Text(mode)
                        Text(blinds)
                    }.lineLimit(1).minimumScaleFactor(0.82)
                }.foregroundStyle(Color.smoke).monospacedDigit()
            }
            Spacer()
            if game.panel == .rules {
                Text(game.lobby ? "正在查阅" : "牌局已暂停").foregroundStyle(Color.brass)
            } else {
                Button { game.open(.venues) } label: {
                    Label(game.lobby ? "场景 · " + game.venue.title : "场景", systemImage:game.venue.icon)
                }.fixedSize().help("切换场景  S · 当前：" + game.venue.title).accessibilityValue(game.venue.title)
                if !game.lobby {
                    Button(action: game.toggleReference) {
                        Label("牌型速查", systemImage: game.referenceVisible ? "checkmark.circle.fill" : "rectangle.split.3x1")
                    }.buttonStyle(ClubButton(main:game.referenceVisible,height:33))
                        .help(game.referenceVisible ? "收起牌型速查  P" : "显示牌型速查  P")
                        .accessibilityValue(game.referenceVisible ? "已开启" : "已关闭").fixedSize()
                }
                Button { game.open(.rules) } label: { Label("规则与牌型",systemImage:"book") }.help("随时查阅  H")
                Button { game.open(.history) } label: { Label("战绩",systemImage:"chart.bar.xaxis") }.fixedSize()
                if !game.lobby {
                    Button { game.toggle(\.audio) } label: { Image(systemName:game.settings.audio ? "speaker.wave.2.fill" : "speaker.slash.fill") }.help("音效")
                    Button { game.open(.pause) } label: { Image(systemName:"pause.fill") }.help("暂停与设置  Esc")
                }
            }
        }.buttonStyle(ClubButton(height:33)).padding(.horizontal,22).frame(height:60)
    }
}
