import CoreText
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The app's text face, picked in the View menu. The default is the
/// platform's (`platformDefault`): Iosevka Aile on the Mac, System on the
/// phone (zackoverflow.dev sets `-apple-system` first, so on Apple devices
/// the site reads in SF Pro). Both Iosevka faces ship in the app, cut down
/// to Latin, Greek, punctuation, arrows and box drawing (`Fonts/`: Aile
/// regular, italic, medium, semibold, bold; Iosevka regular, italic,
/// bold); code and tool output use a fixed-width face either way.
enum Typeface: String, CaseIterable {
    case system = "System"
    case iosevka = "Iosevka"
    case aile = "Iosevka Aile"

    static let key = "typeface"

    /// What a fresh install reads in. One switch: the phone could take
    /// `.aile` here too.
    static let platformDefault: Typeface = Theme.pick(.system, mac: .aile)

    static var current: Typeface {
        UserDefaults.standard.string(forKey: key).flatMap(Typeface.init) ?? platformDefault
    }

    /// The fonts ship as plain resources, registered here rather than in
    /// the generated Info.plist.
    static func register() {
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
        #if os(macOS)
        // No stem darkening: macOS thickens every glyph unless font
        // smoothing is off, which put about a third more ink in Aile than
        // the site has (Chrome with `-webkit-font-smoothing:antialiased`
        // draws it plain). Measured on one prose line: 37 against 28.
        UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
        #endif
        #if DEBUG
        // Which file each face resolves to: the bundled copy, a copy the
        // machine has installed, or (the silent failure) the system face.
        if ProcessInfo.processInfo.environment["TMUX2_FONT_LOG"] != nil {
            for name in ["Iosevka-Aile", "Iosevka-Aile-Medium", "Iosevka-Aile-Semibold", "Iosevka-Aile-Bold",
                         "Iosevka-Aile-Italic", "Iosevka"] {
                let font = CTFontCreateWithName(name as CFString, 13, nil)
                let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL
                FileHandle.standardError.write(Data("[font] \(name) -> \(CTFontCopyPostScriptName(font)) family \(CTFontCopyFamilyName(font)) at \(url?.path ?? "?")\n".utf8))
            }
        }
        #endif
    }
}

extension Font {
    /// `style` in the chosen face, scaling with Dynamic Type like the system
    /// font does.
    static func io(_ style: Font.TextStyle) -> Font {
        let font = sized(style.points, relativeTo: style)
        return style == .headline ? font.weight(.semibold) : font
    }

    /// `style` in a fixed-width face, for code and command output: SF Mono
    /// with the system face (the site leaves code to the platform's
    /// monospace), Iosevka with either Iosevka face.
    static func code(_ style: Font.TextStyle) -> Font {
        mono(style.points, relativeTo: style)
    }

    /// The chosen face at `points` (at the default text size), scaling as
    /// `style` does.
    static func sized(_ points: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        switch Typeface.current {
        case .system: .system(size: scaled(points, style))
        case let face:
            #if os(macOS)
            featured(face.rawValue, points)
            #else
            .custom(face.rawValue, size: points, relativeTo: style)
            #endif
        }
    }

    static func mono(_ points: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        switch Typeface.current {
        case .system: .system(size: scaled(points, style), design: .monospaced)
        default:
            #if os(macOS)
            featured(Typeface.iosevka.rawValue, points)
            #else
            .custom(Typeface.iosevka.rawValue, size: points, relativeTo: style)
            #endif
        }
    }

    #if os(macOS)
    /// An Iosevka family with zackoverflow.dev's `font-feature-settings`,
    /// as far as Iosevka 16 has them: of the site's liga, tnum, case,
    /// calt, zero, ss01 and locl the font carries only calt and locl (on
    /// by default) and ss01, the Andale Mono variant set that gives the
    /// site its dotted zero, serifed I and tailed l. Set on the
    /// descriptor, so weights picked later (`.weight`, `.bold()`, bold
    /// runs in Markdown) keep it. No Dynamic Type on the Mac, so the size
    /// is the size.
    static func featured(_ family: String, _ points: CGFloat) -> Font {
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontFeatureSettingsAttribute: [[kCTFontOpenTypeFeatureTag: "ss01",
                                               kCTFontOpenTypeFeatureValue: 1]],
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return Font(CTFontCreateWithFontDescriptor(descriptor, points, nil))
    }
    #endif

    /// The system face has no "this size, scaling like that style": scale
    /// by hand. The root view redraws on a text size change (Tmux2App).
    private static func scaled(_ points: CGFloat, _ style: Font.TextStyle) -> CGFloat {
        #if os(iOS)
        UIFontMetrics(forTextStyle: style.uiStyle).scaledValue(for: points)
        #else
        points
        #endif
    }
}

extension Font.TextStyle {
    /// The system sizes at the default Dynamic Type setting; on the Mac a
    /// desktop tool's: 13 pt body, as AppKit's own text is.
    var points: CGFloat {
        #if os(macOS)
        switch self {
        case .largeTitle: 22
        case .title: 19
        case .title2: 16.5
        case .title3: 14.5
        case .callout: 12.5
        case .subheadline: 12.5
        case .footnote: 11.5
        case .caption: 11
        case .caption2: 10.5
        default: 13
        }
        #else
        switch self {
        case .largeTitle: 34
        case .title: 28
        case .title2: 22
        case .title3: 20
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17
        }
        #endif
    }

    #if os(iOS)
    var uiStyle: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
    #endif
}

extension Text {
    /// Tabular figures for ages, clocks and counts. Iosevka's figures are
    /// tabular already (every digit half an em, in every weight), and on
    /// the Mac SwiftUI's `monospacedDigit()` rebuilds the font without its
    /// feature settings, dropping ss01 (the dotted zero turns plain and
    /// "Idle" loses its serifed I). So the Iosevka faces skip it there.
    func tabularDigits() -> Text {
        #if os(macOS)
        if Typeface.current != .system { return self }
        #endif
        return monospacedDigit()
    }
}

extension View {
    /// `Text.tabularDigits()` for a view's text.
    @ViewBuilder func tabularDigits() -> some View {
        #if os(macOS)
        if Typeface.current != .system { self } else { monospacedDigit() }
        #else
        monospacedDigit()
        #endif
    }
}
