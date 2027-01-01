import SwiftUI

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
@main struct Midnight: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var game = Game(file:URL.applicationSupportDirectory.appending(path:"MidnightPoker/table.json"))
    var body: some Scene {
        Window("午夜牌局 · Midnight Poker",id:"table") { Club(game:game) }
            .defaultSize(width:1180,height:785).windowResizability(.contentMinSize)
            .commands {
                CommandGroup(replacing:.help) {
                    Button("规则与牌型") { game.open(.rules) }.keyboardShortcut("/",modifiers:.command)
                        .disabled(game.panel != nil)
                }
                CommandMenu("牌局") {
                    Button("选择场景…") { game.open(.venues) }.disabled(game.panel != nil)
                    Button(game.referenceVisible ? "收起牌型速查" : "显示牌型速查") { game.toggleReference() }
                        .disabled(game.lobby || game.panel != nil)
                    Button("战绩与回放") { game.open(.history) }.disabled(game.panel != nil)
                    Button("暂停与设置") { game.open(.pause) }.disabled(game.lobby || game.panel != nil)
                    Divider()
                    Button("弃牌") { game.act(.fold) }.disabled(!game.ourTurn)
                    Button("过牌或跟注") { game.act(.call) }.disabled(!game.ourTurn)
                    Button("加注") { game.act(.raiseTo(game.amount)) }.disabled(!game.ourTurn || game.table?.mayRaise(0) != true)
                    Button("全押…") { game.allIn() }.disabled(!game.ourTurn)
                }
            }
    }
}
