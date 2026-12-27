import SwiftUI
import UIKit

enum Theme {
    static let accent = Color(red: 1, green: 0.80, blue: 0.25)
    static let dim = Color.white.opacity(0.6)
}

enum Haptic {
    @MainActor static func tick() { UISelectionFeedbackGenerator().selectionChanged() }
    @MainActor static func thump() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
}

extension View {
    /// Dark frosted glass, readable over any picture.
    func glass<S: InsettableShape>(_ shape: S) -> some View {
        background {
            shape.fill(.ultraThinMaterial)
            shape.fill(.black.opacity(0.35))
        }
        .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Icon with a small name under it, used in the dock.
struct DockButton: View {
    let icon: String
    let title: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button { Haptic.tick(); action() } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 20, weight: .medium)).frame(height: 24)
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundColor(on ? Theme.accent : .white)
            .frame(maxWidth: .infinity).frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct RoundButton: View {
    let icon: String
    let label: String
    var on = false
    let action: () -> Void

    var body: some View {
        Button { Haptic.tick(); action() } label: {
            Image(systemName: icon).font(.system(size: 20, weight: .medium))
                .foregroundColor(on ? .black : .white)
                .frame(width: 52, height: 52)
                .background { if on { Circle().fill(Theme.accent) } }
                .glass(Circle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}

/// Icon on a tile that switches something on or off.
struct Tile: View {
    let icon: String
    let title: String
    var on = false
    let action: () -> Void

    var body: some View {
        Button { Haptic.tick(); action() } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 19, weight: .medium)).frame(height: 22)
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundColor(on ? .black : .white)
            .padding(.horizontal, 3)
            .frame(maxWidth: .infinity).frame(height: 58)
            .background(on ? Theme.accent : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Tabs at the top of a panel: icon, name and the current value.
struct TabItem: Identifiable {
    let id: String
    let icon: String
    let title: String
    var value = ""
}

struct PanelTabs: View {
    let items: [TabItem]
    @Binding var selected: String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { t in
                let on = t.id == selected
                Button { Haptic.tick(); selected = t.id } label: {
                    VStack(spacing: 2) {
                        Label(t.title, systemImage: t.icon).font(.system(size: 11, weight: .medium))
                            .foregroundColor(on ? Theme.accent : Theme.dim)
                        if !t.value.isEmpty {
                            Text(t.value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                                .foregroundColor(on ? .white : .white.opacity(0.75))
                        }
                    }
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity).frame(height: t.value.isEmpty ? 34 : 46)
                    .background(on ? Color.white.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

struct Choice: Identifiable {
    let id: String
    var icon: String?
    var on = false
    var remove: (() -> Void)?
    let action: () -> Void
}

/// One line of values that scrolls sideways and opens at the selected one.
struct ChoiceStrip: View {
    let choices: [Choice]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(choices) { c in button(c).id(c.id) }
                }
            }
            .onAppear {
                if let c = choices.first(where: { $0.on }) { proxy.scrollTo(c.id, anchor: .center) }
            }
        }
    }

    @MainActor @ViewBuilder private func button(_ c: Choice) -> some View {
        let b = Button { Haptic.tick(); c.action() } label: {
            HStack(spacing: 5) {
                if let i = c.icon { Image(systemName: i) }
                Text(c.id)
            }
            .font(.system(size: 15, weight: .semibold)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 14).frame(height: 40)
            .foregroundColor(c.on ? .black : .white)
            .background(c.on ? Theme.accent : Color.white.opacity(0.10), in: Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(c.on ? .isSelected : [])
        if let remove = c.remove {
            b.contextMenu { Button("Șterge", role: .destructive, action: remove) }
        } else {
            b
        }
    }
}

struct LabeledSlider: View {
    let icon: String
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var unit = ""
    var done: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .medium)).foregroundColor(Theme.dim)
                .lineLimit(1).frame(width: 104, alignment: .leading)
            Slider(value: $value, in: range, step: 1) { editing in if !editing { done() } }
                .tint(Theme.accent).accessibilityLabel(title)
            Text("\(Int(value))\(unit)").font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .frame(width: 40, alignment: .trailing)
        }
        .frame(height: 32)
    }
}

struct RecordButton: View {
    let recording: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button { Haptic.thump(); action() } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 3.5).frame(width: 74, height: 74)
                RoundedRectangle(cornerRadius: recording ? 8 : 31, style: .continuous)
                    .fill(Color(red: 0.95, green: 0.15, blue: 0.2))
                    .frame(width: recording ? 32 : 62, height: recording ? 32 : 62)
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: recording)
            .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(recording ? "Oprește REC" : "REC")
    }
}
