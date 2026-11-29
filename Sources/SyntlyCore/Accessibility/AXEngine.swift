import Foundation
import AppKit
import ApplicationServices
import Carbon

public struct FocusedTextContext: Equatable {
    public let appName: String
    public let bundleID: String?
    public let pid: pid_t
    public let fullText: String
    public let selectedText: String?
    public let selectedRange: NSRange?
    /// Screen frame in AppKit coordinates (bottom-left origin) suitable for positioning an `NSPanel`
    public let anchorAppKitPoint: CGPoint

    public init(
        appName: String,
        bundleID: String?,
        pid: pid_t,
        fullText: String,
        selectedText: String? = nil,
        selectedRange: NSRange? = nil,
        anchorAppKitPoint: CGPoint = CGPoint(x: 300, y: 300)
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.fullText = fullText
        self.selectedText = selectedText
        self.selectedRange = selectedRange
        self.anchorAppKitPoint = anchorAppKitPoint
    }

    public var activeParagraphRange: NSRange {
        let nsText = fullText as NSString
        guard nsText.length > 0 else { return NSRange(location: 0, length: 0) }
        if let sel = selectedRange, sel.location <= nsText.length {
            let safeRange = NSRange(location: min(sel.location, max(0, nsText.length - 1)), length: 0)
            return nsText.paragraphRange(for: safeRange)
        }
        return NSRange(location: 0, length: nsText.length)
    }

    public var activeParagraph: String {
        guard !fullText.isEmpty else { return "" }
        let nsText = fullText as NSString
        return nsText.substring(with: activeParagraphRange)
    }

    /// Returns the UTF-16 range to analyze for live proofreading.
    /// For typical messages and multi-line bulleted/numbered lists (<= 1500 UTF-16 code units),
    /// analyzes the full text so all bullet items and surrounding lines are checked together
    /// with accurate full-text UTF-16 offsets. For longer documents, analyzes the active paragraph,
    /// capped at a clean word-aligned window around the caret for arbitrarily long single paragraphs.
    public var analysisRange: NSRange {
        let nsText = fullText as NSString
        guard nsText.length > 0 else { return NSRange(location: 0, length: 0) }
        if nsText.length <= 1500 {
            return NSRange(location: 0, length: nsText.length)
        }
        let paraRange = activeParagraphRange
        let maxWindow = 1500
        guard paraRange.length > maxWindow else {
            return paraRange
        }

        // Single huge paragraph (> 1500 UTF-16 units): take a caret-centered window
        // (~1150 units before caret, ~350 units after) aligned cleanly at word/composed boundaries.
        let paraEnd = paraRange.location + paraRange.length
        let caret = min(max(paraRange.location, selectedRange?.location ?? paraEnd), paraEnd)

        var start = max(paraRange.location, caret - 1150)
        var end = min(paraEnd, start + maxWindow)
        if end == paraEnd {
            start = max(paraRange.location, end - maxWindow)
        }

        // Advance `start` past any partial leading word unless anchored at paragraph start
        if start > paraRange.location {
            let seq = nsText.rangeOfComposedCharacterSequence(at: start)
            start = seq.location
            while start < caret {
                let ch = nsText.character(at: start)
                if ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == 0x00A0 {
                    start += 1
                    break
                }
                start += 1
            }
            // Skip consecutive whitespace after break
            while start < caret {
                let ch = nsText.character(at: start)
                if ch == 0x20 || ch == 0x09 || ch == 0x00A0 {
                    start += 1
                } else {
                    break
                }
            }
        }

        // Advance `end` to finish any trailing partial word within a small margin
        if end < paraEnd {
            let seq = nsText.rangeOfComposedCharacterSequence(at: end)
            end = min(paraEnd, seq.location + seq.length)
            let limit = min(paraEnd, end + 64)
            while end < limit {
                let ch = nsText.character(at: end)
                if ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == 0x00A0 {
                    break
                }
                end += 1
            }
        }

        return NSRange(location: start, length: max(0, end - start))
    }

    public var analysisText: String {
        guard !fullText.isEmpty else { return "" }
        let nsText = fullText as NSString
        return nsText.substring(with: analysisRange)
    }
}

public protocol AXEngineDelegate: AnyObject {
    func axEngineDidUpdateContext(_ context: FocusedTextContext?)
    func axEngineDidChangeTrustStatus(_ isTrusted: Bool)
}

/// Abstraction over low-level AXUIElement attribute operations and clipboard paste
/// so unit/E2E tests can deterministically simulate Chromium/Electron/Slack DOM offset drift.
public protocol AXElementAccessing: AnyObject {
    func copyString(_ element: AXUIElement, attribute: String) -> String?
    func copyRange(_ element: AXUIElement, attribute: String) -> NSRange?
    func setRange(_ element: AXUIElement, attribute: String, range: NSRange) -> AXError
    func setString(_ element: AXUIElement, attribute: String, value: String) -> AXError
    func isChromiumOrElectron(_ element: AXUIElement) -> Bool?
    func performPaste(_ text: String) -> Bool
}

public final class AXEngine {
    public static let shared = AXEngine()

    public weak var delegate: AXEngineDelegate?
    public private(set) var isTrusted: Bool = AXIsProcessTrusted()
    /// Optional hook used by End-to-End tests to intercept and verify in-place text replacements without mutating external windows.
    public var testReplacementHandler: ((_ issue: WritingIssue?, _ resultingText: String) -> Bool)?
    /// Optional low-level element accessor used by tests to simulate Chromium/Electron DOM selection offset drift.
    public var elementAccessor: AXElementAccessing?

    private var currentObserver: AXObserver?
    private var observedPID: pid_t = 0
    private var lastFocusedElement: AXUIElement?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var trustPollTimer: Timer?
    private var pendingHydrationWorkItems: [DispatchWorkItem] = []
    private var pendingPollWorkItem: DispatchWorkItem?
    private var lastEmittedContext: FocusedTextContext?
    private var lastChromiumWakeTime: CFAbsoluteTime = 0
    public private(set) var isApplyingReplacement: Bool = false

    public init() {}

    public func setTestingFocusedElement(_ element: AXUIElement?) {
        self.lastFocusedElement = element
    }

    // MARK: - Lifecycle & Permissions

    public func start() {
        // Silently check trust status on startup; never trigger an invasive OS modal prompt automatically.
        checkTrust(prompt: false)
        setupWorkspaceNotifications()
        startTrustPolling()

        if let frontApp = NSWorkspace.shared.frontmostApplication {
            attachToApplication(frontApp)
        }
    }

    public func stop() {
        detachObserver()
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
        trustPollTimer?.invalidate()
        trustPollTimer = nil
    }

