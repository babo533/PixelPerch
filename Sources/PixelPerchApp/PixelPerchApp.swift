#if os(macOS)
import AgentAdapters
import AppKit
import ArtPacks
import Carbon.HIToolbox
import CoreGraphics
import FocusAdapters
import ServiceManagement
import SessionCore
import SessionDiscovery
import SwiftUI
@preconcurrency import UserNotifications

/// Non-activating floating perch panel that NEVER steals keyboard focus or interrupts typing,
/// stays out of full-screen apps by default, and confines click targets to visible controls.
final class QuietPerchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        // Stay out of full-screen spaces by default so coding/writing stays undisturbed.
        collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
    }
}

/// Manages the optional compact corner floating perch window (Pip, Moss, Fig, Sunny on their grassy island),
/// showing or hiding it immediately without ever activating the app or moving any user window.
@MainActor
final class FloatingPerchController {
    private var panel: QuietPerchPanel?
    private var isVisible: Bool = false
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionIfNeeded()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func setVisible(_ visible: Bool, model: ShelfViewModel) {
        isVisible = visible
        if visible {
            if panel == nil {
                let frame = Self.defaultCornerFrame()
                let created = QuietPerchPanel(contentRect: frame)
                created.contentView = NSHostingView(rootView: FloatingPerchIslandView(model: model))
                panel = created
            } else {
                repositionIfNeeded()
            }
            panel?.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
    }

    private func repositionIfNeeded() {
        guard isVisible, let panel else { return }
        let isOnAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(panel.frame) }
        if !isOnAnyScreen {
            panel.setFrame(Self.defaultCornerFrame(), display: true)
        }
    }

    private static func defaultCornerFrame() -> NSRect {
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        // Generous frame so the speech bubble, top border, drop shadows, hover hops,
        // and full 176x17 grassy island are never clipped by window bounds.
        let width: CGFloat = 384
        let height: CGFloat = 295
        let origin = NSPoint(
            x: screenFrame.maxX - width - 16,
            y: screenFrame.minY + 12
        )
        return NSRect(origin: origin, size: NSSize(width: width, height: height))
    }
}

/// Non-activating top-anchored borderless panel flush with the MacBook camera notch
/// (or top-center menu bar on non-notch displays). Never steals keyboard focus and
/// dynamically resizes to its active visual state so clicks below the collapsed notch
/// are never swallowed.
final class NotchPerchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect, hideInFullScreen: Bool = true) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        setHideInFullScreen(hideInFullScreen)
    }

    func setHideInFullScreen(_ hide: Bool) {
        if hide {
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        } else {
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        }
    }
}

/// Hosts SwiftUI notch content with an always-active `NSTrackingArea` so hover enter/exit
/// works reliably in a non-activating `NSPanel` even while another application is frontmost.
@MainActor
private final class NotchTrackingContainerView<Content: View>: NSView {
    private let hostingView: NSHostingView<Content>
    private var trackingArea: NSTrackingArea?
    var onHoverChanged: ((Bool) -> Void)?

    init(rootView: Content) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = bounds
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

/// Manages the Dynamic Notch panel lifecycle, hardware-notch screen detection,
/// display-reconfiguration re-alignment, debounced hover transitions, and exact frame sizing.
@MainActor
final class NotchPerchController {
    private var panel: NotchPerchPanel?
    private var isVisible: Bool = false
    private var hideInFullScreen: Bool = true
    private var lastVisualState: NotchVisualState = .collapsed
    private var lastSessionCount: Int = 0
    private var lastHasOverflow: Bool = false
    private var lastHasAgentTeamRow: Bool = false
    private var lastHasWorktreeConfirmStrip: Bool = false
    private var cachedMetrics: NotchDisplayMetrics = NotchPerchController.currentDisplayMetrics()
    private var isPointerInProximity: Bool = false
    private var suppressHoverUntilExit: Bool = false
    private var hoverEnterTask: Task<Void, Never>?
    private var hoverExitTask: Task<Void, Never>?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?

    var onMetricsChanged: ((NotchDisplayMetrics) -> Void)?
    var onHoverStateChanged: ((Bool) -> Void)?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.realignForCurrentScreen()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
    }

    func setHideInFullScreen(_ hide: Bool) {
        hideInFullScreen = hide
        panel?.setHideInFullScreen(hide)
    }

    static func currentDisplayMetrics() -> NotchDisplayMetrics {
        guard let screen = preferredScreen() else {
            return NotchDisplayMetrics(
                screenFrame: NotchRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: NotchRect(x: 0, y: 0, width: 1440, height: 868)
            )
        }
        return metrics(for: screen)
    }

    static func preferredScreen() -> NSScreen? {
        let screens = NSScreen.screens
        if let main = NSScreen.main, metrics(for: main).hasHardwareNotch {
            return main
        }
        if let notched = screens.first(where: { metrics(for: $0).hasHardwareNotch }) {
            return notched
        }
        return NSScreen.main ?? screens.first
    }

    static func metrics(for screen: NSScreen) -> NotchDisplayMetrics {
        NotchDisplayMetrics(
            screenFrame: notchRect(from: screen.frame),
            visibleFrame: notchRect(from: screen.visibleFrame),
            auxTopLeft: screen.auxiliaryTopLeftArea.map(notchRect(from:)),
            auxTopRight: screen.auxiliaryTopRightArea.map(notchRect(from:))
        )
    }

    private static func notchRect(from rect: NSRect) -> NotchRect {
        NotchRect(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    private static func nsRect(from rect: NotchRect) -> NSRect {
        NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    func setVisible(
        _ visible: Bool,
        model: ShelfViewModel,
        visualState: NotchVisualState,
        sessionCount: Int,
        hasOverflow: Bool,
        hasAgentTeamRow: Bool = false,
        hasWorktreeConfirmStrip: Bool = false
    ) {
        isVisible = visible
        lastVisualState = visualState
        lastSessionCount = sessionCount
        lastHasOverflow = hasOverflow
        lastHasAgentTeamRow = hasAgentTeamRow
        lastHasWorktreeConfirmStrip = hasWorktreeConfirmStrip

        if visible {
            let metrics = Self.currentDisplayMetrics()
            cachedMetrics = metrics
            onMetricsChanged?(metrics)
            let frame = Self.nsRect(
                from: metrics.frame(
                    for: visualState,
                    sessionCount: sessionCount,
                    hasOverflow: hasOverflow,
                    hasAgentTeamRow: hasAgentTeamRow,
                    hasWorktreeConfirmStrip: hasWorktreeConfirmStrip
                )
            )
            if panel == nil {
                let created = NotchPerchPanel(contentRect: frame, hideInFullScreen: hideInFullScreen)
                let container = NotchTrackingContainerView(rootView: NotchPerchView(model: model))
                container.onHoverChanged = { [weak self] hovering in
                    self?.handleDirectTrackingHover(hovering)
                }
                created.contentView = container
                panel = created
            } else {
                panel?.setHideInFullScreen(hideInFullScreen)
                applyFrame(frame)
            }
            startProximityMonitors()
            panel?.orderFrontRegardless()
        } else {
            stopProximityMonitors()
            isPointerInProximity = false
            hoverEnterTask?.cancel()
            hoverEnterTask = nil
            hoverExitTask?.cancel()
            hoverExitTask = nil
            panel?.orderOut(nil)
        }
    }

    func updateLayout(
        visualState: NotchVisualState,
        sessionCount: Int,
        hasOverflow: Bool,
        hasAgentTeamRow: Bool = false,
        hasWorktreeConfirmStrip: Bool = false
    ) {
        lastVisualState = visualState
        lastSessionCount = sessionCount
        lastHasOverflow = hasOverflow
        lastHasAgentTeamRow = hasAgentTeamRow
        lastHasWorktreeConfirmStrip = hasWorktreeConfirmStrip
        guard isVisible, panel != nil else { return }

        let metrics = Self.currentDisplayMetrics()
        cachedMetrics = metrics
        onMetricsChanged?(metrics)
        let targetFrame = Self.nsRect(
            from: metrics.frame(
                for: visualState,
                sessionCount: sessionCount,
                hasOverflow: hasOverflow,
                hasAgentTeamRow: hasAgentTeamRow,
                hasWorktreeConfirmStrip: hasWorktreeConfirmStrip
            )
        )
        applyFrame(targetFrame)
    }

    func realignForCurrentScreen() {
        let metrics = Self.currentDisplayMetrics()
        cachedMetrics = metrics
        onMetricsChanged?(metrics)
        guard isVisible, let panel else { return }
        if !isPointerInActiveHoverZone(point: NSEvent.mouseLocation) {
            isPointerInProximity = false
            hoverEnterTask?.cancel()
            hoverEnterTask = nil
            onHoverStateChanged?(false)
        }
        let targetFrame = Self.nsRect(
            from: metrics.frame(
                for: lastVisualState,
                sessionCount: lastSessionCount,
                hasOverflow: lastHasOverflow,
                hasAgentTeamRow: lastHasAgentTeamRow,
                hasWorktreeConfirmStrip: lastHasWorktreeConfirmStrip
            )
        )
        applyFrame(targetFrame)
        panel.orderFrontRegardless()
    }

    private func applyFrame(_ targetFrame: NSRect) {
        guard let panel else { return }
        if !panel.frame.equalTo(targetFrame) {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func startProximityMonitors() {
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluatePointerProximity()
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.evaluatePointerProximity()
                }
                return event
            }
        }
    }

    private func stopProximityMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func isPointerInActiveHoverZone(point: NSPoint) -> Bool {
        if let panel, panel.frame.contains(point) {
            return true
        }
        let px = Double(point.x)
        let py = Double(point.y)
        if lastVisualState == .expanded {
            return cachedMetrics
                .expandedHoverRetentionZone(
                    hasOverflow: lastHasOverflow,
                    hasAgentTeamRow: lastHasAgentTeamRow,
                    hasWorktreeConfirmStrip: lastHasWorktreeConfirmStrip
                )
                .contains(x: px, y: py)
        }
        return cachedMetrics
            .hoverProximityZone(sessionCount: lastSessionCount)
            .contains(x: px, y: py)
    }

    func suppressHoverUntilPointerLeaves() {
        suppressHoverUntilExit = true
        hoverEnterTask?.cancel()
        hoverEnterTask = nil
        hoverExitTask?.cancel()
        hoverExitTask = nil
    }

    private func evaluatePointerProximity() {
        guard isVisible, panel != nil else { return }
        let inZone = isPointerInActiveHoverZone(point: NSEvent.mouseLocation)
        if suppressHoverUntilExit {
            if !inZone {
                suppressHoverUntilExit = false
                isPointerInProximity = false
            }
            return
        }
        guard inZone != isPointerInProximity else { return }
        isPointerInProximity = inZone
        handleHoverChanged(inZone)
    }

    private func handleDirectTrackingHover(_ hovering: Bool) {
        let inZone = hovering || isPointerInActiveHoverZone(point: NSEvent.mouseLocation)
        if suppressHoverUntilExit {
            if !inZone {
                suppressHoverUntilExit = false
                isPointerInProximity = false
            }
            return
        }
        guard inZone != isPointerInProximity else { return }
        isPointerInProximity = inZone
        handleHoverChanged(inZone)
    }

    private func handleHoverChanged(_ hovering: Bool) {
        hoverEnterTask?.cancel()
        hoverEnterTask = nil
        hoverExitTask?.cancel()
        hoverExitTask = nil
        if hovering {
            // Brief hover-intent delay prevents accidental expansion when crossing to an upper display
            // and gives users time to click the dismiss button on a peeking alert banner.
            let delayMs: Int = (lastVisualState == .peeking) ? 260 : 110
            hoverEnterTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self, !Task.isCancelled else { return }
                if self.isPointerInActiveHoverZone(point: NSEvent.mouseLocation) {
                    self.onHoverStateChanged?(true)
                } else {
                    self.isPointerInProximity = false
                }
            }
        } else {
            hoverExitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard let self, !Task.isCancelled else { return }
                if self.isPointerInActiveHoverZone(point: NSEvent.mouseLocation) {
                    self.isPointerInProximity = true
                    return
                }
                self.onHoverStateChanged?(false)
            }
        }
    }
}

/// Pre-renders Classic Crew sprites and the 176x17 grassy island once into crisp nearest-neighbor
/// GPU textures (`CGImage`) so animations run at buttery 60/120fps with near-zero CPU usage.
@MainActor
private enum PixelSpriteImageCache {
    private struct SpriteKey: Hashable {
        let character: ClassicCrewSprites.CharacterID
        let showAlert: Bool
        let showSleep: Bool
        let showSparkle: Bool
    }

    private static var spriteCache: [SpriteKey: CGImage] = [:]
    private static var cachedIsland: CGImage?

    static func spriteImage(
        for character: ClassicCrewSprites.CharacterID,
        showAlert: Bool,
        showSleep: Bool,
        showSparkle: Bool
    ) -> CGImage? {
        let key = SpriteKey(character: character, showAlert: showAlert, showSleep: showSleep, showSparkle: showSparkle)
        if let existing = spriteCache[key] {
            return existing
        }
        let grid = ClassicCrewSprites.sprite(
            for: character,
            showAlert: showAlert,
            showSleep: showSleep,
            showSparkle: showSparkle
        )
        guard let image = makeCGImage(from: grid) else { return nil }
        spriteCache[key] = image
        return image
    }

    static func islandImage() -> CGImage? {
        if let existing = cachedIsland {
            return existing
        }
        let image = makeCGImage(from: ClassicCrewSprites.grassyIsland())
        cachedIsland = image
        return image
    }

