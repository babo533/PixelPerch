import Foundation

/// Display mode for Pixel Perch's ambient presence on macOS.
public enum PerchDisplayMode: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case notch = "notch"
    case cornerIsland = "corner-island"
    case cornerTab = "corner-tab"
    case menuBarOnly = "menu-bar-only"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .notch:
            return "Dynamic Notch"
        case .cornerIsland:
            return "Corner Island"
        case .cornerTab:
            return "Corner Tab"
        case .menuBarOnly:
            return "Menu Bar Only"
        }
    }

    public var shortLabel: String {
        switch self {
        case .notch:
            return "Notch"
        case .cornerIsland:
            return "Island"
        case .cornerTab:
            return "Tab"
        case .menuBarOnly:
            return "Bar"
        }
    }

    /// Cycles cleanly through all 4 display modes (`Notch -> Island -> Tab -> Bar -> Notch`).
    public func nextMode() -> PerchDisplayMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .notch }
        return all[(idx + 1) % all.count]
    }

    /// Defaults to Dynamic Notch on MacBooks with a physical camera notch,
    /// and Corner Island on external/non-notch displays.
    public static func defaultMode(hasHardwareNotch: Bool) -> PerchDisplayMode {
        hasHardwareNotch ? .notch : .cornerIsland
    }
}

/// Behavior sub-mode when Pixel Perch is docked inside the MacBook notch.
public enum NotchBehaviorMode: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case autoHover = "auto-hover"
    case alwaysExpanded = "always-expanded"
    case compactFlanks = "compact-flanks"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .autoHover: return "Hover"
        case .alwaysExpanded: return "Open"
        case .compactFlanks: return "Flanks"
        }
    }

    public var displayName: String {
        switch self {
        case .autoHover: return "Hover to Expand"
        case .alwaysExpanded: return "Always Expanded"
        case .compactFlanks: return "Compact Flanks Only"
        }
    }

    public func nextBehavior() -> NotchBehaviorMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .autoHover }
        return all[(idx + 1) % all.count]
    }
}

/// Screen corner anchor for Corner Island and Corner Tab modes.
public enum CornerAnchor: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case bottomRight = "bottom-right"
    case bottomLeft = "bottom-left"
    case topLeft = "top-left"
    case topRight = "top-right"

    public var id: String { rawValue }

    public var shortSymbol: String {
        switch self {
        case .bottomRight: return "↘"
        case .bottomLeft: return "↙"
        case .topLeft: return "↖"
        case .topRight: return "↗"
        }
    }

    public var displayName: String {
        switch self {
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        }
    }

    public func nextCorner() -> CornerAnchor {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .bottomRight }
        return all[(idx + 1) % all.count]
    }

    /// Computes a clamped screen-coordinate frame anchored cleanly inside `visibleFrame`.
    public func frame(
        in visibleFrame: NotchRect,
        width: Double,
        height: Double,
        insetX: Double = 16,
        insetY: Double = 12
    ) -> NotchRect {
        let clampedW = min(max(0, width), max(0, visibleFrame.width))
        let clampedH = min(max(0, height), max(0, visibleFrame.height))
        let x: Double
        let y: Double
        switch self {
        case .bottomRight:
            x = visibleFrame.maxX - clampedW - insetX
            y = visibleFrame.minY + insetY
        case .bottomLeft:
            x = visibleFrame.minX + insetX
            y = visibleFrame.minY + insetY
        case .topLeft:
            x = visibleFrame.minX + insetX
            y = visibleFrame.maxY - clampedH - insetY
        case .topRight:
            x = visibleFrame.maxX - clampedW - insetX
            y = visibleFrame.maxY - clampedH - insetY
        }
        let clampedX = min(max(x, visibleFrame.minX), max(visibleFrame.minX, visibleFrame.maxX - clampedW))
        let clampedY = min(max(y, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - clampedH))
        return NotchRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }
}

/// Platform-independent rectangle in macOS bottom-left screen coordinates.
public struct NotchRect: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var midX: Double { x + width / 2.0 }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height / 2.0 }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= minX && px <= maxX && py >= minY && py <= maxY
    }
}

