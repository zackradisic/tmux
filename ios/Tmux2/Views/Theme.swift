import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// z3's design tokens, in one place. Two sources meet here:
///
/// - **Type** is zackoverflow.dev's (`~/Code/zackoverflow/src/styles/
///   global.css`): system face, 16 pt body at line height 1.5, browser
///   heading ratios (2em / 1.5em / 1.17em / 1em / .83em), code at 13/16 of
///   the body, a 65ch measure, its dark palette and Material Ocean code
///   blocks. Where type and layout disagree, the site wins for type.
/// - **Layout** (spacing, radii, row and composer shapes) follows T3 Code's
///   mobile app (`t3code-morph/apps/mobile`, MIT): a 4 pt grid, 16 pt
///   screen gutters, two-line list rows, a rounded composer. T3 wins for
///   layout.
enum Theme {
    // MARK: Platform

    /// The phone's value, or the Mac's. Every Mac-only number in the app
    /// goes through here (or `Metrics`), so the phone's look is the T3
    /// one below and the Mac's is a dense desktop tool: square corners,
    /// one-line rows, small gaps, Iosevka Aile.
    @inline(__always)
    static func pick<T>(_ phone: T, mac: T) -> T {
        #if os(macOS)
        mac
        #else
        phone
        #endif
    }

    // MARK: Spacing (4 pt grid on the phone, tighter on the Mac)

    enum Space {
        static let hair: CGFloat = pick(2, mac: 1)
        static let xs: CGFloat = pick(4, mac: 3)
        static let sm: CGFloat = pick(8, mac: 5)
        static let md: CGFloat = pick(12, mac: 8)
        static let lg: CGFloat = pick(16, mac: 10)
        static let xl: CGFloat = pick(20, mac: 12)
        static let xxl: CGFloat = pick(24, mac: 14)
        static let section: CGFloat = pick(32, mac: 16)
        /// The screen's side margin, list and chat alike.
        static let gutter: CGFloat = pick(16, mac: 12)
    }

    // MARK: Radii

    /// The phone rounds like T3; the Mac is square or near it (0-3 pt).
    enum Radius {
        /// Chips, inline marks.
        static let chip: CGFloat = pick(6, mac: 2)
        /// Small blocks: tool output, folded-run rows.
        static let small: CGFloat = pick(8, mac: 2)
        /// Cards: requests, peer messages, the empty states' boxes.
        static let card: CGFloat = pick(12, mac: 3)
        /// The user's bubble (a square block on the Mac).
        static let bubble: CGFloat = pick(18, mac: 0)
        /// The composer's field.
        static let composer: CGFloat = pick(22, mac: 3)
        /// Option and answer buttons in the request and question cards.
        static let control: CGFloat = pick(14, mac: 2)
        /// The request card itself.
        static let sheet: CGFloat = pick(20, mac: 3)
    }

    /// The phone's capsule (pills, chips, the send disc), a near-square
    /// box on the Mac.
    static var pill: AnyShape {
        #if os(macOS)
        AnyShape(RoundedRectangle(cornerRadius: Radius.chip))
        #else
        AnyShape(Capsule())
        #endif
    }

    /// A round control (send, stop): a disc on the phone, a square on the Mac.
    static var disc: AnyShape {
        #if os(macOS)
        AnyShape(RoundedRectangle(cornerRadius: Radius.chip))
        #else
        AnyShape(Circle())
        #endif
    }

    // MARK: Measures

    enum Measure {
        /// The prose column: the site's 65ch at 16 pt on the phone; about
        /// 100ch of 13 pt Aile on the Mac, left-aligned.
        static let prose: CGFloat = pick(640, mac: 760)
        /// A user bubble's widest, as a share of the column.
        static let bubbleShare: CGFloat = 0.85
        /// The widest a bubble gets on a wide window.
        static let bubbleMax: CGFloat = pick(560, mac: .infinity)
        /// The widest the composer gets, centred under the prose (the
        /// whole pane on the Mac).
        static let composer: CGFloat = pick(720, mac: .infinity)
        /// The chat's whole column, prose plus room for bubbles (the whole
        /// pane on the Mac: no centred column with empty gutters).
        static let chat: CGFloat = pick(760, mac: .infinity)
        /// Tool rows: as wide as the prose on the phone, the pane on the Mac.
        static let tool: CGFloat = pick(640, mac: .infinity)
    }

