import Foundation
import AVFoundation
import Combine

/// Remembers a separate `bass.leadMs` setting per active audio output route
/// (e.g. Built-in Audio Pods vs. AirPods Pro vs. HDMI) and switches automatically
/// when `AVAudioSession` changes output routes, including live during playback.
@MainActor
final class BassRouteProfiles: ObservableObject {
    static let shared = BassRouteProfiles()

    private static let routeLeadsKey = "bass.routeLeads"
    private static let activeLeadKey = "bass.leadMs"
    static let leadRange = 0...300

    @Published private(set) var currentRouteName: String = "Default"
    @Published var currentLeadMs: Int = 0 {
        didSet {
            if !isSyncing {
                setLeadMs(currentLeadMs)
            }
        }
    }
    @Published private(set) var savedRoutes: [(name: String, leadMs: Int)] = []

    private var profiles: [String: Int] = [:]
    private var isSyncing = false
    private var routeObserver: NSObjectProtocol?

    private init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.dictionary(forKey: Self.routeLeadsKey) as? [String: Int] {
            for (name, ms) in raw {
                profiles[name] = Self.clamp(ms)
            }
        }

        let routeName = Self.activeRouteName()
        let legacyLead = Self.clamp(defaults.integer(forKey: Self.activeLeadKey))
        if profiles[routeName] == nil {
            profiles[routeName] = legacyLead
            defaults.set(profiles, forKey: Self.routeLeadsKey)
        }

        let activeLead = Self.clamp(profiles[routeName] ?? legacyLead)
        currentRouteName = routeName
        isSyncing = true
        currentLeadMs = activeLead
        isSyncing = false

        if defaults.integer(forKey: Self.activeLeadKey) != activeLead {
            defaults.set(activeLead, forKey: Self.activeLeadKey)
        }
        rebuildSavedRoutes()

        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleRouteChange()
            }
        }
    }

    func setLeadMs(_ ms: Int) {
        let clamped = Self.clamp(ms)
        isSyncing = true
        if currentLeadMs != clamped {
            currentLeadMs = clamped
        }
        isSyncing = false

        profiles[currentRouteName] = clamped
        let defaults = UserDefaults.standard
        defaults.set(profiles, forKey: Self.routeLeadsKey)
        defaults.set(clamped, forKey: Self.activeLeadKey)
        rebuildSavedRoutes()
    }

    private func handleRouteChange() {
        let routeName = Self.activeRouteName()
        guard routeName != currentRouteName else { return }

        let defaults = UserDefaults.standard
        let ms: Int
        if let saved = profiles[routeName] {
            ms = Self.clamp(saved)
        } else {
            ms = Self.clamp(defaults.integer(forKey: Self.activeLeadKey))
            profiles[routeName] = ms
            defaults.set(profiles, forKey: Self.routeLeadsKey)
        }

        currentRouteName = routeName
        isSyncing = true
        if currentLeadMs != ms {
            currentLeadMs = ms
        }
        isSyncing = false

        defaults.set(ms, forKey: Self.activeLeadKey)
        rebuildSavedRoutes()
        DiagLog.log("audio route → \(routeName) (bass lead \(ms) ms)", "bass")
    }

    private func rebuildSavedRoutes() {
        savedRoutes = profiles
            .map { (name: $0.key, leadMs: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func activeRouteName() -> String {
        let raw = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "Default" : raw
    }

    private static func clamp(_ ms: Int) -> Int {
        max(leadRange.lowerBound, min(leadRange.upperBound, ms))
    }
}
