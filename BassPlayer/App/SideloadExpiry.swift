import Foundation

/// Reads the sideloaded provisioning profile (`embedded.mobileprovision`) to warn before
/// a 7-day free-account signature expires. Safe in simulator / unsigned builds (returns `nil`).
struct SideloadExpiry: Sendable {
    let expirationDate: Date

    var remaining: TimeInterval { expirationDate.timeIntervalSinceNow }
    var hoursRemaining: Int { max(0, Int(remaining / 3600)) }
    var daysRemaining: Int { max(0, Int(ceil(remaining / 86400))) }
    var isExpiringSoon: Bool { remaining > 0 && remaining < 36 * 3600 }

    var summaryText: String {
        if remaining <= 0 {
            return "App signature expired"
        }
        if hoursRemaining < 48 {
            return "Expires in \(max(1, hoursRemaining)) h"
        }
        return "Expires in \(daysRemaining) days"
    }

    static let current: SideloadExpiry? = load()

    private static func load() -> SideloadExpiry? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return parse(data)
    }

    static func parse(_ data: Data) -> SideloadExpiry? {
        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }
        let plistData = data[startRange.lowerBound..<endRange.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let expDate = plist["ExpirationDate"] as? Date else {
            return nil
        }
        return SideloadExpiry(expirationDate: expDate)
    }
}
