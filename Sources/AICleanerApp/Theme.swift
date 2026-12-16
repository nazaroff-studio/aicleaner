import AppKit
import SwiftUI

/// Glass look: a deep gradient backdrop with soft colour glows, translucent cards on top.
enum Theme {
    static let deep = Color(red: 0.07, green: 0.06, blue: 0.16)
    static let indigo = Color(red: 0.18, green: 0.13, blue: 0.42)
    static let ember = Color(red: 0.98, green: 0.55, blue: 0.22)   // the app's own accent (icon colour)
    static let teal = Color(red: 0.22, green: 0.78, blue: 0.80)
    static let rose = Color(red: 0.90, green: 0.36, blue: 0.55)
    static let stroke = Color.white.opacity(0.16)

    /// Bubble colours, cycling.
    static let bubble: [Color] = [ember, teal, Color(red: 0.55, green: 0.48, blue: 0.98), rose,
                                  Color(red: 0.40, green: 0.80, blue: 0.45), Color(red: 0.98, green: 0.80, blue: 0.30)]
}

struct GlassBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.deep, Theme.indigo, Color(red: 0.10, green: 0.08, blue: 0.24)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Theme.ember.opacity(0.22)).frame(width: 520).blur(radius: 140).offset(x: 380, y: -260)
            Circle().fill(Theme.teal.opacity(0.18)).frame(width: 600).blur(radius: 160).offset(x: -420, y: 300)
            Circle().fill(Theme.rose.opacity(0.12)).frame(width: 420).blur(radius: 140).offset(x: 120, y: 380)
        }
        .ignoresSafeArea()
    }
}

struct GlassCard: ViewModifier {
    var radius: CGFloat = 18
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.stroke))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
    }
}

extension View {
    func glassCard(radius: CGFloat = 18) -> some View { modifier(GlassCard(radius: radius)) }

    /// Lists and forms drawn straight on the glass backdrop.
    func glassList() -> some View { scrollContentBackground(.hidden).background(Color.clear) }
}

/// A primary action that glows in the app accent.
struct GlowButtonStyle: ButtonStyle {
    var color: Color = Theme.ember
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.horizontal, 18).padding(.vertical, 9)
            .background(
                Capsule().fill(LinearGradient(colors: [color.opacity(0.95), color.opacity(0.70)], startPoint: .top, endPoint: .bottom))
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.35)))
            .foregroundStyle(.white)
            .shadow(color: color.opacity(configuration.isPressed ? 0.2 : 0.45), radius: 14, y: 4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// File icons are expensive to fetch; cache them by path.
@MainActor
enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ path: String) -> NSImage {
        if let i = cache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        if cache.count > 4000 { cache.removeAll() }
        cache[path] = i
        return i
    }
}
