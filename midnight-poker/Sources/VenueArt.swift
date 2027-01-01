import SwiftUI

/// Only the transparent layer ticks. A redraw never advances the poker game.
struct VenueArt: View {
    let venue: Venue
    let motion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            Canvas { context,size in
                Panorama(context,size).still(venue)
            }
            if motion && !reduceMotion && phase == .active {
                TimelineView(.animation(minimumInterval:1.0/18.0)) { tick in
                    Details(venue:venue, time:tick.date.timeIntervalSinceReferenceDate)
                }
            } else {
                Details(venue:venue,time:0)
            }
            Grain().opacity(0.55)
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    struct Details: View {
        let venue: Venue
        let time: Double
        var body: some View {
            Canvas { context,size in Panorama(context,size).moving(venue,time) }
        }
    }
}

// A shared 1200 × 560 illustration space keeps landmarks aligned in thumbnails and at the table.
private struct Panorama {
    let ctx: GraphicsContext
    init(_ context: GraphicsContext, _ size: CGSize) {
        var pen = context
        pen.scaleBy(x:size.width/1200,y:size.height/560)
        ctx = pen
    }
    func box(_ c:Int,_ x:Double,_ y:Double,_ w:Double,_ h:Double,_ alpha:Double = 1) {
        ctx.fill(Path(CGRect(x:x,y:y,width:w,height:h)),with:.color(Color(rgb:c).opacity(alpha)))
    }
    func fade(_ colors:[Int],_ y:Double = 0,_ h:Double = 560) {
        let ink = Gradient(colors:colors.map(Color.init(rgb:)))
        ctx.fill(Path(CGRect(x:0,y:y,width:1200,height:h)),with:.linearGradient(ink,startPoint:CGPoint(x:0,y:y),endPoint:CGPoint(x:0,y:y+h)))
    }
    func oval(_ c:Int,_ x:Double,_ y:Double,_ rx:Double,_ ry:Double,_ alpha:Double = 1) {
        ctx.fill(Path(ellipseIn:CGRect(x:x-rx,y:y-ry,width:rx*2,height:ry*2)),with:.color(Color(rgb:c).opacity(alpha)))
    }
    func halo(_ c:Int,_ x:Double,_ y:Double,_ radius:Double,_ alpha:Double) {
        let gradient = Gradient(colors:[Color(rgb:c).opacity(alpha),Color(rgb:c).opacity(0)])
        let bounds = CGRect(x:x-radius,y:y-radius,width:radius*2,height:radius*2)
        ctx.fill(Path(bounds),with:.radialGradient(gradient,center:CGPoint(x:x,y:y),startRadius:0,endRadius:radius))
    }
    func polygon(_ c:Int,_ points:[Double],_ opacity:Double = 1) {
        var shape = Path(); shape.move(to:CGPoint(x:points[0],y:points[1]))
        for i in stride(from:2,to:points.count,by:2) { shape.addLine(to:CGPoint(x:points[i],y:points[i+1])) }
        shape.closeSubpath();ctx.fill(shape,with:.color(Color(rgb:c).opacity(opacity)))
    }
    func line(_ c:Int,_ x:Double,_ y:Double,_ endX:Double,_ endY:Double,_ w:Double,_ opacity:Double = 1) {
        var stroke = Path(); stroke.move(to:CGPoint(x:x,y:y));stroke.addLine(to:CGPoint(x:endX,y:endY))
        ctx.stroke(stroke,with:.color(Color(rgb:c).opacity(opacity)),style:StrokeStyle(lineWidth:w,lineCap:.round))
    }
    func star(_ x:Double,_ y:Double,_ r:Double,_ c:Int) {
        polygon(c,[x,y-r,x+r*0.22,y-r*0.22,x+r,y,x+r*0.22,y+r*0.22,x,y+r,x-r*0.22,y+r*0.22,x-r,y,x-r*0.22,y-r*0.22])
    }
    func still(_ venue:Venue) {
        switch venue {
        case .casino: casino()
        case .desert: desert()
        case .forest: forest()
        case .tavern: tavern()
        case .yacht: water(deck:true)
        case .ocean: water(deck:false)
        }
    }
    func moving(_ venue: Venue, _ time: Double) {
        switch venue {
        case .casino:
            for x in [135.0,600.0,1065.0] {
                let y = x == 600 ? 53.0 : 92.0
                halo(0xFFE09A,x,y,111,0.25+0.14*sin(time*1.6+x))
                star(x+47,y+3,9+6*sin(time*2+x),0xFFFBDD)
            }
            for x in [102.0,1098.0] {
                oval(0xAE6B33,x,446,103,75);oval(0x331D23,x,446,96,68)
                for k in 0..<30 {
                    let a = Double(k)*Double.pi/15+time*0.16
                    let tone = k == 0 ? 0x18885F : (k%2 == 0 ? 0x241725 : 0xAF3541)
                    line(tone,x+cos(a)*63,446+sin(a)*43,x+cos(a)*82,446+sin(a)*57,13)
                }
                oval(0xA67136,x,446,56,39);oval(0x56212A,x,446,50,34)
                line(0xEAC77F,x-28,446,x+28,446,7);line(0xEAC77F,x,425,x,467,7)
                oval(0xFFE7A9,x,446,9,9);oval(0xFFF5CC,x+71*cos(time*0.4),446+50*sin(time*0.4),5,5)
            }
        case .desert:
            halo(0xFFDE8C,153,54,194,0.20+0.12*sin(time*0.8))
            for i in 0..<38 {
                let k = Double(i), v = 24.0+Double(i%5)*7
                let x = (k*181+v*time).truncatingRemainder(dividingBy:1400)-120
                let y = 261+Double(i*129%256)+9*sin(k+time*0.4)
                line(0xFFCA78,x,y,x+17+Double(i%6)*12,y-2,1+Double(i%3),0.34)
            }
        case .tavern:
            for x in [98.0,645.0] {
                halo(0xFF6218,x,427,140,0.66+0.16*sin(time*5))
                for i in -3...3 {
                    let u = x+Double(i*15), phase = time*4.8+Double(i*5)
                    let top = 356.0+Double(abs(i)*14)+sin(phase)*12
                    polygon(0xFF6519,[u-16,441,u-11,404,u+sin(phase)*14,top,u+14,418,u+11,441])
                    polygon(0xFFD85B,[u-10,440,u,top+32,u+11,440])
                }
            }
            for x in [92.0,592.0,1082.0] { halo(0xFFB439,x,71,90,0.4+0.11*sin(time*4+x)) }
        case .forest:
            for i in 0..<34 {
                let k = Double(i)
                let x = Double(i*163%1200)+19*cos(time*0.58+k)
                let y = Double(i*157%530)+23*sin(time*0.4+k)
                halo(0xDCFF53,x,y,20,0.35+0.29*sin(time*1.6+k));oval(0xFFFF9F,x,y,2.7,2.7)
            }
            for i in 0..<8 {
                let y = (Double(i*217)+time*32).truncatingRemainder(dividingBy:610)-20
                let x = Double(i*173%1200)+53*sin(y/84)
                let tilt = 10*cos(y*0.06)
                polygon(0xD7A947,[x-11,y+tilt,x,y-5,x+11,y-tilt,x,y+5],0.86)
            }
        case .yacht, .ocean:
            for i in 0..<62 {
                let k = Double(i), x = Double(i*173%1200), y = 211+Double(i*73%238)+sin(k+time*1.2)*4
                let shimmer = (1+sin(k+time*1.5))*0.5
                line(venue == .yacht ? 0xFFD29B : 0xDFFBE4,x,y,x+9+shimmer*36,y-1.5,2.3,0.12+shimmer*0.6)
            }
            if venue == .yacht {
                for i in 0..<42 {
                    let x = Double(i*29+17), y = 197-Double(i*57%82)
                    halo(0xFFAF53,x,y,14,0.46+0.38*sin(time*1.25+x));oval(0xFFE9AC,x,y,2.5,2)
                }
            } else {
                for i in 0..<5 {
                    let x = (time*25+Double(531*i+118)).truncatingRemainder(dividingBy:1360)-80
                    let y = 34+Double(i*27)+12*sin(time+Double(i)), wing = 9+5*sin(time*3+Double(i))
                    for d in [-1.0,1.0] { polygon(0xFFF4DA,[x,y,x+d*13,y-wing,x+d*29,y-wing+1,x+d*14,y-wing+5,x,y+6]) }
                }
            }
        }
    }
    func casino() {
        fade([0x130D21,0x573046,0x18212C,0x090F1A])
        for i in 0..<13 {
            let x = 32 + Double(i)*95
            box(0x160F21,x,0,9,440); box(0xF7C07B,x+2,0,2,425,0.44)
            polygon(0xC6975C,[x+53,37,x+90,185,x+53,330,x+16,185],0.17)
            polygon(0x341B2D,[x+53,50,x+87,185,x+53,316,x+19,185])
        }
        for side in [0.0,1200.0] {
            let sign = side == 0 ? 1.0 : -1.0
            for i in 0..<5 {
                let n = Double(i)
                polygon(i%2 == 0 ? 0x66182F : 0x3F1026,[side,0,side+sign*(310-58*n),0,side+sign*(58-8*n),230,side+sign*(156-25*n),500,side,500])
            }
            line(0xD3984E,side,227,side+58*sign,239,9)
        }
        for x in [135.0,600.0,1065.0] {
            let y = x == 600 ? 53.0 : 92.0
            halo(0xFFB154,x,y,165,0.52)
            line(0xF6BC6F,x,0,x,y,3)
            oval(0xF9CB80,x,y,76,6); oval(0x703922,x,y-2,70,3)
            for i in -5...5 {
                let q = x+Double(i)*13, drop = y+62-Double(abs(i))*8
                line(0xFFF4C6,q,y,q,drop,2,0.7);star(q,drop,7,0xFFE9AB)
                if i%2 == 0 { oval(0xFFF3C0,q,y-9,4,9) }
            }
            star(x,y+11,19,0xFFF0BD)
        }
        box(0x181020,0,396,1200,164);box(0xCD9857,0,396,1200,6)
        for i in 0...22 { line(0xAC7549,Double(i)*55,399,Double(i)*100-500,560,2,0.21) }
        // A distant baccarat table and a pair of velvet chairs in the salon.
        for x in [462.0,738.0] {
            box(0x251322,x-8,339,16,68)
            oval(0x321528,x,403,59,14)
            box(0x612838,x-42,290,84,70);oval(0xAD4B47,x,290,42,20)
        }
        oval(0x1A101F,600,423,238,22)
        box(0x482029,473,336,254,86)
        oval(0xBD8757,600,325,207,55)
        oval(0x0F483E,600,319,191,46)
        for i in 0..<6 { box(0xF2DEAB,Double(512+30*i),307,18,12) }
    }
    func desert() {
        fade([0x452946,0xBC5350,0xFBAC58,0xFFCE75],0,306)
        halo(0xFFA655,153,54,172,0.85);oval(0xFFDF97,153,54,46,46)
        for i in 0..<8 {
            let x = Double(i*207%1200),y = Double(23+i*19)
            polygon(0xFFE9BC,[x,y,x+52,y-6,x+139,y-2,x+235,y+3],0.35)
        }
        polygon(0xA84A39,[0,224,153,191,240,226,330,208,421,96,608,99,704,186,851,136,971,201,1200,153,1200,347,0,347])
        for (x,y,w) in [(35.0,90.0,168.0),(290,132,73),(730,159,104),(1050,48,160)] {
            polygon(0x773133,[x-95,313,x-9,y+68,x,y,x+w,y+3,x+w+11,y+101,x+w+83,318])
            polygon(0xD0643B,[x,y,x+w*0.64,y+1,x+w*0.46,y+65,x+w*0.28,y+80,x+w*0.23,273,x-25,272,x-9,y+68])
            box(0xFFAF59,x,y,w,5,0.64);box(0x591A2C,x-4,y+36,w+6,7,0.45)
            box(0x682533,x+w*0.56,y+13,8,94,0.62)
        }
        fade([0xFFAD56,0xAB4835,0x4D2531],280,280)
        polygon(0xAC4330,[0,324,240,280,460,363,1025,318,1200,385,1200,560,0,560])
        polygon(0xE17B41,[0,367,226,433,549,372,789,434,1200,325,1200,560,0,560])
        polygon(0x72302A,[0,370,285,483,686,440,913,490,1200,400,1200,560,0,560])
        for (x,y,s) in [(72.0,402.0,1.12),(160,433,0.63),(1132,460,1.26),(890,359,0.52)] {
            line(0x272437,x,y,x,y-159*s,21*s)
            for dir in [-1.0,1.0] {
                let arm = y-(74+dir*19)*s
                line(0x272437,x,arm,x+dir*29*s,arm-10*s,15*s)
                line(0x272437,x+dir*29*s,arm-10*s,x+dir*29*s,arm-58*s,15*s)
            }
            line(0xD0704E,x+6*s,y-150*s,x+6*s,y-28*s,2*s,0.8)
            oval(0x361D2C,x-18*s,y,50*s,6*s,0.8)
        }
    }
    func tavern() {
        fade([0x281720,0x5A291D,0x1C1014])
        for i in 0...18 {
            let x = Double(i)*69
            box(0x160F13,x,0,7,560);box(0x95502A,x+7,0,2,560)
        }
        for start in [0.0,399.0,808.0] {
            for i in 0..<2 {
                let y = 161.0+Double(i)*118
                box(0x110F15,start,y-93,385,94,0.8)
                for j in 0..<10 {
                    let x = start+19+Double(j)*37
                    let c = [0x6A4925,0x385448,0x663234][(i+j)%3]
                    box(c,x,y-42,21,42);oval(c,x+10.5,y-42,10.5,9);box(c,x+6,y-74,9,36)
                    box(0xD4AA68,x+4,y-75,13,6);box(0xEFC58C,x+1,y-33,19,18,0.68)
                    box(0xFFFFFF,x+3,y-43,2,39,0.28)
                }
                box(0xB86E38,start,y,390,5);box(0x341B16,start,y+5,390,14)
            }
        }
        for x in [92.0,592.0,1082.0] {
            line(0x160F0C,x,0,x,42,4);oval(0xFFDE87,x,66,28,14)
            polygon(0x281E1D,[x-47,63,x-12,28,x+12,28,x+48,63]);box(0xC18542,x-48,61,96,4)
            halo(0xFF9C35,x,93,142,0.7)
        }
        box(0x341E19,0,320,1200,240)
        for x in [16.0,564.0] {
            box(0x0B090E,x,324,162,157);box(0xAF6742,x-14,310,190,16)
            for n in 0...4 { box(0x713723,x-6,328+Double(n*29),13,26);box(0x663725,x+155,328+Double(n*29),13,26) }
            line(0x773C28,x+22,455,x+148,435,12);line(0xA5522F,x+22,438,x+137,454,14)
        }
        for x in [316.0,968.0,1127.0] {
            oval(0x7E4024,x,414,78,114);box(0x7E4024,x-67,322,134,189)
            for i in -3...3 { line(0x3D221C,x+Double(i)*18,320,x+Double(i)*20,507,3) }
            for y in [350.0,470.0] { box(0x24222A,x-74,y,148,17);box(0x916444,x-74,y,148,3) }
            oval(0xAC6942,x,321,68,16);oval(0x59321F,x,321,59,12)
        }
    }
    func pine(_ x:Double,_ y:Double,_ h:Double,_ c:Int) {
        box(c,x-h*0.023,y-h*0.84,h*0.046,h*0.84)
        for j in 0...3 {
            let w = h*(0.12+Double(j)*0.04), top = y-h+Double(j)*h*0.161
            polygon(c,[x,top,x-w,top+0.36*h,x,top+0.29*h,x+w,top+0.36*h])
        }
    }
    func forest() {
        fade([0x153736,0x5D957D,0xCCA764,0x254935,0x102C26]);halo(0xFCF5A5,392,75,260,0.75)
        for layer in 0...2 {
            let base = 298+Double(layer)*78
            let color = [0x477659,0x295D49,0x133F35][layer]
            for i in 0...19 {
                let x = Double(i*66+layer*19)
                pine(x,base,Double(142+(i*73+layer*53)%135),color)
            }
            box(color,0,base-34,1200,560-base+34)
        }
        for x in [114.0,399.0,466.0,932.0] {
            polygon(0xFFED98,[x,0,x+43,0,x-72,398,x-215,435],0.11)
        }
        for x in [16.0,147.0,725.0,1045.0,1164.0] {
            polygon(0x132B28,[x-19,0,x+27,0,x+13,175,x+33,415,x+77,491,x-59,484,x-26,398])
            polygon(0x392F26,[x-18,0,x-2,0,x-7,247,x+12,436,x-19,394])
            line(0x132B28,x,160,x+83,70,15);line(0x132B28,x,92,x-91,49,13)
            for j in 0...5 { oval(0x153929,x-128+Double(j*43),Double(j*29%57)-25,72,57) }
        }
        for n in 0...27 {
            let x = Double(n*45), y = 530-28*sin(x*0.014)
            oval(0x0B2824,x,y,87,56)
            polygon(0x396445,[x,y,x-43,y-72,x-16,y-52,x,y,x+17,y-55,x+26,y-69,x+14,y-10])
        }
    }
    func water(deck:Bool) {
        let horizon = 201.0
        fade(deck ? [0x303967,0xBD6787,0xFFB062] : [0x185B82,0x58ADBD,0xC1E2CC],0,horizon)
        let sun = deck ? 96.0 : 1112.0
        halo(0xFFDC99,sun,79,162,0.69);oval(0xFFF0B1,sun,79,44,44)
        for i in 0...12 {
            let x = Double(i*197%1200),y = Double(15+i*61%138)
            polygon(0xFFF4D8,[x-65,y,x-16,y-7,x+34,y-5,x+88,y+2],0.29)
        }
        polygon(deck ? 0x794665 : 0x467986,[0,130,121,171,260,162,327,186,553,157,759,188,993,141,1084,149,1200,102,1200,210,0,210])
        if deck {
            for i in 0..<42 {
                let x = Double(i*29), y = 185-Double(i*57%82)
                box(0x333050,x,y,28,horizon-y)
                if i%4 == 0 { line(0x292848,x+14,y,x+14,y-36,3) }
                for j in 0...3 where y+Double(j*15)<185 { box(0xFFC885,x+6,y+9+Double(j*15),6,4,0.8) }
            }
        }
        fade(deck ? [0x9C5874,0x34375F,0x091927] : [0x43ADB1,0x127889,0x073C60],horizon,560-horizon)
        for i in 0..<62 {
            let x = Double(i*113%1230)-18,y = 209.0+Double(i*83%342)
            polygon(0xDDEBCC,[x-44,y,x+15,y-4,x+61,y,x+14,y+2],0.14)
        }
        if deck {
            polygon(0x996047,[0,354,600,502,1200,354,1200,560,0,560])
            for i in 0..<19 { line(0x462E32,Double(i)*90-189,560,Double(i)*63,363,4,0.52) }
            for d in [-1.0,1.0] {
                let x = d < 0 ? 1200.0 : 0.0
                for i in 0...3 {
                    let u = Double(i*125)
                    line(0xDBD5CE,x+d*u,210+u*0.25,x+d*u,357+u*0.25,6)
                }
                for y in [204.0,288,353] { line(0xECE0C2,x,y,x+d*542,y+136,y == 204 ? 10 : 3) }
            }
            for x in [1065.0,1120.0] {
                polygon(0xF9F5ED,[x-23,358,x+23,358,x+14,432,x,457,x-14,432],0.7)
                polygon(0xE69431,[x-17,387,x+17,387,x+11,429,x,450,x-11,429]);line(0xFAEBBD,x,450,x,502,4)
                oval(0xF4DCAA,x,503,20,4)
            }
        } else {
            for x in [25.0,132.0,482.0,811.0] {
                polygon(0xF3EDD2,[x,204,x+30,117,x+31,204]);polygon(0xD77240,[x+35,204,x+35,138,x+63,204]);polygon(0x1E4058,[x-8,207,x+75,207,x+53,220,x+4,220])
            }
            for i in 0...12 {
                let x = Double(i*104-90), y = 466+32*sin(Double(i)*0.6)
                polygon(0x754C39,[x,y,x+99,y+4,x+125,560,x+25,560]);line(0xC68B57,x+3,y,x+92,y+4,9)
                line(0x996542,x+45,y+29,x+65,556,5)
            }
            for y in [510.0,530] { line(0xC28F56,0,y,1200,y,12); for i in 0...80 { let x = Double(i*15);line(0x754626,x,y-6,x+9,y+6,4) } }
        }
    }
}
