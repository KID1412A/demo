import SwiftUI

struct SettlementView: View {
    @ObservedObject var game: Game
    let report: TableSettlement
    private var receipt: Bool { game.panel == .lastSettlement }
    private var replacing: Bool { game.panel == .settleAndReplace }

    private var heading: String {
        if receipt { return "整桌结算单" }
        return replacing ? "原牌桌结算预览" : "整桌结算预览"
    }

    var body: some View {
        VStack(alignment:.leading, spacing:12) {
            HStack(alignment:.firstTextBaseline) {
                Text(heading).font(.title.bold())
                Text("\(report.mode.rawValue) · 已记账 \(report.hands) 手").foregroundStyle(Color.smoke)
                Spacer()
                if let me = report.rows.first(where: { $0.id == 0 }) {
                    Text("你的净盈亏  \(me.netText)").font(.title3.bold()).foregroundStyle(netColor(me.net))
                }
            }
            if let first = report.migratedFromHand {
                Text("旧桌从第 \(first) 手起记账，起点为接续时的余额。此前的借款、破产次数和盈亏不追溯。")
                    .foregroundStyle(Color.brass)
            }
            HStack(spacing:24) {
                Text("累计借款  \(report.totalBorrowed.chips)")
                Text((receipt ? "实际还款  " : "预计还款  ") + report.totalRepaid.chips)
                Text("不足偿还  \(report.totalShortfall.chips)")
            }.font(.headline).foregroundStyle(Color.brass)
            HStack(spacing:0) {
                field("名次",34); field("牌手",80,.leading).padding(.leading,12); field("破产次数",46)
                field("起点筹码",94); field("桌面筹码",98); field("累计借款",98)
                field(receipt ? "实际还款" : "预计还款",98); field("还后剩余",98)
                field("未还",94); field("净盈亏 ↓",110)
            }.foregroundStyle(Color.smoke).padding(.vertical,4)
            VStack(spacing:2) {
                ForEach(report.rows) { player in
                    row(player)
                }
            }
            Text("净盈亏 = 桌面筹码 − 累计借款 − 起点筹码。未还部分已计入亏损，不带到下一桌。")
                .foregroundStyle(Color.smoke)
            if replacing && game.table?.finished == false {
                Text("开新桌将放弃未完成的这一手，已投入的筹码按退回计算，不计本手输赢。")
                    .foregroundStyle(Color.brass)
            }
            if !game.warning.isEmpty { Text(game.warning).foregroundStyle(.orange) }
            HStack {
                if receipt {
                    Text("已结清 · 单手战绩不重复扣款").foregroundStyle(Color.smoke)
                    Spacer()
                    Button("关闭") { game.close() }.buttonStyle(ClubButton(main:true))
                } else {
                    Button(replacing ? "取消" : "继续牌局") { game.close() }.buttonStyle(ClubButton())
                    Spacer()
                    Text("确认后本桌将结束，不能续玩。").foregroundStyle(Color.smoke)
                    Button(replacing ? "结算并开新桌" : "确认结算并结束") { game.finishTable() }
                        .buttonStyle(ClubButton(main:true,height:42))
                }
            }
        }.frame(width:862).monospacedDigit()
    }

    private func field(_ text: String, _ width: CGFloat, _ alignment: Alignment = .trailing) -> some View {
        Text(text).lineLimit(1).minimumScaleFactor(0.7).frame(width:width,alignment:alignment).help(text)
    }
    private func netColor(_ n: Int) -> Color {
        n > 0 ? Color.mintInk : (n < 0 ? Color(rgb:0xFFAA8F) : Color.pearl)
    }
    private func row(_ p: PlayerBalance) -> some View {
        let rank = report.rank(p)
        return HStack(spacing:0) {
            field(String(rank),34).foregroundStyle(rank == 1 ? Color.brass : Color.smoke)
            HStack(spacing:5) {
                Portrait(id:p.id).frame(width:28,height:28)
                Text(p.name).fontWeight(.semibold)
            }.padding(.leading,12).frame(width:92,alignment:.leading)
            field(String(p.funding.bankruptcies),46)
            field(p.funding.opening.chips,94)
            field(p.stack.chips,98)
            field(p.funding.borrowed.chips,98)
            field(p.repayment.chips,98)
            field(p.residual.chips,98)
            field(p.shortfall.chips,94).foregroundStyle(p.shortfall > 0 ? Color.brass : Color.smoke)
            field(p.netText,110).fontWeight(.bold).foregroundStyle(netColor(p.net))
        }.frame(height:36).background(Color.brass.opacity(p.id == 0 ? 0.14 : 0.035),in:RoundedRectangle(cornerRadius:7))
            .accessibilityElement(children:.ignore)
            .accessibilityLabel("第\(rank)名，\(p.name)，破产\(p.funding.bankruptcies)次，起点\(p.funding.opening)，桌面筹码\(p.stack)，借款\(p.funding.borrowed)，还款\(p.repayment)，还后剩余\(p.residual)，未还\(p.shortfall)，净盈亏\(p.netText)")
    }
}