/// Pure, cross-platform visual state for the Dynamic Notch perch.
public enum NotchVisualState: String, Codable, Equatable, Hashable, Sendable {
    case collapsed
    case peeking
    case expanded
}

/// Pure screen-geometry model for positioning the Dynamic Notch perch flush with
/// the top edge of any Mac display (with or without a hardware camera notch).
public struct NotchDisplayMetrics: Codable, Equatable, Hashable, Sendable {
    public static let fallbackNotchWidth: Double = 180
    public static let fallbackNotchHeight: Double = 32
    public static let minNotchHeight: Double = 28
    public static let minNonNotchHeight: Double = 22
    public static let maxNotchHeight: Double = 48
    public static let expandedWidth: Double = 408
    public static let expandedBodyHeight: Double = 278
    public static let expandedOverflowExtraHeight: Double = 46

    public let screenFrame: NotchRect
    public let visibleFrame: NotchRect
    public let auxTopLeft: NotchRect?
    public let auxTopRight: NotchRect?

    public init(
        screenFrame: NotchRect,
        visibleFrame: NotchRect,
        auxTopLeft: NotchRect? = nil,
        auxTopRight: NotchRect? = nil
    ) {
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        self.auxTopLeft = auxTopLeft
        self.auxTopRight = auxTopRight
    }

    /// True when both auxiliary top areas exist and leave a positive center gap
    /// between `auxTopLeft.maxX` and `auxTopRight.minX`.
    public var hasHardwareNotch: Bool {
        guard let left = auxTopLeft, let right = auxTopRight else {
            return false
        }
        return left.width > 0 && right.width > 0 && (right.minX - left.maxX) > 0
    }

    /// Exact hardware camera notch gap width, or `180` fallback on non-notch screens.
    public var notchWidth: Double {
        if hasHardwareNotch, let left = auxTopLeft, let right = auxTopRight {
            return right.minX - left.maxX
        }
        return Self.fallbackNotchWidth
    }

    /// Exact horizontal center of the notch (aligned to the hardware gap when present).
    public var notchCenterX: Double {
        if hasHardwareNotch, let left = auxTopLeft, let right = auxTopRight {
            return (left.maxX + right.minX) / 2.0
        }
        return screenFrame.midX
    }

    /// Exact top menu-bar / notch height (`screenFrame.maxY - visibleFrame.maxY`).
    /// On hardware-notched displays, clamped to `28...48`; on non-notch displays with a visible
    /// menu bar (e.g. 24pt), matches exact menu bar height clamped to `22...48` so the collapsed
    /// pill never overhangs into browser tabs or app titlebars. Falls back to `32` when hidden.
    public var notchHeight: Double {
        let topInset = screenFrame.maxY - visibleFrame.maxY
        if topInset > 0 {
            let minHeight = hasHardwareNotch ? Self.minNotchHeight : Self.minNonNotchHeight
            return min(max(topInset, minHeight), Self.maxNotchHeight)
        }
        if hasHardwareNotch, let left = auxTopLeft, let right = auxTopRight {
            let auxHeight = max(left.height, right.height)
            if auxHeight > 0 {
                return min(max(auxHeight, Self.minNotchHeight), Self.maxNotchHeight)
            }
        }
        return Self.fallbackNotchHeight
    }

    /// Per-side flank width extending left and right of the notch gap in the collapsed state.
    /// Sized cleanly for 0 (resting sprite/indicator), 1–2 (1 left + 1 right), 3–4 (2+2),
    /// and 5+ (2 left + right sprites + `+N` overflow badge) without clipping or colliding with menus.
    public func collapsedFlankWidth(sessionCount: Int) -> Double {
        let clampedCount = max(0, min(sessionCount, 5))
        let desiredFlank: Double
        switch clampedCount {
        case 0:
            desiredFlank = 28
        case 1:
            desiredFlank = 36
        case 2:
            desiredFlank = 40
        case 3:
            desiredFlank = 60
        case 4:
            desiredFlank = 64
        default:
            desiredFlank = 76
        }

        if hasHardwareNotch, let left = auxTopLeft, let right = auxTopRight {
            let maxSafeFlank = max(0, min(left.width, right.width) * 0.25)
            return min(desiredFlank, maxSafeFlank)
        }
        let maxNonNotchFlank = max(0, (screenFrame.width - notchWidth) * 0.25)
        return min(desiredFlank, maxNonNotchFlank)
    }

