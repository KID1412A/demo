import SwiftUI

struct ActionBar: View {
    @ObservedObject var game:Game
    let t:Table
    var player:Seat { t.players[0] }
    var hand:Hand { Hand.best(player.hole+t.board) }
    var body: some View {
        VStack(spacing:10) {
            if game.panel == .rules {
                Label("已暂停，关闭手册后继续",systemImage:"pause.circle").foregroundStyle(Color.brass)
            } else if t.finished { result }
            else {
                HStack(spacing:12) {
                    if game.settings.hints {
                        Image(systemName:"suit.club.fill").foregroundStyle(Color.brass)
                        Text(t.board.isEmpty ? (hand.kind == .pair ? "起手对子" : "等待翻牌") : "\(hand.kind.title) · 第 \(10-hand.kind.rawValue)/10")
                            .foregroundStyle(Color.brass).fontWeight(.semibold)
                        if game.ourTurn { Text("还需投入 \(t.due(0).chips)").foregroundStyle(Color.smoke) }
                    }
                    Spacer()
                    if t.mayRaise(0) { sizes }
                }.frame(height:33)
                if game.ourTurn { actions }
                else {
                    HStack {
                        Text(player.folded ? "你已弃牌" : (t.actor.map { "等待\(t.players[$0].name)行动" } ?? "牌局进行中…")).foregroundStyle(Color.smoke)
                        if player.folded && !game.rushing { Button("快速结算") { game.skip() }.buttonStyle(ClubButton()) }
                    }.frame(height:46)
                }
            }
        }.padding(.horizontal,24).frame(maxWidth:1180).frame(height:117)
            .frame(maxWidth:.infinity).background(Color.midnight.opacity(0.87)).overlay(alignment:.top) { Divider() }
    }
    var sizes: some View {
        let hi = t.maxBet(0), lo = min(t.minRaise,hi)
        return HStack(spacing:7) {
            ForEach([50,75,100],id:\.self) { n in
                Button(n == 100 ? "满池" : (n == 50 ? "½ 池" : "¾ 池")) {
                    game.amount = min(hi,max(lo,t.price + (t.pot+t.due(0))*n/100))
                }.buttonStyle(ClubButton(height:29))
            }
            if lo < hi {
                Slider(value:Binding(get:{ Double(min(hi,max(lo,game.amount))) },set:{game.amount = Int($0.rounded())}),in:Double(lo)...Double(hi))
                    .frame(minWidth:90,maxWidth:235).tint(Color.brass).accessibilityLabel("下注总额")
                Stepper("微调",value:$game.amount,in:lo...hi).labelsHidden()
            }
            Text(game.amount.chips).monospacedDigit().bold().frame(minWidth:64,alignment:.trailing)
        }
    }
    var actions: some View {
        let cost = t.due(0)
        return HStack(spacing:10) {
            Button { game.act(.fold) } label: { Text("弃牌   F").frame(maxWidth:.infinity) }
            Button { game.act(.call) } label: { Text(cost == 0 ? "过牌   C" : "跟注 \(cost.chips)   C").frame(maxWidth:.infinity) }.buttonStyle(ClubButton(main:true,height:46))
            Button { game.act(.raiseTo(game.amount)) } label: { Text(t.mayRaise(0) ? "\(t.price == 0 ? "下注" : "加到") \(game.amount.chips)   R" : "不可加注").frame(maxWidth:.infinity) }.disabled(!t.mayRaise(0))
            Button { game.allIn() } label: { Text("全押   A").frame(maxWidth:.infinity) }.buttonStyle(ClubButton(danger:true,height:46)).disabled(!t.mayRaise(0) && cost < player.stack)
        }.buttonStyle(ClubButton(height:46))
    }
    private var nextTitle: String {
        if t.over { return "返回首页" }
        if let seconds = game.countdown { return "下一手  \(seconds) 秒" }
        return "下一手  ␣"
    }
    var result: some View {
        HStack(spacing:14) {
            VStack(alignment:.leading,spacing:6) {
                Text(t.over ? (player.stack > 0 ? "你赢得了锦标赛" : "锦标赛出局") : (t.log.net > 0 ? "赢得 +\(t.log.net.chips)" : "本手净额 \(t.log.net.chips)"))
                    .font(.title2.bold()).foregroundStyle(Color.brass)
                Text(t.log.result).lineLimit(2).minimumScaleFactor(0.82)
                if game.settings.hints && !player.folded && t.showdown { Text(t.explanation).font(.system(size:13)).foregroundStyle(Color.smoke).lineLimit(2) }
            }
            Spacer()
            if t.config.mode != .tournament {
                if player.stack < t.config.stack {
                    Button("借筹码") { game.open(.topUp) }.buttonStyle(ClubButton())
                }
                Button("整桌结算") { game.open(.settlement) }.buttonStyle(ClubButton())
                    .help("预览所有玩家的借款、还款和实际盈亏，确认后结束牌局")
            }
            Button("回放") { game.open(.history) }.buttonStyle(ClubButton())
            if !t.over { AutoNextToggle(game:game).fixedSize() }
            Button {
                if t.over { game.home() } else { game.next() }
            } label: {
                Text(nextTitle).monospacedDigit().frame(width:108)
            }.buttonStyle(ClubButton(main:true,height:45))
                .help(t.over ? "返回首页" : "立即发下一手（空格）")
        }
    }
}

