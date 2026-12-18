// Original NXForge mark. Generate an opaque one-size app icon using macOS CoreGraphics.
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
paint(color(23,61,91), color(4,10,28))
ctx.setLineWidth(76)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
for (y, col) in [(330, color(16,126,181)),(492, color(26,200,229))] {
    ctx.setStrokeColor(col)
    ctx.move(to: CGPoint(x: 171, y: y))
    ctx.addLine(to: CGPoint(x: 512, y: y-167))
    ctx.addLine(to: CGPoint(x: 853, y: y))
    ctx.strokePath()
}
ctx.move(to: CGPoint(x: 171,y: 654))
ctx.addLine(to: CGPoint(x: 512,y: 821))
ctx.addLine(to: CGPoint(x: 853,y: 654))
ctx.addLine(to: CGPoint(x: 512,y: 487))
ctx.closePath()
ctx.setStrokeColor(color(142,250,248))
ctx.strokePath()
ctx.setFillColor(color(210,255,253))
ctx.fillEllipse(in: CGRect(x: 465,y: 607,width: 94,height: 94))
let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
