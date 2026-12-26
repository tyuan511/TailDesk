import AppKit
import SwiftUI

struct LiquidAmbientBackground: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor)
            .ignoresSafeArea()
    }
}

struct GlassCard<Content: View>: View {
    var cornerRadius: CGFloat = 20
    var padding: CGFloat = 18
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct StatusDot: View {
    var active: Bool
    var color: Color = .green

    var body: some View {
        Circle()
            .fill(active ? color : Color.secondary.opacity(0.45))
            .frame(width: 8, height: 8)
            .shadow(color: active ? color.opacity(0.6) : .clear, radius: 4)
    }
}

func formatBytes(_ bytes: UInt64) -> String {
    let b = Double(bytes)
    if b < 1024 { return "\(bytes) B" }
    if b < 1_048_576 { return String(format: "%.1f KB", b / 1024) }
    if b < 1_073_741_824 { return String(format: "%.1f MB", b / 1_048_576) }
    return String(format: "%.2f GB", b / 1_073_741_824)
}