    private static func makeCGImage(from grid: ClassicCrewSprites.SpriteGrid) -> CGImage? {
        let width = grid.width
        let height = grid.height
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for pixel in grid.pixels {
            guard pixel.x >= 0, pixel.x < width, pixel.y >= 0, pixel.y < height else { continue }
            let offset = (pixel.y * width + pixel.x) * 4
            bytes[offset] = pixel.color.r
            bytes[offset + 1] = pixel.color.g
            bytes[offset + 2] = pixel.color.b
            bytes[offset + 3] = pixel.color.a
        }
        let data = Data(bytes) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Renders an exact 32x30 pixel-art Classic Crew character (Pip, Moss, Fig, or Sunny)
/// via a GPU-cached nearest-neighbor texture with smooth continuous breathing/working/alert
/// motion and spring hover-hop (automatically paused when Reduce Motion is enabled).
struct PixelSpriteView: View {
    let characterId: String
    let animationState: CharacterAnimationState
    let reduceMotion: Bool
    var width: CGFloat = 48
    var isHovered: Bool = false

    private var height: CGFloat {
        width * CGFloat(ClassicCrewSprites.spriteHeight) / CGFloat(ClassicCrewSprites.spriteWidth)
    }

    var body: some View {
        let crewMember = ClassicCrewSprites.CharacterID.from(characterId: characterId)
        let cgImage = PixelSpriteImageCache.spriteImage(
            for: crewMember,
            showAlert: animationState == .alert,
            showSleep: animationState == .sleeping || (crewMember == .fig && animationState == .idle),
            showSparkle: animationState == .celebrate
        )

        Group {
            if let cgImage {
                if reduceMotion || animationState == .sleeping {
                    spriteImage(cgImage)
                } else {
                    TimelineView(.animation) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        let motion = smoothMotion(at: t, state: animationState, seed: Double(crewMember.hashValue & 0xF) * 0.45)
                        spriteImage(cgImage)
                            .scaleEffect(x: motion.scaleX, y: motion.scaleY, anchor: .bottom)
                            .offset(y: motion.offsetY)
                    }
                }
            } else {
                Color.clear.frame(width: width, height: height)
            }
        }
        .scaleEffect(isHovered && !reduceMotion ? 1.06 : 1.0, anchor: .bottom)
        .offset(y: isHovered && !reduceMotion ? -6.5 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.54), value: isHovered)
        .accessibilityHidden(true)
    }

    private func spriteImage(_ cgImage: CGImage) -> some View {
        Image(decorative: cgImage, scale: 1.0, orientation: .up)
            .interpolation(.none)
            .resizable()
            .frame(width: width, height: height)
    }

    private func smoothMotion(
        at time: TimeInterval,
        state: CharacterAnimationState,
        seed: Double
    ) -> (offsetY: CGFloat, scaleX: CGFloat, scaleY: CGFloat) {
        let t = time + seed
        switch state {
        case .idle:
            let wave = sin(t * 2.1)
            let lift = -0.7 * (wave + 1.0) * 0.5
            return (CGFloat(lift), CGFloat(1.0 - 0.012 * wave), CGFloat(1.0 + 0.02 * wave))
        case .typing:
            let wave = abs(sin(t * 5.0))
            return (CGFloat(-3.4 * wave), CGFloat(1.0 - 0.024 * wave), CGFloat(1.0 + 0.036 * wave))
        case .alert:
            let bounce = pow(abs(sin(t * 4.2)), 1.5)
            return (CGFloat(-5.2 * bounce), CGFloat(1.0 - 0.03 * bounce), CGFloat(1.0 + 0.045 * bounce))
        case .celebrate:
            let hop = pow(abs(sin(t * 5.6)), 1.35)
            return (CGFloat(-6.0 * hop), CGFloat(1.0 - 0.035 * hop), CGFloat(1.0 + 0.05 * hop))
        case .sleeping:
            return (0, 1, 1)
        }
    }
}

/// Renders the exact 176x17 grassy floating island platform as a crisp GPU texture.
struct GrassyIslandView: View {
    var body: some View {
        if let cgImage = PixelSpriteImageCache.islandImage() {
            Image(decorative: cgImage, scale: 1.0, orientation: .up)
                .interpolation(.none)
                .resizable()
                .aspectRatio(CGFloat(ClassicCrewSprites.islandWidth) / CGFloat(ClassicCrewSprites.islandHeight), contentMode: .fit)
                .accessibilityHidden(true)
        }
    }
}

/// Swift-6-safe box for bridging Carbon `InstallEventHandler` callbacks back onto `@MainActor`.
private final class HotkeyCallbackBox: @unchecked Sendable {
    let onNextSession: @MainActor @Sendable () -> Void
    let onJumpBack: @MainActor @Sendable () -> Void

    init(
        onNextSession: @escaping @MainActor @Sendable () -> Void,
        onJumpBack: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onNextSession = onNextSession
        self.onJumpBack = onJumpBack
    }

    @MainActor
    func handle(id: UInt32) {
        switch id {
        case 1:
            onNextSession()
        case 2:
            onJumpBack()
        default:
            break
        }
    }
}

/// Registers system-wide macOS hotkeys (`⌃⌥Space` for Next Session, `⌃⌥B` for Jump Back)
/// using Carbon `RegisterEventHotKey`, working globally without Accessibility permission.
@MainActor
final class GlobalHotkeyManager {
    private nonisolated static let signature: OSType = 0x50524348 // 'PRCH'

    nonisolated(unsafe) private var nextHotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var jumpBackHotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var handlerRef: EventHandlerRef?
    nonisolated(unsafe) private var callbackBox: HotkeyCallbackBox?

    deinit {
        if let nextHotKeyRef {
            UnregisterEventHotKey(nextHotKeyRef)
        }
        if let jumpBackHotKeyRef {
            UnregisterEventHotKey(jumpBackHotKeyRef)
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
        callbackBox = nil
    }

    @discardableResult
    func registerShortcuts(
        onNextSession: @escaping @MainActor @Sendable () -> Void,
        onJumpBack: @escaping @MainActor @Sendable () -> Void
    ) -> (nextRegistered: Bool, jumpBackRegistered: Bool) {
        unregister()
        let box = HotkeyCallbackBox(onNextSession: onNextSession, onJumpBack: onJumpBack)
        self.callbackBox = box

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handler: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else { return noErr }
            let box = Unmanaged<HotkeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            let matchedID = hotKeyID.id
            Task { @MainActor in
                box.handle(id: matchedID)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            handler,
            1,
            &eventType,
            Unmanaged.passUnretained(box).toOpaque(),
            &handlerRef
        )
        guard installStatus == noErr else { return (false, false) }

        let nextID = EventHotKeyID(signature: Self.signature, id: 1)
        let nextStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey | optionKey),
            nextID,
            GetApplicationEventTarget(),
            0,
            &nextHotKeyRef
        )

        let jumpBackID = EventHotKeyID(signature: Self.signature, id: 2)
        let jumpBackStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_B),
            UInt32(controlKey | optionKey),
            jumpBackID,
            GetApplicationEventTarget(),
            0,
            &jumpBackHotKeyRef
        )
        return (nextStatus == noErr, jumpBackStatus == noErr)
    }

    func unregister() {
        if let nextHotKeyRef {
            UnregisterEventHotKey(nextHotKeyRef)
            self.nextHotKeyRef = nil
        }
        if let jumpBackHotKeyRef {
            UnregisterEventHotKey(jumpBackHotKeyRef)
            self.jumpBackHotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
        callbackBox = nil
    }
}

@MainActor
final class ShelfViewModel: ObservableObject {
    private static let displayModeDefaultsKey = "PixelPerch.displayMode"
    private static let legacyFloatingPerchDefaultsKey = "PixelPerch.showFloatingPerch"
    private static let notificationsDefaultsKey = "PixelPerch.notifyOnEscalations"
    private static let hideInFullScreenDefaultsKey = "PixelPerch.hideInFullScreen"
    private static let firstRunWelcomeDefaultsKey = "PixelPerch.hasShownFirstRunWelcome"
    private static let autoSettleDefaultsKey = "PixelPerch.autoSettleAfterSeconds"
    private static let usageReadoutDefaultsKey = "PixelPerch.usageReadoutEnabled"

    @Published var snapshot: ShelfSnapshot = ShelfSnapshot(
        generatedAt: Date(),
        sessions: [],
        listOrder: [],
        pendingApprovalCount: 0,
        unreadCount: 0
    )
    @Published var selectedSessionId: String?
    @Published var hoveredSessionId: String?
    @Published var editingLabelSessionId: String?
    @Published var labelDraft: String = ""
    @Published var connectionReports: [AgentConnectionReport] = []
    @Published var changedFilesByDirectory: [String: String] = [:]
    @Published var todayInsights: WorkflowInsightsReport = WorkflowInsightsAnalyzer.analyze(events: [])
    @Published var worktreeInspectionByRoot: [String: WorktreeInspection] = [:]
    @Published var pendingPromoteSessionId: String? {
        didSet {
            syncNotchVisualState()
        }
    }
    @Published var isWorktreeBusy: Bool = false
    @Published var isPromotingWorktree: Bool = false
    @Published var usageReadoutEnabled: Bool {
        didSet {
            UserDefaults.standard.set(usageReadoutEnabled, forKey: Self.usageReadoutDefaultsKey)
            if usageReadoutEnabled {
                refreshUsageQuotaOffMainActor()
            } else {
                usageQuotaReport = UsageQuotaAnalyzer.disabledReport()
            }
        }
    }
    @Published var selectedUsageWindow: UsageWindow = .hours24
    @Published var usageQuotaReport: UsageQuotaReport = UsageQuotaAnalyzer.disabledReport()
    @Published var lastStatusBanner: String?
    @Published var showGrassPlatform: Bool = true
    @Published var previewDemoCrew: Bool = false {
        didSet {
            if previewDemoCrew {
                markFirstRunWelcomeShown()
            }
            syncNotchVisualState()
        }
    }
    @Published var showingNotchSetup: Bool = false {
        didSet {
            if showingNotchSetup && pendingPromoteSessionId != nil {
                pendingPromoteSessionId = nil
            }
            syncNotchVisualState()
        }
    }
    @Published var hasShownFirstRunWelcome: Bool {
        didSet {
            UserDefaults.standard.set(hasShownFirstRunWelcome, forKey: Self.firstRunWelcomeDefaultsKey)
            syncNotchVisualState()
        }
    }
    @Published var hideInFullScreen: Bool {
        didSet {
            UserDefaults.standard.set(hideInFullScreen, forKey: Self.hideInFullScreenDefaultsKey)
            notchController.setHideInFullScreen(hideInFullScreen)
        }
    }
    @Published var displayMode: PerchDisplayMode {
        didSet {
            UserDefaults.standard.set(displayMode.rawValue, forKey: Self.displayModeDefaultsKey)
            applyDisplayMode()
        }
    }
    @Published var notchMetrics: NotchDisplayMetrics
    @Published var notchVisualState: NotchVisualState = .collapsed
    @Published var isNotchHovered: Bool = false
    @Published var isNotchPinnedOpen: Bool = false
    @Published var jumpBackTarget: JumpBackRecord?
    @Published var notifyOnEscalations: Bool {
        didSet {
            UserDefaults.standard.set(notifyOnEscalations, forKey: Self.notificationsDefaultsKey)
            if notifyOnEscalations {
                requestNotificationPermissionIfBundled()
            }
        }
    }
    @Published var launchAtLogin: Bool = false
    @Published var hotkeyRegistered: Bool = false
    @Published var jumpBackHotkeyRegistered: Bool = false
    @Published var activeArtPack: LoadedArtPack = ArtPackLoader.builtInPack
    /// Read-only per-repo agent-team status (ADR-004); empty when no live session sits in a board repo.
    @Published var agentTeamBadges: [AgentTeamBadge] = []
    /// Distinct board roots beyond the notch cap, shown as `+N`.
    @Published var agentTeamDroppedRootCount: Int = 0
    @Published var showCollapsedSessions: Bool = false
    @Published var quickJumpQuery: String = ""
    @Published private(set) var slotIndex = StableSlotIndex()

    private let store: SessionStore
    private let discovery = SessionDiscovery()
    private let journal = LocalEventJournal()
    private let configManager = HookConfigManager()
    private let focusCoordinator = FocusCoordinator()
    private let floatingController = FloatingPerchController()
    private let notchController = NotchPerchController()
    private let notchStateController = NotchStateController()
    private let hotkeyManager = GlobalHotkeyManager()
    private var jumpBackTracker: JumpBackTracker
    private var lastNonSelfFrontmostApp: JumpBackRecord?
    private var dismissedEscalationSignature: String?
    private var lastAttentionFocusedSessionId: String?
    private var shortcutsInitialized: Bool = false
    private var pollTask: Task<Void, Never>?
    private var pollCounter: Int = 0
    private var notifiedEscalationKeys: Set<String> = []
    private let boardAggregator = BoardStatusAggregator()
    private let worktreeManager: any GitWorktreeManaging = SystemWorktreeManager()
    private var agentTeamAlerts = AgentTeamAlertTracker()
    private var boardRefreshInFlight = false
    nonisolated(unsafe) private var launchObserver: NSObjectProtocol?
    nonisolated(unsafe) private var workspaceActivateObserver: NSObjectProtocol?

    var verifyBeforeStopEnabled: Bool {
        connectionReports.contains { ($0.agent == .claudeCode || $0.agent == .antigravity) && $0.verifyBeforeStopEnabled }
    }

    var hasAnyConnectedAgent: Bool {
        connectionReports.contains { $0.status == .connected }
    }

    var shouldShowFirstRunWelcome: Bool {
        !hasShownFirstRunWelcome && !previewDemoCrew && snapshot.sessions.isEmpty && !hasAnyConnectedAgent
    }

    var showsAgentTeamRow: Bool {
        !agentTeamBadges.isEmpty && !showingNotchSetup
    }

    var showsWorktreeConfirmStrip: Bool {
        pendingPromoteSessionId != nil && !showingNotchSetup
    }

    var displayedSnapshot: ShelfSnapshot {
        if previewDemoCrew {
            return Self.makeDemoSnapshot()
        }
        return snapshot
    }