struct AutoNextToggle: View {
    @ObservedObject var game: Game
    var body: some View {
        Toggle("自动下一手", isOn:Binding(get:{ game.autoNextHand },set:{ game.setAutoNextHand($0) }))
            .toggleStyle(.switch).controlSize(.small).tint(Color.mintInk)
            .help("结算后等 \(game.nextHandDelay) 秒再发牌。按 Esc 可调整间隔。")
    }
}

struct Guide: View {
    @ObservedObject var game: Game
    @State private var tab = 0
    var current: Category? {
        game.lobby ? nil : game.table?.referenceHand
    }
    let rules = [
        ("目标","每人两张底牌。用它们和五张公共牌任意选出最强的五张，可以用零、一或两张底牌。所有对手都弃牌时你也能赢，不必亮牌。"),
        ("庄位与盲注","D 是庄位，逐手顺时针移动。左侧两位先下小盲和大盲。单挑时庄家是小盲。翻牌前由大盲左边先行动，之后每轮由庄位左边仍能行动的第一位开始。"),
        ("四轮行动","发两张底牌后是翻牌前。翻牌发三张公共牌，转牌和河牌各发一张。每轮大家跟齐或弃牌后继续。河牌圈结束，未弃牌的玩家摊牌。"),
        ("过牌与跟注  C","无需补筹码时可过牌。否则跟注补齐差额。例如你已下 50，对手加到 150，跟注需再投入 100。弃牌 F 会放弃本手，之前投入的筹码留在池中。"),
        ("加注  R","滑杆表示本轮投入的总额。加注幅度不能小于上次完整加注的幅度。半池等快捷金额按跟注后的底池计算，并限制在合法范围内。"),
        ("全押  A","投入所有剩余筹码，确认后生效。全押不足一次完整加注时，已行动玩家的加注权不一定重新开放。全押后不必再跟注也能参与对应的底池。"),
        ("边池与平分","甲全押 100，乙丙各投入 300。三人争夺 300 主池，乙丙另争 400 边池。相同的最佳五张平分该池，余下单枚按庄位左侧起顺时针分配。无人跟的部分退回。"),
        ("如何比大小","先比牌型，再比组成牌型的点数，最后按从大到小比剩下的单牌（踢脚）。只看最佳五张，花色不分大小。A 可在 A2345 中当 1，不能组成 QKA23。"),
        ("借款与破产","自由牌局和单挑中，筹码归零后开始下一手会自动借到初始额度，记一次破产。头像前每枚黑金骷髅筹码代表一次破产，超过五枚分层叠放。悬停可查次数和欠款。手动补差额只记借款。全押后要等分池结束，才知道是否输光。"),
        ("整桌结算","每手结束后可预览整桌排名。净盈亏等于当前筹码减累计借款，再减开局筹码。借款不计利息，欠款不足偿还的部分已算入本桌亏损。保存返回不结账，确认结束才会还款。"),
        ("随时离开","按 P 显示或收起牌型速查，H 查规则，Esc 暂停或返回。每步自动保存在本机。空格立即发下一手。开启自动下一手后，可在暂停设置里选择间隔，查看回放或离开游戏时倒计时停止，返回后重新计时。锦标赛每六手涨盲，出局后不能补充。")]
    var body: some View {
        VStack(spacing:13) {
            HStack { Text("新手手册").font(.title2.bold()); Spacer(); Button("关闭  H") { game.close() }.buttonStyle(ClubButton(height:31)) }
            Picker("手册",selection:$tab) { Text("牌型大小").tag(0);Text("游戏规则").tag(1) }.pickerStyle(.segmented).labelsHidden()
            if !game.lobby {
                Toggle("牌桌显示新手提示",isOn:Binding(get:{game.settings.hints},set:{ _ in game.toggle(\.hints) })).toggleStyle(.switch).controlSize(.small)
            }
            ScrollView {
                if tab == 0 {
                    Text("由强到弱  ·  同牌型看点数，花色不分大小").font(.caption).foregroundStyle(Color.smoke)
                    ForEach(Category.allCases.reversed(),id:\.rawValue) { kind in
                        VStack(alignment:.leading,spacing:6) {
                            HStack(spacing:3) {
                                Text("\(10-kind.rawValue)  \(kind.title)").font(.system(size:14,weight:.semibold));Spacer()
                                ForEach(kind.example) { CardView(card:$0,w:22) }
                            }
                            if current == kind { Text("◆ 你当前的牌型").bold().foregroundStyle(Color.brass) }
                            Text(kind.rule).foregroundStyle(Color.smoke).fixedSize(horizontal:false,vertical:true)
                        }.padding(10).background(Color.brass.opacity(current == kind ? 0.15 : 0.025),in:RoundedRectangle(cornerRadius:9))
                    }
                } else {
                    ForEach(rules.indices,id:\.self) { n in
                        VStack(alignment:.leading,spacing:6) { Text(rules[n].0).font(.headline).foregroundStyle(Color.brass);Text(rules[n].1).lineSpacing(4).fixedSize(horizontal:false,vertical:true) }.frame(maxWidth:.infinity,alignment:.leading).padding(.bottom,12)
                    }
                }
            }.textSelection(.enabled)
        }.padding(18).frame(width:320).frame(maxHeight:.infinity).background(Color.pine)
    }
}

