import SwiftUI

/// Shared type scale for app content, dialogs and the menu bar. System controls
/// keep native affordances, while emphasis changes weight rather than size.
enum SweeperType {
    static let hero = Font.system(size: 52, weight: .semibold)
    static let action = Font.system(size: 14, weight: .semibold)
    static let display = Font.system(size: 24, weight: .semibold)
    static let title = Font.system(size: 20, weight: .semibold)
    static let heading = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let medium = Font.system(size: 13, weight: .medium)
    static let secondary = Font.system(size: 12)
    static let badge = Font.system(size: 12, weight: .semibold)
}