    init() {
        let env = ProcessInfo.processInfo.environment
        let configuredAutoSettle: TimeInterval
        if let raw = env["PIXEL_PERCH_AUTO_SETTLE_SECONDS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = Double(raw),
           parsed.isFinite,
           parsed >= 0 {
            configuredAutoSettle = parsed
        } else if let saved = UserDefaults.standard.object(forKey: Self.autoSettleDefaultsKey) as? Double,
                  saved.isFinite,
                  saved >= 0 {
            configuredAutoSettle = saved
        } else {
            configuredAutoSettle = SessionLifecycleState.defaultAutoSettleAfterSeconds
        }
        self.store = SessionStore(autoSettleAfterSeconds: configuredAutoSettle)

        let initialMetrics = NotchPerchController.currentDisplayMetrics()
        self.notchMetrics = initialMetrics

        if let savedRaw = UserDefaults.standard.string(forKey: Self.displayModeDefaultsKey),
           let savedMode = PerchDisplayMode(rawValue: savedRaw) {
            self.displayMode = savedMode
        } else if let legacyFloating = UserDefaults.standard.object(forKey: Self.legacyFloatingPerchDefaultsKey) as? Bool,
                  legacyFloating == false {
            self.displayMode = .menuBarOnly
        } else {
            self.displayMode = PerchDisplayMode.defaultMode(hasHardwareNotch: initialMetrics.hasHardwareNotch)
        }

        let savedHideFullScreen = UserDefaults.standard.object(forKey: Self.hideInFullScreenDefaultsKey) as? Bool
        self.hideInFullScreen = savedHideFullScreen ?? true
        self.hasShownFirstRunWelcome = UserDefaults.standard.bool(forKey: Self.firstRunWelcomeDefaultsKey)
        let savedNotify = UserDefaults.standard.object(forKey: Self.notificationsDefaultsKey) as? Bool
        self.notifyOnEscalations = savedNotify ?? false
        let savedUsageReadout = UserDefaults.standard.object(forKey: Self.usageReadoutDefaultsKey) as? Bool
        self.usageReadoutEnabled = savedUsageReadout ?? false
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        var ignoredBundleIDs: Set<String> = [JumpBackTracker.pixelPerchBundleIdentifier]
        if let ownBundleID = Bundle.main.bundleIdentifier, !ownBundleID.isEmpty {
            ignoredBundleIDs.insert(ownBundleID)
        }
        self.jumpBackTracker = JumpBackTracker(ignoredBundleIdentifiers: ignoredBundleIDs)
        self.notchController.setHideInFullScreen(self.hideInFullScreen)

        notchController.onMetricsChanged = { [weak self] metrics in
            guard let self else { return }
            if self.notchMetrics != metrics {
                self.notchMetrics = metrics
            }
        }
        notchController.onHoverStateChanged = { [weak self] hovering in
            guard let self else { return }
            if self.isNotchHovered != hovering {
                self.isNotchHovered = hovering
                if !hovering && !self.isNotchPinnedOpen {
                    self.showingNotchSetup = false
                    self.pendingPromoteSessionId = nil
                }
                self.syncNotchVisualState()
            }
        }

        recordActivatedFrontmostApp()
        refreshConnections()
        startPolling()

        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recordActivatedFrontmostApp()
            }
        }

        launchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyDisplayMode()
                self.ensureHotkeysRegistered()
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            self.applyDisplayMode()
            self.ensureHotkeysRegistered()
        }
    }

    deinit {
        if let launchObserver {
            NotificationCenter.default.removeObserver(launchObserver)
        }
        if let workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivateObserver)
        }
    }

    private func recordActivatedFrontmostApp() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleId = app.bundleIdentifier,
              !bundleId.isEmpty else {
            return
        }
        let normalized = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ownId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized != JumpBackTracker.pixelPerchBundleIdentifier,
              normalized != ownId else {
            return
        }
        lastNonSelfFrontmostApp = JumpBackRecord(
            bundleIdentifier: bundleId,
            processIdentifier: app.processIdentifier,
            localizedName: app.localizedName ?? bundleId,
            recordedAt: Date()
        )
    }

    private func ensureHotkeysRegistered() {
        guard !shortcutsInitialized else { return }
        shortcutsInitialized = true
        let status = hotkeyManager.registerShortcuts(
            onNextSession: { [weak self] in
                self?.focusNextAttention()
            },
            onJumpBack: { [weak self] in
                self?.jumpBack()
            }
        )
        hotkeyRegistered = status.nextRegistered
        jumpBackHotkeyRegistered = status.jumpBackRegistered
    }

    func markFirstRunWelcomeShown() {
        if !hasShownFirstRunWelcome {
            hasShownFirstRunWelcome = true
        }
    }

    func dismissFirstRunWelcome() {
        markFirstRunWelcomeShown()
        notchController.suppressHoverUntilPointerLeaves()
        isNotchHovered = false
        isNotchPinnedOpen = false
        showingNotchSetup = false
        pendingPromoteSessionId = nil
        syncNotchVisualState()
    }

    func applyDisplayMode() {
        let activeSnap = displayedSnapshot
        switch displayMode {
        case .notch:
            floatingController.setVisible(false, model: self)
            notchController.setHideInFullScreen(hideInFullScreen)
            let state = computeNotchVisualState()
            notchVisualState = state
            let activeCount = nonCollapsedSessionCount(in: activeSnap)
            notchController.setVisible(
                true,
                model: self,
                visualState: state,
                sessionCount: activeCount,
                hasOverflow: activeCount > 4,
                hasAgentTeamRow: showsAgentTeamRow,
                hasWorktreeConfirmStrip: showsWorktreeConfirmStrip
            )
        case .cornerIsland:
            isNotchHovered = false
            isNotchPinnedOpen = false
            showingNotchSetup = false
            notchController.setVisible(false, model: self, visualState: .collapsed, sessionCount: 0, hasOverflow: false)
            floatingController.setVisible(true, model: self)
        case .menuBarOnly:
            isNotchHovered = false
            isNotchPinnedOpen = false
            showingNotchSetup = false
            notchController.setVisible(false, model: self, visualState: .collapsed, sessionCount: 0, hasOverflow: false)
            floatingController.setVisible(false, model: self)
        }
    }

    func toggleNotchPinned() {
        isNotchPinnedOpen.toggle()
        if !isNotchPinnedOpen {
            showingNotchSetup = false
            pendingPromoteSessionId = nil
        }
        syncNotchVisualState()
    }

    func dismissNotchPeek() {
        if shouldShowFirstRunWelcome {
            markFirstRunWelcomeShown()
        }
        notchController.suppressHoverUntilPointerLeaves()
        dismissedEscalationSignature = notchStateController.escalationSignature(for: displayedSnapshot)
        isNotchHovered = false
        isNotchPinnedOpen = false
        showingNotchSetup = false
        pendingPromoteSessionId = nil
        syncNotchVisualState()
    }

    func syncNotchVisualState() {
        let activeSnap = displayedSnapshot
        let activeSignature = notchStateController.escalationSignature(for: activeSnap)
        if activeSignature == nil {
            dismissedEscalationSignature = nil
        }
        let nextState = computeNotchVisualState()
        if notchVisualState != nextState {
            notchVisualState = nextState
        }
        if displayMode == .notch {
            let activeCount = nonCollapsedSessionCount(in: activeSnap)
            notchController.updateLayout(
                visualState: nextState,
                sessionCount: activeCount,
                hasOverflow: activeCount > 4,
                hasAgentTeamRow: showsAgentTeamRow,
                hasWorktreeConfirmStrip: showsWorktreeConfirmStrip
            )
        }
    }

    private func nonCollapsedSessionCount(in snap: ShelfSnapshot) -> Int {
        snap.sessions.filter { !$0.isCollapsed }.count
    }

    private func computeNotchVisualState() -> NotchVisualState {
        notchStateController.targetState(
            snapshot: displayedSnapshot,
            isHovered: isNotchHovered,
            isPinnedOpen: isNotchPinnedOpen,
            dismissedEscalationSignature: dismissedEscalationSignature,
            showWelcomePeek: shouldShowFirstRunWelcome
        )
    }

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshNow()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refreshConnections() {
        connectionReports = SessionCandidate.Agent.allCases.map { configManager.inspect($0) }
    }

    func connectDetectedAgents(chainCodex: Bool = false) {
        markFirstRunWelcomeShown()
        let detected = configManager.detectedAgents()
        guard !detected.isEmpty else {
            refreshConnections()
            lastStatusBanner = "No supported agents detected yet. Install Claude Code, Codex CLI, or Antigravity first."
            return
        }
        var errors: [String] = []
        for agent in detected {
            do {
                _ = try configManager.connect(agent, chainExistingNotify: chainCodex)
            } catch {
                errors.append("\(agent.displayName): \(error.localizedDescription)")
            }
        }
        refreshConnections()
        if errors.isEmpty {
            lastStatusBanner = "Connected \(detected.map(\.displayName).joined(separator: ", "))."
        } else {
            lastStatusBanner = errors.joined(separator: " ")
        }
    }

    func chainExistingCodexNotify() {
        markFirstRunWelcomeShown()
        do {
            let report = try configManager.connect(.codex, chainExistingNotify: true)
            refreshConnections()
            lastStatusBanner = report.detail
        } catch {
            lastStatusBanner = error.localizedDescription
        }
    }

    func setVerifyBeforeStop(_ enabled: Bool) {
        var updated: [String] = []
        var errors: [String] = []
        for agent in [SessionCandidate.Agent.claudeCode, .antigravity] {
            let report = configManager.inspect(agent)
            guard report.status == .connected || report.detectedOnSystem else { continue }
            do {
                _ = try configManager.connect(agent, verifyBeforeStop: enabled)
                updated.append(agent.displayName)
            } catch {
                errors.append("\(agent.displayName): \(error.localizedDescription)")
            }
        }
        refreshConnections()
        if !errors.isEmpty {
            lastStatusBanner = errors.joined(separator: " ")
        } else if !updated.isEmpty {
            lastStatusBanner = enabled
                ? "Verify-before-stop enabled for \(updated.joined(separator: ", "))."
                : "Verify-before-stop disabled for \(updated.joined(separator: ", "))."
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            lastStatusBanner = launchAtLogin ? "Pixel Perch will start automatically at login." : "Launch at login disabled."
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            lastStatusBanner = "Launch at login requires launching PixelPerch.app from /Applications or ~/Applications (\(error.localizedDescription))."
        }
    }

    func copyHandoff(for session: SessionSnapshot) {
        let installedAgents = connectionReports
            .filter { $0.detectedOnSystem || $0.status == .connected }
            .map(\.agent)
        let brief = HandoffBuilder().build(
            from: session,
            availableAgents: installedAgents.isEmpty ? nil : installedAgents
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(brief.markdownBrief, forType: .string)
        lastStatusBanner = "Copied privacy-safe handoff brief for \(session.projectName) (to \(brief.targetProvider.displayName))."
    }

    func beginEditingLabel(for session: SessionSnapshot) {
        editingLabelSessionId = session.id
        labelDraft = session.customLabel ?? ""
    }

    func commitLabel(for session: SessionSnapshot) {
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalValue: String? = trimmed.isEmpty ? nil : String(trimmed.prefix(60))
        editingLabelSessionId = nil
        labelDraft = ""
        setQuickLabel(for: session, label: finalValue)
    }

    func setQuickLabel(for session: SessionSnapshot, label: String?) {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = label.map { "Demo label preview: \"\($0)\"." } ?? "Demo label cleared."
            return
        }
        let finalValue: String? = label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? String(label!.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            : nil
        journal.recordSessionLabel(sessionId: session.id, label: finalValue)
        lastStatusBanner = finalValue.map { "Pinned label \"\($0)\" on \(session.projectName)." } ?? "Cleared label on \(session.projectName)."
        Task {
            await store.setCustomLabel(sessionId: session.id, label: finalValue)
            await refreshNow()
        }
    }

    func togglePin(for session: SessionSnapshot) {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = session.lifecycle.pinned ? "Demo preview: unpinned \(session.projectName)." : "Demo preview: pinned \(session.projectName)."
            return
        }
        var next = session.lifecycle
        if next.pinned {
            next.pinned = false
        } else {
            next.pinned = true
            next.snoozedUntil = nil
            next.settledAt = nil
        }
        next.updatedAt = Date()
        persistLifecycle(
            next,
            for: session,
            message: next.pinned ? "Pinned \(session.projectName)." : "Unpinned \(session.projectName)."
        )
    }

    func snooze(session: SessionSnapshot, seconds: TimeInterval, label: String) {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = "Demo preview: snoozed \(session.projectName) for \(label)."
            return
        }
        let now = Date()
        var next = session.lifecycle
        next.pinned = false
        next.settledAt = nil
        next.snoozedUntil = now.addingTimeInterval(max(60, seconds))
        next.updatedAt = now
        persistLifecycle(next, for: session, message: "Snoozed \(session.projectName) for \(label).")
    }

    func toggleSettle(for session: SessionSnapshot) {
        let shouldWake = session.isCollapsed || session.lifecycle.isSettled
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = shouldWake ? "Demo preview: woke \(session.projectName)." : "Demo preview: settled \(session.projectName)."
            return
        }
        let now = Date()
        var next = session.lifecycle
        if shouldWake {
            next.settledAt = nil
            next.snoozedUntil = nil
        } else {
            next.pinned = false
            next.snoozedUntil = nil
            next.settledAt = now
        }
        next.updatedAt = now
        let message: String
        if shouldWake {
            message = "Resurfaced \(session.projectName)."
        } else if session.needsAttention {
            message = "Settled \(session.projectName) (stays visible until alerts clear)."
        } else {
            message = "Settled \(session.projectName)."
        }
        persistLifecycle(next, for: session, message: message)
    }

    func toggleAutoSettleExempt(for session: SessionSnapshot) {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = "Demo preview: toggled auto-settle exemption for \(session.projectName)."
            return
        }
        var next = session.lifecycle
        next.autoSettleExempt.toggle()
        next.updatedAt = Date()
        let message = next.autoSettleExempt
            ? "\(session.projectName) is exempt from auto-settle."
            : "\(session.projectName) can auto-settle when idle."
        persistLifecycle(next, for: session, message: message)
    }

    private func persistLifecycle(_ next: SessionLifecycleState, for session: SessionSnapshot, message: String) {
        journal.recordSessionLifecycle(sessionId: session.id, state: next)
        lastStatusBanner = message
        Task {
            await store.setLifecycle(sessionId: session.id, state: next)
            await refreshNow()
        }
    }

    func beginQuickJumpHold() {
        let order = displayedSnapshot.listOrder
            .filter { !$0.isCollapsed }
            .map(\.id)
        slotIndex.beginHold(order: order)
    }

    func endQuickJumpHold() {
        slotIndex.endHold(refreshWith: nil)
        quickJumpQuery = ""
    }

    func filteredSessions(from snap: ShelfSnapshot) -> [SessionSnapshot] {
        let activeRows = snap.listOrder.filter { !$0.isCollapsed }
        let ticketMap = SessionQuickJumpFilter.ticketIdsBySessionId(
            sessions: activeRows,
            badges: agentTeamBadges
        )
        return SessionQuickJumpFilter.filter(
            activeRows,
            query: quickJumpQuery,
            ticketIdsBySessionId: ticketMap
        )
    }

    @discardableResult
    func jumpToSlot(_ slot: Int, onConfirmedFocus: (@MainActor () -> Void)? = nil) -> Bool {
        guard let sessionId = slotIndex.sessionId(forSlot: slot),
              let session = displayedSnapshot.listOrder.first(where: { $0.id == sessionId })
        else { return false }
        selectedSessionId = session.id
        focus(session: session, onConfirmedFocus: onConfirmedFocus)
        return true
    }

    func changedFilesPreview(for session: SessionSnapshot) -> String? {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            switch session.id {
            case "demo-pip": return "2 changed: ApplePaySheet.swift, CheckoutTests.swift"
            case "demo-moss": return "1 changed: 20261214_webhook_retry.sql"
            case "demo-sunny": return "3 changed: Tokens.swift, NotchTheme.swift, Specs.swift"
            default: return nil
            }
        }
        guard let cwd = session.workingDirectory, !cwd.isEmpty else { return nil }
        return changedFilesByDirectory[cwd]
    }

    func copyWorktreeRecommendation(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        lastStatusBanner = "Copied worktree command to clipboard."
    }

    func inspectWorktreeForCollision(session: SessionSnapshot) {
        if previewDemoCrew {
            lastStatusBanner = "Demo mode — worktree actions are disabled."
            return
        }
        guard !isWorktreeBusy else { return }
        guard let checkoutRoot = session.collisionWarning?.checkoutRoot
            ?? session.gitCheckoutRoot
            ?? session.workingDirectory,
            !checkoutRoot.isEmpty else {
            lastStatusBanner = "No Git checkout path available for worktree inspection."
            return
        }
        isWorktreeBusy = true
        isPromotingWorktree = false
        worktreeInspectionByRoot.removeValue(forKey: checkoutRoot)
        pendingPromoteSessionId = session.id
        let manager = worktreeManager
        let sessionId = session.id
        Task.detached(priority: .userInitiated) { [weak self, manager] in
            let inspection = manager.inspect(
                path: checkoutRoot,
                explicitBranch: nil,
                explicitDestinationPath: nil
            )
            await self?.applyWorktreeInspection(inspection, for: checkoutRoot, sessionId: sessionId)
        }
    }

    private func applyWorktreeInspection(
        _ inspection: WorktreeInspection,
        for checkoutRoot: String,
        sessionId: String
    ) {
        isWorktreeBusy = false
        // Guard against cancel/dismiss race while inspection was in flight.
        guard pendingPromoteSessionId == sessionId else { return }
        worktreeInspectionByRoot[checkoutRoot] = inspection
    }

    func cancelPendingPromote() {
        pendingPromoteSessionId = nil
    }

    func confirmPromoteWorktree(for checkoutRoot: String) {
        if previewDemoCrew {
            lastStatusBanner = "Demo mode — worktree actions are disabled."
            return
        }
        guard !isWorktreeBusy else { return }
        guard let inspection = worktreeInspectionByRoot[checkoutRoot], inspection.canPromote else {
            lastStatusBanner = worktreeInspectionByRoot[checkoutRoot]?.refusalDetail
                ?? "Inspect the checkout first before promoting a worktree."
            return
        }
        isWorktreeBusy = true
        isPromotingWorktree = true
        let manager = worktreeManager
        let proposedBranch = inspection.proposedBranch
        let proposedPath = inspection.proposedPath
        Task.detached(priority: .userInitiated) { [weak self, manager] in
            let result = manager.promote(
                path: checkoutRoot,
                explicitBranch: proposedBranch,
                explicitDestinationPath: proposedPath
            )
            await self?.applyWorktreePromotion(result, for: checkoutRoot)
        }
    }

    private func applyWorktreePromotion(_ result: WorktreeOperationResult, for checkoutRoot: String) {
        isWorktreeBusy = false
        isPromotingWorktree = false
        if let updatedInspection = result.inspection {
            worktreeInspectionByRoot[checkoutRoot] = updatedInspection
        }
        if result.succeeded, let createdPath = result.createdPath, let createdBranch = result.createdBranch {
            pendingPromoteSessionId = nil
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(createdPath, forType: .string)
            lastStatusBanner = "Created worktree at \(createdPath) (\(createdBranch)) — path copied."
        } else {
            lastStatusBanner = result.message
        }
    }

    private func refreshUsageQuotaOffMainActor() {
        let localJournal = journal
        Task.detached(priority: .utility) { [weak self, localJournal] in
            let events = localJournal.loadEvents()
            let report = UsageQuotaAnalyzer.analyze(
                events: events,
                now: Date(),
                config: UsageQuotaConfig(enabled: true)
            )
            await self?.applyUsageQuotaReport(report)
        }
    }

    private func applyUsageQuotaReport(_ report: UsageQuotaReport) {
        guard usageReadoutEnabled else {
            usageQuotaReport = UsageQuotaAnalyzer.disabledReport()
            return
        }
        usageQuotaReport = report
    }

    func refreshNow() async {
        _ = await journal.replay(into: store)
        let scanner = self.discovery
        let discovered: [SessionCandidate]? = await Task.detached(priority: .utility) {
            try? scanner.scan()
        }.value
        if let discovered {
            await store.reconcile(discovered: discovered)
        }
        for (sessionId, revision) in journal.loadFocusCursors() {
            await store.markFocused(sessionId: sessionId, displayedRevision: revision)
        }
        for (sessionId, label) in journal.loadSessionLabels() {
            await store.setCustomLabel(sessionId: sessionId, label: label)
        }
        let diskLifecycles = journal.loadSessionLifecycles()
        for (sessionId, state) in diskLifecycles {
            await store.setLifecycle(sessionId: sessionId, state: state)
        }
        let next = await store.snapshot()
        // Persist woke-up lifecycle transitions idempotently (never writes auto-settle).
        for session in next.sessions {
            if let diskState = diskLifecycles[session.id], session.lifecycle != diskState {
                journal.recordSessionLifecycle(sessionId: session.id, state: session.lifecycle)
            } else if let diskState = diskLifecycles[session.launchId], session.lifecycle != diskState {
                journal.recordSessionLifecycle(sessionId: session.launchId, state: session.lifecycle)
            }
        }
        if !next.sessions.isEmpty && previewDemoCrew {
            previewDemoCrew = false
        }
        if !next.sessions.isEmpty && !hasShownFirstRunWelcome {
            hasShownFirstRunWelcome = true
        }
        let activeSnap = previewDemoCrew ? Self.makeDemoSnapshot() : next
        let activeOrder = activeSnap.listOrder
        let visibleOrder = activeOrder.filter { !$0.isCollapsed }
        if slotIndex.isFrozen {
            slotIndex.sync(order: activeSnap.sessions.map(\.id))
        }
        // Keep the user's currently selected row stable across live event bursts!
        if let current = selectedSessionId, !activeOrder.contains(where: { $0.id == current }) {
            selectedSessionId = visibleOrder.first?.id ?? activeOrder.first?.id
        } else if selectedSessionId == nil {
            selectedSessionId = visibleOrder.first?.id ?? activeOrder.first?.id
        }
        snapshot = next
        jumpBackTarget = jumpBackTracker.peek()
        syncNotchVisualState()
        evaluateEscalationNotifications(for: next)

        pollCounter += 1
        if pollCounter == 1 || pollCounter % 3 == 0 {
            let uniqueDirs = Array(Set(next.sessions.compactMap(\.workingDirectory).filter { !$0.isEmpty }))
            let events = journal.loadEvents()
            let now = Date()
            let since24h = now.addingTimeInterval(-86400)
            todayInsights = WorkflowInsightsAnalyzer.analyze(events: events, since: since24h, windowDays: 1)
            if usageReadoutEnabled {
                usageQuotaReport = UsageQuotaAnalyzer.analyze(
                    events: events,
                    now: now,
                    config: UsageQuotaConfig(enabled: true)
                )
            } else if usageQuotaReport.isEnabled {
                usageQuotaReport = UsageQuotaAnalyzer.disabledReport(now: now)
            }
            refreshChangedFiles(for: uniqueDirs)
            refreshAgentTeamBoards(sessions: next.listOrder)
        }
    }

    /// Low-cadence (every 3rd poll), read-only agent-team board aggregation off the main actor.
    private func refreshAgentTeamBoards(sessions: [SessionSnapshot]) {
        if previewDemoCrew {
            let previouslyShowing = showsAgentTeamRow
            if !agentTeamBadges.isEmpty { agentTeamBadges = [] }
            if agentTeamDroppedRootCount != 0 { agentTeamDroppedRootCount = 0 }
            if showsAgentTeamRow != previouslyShowing {
                syncNotchVisualState()
            }
            return
        }
        guard !boardRefreshInFlight else { return }
        let dirs = sessions.compactMap { $0.gitCheckoutRoot ?? $0.workingDirectory }.filter { !$0.isEmpty }
        boardRefreshInFlight = true
        let aggregator = boardAggregator
        Task.detached(priority: .utility) { [weak self, aggregator] in
            let result = await aggregator.refresh(directories: dirs)
            await self?.applyAgentTeam(result)
        }
    }

    private func applyAgentTeam(_ result: AgentTeamAggregate) {
        boardRefreshInFlight = false
        if previewDemoCrew {
            let previouslyShowing = showsAgentTeamRow
            if !agentTeamBadges.isEmpty { agentTeamBadges = [] }
            if agentTeamDroppedRootCount != 0 { agentTeamDroppedRootCount = 0 }
            if showsAgentTeamRow != previouslyShowing {
                syncNotchVisualState()
            }
            return
        }
        let previouslyShowing = showsAgentTeamRow
        if agentTeamBadges != result.badges {
            agentTeamBadges = result.badges
        }
        if agentTeamDroppedRootCount != result.droppedRootCount {
            agentTeamDroppedRootCount = result.droppedRootCount
        }
        if showsAgentTeamRow != previouslyShowing {
            syncNotchVisualState()
        }
        // Always advance the tracker so enabling notifications later never fires a backlog.
        let alerts = agentTeamAlerts.update(with: result.badges)
        guard notifyOnEscalations else { return }
        for alert in alerts {
            let title: String
            let body: String
            switch alert.kind {
            case .escalation:
                title = "\(alert.project): agent team escalation"
                body = "\(alert.ticketId) hit the review/QA cycle limit."
            case .approval:
                title = "\(alert.project): approval needed"
                body = "\(alert.ticketId) is paused for human approval."
            }
            deliverEscalationNotification(id: alert.key, title: title, body: body)
        }
    }

    private func refreshChangedFiles(for directories: [String]) {
        guard !directories.isEmpty else {
            changedFilesByDirectory = [:]
            return
        }
        Task.detached(priority: .utility) {
            let inspector = SystemGitInspector()
            var updated: [String: String] = [:]
            for dir in directories.prefix(12) {
                if let summary = inspector.shortChangedFilesSummary(directory: dir) {
                    updated[dir] = summary
                }
            }
            let result = updated
            await MainActor.run { [weak self] in
                self?.changedFilesByDirectory = result
            }
        }
    }

    private func requestNotificationPermissionIfBundled() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func evaluateEscalationNotifications(for snap: ShelfSnapshot) {
        var activeKeys = Set<String>()
        for session in snap.sessions {
            let signature: String?
            let title: String
            let body: String
            if let req = session.pendingRequests.first {
                signature = "approval:\(req.id)"
                title = "\(session.projectName) needs approval"
                body = "\(session.provider.displayName) is waiting: \(req.label)"
            } else if let loop = session.loopAlert {
                signature = "loop:\(loop.summary)"
                title = "\(session.projectName) hit a thrash loop"
                body = "\(session.provider.displayName): \(loop.summary)"
            } else if let collision = session.collisionWarning {
                signature = "collision:\(collision.checkoutRoot)"
                title = "Checkout collision in \(session.projectName)"
                body = "Shared tree with \(collision.conflictingCharacters.joined(separator: ", "))."
            } else {
                signature = nil
                title = ""
                body = ""
            }

            if let signature {
                let key = "\(session.id):\(signature)"
                activeKeys.insert(key)
                if notifyOnEscalations && !notifiedEscalationKeys.contains(key) {
                    notifiedEscalationKeys.insert(key)
                    deliverEscalationNotification(id: key, title: title, body: body)
                }
            }
        }
        // Clear resolved alerts so future distinct escalations notify again cleanly.
        notifiedEscalationKeys = notifiedEscalationKeys.intersection(activeKeys)
    }

    private func deliverEscalationNotification(id: String, title: String, body: String) {
        if Bundle.main.bundleIdentifier != nil {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        } else {
            NSSound(named: NSSound.Name("Pop"))?.play()
        }
    }

    func moveSelection(delta: Int, in suppliedRows: [SessionSnapshot]? = nil) {
        let rows = suppliedRows ?? displayedSnapshot.listOrder.filter { !$0.isCollapsed }
        guard !rows.isEmpty else { return }
        guard let currentId = selectedSessionId,
              let idx = rows.firstIndex(where: { $0.id == currentId })
        else {
            selectedSessionId = rows.first?.id
            return
        }
        let nextIdx = max(0, min(rows.count - 1, idx + delta))
        selectedSessionId = rows[nextIdx].id
    }

    @discardableResult
    func focusSelected(in suppliedRows: [SessionSnapshot]? = nil, onConfirmedFocus: (@MainActor () -> Void)? = nil) -> Bool {
        let rows = suppliedRows ?? displayedSnapshot.listOrder.filter { !$0.isCollapsed }
        guard !rows.isEmpty else { return false }
        let target: SessionSnapshot
        if let id = selectedSessionId,
           let match = rows.first(where: { $0.id == id }) {
            target = match
        } else {
            target = rows[0]
            selectedSessionId = target.id
        }
        focus(session: target, onConfirmedFocus: onConfirmedFocus)
        return true
    }

    func focusNextAttention() {
        let candidates = displayedSnapshot.listOrder.filter {
            !$0.isCollapsed && ($0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates))
        }
        guard !candidates.isEmpty else {
            lastStatusBanner = "All sessions are quiet and healthy."
            return
        }
        let focusable = candidates.filter(\.focusAvailable)
        let pool = focusable.isEmpty ? candidates : focusable
        let next: SessionSnapshot
        if let lastId = lastAttentionFocusedSessionId,
           let idx = pool.firstIndex(where: { $0.id == lastId }),
           pool.count > 1 {
            next = pool[(idx + 1) % pool.count]
        } else {
            next = pool[0]
        }
        lastAttentionFocusedSessionId = next.id
        selectedSessionId = next.id
        focus(session: next)
    }

    func focus(session: SessionSnapshot, onConfirmedFocus: (@MainActor () -> Void)? = nil) {
        if previewDemoCrew && session.id.hasPrefix("demo-") {
            lastStatusBanner = "Demo preview: start Claude Code, Codex CLI, or Antigravity to focus live windows."
            return
        }

        let liveFrontmost = NSWorkspace.shared.frontmostApplication
        let ownBundleId = Bundle.main.bundleIdentifier?.lowercased()
        let liveBundleId = liveFrontmost?.bundleIdentifier?.lowercased()
        let isLiveFrontmostSelf = (liveBundleId == JumpBackTracker.pixelPerchBundleIdentifier)
            || (ownBundleId != nil && liveBundleId == ownBundleId)

        let preFocusRecord: JumpBackRecord? = {
            if !isLiveFrontmostSelf,
               let app = liveFrontmost,
               let bundleId = app.bundleIdentifier,
               !bundleId.isEmpty {
                return JumpBackRecord(
                    bundleIdentifier: bundleId,
                    processIdentifier: app.processIdentifier,
                    localizedName: app.localizedName ?? bundleId,
                    recordedAt: Date()
                )
            }
            return lastNonSelfFrontmostApp
        }()
        let preFocusPID = preFocusRecord?.processIdentifier

        let displayedRevision = session.revision
        let target = FocusTarget(
            agent: session.provider,
            process: session.process,
            terminal: session.terminal,
            terminalApp: session.terminalApp ?? .unknown,
            workingDirectory: session.workingDirectory,
            conversationId: session.sessionId
        )
        let coordinator = self.focusCoordinator

        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                coordinator.focus(target: target)
            }.value
            guard let self else { return }

            switch outcome {
            case let .focused(destination):
                let postFocusApp = NSWorkspace.shared.frontmostApplication
                let agentBundleId: String?
                let agentPID: Int32?
                if let postFocusApp,
                   postFocusApp.processIdentifier != preFocusPID,
                   let postBundle = postFocusApp.bundleIdentifier,
                   postBundle.lowercased() != JumpBackTracker.pixelPerchBundleIdentifier,
                   postBundle.lowercased() != ownBundleId {
                    agentBundleId = postBundle
                    agentPID = postFocusApp.processIdentifier
                } else {
                    agentBundleId = Self.knownBundleIdentifier(for: session.terminalApp)
                    agentPID = nil
                }

                if let preFocusRecord {
                    let isAlreadySameApp = (agentBundleId != nil &&
                        preFocusRecord.bundleIdentifier.lowercased() == agentBundleId?.lowercased())
                    if !isAlreadySameApp {
                        self.jumpBackTracker.record(app: preFocusRecord)
                    }
                }
                self.jumpBackTracker.noteAgentFocus(bundleIdentifier: agentBundleId, processIdentifier: agentPID)
                self.jumpBackTarget = self.jumpBackTracker.peek()

                // For tmux or async AppleScript activations, capture the newly frontmost terminal
                // shortly after focus so rapid back-to-back ⌃⌥Space hops keep the original user app.
                if agentBundleId == nil {
                    let recordedTarget = self.jumpBackTracker.peek()
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(180))
                        guard let self,
                              let app = NSWorkspace.shared.frontmostApplication,
                              let bundle = app.bundleIdentifier,
                              !bundle.isEmpty else { return }
                        let lower = bundle.lowercased()
                        guard lower != JumpBackTracker.pixelPerchBundleIdentifier,
                              lower != ownBundleId,
                              lower != recordedTarget?.bundleIdentifier.lowercased() else { return }
                        self.jumpBackTracker.noteAgentFocus(bundleIdentifier: bundle, processIdentifier: app.processIdentifier)
                    }
                }

                if self.displayMode == .notch {
                    self.isNotchHovered = false
                    self.isNotchPinnedOpen = false
                    self.showingNotchSetup = false
                    self.syncNotchVisualState()
                }

                self.lastStatusBanner = "Focused \(destination)"
                onConfirmedFocus?()
                self.journal.recordFocusCursor(sessionId: session.id, revision: displayedRevision)
                await self.store.markFocused(sessionId: session.id, displayedRevision: displayedRevision)
                await self.refreshNow()
            case let .unavailable(reason):
                self.lastStatusBanner = reason
            case let .ambiguous(reason):
                self.lastStatusBanner = reason
            case let .permissionDenied(guidance):
                self.lastStatusBanner = guidance
            }
        }
    }

    func jumpBack() {
        guard let target = jumpBackTracker.peek() else {
            jumpBackTarget = nil
            lastStatusBanner = "No previous app to jump back to."
            return
        }

        if displayMode == .notch {
            isNotchHovered = false
            isNotchPinnedOpen = false
            showingNotchSetup = false
            syncNotchVisualState()
        }

        // 1. Prefer exact PID match, verifying bundleIdentifier to prevent PID-reuse misactivation.
        let pidCandidate: NSRunningApplication? = {
            guard let app = NSRunningApplication(processIdentifier: target.processIdentifier),
                  !app.isTerminated,
                  app.bundleIdentifier?.lowercased() == target.bundleIdentifier.lowercased() else {
                return nil
            }
            return app
        }()

        // 2. Fallback to any live instance matching the recorded bundleIdentifier.
        let candidate = pidCandidate ?? NSRunningApplication
            .runningApplications(withBundleIdentifier: target.bundleIdentifier)
            .first(where: { !$0.isTerminated })

        guard let runningApp = candidate else {
            _ = jumpBackTracker.pop()
            jumpBackTarget = nil
            lastStatusBanner = "\(target.localizedName) is no longer running."
            return
        }

        if runningApp.activate(options: []) {
            _ = jumpBackTracker.pop()
            jumpBackTarget = nil
            lastStatusBanner = "Returned to \(target.localizedName)."
            return
        }

        // 3. macOS 14/15 cooperative activation fallback when Pixel Perch is a non-activating LSUIElement app:
        //    opening the already-running bundle URL reliably brings the existing instance forward.
        if let bundleURL = runningApp.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config, completionHandler: nil)
            _ = jumpBackTracker.pop()
            jumpBackTarget = nil
            lastStatusBanner = "Returned to \(target.localizedName)."
            return
        }

        lastStatusBanner = "Could not activate \(target.localizedName)."
    }

    private static func makeDemoSnapshot() -> ShelfSnapshot {
        let now = Date()
        let moss = SessionSnapshot(
            id: "demo-moss",
            characterSlot: 1,
            characterId: "moss",
            provider: .antigravity,
            sessionId: "demo-moss",
            launchId: "demo-launch-moss",
            projectName: "api-service",
            workingDirectory: nil,
            gitBranch: "fix/webhook-retry",
            gitCheckoutRoot: nil,
            terminal: nil,
            terminalApp: .antigravityIDE,
            process: nil,
            connectionState: .connected,
            state: .awaitingApproval,
            animationState: .alert,
            activityLabel: "Awaiting approval",
            digestSummary: "Waiting to run database migration (demo preview)",
            pendingRequests: [
                PendingRequest(id: "demo-req-1", label: "Run migration", createdAt: now.addingTimeInterval(-125))
            ],
            activeSubagentCount: 0,
            milestones: [],
            revision: 3,
            lastSeenRevision: 1,
            focusAvailable: true,
            customLabel: "Webhook idempotency",
            stateEnteredAt: now.addingTimeInterval(-125),
            lastUpdatedAt: now
        )
        let pip = SessionSnapshot(
            id: "demo-pip",
            characterSlot: 0,
            characterId: "pip",
            provider: .claudeCode,
            sessionId: "demo-pip",
            launchId: "demo-launch-pip",
            projectName: "checkout-app",
            workingDirectory: nil,
            gitBranch: "feat/apple-pay",
            gitCheckoutRoot: nil,
            terminal: nil,
            terminalApp: .iTerm2,
            process: nil,
            connectionState: .connected,
            state: .working,
            animationState: .typing,
            activityLabel: "Editing 2 files",
            digestSummary: "Editing Apple Pay checkout flow and unit tests",
            pendingRequests: [],
            activeSubagentCount: 1,
            milestones: [],
            revision: 2,
            lastSeenRevision: 2,
            focusAvailable: true,
            customLabel: "Apple Pay",
            stateEnteredAt: now.addingTimeInterval(-240),
            lastUpdatedAt: now
        )
        let sunny = SessionSnapshot(
            id: "demo-sunny",
            characterSlot: 3,
            characterId: "sunny",
            provider: .codex,
            sessionId: "demo-sunny",
            launchId: "demo-launch-sunny",
            projectName: "design-system",
            workingDirectory: nil,
            gitBranch: "tokens-v2",
            gitCheckoutRoot: nil,
            terminal: nil,
            terminalApp: .wezterm,
            process: nil,
            connectionState: .connected,
            state: .readyForReview,
            animationState: .celebrate,
            activityLabel: "Tests passed",
            digestSummary: "All 14 design token specs passed — ready to review",
            pendingRequests: [],
            activeSubagentCount: 0,
            milestones: [],
            revision: 4,
            lastSeenRevision: 3,
            focusAvailable: true,
            stateEnteredAt: now.addingTimeInterval(-50),
            lastUpdatedAt: now
        )
        return ShelfSnapshot(
            generatedAt: now,
            sessions: [pip, moss, sunny],
            listOrder: [moss, sunny, pip],
            pendingApprovalCount: 1,
            unreadCount: 2
        )
    }

    private static func knownBundleIdentifier(for terminalApp: SessionCandidate.TerminalApp?) -> String? {
        switch terminalApp {
        case .appleTerminal: return "com.apple.Terminal"
        case .iTerm2: return "com.googlecode.iterm2"
        case .vscode: return "com.microsoft.VSCode"
        case .cursor: return "com.todesktop.230313mzl4w4u92"
        case .windsurf: return "com.exafunction.windsurf"
        case .kitty: return "net.kovidgoyal.kitty"
        case .wezterm: return "com.github.wez.wezterm"
        case .antigravityIDE: return "com.google.antigravity"
        case .zed: return "dev.zed.Zed"
        case .ghostty: return "com.mitchellh.ghostty"
        case .warp: return "dev.warp.Warp-Stable"
        case .alacritty: return "org.alacritty"
        case .tmux, .screen, .unknown, .none: return nil
        }
    }
}