struct Replay: View {
    @ObservedObject var game:Game
    @State private var selected = 0
    @State private var index = 0
    var stats:Stats { game.save.stats }
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text("战绩与回放").font(.title.bold())
                Spacer()
                if game.save.lastSettlement != nil {
                    Button("上桌结算单") { game.open(.lastSettlement) }.buttonStyle(ClubButton())
                }
                Button("关闭") { game.close() }.buttonStyle(ClubButton())
            }
            HStack(spacing:22) {
                Text("\(stats.hands) 手");Text("获胜 \(stats.wins*100/max(stats.hands,1))%");Text("净额 \(stats.net.chips)");Text("单手最高收池 \(stats.biggest.chips)")
            }.font(.headline).foregroundStyle(Color.brass)
            if stats.recent.isEmpty { Text("完成第一手后，这里会保存最近 40 手牌局。").padding(.vertical,40) }
            else {
                let record = stats.recent[selected]
                Picker("最近 40 手",selection:Binding(get:{ selected },set:{ index = 0; selected = $0 })) {
                    ForEach(stats.recent.indices,id:\.self) { n in
                        let r = stats.recent[n]
                        Text("\(n+1) · 第 \(r.number) 手　\(r.hole.map { $0.face+$0.pip }.joined(separator:" "))　净额 \(r.net.chips)").tag(n)
                    }
                }
                let event = record.events[min(index,record.events.count-1)]
                HStack(spacing:7) {
                    ForEach(record.hole) { CardView(card:$0,w:47,gold:true) }; Divider().frame(height:54).padding(.horizontal,12)
                    ForEach(event.board) { CardView(card:$0,w:45) };Spacer(); Text("底池 \(event.pot.chips)")
                }
                Text(event.text).font(.title3.bold()).frame(maxWidth:.infinity,alignment:.leading)
                HStack { Button("上一步") { index -= 1 }.disabled(index == 0); Slider(value:Binding(get:{Double(index)},set:{index = Int($0)}),in:0...Double(record.events.count-1)); Button("下一步") { index += 1 }.disabled(index >= record.events.count-1) }.buttonStyle(ClubButton())
                ScrollView { Text(record.result).frame(maxWidth:.infinity,alignment:.leading).lineSpacing(6) }.frame(height:82)
            }
        }.frame(width:560)
    }
}
