import SwiftUI

@main struct Icon {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let dir = URL(fileURLWithPath:CommandLine.arguments[1])
        let tile = ZStack {
            RoundedRectangle(cornerRadius:190).fill(LinearGradient(colors:[Color(rgb:0x22534A),Color.midnight],startPoint:.topLeading,endPoint:.bottomTrailing))
            RoundedRectangle(cornerRadius:176).stroke(Color.brass.opacity(0.78),lineWidth:9).padding(22)
            Portrait(id:1).frame(width:723,height:723)
        }.frame(width:840,height:840).shadow(color:.black.opacity(0.28),radius:16,y:10).frame(width:1024,height:1024)
        let renderer = ImageRenderer(content:tile)
        for size in [16,32,128,256,512] {
            for scale in 1...2 {
                renderer.scale = CGFloat(size*scale)/1024
                let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
                guard let cg = renderer.cgImage, let data = NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]) else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to:dir.appendingPathComponent(name))
            }
        }
    }
}