    /// Hugs the notch flanks cleanly (widening symmetrically left & right to hold up to
    /// 4 mini sprites plus a `+N` overflow badge without colliding with menu bar items).
    public func collapsedFrame(sessionCount: Int) -> NotchRect {
        let flank = collapsedFlankWidth(sessionCount: sessionCount)
        let width = notchWidth + flank * 2.0
        return topAnchoredFrame(width: width, height: notchHeight)
    }

    /// Drops cleanly below the notch to display an active escalation banner.
    public func peekingFrame() -> NotchRect {
        let width = max(notchWidth + 140.0, 320.0)
        let height = notchHeight + 42.0
        return topAnchoredFrame(width: width, height: height)
    }

    /// Sleek dark obsidian tray extending down from the notch with the grassy island & crew.
    public func expandedFrame(hasOverflow: Bool) -> NotchRect {
        let extraHeight = hasOverflow ? Self.expandedOverflowExtraHeight : 0.0
        let height = notchHeight + Self.expandedBodyHeight + extraHeight
        return topAnchoredFrame(width: Self.expandedWidth, height: height)
    }

    /// Convenience helper resolving the screen-coordinate frame for any `NotchVisualState`.
    public func frame(
        for visualState: NotchVisualState,
        sessionCount: Int,
        hasOverflow: Bool
    ) -> NotchRect {
        switch visualState {
        case .collapsed:
            return collapsedFrame(sessionCount: sessionCount)
        case .peeking:
            return peekingFrame()
        case .expanded:
            return expandedFrame(hasOverflow: hasOverflow)
        }
    }

    /// Magnetic proximity halo around the collapsed notch (`horizontalPadding` left/right and
    /// `bottomPadding` below the notch bezel) so moving the pointer *close* to the notch expands
    /// it naturally without enlarging `collapsedFrame` or swallowing clicks on underlying tabs.
    public func hoverProximityZone(
        sessionCount: Int,
        horizontalPadding: Double = 20,
        bottomPadding: Double = 16
    ) -> NotchRect {
        let base = collapsedFrame(sessionCount: sessionCount)
        return topAnchoredFrame(
            width: base.width + max(0, horizontalPadding) * 2.0,
            height: base.height + max(0, bottomPadding)
        )
    }

    /// Slightly padded retention zone around the expanded tray so brief edge excursions
    /// do not accidentally collapse the tray while moving toward buttons or sprites.
    public func expandedHoverRetentionZone(
        hasOverflow: Bool,
        padding: Double = 14
    ) -> NotchRect {
        let base = expandedFrame(hasOverflow: hasOverflow)
        let pad = max(0, padding)
        return topAnchoredFrame(
            width: base.width + pad * 2.0,
            height: base.height + pad
        )
    }

    private func topAnchoredFrame(width: Double, height: Double) -> NotchRect {
        let clampedWidth = min(max(0, width), max(0, screenFrame.width))
        let clampedHeight = min(max(0, height), max(0, screenFrame.height))
        let idealX = notchCenterX - clampedWidth / 2.0
        let minAllowedX = screenFrame.minX
        let maxAllowedX = screenFrame.maxX - clampedWidth
        let clampedX = min(max(idealX, minAllowedX), maxAllowedX)
        let y = screenFrame.maxY - clampedHeight
        return NotchRect(x: clampedX, y: y, width: clampedWidth, height: clampedHeight)
    }
}

/// Pure state controller computing the target `NotchVisualState` and stable escalation
/// signatures so dismissed peeks stay quiet until a new escalation arrives.
public struct NotchStateController: Sendable {
    public init() {}

