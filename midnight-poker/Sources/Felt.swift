import SwiftUI
import SpriteKit

private struct Rail: View {
    let venue: Venue
    var body: some View {
        let finish = venue.finish
        let edge = RoundedRectangle(cornerRadius:207,style:.circular)
        ZStack {
            edge.fill(LinearGradient(colors:finish.wood,startPoint:.topLeading,endPoint:.bottomTrailing))
                .overlay(Grain().scaleEffect(x:4,y:1).clipShape(edge)).shadow(color:.black.opacity(0.8),radius:18,y:12)
            edge.strokeBorder(Color.brass.opacity(0.67),lineWidth:1.5)
            edge.inset(by:8).fill(LinearGradient(colors:finish.cushion,startPoint:.top,endPoint:.bottom))
            if venue == .ocean {
                edge.inset(by:18).stroke(Color(rgb:0xE2AF70),style:StrokeStyle(lineWidth:10,dash:[6,3]))
                edge.inset(by:18).stroke(Color.pearl.opacity(0.64),lineWidth:1.3)
            } else {
                edge.inset(by:15).stroke(venue == .yacht ? Color.midnight.opacity(0.55) : Color.brass.opacity(0.48),style:StrokeStyle(lineWidth:1,dash:[4,5]))
            }
            edge.inset(by:30).fill(RadialGradient(colors:finish.cloth,center:.center,startRadius:16,endRadius:465))
                .overlay(Grain().clipShape(edge.inset(by:30)))
            edge.inset(by:30).stroke(.black.opacity(0.45),lineWidth:7).blur(radius:4)
            edge.inset(by:29).stroke(Color.brass.opacity(0.7),lineWidth:1.5)
            edge.inset(by:57).strokeBorder(Color.pearl.opacity(0.2),lineWidth:1)
            HStack(spacing:34) { ForEach(["suit.spade.fill","suit.heart.fill","suit.club.fill","suit.diamond.fill"],id:\.self) { name in Image(systemName:name) } }.font(.system(size:34)).foregroundStyle(Color.pearl.opacity(0.05)).offset(y:100)
        }.frame(width:997,height:414)
    }
}
// A solid acrylic blind button sits on the felt, separate from the player's wager.
private struct BlindButton: View {
    let small: Bool
    let player: String
    let amount: Int
    private var title: String { small ? "小盲" : "大盲" }
    private var caption: String { "\(player) · \(title)（\(small ? "SB" : "BB")）· 本手盲注额 \(amount.chips)" }
    private var ink: Color { small ? .white : Color(rgb:0x47210D) }
    private var face: [Color] {
        small ? [Color(rgb:0x2686D1), Color(rgb:0x104D9A), Color(rgb:0x09396C)]
              : [Color(rgb:0xFFE292), Color(rgb:0xFFB04F), Color(rgb:0xF78B2B)]
    }
    var body: some View {
        ZStack {
            Ellipse().fill(small ? Color(rgb:0x061B3B) : Color(rgb:0x843610))
                .offset(y:4).shadow(color:.black.opacity(0.68),radius:3,x:1,y:3)
            Ellipse().fill(LinearGradient(colors:face,startPoint:.topLeading,endPoint:.bottomTrailing))
            Ellipse().strokeBorder(.white.opacity(0.85),lineWidth:1.6)
            Ellipse().inset(by:3.4).strokeBorder(ink.opacity(0.58),lineWidth:0.9)
            VStack(spacing:-3) {
                Text(small ? "SB" : "BB").font(.system(size:20,weight:.black,design:.rounded))
                Text(title).font(.system(size:12,weight:.bold))
            }.foregroundStyle(ink).fixedSize()
        }.frame(width:52,height:43).contentShape(Ellipse())
            .accessibilityElement(children:.ignore).accessibilityLabel(caption).help(caption)
    }
}

