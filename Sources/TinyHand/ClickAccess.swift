import ApplicationServices

/// How TinyHand keeps clicks away from the apps underneath.
enum ClickCatcher {
    /// An event tap. Needs permission to control every app.
    case tap
    /// The overlay window takes the clicks itself. Needs no permission.
    case window
}

enum ClickAccess {
    // New in macOS 27.3, looked up at runtime because the app still runs on macOS 13.
    private static let targetKey = symbol("kAXTrustedCheckOptionTargetBundleIdentifier")
    private static let allApplications = symbol("kAXTrustedCheckTargetAllApplications")

    /// macOS 27.3 can limit the permission to chosen apps. AXIsProcessTrusted() is then true and an
    /// event tap still installs, but the tap never receives an event.
    private static var hasScopedAccess: Bool {
        targetKey != nil && allApplications != nil
    }

    static var controlsAllApps: Bool {
        guard let key = targetKey, let all = allApplications else {
            return AXIsProcessTrusted()
        }
        return AXIsProcessTrustedWithOptions([key: all] as CFDictionary)
    }

    /// nil when the user has to grant permission first, which only happens before macOS 27.3.
    static var catcher: ClickCatcher? {
        catcher(controlsAllApps: controlsAllApps, hasScopedAccess: hasScopedAccess)
    }

    static func catcher(controlsAllApps: Bool, hasScopedAccess: Bool) -> ClickCatcher? {
        if controlsAllApps {
            return .tap
        }
        return hasScopedAccess ? .window : nil
    }

    private static func symbol(_ name: String) -> CFString? {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let address = dlsym(defaultHandle, name) else {
            return nil
        }
        return address.assumingMemoryBound(to: CFString?.self).pointee
    }
}