    public func targetState(
        snapshot: ShelfSnapshot,
        isHovered: Bool,
        isPinnedOpen: Bool,
        dismissedEscalationSignature: String?,
        showWelcomePeek: Bool = false,
        behaviorMode: NotchBehaviorMode = .autoHover
    ) -> NotchVisualState {
        Self.targetState(
            snapshot: snapshot,
            isHovered: isHovered,
            isPinnedOpen: isPinnedOpen,
            dismissedEscalationSignature: dismissedEscalationSignature,
            showWelcomePeek: showWelcomePeek,
            behaviorMode: behaviorMode
        )
    }

    public func escalationSignature(for snapshot: ShelfSnapshot) -> String? {
        Self.escalationSignature(for: snapshot)
    }

    public func primaryEscalation(for snapshot: ShelfSnapshot) -> SessionSnapshot? {
        Self.primaryEscalation(for: snapshot)
    }

    public static func targetState(
        snapshot: ShelfSnapshot,
        isHovered: Bool,
        isPinnedOpen: Bool,
        dismissedEscalationSignature: String?,
        showWelcomePeek: Bool = false,
        behaviorMode: NotchBehaviorMode = .autoHover
    ) -> NotchVisualState {
        switch behaviorMode {
        case .alwaysExpanded:
            return .expanded
        case .compactFlanks:
            if isPinnedOpen {
                return .expanded
            }
            return .collapsed
        case .autoHover:
            if isPinnedOpen || isHovered {
                return .expanded
            }
            if let signature = escalationSignature(for: snapshot),
               signature != dismissedEscalationSignature {
                return .peeking
            }
            if showWelcomePeek && snapshot.sessions.isEmpty {
                return .peeking
            }
            return .collapsed
        }
    }

    /// Returns the highest-priority escalating session (`pendingApproval` > `loopAlert` > `collisionWarning`),
    /// preserving `listOrder` tie-breaking.
    public static func primaryEscalation(for snapshot: ShelfSnapshot) -> SessionSnapshot? {
        let ordered = snapshot.listOrder.isEmpty ? snapshot.sessions : snapshot.listOrder
        var best: SessionSnapshot?
        var bestTier = 0
        for session in ordered where session.needsAttention {
            let tier = attentionTier(for: session)
            if best == nil || tier > bestTier {
                best = session
                bestTier = tier
            }
        }
        return best
    }

    /// Deterministic signature of all active escalations in `snapshot`, or `nil` if none exist.
    /// Stable across elapsed-time ticks and unrelated session activity so dismissing a peek
    /// stays dismissed for that exact alert until a new escalation arrives.
    public static func escalationSignature(for snapshot: ShelfSnapshot) -> String? {
        let source = snapshot.listOrder.isEmpty ? snapshot.sessions : snapshot.listOrder
        var seenIds = Set<String>()
        let escalating = source
            .filter { $0.needsAttention && seenIds.insert($0.id).inserted }
            .sorted { $0.id < $1.id }

        guard !escalating.isEmpty else {
            return nil
        }

        return escalating.map { session in
            let requestIds = session.pendingRequests
                .map(\.id)
                .sorted()
                .joined(separator: ",")
            let loopPart: String
            switch session.loopAlert {
            case let .testFailureLoop(count):
                loopPart = "test:\(count)"
            case let .buildFailureLoop(count):
                loopPart = "build:\(count)"
            case nil:
                loopPart = ""
            }
            let collisionPart: String
            if let collision = session.collisionWarning {
                let peers = collision.conflictingSessionIds.sorted().joined(separator: ",")
                collisionPart = "\(collision.checkoutRoot):\(peers)"
            } else {
                collisionPart = ""
            }
            return "\(session.id)|req=\(requestIds)|loop=\(loopPart)|col=\(collisionPart)"
        }.joined(separator: ";")
    }

    private static func attentionTier(for session: SessionSnapshot) -> Int {
        if !session.pendingRequests.isEmpty { return 3 }
        if session.loopAlert != nil { return 2 }
        if session.collisionWarning != nil { return 1 }
        return 0
    }
}