    // MARK: Layout metrics

    /// Shapes the phone and the Mac lay out differently. The phone keeps
    /// T3's two-line rows, bubbles and pill composer; the Mac reads like a
    /// tmux pane or Zed's sidebar.
    enum Metrics {
        /// List rows on one line: dot, title, a short coloured tag, age,
        /// harness mark.
        static let oneLineRows = pick(false, mac: true)
        /// A list row's least height (0: as tall as its content).
        static let rowHeight: CGFloat = pick(0, mac: 20)
        /// Above and below a row's content.
        static let rowPad: CGFloat = pick(10, mac: 1)
        /// A group header's space above and below.
        static let headerTop: CGFloat = pick(14, mac: 5)
        static let headerBottom: CGFloat = pick(5, mac: 1)
        /// Hairlines between rows.
        static let rowSeparators = pick(true, mac: false)
        /// The sidebar column (Mac): least, first, most.
        static let sidebarMin: CGFloat = 200
        static let sidebarIdeal: CGFloat = 260
        static let sidebarMax: CGFloat = 480
        /// The user's message as a full-width block with a left rule and a
        /// label, not a chat bubble.
        static let userBlock = pick(false, mac: true)
        /// Between turns, and between the items of one turn.
        static let turnGap: CGFloat = pick(20, mac: 8)
        static let itemGap: CGFloat = pick(12, mac: 4)
        /// A tool line's and a fold line's least height.
        static let toolRow: CGFloat = pick(28, mac: 18)
        static let foldRow: CGFloat = pick(36, mac: 20)
        /// The tool line's icon slot.
        static let toolIcon: CGFloat = pick(20, mac: 14)
        /// The composer's controls row, its bar at one line, one line of text.
        static let composerControl: CGFloat = pick(34, mac: 24)
        static let composerBar: CGFloat = pick(38, mac: 28)
        static let composerLine: CGFloat = pick(22, mac: 16)
        /// The composer floats on a shadow on the phone, sits flat on the Mac.
        static let composerShadow: CGFloat = pick(0.12, mac: 0)
        /// The chat header as one line (title · state · node · model).
        static let oneLineHeader = pick(false, mac: true)
        /// Buttons in the request card: their height.
        static let actionHeight: CGFloat = pick(44, mac: 24)
    }

    // MARK: Type roles

    /// Sizes at the default text size; every role scales with Dynamic Type
    /// relative to its `style`.
    enum Role {
        /// Assistant prose: the site's body.
        case prose
        /// Markdown headings, the site's ratios of the body.
        case h1, h2, h3, h4, h5
        /// Code in prose and code blocks: 13/16 of the body.
        case code
        /// A list row's title.
        case rowTitle
        /// A list row's second line, dates, captions.
        case meta
        /// Section and group headers.
        case section
        /// Controls and secondary UI text.
        case ui
        /// Small print: the "via z3" caption, counts.
        case small
        /// Tool and work-log lines.
        case tool

        var points: CGFloat {
            #if os(macOS)
            // A desktop tool's sizes: 13 pt body, small chrome.
            switch self {
            case .prose: 13
            case .h1: 19
            case .h2: 16.5
            case .h3: 14.5
            case .h4: 13
            case .h5: 12
            case .code: 12
            case .rowTitle: 13
            case .meta: 11.5
            case .section: 11
            case .ui: 12.5
            case .small: 11
            case .tool: 12
            }
            #else
            switch self {
            case .prose: Theme.body
            case .h1: Theme.body * 2
            case .h2: Theme.body * 1.5
            case .h3: Theme.body * 1.17
            case .h4: Theme.body
            case .h5: Theme.body * 0.83
            case .code: Theme.body * 13 / 16
            case .rowTitle: Theme.body * 15 / 16
            case .meta: Theme.body * 12.5 / 16
            case .section: Theme.body * 12 / 16
            case .ui: Theme.body * 14 / 16
            case .small: Theme.body * 11.5 / 16
            case .tool: Theme.body * 13 / 16
            }
            #endif
        }

