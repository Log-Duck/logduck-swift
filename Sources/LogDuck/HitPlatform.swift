import Foundation

/// The platform a hit is reported from, as the server names them (`HIT_PLATFORMS`
/// in its `hit.ts`). It drops a hit whose platform it does not know.
enum HitPlatform {
    static let current: String = {
        #if targetEnvironment(macCatalyst) || os(macOS)
            return "macos"
        #elseif os(iOS)
            var onMac = false
            if #available(iOS 14.0, *) { onMac = ProcessInfo.processInfo.isiOSAppOnMac }
            return iOS(model: deviceModel(), onMac: onMac)
        #elseif os(tvOS)
            return "tvos"
        #elseif os(watchOS)
            return "watchos"
        #elseif os(visionOS)
            return "visionos"
        #else
            return "linux"
        #endif
    }()

    /// An iPad and an iPhone run the same binary, so only the device tells them
    /// apart. An app built for them can also run on a Mac.
    static func iOS(model: String, onMac: Bool) -> String {
        if onMac { return "macos" }
        return model.hasPrefix("iPad") ? "ipados" : "ios"
    }

    #if os(iOS)
        /// The hardware's own name, such as `iPad16,3`. Not `UIDevice`: that
        /// belongs to the main thread, and its idiom says iPhone for an
        /// iPhone-only app on an iPad.
        private static func deviceModel() -> String {
            if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
                return simulated
            }
            var info = utsname()
            uname(&info)
            return withUnsafeBytes(of: &info.machine) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
    #endif
}
