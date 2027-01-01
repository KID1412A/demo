import SwiftUI

struct Club: View {
    @ObservedObject var game: Game
    @State private var monitor: Any?
    @State private var minimized = false
    var modal: Bool { game.panel != nil && game.panel != .rules }
    var body: some View {
        ZStack {
            Color.midnight.ignoresSafeArea()
            HStack(spacing:0) {
                VStack(spacing:0) {
                    Header(game:game)
                    if !game.warning.isEmpty { Text(game.warning).foregroundStyle(.orange).padding(5) }
                    if game.lobby {
                        Lobby(game:game)
                            .background(Backdrop(venue:game.venue,motion:game.ambient && game.panel == nil,lobby:true))
                    }
                    else if let t = game.table {
                        Felt(game:game,t:t)
                            .background(Backdrop(venue:game.venue,motion:game.ambient && game.panel == nil,lobby:false))
                        if game.referenceVisible && game.panel != .rules {
                            QuickReference(current: t.referenceHand, close: game.toggleReference)
                        }
                        ActionBar(game:game,t:t)
                    }
                }.disabled(game.panel != nil).accessibilityHidden(game.panel != nil)
                if game.panel == .rules { Guide(game:game).transition(.move(edge:.trailing)) }
            }
            if modal {
                Color.black.opacity(0.64).ignoresSafeArea().onTapGesture { game.close() }
                Group {
                    if game.panel == .lastSettlement, let report = game.save.lastSettlement {
                        SettlementView(game:game,report:report)
                    } else if (game.panel == .settlement || game.panel == .settleAndReplace),
                              let report = game.table?.settlement {
                        SettlementView(game:game,report:report)
                    } else if game.panel == .venues { VenuePicker(game:game) }
                    else if game.panel == .history { Replay(game:game) }
                    else { menu.frame(width:340) }
                }.padding(28).background(Color.pine,in:RoundedRectangle(cornerRadius:23))
                    .overlay(RoundedRectangle(cornerRadius:23).stroke(Color.brass.opacity(0.34))).shadow(color:.black.opacity(0.66),radius:25,y:8)
            }
        }.foregroundStyle(Color.pearl).preferredColorScheme(.dark)
        .frame(minWidth:980,minHeight:695)
        .onAppear {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak game] event in
                guard let game, event.modifierFlags.intersection([.command,.control,.option]).isEmpty,
                      !(event.window?.firstResponder is NSTextView && event.keyCode != 53),
                      let key = event.charactersIgnoringModifiers?.lowercased() else { return event }
                if event.isARepeat && ["a","c","r","h","p","s","f"," "].contains(key) { return nil }
                return game.key(key) ? nil : event
            }
        }.onDisappear { if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil } }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in
            game.setForeground(false)
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            game.setForeground(!minimized)
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.willMiniaturizeNotification)) { note in
            guard (note.object as? NSWindow)?.canBecomeMain == true else { return }
            minimized = true
            game.setForeground(false)
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didDeminiaturizeNotification)) { note in
            guard (note.object as? NSWindow)?.canBecomeMain == true else { return }
            minimized = false
            game.setForeground(NSApp.isActive)
        }
    }
    @ViewBuilder var menu: some View {
        VStack(alignment:.leading,spacing:17) {
            switch game.panel {
            case .pause:
                Text("牌局已暂停").font(.title.bold())
                Toggle("新手辅助",isOn:setting(\.hints));Toggle("快速发牌",isOn:setting(\.fast));Toggle("游戏音效",isOn:setting(\.audio))
                Divider()
                AutoNextToggle(game:game)
                Picker("发牌间隔",selection:Binding(get:{ game.nextHandDelay },set:{ game.setNextHandDelay($0) })) {
                    ForEach(Game.nextHandDelays,id:\.self) { seconds in
                        Text("\(seconds) 秒").tag(seconds)
                    }
                }.pickerStyle(.segmented)
                Divider()
                if let t = game.table, t.config.mode != .tournament {
                    Button { game.open(.settlement) } label: {
                        Text(t.finished ? "结束牌局并结算" : "本手结束后可整桌结算").frame(maxWidth:.infinity)
                    }.disabled(!t.finished)
                }
                Button { game.home() } label: { Text("保存并返回首页").frame(maxWidth:.infinity) }
                Button { game.close() } label: { Text("继续游戏").frame(maxWidth:.infinity) }.buttonStyle(ClubButton(main:true))
            case .confirm:
                Text("确定全押？").font(.title.bold())
                Text("投入剩余的 \(game.table?.players[0].stack.chips ?? "") 筹码，确认后不能撤回。")
                buttons("确认全押") { game.allIn(true) }
            case .replace:
                Text("重新开桌？").font(.title.bold());Text("上次牌局尚未结束。开新桌将替换进度，已完成的战绩会保留。")
                buttons("开新桌") { game.begin() }
            case .topUp:
                if let t = game.table, let row = t.balance(0) {
                    let loan = t.config.stack - row.stack
                    Text("借入 \(loan.chips) 筹码？").font(.title.bold())
                    Text("补至 \(t.config.stack.chips)，累计借款将为 \((row.funding.borrowed + loan).chips)。结束本桌时统一还款。")
                    Text(row.stack == 0 ? "本次记破产 1 次，添一枚骷髅筹码。" : "只借差额，不增加骷髅筹码。").foregroundStyle(Color.brass)
                    if !game.warning.isEmpty { Text(game.warning).foregroundStyle(.orange) }
                    buttons("确认借入") { game.refill() }
                }
            default: EmptyView()
            }
        }.buttonStyle(ClubButton()).toggleStyle(.switch).tint(Color.mintInk)
    }
    func setting(_ key:WritableKeyPath<Options,Bool>) -> Binding<Bool> {
        Binding(get:{ game.settings[keyPath:key] },set:{ _ in game.toggle(key) })
    }
    func buttons(_ title:String,_ action:@escaping ()->Void) -> some View {
        HStack { Button("取消") { game.close() };Spacer(); Button(title,action:action).buttonStyle(ClubButton(main:true)) }
    }
}
