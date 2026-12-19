import SwiftUI

struct LiquidAmbientBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            if scheme == .dark {
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.08, blue: 0.14),
                        Color(red: 0.07, green: 0.07, blue: 0.13),
                        Color(red: 0.04, green: 0.10, blue: 0.15),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.90, green: 0.94, blue: 0.99),
                        Color(red: 0.95, green: 0.93, blue: 0.99),
                        Color(red: 0.88, green: 0.96, blue: 0.98),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            Circle()
                .fill(Color.cyan.opacity(scheme == .dark ? 0.16 : 0.22))
                .frame(width: 460, height: 460)
                .blur(radius: 120)
                .offset(x: -240, y: -180)

            Circle()
                .fill(Color.indigo.opacity(scheme == .dark ? 0.18 : 0.16))
                .frame(width: 520, height: 520)
                .blur(radius: 140)
                .offset(x: 260, y: 170)

            Circle()
                .fill(Color.teal.opacity(scheme == .dark ? 0.12 : 0.18))
                .frame(width: 360, height: 360)
                .blur(radius: 100)
                .offset(x: 120, y: -220)
        }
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