private func sessionStateBadgeText(for session: SessionSnapshot) -> String {
    if session.loopAlert != nil { return "Loop" }
    if session.collisionWarning != nil { return "Collision" }
    switch session.state {
    case .awaitingApproval: return "Needs you"
    case .working: return "Working"
    case .readyForReview: return session.hasUnverifiedEdits ? "Unverified" : "Review"
    case .idle: return "Idle"
    case .stale: return "Stale"
    }
}

private func sessionBadgeColor(for session: SessionSnapshot) -> Color {
    if session.loopAlert != nil || session.collisionWarning != nil {
        return Color(red: 0.90, green: 0.34, blue: 0.30)
    }
    switch session.state {
    case .awaitingApproval: return Color(red: 0.90, green: 0.34, blue: 0.30)
    case .working: return Color(red: 0.85, green: 0.45, blue: 0.16)
    case .readyForReview: return session.hasUnverifiedEdits ? Color.orange : Color(red: 0.18, green: 0.56, blue: 0.40)
    case .idle, .stale: return Color(red: 0.50, green: 0.38, blue: 0.72)
    }
}

private func sessionAlertLabel(for session: SessionSnapshot) -> String {
    if !session.pendingRequests.isEmpty { return "Needs you" }
    if let loop = session.loopAlert { return "Loop \(loop.count)x" }
    if session.collisionWarning != nil { return "Collision" }
    return "Needs you"
}

