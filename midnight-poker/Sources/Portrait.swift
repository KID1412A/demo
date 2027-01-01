import SwiftUI

extension Color {
    init(rgb x: Int) {
        self.init(.sRGB,red:Double((x>>16)&255)/255,green:Double((x>>8)&255)/255,blue:Double(x&255)/255,opacity:1)
    }
    static let brass = Color(rgb:0xF3CA80), pearl = Color(rgb:0xFFF3D8), smoke = Color(rgb:0xA9BEB9)
    static let pine = Color(rgb:0x102725), midnight = Color(rgb:0x071415), mintInk = Color(rgb:0x70E3BA)
}

// Screen-printed, layered illustrations in a 240 unit circular frame.
struct Portrait: View {
    let id: Int
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x:size.width/240,y:size.height/240)
            let ink = 0x121A24, ivory = 0xFFF0CD, gold = 0xF2B955
            let colors = [0x32766B,0x26776E,0x496E96,0xA36857,0x286781,0x953E38,0x506095,0x744761,0x526B50]
            let base = [0x483942,0xE2682C,0x7189A2,0xEFE6D2,0x6CAABB,0xDB8430,0xD8AA69,0x303449,0xB97648][id]
            let light = [0x70606C,0xFEA741,0xB5CFE3,0xFFF7E2,0xA8DDE0,0xFFC358,0xFFDF9C,0x565372,0xF4BE77][id]
            let coat = [0x22334A,0x391C25,0x18293E,0x1B3837,0x152842,0x611F27,0x263255,0x32223E,0x26423B][id]
            func oval(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ c:Int) {
                context.fill(Path(ellipseIn:CGRect(x:x,y:y,width:w,height:h)),with:.color(Color(rgb:c)))
            }
            func shape(_ c:Int,_ pts:[Double],_ flip:Bool = false) {
                var p = Path()
                for k in stride(from:0,to:pts.count,by:2) {
                    let q = CGPoint(x:flip ? 240-pts[k] : pts[k],y:pts[k+1]); if k == 0 {p.move(to:q)} else {p.addLine(to:q)}
                }
                p.closeSubpath(); context.fill(p,with:.color(Color(rgb:c)))
            }
            func sides(_ c:Int,_ pts:[Double]) { shape(c,pts); shape(c,pts,true) }
            func dots(_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ c:Int) { oval(x,y,w,h,c); oval(240-x-w,y,w,h,c) }
            let disc = Path(ellipseIn:CGRect(x:0,y:0,width:240,height:240))
            context.clip(to:disc)
            context.fill(disc,with:.radialGradient(Gradient(colors:[Color(rgb:colors[id]),Color(rgb:colors[id]),.midnight]),center:CGPoint(x:104,y:95),startRadius:0,endRadius:155))
            for n in 0..<30 {
                let a = Double(n) * .pi / 15
                var ray = Path(); ray.move(to:CGPoint(x:120,y:120)); ray.addLine(to:CGPoint(x:120+cos(a)*120,y:120+sin(a)*120))
                context.stroke(ray,with:.color(.pearl.opacity(0.09)),lineWidth:2)
            }
            if id == 5 {
                for i in 0..<17 { let a = Double(i)*2*Double.pi/17; oval(91+sin(a)*64,86+cos(a)*62,58,63,i%2==0 ? 0x8E341E : 0xAC4220) }
                oval(38,36,164,159,0x882E1B)
            }
            // Tailored lapels, shirt and bow tie.
            oval(12,163,216,159,coat)
            shape(ivory,[79,166,161,166,120,240]); sides(0x0B1723,[37,192,85,163,116,236,70,216,77,207])
            sides(gold,[48,185,80,168,107,214,79,172]); dots(71,209,6,6,gold)
            sides(id == 1 ? gold : 0xB43639,[120,191,96,181,96,204]); oval(114,186,12,13,0x741E28)
            switch id {
            case 4: // Shark: swept fin, wide grin, gills
                shape(base,[76,90,87,51,71,18,116,31,156,68,194,92,213,144,174,156,120,187,56,156,26,131,52,105])
                shape(light,[88,50,73,21,107,34,148,71,93,95,41,125,68,83]); shape(ivory,[42,128,95,115,187,119,196,140,152,174,113,184,77,161])
                shape(ink,[61,134,110,144,177,125,150,157,116,165,90,156])
                for k in 0..<6 { let x = 76.0+14*Double(k); let y = 138.0-Double(abs(k-2))*2; shape(0xFFFFFF,[x,y,x+12,y,x+8,y+13]) }
                sides(ink,[59,91,99,105,81,110,69,104]); dots(76,100,6,5,gold)
                for k in 0...2 { let x = Double(k*6); shape(0x315271,[174+x,94,178+x,109,175+x,114]) }
            case 6: // Owl: feather tufts, layered facial discs
                oval(51,53,138,130,base); sides(0x6C402A,[40,37,117,68,120,109,63,118]); sides(light,[44,44,93,71,67,78]); dots(48,70,79,93,ivory)
                dots(55,76,64,64,0x754026); dots(60,81,54,54,gold); dots(68,86,39,44,ink); dots(77,91,12,12,ivory)
                sides(0x553229,[47,64,105,82,120,102,80,84]); shape(0xBD571D,[106,133,120,117,134,133,120,158]); shape(gold,[106,133,120,117,120,158])
                sides(0x744B38,[86,151,104,156,104,167]); dots(34,126,12,20,gold)
            default:
                if id == 8 {
                    sides(0xF3D7A4,[99,76,72,52,71,18,63,28,64,44,44,29,48,48,77,65,76,87]); sides(base,[84,89,28,63,38,93,70,115]); sides(0x643731,[73,94,39,73,49,92])
                } else if [0,3,5].contains(id) {
                    dots(43,40,56,56,ink); dots(53,50,37,37,id == 5 ? gold : 0x865666)
                } else {
                    sides(id == 7 ? ink : base,[53,111,45,24,75,40,103,73]); sides(ink,[58,86,53,35,89,71]); sides(0xA85A4A,[64,73,59,48,81,74])
                }
                if [1,2,8].contains(id) {
                    sides(base,[120,51,84,57,49,94,56,107,30,127,64,138,55,147,120,181])
                    shape(light,[120,51,83,58,56,91,103,113,120,169]); sides(ivory,[42,129,81,113,120,145,120,180,64,145,73,137])
                    if id == 2 { sides(0x35455B,[120,53,85,61,120,108]); sides(light,[54,100,77,80,108,110,71,106]) }
                    if id == 8 { dots(78,76,9,8,ivory); dots(90,64,6,6,ivory) }
                } else {
                    oval(46,53,148,120,base); oval(64,57,105,100,light); oval(74,105,92,74,base)
                }
                if id == 3 { dots(58,83,50,53,ink); dots(70,93,30,30,ivory) }
                if id == 0 { sides(ink,[48,96,87,81,120,110,84,132,54,117]); sides(ivory,[45,89,87,73,111,95,80,88]) }
                if id == 5 || id == 7 { sides(ink,[60,82,105,97,104,105,79,98]); dots(38,116,12,18,gold) }
                if id == 3 || id == 6 { dots(76,98,21,22,ink) }
                else { sides(ink,[64,96,103,103,99,114,83,117,70,110]); dots(78,101,17,13,id == 7 ? 0x80F5BB : gold); dots(84,102,7,12,ink) }
                dots(80,102,5,5,0xFFFFFF)
                let muzzle = id == 7 ? 0x817897 : ivory
                dots(84,130,39,33,muzzle); oval(97,148,46,20,muzzle)
                shape(ink,[102,132,110,127,130,127,138,132,120,149]); oval(109,131,12,3,0x736472)
                shape(ink,[119,144,121,144,122,153,137,150,129,156,120,155,108,158,101,154,118,153]); dots(90,142,4,4,0x634442); dots(97,146,3,3,0x634442)
                if id == 0 || id == 1 {
                    let hat = id == 0 ? 0x182333 : 0x532D38
                    shape(hat,[66,68,82,25,113,21,137,26,161,20,178,68]); shape(id == 0 ? 0x2D4157 : 0x77404A,[83,28,118,32,106,69,69,66]); shape(gold,[70,51,172,43,176,56,67,66]); shape(ink,[27,70,89,59,195,47,211,55,165,69,63,79,26,75]); shape(0xB83D35,[155,55,162,31,175,18,179,29])
                }
                if id == 2 || id == 5 {
                    let rim = Path(ellipseIn:CGRect(x:133,y:86,width:46,height:46)); context.stroke(rim,with:.color(.brass),lineWidth:4)
                    shape(gold,[174,119,179,117,193,159,190,159]); shape(ivory,[139,105,149,93,157,92,140,111])
                }
                if id == 7 { shape(gold,[111,71,120,56,129,71,120,88]); shape(0x54C9A5,[115,71,120,63,125,71,120,81]) }
            }
            context.stroke(disc,with:.color(.brass.opacity(0.8)),lineWidth:8)
        }.aspectRatio(1,contentMode:.fit).accessibilityHidden(true)
    }
}
