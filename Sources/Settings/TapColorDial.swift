import AppKit
import SwiftUI

/// Hue and saturation dials from Tap's settings color pop. Lightness stays at 54,
/// so a chosen color lands on the same range as a Tap swatch.
struct TapColorDial: View {
    @Binding var hex: String
    @State private var open = false
    @State private var hovering = false
    @State private var hue = 12.0
    @State private var saturation = 78.0

    var body: some View {
        Button {
            open.toggle()
        } label: {
            Circle()
                .fill(swatch)
                .frame(width: 20, height: 20)
                .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 1))
                .padding(4)
                .background {
                    if open {
                        Circle()
                            .strokeBorder(swatch, lineWidth: 2)
                            .frame(width: 28, height: 28)
                    }
                }
                .scaleEffect(hovering ? 1.12 : 1)
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Prompt color")
        .onHover { hovering = $0 }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                dial(label: "Hue", kind: .hue)
                dial(label: "Saturation", kind: .saturation)
            }
            .padding(EdgeInsets(top: 12, leading: 14, bottom: 14, trailing: 14))
            .frame(width: 252)
            .background(TapColor.surface)
            .presentationBackground(TapColor.surface)
        }
        .onChange(of: open) { _, isOpen in
            if isOpen { loadDial() }
        }
    }

    private var swatch: Color {
        Color(nsColor: NSColor(hexRGB: hex) ?? TapColor.nsColor(h: hue, s: saturation))
    }

    private var knob: Color {
        Color(nsColor: TapColor.nsColor(h: hue, s: saturation))
    }

    private func dial(label: String, kind: DialKind) -> some View {
        ColorDial(
            label: label,
            fraction: kind == .hue ? hue / 360 : saturation / 100,
            track: kind == .hue ? TapColor.hueTrack : TapColor.saturationTrack(hue: hue),
            knob: knob,
            onFraction: { fraction in
                switch kind {
                case .hue: hue = fraction * 360
                case .saturation: saturation = fraction * 100
                }
                commit()
            },
            onStep: { delta in
                switch kind {
                case .hue:
                    hue = (hue + delta).truncatingRemainder(dividingBy: 360)
                    if hue < 0 { hue += 360 }
                case .saturation:
                    saturation = min(100, max(0, saturation + delta))
                }
                commit()
            }
        )
    }

    private func loadDial() {
        let dial = TapColor.hexToHS(hex)
        hue = dial.h
        saturation = dial.s
    }

    private func commit() {
        hex = TapColor.hslToHex(h: hue, s: saturation)
    }
}

private enum DialKind {
    case hue
    case saturation
}

private struct ColorDial: View {
    let label: String
    let fraction: Double
    let track: LinearGradient
    let knob: Color
    let onFraction: (Double) -> Void
    let onStep: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TapColor.muted)
                .padding(.horizontal, 4)
            GeometryReader { geo in
                let width = geo.size.width
                let knobSize = 22.0
                let pad = knobSize / 2
                let span = max(1, width - knobSize)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(track)
                        .frame(height: 14)
                        .overlay(Capsule().strokeBorder(Color.black.opacity(0.18), lineWidth: 1))
                    Circle()
                        .fill(knob)
                        .frame(width: knobSize, height: knobSize)
                        .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                        .shadow(color: Color.black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: min(1, max(0, fraction)) * (width - knobSize))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let t = min(1, max(0, (gesture.location.x - pad) / span))
                            onFraction(t)
                        }
                )
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityValue("\(Int(fraction * (label == "Hue" ? 360 : 100)))")
                .accessibilityAdjustableAction { direction in
                    onStep(direction == .increment ? 2 : -2)
                }
            }
            .frame(height: 28)
        }
    }
}

enum TapColor {
    static let lightness = 54.0

    static var surface: Color {
        dynamic(
            light: .white,
            dark: NSColor(srgbRed: 23 / 255, green: 24 / 255, blue: 27 / 255, alpha: 1)
        )
    }

    static var muted: Color {
        dynamic(
            light: NSColor(srgbRed: 107 / 255, green: 110 / 255, blue: 118 / 255, alpha: 1),
            dark: NSColor(srgbRed: 140 / 255, green: 144 / 255, blue: 153 / 255, alpha: 1)
        )
    }

    static var hueTrack: LinearGradient {
        let stops = stride(from: 0.0, through: 360.0, by: 30.0).map { degrees in
            Gradient.Stop(color: Color(nsColor: nsColor(h: degrees, s: 100)), location: degrees / 360)
        }
        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }

    static func saturationTrack(hue: Double) -> LinearGradient {
        LinearGradient(
            colors: [
                Color(nsColor: nsColor(h: hue, s: 0)),
                Color(nsColor: nsColor(h: hue, s: 100)),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    static func nsColor(h: Double, s: Double) -> NSColor {
        NSColor(hexRGB: hslToHex(h: h, s: s)) ?? .systemBlue
    }

    static func hexToHS(_ hex: String) -> (h: Double, s: Double) {
        var raw = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("#") { raw.removeFirst() }
        guard raw.count == 6, let value = UInt32(raw, radix: 16) else { return (12, 78) }
        let r = Double((value >> 16) & 0xff) / 255
        let g = Double((value >> 8) & 0xff) / 255
        let b = Double(value & 0xff) / 255
        let maxChannel = max(r, g, b)
        let minChannel = min(r, g, b)
        let delta = maxChannel - minChannel
        var h = 0.0
        if delta != 0 {
            if maxChannel == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxChannel == g {
                h = (b - r) / delta + 2
            } else {
                h = (r - g) / delta + 4
            }
            h *= 60
            if h < 0 { h += 360 }
        }
        let lightness = (maxChannel + minChannel) / 2
        let saturation = delta == 0 ? 0 : delta / (1 - abs(2 * lightness - 1))
        return (h, saturation * 100)
    }

    static func hslToHex(h: Double, s: Double, l: Double = lightness) -> String {
        let sn = clamp(s, 0, 100) / 100
        let ln = l / 100
        let c = (1 - abs(2 * ln - 1)) * sn
        let hp = ((h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)) / 60
        let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
        let red: Double
        let green: Double
        let blue: Double
        if hp < 1 {
            (red, green, blue) = (c, x, 0)
        } else if hp < 2 {
            (red, green, blue) = (x, c, 0)
        } else if hp < 3 {
            (red, green, blue) = (0, c, x)
        } else if hp < 4 {
            (red, green, blue) = (0, x, c)
        } else if hp < 5 {
            (red, green, blue) = (x, 0, c)
        } else {
            (red, green, blue) = (c, 0, x)
        }
        let m = ln - c / 2
        func byte(_ channel: Double) -> Int {
            Int((clamp(channel + m, 0, 1) * 255).rounded(.toNearestOrAwayFromZero))
        }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(upper, max(lower, value))
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}
