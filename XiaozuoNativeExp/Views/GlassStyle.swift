import SwiftUI

/// 超透明液态玻璃：极薄材质 + 高光渐变 + 细描边，背景内容透出来。
struct LiquidGlass: ViewModifier {
    var cornerRadius: CGFloat = 24
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.ultraThinMaterial)
                .opacity(0.55)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(LinearGradient(
                            colors: [.white.opacity(0.18), .white.opacity(0.02)],
                            startPoint: .top, endPoint: .bottom)))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(LinearGradient(
                            colors: [.white.opacity(0.5), .white.opacity(0.12),
                                     .black.opacity(0.06)],
                            startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 0.7))
                .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
                .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
        }
    }
}

extension View {
    func liquidGlass(cornerRadius: CGFloat = 24) -> some View {
        modifier(LiquidGlass(cornerRadius: cornerRadius))
    }
}

/// 悬浮玻璃圆按钮（顶部功能键）。
struct GlassCircleButton: View {
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 0.6))
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }
}