/// Dynamic Notch Perch view anchored flush to the top edge of the display.
/// Transitions cleanly across `.collapsed` (camera-notch flank sprites),
/// `.peeking` (compact escalation drop-down), and `.expanded` (obsidian grassy-island tray).
struct NotchPerchView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let snap = model.displayedSnapshot
        let state = model.notchVisualState
        let cornerRadius: CGFloat = state == .expanded ? 20 : 14
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: cornerRadius,
            bottomTrailingRadius: cornerRadius,
            topTrailingRadius: 0,
            style: .continuous
        )
        let now = Date()

        VStack(spacing: 0) {
            switch state {
            case .collapsed:
                collapsedTopBar(snap: snap)
            case .peeking:
                collapsedTopBar(snap: snap)
                if let escalation = NotchStateController.primaryEscalation(for: snap) {
                    peekingBanner(for: escalation, now: now)
                } else if model.shouldShowFirstRunWelcome {
                    welcomePeekBanner
                }
            case .expanded:
                expandedHeaderBar(snap: snap)
                expandedTrayBody(snap: snap, now: now)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.black)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                Color.white.opacity(state == .collapsed ? 0.0 : 0.12),
                lineWidth: 1
            )
        )
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.84), value: state)
    }

    private func collapsedTopBar(snap: ShelfSnapshot) -> some View {
        let notchHeight = CGFloat(model.notchMetrics.notchHeight)
        let notchWidth = CGFloat(model.notchMetrics.notchWidth)
        let ordered = snap.listOrder.isEmpty ? snap.sessions : snap.listOrder
        let hasOverflow = ordered.count > 4
        let visibleLimit = hasOverflow ? 3 : 4
        let visible = Array(ordered.prefix(visibleLimit))
        // Split symmetrically across left and right flanks so 2 sessions place 1 left + 1 right
        // and 5+ sessions place 2 left + 1 right + "+N" badge without ever clipping flank widths.
        let leftCount: Int = {
            switch visible.count {
            case 0: return 0
            case 1, 2: return 1
            default: return 2
            }
        }()
        let leftSessions = Array(visible.prefix(leftCount))
        let rightSessions = Array(visible.dropFirst(leftCount))
        let overflowCount = max(0, ordered.count - visible.count)
        let hasAttention = ordered.contains(where: \.needsAttention)

        return HStack(spacing: 0) {
            // Left camera-notch flank
            HStack(spacing: 3) {
                if leftSessions.isEmpty {
                    if model.notchMetrics.hasHardwareNotch {
                        PixelSpriteView(characterId: "fig", animationState: .sleeping, reduceMotion: true, width: 20)
                            .accessibilityLabel("Pixel Perch quiet — no live agent sessions")
                    } else {
                        Circle()
                            .fill(Color.white.opacity(0.28))
                            .frame(width: 5, height: 5)
                    }
                } else {
                    ForEach(leftSessions, id: \.id) { session in
                        collapsedMiniSprite(for: session)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 6)

            // Center hardware notch clearance (kept blank behind physical camera)
            Group {
                if model.notchMetrics.hasHardwareNotch {
                    Color.clear
                } else if visible.isEmpty {
                    HStack(spacing: 5) {
                        PixelSpriteView(characterId: "fig", animationState: .sleeping, reduceMotion: true, width: 20)
                        Text("Pixel Perch")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.68))
                    }
                } else {
                    Text(hasAttention ? "Needs you" : "\(ordered.count) live")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(hasAttention ? Color(red: 1.0, green: 0.48, blue: 0.45) : Color.white.opacity(0.65))
                }
            }
            .frame(width: notchWidth, height: notchHeight)

            // Right camera-notch flank
            HStack(spacing: 3) {
                ForEach(rightSessions, id: \.id) { session in
                    collapsedMiniSprite(for: session)
                }
                if overflowCount > 0 {
                    Text("+\(overflowCount)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(hasAttention ? Color(red: 0.90, green: 0.34, blue: 0.30).opacity(0.65) : Color.white.opacity(0.18))
                        .clipShape(Capsule())
                } else if rightSessions.isEmpty {
                    Circle()
                        .fill(hasAttention ? Color(red: 0.96, green: 0.36, blue: 0.34) : Color(red: 0.28, green: 0.78, blue: 0.56).opacity(visible.isEmpty ? 0.65 : 1.0))
                        .frame(width: 6, height: 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
        }
        .frame(height: notchHeight)
        .contentShape(Rectangle())
        .onTapGesture {
            model.toggleNotchPinned()
        }
    }

    private func collapsedMiniSprite(for session: SessionSnapshot) -> some View {
        ZStack(alignment: .bottomTrailing) {
            PixelSpriteView(
                characterId: session.characterId,
                animationState: session.animationState,
                reduceMotion: true,
                width: 20
            )
            if session.needsAttention || session.state == .working {
                Circle()
                    .fill(sessionBadgeColor(for: session))
                    .frame(width: 5, height: 5)
                    .overlay(Circle().stroke(Color.black, lineWidth: 1))
            }
        }
        .accessibilityLabel(session.accessibleStatusLabel)
    }

    private var welcomePeekBanner: some View {
        HStack(spacing: 6) {
            PixelSpriteView(characterId: "pip", animationState: .celebrate, reduceMotion: reduceMotion, width: 24)
            Text("Pixel Perch ready")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Spacer(minLength: 2)
            notchActionPill(title: "Connect", tint: Color.accentColor.opacity(0.85)) {
                model.isNotchPinnedOpen = true
                model.showingNotchSetup = true
                model.connectDetectedAgents()
                model.syncNotchVisualState()
            }
            .help("Connect detected local coding agents")

            notchActionPill(title: "Demo", tint: Color.white.opacity(0.16)) {
                model.previewDemoCrew = true
                model.isNotchPinnedOpen = true
                model.syncNotchVisualState()
            }
            .help("Preview Pip, Moss & Sunny with zero side effects")

            Button {
                model.dismissFirstRunWelcome()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss welcome banner")
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    private func peekingBanner(for escalation: SessionSnapshot, now: Date) -> some View {
        let crew = ClassicCrewSprites.CharacterID.from(characterId: escalation.characterId)
        return HStack(spacing: 8) {
            Button {
                model.focus(session: escalation)
            } label: {
                HStack(spacing: 7) {
                    PixelSpriteView(
                        characterId: escalation.characterId,
                        animationState: escalation.animationState,
                        reduceMotion: reduceMotion,
                        width: 24
                    )
                    Text("\(crew.displayName) · \(escalation.projectName) · \(sessionAlertLabel(for: escalation)) · \(escalation.elapsedDurationString(at: now))")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(sessionBadgeColor(for: escalation).opacity(0.24))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .help("Click to focus \(escalation.projectName)")

            Button {
                model.dismissNotchPeek()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.10))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss alert peek until a new escalation arrives")
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
    }

    private func expandedHeaderBar(snap: ShelfSnapshot) -> some View {
        let notchHeight = CGFloat(model.notchMetrics.notchHeight)
        let notchWidth = CGFloat(model.notchMetrics.notchWidth)
        let attentionCount = snap.sessions.filter(\.needsAttention).count

        return HStack(spacing: 0) {
            HStack(spacing: 5) {
                Circle()
                    .fill(attentionCount > 0 ? Color(red: 0.96, green: 0.36, blue: 0.34) : Color(red: 0.28, green: 0.78, blue: 0.56))
                    .frame(width: 6, height: 6)
                if model.previewDemoCrew {
                    Text("Demo")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.yellow)
                    Button("Exit") {
                        model.previewDemoCrew = false
                    }
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
                } else {
                    Text(attentionCount > 0 ? "\(attentionCount) need you" : "\(snap.sessions.count) live")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(attentionCount > 0 ? Color(red: 1.0, green: 0.56, blue: 0.53) : Color.white.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14)

            Spacer(minLength: 0)
                .frame(width: notchWidth)

            HStack(spacing: 8) {
                Button {
                    model.showingNotchSetup.toggle()
                    if model.showingNotchSetup {
                        model.isNotchPinnedOpen = true
                        model.syncNotchVisualState()
                    }
                } label: {
                    Image(systemName: model.showingNotchSetup ? "gearshape.fill" : "gearshape")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(model.showingNotchSetup ? Color.accentColor : Color.white.opacity(0.68))
                }
                .buttonStyle(.plain)
                .help("Quick Setup, Demo Preview & Quit")

                Button {
                    model.toggleNotchPinned()
                } label: {
                    Image(systemName: model.isNotchPinnedOpen ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(model.isNotchPinnedOpen ? Color.accentColor : Color.white.opacity(0.68))
                }
                .buttonStyle(.plain)
                .help(model.isNotchPinnedOpen ? "Unpin notch tray" : "Pin notch tray open")

                Button {
                    model.dismissNotchPeek()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.62))
                }
                .buttonStyle(.plain)
                .help("Collapse notch tray and dismiss active peek")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 14)
        }
        .frame(height: notchHeight)
    }

    private var agentTeamRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(model.agentTeamBadges.prefix(BoardStatusAggregator.defaultMaxBoards))) { badge in
                AgentTeamBadgeLabel(
                    badge: badge,
                    compact: true,
                    showStatus: model.agentTeamBadges.count <= 2
                )
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Color.white.opacity(0.09))
                    .clipShape(Capsule())
            }
            if model.agentTeamDroppedRootCount > 0 {
                Text("+\(model.agentTeamDroppedRootCount)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .accessibilityLabel("\(model.agentTeamDroppedRootCount) more agent team boards")
            }
            Spacer(minLength: 0)
        }
        .frame(height: 18)
        .padding(.horizontal, 14)
    }

    private func expandedTrayBody(snap: ShelfSnapshot, now: Date) -> some View {
        let allSessions = snap.sessions
        let stageSessions = Array(allSessions.prefix(4))
        let overflowSessions = Array(allSessions.dropFirst(4))
        let highlighted = allSessions.first(where: { $0.id == model.hoveredSessionId })
            ?? allSessions.first(where: { $0.id == model.selectedSessionId })
            ?? NotchStateController.primaryEscalation(for: snap)
            ?? allSessions.first
        let hasAttentionTarget = snap.listOrder.contains {
            $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates)
        }

        return VStack(spacing: 6) {
            // Grassy island + Classic Crew stage
            VStack(spacing: 0) {
                HStack(alignment: .bottom, spacing: 10) {
                    if stageSessions.isEmpty {
                        PixelSpriteView(characterId: "fig", animationState: .sleeping, reduceMotion: reduceMotion, width: 48)
                    } else {
                        ForEach(stageSessions, id: \.id) { session in
                            Button {
                                model.selectedSessionId = session.id
                                model.showingNotchSetup = false
                                model.focus(session: session)
                            } label: {
                                PixelSpriteView(
                                    characterId: session.characterId,
                                    animationState: session.animationState,
                                    reduceMotion: reduceMotion,
                                    width: 50,
                                    isHovered: model.hoveredSessionId == session.id || highlighted?.id == session.id
                                )
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering {
                                    model.hoveredSessionId = session.id
                                    model.selectedSessionId = session.id
                                } else if model.hoveredSessionId == session.id {
                                    model.hoveredSessionId = nil
                                }
                            }
                            .accessibilityLabel(session.accessibleStatusLabel)
                        }
                    }
                }
                .zIndex(2)

                if model.showGrassPlatform {
                    GrassyIslandView()
                        .frame(width: 260)
                        .offset(y: -2)
                        .zIndex(1)
                }
            }
            .padding(.top, 2)

            if !overflowSessions.isEmpty && !model.showingNotchSetup {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(overflowSessions, id: \.id) { session in
                            let chipContext = session.customLabel ?? session.gitBranch.map { "@\($0)" }
                            Button {
                                model.selectedSessionId = session.id
                                model.focus(session: session)
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(sessionBadgeColor(for: session))
                                        .frame(width: 6, height: 6)
                                    Text(chipContext.map { "\(session.projectName) · \($0)" } ?? session.projectName)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                    Text(session.elapsedDurationString(at: now))
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(Color.white.opacity(0.6))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    (highlighted?.id == session.id ? Color.white.opacity(0.20) : Color.white.opacity(0.09))
                                )
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering {
                                    model.hoveredSessionId = session.id
                                    model.selectedSessionId = session.id
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(height: 28)
            }

            // Read-only agent-team board status (ADR-004); hidden when no board repos are live.
            if model.showsAgentTeamRow {
                agentTeamRow
            }

            // Inline Setup card, active session detail card, or onboarding card
            if model.showingNotchSetup {
                notchQuickSetupCard
            } else if let active = highlighted {
                notchSessionDetailCard(
                    active,
                    now: now,
                    hasAttentionTarget: hasAttentionTarget
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Quiet perch — no live sessions yet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Text("Start Claude Code, Codex CLI, or Antigravity in your terminal or IDE and your crew will hop right onto the notch.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.68))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        if !model.hasAnyConnectedAgent {
                            notchActionPill(title: "Connect Detected Agents", tint: Color.accentColor.opacity(0.85)) {
                                model.connectDetectedAgents()
                            }
                        }
                        notchActionPill(title: "Preview Demo Crew", tint: Color.white.opacity(0.16)) {
                            model.previewDemoCrew = true
                        }
                        Spacer(minLength: 4)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .padding(.horizontal, 14)
            }

            // Footer: status banner / quick mode switch
            HStack(spacing: 6) {
                if let banner = model.lastStatusBanner {
                    Text(banner)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(banner)
                } else {
                    Text(notchShortcutHint)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    ForEach(PerchDisplayMode.allCases) { mode in
                        Button(mode.shortLabel) {
                            model.displayMode = mode
                        }
                        .font(.system(size: 9.5, weight: model.displayMode == mode ? .bold : .medium))
                        .foregroundStyle(model.displayMode == mode ? Color.black : Color.white.opacity(0.70))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(model.displayMode == mode ? Color.white : Color.white.opacity(0.10))
                        .clipShape(Capsule())
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private var notchQuickSetupCard: some View {
        let connectedCount = model.connectionReports.filter { $0.status == .connected }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Quick Setup & Controls")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Color.white)
                Spacer()
                Text("\(connectedCount)/\(model.connectionReports.count) connected")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.60))
            }

            HStack(spacing: 6) {
                notchActionPill(title: "Connect Agents", tint: Color.accentColor.opacity(0.85)) {
                    model.connectDetectedAgents()
                }
                notchActionPill(
                    title: model.previewDemoCrew ? "Exit Demo" : "Demo Crew",
                    tint: model.previewDemoCrew ? Color.orange.opacity(0.45) : Color.white.opacity(0.16)
                ) {
                    model.previewDemoCrew.toggle()
                    if model.previewDemoCrew {
                        model.showingNotchSetup = false
                    }
                }
                Spacer(minLength: 4)
                notchActionPill(title: "Quit", tint: Color.red.opacity(0.35)) {
                    NSApplication.shared.terminate(nil)
                }
            }

            HStack(spacing: 12) {
                Toggle("Hide in full-screen", isOn: $model.hideInFullScreen)
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.85))
                Toggle("Grass island", isOn: $model.showGrassPlatform)
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.85))
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .padding(.horizontal, 14)
    }

    private var notchShortcutHint: String {
        switch (model.hotkeyRegistered, model.jumpBackHotkeyRegistered) {
        case (true, true): return "⌃⌥Space Next · ⌃⌥B Back"
        case (true, false): return "⌃⌥Space Next"
        case (false, true): return "⌃⌥B Back"
        case (false, false): return "Click gear for Setup"
        }
    }

    private func notchSessionDetailCard(
        _ active: SessionSnapshot,
        now: Date,
        hasAttentionTarget: Bool
    ) -> some View {
        let crew = ClassicCrewSprites.CharacterID.from(characterId: active.characterId)
        let changedFiles = model.changedFilesPreview(for: active)
        let badgeColor = sessionBadgeColor(for: active)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(active.gitBranch.map { "\(active.projectName) · @\($0)" } ?? active.projectName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(sessionStateBadgeText(for: active)) · \(active.elapsedDurationString(at: now))")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.24))
                    .foregroundStyle(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }

            if let label = active.customLabel {
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.56, green: 0.80, blue: 1.0))
                    .lineLimit(1)
            }

            Text(active.digestSummary)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(2)

            if let changedFiles {
                Text(changedFiles)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.60))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            // Dedicated byline row so action pills below never crowd or truncate
            Text("\(crew.displayName) · \(active.provider.displayName) · \(active.terminalApp?.displayName ?? "Terminal")")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 6) {
                if let backTarget = model.jumpBackTarget {
                    notchActionPill(title: "Back ↩", tint: Color.white.opacity(0.16)) {
                        model.jumpBack()
                    }
                    .help("Return to \(backTarget.localizedName) (⌃⌥B)")
                }

                if hasAttentionTarget {
                    notchActionPill(title: "Next ↗", tint: Color.accentColor.opacity(0.35)) {
                        model.focusNextAttention()
                    }
                    .help("Jump to next session needing attention (⌃⌥Space)")
                }

                Menu {
                    Button("Bug fix") { model.setQuickLabel(for: active, label: "Bug fix") }
                    Button("Feature") { model.setQuickLabel(for: active, label: "Feature") }
                    Button("PR review") { model.setQuickLabel(for: active, label: "PR review") }
                    Button("Tests") { model.setQuickLabel(for: active, label: "Tests") }
                    Button("Refactor") { model.setQuickLabel(for: active, label: "Refactor") }
                    if active.customLabel != nil {
                        Divider()
                        Button("Clear label") { model.setQuickLabel(for: active, label: nil) }
                    }
                } label: {
                    Text(active.customLabel == nil ? "Label" : "Edit Label")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Pin a quick local task label on this session")

                notchActionPill(title: "Handoff", tint: Color.white.opacity(0.14)) {
                    model.copyHandoff(for: active)
                }
                .help("Copy privacy-safe handoff brief")

                if active.collisionWarning != nil {
                    notchActionPill(title: "Worktree", tint: Color.orange.opacity(0.35)) {
                        model.inspectWorktreeForCollision(session: active)
                    }
                    .help("Inspect Git checkout before creating an isolated sibling worktree")
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            if let collision = active.collisionWarning,
               model.pendingPromoteSessionId == active.id {
                notchWorktreeConfirmStrip(collision: collision)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .contentShape(Rectangle())
        .onTapGesture {
            model.focus(session: active)
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func notchWorktreeConfirmStrip(collision: CollisionWarning) -> some View {
        let inspection = model.worktreeInspectionByRoot[collision.checkoutRoot]
        VStack(alignment: .leading, spacing: 4) {
            if model.isWorktreeBusy && inspection == nil {
                Text("Inspecting Git checkout…")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.white.opacity(0.75))
            } else if let inspection {
                if inspection.canPromote {
                    Text("Create \(inspection.proposedBranch)?")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        notchActionPill(title: model.isPromotingWorktree ? "Creating…" : "Confirm", tint: Color.green.opacity(0.45)) {
                            model.confirmPromoteWorktree(for: collision.checkoutRoot)
                        }
                        .disabled(model.isWorktreeBusy)
                        notchActionPill(title: "Copy", tint: Color.white.opacity(0.14)) {
                            model.copyWorktreeRecommendation(collision.recommendation)
                        }
                        notchActionPill(title: "Cancel", tint: Color.white.opacity(0.12)) {
                            model.cancelPendingPromote()
                        }
                    }
                } else {
                    Text(inspection.refusalDetail ?? "Cannot promote worktree.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.orange)
                        .lineLimit(2)
                    HStack(spacing: 5) {
                        notchActionPill(title: "Copy", tint: Color.white.opacity(0.14)) {
                            model.copyWorktreeRecommendation(collision.recommendation)
                        }
                        notchActionPill(title: "Cancel", tint: Color.white.opacity(0.12)) {
                            model.cancelPendingPromote()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.28))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .padding(.top, 2)
    }

    private func notchActionPill(
        title: String,
        tint: Color,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(title, action: action)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint)
            .clipShape(Capsule())
            .buttonStyle(.plain)
    }
}

private struct SpeechBubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Optional floating corner "Pixel Perch" view featuring Pip, Moss, Fig, and Sunny
/// perched on the 176x17 grassy island with a crisp retro speech bubble on hover/selection.
struct FloatingPerchIslandView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var paperColor: Color {
        colorScheme == .dark ? Color(red: 0.153, green: 0.145, blue: 0.208) : Color(red: 1.0, green: 0.988, blue: 0.949)
    }

    private var inkBorder: Color {
        Color(red: 0.188, green: 0.165, blue: 0.255)
    }

    var body: some View {
        let activeSnap = model.displayedSnapshot
        let displayedSessions = Array(activeSnap.sessions.prefix(4))
        let highlighted = displayedSessions.first(where: { $0.id == model.hoveredSessionId })
            ?? displayedSessions.first(where: \.needsAttention)
            ?? displayedSessions.first
        let activeIndex = highlighted.flatMap { active in
            displayedSessions.firstIndex(where: { $0.id == active.id })
        } ?? 0
        let tailOffsetX: CGFloat = {
            let count = max(1, displayedSessions.count)
            let span: CGFloat = CGFloat(count - 1) * 74.0
            let raw = -span / 2.0 + CGFloat(activeIndex) * 74.0
            return min(max(raw, -96), 96)
        }()

        let overflowCount = max(0, activeSnap.sessions.count - displayedSessions.count)
        let now = Date()

        VStack(spacing: 0) {
            Spacer(minLength: 0)

            if let active = highlighted {
                let crew = ClassicCrewSprites.CharacterID.from(characterId: active.characterId)
                let changedFiles = model.changedFilesPreview(for: active)
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(active.gitBranch.map { "\(active.projectName) · @\($0)" } ?? active.projectName)
                                .font(.system(size: 13, weight: .bold))
                                .lineLimit(1)
                            Spacer()
                            Text("\(sessionStateBadgeText(for: active)) · \(active.elapsedDurationString(at: now))")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(sessionBadgeColor(for: active).opacity(0.18))
                                .foregroundStyle(sessionBadgeColor(for: active))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        if let label = active.customLabel {
                            Text(label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }
                        Text(active.digestSummary)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(2)
                        if let changedFiles {
                            Text(changedFiles)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        HStack(spacing: 6) {
                            Text("\(crew.displayName) · \(active.provider.displayName)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let backTarget = model.jumpBackTarget {
                                Button("Back ↩") {
                                    model.jumpBack()
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .help("Return to \(backTarget.localizedName) (⌃⌥B)")
                            }
                            if activeSnap.listOrder.contains(where: { $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates) }) {
                                Button("Next ↗") {
                                    model.focusNextAttention()
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accentColor)
                                .help("Jump to next session needing attention (⌃⌥Space)")
                            }
                            Button {
                                model.displayMode = .menuBarOnly
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Switch to Menu Bar Only")
                        }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .frame(width: 292, alignment: .leading)
                    .background(paperColor)
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                    .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(inkBorder, lineWidth: 2.5))
                    .shadow(color: inkBorder, radius: 0, x: 0, y: 3.5)

                    ZStack(alignment: .top) {
                        SpeechBubbleTail()
                            .fill(inkBorder)
                            .frame(width: 18, height: 11)
                        SpeechBubbleTail()
                            .fill(paperColor)
                            .frame(width: 13, height: 8)
                            .offset(y: -1)
                    }
                    .offset(x: tailOffsetX, y: -1)
                    .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.78), value: active.id)
                }
                .padding(.bottom, 6)
                .contentShape(Rectangle())
                .onTapGesture {
                    model.focus(session: active)
                }
            }

            HStack(alignment: .bottom, spacing: 6) {
                if displayedSessions.isEmpty {
                    PixelSpriteView(characterId: "fig", animationState: .sleeping, reduceMotion: reduceMotion, width: 64)
                } else {
                    ForEach(displayedSessions, id: \.id) { session in
                        Button {
                            model.focus(session: session)
                        } label: {
                            PixelSpriteView(
                                characterId: session.characterId,
                                animationState: session.animationState,
                                reduceMotion: reduceMotion,
                                width: 68,
                                isHovered: model.hoveredSessionId == session.id
                            )
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            model.hoveredSessionId = hovering ? session.id : nil
                        }
                        .accessibilityLabel(session.accessibleStatusLabel)
                    }
                    if overflowCount > 0 {
                        Text("+\(overflowCount)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(paperColor)
                            .overlay(Capsule().strokeBorder(inkBorder, lineWidth: 2))
                            .clipShape(Capsule())
                            .padding(.bottom, 10)
                            .help("\(overflowCount) more live sessions in the menu bar popover")
                    }
                }
            }
            .padding(.horizontal, 12)
            .zIndex(2)

            if model.showGrassPlatform {
                GrassyIslandView()
                    .frame(width: 316)
                    .offset(y: -2)
                    .zIndex(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 5)
    }
}

private enum PopoverTab: String, CaseIterable, Identifiable {
    case sessions = "Sessions"
    case setupFlow = "Setup & Flow"
    var id: String { rawValue }
}

/// Read-only agent-team badge (ADR-004): project, active ticket + status, red dot when attention is needed.
/// `compact` renders the white-on-black notch chip; otherwise a system-styled popover line.
private struct AgentTeamBadgeLabel: View {
    let badge: AgentTeamBadge
    let compact: Bool
    var showStatus: Bool = true

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.3.sequence")
                .font(.system(size: compact ? 8.5 : 10))
                .foregroundStyle(compact ? Color.white.opacity(0.7) : Color.secondary)
                .fixedSize()
            Text(badge.project)
                .font(.system(size: compact ? 10 : 11, weight: .semibold))
                .foregroundStyle(compact ? Color.white : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            if let ticket = badge.activeTicketId {
                Text(
                    (!compact || showStatus)
                        ? [ticket, badge.activeTicketStatus].compactMap { $0 }.joined(separator: " ")
                        : ticket
                )
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(compact ? Color.white.opacity(0.6) : Color.secondary)
                .lineLimit(1)
            }
            if badge.needsAttention {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityText(for: badge))
    }

    static func accessibilityText(for badge: AgentTeamBadge) -> String {
        var text = "Agent team \(badge.project): \(badge.activeTicketId ?? "no active ticket") \(badge.activeTicketStatus ?? "")"
            .trimmingCharacters(in: .whitespaces) + "."
        text += " \(badge.escalationCount) escalation\(badge.escalationCount == 1 ? "" : "s")."
        if badge.humanApprovalNeeded {
            text += " Approval needed."
        }
        return text
    }
}

/// "Pocket Roster" menu bar popover listing sessions with Needs you / alerts pinned first,
/// elapsed duration badges, changed-file previews, 1-click Copy Handoff, inline task labels,
/// keyboard navigation (↑↓↩⎋), and an always-accessible "Setup & Flow" tab.
struct SessionPopoverView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var activeTab: PopoverTab = .sessions
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let activeSnap = model.displayedSnapshot
        let visibleRows = model.filteredSessions(from: activeSnap)
        let collapsedRows = activeSnap.listOrder.filter(\.isCollapsed)
        let attentionCount = activeSnap.sessions.filter(\.needsAttention).count
        let nonCollapsedCount = activeSnap.sessions.filter { !$0.isCollapsed }.count
        let now = Date()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Pixel Perch")
                    .font(.headline)
                if model.previewDemoCrew {
                    Button("Exit Demo") {
                        model.previewDemoCrew = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Exit Demo Preview and return to live sessions")
                }
                Spacer()
                if let backTarget = model.jumpBackTarget {
                    Button("Back ↩") {
                        model.jumpBack()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Return to \(backTarget.localizedName) (⌃⌥B)")
                }
                if activeSnap.listOrder.contains(where: { $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates) }) {
                    Button("Next") {
                        model.focusNextAttention()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Jump to the highest-priority session needing attention (⌃⌥Space)")
                }
                if attentionCount > 0 {
                    Text("\(attentionCount) needs you")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.15))
                        .foregroundStyle(Color.red)
                        .clipShape(Capsule())
                } else {
                    Text("\(nonCollapsedCount) session\(nonCollapsedCount == 1 ? "" : "s")")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Picker("View", selection: $activeTab) {
                ForEach(PopoverTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if activeTab == .setupFlow {
                setupAndFlowContent
            } else if activeSnap.listOrder.isEmpty {
                emptySessionsContent
            } else {
                TextField("Jump (1–9, project, branch, TKT-…)", text: $model.quickJumpQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .focused($isSearchFocused)
                    .onSubmit {
                        model.focusSelected(in: visibleRows) { dismiss() }
                    }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if visibleRows.isEmpty {
                            Text(model.quickJumpQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? "All active sessions are collapsed."
                                 : "No matching sessions.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                        } else {
                            ForEach(visibleRows, id: \.id) { session in
                                sessionRow(session, now: now)
                            }
                        }

                        if !collapsedRows.isEmpty {
                            Button {
                                model.showCollapsedSessions.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: model.showCollapsedSessions ? "chevron.down" : "chevron.right")
                                        .font(.caption2)
                                    Text("\(activeSnap.collapsedCount) collapsed (\(activeSnap.settledCount) settled, \(activeSnap.snoozedCount) snoozed)")
                                        .font(.caption2.weight(.semibold))
                                    Spacer()
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)

                            if model.showCollapsedSessions {
                                ForEach(collapsedRows, id: \.id) { session in
                                    collapsedSessionRow(session, now: now)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 340)
            }

            if activeTab == .sessions && !model.agentTeamBadges.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent team")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(model.agentTeamBadges) { badge in
                        AgentTeamBadgeLabel(badge: badge, compact: false)
                    }
                    if model.agentTeamDroppedRootCount > 0 {
                        Text("+\(model.agentTeamDroppedRootCount) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let message = model.lastStatusBanner {
                Divider()
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack(spacing: 8) {
                Picker("Display", selection: $model.displayMode) {
                    ForEach(PerchDisplayMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 192)
                .help("Choose where Pixel Perch lives: Dynamic Notch, Corner Island, or Menu Bar Only")

                if model.displayMode != .menuBarOnly {
                    Toggle("Grass", isOn: $model.showGrassPlatform)
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                }
                Spacer()
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 400)
        .focusable()
        .onAppear {
            model.beginQuickJumpHold()
        }
        .onDisappear {
            model.endQuickJumpHold()
        }
        .onKeyPress(.upArrow) {
            guard activeTab == .sessions, model.editingLabelSessionId == nil else { return .ignored }
            model.moveSelection(delta: -1, in: visibleRows)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard activeTab == .sessions, model.editingLabelSessionId == nil else { return .ignored }
            model.moveSelection(delta: 1, in: visibleRows)
            return .handled
        }
        .onKeyPress(.return) {
            guard activeTab == .sessions, model.editingLabelSessionId == nil else { return .ignored }
            model.focusSelected(in: visibleRows) { dismiss() }
            return .handled
        }
        .onKeyPress(.escape) {
            if model.editingLabelSessionId != nil {
                model.editingLabelSessionId = nil
                return .handled
            }
            if !model.quickJumpQuery.isEmpty {
                model.quickJumpQuery = ""
                return .handled
            }
            dismiss()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "123456789"), phases: .down) { press in
            guard activeTab == .sessions,
                  model.editingLabelSessionId == nil,
                  let digit = Int(press.characters),
                  (1...9).contains(digit) else {
                return .ignored
            }
            if isSearchFocused {
                guard press.modifiers.contains(.command) else { return .ignored }
            } else {
                guard press.modifiers.isEmpty else { return .ignored }
            }
            model.jumpToSlot(digit) { dismiss() }
            return .handled
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: activeSnap.sessions.count)
    }

    @ViewBuilder
    private var emptySessionsContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PixelSpriteView(characterId: "fig", animationState: .sleeping, reduceMotion: reduceMotion, width: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Waiting for first session")
                        .font(.subheadline.weight(.semibold))
                    Text("Start Claude Code, Codex CLI, or Antigravity in your terminal or IDE.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Preview Demo Crew") {
                        model.previewDemoCrew = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .padding(.top, 2)
                }
            }
            agentConnectionsCard
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func sessionRow(_ session: SessionSnapshot, now: Date) -> some View {
        let crew = ClassicCrewSprites.CharacterID.from(characterId: session.characterId)
        let changedFiles = model.changedFilesPreview(for: session)

        VStack(alignment: .leading, spacing: 4) {
            Button {
                model.selectedSessionId = session.id
                model.focus(session: session)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    PixelSpriteView(
                        characterId: session.characterId,
                        animationState: session.animationState,
                        reduceMotion: reduceMotion,
                        width: 46
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            if let slot = model.slotIndex.slot(forSessionId: session.id) {
                                Text("\(slot)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.16))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .fixedSize()
                            }
                            if session.lifecycle.pinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color.accentColor)
                                    .fixedSize()
                            }
                            Text(session.projectName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if let branch = session.gitBranch {
                                Text("@\(branch)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if session.needsAttention {
                                Text("\(sessionAlertLabel(for: session)) · \(session.elapsedDurationString(at: now))")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.red)
                            } else if session.hasUnverifiedEdits && session.state == .readyForReview {
                                Text("Unverified · \(session.elapsedDurationString(at: now))")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.orange)
                            } else {
                                Text(session.elapsedDurationString(at: now))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let label = session.customLabel {
                            Text(label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }
                        Text(session.digestSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if let changedFiles {
                            Text(changedFiles)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Text("\(crew.displayName) · \(session.provider.displayName) · \(session.terminalApp?.displayName ?? "Terminal")")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Image(systemName: session.focusAvailable ? "arrow.up.right" : "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(session.focusAvailable ? "Click to focus this terminal tab or IDE window" : "Discovery-only host — verified tab switching unavailable")
                }
                .padding(7)
                .background(model.selectedSessionId == session.id ? Color.accentColor.opacity(0.14) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.accessibleStatusLabel)

            if model.editingLabelSessionId == session.id {
                HStack(spacing: 6) {
                    TextField("Short task note (e.g. Stripe fix)", text: $model.labelDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit {
                            model.commitLabel(for: session)
                        }
                    Button("Save") {
                        model.commitLabel(for: session)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button("Cancel") {
                        model.editingLabelSessionId = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
            } else {
                HStack(spacing: 6) {
                    Button {
                        model.copyHandoff(for: session)
                    } label: {
                        Label("Handoff", systemImage: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Copy a privacy-safe handoff brief for another agent")

                    Button {
                        model.beginEditingLabel(for: session)
                    } label: {
                        Label(session.customLabel == nil ? "Label" : "Edit label", systemImage: "tag")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Pin a short local task note on this session")

                    Button {
                        model.togglePin(for: session)
                    } label: {
                        Image(systemName: session.lifecycle.pinned ? "pin.slash" : "pin")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help(session.lifecycle.pinned ? "Unpin session" : "Pin session above normal active work")

                    Menu {
                        Button("30m") { model.snooze(session: session, seconds: 1800, label: "30m") }
                        Button("1h") { model.snooze(session: session, seconds: 3600, label: "1h") }
                        Button("4h") { model.snooze(session: session, seconds: 14_400, label: "4h") }
                        Button("1d") { model.snooze(session: session, seconds: 86_400, label: "1d") }
                    } label: {
                        Image(systemName: "moon.zzz")
                            .font(.caption2)
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.mini)
                    .fixedSize()
                    .help("Snooze session")

                    Button {
                        model.toggleSettle(for: session)
                    } label: {
                        Image(systemName: session.lifecycle.isSettled ? "arrow.uturn.backward.circle" : "checkmark.circle")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help(session.lifecycle.isSettled ? "Unsettle session" : "Settle finished session (collapses without closing)")

                    Menu {
                        Button(session.lifecycle.autoSettleExempt ? "Allow auto-settle" : "Exempt from auto-settle") {
                            model.toggleAutoSettleExempt(for: session)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.caption2)
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.mini)
                    .fixedSize()
                    .help("More lifecycle options")

                    Spacer()
                }
                .padding(.horizontal, 10)
            }

            if let collision = session.collisionWarning {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(collision.recommendation)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Inspect / Promote…") {
                            model.inspectWorktreeForCollision(session: session)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .fixedSize()
                        .disabled(model.isWorktreeBusy)
                        Button("Copy cmd") {
                            model.copyWorktreeRecommendation(collision.recommendation)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize()
                    }

                    if model.pendingPromoteSessionId == session.id {
                        popoverWorktreeConfirmPanel(collision: collision)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder
    private func popoverWorktreeConfirmPanel(collision: CollisionWarning) -> some View {
        let inspection = model.worktreeInspectionByRoot[collision.checkoutRoot]
        VStack(alignment: .leading, spacing: 5) {
            if model.isWorktreeBusy && inspection == nil {
                Text("Inspecting Git checkout…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let inspection {
                HStack(spacing: 6) {
                    Text(inspection.isDirty ? "DIRTY" : "CLEAN")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(inspection.isDirty ? Color.orange : Color.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((inspection.isDirty ? Color.orange : Color.green).opacity(0.16))
                        .clipShape(Capsule())
                    if let branch = inspection.currentBranch {
                        Text("from @\(branch)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if inspection.canPromote {
                    Text("Branch: \(inspection.proposedBranch)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("Path: \(inspection.proposedPath)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(inspection.refusalDetail ?? "Cannot promote this checkout.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    Spacer()
                    Button("Cancel") {
                        model.cancelPendingPromote()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button(model.isPromotingWorktree ? "Promoting…" : "Confirm Promote") {
                        model.confirmPromoteWorktree(for: collision.checkoutRoot)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(!inspection.canPromote || model.isWorktreeBusy)
                }
            }
        }
        .padding(7)
        .background(Color.secondary.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func collapsedSessionRow(_ session: SessionSnapshot, now: Date) -> some View {
        HStack(spacing: 8) {
            Text(session.lifecycleBucket == .snoozed ? "SNOOZED" : "SETTLED")
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.14))
                .clipShape(Capsule())
                .fixedSize()
            Text(session.projectName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let branch = session.gitBranch {
                Text("@\(branch)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(session.elapsedDurationString(at: now))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
            Button(session.lifecycleBucket == .snoozed ? "Wake" : "Unsettle") {
                model.toggleSettle(for: session)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var setupAndFlowContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                // 1. Today's Flow (last 24h local insights)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Today's Flow (24h · Local Only)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        flowStatTile(title: "Turns", value: "\(model.todayInsights.totalTurnsCompleted)")
                            .help("Completed agent turns in the last 24 hours")
                        flowStatTile(title: "Avg Wait", value: formatDuration(model.todayInsights.averageApprovalWaitSeconds))
                            .help("Average time an agent waited for your approval")
                        flowStatTile(title: "Loops", value: "\(model.todayInsights.detectedThrashLoops)")
                            .help("Repeated 3x+ test or build failure loops detected")
                        flowStatTile(title: "Unverified", value: "\(model.todayInsights.unverifiedTurnsCompleted)")
                            .help("Turns that edited files without a passing test or build run")
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 1b. Opt-in Local Usage & Quota Headroom (ADR-008)
                usageQuotaCard

                // 2. Display Mode
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Perch Display")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(model.notchMetrics.hasHardwareNotch ? "Notch detected" : "Standard display")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Picker("Perch Display", selection: $model.displayMode) {
                        ForEach(PerchDisplayMode.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)

                    Toggle("Hide notch in full-screen apps & screen shares", isOn: $model.hideInFullScreen)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                        .help("Keep the Notch Perch out of full-screen video, games, and Zoom/Meet screen shares")

                    Toggle("Preview demo crew (zero side effects)", isOn: $model.previewDemoCrew)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                        .help("Show sample Pip, Moss & Sunny sessions locally without touching any config or journal")
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 3. Agent Integrations
                agentConnectionsCard

                // 4. Guardrails & Preferences
                VStack(alignment: .leading, spacing: 8) {
                    Text("Guardrails & Shortcuts")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Toggle("Verify before stop (Claude & Antigravity)", isOn: Binding(
                        get: { model.verifyBeforeStopEnabled },
                        set: { model.setVerifyBeforeStop($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("Ask Claude Code or Antigravity to run tests or a build before stopping after file edits")

                    Toggle("Notify on approvals, 3x loops & collisions", isOn: $model.notifyOnEscalations)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                        .help("Send a macOS notification when an agent blocks for approval, loops 3+ times, or collides on a git checkout")

                    Toggle("Launch Pixel Perch at login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("Automatically start Pixel Perch in the menu bar when you log in to macOS")

                    HStack {
                        Text("Jump to next blocked agent")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(model.hotkeyRegistered ? "⌃⌥Space" : "Menu bar")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }

                    HStack {
                        Text("Jump back to previous app")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let backTarget = model.jumpBackTarget {
                            Button("Back to \(backTarget.localizedName) ↩") {
                                model.jumpBack()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        Text(model.jumpBackHotkeyRegistered ? "⌃⌥B" : "Menu bar")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .frame(maxHeight: 340)
    }

    @ViewBuilder
    private var usageQuotaCard: some View {
        let activeRollup = model.usageQuotaReport.rollup(for: model.selectedUsageWindow)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Usage & Quota Headroom (Local Only)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.usageReadoutEnabled {
                    quotaWarningBadge(for: activeRollup.warningLevel)
                }
            }

            Toggle("Show local usage & quota headroom", isOn: $model.usageReadoutEnabled)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .help("Opt-in & zero-network. Summarizes burn vs wait time and any usage/rate-limit fields already stored in your local event journal.")

            if !model.usageReadoutEnabled {
                Text("Opt-in & zero-network. Reads only metadata already in your local event journal.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Usage Window", selection: $model.selectedUsageWindow) {
                    ForEach(UsageWindow.allCases, id: \.self) { window in
                        Text(window.rawValue).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)

                HStack(spacing: 8) {
                    flowStatTile(title: "Burn", value: formatDuration(activeRollup.activeBurnSeconds))
                        .help("Active agent execution time (capped at 30m per gap)")
                    flowStatTile(title: "Wait", value: formatDuration(activeRollup.totalWaitSeconds))
                        .help("Approval wait plus reported rate-limit wait time")
                    flowStatTile(title: "Rate Limits", value: "\(activeRollup.totalRateLimitHits)")
                        .help("Rate-limit hits reported by local hooks")
                    flowStatTile(
                        title: "Quota",
                        value: activeRollup.latestQuotaPercentRemaining.map { "\(Int($0.rounded()))%" } ?? "—"
                    )
                    .help("Latest remaining quota percentage reported by local hooks (never fabricated)")
                }

                if activeRollup.hasReportedTokenData {
                    let inText = activeRollup.totalInputTokens.map { "\($0)" } ?? "—"
                    let outText = activeRollup.totalOutputTokens.map { "\($0)" } ?? "—"
                    let cacheText = activeRollup.totalCacheReadTokens.map { "\($0)" } ?? "—"
                    Text("Reported tokens: in \(inText) · out \(outText) · cache \(cacheText)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("No token/quota fields reported by local hooks yet.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if !activeRollup.byProvider.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(activeRollup.byProvider, id: \.provider) { prov in
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(quotaWarningColor(for: prov.warningLevel))
                                    .frame(width: 6, height: 6)
                                Text(prov.provider.displayName)
                                    .font(.caption2.weight(.medium))
                                Spacer()
                                Text("burn \(formatDuration(prov.activeBurnSeconds)) · wait \(formatDuration(prov.totalWaitSeconds))")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if prov.rateLimitHits > 0 {
                                    Text("\(prov.rateLimitHits) RL")
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func quotaWarningBadge(for level: QuotaWarningLevel) -> some View {
        let label: String = {
            switch level {
            case .ok: return "OK"
            case .warning: return "Warning"
            case .critical: return "Critical"
            case .unavailable: return "No data"
            }
        }()
        let tint = quotaWarningColor(for: level)
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.16))
            .clipShape(Capsule())
    }

    private func quotaWarningColor(for level: QuotaWarningLevel) -> Color {
        switch level {
        case .ok: return .green
        case .warning: return .orange
        case .critical: return .red
        case .unavailable: return .secondary
        }
    }

    @ViewBuilder
    private var agentConnectionsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Agent Integrations")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(model.connectionReports, id: \.agent) { report in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: report.status == .connected ? "checkmark.circle.fill" : (report.status == .malformedConfig || report.hasExistingNotifyConflict ? "exclamationmark.triangle.fill" : "circle"))
                            .foregroundStyle(report.status == .connected ? .green : (report.status == .malformedConfig || report.hasExistingNotifyConflict ? .orange : .secondary))
                            .font(.caption)
                        Text(report.agent.displayName)
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text(connectionStatusText(for: report))
                            .font(.caption2)
                            .foregroundStyle(report.status == .malformedConfig ? .orange : .secondary)
                    }
                    if report.status == .malformedConfig {
                        Text(report.detail)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if report.agent == .codex && report.hasExistingNotifyConflict {
                        HStack {
                            Text("Preserve existing Codex notify hook:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Chain Notify") {
                                model.chainExistingCodexNotify()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Connect Detected Agents") {
                    model.connectDetectedAgents()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Refresh") {
                    model.refreshConnections()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func connectionStatusText(for report: AgentConnectionReport) -> String {
        switch report.status {
        case .connected:
            return report.chainedExistingNotify ? "Chained" : "Connected"
        case .partiallyConnected:
            return "Partial (\(report.installedHookCount)/\(report.expectedHookCount))"
        case .malformedConfig:
            return "Invalid config"
        case .notConnected:
            if report.hasExistingNotifyConflict { return "Custom notify" }
            return report.detectedOnSystem ? "Detected" : "Not found"
        }
    }

    private func flowStatTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func formatDuration(_ seconds: Double) -> String {
        if seconds < 60.0 {
            return "\(Int(seconds.rounded()))s"
        }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins)m \(secs)s"
    }
}

@main
struct PixelPerchApp: App {
    @StateObject private var model = ShelfViewModel()

    var body: some Scene {
        let activeSnap = model.displayedSnapshot
        let attentionCount = activeSnap.sessions.filter(\.needsAttention).count
        MenuBarExtra {
            SessionPopoverView(model: model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "bird.fill")
                if attentionCount > 0 {
                    Text("\(attentionCount)")
                }
            }
            .accessibilityLabel("Pixel Perch: \(activeSnap.sessions.count) live sessions, \(attentionCount) needing attention")
        }
        .menuBarExtraStyle(.window)
    }
}
#else
import Foundation

@main
struct PixelPerchAppLinuxStub {
    static func main() {
        let msg = "PixelPerchApp is a macOS 14+ menu bar app. On Linux, use the `perch` CLI (`swift run perch --help`).\n"
        FileHandle.standardError.write(Data(msg.utf8))
        exit(1)
    }
}
#endif