        var style: Font.TextStyle {
            switch self {
            case .prose, .h4: .body
            case .h1: .title
            case .h2: .title2
            case .h3: .title3
            case .h5, .ui: .subheadline
            case .code, .tool: .footnote
            case .rowTitle: .callout
            case .meta, .section: .caption
            case .small: .caption2
            }
        }

        var weight: Font.Weight {
            switch self {
            case .h1, .h2, .h3, .h4, .h5: .bold
            case .rowTitle: .semibold
            case .section: .semibold
            default: .regular
            }
        }

        /// Extra space between lines, for the site's line height of 1.5
        /// (the face's own leading is about 1.2).
        var lineSpacing: CGFloat {
            #if os(macOS)
            // Prose at the site's line height of 1.5 (Iosevka's own line
            // is about 1.23 em in SwiftUI: 13 pt Aile measured 18.3 pt a
            // line at 0.18, 19.5 is 1.5); the rest tight, as an editor.
            switch self {
            case .prose, .h4: points * 0.27
            case .code: points * 0.12
            default: points * 0.05
            }
            #else
            switch self {
            case .prose, .h4: points * 0.3
            case .h1, .h2, .h3, .h5: points * 0.15
            case .code: points * 0.25
            default: points * 0.1
            }
            #endif
        }
    }

    /// The site's body: 16 px. The Mac reads at the same size; AppKit's
    /// own 13 pt stays for menus and the window chrome.
    static let body: CGFloat = 16

    // MARK: Colour roles

    /// The site is dark only (`#14141d` ground, `#dce1ff` text); dark mode
    /// takes its palette, light mode a matching light one (T3's light
    /// roles: white ground, near-black text, cool greys).
    enum Palette {
        static let ground = Color(light: 0xFFFFFF, dark: 0x14141D)
        /// `ground` as one fixed colour for a scheme, for surfaces that
        /// resolve colours in traits of their own (the navigation bar).
        static func fixedGround(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x1D / 255)
                : .white
        }
        static let sidebar = Color(light: 0xF6F7F9, dark: 0x101017)
        static let raised = Color(light: 0xF3F4F6, dark: 0x1C1C28)
        static let text = Color(light: 0x16181D, dark: 0xDCE1FF)
        static let heading = Color(light: 0x0B0C10, dark: 0xE7EAFF)
        static let muted = Color(light: 0x6B7080, dark: 0xA9AECB)
        static let faint = Color(light: 0x9A9EAB, dark: 0x6E7391)
        static let border = Color(light: 0xE4E6EB, dark: 0x262A3D)
        static let link = Color(light: 0x0784A0, dark: 0x0BC5E6)
        static let accent = link
        /// Filled actions (send, Allow): T3's primary blue.
        static let primary = Color(light: 0x1B4ED8, dark: 0x346BF1)
        static let dangerGround = Color(light: 0xFCEBEC, dark: 0x301214)
        static let warningGround = Color(light: 0xFCF4E8, dark: 0x312108)
        static let warning = Color(light: 0xBB4D00, dark: 0xFFB900)
        static let input = Color(light: 0x4F39F6, dark: 0xA3B3FF)
        /// A card above the composer (T3's card-alt).
        static let card = Color(light: 0xFFFFFF, dark: 0x1A1B26)
        /// The user's bubble.
        static let bubble = Color(light: 0xEEF0F4, dark: 0x262838)
        /// A peer agent's message: a cool violet, apart from the user.
        static let peer = Color(light: 0xF3EEFC, dark: 0x221E33)
        static let peerEdge = Color(light: 0xC9B8F0, dark: 0x4B3F73)
        static let inlineCode = Color(light: 0xEDEEF3, dark: 0x38384F)
        static let inlineCodeText = Color(light: 0x23263A, dark: 0xE7EAFF)
        /// Code blocks keep the site's Material Ocean in both modes.
        static let codeGround = Color(light: 0x0F111A, dark: 0x0F111A)
        static let codeText = Color(light: 0xBABED8, dark: 0xBABED8)
        static let quoteEdge = Color(light: 0xB7BCD3, dark: 0xDBE1FF, darkAlpha: 0.67)
        static let composer = Color(light: 0xF3F4F6, dark: 0x1C1C28)
        /// `hr`: white at 60% on the site.
        static let rule = Color(light: 0xD4D6DD, dark: 0xFFFFFF, darkAlpha: 0.6)
        static let tableGround = Color(light: 0xF8F9FB, dark: 0x0F111A)
        static let tableHead = Color(light: 0xEEF0F4, dark: 0x151826)

