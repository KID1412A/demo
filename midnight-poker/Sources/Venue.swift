import SwiftUI

// The raw identifiers are save data. Display names can change independently.
enum Venue: String, CaseIterable, Identifiable {
    case casino, desert, tavern, forest, yacht, ocean
    var id: String { rawValue }
    var title: String {
        switch self {
        case .casino: return "午夜赌场"
        case .desert: return "西部荒漠"
        case .tavern: return "深夜酒馆"
        case .forest: return "秘境森林"
        case .yacht: return "豪华游艇"
        case .ocean: return "海上漂流"
        }
    }
    var icon: String {
        switch self {
        case .casino: return "suit.diamond.fill"
        case .desert: return "sun.horizon.fill"
        case .tavern: return "flame.fill"
        case .forest: return "tree.fill"
        case .yacht: return "sailboat.fill"
        case .ocean: return "water.waves"
        }
    }
    var finish: TableFinish {
        switch self {
        case .casino: return TableFinish(0x227161,0x0D5647,0x06372F,0xAE754F,0x241412,0x413832,0x151B1D)
        case .desert: return TableFinish(0x985431,0x733F27,0x48251B,0xEFBA73,0x572F1C,0x784E32,0x301910)
        case .tavern: return TableFinish(0x8D3647,0x672033,0x390F20,0xBB6D35,0x2D170F,0x67311B,0x210E0A)
        case .forest: return TableFinish(0x426C46,0x295335,0x103624,0xC1A15B,0x382718,0x79603E,0x2F271A)
        case .yacht: return TableFinish(0x275686,0x173B67,0x0C2146,0xFFF5D1,0x967558,0xF1E9DA,0xAD9B89)
        case .ocean: return TableFinish(0x126E7E,0x0C5269,0x0B3349,0xE2AD68,0x372216,0xA27A4A,0x613E24)
        }
    }
}

struct TableFinish {
    let cloth, wood, cushion: [Color]
    init(_ a: Int, _ b: Int, _ c: Int, _ grain: Int, _ shade: Int, _ rim: Int, _ base: Int) {
        cloth = [a,b,c].map(Color.init(rgb:))
        wood = [grain,shade,grain,shade].map(Color.init(rgb:))
        cushion = [rim,base,rim].map(Color.init(rgb:))
    }
}

struct VenuePicker: View {
    @ObservedObject var game: Game
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Venue?

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text("选择场景").font(.system(size:25,weight:.bold))
                if !game.lobby { Text("牌局已暂停").foregroundStyle(Color.smoke) }
                Spacer()
                Button("关闭  Esc") { game.close() }.buttonStyle(ClubButton(height:31))
            }
            LazyVGrid(columns:Array(repeating:GridItem(.fixed(234)),count:3),spacing:14) {
                ForEach(Venue.allCases) { place in
                    let selected = place == game.venue
                    Button { game.choose(place) } label: {
                        VStack(spacing:0) {
                            VenueArt(venue:place, motion:game.ambient && (hovered ?? game.venue) == place)
                                .frame(width:234,height:122)
                            HStack(spacing:9) {
                                Circle().fill(place.finish.cloth[0]).frame(width:17,height:17)
                                    .overlay(Circle().stroke(Color.pearl.opacity(0.6)))
                                Text(place.title).font(.system(size:15,weight:.semibold))
                                Spacer()
                                if selected { Image(systemName:"checkmark.circle.fill").foregroundStyle(Color.brass) }
                            }.padding(.horizontal,13).frame(height:42).background(Color.midnight)
                        }.clipShape(RoundedRectangle(cornerRadius:13))
                            .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(Color.brass.opacity(selected ? 1 : (hovered == place ? 0.6 : 0.17)),lineWidth:selected ? 2.5 : 1))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(place.title).accessibilityValue(selected ? "当前场景" : "")
                        .onHover { inside in
                            if inside { hovered = place } else if hovered == place { hovered = nil }
                        }
                }
            }
            HStack {
                Toggle("环境动效",isOn:Binding(get:{game.ambient},set:{game.setAmbient($0)}))
                    .toggleStyle(.switch).tint(Color.mintInk).controlSize(.small)
                Spacer()
                Text(reduceMotion ? "系统已开启减少动态效果，当前显示静态画面" : "点选即切换，下次自动沿用")
                    .font(.system(size:13)).foregroundStyle(Color.smoke)
            }
        }.frame(width:728)
    }
}
