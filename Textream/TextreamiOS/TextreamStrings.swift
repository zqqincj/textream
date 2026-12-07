import Foundation

/// Reads the bundled Simplified Chinese strings regardless of the iPhone's
/// system language. SwiftUI views use the same zh-Hans locale environment.
enum TextreamStrings {
    private static let chineseBundle: Bundle = {
        guard let path = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return .main
        }
        return bundle
    }()

    static func string(_ key: String, comment: String = "") -> String {
        chineseBundle.localizedString(forKey: key, value: key, table: nil)
    }
}
