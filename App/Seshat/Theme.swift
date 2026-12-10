import SwiftUI
import AppKit

/// Every visual value in one place, named by its job. Light and dark are two sets of the same
/// names. System semantic colours are used where one exists; the brief's values are the fallback.
enum Theme {
    // MARK: Colours

    static let background = Color(light: 0xF5F5F7, dark: 0x1C1C1E)
    static let card = Color(light: 0xFFFFFF, dark: 0x2C2C2E)
    static let sidebar = Color(light: 0xEBEBEF, dark: 0x262628)
    static let text = Color.primary
    static let textSecondary = Color.secondary
    static let line = Color(nsColor: .separatorColor)
    static let fill = Color(lightRGBA: (0, 0, 0, 0.07), darkRGBA: (1, 1, 1, 0.10))
    static let accent = Color(light: 0x0068D9, dark: 0x4DA3FF)
    static let chartFirst = Color(light: 0x007AFF, dark: 0x0A84FF)
    static let chartSecond = Color(light: 0x1E9E45, dark: 0x30D158)
    static let warning = Color(nsColor: .systemOrange)
    static let error = Color(nsColor: .systemRed)

    // MARK: Type

    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 12)
    static let axisLabel = Font.system(size: 11)
    static let screenTitle = Font.system(size: 20, weight: .bold)
    static let sectionTitle = Font.system(size: 15, weight: .semibold)
    static let headlineNumber = Font.system(size: 26, weight: .bold)

    // MARK: Spacing and shape

    static let tileCorner: CGFloat = 14
    static let tilePadding: CGFloat = 14
    static let tileGap: CGFloat = 14
    static let tileRowHeight: CGFloat = 178
    static let screenPadding: CGFloat = 24
    static let dashboardColumns = 4

    // MARK: Charts

    static let chartLineWidth: CGFloat = 2
    static let chartBandOpacity = 0.13
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    init(lightRGBA: (CGFloat, CGFloat, CGFloat, CGFloat), darkRGBA: (CGFloat, CGFloat, CGFloat, CGFloat)) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkRGBA : lightRGBA
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
    }
}

/// A tile: card background, rounded corner, standard padding.
struct TileStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(Theme.tilePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileCorner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.tileCorner, style: .continuous).strokeBorder(Theme.line.opacity(0.6)))
    }
}

extension View {
    func tile() -> some View { modifier(TileStyle()) }
}
