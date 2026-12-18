import SwiftUI

// MARK: - Page scrubber

struct PageScrubber: View {
    @Binding var currentPage: Int
    let totalPages: Int
    var onSeek: (Int) -> Void
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var maxContentWidth: CGFloat { horizontalSizeClass == .regular ? 640 : .infinity }
    private var isCompactHeight: Bool { verticalSizeClass == .compact }
    #else
    private let maxContentWidth: CGFloat = .infinity
    private let isCompactHeight = false
    #endif

    var body: some View {
        if totalPages > 1 {
            let layout = isCompactHeight
                ? AnyLayout(HStackLayout(spacing: 12))
                : AnyLayout(VStackLayout(spacing: 4))
            layout {
                Slider(
                    value: Binding(
                        get: { Double(currentPage) },
                        set: { onSeek(Int($0.rounded())) }
                    ),
                    in: 1...Double(totalPages),
                    step: 1
                )
                .controlSize(.small)

                Text(String(localized: "第 \(currentPage) / \(totalPages) 頁"))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    // Caption is secondary; cap growth so the scrubber never climbs
                    // into the navigation bar at accessibility sizes.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .lineLimit(1)
                    .fixedSize()
                    #endif
            }
            .frame(maxWidth: maxContentWidth)
            .padding(.horizontal, 16)
            .padding(.vertical, isCompactHeight ? 4 : 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

// MARK: - Appearance filter overlay for inverted / sepia pages

struct AppearanceFilterOverlay: View {
    let appearance: ReadingAppearance

    var body: some View {
        switch appearance {
        case .inverted:
            // Difference blend with white computes (1 - c) over the reader surface,
            // inverting PDFViewConfigurator.backgroundColor(for: .inverted) (0.88) to 0.12 dark gray.
            Color.white
                .blendMode(.difference)
                .opacity(1)
                .allowsHitTesting(false)
        case .sepia:
            Color(red: 0.95, green: 0.88, blue: 0.7)
                .blendMode(.multiply)
                .opacity(0.25)
                .allowsHitTesting(false)
        case .night:
            Color.blue
                .blendMode(.multiply)
                .opacity(0.08)
                .allowsHitTesting(false)
        default:
            EmptyView()
        }
    }
}

// MARK: - Loading overlay

struct LoadingOverlay: View {
    let message: String

    var body: some View {
        ZStack {
            // Background dimming only; the progress card stays inside the safe area.
            Color.black.opacity(0.18)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .transition(.opacity)
        .allowsHitTesting(true)
    }
}
