import SwiftUI

struct Lobby: View {
    @ObservedObject var game: Game
    @State private var options: Options
    @State private var amount: String
    @State private var blind: String
    @State private var auto: Bool
    @State private var portrait: Int
    init(game: Game) {
        self.game = game
        let o = game.settings
        _options = State(initialValue:o); _amount = State(initialValue:String(o.stack))
        _blind = State(initialValue:String(o.small)); _auto = State(initialValue:o.blind == 0)
        _portrait = State(initialValue:o.opponent)
    }
    var draft: Options {
        var d = options
        d.stack = (amount.count <= 8 ? Int(amount) : nil) ?? 0
        d.blind = auto ? 0 : ((blind.count <= 7 ? Int(blind) : nil) ?? -1)
        if !auto && d.blind == 0 { d.blind = -1 }
        d.opponent = portrait
        return d
    }
    var body: some View {
        GeometryReader { g in
            let k = min(1.25,min(g.size.width/1000,g.size.height/608))
            HStack(spacing:36) {
                poster.frame(width:454)
                setup.frame(width:440).padding(26)
                    .background(RoundedRectangle(cornerRadius:25).fill(Color.pine.opacity(0.84)).shadow(color:.black.opacity(0.36),radius:24,y:14))
                    .overlay(RoundedRectangle(cornerRadius:25).stroke(Color.brass.opacity(0.26)))
            }.frame(width:1000,height:608).scaleEffect(k).position(x:g.size.width/2,y:g.size.height/2)
        }
    }
    var poster: some View {
        let player = Seat(id:portrait,stack:0)
        return VStack(spacing:14) {
            Text("◆    M I D N I G H T    S O C I A L    C L U B    ◆").font(.system(size:11,weight:.bold,design:.serif)).foregroundStyle(Color.brass)
            Text("午夜牌局").tracking(8).font(.custom("Songti SC Bold",size:59)).shadow(color:.black,radius:4,y:4)
            ZStack {
                ForEach(0..<3) { i in
                    Circle().stroke(Color.brass.opacity(i == 0 ? 0.55 : 0.2),style:StrokeStyle(lineWidth:1,dash:i == 1 ? [1,5] : []))
                        .frame(width:274+CGFloat(i*16),height:274+CGFloat(i*16))
                }
                CardView(card:Card(12),w:102).rotationEffect(.degrees(-19)).offset(x:-134,y:4)
                CardView(card:Card(25),w:102).rotationEffect(.degrees(19)).offset(x:134,y:4)
                Portrait(id:portrait).frame(width:249,height:249).shadow(color:.black.opacity(0.54),radius:14,y:9).id(portrait)
                HStack(spacing:7) {
                    Image(systemName:"diamond.fill").font(.system(size:8)).foregroundStyle(Color.brass)
                    Text(player.name).font(.system(size:17,weight:.bold));Text("/  " + player.style).font(.system(size:13)).foregroundStyle(Color.brass)
                }.padding(.horizontal,19).padding(.vertical,10).background(Color.midnight,in:Capsule()).overlay(Capsule().stroke(Color.brass.opacity(0.8))).offset(y:116)
            }.frame(height:302)
            Text(options.mode == .duel ? "选择你的对手" : "认识牌手  ·  开局随机入座").foregroundStyle(Color.smoke)
            HStack(spacing:9) {
                ForEach(1...8,id:\.self) { i in
                    Button { portrait = i } label: {
                        Portrait(id:i).frame(width:42,height:42).opacity(i == portrait ? 1 : 0.76)
                            .overlay(Circle().stroke(i == portrait ? Color.brass : .clear,lineWidth:2).padding(-3))
                    }.buttonStyle(.plain).help(Seat(id:i,stack:0).name).accessibilityLabel(Seat(id:i,stack:0).name)
                }
            }
        }
    }
    var setup: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text("开一桌").font(.system(size:25,weight:.bold))
                Spacer(); Text("无限注德州扑克  ·  单机").foregroundStyle(Color.smoke)
            }
            choices(Mode.allCases.map(\.rawValue),selected:Mode.allCases.firstIndex(of:options.mode)!) { options.mode = Mode.allCases[$0] }
            HStack {
                item("参与人数")
                Text("你 + \(draft.count-1) 位电脑牌手").foregroundStyle(Color.smoke); Spacer()
                Text("\(draft.count) 人").font(.system(size:18,weight:.semibold))
                Stepper("人数",value:$options.seats,in:2...9).labelsHidden().disabled(options.mode == .duel)
            }
            HStack {
                item("初始筹码"); field($amount,"每人筹码"); Text("每人").foregroundStyle(Color.smoke)
            }
            HStack(spacing:7) {
                ForEach([1000,5000,10000,50000,100000],id:\.self) { n in
                    Button { amount = String(n) } label: { Text(n.chips).frame(maxWidth:.infinity) }.buttonStyle(ClubButton(main:draft.stack == n,height:30))
                }
            }
            HStack {
                item("大小盲注")
                if auto { Text("\(draft.small.chips) / \((draft.small*2).chips)").font(.system(size:17,weight:.medium)) }
                else { field($blind,"小盲"); Text("/ \(max(0,draft.blind*2).chips)") }
                Spacer();Toggle("自动",isOn:$auto)
            }
            HStack { item("电脑难度"); choices(["休闲","普通","高手"],selected:options.difficulty) { options.difficulty = $0 } }
            Divider()
            HStack { Toggle("新手辅助",isOn:$options.hints);Spacer(); Toggle("音效",isOn:$options.audio);Spacer();Toggle("快速发牌",isOn:$options.fast) }
            Text(instruction).foregroundStyle(draft.valid ? Color.smoke : .orange).font(.system(size:13)).lineLimit(2).frame(height:32,alignment:.leading)
            HStack {
                if game.table != nil { Button { game.resume() } label: { Text("继续上次牌局").frame(maxWidth:.infinity) }.buttonStyle(ClubButton(height:48)) }
                Button { game.create(draft) } label: {
                    HStack { Text("开始游戏"); Image(systemName:"arrow.right") }.frame(maxWidth:.infinity)
                }.buttonStyle(ClubButton(main:true,height:48)).disabled(!draft.valid)
            }
        }.toggleStyle(.switch).controlSize(.small).tint(Color.mintInk).monospacedDigit()
    }
    var instruction: String {
        if !(100...10_000_000).contains(draft.stack) { return "请输入 100 至 10,000,000 的整数筹码。" }
        if !draft.valid { return "小盲至少为 1，大盲为小盲的两倍，不能超过初始筹码。" }
        return options.mode == .tournament ? "每 6 手盲注翻倍，筹码归零即淘汰，最后留下的牌手获胜。" : "固定盲注。输光后下一手自动借筹，手动补筹也算借款，结束本桌时统一还款。"
    }
    func field(_ value:Binding<String>,_ title:String) -> some View {
        TextField(title,text:value).textFieldStyle(.plain).font(.system(size:16,weight:.medium)).padding(8).background(Color.midnight.opacity(0.75),in:RoundedRectangle(cornerRadius:7))
    }
    func item(_ s:String) -> some View { Text(s).font(.system(size:14,weight:.medium)).frame(width:82,alignment:.leading) }
    func choices(_ items:[String],selected:Int,action:@escaping(Int)->Void) -> some View {
        HStack(spacing:6) { ForEach(items.indices,id:\.self) { i in
            Button { action(i) } label: { Text(items[i]).frame(maxWidth:.infinity) }.buttonStyle(ClubButton(main:i == selected,height:35))
        } }
    }
}
