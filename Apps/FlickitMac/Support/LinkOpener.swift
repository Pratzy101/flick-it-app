import AppKit
import Carbon.OpenScripting
import FlickCore
import OSLog

/// Opens flicked links in one reused browser tab (D42): each new link replaces the page in the tab
/// the previous one opened, so a video from the last link stops instead of playing over the next.
///
/// Works with Safari and Chromium browsers (Chrome, Brave, Edge, Vivaldi) through Apple Events;
/// macOS asks the owner once to allow it. With any other default browser, or if that permission is
/// refused, links open in a new tab as before.
///
/// Safety: each script's source is fixed (the browser's bundle ID comes from the allow-list below,
/// never from received data), and the link is passed as a handler parameter, never spliced into the
/// script. Only http and https links reach this type (`AppModel.isWebLink`).
@MainActor
final class LinkOpener {
    enum Family: Equatable {
        case safari
        case chromium
    }

    static let supported: [String: Family] = [
        "com.apple.Safari": .safari,
        "com.google.Chrome": .chromium,
        "com.brave.Browser": .chromium,
        "com.microsoft.edgemac": .chromium,
        "com.vivaldi.Vivaldi": .chromium,
    ]

    /// The tab flicked links go to: a Safari window (whose current tab is used) or a Chromium tab.
    private struct Target: Equatable {
        var bundleID: String
        var windowID: Int32
        var tabID: Int32
    }

    private let log = Logger(subsystem: FlickBundle.logSubsystem, category: "Links")
    private var target: Target?
    private var refused: Set<String> = []
    private var scripts: [String: NSAppleScript] = [:]
    private var busy = false

    func open(_ link: URL) {
        guard !busy else {
            NSWorkspace.shared.open(link)
            return
        }
        guard let browser = Self.defaultBrowser(), let family = Self.supported[browser.bundleID],
              !refused.contains(browser.bundleID) else {
            NSWorkspace.shared.open(link)
            return
        }
        busy = true
        Task {
            defer { busy = false }
            await openReusingTab(link, bundleID: browser.bundleID, appURL: browser.appURL, family: family)
        }
    }

    private func openReusingTab(_ link: URL, bundleID: String, appURL: URL, family: Family) async {
        // Apple Events need the browser running; the script then makes its own tab.
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
            target = nil
        }
        // Ask for permission off the main thread: macOS may show its consent prompt here.
        let status = await Task.detached { Self.permission(for: bundleID) }.value
        guard status == noErr else {
            if status == OSStatus(errAEEventNotPermitted) {
                log.notice("Not allowed to control \(bundleID, privacy: .public); links open in new tabs")
                refused.insert(bundleID)
            } else {
                log.notice("Couldn't check control of \(bundleID, privacy: .public): \(status, privacy: .public)")
            }
            NSWorkspace.shared.open(link)
            return
        }
        let previous = target?.bundleID == bundleID ? target : nil
        guard let script = script(for: bundleID, family: family),
              let result = Self.run(script, link: link, previous: previous) else {
            log.notice("Reusing the tab failed in \(bundleID, privacy: .public); opening a new one")
            target = nil
            NSWorkspace.shared.open(link)
            return
        }
        target = Target(bundleID: bundleID, windowID: result.windowID, tabID: result.tabID)
        log.notice("Link opened in \(previous == nil ? "a new" : "the reused", privacy: .public) tab of \(bundleID, privacy: .public)")
    }

    // MARK: Browser and permission

    static func defaultBrowser() -> (bundleID: String, appURL: URL)? {
        guard let probe = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: probe),
              let bundleID = Bundle(url: appURL)?.bundleIdentifier else { return nil }
        return (bundleID, appURL)
    }

    nonisolated private static func permission(for bundleID: String) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let address = target.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, true)
    }

    // MARK: Scripts

    private func script(for bundleID: String, family: Family) -> NSAppleScript? {
        if let cached = scripts[bundleID] { return cached }
        guard let script = NSAppleScript(source: Self.source(for: bundleID, family: family)) else { return nil }
        var error: NSDictionary?
        guard script.compileAndReturnError(&error) else {
            log.error("Link script for \(bundleID, privacy: .public) didn't compile: \(String(describing: error), privacy: .public)")
            return nil
        }
        scripts[bundleID] = script
        return script
    }

    /// The handler `flicklink(theURL, windowID, tabID)` navigates the remembered tab when it still
    /// exists, otherwise opens a new one, and returns `{windowID, tabID}` (Safari: tab ID 0, since
    /// its tabs have no ID; its window's current tab is used).
    static func source(for bundleID: String, family: Family) -> String {
        switch family {
        case .safari:
            return """
            on flicklink(theURL, windowID, tabID)
                tell application id "\(bundleID)"
                    activate
                    if windowID > 0 and (exists window id windowID) then
                        set URL of current tab of window id windowID to theURL
                        return {windowID, 0}
                    end if
                    make new document with properties {URL:theURL}
                    return {id of front window, 0}
                end tell
            end flicklink
            """
        case .chromium:
            return """
            on flicklink(theURL, windowID, tabID)
                tell application id "\(bundleID)"
                    activate
                    if windowID > 0 and (exists window id windowID) then
                        tell window id windowID
                            if (exists tab id tabID) then
                                set URL of tab id tabID to theURL
                                return {windowID, tabID}
                            end if
                        end tell
                    end if
                    if (count of windows) is 0 then
                        make new window
                        set w to front window
                        set URL of active tab of w to theURL
                        return {id of w, id of active tab of w}
                    end if
                    set w to front window
                    tell w to set newTab to make new tab with properties {URL:theURL}
                    return {id of w, id of newTab}
                end tell
            end flicklink
            """
        }
    }

    private static func run(_ script: NSAppleScript, link: URL, previous: Target?) -> (windowID: Int32, tabID: Int32)? {
        let parameters = NSAppleEventDescriptor.list()
        parameters.insert(NSAppleEventDescriptor(string: link.absoluteString), at: 1)
        parameters.insert(NSAppleEventDescriptor(int32: previous?.windowID ?? 0), at: 2)
        parameters.insert(NSAppleEventDescriptor(int32: previous?.tabID ?? 0), at: 3)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setDescriptor(NSAppleEventDescriptor(string: "flicklink"), forKeyword: AEKeyword(keyASSubroutineName))
        event.setDescriptor(parameters, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        guard error == nil, result.numberOfItems == 2,
              let window = result.atIndex(1)?.int32Value, let tab = result.atIndex(2)?.int32Value,
              window > 0 else { return nil }
        return (window, tab)
    }
}
