import Foundation

struct SubtitleSettings: Equatable {
    struct Style: Equatable {
        static let effectRange = 0...8

        var fontFamily: String?
        var overridesOutlineAndShadow = false
        var outlineWidth = 2
        var shadowDistance = 1
    }

    static let scaleRange = 50...200
    static let positionRange = 0...30
    static let delayRange = -5_000...5_000
    private static let storageKey = "macrife.subtitles"

    var scale = 100
    var verticalPosition = 0
    var delayMilliseconds = 0
    var style = Style()

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let stored = defaults.dictionary(forKey: storageKey) ?? [:]
        let fontFamily = stored["fontFamily"] as? String ?? ""
        return Self(
            scale: clamped(stored["scale"] as? Int ?? 100, to: scaleRange),
            verticalPosition: clamped(stored["verticalPosition"] as? Int ?? 0, to: positionRange),
            delayMilliseconds: clamped(stored["delayMilliseconds"] as? Int ?? 0, to: delayRange),
            style: Style(
                fontFamily: fontFamily.isEmpty || fontFamily.utf8.contains(0) ? nil : fontFamily,
                overridesOutlineAndShadow: stored["overridesOutlineAndShadow"] as? Bool ?? false,
                outlineWidth: clamped(stored["outlineWidth"] as? Int ?? 2, to: Style.effectRange),
                shadowDistance: clamped(stored["shadowDistance"] as? Int ?? 1, to: Style.effectRange)
            )
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set([
            "scale": scale,
            "verticalPosition": verticalPosition,
            "delayMilliseconds": delayMilliseconds,
            "fontFamily": style.fontFamily ?? "",
            "overridesOutlineAndShadow": style.overridesOutlineAndShadow,
            "outlineWidth": style.outlineWidth,
            "shadowDistance": style.shadowDistance,
        ], forKey: Self.storageKey)
    }

    func hasSameAppearance(as other: Self) -> Bool {
        scale == other.scale && verticalPosition == other.verticalPosition && style == other.style
    }

    func subtitleTime(for playbackTime: Double) -> Double {
        playbackTime - Double(delayMilliseconds) / 1_000
    }

    private static func clamped(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
