// Original NXForgeGG mark. Generate an opaque one-size app icon using macOS CoreGraphics.
import AppKit

let side = 1024
let space = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                    bytesPerRow: side * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ r: Int, _ g: Int, _ b: Int) -> CGColor {
    CGColor(red: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1)
}
func paint(_ a: CGColor, _ b: CGColor) {
    let gradient = CGGradient(colorsSpace: space, colors: [a,b] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 200,y: 1024), end: CGPoint(x: 790,y: 0),
                           options: [.drawsAfterEndLocation,.drawsBeforeStartLocation])
}
paint(color(28,35,37), color(4,7,9))
func face(_ points:[CGPoint], _ a:CGColor, _ b:CGColor) {
    ctx.saveGState()
    ctx.addLines(between:points)
    ctx.closePath()
    ctx.clip()
    paint(a,b)
    ctx.restoreGState()
}
func p(_ x:CGFloat,_ y:CGFloat) -> CGPoint { CGPoint(x:132+x*760,y:892-y*760) }
face([p(0,1),p(0.09,0.26),p(0.33,0.04),p(0.28,0.77)],color(80,255,193),color(2,108,89))
face([p(0.66,0.96),p(0.72,0.23),p(1,0),p(0.91,0.74)],color(8,151,128),color(100,255,209))
face([p(0.09,0.26),p(0.33,0.04),p(0.91,0.74),p(0.66,0.96)],color(203,255,237),color(11,210,147))
let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
