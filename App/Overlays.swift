import SwiftUI

struct ThirdsGrid: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        for i in 1...2 {
            let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
            p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        return p
    }
}

/// Parts of a 9:16 clip usually covered by the app's own buttons and text.
/// Approximate: the apps change their layout from time to time.
enum SafeZone: String, CaseIterable {
    case off = "Fără", reels = "Reels", tiktok = "TikTok"

    var insets: (top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat) {
        switch self {
        case .off: return (0, 0, 0, 0)
        case .reels: return (0.14, 0.30, 0.06, 0.12)
        case .tiktok: return (0.08, 0.25, 0.06, 0.14)
        }
    }
}

struct SafeZoneView: View {
    let zone: SafeZone
    var body: some View {
        GeometryReader { g in
            let i = zone.insets
            let r = CGRect(x: g.size.width * i.left, y: g.size.height * i.top,
                           width: g.size.width * (1 - i.left - i.right), height: g.size.height * (1 - i.top - i.bottom))
            ZStack {
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: g.size))
                    p.addRect(r)
                }
                .fill(.black.opacity(0.35), style: FillStyle(eoFill: true))
                Path { $0.addRect(r) }.stroke(.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
                Text(zone.rawValue).font(.caption2.bold()).foregroundColor(.yellow).shadow(color: .black, radius: 1.5)
                    .position(x: r.minX + 26, y: r.minY + 10)
            }
        }
    }
}

struct HistogramView: View {
    @ObservedObject var data: HistogramData
    var body: some View {
        GeometryReader { g in
            Path { p in
                guard data.bins.count > 1 else { return }
                let w = g.size.width / CGFloat(data.bins.count)
                for (i, v) in data.bins.enumerated() {
                    let h = g.size.height * CGFloat(v)
                    p.addRect(CGRect(x: CGFloat(i) * w, y: g.size.height - h, width: w, height: h))
                }
            }
            .fill(.white.opacity(0.85))
        }
        .frame(width: 110, height: 46)
        .padding(4)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct Chip: View {
    let text: String
    var on = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text).font(.subheadline.weight(.medium)).monospacedDigit()
                .padding(.horizontal, 13).frame(height: 38)
                .background(on ? Color.blue : Color.white.opacity(0.16), in: Capsule())
                .foregroundColor(.white)
        }
    }
}