/// Snapshot of the frontmost user application recorded right before jumping to an agent window.
public struct JumpBackRecord: Codable, Equatable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let processIdentifier: Int32
    public let localizedName: String
    public let recordedAt: Date

    public init(
        bundleIdentifier: String,
        processIdentifier: Int32,
        localizedName: String,
        recordedAt: Date = Date()
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.localizedName = localizedName
        self.recordedAt = recordedAt
    }
}

/// Tracks the last non-Pixel-Perch application the user was working in before focusing an agent,
/// enabling single-shortcut jump-back (`⌃⌥B`) while ignoring stale targets older than 30 minutes.
public struct JumpBackTracker: Equatable, Sendable {
    public static let pixelPerchBundleIdentifier = "dev.pixelperch.app"
    public static let defaultMaxAgeSeconds: TimeInterval = 30 * 60

    public let ignoredBundleIdentifiers: Set<String>
    private var latestRecord: JumpBackRecord?
    private var lastFocusedAgentBundleId: String?
    private var lastFocusedAgentPID: Int32?

    public init(
        ignoredBundleIdentifiers: Set<String> = [JumpBackTracker.pixelPerchBundleIdentifier]
    ) {
        self.ignoredBundleIdentifiers = Set(
            ignoredBundleIdentifiers.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        )
        self.latestRecord = nil
        self.lastFocusedAgentBundleId = nil
        self.lastFocusedAgentPID = nil
    }

    /// Records `app` as the jump-back target unless its bundle identifier is empty, ignored
    /// (such as Pixel Perch's own `dev.pixelperch.app`), or matches the agent window Pixel Perch
    /// just focused while an existing jump-back target is still fresh. Returns `true` if stored.
    @discardableResult
    public mutating func record(
        app: JumpBackRecord,
        maxAgeSeconds: TimeInterval = JumpBackTracker.defaultMaxAgeSeconds
    ) -> Bool {
        let normalizedBundleId = app.bundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedBundleId.isEmpty,
              !ignoredBundleIdentifiers.contains(normalizedBundleId) else {
            return false
        }

        // Preserve the original user app during rapid agent-to-agent cycling (e.g. repeated ⌃⌥Space).
        if peek(now: app.recordedAt, maxAgeSeconds: maxAgeSeconds) != nil,
           matchesLastFocusedAgent(normalizedBundleId: normalizedBundleId, pid: app.processIdentifier) {
            return false
        }

        latestRecord = app
        lastFocusedAgentBundleId = nil
        lastFocusedAgentPID = nil
        return true
    }

    /// Notes the terminal/editor application Pixel Perch just focused for an agent session so
    /// immediate back-to-back agent jumps keep the user's original app as the jump-back target.
    public mutating func noteAgentFocus(bundleIdentifier: String?, processIdentifier: Int32? = nil) {
        let normalized = bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        lastFocusedAgentBundleId = (normalized?.isEmpty == false) ? normalized : nil
        lastFocusedAgentPID = (processIdentifier ?? 0) > 0 ? processIdentifier : nil
    }

    /// Inspects the active jump-back target without consuming it, returning `nil` if empty or expired.
    public func peek(
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = JumpBackTracker.defaultMaxAgeSeconds
    ) -> JumpBackRecord? {
        guard let record = latestRecord else {
            return nil
        }
        guard now.timeIntervalSince(record.recordedAt) <= maxAgeSeconds else {
            return nil
        }
        return record
    }

    /// Pops and returns the active jump-back target, or `nil` if none exists or it has expired.
    public mutating func pop(
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = JumpBackTracker.defaultMaxAgeSeconds
    ) -> JumpBackRecord? {
        defer { clear() }
        return peek(now: now, maxAgeSeconds: maxAgeSeconds)
    }

    /// Clears any stored jump-back record and agent-focus state.
    public mutating func clear() {
        latestRecord = nil
        lastFocusedAgentBundleId = nil
        lastFocusedAgentPID = nil
    }

    private func matchesLastFocusedAgent(normalizedBundleId: String, pid: Int32) -> Bool {
        if let lastPID = lastFocusedAgentPID, pid > 0, pid == lastPID {
            return true
        }
        if let lastBundle = lastFocusedAgentBundleId, normalizedBundleId == lastBundle {
            return true
        }
        return false
    }
}
