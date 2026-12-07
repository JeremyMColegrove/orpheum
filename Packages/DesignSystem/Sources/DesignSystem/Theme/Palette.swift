import CoreImage
import SwiftUI

/// Every colour the app uses, in one place. Change a value here and every screen follows.
/// Values from the approved mockups.
///
/// Screens never write `Color(red:…)` or `.orange`: they use these names (lint: scripts/lint-boundaries.sh).
public enum Palette {
    // MARK: Grounds

    /// The app background: near-black with a hint of blue. #0B0C0F
    public static let background = Color(hex: 0x0B0C0F)
    /// Panels, list rows, the code box on the sign-in screen. #16181D
    public static let surface = Color(hex: 0x16181D)
    /// Things on a surface: chips, track bars, step numbers. #22252C
    public static let raised = Color(hex: 0x22252C)
    /// Hairlines and outlines: white at 12 %.
    public static let stroke = Color.white.opacity(0.12)
    /// Translucent fill for secondary buttons over artwork: white at 16 %.
    public static let glass = Color.white.opacity(0.16)
    /// The player's floating panel. #1E2026 at 86 %
    public static let panel = Color(hex: 0x1E2026).opacity(0.86)
    /// Darkening over artwork, behind text.
    public static let scrim = Color.black.opacity(0.55)

    // MARK: Text

    /// Titles and primary text. #F4F4F6
    public static let text = Color(hex: 0xF4F4F6)
    /// Long text over artwork (summaries). #D5D7DC
    public static let textBody = Color(hex: 0xD5D7DC)
    /// Metadata lines. #A8ABB3
    public static let textSecondary = Color(hex: 0xA8ABB3)
    /// Captions and hints. #9A9EA7: the dimmest text that still reads at 4.5:1 (WCAG AA) on
    /// every ground, glass included (`PaletteContrastTests`). Was #80848D (4.1:1 on `raised`).
    public static let textTertiary = Color(hex: 0x9A9EA7)

    // MARK: Accent and states

    /// The one accent: focus on primary buttons, progress. Never on tabs. #F2A516
    public static let accent = Color(hex: 0xF2A516)
    /// Text and icons on the accent. #1B1300
    public static let onAccent = Color(hex: 0x1B1300)
    /// Primary buttons at rest are white with dark text.
    public static let primaryFill = text
    public static let onPrimary = background
    /// The focus ring on TV and for keyboard focus elsewhere.
    public static let focusRing = text
    /// Connected / done. #3DD68C
    public static let success = Color(hex: 0x3DD68C)
    /// Errors. #FF6B6B
    public static let error = Color(hex: 0xFF6B6B)

    /// Avatar colours for Home users without a picture, picked by a stable hash of the name.
    public static let avatars: [Color] = [
        Color(hex: 0x5B7CFA), Color(hex: 0xE0703A), Color(hex: 0x3DB08A), Color(hex: 0x7D6BD8),
        Color(hex: 0xD45A8C), Color(hex: 0x3A9BD9),
    ]

    /// Placeholder tones for artwork that hasn't loaded and has no ambient colours.
    public static let artworkPlaceholder = Color(hex: 0x1C2027)
    /// The dim tile wall behind the welcome screen.
    public static let wallTones: [Color] = [
        Color(hex: 0x2A3A4A), Color(hex: 0x4A2F2A), Color(hex: 0x2F4A3A), Color(hex: 0x3A2A4A),
        Color(hex: 0x4A432A), Color(hex: 0x22323F), Color(hex: 0x3F2238), Color(hex: 0x28403F),
    ]
    /// Behind the picture in the player, and around it (letterboxing).
    public static let videoBackground = Color.black
    /// The system's red, for destructive controls (a list's remove button).
    public static let destructive = Color.red
    /// QR code modules (on a `text`-coloured card): the background colour.
    public static let qrModules = CIColor(red: 0x0B / 255, green: 0x0C / 255, blue: 0x0F / 255)

    /// A colour that comes from data rather than the theme: a title's ambient colours from the
    /// server, the user's subtitle colour.
    public static func color(red: Double, green: Double, blue: Double) -> Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }

    /// A neutral grey for drawn objects (the record disc's vinyl and metal), 0 black to 1 white.
    public static func grey(_ white: Double) -> Color { Color(white: white) }
}

public extension Color {
    /// `Color(hex: 0xF2A516)`, sRGB.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}
