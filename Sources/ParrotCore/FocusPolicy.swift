import Foundation

/// Accessibility attributes describing the currently focused UI element.
public struct FocusSnapshot: Sendable, Equatable {
    public var role: String?
    public var subrole: String?
    public var isValueSettable: Bool
    public var isSelectedTextSettable: Bool
    public var hasSelectedTextRange: Bool
    public var isEnabled: Bool

    public init(
        role: String?,
        subrole: String? = nil,
        isValueSettable: Bool = false,
        isSelectedTextSettable: Bool = false,
        hasSelectedTextRange: Bool = false,
        isEnabled: Bool = true
    ) {
        self.role = role
        self.subrole = subrole
        self.isValueSettable = isValueSettable
        self.isSelectedTextSettable = isSelectedTextSettable
        self.hasSelectedTextRange = hasSelectedTextRange
        self.isEnabled = isEnabled
    }
}

public enum Delivery: Sendable, Equatable {
    /// Definitely a writable text field: insert and restore previous clipboard.
    case insert
    /// Uncertain target (e.g. web page or Electron): paste via promise and keep copy if unclaimed.
    case insertAndKeepCopy
    /// Not a text field or secure password field: clipboard only.
    case copyOnly
}

public enum FocusPolicy {
    public static let textRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]
    public static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenu", "AXMenuItem",
        "AXMenuBar", "AXMenuBarItem", "AXSlider", "AXImage", "AXLink", "AXTable", "AXOutline", "AXList",
        "AXBrowser", "AXRow", "AXCell", "AXColumn", "AXToolbar", "AXTabGroup", "AXDisclosureTriangle",
        "AXIncrementor", "AXColorWell", "AXStaticText", "AXDockItem", "AXScrollBar", "AXSplitter",
    ]
    /// Terminals and custom editors draw their own text canvas and often expose a plain group or nothing.
    public static let alwaysTextApps: Set<String> = [
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.Terminal",
        "org.alacritty",
        "io.alacritty",
        "dev.warp.Warp-Stable",
        "co.zeit.hyper",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "dev.zed.Zed",
    ]

    /// Decides how transcribed text should be delivered to the focused app.
    public static func decide(focus: FocusSnapshot?, bundleID: String?, hasFocusedWindow: Bool) -> Delivery {
        guard let bundleID else { return .copyOnly }

        if let focus, let role = focus.role {
            // Never paste or type into password fields.
            if focus.subrole == "AXSecureTextField" { return .copyOnly }
            if textRoles.contains(role) {
                let writable = focus.isValueSettable || focus.isSelectedTextSettable
                if writable && focus.isEnabled { return .insert }
                return alwaysTextApps.contains(bundleID) ? .insert : (focus.isEnabled ? .insertAndKeepCopy : .copyOnly)
            }
            if alwaysTextApps.contains(bundleID) { return .insert }
            // contenteditable regions often surface as AXGroup with a settable selection.
            if focus.isSelectedTextSettable && focus.hasSelectedTextRange { return .insert }
            // Browsers often report AXWebArea instead of the inner input element.
            if role == "AXWebArea" { return .insertAndKeepCopy }
            if nonTextRoles.contains(role) { return .copyOnly }
        }

        if alwaysTextApps.contains(bundleID) { return .insert }
        if bundleID == "com.apple.finder" || bundleID == "com.apple.dock" { return .copyOnly }
        return hasFocusedWindow ? .insertAndKeepCopy : .copyOnly
    }
}