    @discardableResult
    public func checkTrust(prompt: Bool) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if trusted != isTrusted {
            isTrusted = trusted
            delegate?.axEngineDidChangeTrustStatus(trusted)
        }
        return trusted
    }

    public func openSystemAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func startTrustPolling() {
        trustPollTimer?.invalidate()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let wasTrusted = self.isTrusted
            let nowTrusted = self.checkTrust(prompt: false)
            guard nowTrusted, let frontApp = NSWorkspace.shared.frontmostApplication else { return }

            if !wasTrusted {
                self.attachToApplication(frontApp)
                return
            }

            let pid = frontApp.processIdentifier
            guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return }

            // Keep Chromium / Electron web content accessibility awake!
            // Chrome 116+ AutoDisableAccessibility turns off Blink renderer AX trees during video playback or idle scrolling
            // while top-Chrome UI (Omnibox) remains active. Refreshing AXEnhancedUserInterface prevents renderer AX sleep.
            if Self.isChromiumOrElectronApp(bundleID: frontApp.bundleIdentifier, appName: frontApp.localizedName) {
                let wasEnhanced = self.isEnhancedUserInterfaceEnabled(pid: pid)
                self.enableElectronAccessibility(pid: pid)
                if self.observedPID != pid || self.currentObserver == nil {
                    self.attachToApplication(frontApp)
                } else if !wasEnhanced || self.lastEmittedContext == nil {
                    self.pollCurrentFocusedElement()
                }
            }
        }
    }

    // MARK: - App Activation & AXObserver Setup

    private func setupWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        let token = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self.attachToApplication(app)
        }
        workspaceTokens.append(token)
    }

    public func attachToApplication(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            return
        }

        guard checkTrust(prompt: false) else { return }

        // Always assert Electron / Chromium accessibility DOM tree flags on app activation
        // (Chrome can auto-disable web renderer accessibility after idle/video playback even for the same PID).
        let isChromiumApp = Self.isChromiumOrElectronApp(bundleID: app.bundleIdentifier, appName: app.localizedName)
        let wasEnhanced = isChromiumApp ? isEnhancedUserInterfaceEnabled(pid: pid) : true
        enableElectronAccessibility(pid: pid)
        if isChromiumApp && !wasEnhanced {
            scheduleHydrationPolls()
        }

        if observedPID == pid, currentObserver != nil {
            pollCurrentFocusedElement()
            return
        }

        detachObserver()
        observedPID = pid

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon = refcon else { return }
            let engine = Unmanaged<AXEngine>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            DispatchQueue.main.async {
                engine.handleAXNotification(notifName)
            }
        }

        let err = AXObserverCreate(pid, callback, &observer)
        guard err == .success, let axObserver = observer else {
            pollCurrentFocusedElement()
            return
        }

        currentObserver = axObserver
        let appElement = AXUIElementCreateApplication(pid)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let notifications: [String] = [
            kAXFocusedUIElementChangedNotification,
            kAXValueChangedNotification,
            kAXSelectedTextChangedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification
        ]

        for notif in notifications {
            AXObserverAddNotification(axObserver, appElement, notif as CFString, selfPtr)
        }

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(axObserver),
            .defaultMode
        )

        pollCurrentFocusedElement()
    }

    private func detachObserver() {
        pendingPollWorkItem?.cancel()
        pendingPollWorkItem = nil
        for item in pendingHydrationWorkItems { item.cancel() }
        pendingHydrationWorkItems.removeAll()
        lastEmittedContext = nil
        if let observer = currentObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .defaultMode
            )
        }
        currentObserver = nil
        observedPID = 0
    }

    private func isEnhancedUserInterfaceEnabled(pid: pid_t) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, &ref) == .success,
              let boolVal = ref as? Bool else {
            return false
        }
        return boolVal
    }

    private func enableElectronAccessibility(pid: pid_t) {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    private func scheduleHydrationPolls() {
        for item in pendingHydrationWorkItems { item.cancel() }
        pendingHydrationWorkItems.removeAll()
        for delay in [0.15, 0.45] {
            let item = DispatchWorkItem { [weak self] in
                self?.pollCurrentFocusedElement()
            }
            pendingHydrationWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func wakeChromiumAccessibilityIfNeeded(for app: NSRunningApplication) {
        guard Self.isChromiumOrElectronApp(bundleID: app.bundleIdentifier, appName: app.localizedName) else {
            return
        }
        let pid = app.processIdentifier
        let now = CFAbsoluteTimeGetCurrent()
        if !isEnhancedUserInterfaceEnabled(pid: pid) || (now - lastChromiumWakeTime) > 1.5 {
            lastChromiumWakeTime = now
            enableElectronAccessibility(pid: pid)
            scheduleHydrationPolls()
        }
    }

    private func handleAXNotification(_ notification: String) {
        pendingPollWorkItem?.cancel()
        // Focus changes resolve near-instantly (15ms to fold duplicate Chromium focus bursts).
        // Value / selection / window notifications coalesce at 60ms so ValueChanged + SelectedTextChanged
        // for a single keystroke merge into one IPC read and rapid typing never stalls the target app.
        let delay: TimeInterval = (notification == kAXFocusedUIElementChangedNotification) ? 0.015 : 0.06
        let item = DispatchWorkItem { [weak self] in
            self?.pendingPollWorkItem = nil
            self?.pollCurrentFocusedElement()
        }
        pendingPollWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Inspect Focused Text Element

    public func pollCurrentFocusedElement() {
        pendingPollWorkItem?.cancel()
        pendingPollWorkItem = nil

        if isApplyingReplacement && elementAccessor == nil {
            return
        }

        guard checkTrust(prompt: false) else {
            lastEmittedContext = nil
            delegate?.axEngineDidUpdateContext(nil)
            return
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            lastEmittedContext = nil
            delegate?.axEngineDidUpdateContext(nil)
            return
        }

        // Ignore Syntly's own floating windows unless testing in Writing Pad
        if frontApp.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }

        guard let rawElement = copyFocusedElement(for: frontApp.processIdentifier) else {
            wakeChromiumAccessibilityIfNeeded(for: frontApp)
            lastEmittedContext = nil
            delegate?.axEngineDidUpdateContext(nil)
            return
        }

        var element = rawElement
        let drillableContainerRoles: Set<String> = [
            kAXApplicationRole as String,
            kAXWindowRole as String,
            kAXSheetRole as String,
            kAXDrawerRole as String,
            kAXScrollAreaRole as String,
            kAXSplitGroupRole as String,
            kAXTabGroupRole as String,
            "AXWebArea",
            "AXGroup"
        ]

        // Drill down through container elements to find the innermost focused input,
        // remembering any editable ancestor so drilling into an inner span/leaf never loses editability.
        var fallbackEditableAncestor: AXUIElement?
        var drillDepth = 0
        while drillDepth < 6 {
            let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
            guard drillableContainerRoles.contains(role) else { break }
            var dummyPrefetch: String?
            if isEditableTextElement(element, prefetchedValue: &dummyPrefetch) && role != "AXWebArea" {
                fallbackEditableAncestor = element
            }
            var innerFocusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &innerFocusedRef) == .success,
               let innerRef = innerFocusedRef {
                let inner = innerRef as! AXUIElement
                if CFEqual(inner, element) { break }
                element = inner
                drillDepth += 1
            } else {
                break
            }
        }

        // In Chromium / WebKit web content (e.g. YouTube #contenteditable-root, Gmail, Notion, ProseMirror),
        // focus may sit on an inner paragraph/span/AXGenericContainer; climb to the root editable DOM element.
        var isConfirmedEditableRoot = false
        if let highestEditable = copyElementAttribute(element, attribute: "AXHighestEditableAncestor") {
            element = highestEditable
            isConfirmedEditableRoot = true
        } else if let editableAncestor = copyElementAttribute(element, attribute: "AXEditableAncestor") {
            element = editableAncestor
            isConfirmedEditableRoot = true
        }

        // Security guardrail: Never inspect password / secure text fields
        if isSecureTextField(element) {
            lastEmittedContext = nil
            delegate?.axEngineDidUpdateContext(nil)
            return
        }

        var prefetchedValue: String?
        if !isConfirmedEditableRoot && !isEditableTextElement(element, prefetchedValue: &prefetchedValue) {
            if let fallback = fallbackEditableAncestor,
               !isSecureTextField(fallback),
               isEditableTextElement(fallback, prefetchedValue: &prefetchedValue) {
                element = fallback
            } else {
                // If Chrome's web accessibility tree was asleep (returning only an unhydrated window/group)
                // or a dynamic web input (like YouTube's comment box) is mid-mount, wake & re-poll shortly.
                wakeChromiumAccessibilityIfNeeded(for: frontApp)
                lastEmittedContext = nil
                delegate?.axEngineDidUpdateContext(nil)
                return
            }
        }

        lastFocusedElement = element

        let readResult = readElementTextWithSource(
            element,
            prefetchedValue: prefetchedValue,
            isConfirmedEditableRoot: isConfirmedEditableRoot
        )
        let rawFullText = readResult.text
        let selectedRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
        let fullText = isPlaceholderText(
            rawFullText,
            for: element,
            selectedRange: selectedRange,
            cameFromDirectAXValue: readResult.cameFromDirectAXValue
        ) ? "" : rawFullText
        // Skip kAXSelectedTextAttribute IPC completely when empty/placeholder or selection length == 0
        let selectedText: String? = (!fullText.isEmpty && (selectedRange == nil || selectedRange!.length > 0))
            ? copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
            : nil
        let anchorPoint = resolveAnchorAppKitPoint(for: element, selectedRange: selectedRange)

        let context = FocusedTextContext(
            appName: frontApp.localizedName ?? "App",
            bundleID: frontApp.bundleIdentifier,
            pid: frontApp.processIdentifier,
            fullText: fullText,
            selectedText: selectedText,
            selectedRange: selectedRange,
            anchorAppKitPoint: anchorPoint
        )

        if context == lastEmittedContext {
            return
        }
        lastEmittedContext = context

        delegate?.axEngineDidUpdateContext(context)
    }

    // MARK: - Replacing Text (3-Tier Fallback Cascade with Selection Calibration)

    /// Normalizes 1-to-1 BMP typographic variants (`\u{00A0}` non-breaking space -> `' '`,
    /// curly apostrophes `’`/`‘` -> `'`, curly quotes `“`/`”` -> `"`) while strictly preserving UTF-16 length.
    public static func normalizeTypographicCharacters(_ text: String) -> String {
        // Ultra-fast ASCII path: zero allocations when no non-ASCII typographic characters can be present
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            return text
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x00A0, 0x2007, 0x202F:
                scalars.append(UnicodeScalar(0x0020)!)
            case 0x2018, 0x2019, 0x02BC, 0xFF07:
                scalars.append(UnicodeScalar(0x0027)!)
            case 0x201C, 0x201D, 0xFF02:
                scalars.append(UnicodeScalar(0x0022)!)
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    public static func typographicallyEqual(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard (lhs as NSString).length == (rhs as NSString).length else { return false }
        return normalizeTypographicCharacters(lhs) == normalizeTypographicCharacters(rhs)
    }

    /// Returns true if `range` in `nsText` respects word boundaries at the start and end of `substring`
    /// whenever `substring` starts or ends with an alphanumeric character.
    public static func isWholeWordMatch(range: NSRange, of substring: String, in nsText: NSString) -> Bool {
        guard range.location != NSNotFound,
              range.length > 0,
              range.location + range.length <= nsText.length else {
            return false
        }
        let nsSub = substring as NSString
        guard nsSub.length > 0 else { return false }

        let alphanumerics = CharacterSet.alphanumerics
        func isWordUnit(_ unit: unichar) -> Bool {
            guard let scalar = UnicodeScalar(unit) else { return false }
            return alphanumerics.contains(scalar)
        }

        if isWordUnit(nsSub.character(at: 0)), range.location > 0 {
            if isWordUnit(nsText.character(at: range.location - 1)) {
                return false
            }
        }

        if isWordUnit(nsSub.character(at: nsSub.length - 1)), range.location + range.length < nsText.length {
            if isWordUnit(nsText.character(at: range.location + range.length)) {
                return false
            }
        }

        return true
    }

    /// Finds the occurrence of `substring` in `text` whose UTF-16 location is closest to `preferredUTF16Location`,
    /// preferring whole-word boundary matches over partial-word substring matches (e.g. matching standalone `"his"` over `"this"`),
    /// and tolerating `\u{00A0}` (`&nbsp;`) and smart quotes (`’`, `“`, `”`).
    public static func findBestOccurrenceRange(
        of substring: String,
        preferredUTF16Location: Int?,
        in text: String,
        preNormalizedNSString: NSString? = nil
    ) -> NSRange {
        guard !substring.isEmpty else { return NSRange(location: NSNotFound, length: 0) }
        let nsText = text as NSString
        let subLen = (substring as NSString).length
        guard subLen <= nsText.length else { return NSRange(location: NSNotFound, length: 0) }

        if let loc = preferredUTF16Location,
           loc >= 0,
           loc + subLen <= nsText.length {
            let exactRange = NSRange(location: loc, length: subLen)
            if typographicallyEqual(nsText.substring(with: exactRange), substring),
               isWholeWordMatch(range: exactRange, of: substring, in: nsText) {
                return exactRange
            }
        }

        let normText = preNormalizedNSString ?? (normalizeTypographicCharacters(text) as NSString)
        let normSub = normalizeTypographicCharacters(substring)

        var searchRange = NSRange(location: 0, length: normText.length)
        var bestWholeWordRange = NSRange(location: NSNotFound, length: 0)
        var bestWholeWordDistance = Int.max

        while searchRange.location < normText.length {
            let found = normText.range(of: normSub, options: [], range: searchRange)
            guard found.location != NSNotFound else { break }

            if isWholeWordMatch(range: found, of: normSub, in: normText) {
                let distance = preferredUTF16Location.map { abs(found.location - $0) } ?? found.location
                if distance < bestWholeWordDistance {
                    bestWholeWordDistance = distance
                    bestWholeWordRange = found
                }
            }

            let nextLoc = found.location + max(1, found.length)
            searchRange = NSRange(location: nextLoc, length: normText.length - nextLoc)
        }

        return bestWholeWordRange
    }

    /// Estimates candidate UTF-16 offset drifts caused by rich-text bullet / numbered list markers or CRLF line endings
    /// in Chromium/Electron/WebKit editors (where `kAXValueAttribute` includes `"• "`, `"1. "`, or `\r\n` sequences
    /// that count for fewer offsets in `kAXSelectedTextRangeAttribute`).
    public static func estimateListMarkerDrifts(in text: String, upTo utf16Location: Int) -> [Int] {
        let nsText = text as NSString
        let limit = min(max(0, utf16Location), nsText.length)
        guard limit > 0 else { return [] }

        let bulletChars = CharacterSet(charactersIn: "•◦▪▫▸‣⁃-*+☐☑✓✔")
        var bulletLineCount = 0
        var bulletPrefixTotalUnits = 0
        var numberedLineCount = 0
        var numberedPrefixTotalUnits = 0
        var crlfCount = 0

        // Count CRLF (\r\n) sequences prior to `limit`
        if limit >= 2 {
            var idx = 0
            while idx + 1 < limit {
                if nsText.character(at: idx) == 0x0D && nsText.character(at: idx + 1) == 0x0A {
                    crlfCount += 1
                    idx += 2
                } else {
                    idx += 1
                }
            }
        }

        var lineStart = 0
        while lineStart <= limit && lineStart < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = nsText.substring(with: lineRange)
            let nsLine = line as NSString

            // Count optional leading spaces/tabs
            var idx = 0
            while idx < nsLine.length {
                let ch = nsLine.character(at: idx)
                if ch == 0x20 || ch == 0x09 || ch == 0x00A0 {
                    idx += 1
                } else {
                    break
                }
            }

            if idx < nsLine.length {
                let firstScalar = UnicodeScalar(nsLine.character(at: idx))
                if let scalar = firstScalar, bulletChars.contains(scalar) {
                    var afterBullet = idx + 1
                    var spaceCount = 0
                    while afterBullet < nsLine.length {
                        let sp = nsLine.character(at: afterBullet)
                        if sp == 0x20 || sp == 0x09 || sp == 0x00A0 {
                            spaceCount += 1
                            afterBullet += 1
                        } else {
                            break
                        }
                    }
                    // Either a classic "• " prefix or a Unicode bullet symbol at the start of a list item
                    if spaceCount > 0 || (scalar.value >= 0x2022 && scalar.value <= 0x27FF) {
                        if lineRange.location + idx < limit {
                            bulletLineCount += 1
                            bulletPrefixTotalUnits += (idx + 1 + spaceCount)
                        }
                    }
                } else {
                    // Check for ordered list marker such as "1. ", "2. ", "10. ", "1) ", "a. ", "a) "
                    var markerEnd = idx
                    while markerEnd < nsLine.length {
                        let ch = nsLine.character(at: markerEnd)
                        if ch >= 0x30 && ch <= 0x39 {
                            markerEnd += 1
                        } else {
                            break
                        }
                    }
                    // Also support single alphabetic list markers ("a. ", "b) ")
                    if markerEnd == idx && idx + 2 < nsLine.length {
                        let ch = nsLine.character(at: idx)
                        let isAlpha = (ch >= 0x61 && ch <= 0x7A) || (ch >= 0x41 && ch <= 0x5A)
                        if isAlpha {
                            markerEnd = idx + 1
                        }
                    }
                    if markerEnd > idx && markerEnd + 1 < nsLine.length {
                        let punct = nsLine.character(at: markerEnd)
                        let spaceAfter = nsLine.character(at: markerEnd + 1)
                        if (punct == 0x2E || punct == 0x29) && (spaceAfter == 0x20 || spaceAfter == 0x09 || spaceAfter == 0x00A0) {
                            if lineRange.location + idx < limit {
                                numberedLineCount += 1
                                numberedPrefixTotalUnits += (markerEnd + 2 - idx)
                            }
                        }
                    }
                }
            }

            let nextStart = lineRange.location + lineRange.length
            if nextStart <= lineStart { break }
            lineStart = nextStart
        }

        var candidates: [Int] = []
        func appendUnique(_ drift: Int) {
            if drift != 0 && !candidates.contains(drift) {
                candidates.append(drift)
            }
        }

        if bulletLineCount > 0 {
            // In Slack/Chromium, each "• " (2 UTF-16 units in AXValue) counts as 1 unit in AXSelectedTextRange -> -1 per bullet
            appendUnique(-bulletLineCount)
            // If the editor counts 0 units for "• " -> -2 per bullet
            appendUnique(-(bulletLineCount * 2))
            appendUnique(-bulletPrefixTotalUnits)
            appendUnique(-(bulletPrefixTotalUnits - bulletLineCount))
        }

        if numberedLineCount > 0 {
            // In Chromium <ol><li>, "1. " (3 UTF-16 units in AXValue) counts as 1 unit in AXSelectedTextRange -> -(len - 1) per item
            appendUnique(-(numberedPrefixTotalUnits - numberedLineCount))
            appendUnique(-numberedPrefixTotalUnits)
            appendUnique(-numberedLineCount)
        }

        if bulletLineCount > 0 && numberedLineCount > 0 {
            let combinedSingle = -(bulletLineCount + (numberedPrefixTotalUnits - numberedLineCount))
            appendUnique(combinedSingle)
            appendUnique(-(bulletPrefixTotalUnits + numberedPrefixTotalUnits))
        }

        if crlfCount > 0 {
            appendUnique(-crlfCount)
            if bulletLineCount > 0 {
                appendUnique(-(bulletLineCount + crlfCount))
            }
            if numberedLineCount > 0 {
                appendUnique(-((numberedPrefixTotalUnits - numberedLineCount) + crlfCount))
            }
        }

        return candidates
    }

    /// Translates a DOM selection UTF-16 offset (from `kAXSelectedTextRangeAttribute` in Chromium/Electron/Slack)
    /// into the corresponding UTF-16 offset in `kAXValueAttribute` (which contains rich-text list markers like `"• "` or `"1. "`).
    public static func convertDOMSelectionToAXValueOffset(domLocation: Int, in fullText: String) -> Int {
        let nsText = fullText as NSString
        guard domLocation > 0, nsText.length > 0 else { return 0 }

        var currentDOM = 0
        var lineStartAX = 0

        @inline(__always)
        func isBulletUnit(_ ch: unichar) -> Bool {
            switch ch {
            case 0x2022, 0x25E6, 0x25AA, 0x25AB, 0x25B8, 0x2023, 0x2043,
                 0x002D, 0x002A, 0x002B, 0x2610, 0x2611, 0x2713, 0x2714:
                return true
            default:
                return false
            }
        }

        while lineStartAX < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: lineStartAX, length: 0))
            let lineEnd = lineRange.location + lineRange.length

            var markerLenAX = 0
            var markerLenDOM = 0

            var idx = lineRange.location
            while idx < lineEnd {
                let ch = nsText.character(at: idx)
                if ch == 0x20 || ch == 0x09 || ch == 0x00A0 { idx += 1 } else { break }
            }

            if idx < lineEnd, isBulletUnit(nsText.character(at: idx)) {
                var after = idx + 1
                while after < lineEnd {
                    let ch = nsText.character(at: after)
                    if ch == 0x20 || ch == 0x09 || ch == 0x00A0 { after += 1 } else { break }
                }
                markerLenAX = after - lineRange.location
                markerLenDOM = 1 // In Slack/Chromium DOM selection space, bullet markers occupy 1 unit
            } else if idx < lineEnd {
                var numEnd = idx
                while numEnd < lineEnd {
                    let ch = nsText.character(at: numEnd)
                    if ch >= 0x30 && ch <= 0x39 { numEnd += 1 } else { break }
                }
                if numEnd > idx && numEnd + 1 < lineEnd {
                    let punct = nsText.character(at: numEnd)
                    let sp = nsText.character(at: numEnd + 1)
                    if (punct == 0x2E || punct == 0x29) && (sp == 0x20 || sp == 0x09 || sp == 0x00A0) {
                        markerLenAX = (numEnd + 2) - lineRange.location
                        markerLenDOM = 1
                    }
                }
            }

            let contentLenAX = lineRange.length - markerLenAX
            let lineLenDOM = markerLenDOM + contentLenAX

            if currentDOM + lineLenDOM > domLocation || lineEnd >= nsText.length {
                let offsetInDOM = max(0, domLocation - currentDOM)
                let offsetInAX = markerLenAX + max(0, offsetInDOM - markerLenDOM)
                return min(lineRange.location + offsetInAX, nsText.length)
            }

            currentDOM += lineLenDOM
            if lineEnd <= lineStartAX { break }
            lineStartAX = lineEnd
        }
        return min(domLocation, nsText.length)
    }

    /// Computes the exact UTF-16 offset adjustment between `expected` and `actualAtRange`
    /// when `kAXSelectedTextAttribute` is shifted left or right due to rich-text / DOM markers.
    public static func computeRangeOffsetCorrection(expected: String, actualAtRange: String) -> Int? {
        if typographicallyEqual(expected, actualAtRange) { return 0 }
        let nsExpected = normalizeTypographicCharacters(expected) as NSString
        let nsActual = normalizeTypographicCharacters(actualAtRange) as NSString
        let expLen = nsExpected.length
        let actLen = nsActual.length
        guard expLen >= 2, actLen >= 1 else { return nil }

        let maxOverlap = min(expLen - 1, actLen)
        let minOverlap = expLen <= 3 ? 1 : max(2, expLen / 2)

        // Case 1: DOM selection is shifted to the RIGHT of `expected` (requires negative shift).
        // A suffix of `expected` matches a prefix of `actualAtRange`.
        if maxOverlap >= minOverlap {
            for overlap in stride(from: maxOverlap, through: minOverlap, by: -1) {
                if overlap < 2 && actLen > 1 { continue }
                let expectedSuffix = nsExpected.substring(from: expLen - overlap)
                let actualPrefix = nsActual.substring(to: overlap)
                if expectedSuffix == actualPrefix {
                    return -(expLen - overlap)
                }
            }
        }

        // Case 2: DOM selection is shifted to the LEFT of `expected` (requires positive shift).
        // A prefix of `expected` matches a suffix of `actualAtRange`.
        let minLeftOverlap = max(2, minOverlap)
        if maxOverlap >= minLeftOverlap {
            for overlap in stride(from: maxOverlap, through: minLeftOverlap, by: -1) {
                let expectedPrefix = nsExpected.substring(to: overlap)
                let actualSuffix = nsActual.substring(from: actLen - overlap)
                if expectedPrefix == actualSuffix {
                    return actLen - overlap
                }
            }
        }

        return nil
    }

    /// Selects `rawRange` and verifies `kAXSelectedTextAttribute` against `expectedOriginal`.
    /// If rich-text bullets or DOM list markers shift the selection offset (as in Slack/Chromium),
    /// calibrates the range using overlap detection, list marker drift estimation, and local search
    /// until `kAXSelectedTextAttribute` matches `expectedOriginal`.
    public func calibrateAndSelectRange(
        for expectedOriginal: String,
        rawRange: NSRange,
        in fullText: String,
        element: AXUIElement,
        isChromium: Bool
    ) -> NSRange? {
        guard rawRange.location != NSNotFound, rawRange.length > 0 else { return nil }

        let priorSelectionRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
        let listDrifts = Self.estimateListMarkerDrifts(in: fullText, upTo: rawRange.location)
        var triedLocations = Set<Int>()

        func restorePriorSelection() {
            if let prior = priorSelectionRange {
                _ = setRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute, range: prior)
            }
        }

        func tryLocation(_ loc: Int) -> (matched: Bool, actualText: String?) {
            guard loc >= 0 else { return (false, nil) }
            triedLocations.insert(loc)
            let candidate = NSRange(location: loc, length: rawRange.length)
            _ = setRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute, range: candidate)
            let actual = readSettledSelectedText(from: element, expectedRange: candidate, isChromium: isChromium)
            if let actual = actual {
                if Self.typographicallyEqual(actual, expectedOriginal) {
                    return (true, actual)
                }
                // Fallback for plain-text controls where kAXSelectedTextAttribute is unsupported (returns ""),
                // but kAXSelectedTextRangeAttribute was verified to match candidate.
                if actual.isEmpty && listDrifts.isEmpty {
                    let nsFull = fullText as NSString
                    if candidate.location + candidate.length <= nsFull.length {
                        let textAtCandidate = nsFull.substring(with: candidate)
                        if Self.typographicallyEqual(textAtCandidate, expectedOriginal) {
                            return (true, textAtCandidate)
                        }
                    }
                }
                return (false, actual)
            }
            return (false, nil)
        }

        // 1. Try rawRange first
        let initialAttempt = tryLocation(rawRange.location)
        if initialAttempt.matched {
            return rawRange
        }

        // Plain-text fast path: When there are no bullet points, numbered list markers, or CRLF line breaks
        // prior to `rawRange.location`, UTF-16 offsets in `kAXValueAttribute` and `kAXSelectedTextRangeAttribute`
        // are identical. If initialAttempt did not match, abort immediately to prevent out-of-order text corruption.
        if listDrifts.isEmpty {
            restorePriorSelection()
            return nil
        }

        // 2. If `kAXSelectedTextAttribute` returned shifted text in a list, compute exact overlap correction first
        if let actual = initialAttempt.actualText,
           !actual.isEmpty,
           let shift = Self.computeRangeOffsetCorrection(expected: expectedOriginal, actualAtRange: actual) {
            let correctedLoc = rawRange.location + shift
            if correctedLoc >= 0 && !triedLocations.contains(correctedLoc) {
                let attempt = tryLocation(correctedLoc)
                if attempt.matched {
                    return NSRange(location: correctedLoc, length: rawRange.length)
                }
            }
        }

        // 3. Try estimated list marker drifts (handles bullets, numbered lists, and CRLF, including words at EOF)
        for drift in listDrifts {
            let candidateLoc = rawRange.location + drift
            if candidateLoc >= 0 && !triedLocations.contains(candidateLoc) {
                let attempt = tryLocation(candidateLoc)
                if attempt.matched {
                    return NSRange(location: candidateLoc, length: rawRange.length)
                }
                // If this drift got us close enough to overlap with `expectedOriginal`, refine from here
                if let actual = attempt.actualText,
                   !actual.isEmpty,
                   let refineShift = Self.computeRangeOffsetCorrection(expected: expectedOriginal, actualAtRange: actual) {
                    let refinedLoc = candidateLoc + refineShift
                    if refinedLoc >= 0 && !triedLocations.contains(refinedLoc) {
                        let refinedAttempt = tryLocation(refinedLoc)
                        if refinedAttempt.matched {
                            return NSRange(location: refinedLoc, length: rawRange.length)
                        }
                    }
                }
            }
        }

        // 4. Tightly bounded local search around estimated list drifts only
        let baseLocations = listDrifts.prefix(3).map { rawRange.location + $0 }
        for baseLoc in baseLocations {
            for radius in 1...4 {
                for sign in [-1, 1] {
                    let candidateLoc = baseLoc + (radius * sign)
                    if candidateLoc >= 0 && !triedLocations.contains(candidateLoc) {
                        let attempt = tryLocation(candidateLoc)
                        if attempt.matched {
                            return NSRange(location: candidateLoc, length: rawRange.length)
                        }
                    }
                }
            }
        }

        // 5. Fallback if the control does not implement `kAXSelectedTextAttribute` at all (returns nil/empty everywhere)
        if initialAttempt.actualText == nil || initialAttempt.actualText == "" {
            let fallbackLoc: Int
            if isChromium, let primaryListDrift = listDrifts.first, rawRange.location + primaryListDrift >= 0 {
                fallbackLoc = rawRange.location + primaryListDrift
            } else {
                fallbackLoc = rawRange.location
            }
            let fallbackRange = NSRange(location: fallbackLoc, length: rawRange.length)
            _ = setRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute, range: fallbackRange)
            return fallbackRange
        }

        // Never overwrite unverified mismatched text if `kAXSelectedTextAttribute` reported different non-empty text
        restorePriorSelection()
        return nil
    }

    private func readSettledSelectedText(
        from element: AXUIElement,
        expectedRange: NSRange,
        isChromium: Bool
    ) -> String? {
        let immediateText = copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
        let immediateRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)

        // When using synchronous test accessor or native controls, return immediately
        if elementAccessor != nil || !isChromium {
            if let text = immediateText, !text.isEmpty {
                return text
            }
            return immediateRange == expectedRange ? "" : immediateText
        }

        if immediateRange == expectedRange, let text = immediateText, !text.isEmpty {
            if (text as NSString).length == expectedRange.length {
                return text
            }
        }

        // In Chromium/Electron, setting kAXSelectedTextRangeAttribute dispatches an async IPC to the renderer.
        // Poll for kAXSelectedTextRangeAttribute to reflect expectedRange and kAXSelectedTextAttribute to populate (up to 15 x 6ms = 90ms).
        var latestText = immediateText
        var latestRange = immediateRange
        for _ in 0..<15 {
            usleep(6_000)
            latestText = copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
            latestRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
            if latestRange == expectedRange, let text = latestText, !text.isEmpty {
                return text
            }
        }
        // If the element's reported selected range matches expectedRange, return the text if available,
        // or "" if kAXSelectedTextAttribute is unsupported on this control, allowing verified fallback against fullText.
        if latestRange == expectedRange {
            return latestText ?? ""
        }
        return nil
    }

    @discardableResult
    public func applyIssueReplacement(_ issue: WritingIssue, in currentText: String) -> Bool {
        if let handler = testReplacementHandler, elementAccessor == nil {
            let nsText = currentText as NSString
            let targetRange = Self.findBestOccurrenceRange(
                of: issue.original,
                preferredUTF16Location: issue.utf16Location,
                in: currentText
            )
            if targetRange.location != NSNotFound {
                let updated = nsText.replacingCharacters(in: targetRange, with: issue.replacement)
                return handler(issue, updated)
            }
            return handler(issue, currentText)
        }

        guard let element = lastFocusedElement else { return false }
        let targetApp = resolveTargetApplication(from: element)

        // Ensure host application is active before manipulating selection
        if elementAccessor == nil, let app = targetApp, !app.isActive {
            if #available(macOS 14.0, *) {
                app.activate()
            } else {
                app.activate(options: .activateIgnoringOtherApps)
            }
            for _ in 0..<10 {
                if app.isActive { break }
                usleep(10_000)
            }
        }

        // Compute current range of `issue.original` in the live element text
        let liveAX: String? = elementAccessor != nil
            ? copyStringAttribute(element, attribute: kAXValueAttribute)
            : {
                let text = readElementFullText(element, prefetchedValue: nil, isConfirmedEditableRoot: true)
                return text.isEmpty ? nil : text
            }()
        let liveText: String
        if let axText = liveAX, axText.contains(issue.original) {
            liveText = axText
        } else {
            liveText = currentText
        }
        let nsLive = liveText as NSString
        let targetRange = Self.findBestOccurrenceRange(
            of: issue.original,
            preferredUTF16Location: issue.utf16Location,
            in: liveText
        )

        guard targetRange.location != NSNotFound else { return false }

        if elementAccessor == nil {
            isApplyingReplacement = true
            _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }

        let isChromium = isChromiumOrElectronApp(targetApp, element: element)

        // Select and calibrate the target text range so bullet/numbered list marker offsets never shift the selection
        guard let calibratedRange = calibrateAndSelectRange(
            for: issue.original,
            rawRange: targetRange,
            in: liveText,
            element: element,
            isChromium: isChromium
        ) else {
            isApplyingReplacement = false
            return false
        }

        let hasListMarkers = !Self.estimateListMarkerDrifts(in: liveText, upTo: nsLive.length).isEmpty

        // For native macOS applications (TextEdit, Notes, Mail), try direct AXSelectedTextAttribute first
        if !isChromium {
            let setTextErr = setStringAttribute(
                element,
                attribute: kAXSelectedTextAttribute,
                value: issue.replacement
            )
            if setTextErr == .success {
                let liveSelected = copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
                let liveVal = copyStringAttribute(element, attribute: kAXValueAttribute)
                if liveSelected == issue.replacement || (liveVal != nil && liveVal != liveText) {
                    if let handler = testReplacementHandler, let liveVal = liveVal {
                        _ = handler(issue, liveVal)
                    }
                    if elementAccessor == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            self.isApplyingReplacement = false
                            self.pollCurrentFocusedElement()
                        }
                    }
                    return true
                }
            }

            // Tier 2: Try kAXValueAttribute ONLY when there is no rich-text list offset drift or list markers
            if calibratedRange == targetRange && !hasListMarkers {
                let updatedFullText = nsLive.replacingCharacters(in: targetRange, with: issue.replacement)
                let setValErr = setStringAttribute(
                    element,
                    attribute: kAXValueAttribute,
                    value: updatedFullText
                )
                if setValErr == .success {
                    let liveVal = copyStringAttribute(element, attribute: kAXValueAttribute)
                    if liveVal == updatedFullText || (liveVal != nil && !liveVal!.contains(issue.original)) {
                        if let handler = testReplacementHandler, let liveVal = liveVal {
                            _ = handler(issue, liveVal)
                        }
                        if elementAccessor == nil {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                self.isApplyingReplacement = false
                                self.pollCurrentFocusedElement()
                            }
                        }
                        return true
                    }
                }
            }
        }

        // Tier 3: Calibrated selection is set via AXSelectedTextRangeAttribute.
        // Dispatch transient clipboard Cmd+V paste to replace the selection while preserving rich-text bullet formatting.
        pasteViaTransientClipboard(
            issue.replacement,
            targetApp: targetApp,
            element: element,
            calibratedRange: calibratedRange,
            expectedOriginal: issue.original,
            issueForTestHandler: issue
        )
        return true
    }

    @discardableResult
    public func replaceSelectedOrFullText(with newText: String) -> Bool {
        if let handler = testReplacementHandler, elementAccessor == nil {
            return handler(nil, newText)
        }

        guard let element = lastFocusedElement else { return false }
        let targetApp = resolveTargetApplication(from: element)

        if elementAccessor == nil {
            _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }

        let isChromium = isChromiumOrElectronApp(targetApp, element: element)

        if !isChromium {
            // If user has a selection, replace selection first
            if let selRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute),
               selRange.length > 0 {
                let err = setStringAttribute(
                    element,
                    attribute: kAXSelectedTextAttribute,
                    value: newText
                )
                if err == .success {
                    let liveSelected = copyStringAttribute(element, attribute: kAXSelectedTextAttribute)
                    if liveSelected == newText {
                        if let handler = testReplacementHandler,
                           let liveVal = copyStringAttribute(element, attribute: kAXValueAttribute) {
                            _ = handler(nil, liveVal)
                        }
                        if elementAccessor == nil {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                self.pollCurrentFocusedElement()
                            }
                        }
                        return true
                    }
                }
            }

            // Otherwise replace full value attribute
            let valErr = setStringAttribute(
                element,
                attribute: kAXValueAttribute,
                value: newText
            )
            if valErr == .success {
                let liveVal = copyStringAttribute(element, attribute: kAXValueAttribute)
                if liveVal == newText {
                    if let handler = testReplacementHandler {
                        _ = handler(nil, newText)
                    }
                    if elementAccessor == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            self.pollCurrentFocusedElement()
                        }
                    }
                    return true
                }
            }
        } else {
            // In Chromium/Electron, ensure text is selected before pasting
            let selRange = copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
            if selRange == nil || selRange?.length == 0 {
                let liveText = elementAccessor != nil
                    ? (copyStringAttribute(element, attribute: kAXValueAttribute) ?? "")
                    : readElementFullText(element, prefetchedValue: nil, isConfirmedEditableRoot: true)
                if !liveText.isEmpty {
                    let fullRange = NSRange(location: 0, length: (liveText as NSString).length)
                    _ = setRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute, range: fullRange)
                }
            }
        }

        // Fallback to transient clipboard paste
        pasteViaTransientClipboard(newText, targetApp: targetApp, element: element)
        return true
    }

    private func resolveTargetApplication(from element: AXUIElement) -> NSRunningApplication? {
        var targetPID: pid_t = 0
        AXUIElementGetPid(element, &targetPID)
        var targetApp = targetPID > 0 ? NSRunningApplication(processIdentifier: targetPID) : nil

        if targetApp == nil || targetApp?.activationPolicy != .regular {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                targetApp = front
            }
        }

        // If targetApp is an accessory or helper process, map to main regular app
        if let app = targetApp, app.activationPolicy != .regular {
            if let bid = app.bundleIdentifier?.lowercased() {
                if bid.contains("chrome") {
                    if let mainApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }) {
                        targetApp = mainApp
                    }
                } else if bid.contains("antigravity") {
                    if let mainApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.antigravity" }) {
                        targetApp = mainApp
                    }
                }
            }
        }

        return targetApp
    }

    public static func isChromiumOrElectronApp(bundleID: String?, appName: String? = nil) -> Bool {
        let bid = (bundleID ?? "").lowercased()
        let name = (appName ?? "").lowercased()

        if bid.contains("chrome") || bid.contains("chromium") || bid.contains("antigravity") || bid.contains("electron") ||
           bid.contains("slack") || bid.contains("vscode") || bid.contains("code") ||
           bid.contains("brave") || bid.contains("edge") || bid.contains("discord") ||
           bid.contains("notion") || bid.contains("cursor") || bid.contains("arc") ||
           bid.contains("vivaldi") || bid.contains("opera") ||
           name.contains("chrome") || name.contains("chromium") || name.contains("antigravity") || name.contains("brave") {
            return true
        }
        return false
    }

    private func isChromiumOrElectronApp(_ targetApp: NSRunningApplication?, element: AXUIElement) -> Bool {
        if let accessorResult = elementAccessor?.isChromiumOrElectron(element) {
            return accessorResult
        }

        let app = targetApp ?? NSWorkspace.shared.frontmostApplication
        if Self.isChromiumOrElectronApp(bundleID: app?.bundleIdentifier, appName: app?.localizedName) {
            return true
        }

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute) ?? ""
        if role.contains("Web") || subrole.contains("Web") {
            return true
        }

        return false
    }

    private func pasteViaTransientClipboard(
        _ text: String,
        targetApp: NSRunningApplication?,
        element: AXUIElement? = nil,
        calibratedRange: NSRange? = nil,
        expectedOriginal: String? = nil,
        issueForTestHandler: WritingIssue? = nil
    ) {
        if let accessor = elementAccessor, accessor.performPaste(text) {
            if let handler = testReplacementHandler,
               let el = element ?? lastFocusedElement,
               let updated = copyStringAttribute(el, attribute: kAXValueAttribute) {
                _ = handler(issueForTestHandler, updated)
            }
            return
        }

        let pasteboard = NSPasteboard.general
        let previousString = pasteboard.string(forType: .string)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        // Ensure host application has active window focus
        if let app = targetApp, !app.isActive {
            if #available(macOS 14.0, *) {
                app.activate()
            } else {
                app.activate(options: .activateIgnoringOtherApps)
            }
        }

        // Delay 45ms to allow target window and selection to settle before posting Cmd+V.
        // Do NOT call setRangeAttribute again inside this block: firing an async AX selection IPC right before
        // Cmd+V causes the selection IPC in Chromium/Electron to arrive *after* the paste and highlight the pasted text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
            // Verify that the element's reported selection matches calibratedRange before posting Cmd+V
            if let element = element, let expected = calibratedRange {
                var currentSel = self.copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
                if currentSel != expected {
                    for _ in 0..<15 {
                        usleep(5_000)
                        currentSel = self.copyRangeAttribute(element, attribute: kAXSelectedTextRangeAttribute)
                        if currentSel == expected { break }
                    }
                }
                if let sel = currentSel, sel != expected {
                    self.isApplyingReplacement = false
                    return
                }
            }

            let source = CGEventSource(stateID: .combinedSessionState)
            source?.setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitSystemDefinedEvents],
                state: .eventSuppressionStateSuppressionInterval
            )

            let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
            // Command flag with left-command device flag 0x000008 (NX_DEVICELCMDKEYMASK)
            let cmdFlags: CGEventFlags = [.maskCommand, CGEventFlags(rawValue: 0x000008)]

            guard let vDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
                  let vUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
                self.isApplyingReplacement = false
                return
            }

            vDown.flags = cmdFlags
            vUp.flags = cmdFlags

            vDown.post(tap: .cgSessionEventTap)
            vUp.post(tap: .cgSessionEventTap)

            // Re-enable AX polling once the target editor has processed the Cmd+V paste
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                self.isApplyingReplacement = false
                self.pollCurrentFocusedElement()
            }

            // Safe clipboard restoration after 1.2 seconds:
            // Only restore if clipboard still contains the replacement text (user hasn't copied something else)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if let prev = previousString, pasteboard.string(forType: .string) == text {
                    pasteboard.clearContents()
                    pasteboard.setString(prev, forType: .string)
                }
            }
        }
    }

    // MARK: - Placeholder Text Detection

    /// Explicit empty-editor CSS state classes managed by web frameworks (Google Messages `is-empty`,
    /// TipTap/ProseMirror `is-editor-empty`, Quill `ql-blank`, etc.) that are added ONLY while the editor
    /// is empty and removed on the first keystroke. Safe to honor regardless of `AXSelectedTextRange`
    /// (e.g. when clicking inside an empty box places the caret after CSS placeholder text at `{12, 0}`).
    private static let unconditionalEmptyEditorDOMClasses: Set<String> = [
        "is-empty",
        "is-editor-empty",
        "ql-blank",
        "prosemirror-placeholder",
        "drafteditor-placeholder",
        "cm-placeholder",
        "placeholder-visible",
        "show-placeholder",
        "empty-placeholder"
    ]

    private static let emptyEditorDOMClasses: Set<String> =
        unconditionalEmptyEditorDOMClasses.union(["placeholder"])

    private static let dedicatedTextControlRoles: Set<String> = [
        kAXTextAreaRole as String,
        kAXTextFieldRole as String,
        kAXComboBoxRole as String,
        "AXSearchField"
    ]

    /// Returns true when the focused editor element carries a framework-managed empty-editor CSS state class.
    public static func hasUnconditionalEmptyEditorDOMClass(_ classes: [String]) -> Bool {
        for raw in classes {
            if unconditionalEmptyEditorDOMClasses.contains(raw.lowercased()) {
                return true
            }
        }
        return false
    }

    /// Returns true when the focused editor element itself carries an explicit empty-editor CSS state class.
    /// Intentionally excludes Tailwind utility classes like `placeholder:text-gray-400` or `placeholder-gray-500`.
    public static func hasEmptyEditorDOMClass(_ classes: [String]) -> Bool {
        for raw in classes {
            let cls = raw.lowercased()
            if emptyEditorDOMClasses.contains(cls) {
                return true
            }
        }
        return false
    }

    /// Returns true when a child/descendant DOM node inside an editable container is a placeholder node
    /// (e.g. Blink UA shadow DOM `<div id="placeholder">`, YouTube `#placeholder-area`,
    /// Angular/Material `.input-placeholder`, ProseMirror `p.placeholder`, Draft.js `public-DraftEditorPlaceholder-inner`).
    /// Intentionally excludes Tailwind styling utilities (`placeholder:*`, `placeholder-gray-*`, etc.).
    public static func isPlaceholderDOMNode(identifier: String?, classes: [String]) -> Bool {
        if let id = identifier?.lowercased(), !id.isEmpty {
            if id == "placeholder" || id.contains("placeholder") {
                return true
            }
        }
        for raw in classes {
            let cls = raw.lowercased()
            if cls.contains(":") { continue }
            if emptyEditorDOMClasses.contains(cls) { return true }
            if cls.hasSuffix("-placeholder") || cls.hasSuffix("_placeholder") { return true }
            if cls.hasPrefix("placeholder-text") || cls.hasPrefix("placeholder_text") ||
               cls.hasPrefix("placeholder-label") || cls.hasPrefix("placeholder_label") ||
               cls.hasPrefix("placeholder-area") || cls.hasPrefix("placeholder_area") ||
               cls.hasPrefix("placeholder-inner") || cls.hasPrefix("placeholder-content") {
                return true
            }
            if cls.contains("drafteditorplaceholder") { return true }
        }
        return false
    }

    /// Decides whether `readElementTextWithSource` should walk descendant `AXStaticText` nodes.
    /// Never walks children when `kAXValueAttribute` explicitly returned `""` on a dedicated text control
    /// (`AXTextArea`, `AXTextField`, `AXSearchField`, `AXComboBox`) or when `numberOfCharacters == 0`
    /// alongside an explicit empty `kAXValueAttribute` (prevents scraping Blink Shadow DOM / child placeholders).
    public static func shouldFallbackToChildStaticText(
        role: String,
        directAXValue: String?,
        numberOfCharacters: Int?,
        isConfirmedEditableRoot: Bool,
        hasEditableAncestor: Bool
    ) -> Bool {
        if let direct = directAXValue {
            if !direct.isEmpty { return false }
            if dedicatedTextControlRoles.contains(role) { return false }
            if numberOfCharacters == 0 { return false }
            return isConfirmedEditableRoot || hasEditableAncestor
        }
        if dedicatedTextControlRoles.contains(role), numberOfCharacters == 0 {
            return false
        }
        return isConfirmedEditableRoot || hasEditableAncestor
    }

    /// Pure decision helper determining whether `rawText` read from `kAXValueAttribute` or child nodes
    /// is actually placeholder text rather than user-typed content.
    public static func isPlaceholderValue(
        _ rawText: String,
        selectedRange: NSRange?,
        cameFromDirectAXValue: Bool = true,
        placeholderValue: String? = nil,
        parentPlaceholderValue: String? = nil,
        grandparentPlaceholderValue: String? = nil,
        childPlaceholderValue: String? = nil,
        numberOfCharacters: Int? = nil,
        firstCharStringForRange: String? = nil,
        description: String? = nil,
        title: String? = nil,
        help: String? = nil,
        titleUIElementText: String? = nil,
        parentDescription: String? = nil,
        parentTitle: String? = nil,
        grandparentDescription: String? = nil,
        domClasses: [String] = [],
        placeholderChildTexts: [String] = [],
        hasEmptyPlaceholderChild: Bool = false,
        siblingStaticTexts: [String] = []
    ) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else {
            return false
        }

        func matchesTrimmed(_ candidate: String?) -> Bool {
            guard let candidate = candidate else { return false }
            let cTrimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cTrimmed.isEmpty else { return false }
            return typographicallyEqual(trimmed, cTrimmed)
        }

        // 1. Explicit AXPlaceholderValue match on element, ancestors, or child
        if matchesTrimmed(placeholderValue) || matchesTrimmed(parentPlaceholderValue) ||
            matchesTrimmed(grandparentPlaceholderValue) || matchesTrimmed(childPlaceholderValue) {
            return true
        }

        // 1b. Explicit framework empty-editor state class on the focused element itself
        // (e.g. Google Messages `["input", "is-empty"]` where clicking to the right of `"Text message\n"`
        // reports `AXSelectedTextRange = {12, 0}` instead of `{0, 0}`).
        if !trimmed.contains("\n") && hasUnconditionalEmptyEditorDOMClass(domClasses) {
            return true
        }

        // Secondary checks only fire when the caret has not moved past index 0 (or is nil)
        // so active typing or real user drafts are never falsely suppressed.
        let isCaretAtZeroOrNil = (selectedRange == nil) || (selectedRange!.location == 0 && selectedRange!.length == 0)
        guard isCaretAtZeroOrNil else {
            return false
        }

        // 2. Backing text storage emptiness (strictly gated on direct AXValue + explicit {0, 0} caret
        //    and no real character at range {0, 1}, preventing AppKit NSTextField / web container false positives)
        if cameFromDirectAXValue, let sel = selectedRange, sel.location == 0 && sel.length == 0 {
            let hasRealFirstChar = (firstCharStringForRange?.isEmpty == false)
            if !hasRealFirstChar {
                if let numChars = numberOfCharacters, numChars == 0 {
                    return true
                }
                if let firstChar = firstCharStringForRange, firstChar.isEmpty {
                    return true
                }
            }
        }

        // 3. AXDescription / AXTitle / AXHelp / AXTitleUIElement verbatim match when caret is untouched at 0/nil
        if matchesTrimmed(description) || matchesTrimmed(title) || matchesTrimmed(help) ||
            matchesTrimmed(titleUIElementText) ||
            matchesTrimmed(parentDescription) || matchesTrimmed(parentTitle) ||
            matchesTrimmed(grandparentDescription) {
            return true
        }

        // 4. Placeholder DOM nodes & empty-editor CSS classes:
        // 4a. Exact verbatim match against a placeholder child DOM node (safe even when selectedRange is nil)
        if placeholderChildTexts.contains(where: { matchesTrimmed($0) }) {
            return true
        }
        // 4b. Explicit caret {0, 0} empty-editor CSS classes on element itself, or empty ::before placeholder child
        if let sel = selectedRange, sel.location == 0 && sel.length == 0 {
            if hasEmptyEditorDOMClass(domClasses) || hasEmptyPlaceholderChild {
                return true
            }
        }

        // 5. SwiftUI ZStack / AppKit / web wrapped sibling placeholder overlay with exact single-line text match
        if trimmed.count <= 120 && !trimmed.contains("\n") {
            if siblingStaticTexts.contains(where: { matchesTrimmed($0) }) {
                return true
            }
        }

        return false
    }

    private func isPlaceholderText(
        _ rawText: String,
        for element: AXUIElement,
        selectedRange: NSRange?,
        cameFromDirectAXValue: Bool
    ) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else {
            return false
        }

        // Fast check #1: direct AXPlaceholderValue or framework empty-editor DOM state class
        let directPlaceholder = copyStringAttribute(element, attribute: kAXPlaceholderValueAttribute)
        let domClasses: [String] = !trimmed.contains("\n")
            ? copyStringArrayAttribute(element, attribute: "AXDOMClassList")
            : []
        if Self.isPlaceholderValue(
            rawText,
            selectedRange: selectedRange,
            cameFromDirectAXValue: cameFromDirectAXValue,
            placeholderValue: directPlaceholder,
            domClasses: domClasses
        ) {
            return true
        }

        // Only inspect deeper AX metadata when caret is at {0, 0} or nil (zero overhead while actively typing!)
        let isCaretAtZeroOrNil = (selectedRange == nil) || (selectedRange!.location == 0 && selectedRange!.length == 0)
        guard isCaretAtZeroOrNil else {
            return false
        }

        let isExplicitZeroCaret = (selectedRange?.location == 0 && selectedRange?.length == 0)
        let numChars: Int? = (cameFromDirectAXValue && isExplicitZeroCaret)
            ? copyIntAttribute(element, attribute: kAXNumberOfCharactersAttribute)
            : nil
        let firstChar: String? = (cameFromDirectAXValue && isExplicitZeroCaret)
            ? copyFirstCharStringForRange(element)
            : nil

        let desc = copyStringAttribute(element, attribute: kAXDescriptionAttribute)
        let title = copyStringAttribute(element, attribute: kAXTitleAttribute)
        let help = copyStringAttribute(element, attribute: kAXHelpAttribute)
        let fullDomClasses = !domClasses.isEmpty ? domClasses : copyStringArrayAttribute(element, attribute: "AXDOMClassList")
        let titleUIElementText = copyElementAttribute(element, attribute: kAXTitleUIElementAttribute)
            .flatMap { extractShallowNodeText($0, maxDepth: 2) }

        var parentPlaceholder: String?
        var parentDesc: String?
        var parentTitle: String?
        var grandparentPlaceholder: String?
        var grandparentDesc: String?
        var siblingStaticTexts: [String] = []
        let checkSiblings = (trimmed.count <= 120 && !trimmed.contains("\n"))

        if let parent = copyElementAttribute(element, attribute: kAXParentAttribute) {
            parentPlaceholder = copyStringAttribute(parent, attribute: kAXPlaceholderValueAttribute)
            parentDesc = copyStringAttribute(parent, attribute: kAXDescriptionAttribute)
            parentTitle = copyStringAttribute(parent, attribute: kAXTitleAttribute)

            if checkSiblings {
                siblingStaticTexts.append(contentsOf: collectSiblingOverlayTexts(in: parent, excluding: element))
            }

            if let grandparent = copyElementAttribute(parent, attribute: kAXParentAttribute) {
                grandparentPlaceholder = copyStringAttribute(grandparent, attribute: kAXPlaceholderValueAttribute)
                grandparentDesc = copyStringAttribute(grandparent, attribute: kAXDescriptionAttribute)
                if checkSiblings {
                    siblingStaticTexts.append(contentsOf: collectSiblingOverlayTexts(in: grandparent, excluding: parent))
                }
            }
        }

        var childPlaceholder: String?
        var placeholderChildTexts: [String] = []
        var foundEmptyPlaceholderNode = false
        var hasNonPlaceholderNonEmptyText = false

        let children = copyChildrenAttribute(element)
        if let firstChild = children.first {
            childPlaceholder = copyStringAttribute(firstChild, attribute: kAXPlaceholderValueAttribute)
        }

        func inspectChildNode(_ node: AXUIElement, depth: Int) {
            let identifier = copyStringAttribute(node, attribute: "AXDOMIdentifier")
            let classes = copyStringArrayAttribute(node, attribute: "AXDOMClassList")
            let nodeText = extractShallowNodeText(node, maxDepth: 1)?.trimmingCharacters(in: .whitespacesAndNewlines)

            if Self.isPlaceholderDOMNode(identifier: identifier, classes: classes) {
                if let t = nodeText, !t.isEmpty {
                    placeholderChildTexts.append(t)
                } else {
                    foundEmptyPlaceholderNode = true
                }
            } else if let t = nodeText, !t.isEmpty {
                hasNonPlaceholderNonEmptyText = true
            }

            if depth == 0 {
                let role = copyStringAttribute(node, attribute: kAXRoleAttribute) ?? ""
                if role == "AXGroup" || role == "AXGenericContainer" || role == "AXParagraph" {
                    let subChildren = copyChildrenAttribute(node)
                    if subChildren.count <= 2 {
                        for sub in subChildren {
                            inspectChildNode(sub, depth: 1)
                        }
                    }
                }
            }
        }

        for child in children.prefix(4) {
            inspectChildNode(child, depth: 0)
        }
        let hasEmptyPlaceholderChild = foundEmptyPlaceholderNode && !hasNonPlaceholderNonEmptyText

        return Self.isPlaceholderValue(
            rawText,
            selectedRange: selectedRange,
            cameFromDirectAXValue: cameFromDirectAXValue,
            placeholderValue: directPlaceholder,
            parentPlaceholderValue: parentPlaceholder,
            grandparentPlaceholderValue: grandparentPlaceholder,
            childPlaceholderValue: childPlaceholder,
            numberOfCharacters: numChars,
            firstCharStringForRange: firstChar,
            description: desc,
            title: title,
            help: help,
            titleUIElementText: titleUIElementText,
            parentDescription: parentDesc,
            parentTitle: parentTitle,
            grandparentDescription: grandparentDesc,
            domClasses: fullDomClasses,
            placeholderChildTexts: placeholderChildTexts,
            hasEmptyPlaceholderChild: hasEmptyPlaceholderChild,
            siblingStaticTexts: siblingStaticTexts
        )
    }

    private func extractShallowNodeText(_ node: AXUIElement, maxDepth: Int = 2) -> String? {
        if let val = copyStringAttribute(node, attribute: kAXValueAttribute),
           !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return val
        }
        if let title = copyStringAttribute(node, attribute: kAXTitleAttribute),
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        guard maxDepth > 0 else { return nil }
        let children = copyChildrenAttribute(node)
        guard children.count <= 2 else { return nil }
        var visited = 0
        for child in children {
            visited += 1
            guard visited <= 4 else { break }
            let role = copyStringAttribute(child, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXStaticTextRole as String) {
                if let val = copyStringAttribute(child, attribute: kAXValueAttribute),
                   !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return val
                }
            } else if let nested = extractShallowNodeText(child, maxDepth: maxDepth - 1) {
                return nested
            }
        }
        return nil
    }

    private func collectSiblingOverlayTexts(in container: AXUIElement, excluding excluded: AXUIElement) -> [String] {
        var results: [String] = []
        let siblings = copyChildrenAttribute(container)
        for sibling in siblings.prefix(8) {
            if CFEqual(sibling, excluded) { continue }
            if let ph = copyStringAttribute(sibling, attribute: kAXPlaceholderValueAttribute),
               !ph.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                results.append(ph)
            }
            let role = copyStringAttribute(sibling, attribute: kAXRoleAttribute) ?? ""
            if role == (kAXStaticTextRole as String) {
                if let sibVal = copyStringAttribute(sibling, attribute: kAXValueAttribute),
                   !sibVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(sibVal)
                }
            } else if role == "AXGroup" || role == "AXGenericContainer" || role == (kAXTextFieldRole as String) {
                let subChildren = copyChildrenAttribute(sibling)
                if subChildren.count <= 2,
                   let wrapped = extractShallowNodeText(sibling, maxDepth: 2),
                   !wrapped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(wrapped)
                }
            }
        }
        return results
    }

    private func copyIntAttribute(_ element: AXUIElement, attribute: String) -> Int? {
        guard elementAccessor == nil else { return nil }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef)
        guard err == .success, let num = valueRef as? NSNumber else { return nil }
        return num.intValue
    }

    private func copyFirstCharStringForRange(_ element: AXUIElement) -> String? {
        guard elementAccessor == nil else { return nil }
        var cfRange = CFRange(location: 0, length: 1)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var strRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeVal,
            &strRef
        )
        guard err == .success, let val = strRef else { return nil }
        if let str = val as? String { return str }
        if let attr = val as? NSAttributedString { return attr.string }
        return nil
    }

    private func copyStringArrayAttribute(_ element: AXUIElement, attribute: String) -> [String] {
        guard elementAccessor == nil else { return [] }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef)
        guard err == .success, let arr = valueRef as? [String] else { return [] }
        return arr
    }

    private func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        guard elementAccessor == nil else { return nil }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef)
        guard err == .success, let ref = valueRef else { return nil }
        return (ref as! AXUIElement)
    }

    private func copyChildrenAttribute(_ element: AXUIElement) -> [AXUIElement] {
        guard elementAccessor == nil else { return [] }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &valueRef)
        guard err == .success, let arr = valueRef as? [AXUIElement] else { return [] }
        return arr
    }

    // MARK: - Attribute & Coordinate Helpers

    private func isSecureTextField(_ element: AXUIElement) -> Bool {
        if let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute),
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    private func copyFocusedElement(for pid: pid_t) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            return (ref as! AXUIElement)
        }

        // Fallback directly to application AXUIElement and focused window (reliable across Chrome restarts/helpers)
        let appElement = AXUIElementCreateApplication(pid)
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            return (ref as! AXUIElement)
        }

        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let wRef = winRef {
            let winElement = wRef as! AXUIElement
            if AXUIElementCopyAttributeValue(winElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let ref = focusedRef {
                return (ref as! AXUIElement)
            }
        }
        return nil
    }

    private func isEditableTextElement(_ element: AXUIElement, prefetchedValue: inout String?) -> Bool {
        var isValueSettable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isValueSettable)
        if isValueSettable.boolValue {
            return true
        }

        var isSelectedTextSettable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &isSelectedTextSettable)
        if isSelectedTextSettable.boolValue {
            return true
        }

        // In Chromium (Blink) and Safari (WebKit), every <input>, <textarea>, and <div contenteditable="true">
        // (such as YouTube comments, Gmail compose, Notion, Lexical, ProseMirror) exposes AXEditableAncestor.
        if copyElementAttribute(element, attribute: "AXEditableAncestor") != nil ||
           copyElementAttribute(element, attribute: "AXHighestEditableAncestor") != nil {
            return true
        }

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
        let dedicatedTextRoles: Set<String> = [
            kAXTextAreaRole as String,
            kAXTextFieldRole as String,
            kAXComboBoxRole as String,
            "AXSearchField"
        ]

        if dedicatedTextRoles.contains(role) {
            if let val = copyStringAttribute(element, attribute: kAXValueAttribute) {
                prefetchedValue = val
                return true
            }
            var isRangeSettable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &isRangeSettable)
            if isRangeSettable.boolValue {
                return true
            }
        }

        if role == "AXGroup" || role == "AXGenericContainer" || role == "AXWebArea" {
            var isRangeSettable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &isRangeSettable)
            if isRangeSettable.boolValue && role != "AXWebArea",
               let val = copyStringAttribute(element, attribute: kAXValueAttribute) {
                prefetchedValue = val
                return true
            }
        }

        return false
    }

    /// Reads text from `kAXValueAttribute`, falling back to aggregating descendant `AXStaticText` nodes
    /// for Chromium/WebKit `contenteditable` containers (`AXGenericContainer` / `AXGroup`) whose `kAXValueAttribute` is nil.
    private func readElementFullText(
        _ element: AXUIElement,
        prefetchedValue: String?,
        isConfirmedEditableRoot: Bool = false
    ) -> String {
        readElementTextWithSource(
            element,
            prefetchedValue: prefetchedValue,
            isConfirmedEditableRoot: isConfirmedEditableRoot
        ).text
    }

    private func readElementTextWithSource(
        _ element: AXUIElement,
        prefetchedValue: String?,
        isConfirmedEditableRoot: Bool = false
    ) -> (text: String, cameFromDirectAXValue: Bool) {
        let directValue: String? = prefetchedValue ?? copyStringAttribute(element, attribute: kAXValueAttribute)
        if let direct = directValue, !direct.isEmpty {
            return (direct, true)
        }

        let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
        let numChars: Int? = (directValue == "" || Self.dedicatedTextControlRoles.contains(role))
            ? copyIntAttribute(element, attribute: kAXNumberOfCharactersAttribute)
            : nil
        let hasEditableAncestor = isConfirmedEditableRoot ||
            copyElementAttribute(element, attribute: "AXEditableAncestor") != nil ||
            copyElementAttribute(element, attribute: "AXHighestEditableAncestor") != nil

        guard Self.shouldFallbackToChildStaticText(
            role: role,
            directAXValue: directValue,
            numberOfCharacters: numChars,
            isConfirmedEditableRoot: isConfirmedEditableRoot,
            hasEditableAncestor: hasEditableAncestor
        ) else {
            return ("", directValue != nil)
        }

        var parts: [String] = []
        var visited = 0
        let blockRoles: Set<String> = ["AXParagraph", "AXGroup", "AXGenericContainer", "AXHeading", "AXListItem"]

        func collectText(_ node: AXUIElement, depth: Int) {
            guard depth <= 8, visited < 256 else { return }
            visited += 1

            if depth > 0 {
                let identifier = copyStringAttribute(node, attribute: "AXDOMIdentifier")
                let classes = copyStringArrayAttribute(node, attribute: "AXDOMClassList")
                if Self.isPlaceholderDOMNode(identifier: identifier, classes: classes) {
                    return
                }
            }

            let nodeRole = copyStringAttribute(node, attribute: kAXRoleAttribute) ?? ""
            if nodeRole == (kAXStaticTextRole as String) {
                if let val = copyStringAttribute(node, attribute: kAXValueAttribute), !val.isEmpty {
                    parts.append(val)
                }
                return
            }
            let children = copyChildrenAttribute(node)
            if children.isEmpty {
                if depth > 0, let val = copyStringAttribute(node, attribute: kAXValueAttribute), !val.isEmpty {
                    parts.append(val)
                }
                return
            }
            let beforeCount = parts.count
            for child in children {
                collectText(child, depth: depth + 1)
            }
            if depth > 0 && blockRoles.contains(nodeRole) && parts.count > beforeCount {
                parts.append("\n")
            }
        }

        collectText(element, depth: 0)
        while parts.last == "\n" {
            parts.removeLast()
        }
        return (parts.joined(), false)
    }

    private func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        if let accessor = elementAccessor {
            return accessor.copyString(element, attribute: attribute)
        }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef)
        guard err == .success, let val = valueRef else { return nil }
        if let str = val as? String {
            return str
        }
        if let attrStr = val as? NSAttributedString {
            return attrStr.string
        }
        return nil
    }

    private func copyRangeAttribute(_ element: AXUIElement, attribute: String) -> NSRange? {
        if let accessor = elementAccessor {
            return accessor.copyRange(element, attribute: attribute)
        }
        var valueRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &valueRef)
        guard err == .success, let axVal = valueRef else { return nil }
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange), cfRange.location != kCFNotFound else {
            return nil
        }
        return NSRange(location: cfRange.location, length: cfRange.length)
    }

    @discardableResult
    private func setRangeAttribute(_ element: AXUIElement, attribute: String, range: NSRange) -> AXError {
        if let accessor = elementAccessor {
            return accessor.setRange(element, attribute: attribute, range: range)
        }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else {
            return .failure
        }
        return AXUIElementSetAttributeValue(element, attribute as CFString, rangeValue)
    }

    @discardableResult
    private func setStringAttribute(_ element: AXUIElement, attribute: String, value: String) -> AXError {
        if let accessor = elementAccessor {
            return accessor.setString(element, attribute: attribute, value: value)
        }
        return AXUIElementSetAttributeValue(element, attribute as CFString, value as CFTypeRef)
    }

    /// Resolves the top-left anchor of the focused text field in AppKit screen coordinates.
    /// Prioritizes static element frame bounds so the pill remains rock-solid while typing
    /// and never tracks horizontal caret movement.
    public func resolveAnchorAppKitPoint(for element: AXUIElement, selectedRange: NSRange?) -> CGPoint {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 1080

        func clampToScreen(_ rawPoint: CGPoint) -> CGPoint {
            if let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -80, dy: -80).contains(rawPoint) }) {
                return CGPoint(
                    x: max(screen.frame.minX + 20, rawPoint.x),
                    y: max(screen.frame.minY + 40, rawPoint.y)
                )
            }
            return CGPoint(x: max(20, rawPoint.x), y: max(40, rawPoint.y))
        }

        // 1. Query element frame (position & size)
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posSuccess = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success
        let sizeSuccess = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success

        var elementPoint: CGPoint?
        var elementSize: CGSize?

        if posSuccess, let pVal = posRef {
            var pt = CGPoint.zero
            if AXValueGetValue(pVal as! AXValue, .cgPoint, &pt) {
                elementPoint = pt
            }
        }
        if sizeSuccess, let sVal = sizeRef {
            var sz = CGSize.zero
            if AXValueGetValue(sVal as! AXValue, .cgSize, &sz) {
                elementSize = sz
            }
        }

        // Standard input fields, search bars, chat prompt boxes, comment fields (height <= 400 and width > 20):
        // Anchor strictly to the top-left of the input field. In AppKit coordinates:
        // x = point.x
        // y = primaryScreenHeight - point.y
        if let point = elementPoint, let size = elementSize, size.width > 20, size.height > 10 {
            if size.height <= 400 {
                let appKitTopY = primaryScreenHeight - point.y
                return clampToScreen(CGPoint(x: point.x, y: appKitTopY))
            }
        }

        // 2. Tall documents / editors (e.g. Apple Notes, large webviews, height > 400):
        // Vertically follow the active line/paragraph so the pill stays near where the user is writing,
        // but horizontally STAY ANCHORED to the left margin/edge (never following the moving cursor X)!
        if let sel = selectedRange {
            var cfRange = CFRange(location: sel.location, length: max(0, sel.length))
            if let rangeVal = AXValueCreate(.cfRange, &cfRange) {
                var boundsRef: CFTypeRef?
                let err = AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXBoundsForRangeParameterizedAttribute as CFString,
                    rangeVal,
                    &boundsRef
                )
                if err == .success, let bVal = boundsRef {
                    var rect = CGRect.zero
                    if AXValueGetValue(bVal as! AXValue, .cgRect, &rect),
                       rect.origin.x != 0 || rect.origin.y != 0,
                       rect.size.height > 2 {
                        let appKitTopY = primaryScreenHeight - rect.minY
                        let anchorX: CGFloat
                        if let pt = elementPoint, pt.x <= rect.minX {
                            anchorX = pt.x
                        } else {
                            anchorX = rect.minX
                        }
                        return clampToScreen(CGPoint(x: anchorX, y: appKitTopY))
                    }
                }
            }
        }

        // 3. Fallback to element frame if available
        if let point = elementPoint {
            let appKitTopY = primaryScreenHeight - point.y
            return clampToScreen(CGPoint(x: point.x, y: appKitTopY))
        }

        // 4. Fallback near mouse cursor or top-left of main screen
        let mouse = NSEvent.mouseLocation
        return clampToScreen(CGPoint(x: mouse.x - 24, y: mouse.y + 24))
    }
}
