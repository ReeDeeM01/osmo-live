import AVFoundation
import SwiftUI

private struct VideoLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    final class Host: UIView {
        var video: AVSampleBufferDisplayLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        layer.videoGravity = .resizeAspect
        view.video = layer
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ view: Host, context: Context) { view.setNeedsLayout() }
}

private struct ThirdsGrid: Shape {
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

struct ContentView: View {
    @ObservedObject var stream: LiveStream
    @AppStorage("grid") private var grid = true
    @AppStorage("vertical") private var vertical = false
    @AppStorage("turns") private var turns = 0
    @State private var controls = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                picture(in: geo.size)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()

            if !stream.isLive {
                Text(stream.message)
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                    .padding()
            }
            if controls {
                VStack {
                    Text("\(stream.fps) fps   erori: \(stream.errors)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: Capsule())
                    Spacer()
                    HStack(spacing: 12) {
                        button("Grid", "grid", on: grid) { grid.toggle() }
                        button("9:16", "rectangle.portrait", on: vertical) { vertical.toggle() }
                        button("Rotire", "rotate.right", on: turns % 4 != 0) { turns = (turns + 1) % 4 }
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { controls.toggle() }
    }

    /// 16:9 picture, optionally turned by 90 degree steps and cropped to 9:16.
    private func picture(in area: CGSize) -> some View {
        let sideways = turns % 2 != 0
        let aspect: CGFloat = sideways || vertical ? 9.0 / 16.0 : 16.0 / 9.0
        let width = min(area.width, area.height * aspect)
        let box = CGSize(width: width, height: width / aspect)
        let full = sideways ? CGSize(width: box.height, height: box.width)
                            : CGSize(width: box.height * 16 / 9, height: box.height)
        return VideoLayerView(layer: stream.layer)
            .frame(width: full.width, height: full.height)
            .rotationEffect(.degrees(Double(turns % 4) * 90))
            .frame(width: box.width, height: box.height)
            .clipped()
            .overlay {
                if grid {
                    ThirdsGrid().stroke(.black.opacity(0.5), lineWidth: 2.5)
                    ThirdsGrid().stroke(.white.opacity(0.85), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
    }

    private func button(_ title: String, _ icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption2)
            }
            .frame(width: 72, height: 52)
            .background(on ? Color.blue.opacity(0.85) : Color.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 12))
            .foregroundColor(.white)
        }
    }
}
