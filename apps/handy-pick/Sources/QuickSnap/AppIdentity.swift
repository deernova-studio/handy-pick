import Foundation

enum AppIdentity {
    static var displayName: String {
        L10n.bundle.localizedString(forKey: "CFBundleDisplayName", value: "HandyPick", table: "InfoPlist")
    }
}