private struct SeatView: View {
    let t: Table
    let i: Int
    let deal: Int
    let point: CGPoint
    let instant: Bool
    var player: Seat { t.players[i] }
    var hasChips: Bool { (player.funding?.bankruptcies ?? 0) > 0 }
    var layered: Bool { (player.funding?.bankruptcies ?? 0) > 5 }
    var portraitSize: CGFloat { hasChips ? (hero ? 68 : 51) - (layered ? 4 : 0) : (hero ? 78 : 66) }
    var cardWidth: CGFloat {
        let normal: CGFloat = hero ? 63 : (up ? 39 : 33)
        return hasChips ? min(normal, (hero ? 49 : 34) - (layered ? 3 : 0)) : normal
    }
    var playerHelp: String {
        let title = player.name + " · " + player.style
        guard let row = t.balance(i) else { return title }
        let account = row.funding
        let since = t.migratedFromHand.map { "（旧桌从第 \($0) 手起）" } ?? ""
        return title + "\n破产 \(account.bankruptcies) 次 · 累计借款 \(account.borrowed.chips)" +
            "\n起点 \(account.opening.chips) · 已结算净盈亏 \(row.netText)" + since
    }
    var winner: Bool { t.finished && t.won[i] > 0 }
    var lit: Bool { t.actor == i || winner }
    var hero: Bool { i == 0 }
    var up: Bool { hero || (t.showing && player.live) }
    var best: [Card] { winner && t.showdown ? Hand.best(player.hole + t.board).cards : [] }
    var tag: String {
        if player.hole.isEmpty { return "已淘汰" }
        if winner { return "+" + t.won[i].chips }
        if t.actor == i { return hero ? "轮到你了" : "思考中…" }
        if t.showdown && player.live { return Hand.best(player.hole+t.board).kind.title }
        return player.label
    }
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:hero ? 8 : 2) {
                Portrait(id:player.id).frame(width:portraitSize,height:portraitSize)
                    .overlay(Circle().stroke(lit ? Color.brass : Color.black.opacity(0.42),lineWidth:lit ? 3 : 2).padding(-2))
                    .shadow(color:lit ? .brass.opacity(0.7) : .black.opacity(0.5),radius:lit ? 10 : 3)
                    .overlay(alignment:.topLeading) {
                        if t.dealer == i { Text("D").font(.system(size:13,weight:.black,design:.serif)).foregroundStyle(Color.midnight).frame(width:24,height:24).background(Color.pearl,in:Circle()).shadow(radius:2).offset(x:-4,y:hasChips ? 0 : -3) }
                    }
                HStack(spacing:up ? 3 : -11) {
                    ForEach(player.hole.indices,id:\.self) { k in
                        let card = player.hole[k]
                        CardView(card:up ? card : nil,w:cardWidth,gold:best.contains(card))
                            .rotationEffect(.degrees(up ? 0 : (k == 0 ? -10 : 9)))
                            .modifier(Deal(from:CGPoint(x:550-point.x,y:183-point.y),delay:Double(i + k*t.players.count)*0.04,instant:instant || t.board.count > 0 || t.finished))
                            .id("\(deal)-\(i)-\(k)")
                    }
                }
            }.frame(height:hasChips ? (hero ? 72 : 52) - (layered ? 4 : 0) : (hero ? 90 : 70))
                .opacity(player.folded || player.hole.isEmpty ? 0.48 : 1)
            // Keep the total seat height unchanged, including the action label.
            if hasChips { Color.clear.frame(height:layered ? 28 : 24) }
            HStack(spacing:6) {
                Text(player.name).fontWeight(.semibold)
                Text(player.stack.chips).foregroundStyle(Color.brass).monospacedDigit().fontWeight(.bold)
            }.font(.system(size:hero ? 16 : 14)).opacity(player.folded ? 0.7 : 1)
                .lineLimit(1).minimumScaleFactor(0.70).padding(.horizontal,6)
                .frame(width:hero ? 185 : 158,height:27)
                .background(Color.midnight,in:RoundedRectangle(cornerRadius:13))
                .overlay(RoundedRectangle(cornerRadius:13).stroke(Color.brass.opacity(lit ? 1 : 0.36)))
                .padding(.vertical,hasChips ? 4 : 0).offset(y:hasChips ? 1 : -2)
            Text(tag).font(.system(size:13,weight:.bold)).foregroundStyle(lit ? Color.midnight : Color.pearl)
                .lineLimit(1).padding(.horizontal,8).frame(height:hasChips ? 18 : 20)
                .background(lit ? Color.brass : .black.opacity(tag.isEmpty ? 0 : 0.58),in:Capsule())
        }.help(playerHelp)
    }
}
private struct Deal: ViewModifier {
    let from: CGPoint, delay: Double, instant: Bool
    @State private var arrived = false
    func body(content: Content) -> some View {
        content.opacity(arrived || instant ? 1 : 0).offset(x:arrived || instant ? 0 : from.x,y:arrived || instant ? 0 : from.y)
            .onAppear { if instant { arrived = true } else { withAnimation(.easeOut(duration:0.22).delay(delay)) { arrived = true } } }
    }
}
private struct Community: View {
    let t:Table
    let instant:Bool
    var winners: Set<Card> {
        guard t.showdown else { return [] }
        return Set(t.players.indices.filter { t.won[$0]>0 }.flatMap { Hand.best(t.players[$0].hole + t.board).cards })
    }
    var body: some View {
        VStack(spacing:10) {
            HStack(spacing:9) {
                ZStack { ForEach(0..<3) { k in Chip().frame(width:23,height:23).offset(y:CGFloat(-k*3)) } }
                Text("底池").font(.system(size:14,weight:.medium));Text(t.pot.chips).font(.system(size:22,weight:.bold,design:.rounded)).monospacedDigit()
            }.padding(.horizontal,17).frame(height:38).background(.black.opacity(0.32),in:Capsule())
            HStack(spacing:9) {
                ForEach(0..<5) { k in
                    if k < t.board.count {
                        CardView(card:t.board[k],w:64,gold:winners.contains(t.board[k]))
                            .transition(.asymmetric(insertion:.scale(scale:0.04,anchor:.leading).combined(with:.opacity),removal:.opacity))
                    } else {
                        RoundedRectangle(cornerRadius:7).fill(.black.opacity(0.06)).frame(width:64,height:89)
                            .overlay(RoundedRectangle(cornerRadius:7).stroke(Color.pearl.opacity(0.25),style:StrokeStyle(lineWidth:1,dash:[5,4])))
                            .overlay(Image(systemName:"suit.spade.fill").foregroundStyle(Color.pearl.opacity(0.11)).font(.title))
                    }
                }
            }.animation(instant ? nil : .easeInOut(duration:0.25),value:t.board)
            HStack { Text(t.stage).fontWeight(.bold); if !t.finished { Text("·");Text(t.log.events.last?.text ?? "").lineLimit(1) } }
                .foregroundStyle(Color.pearl).font(.system(size:15)).lineLimit(1).minimumScaleFactor(0.76)
                .frame(width:210,height:22)
        }
    }
}
struct Felt: View {
    @ObservedObject var game: Game
    let t: Table
    @State private var scene = ChipScene(size:CGSize(width:1100,height:535))
    @State private var delivery: LifeDelivery?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    private var counts: [Int] { t.players.map { $0.funding?.bankruptcies ?? 0 } }
    static func positions(_ count:Int) -> [CGPoint] {
        let l = [CGPoint(x:178,y:417),CGPoint(x:94,y:257),CGPoint(x:217,y:87),CGPoint(x:431,y:66)]
        let left: [CGPoint]
        switch count {
        case 2: left = []
        case 3,4: left = [CGPoint(x:120,y:232)]
        case 5,6: left = [CGPoint(x:113,y:336),CGPoint(x:248,y:82)]
        case 7,8: left = Array(l.prefix(3))
        default: left = l
        }
        let middle = count.isMultiple(of:2) ? [CGPoint(x:550,y:66)] : []
        return [CGPoint(x:550,y:451)] + left + middle + left.reversed().map { CGPoint(x:1100-$0.x,y:$0.y) }
    }
    // Use the same table coordinates as the seats. Leave a lane for the bet
    // and the post-hand speech bubble, including four seats across the top.
    static func blindPoint(_ p:CGPoint) -> CGPoint {
        if p.x == 550 {
            return p.y > 250 ? CGPoint(x:412,y:350) : CGPoint(x:438,y:139)
        }
        let inward: CGFloat = p.x < 550 ? 1 : -1
        if p.y < 125 {
            if abs(p.x-550) < 200 { return CGPoint(x:p.x-61*inward,y:157) }
            return CGPoint(x:p.x+86*inward,y:178)
        }
        if p.y > 400 { return CGPoint(x:p.x+106*inward,y:329) }
        return CGPoint(x:p.x+112*inward,y:p.y+39)
    }
    static func betPoint(_ p:CGPoint) -> CGPoint {
        if p.x == 550 { return CGPoint(x:p.y > 250 ? 682 : 666,y:p.y > 250 ? 358 : 144) }
        if p.y < 125 { return CheerBubble.topAnchor(p) }
        return CGPoint(x:p.x+(p.x<550 ? 143 : -143),y:p.y-20)
    }
    var body: some View {
        GeometryReader { g in
            let points = Self.positions(t.players.count)
            let racks = points.indices.map { LifeRack(count:t.players[$0].funding?.bankruptcies ?? 0,seat:points[$0],hero:$0 == 0) }
            let scale = min(g.size.width/1100,g.size.height/535)
            let instant = game.reduce || game.settings.fast || game.rushing
            ZStack {
                Rail(venue:game.venue).position(x:550,y:268)
                Community(t:t,instant:instant).position(x:550,y:252)
                ForEach(t.players.indices,id:\.self) { i in
                    let seat = SeatView(t:t,i:i,deal:game.dealID,point:points[i],instant:instant)
                    seat.position(points[i])
                    if racks[i].count > 0 {
                        LifeMarkers(rack:racks[i],landing:delivery?.seats.contains(i) == true,detail:seat.playerHelp)
                    }
                    if i == t.sb || i == t.bb {
                        BlindButton(small:i == t.sb,player:t.players[i].name,amount:i == t.sb ? t.small : t.big)
                            .position(Self.blindPoint(points[i]))
                    }
                    if !t.finished && t.players[i].bet > 0 {
                        HStack(spacing:5) { Chip(tint:.teal).frame(width:17,height:17); Text(t.players[i].bet.chips).font(.system(size:13,weight:.semibold)).monospacedDigit() }
                            .padding(.horizontal,6).padding(.vertical,3).background(.black.opacity(0.47),in:Capsule()).position(Self.betPoint(points[i]))
                    }
                }
                if t.finished {
                    ForEach(t.players.indices, id: \.self) { i in
                        if let message = game.cheers[i] {
                            CheerBubble(message: message, index: i, seat: points[i], reduced: game.reduce)
                        }
                    }
                }
                if !instant && game.flight != nil {
                    SpriteView(scene:scene,preferredFramesPerSecond:30,options:[.allowsTransparency,.ignoresSiblingOrder,.shouldCullNonVisibleNodes])
                        .frame(width:1100,height:535).allowsHitTesting(false)
                        .task(id:game.flight?.id) {
                            guard let flight = game.flight else { return }
                            scene.fly(flight,points:points,pot:CGPoint(x:550,y:183))
                            try? await Task.sleep(for:.milliseconds(550))
                            if game.flight?.id == flight.id { game.flight = nil }
                        }
                }
                if let delivery {
                    TimelineView(.animation) { frame in
                        let elapsed = frame.date.timeIntervalSince(delivery.started)
                        ForEach(delivery.seats,id:\.self) { i in
                            if racks.indices.contains(i) {
                                let size = racks[i].chipSize
                                SkullChip().frame(width:size.width,height:size.height)
                                    .shadow(color:.black.opacity(0.55),radius:3,y:4)
                                    .position(delivery.position(at:elapsed,to:racks[i].arrival))
                            }
                        }
                    }.allowsHitTesting(false)
                }
            }.frame(width:1100,height:535).scaleEffect(scale).position(x:g.size.width/2,y:g.size.height/2)
        }
        .onChange(of:counts) { before,after in
            guard game.panel == nil, !game.lobby,
                  let event = LifeDelivery(previous:before,current:after,fast:game.settings.fast) else {
                delivery = nil
                return
            }
            if reducedMotion || game.reduce { game.chipSound() }
            else { delivery = event }
        }
        .onChange(of:game.panel) { _,panel in if panel != nil { delivery = nil } }
        .task(id:delivery?.id) {
            guard let event = delivery else { return }
            do {
                try await Task.sleep(for:.seconds(event.duration))
                guard delivery?.id == event.id else { return }
                game.chipSound()
                try await Task.sleep(for:.milliseconds(160))
                if delivery?.id == event.id { delivery = nil }
            } catch { return }
        }
    }
}