        // States, as the tmux picker colours them.
        static let working = Color(light: 0x16A34A, dark: 0x4ADE80)
        static let needsInput = Color(light: 0xD97706, dark: 0xFBBF24)
        static let idle = Color(light: 0x2563EB, dark: 0x60A5FA)
        static let ended = Color(light: 0x9CA3AF, dark: 0x6B7280)
        static let danger = Color(light: 0xDC2626, dark: 0xF87171)
        static let linked = Color(light: 0x7C3AED, dark: 0xA78BFA)
    }
}

extension Font {
    /// A type role in the chosen face.
    static func role(_ role: Theme.Role) -> Font {
        let font: Font = role == .code || role == .tool
            ? .mono(role.points, relativeTo: role.style)
            : .sized(role.points, relativeTo: role.style)
        return font.weight(role.weight)
    }
}

extension View {
    /// Text in a role: its face, size, weight and line spacing.
    func type(_ role: Theme.Role) -> some View {
        font(.role(role)).lineSpacing(role.lineSpacing)
    }

    /// The system face is sized by hand (Typeface.swift): a text size
    /// change redraws the tree, as a face change does.
    func redrawsOnTextSize() -> some View {
        modifier(TextSizeRedraw())
    }
}

private struct TextSizeRedraw: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size

    func body(content: Content) -> some View {
        content.id(size)
    }
}

extension Color {
    /// One colour per appearance, from hex.
    init(light: UInt32, dark: UInt32, darkAlpha: Double = 1) {
        #if os(iOS)
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark, alpha: darkAlpha) : UIColor(hex: light, alpha: 1)
        })
        #else
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: 1)
        })
        #endif
    }
}

#if os(iOS)
private extension UIColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
#else
private extension NSColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
#endif

/// T3's empty and offline notice: centred, at most 320 wide, a 24 pt
/// symbol, an 18 pt bold title, the detail at 14 muted, an optional
/// action as a capsule.
struct Notice: View {
    let symbol: String
    let title: String
    var detail: String?
    var action: (title: String, run: () -> Void)?
    var spinning = false

    var body: some View {
        VStack(spacing: Theme.pick(10, mac: 6)) {
            if spinning {
                ProgressView()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: Theme.pick(24, mac: 18)))
                    .foregroundStyle(Theme.Palette.faint)
            }
            Text(title)
                .font(.sized(Theme.pick(18, mac: 15), relativeTo: .headline).weight(.bold))
                .foregroundStyle(Theme.Palette.heading)
                .multilineTextAlignment(.center)
            if let detail {
                Text(detail)
                    .font(.role(.ui))
                    .foregroundStyle(Theme.Palette.muted)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            if let action {
                PillButton(title: action.title, tone: .secondary, action: action.run)
                    .fixedSize()
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 320)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
