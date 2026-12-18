import SwiftUI

struct ReactorMark: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            func face(_ points: [(CGFloat,CGFloat)], _ a: Color, _ b: Color) {
                var path = Path()
                for (i, p) in points.enumerated() {
                    let v = CGPoint(x:p.0*w, y:p.1*h)
                    if i == 0 { path.move(to:v) } else { path.addLine(to:v) }
                }
                path.closeSubpath()
                ctx.fill(path, with:.linearGradient(Gradient(colors:[a,b]), startPoint:.zero, endPoint:CGPoint(x:w,y:h)))
            }
            face([(0,1),(0.09,0.26),(0.33,0.04),(0.28,0.77)], Theme.accent, .teal)
            face([(0.66,0.96),(0.72,0.23),(1,0),(0.91,0.74)], .teal, Theme.accent)
            face([(0.09,0.26),(0.33,0.04),(0.91,0.74),(0.66,0.96)], .white, Theme.accent)
        }.frame(width:32,height:30).accessibilityHidden(true)
    }
}

struct ReactorGauge: View {
    let fraction: Double
    let value: String
    let caption: String
    var large = false
    var body: some View {
        let size: CGFloat = large ? 192 : 108
        ZStack {
            ForEach(0..<72, id: \.self) { i in
                Capsule().fill(Double(i) < min(1,max(0,fraction))*72 ? Theme.accent : Color.white.opacity(0.26))
                    .frame(width: large ? 4 : 2, height: size * (i % 6 == 0 ? 0.105 : 0.082))
                    .offset(y: -size * 0.44).rotationEffect(.degrees(Double(i)*5))
            }
            VStack(spacing: 3) {
                Text(value).font(.system(size:large ? 38 : 17, weight:.bold)).monospacedDigit()
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.58).frame(width:size*0.76)
        }.frame(width:size,height:size).accessibilityElement(children:.combine)
    }
}

extension View {
    func reactorPanel() -> some View {
        padding(14).frame(maxWidth:.infinity, alignment:.leading)
            .background(LinearGradient(colors:[Color.white.opacity(0.085),Color.white.opacity(0.025)], startPoint:.topLeading,endPoint:.bottomTrailing), in: RoundedRectangle(cornerRadius:20))
            .overlay(RoundedRectangle(cornerRadius:20).strokeBorder(.white.opacity(0.2)))
    }
}
