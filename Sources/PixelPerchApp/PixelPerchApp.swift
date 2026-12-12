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

    func setVisible(_ visible: Bool, model: ShelfViewModel) {
        if visible {
            if panel == nil {
                let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
                // Generous frame so the speech bubble, top border, drop shadows, hover hops,
                // and full 176x17 grassy island are never clipped by window bounds.
                let width: CGFloat = 384
                let height: CGFloat = 295
                let origin = NSPoint(
                    x: screenFrame.maxX - width - 16,
                    y: screenFrame.minY + 12
                )
                let created = QuietPerchPanel(contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)))
                created.contentView = NSHostingView(rootView: FloatingPerchIslandView(model: model))
                panel = created
            }
            panel?.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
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

    private static func makeCGImage(from grid: ClassicCrewSprites.PixelGrid) -> CGImage? {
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
    let action: @MainActor @Sendable () -> Void
    init(_ action: @escaping @MainActor @Sendable () -> Void) {
        self.action = action
    }
}

/// Registers a system-wide macOS hotkey (`⌃⌥Space`) using Carbon `RegisterEventHotKey`,
/// which works globally from any app without requiring macOS Accessibility permission.
@MainActor
final class GlobalHotkeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var callbackBox: HotkeyCallbackBox?

    @discardableResult
    func registerNextSessionShortcut(action: @escaping @MainActor @Sendable () -> Void) -> Bool {
        unregister()
        let box = HotkeyCallbackBox(action)
        self.callbackBox = box

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handler: EventHandlerUPP = { _, _, userData in
            guard let userData else { return noErr }
            let box = Unmanaged<HotkeyCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                box.action()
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
        guard installStatus == noErr else { return false }

        // Signature 'PRCH' = 0x50524348, Control + Option + Space
        let hotKeyID = EventHotKeyID(signature: OSType(0x50524348), id: 1)
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        return regStatus == noErr
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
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
    private static let floatingPerchDefaultsKey = "PixelPerch.showFloatingPerch"
    private static let notificationsDefaultsKey = "PixelPerch.notifyOnEscalations"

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
    @Published var lastStatusBanner: String?
    @Published var showGrassPlatform: Bool = true
    @Published var showFloatingPerch: Bool {
        didSet {
            UserDefaults.standard.set(showFloatingPerch, forKey: Self.floatingPerchDefaultsKey)
            floatingController.setVisible(showFloatingPerch, model: self)
        }
    }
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
    @Published var activeArtPack: LoadedArtPack = ArtPackLoader.builtInPack

    private let store = SessionStore()
    private let discovery = SessionDiscovery()
    private let journal = LocalEventJournal()
    private let configManager = HookConfigManager()
    private let focusCoordinator = FocusCoordinator()
    private let floatingController = FloatingPerchController()
    private let hotkeyManager = GlobalHotkeyManager()
    private var pollTask: Task<Void, Never>?
    private var pollCounter: Int = 0
    private var notifiedEscalationKeys: Set<String> = []

    var verifyBeforeStopEnabled: Bool {
        connectionReports.contains { ($0.agent == .claudeCode || $0.agent == .antigravity) && $0.verifyBeforeStopEnabled }
    }

    init() {
        let savedPerch = UserDefaults.standard.object(forKey: Self.floatingPerchDefaultsKey) as? Bool
        self.showFloatingPerch = savedPerch ?? true
        let savedNotify = UserDefaults.standard.object(forKey: Self.notificationsDefaultsKey) as? Bool
        self.notifyOnEscalations = savedNotify ?? false
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        refreshConnections()
        startPolling()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.floatingController.setVisible(self.showFloatingPerch, model: self)
                self.hotkeyRegistered = self.hotkeyManager.registerNextSessionShortcut { [weak self] in
                    self?.focusNextAttention()
                }
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            self.floatingController.setVisible(self.showFloatingPerch, model: self)
            if !self.hotkeyRegistered {
                self.hotkeyRegistered = self.hotkeyManager.registerNextSessionShortcut { [weak self] in
                    self?.focusNextAttention()
                }
            }
        }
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
        let detected = configManager.detectedAgents()
        let targets = detected.isEmpty ? SessionCandidate.Agent.allCases : detected
        var errors: [String] = []
        for agent in targets {
            do {
                _ = try configManager.connect(agent, chainExistingNotify: chainCodex)
            } catch {
                errors.append("\(agent.displayName): \(error.localizedDescription)")
            }
        }
        refreshConnections()
        if errors.isEmpty {
            lastStatusBanner = "Connected \(targets.map(\.displayName).joined(separator: ", "))."
        } else {
            lastStatusBanner = errors.joined(separator: " ")
        }
    }

    func chainExistingCodexNotify() {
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
            lastStatusBanner = "Launch at login requires launching ~/Applications/PixelPerch.app (\(error.localizedDescription))."
        }
    }

    func copyHandoff(for session: SessionSnapshot) {
        let brief = HandoffBuilder().build(from: session)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(brief.markdownBrief, forType: .string)
        lastStatusBanner = "Copied privacy-safe handoff brief for \(session.projectName)."
    }

    func beginEditingLabel(for session: SessionSnapshot) {
        editingLabelSessionId = session.id
        labelDraft = session.customLabel ?? ""
    }

    func commitLabel(for session: SessionSnapshot) {
        let trimmed = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalValue: String? = trimmed.isEmpty ? nil : String(trimmed.prefix(60))
        journal.recordSessionLabel(sessionId: session.id, label: finalValue)
        editingLabelSessionId = nil
        labelDraft = ""
        lastStatusBanner = finalValue.map { "Pinned label \"\($0)\" on \(session.projectName)." } ?? "Cleared label on \(session.projectName)."
        Task {
            await store.setCustomLabel(sessionId: session.id, label: finalValue)
            await refreshNow()
        }
    }

    func changedFilesPreview(for session: SessionSnapshot) -> String? {
        guard let cwd = session.workingDirectory, !cwd.isEmpty else { return nil }
        return changedFilesByDirectory[cwd]
    }

    func refreshNow() async {
        _ = await journal.replay(into: store)
        if let discovered = try? discovery.scan() {
            await store.reconcile(discovered: discovered)
        }
        for (sessionId, revision) in journal.loadFocusCursors() {
            await store.markFocused(sessionId: sessionId, displayedRevision: revision)
        }
        for (sessionId, label) in journal.loadSessionLabels() {
            await store.setCustomLabel(sessionId: sessionId, label: label)
        }
        let next = await store.snapshot()
        // Keep the user's currently selected row stable across live event bursts!
        if let current = selectedSessionId, !next.listOrder.contains(where: { $0.id == current }) {
            selectedSessionId = next.listOrder.first?.id
        } else if selectedSessionId == nil {
            selectedSessionId = next.listOrder.first?.id
        }
        snapshot = next
        evaluateEscalationNotifications(for: next)

        pollCounter += 1
        if pollCounter == 1 || pollCounter % 3 == 0 {
            let uniqueDirs = Array(Set(next.sessions.compactMap(\.workingDirectory).filter { !$0.isEmpty }))
            let events = journal.loadEvents()
            let since24h = Date().addingTimeInterval(-86400)
            todayInsights = WorkflowInsightsAnalyzer.analyze(events: events, since: since24h, windowDays: 1)
            refreshChangedFiles(for: uniqueDirs)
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

    func moveSelection(delta: Int) {
        let rows = snapshot.listOrder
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

    func focusSelected() {
        guard let id = selectedSessionId,
              let session = snapshot.listOrder.first(where: { $0.id == id })
        else { return }
        focus(session: session)
    }

    func focusNextAttention() {
        guard let next = snapshot.listOrder.first(where: { $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates) }) else {
            lastStatusBanner = "All sessions are quiet and healthy."
            return
        }
        selectedSessionId = next.id
        focus(session: next)
    }

    func focus(session: SessionSnapshot) {
        let displayedRevision = session.revision
        let target = FocusTarget(
            agent: session.provider,
            process: session.process,
            terminal: session.terminal,
            terminalApp: session.terminalApp ?? .unknown,
            workingDirectory: session.workingDirectory,
            conversationId: session.sessionId
        )
        let outcome = focusCoordinator.focus(target: target)
        switch outcome {
        case let .focused(destination):
            lastStatusBanner = "Focused \(destination)"
            journal.recordFocusCursor(sessionId: session.id, revision: displayedRevision)
            Task {
                await store.markFocused(sessionId: session.id, displayedRevision: displayedRevision)
                await refreshNow()
            }
        case let .unavailable(reason):
            lastStatusBanner = reason
        case let .ambiguous(reason):
            lastStatusBanner = reason
        case let .permissionDenied(guidance):
            lastStatusBanner = guidance
        }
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
        let displayedSessions = Array(model.snapshot.sessions.prefix(4))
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

        let overflowCount = max(0, model.snapshot.sessions.count - displayedSessions.count)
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
                            Text("\(stateBadgeText(for: active)) · \(active.elapsedDurationString(at: now))")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badgeColor(for: active).opacity(0.18))
                                .foregroundStyle(badgeColor(for: active))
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
                            if model.snapshot.listOrder.contains(where: { $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates) }) {
                                Button("Next ↗") {
                                    model.focusNextAttention()
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accentColor)
                                .help("Jump to next session needing attention (⌃⌥Space)")
                            }
                            Button {
                                model.showFloatingPerch = false
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Hide floating perch")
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

    private func stateBadgeText(for session: SessionSnapshot) -> String {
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

    private func badgeColor(for session: SessionSnapshot) -> Color {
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
}

private enum PopoverTab: String, CaseIterable, Identifiable {
    case sessions = "Sessions"
    case setupFlow = "Setup & Flow"
    var id: String { rawValue }
}

/// "Pocket Roster" menu bar popover listing sessions with Needs you / alerts pinned first,
/// elapsed duration badges, changed-file previews, 1-click Copy Handoff, inline task labels,
/// keyboard navigation (↑↓↩⎋), and an always-accessible "Setup & Flow" tab.
struct SessionPopoverView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var activeTab: PopoverTab = .sessions

    var body: some View {
        let attentionCount = model.snapshot.sessions.filter(\.needsAttention).count
        let now = Date()

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Pixel Perch")
                    .font(.headline)
                Spacer()
                if model.snapshot.listOrder.contains(where: { $0.needsAttention || ($0.state == .readyForReview && $0.hasUnreadUpdates) }) {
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
                    Text("\(model.snapshot.sessions.count) session\(model.snapshot.sessions.count == 1 ? "" : "s")")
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
            } else if model.snapshot.listOrder.isEmpty {
                emptySessionsContent
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(model.snapshot.listOrder, id: \.id) { session in
                            sessionRow(session, now: now)
                        }
                    }
                }
                .frame(maxHeight: 340)
            }

            if let message = model.lastStatusBanner {
                Divider()
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Toggle("Floating perch", isOn: $model.showFloatingPerch)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                if model.showFloatingPerch {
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
        .onKeyPress(.upArrow) {
            guard model.editingLabelSessionId == nil else { return .ignored }
            model.moveSelection(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard model.editingLabelSessionId == nil else { return .ignored }
            model.moveSelection(delta: 1)
            return .handled
        }
        .onKeyPress(.return) {
            guard model.editingLabelSessionId == nil else { return .ignored }
            model.focusSelected()
            return .handled
        }
        .onKeyPress(.escape) {
            if model.editingLabelSessionId != nil {
                model.editingLabelSessionId = nil
                return .handled
            }
            dismiss()
            return .handled
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.snapshot.sessions.count)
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
                                Text("\(rowAlertLabel(for: session)) · \(session.elapsedDurationString(at: now))")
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
                HStack(spacing: 8) {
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

                    Spacer()
                }
                .padding(.horizontal, 10)
            }

            if let collision = session.collisionWarning {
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
                    Button("Copy worktree cmd") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(collision.recommendation, forType: .string)
                        model.lastStatusBanner = "Copied worktree command to clipboard."
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }
        }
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
                        flowStatTile(title: "Avg Wait", value: formatDuration(model.todayInsights.averageApprovalWaitSeconds))
                        flowStatTile(title: "Loops", value: "\(model.todayInsights.detectedThrashLoops)")
                        flowStatTile(title: "Unverified", value: "\(model.todayInsights.unverifiedTurnsCompleted)")
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 2. Agent Integrations
                agentConnectionsCard

                // 3. Guardrails & Preferences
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

                    Toggle("Notify on approvals, 3x loops & collisions", isOn: $model.notifyOnEscalations)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)

                    Toggle("Launch Pixel Perch at login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)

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
                }
                .padding(8)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .frame(maxHeight: 340)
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
                        Text(report.status == .connected ? (report.chainedExistingNotify ? "Chained" : "Connected") : (report.hasExistingNotifyConflict ? "Custom notify" : (report.detectedOnSystem ? "Detected" : "Not found")))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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

    private func rowAlertLabel(for session: SessionSnapshot) -> String {
        if !session.pendingRequests.isEmpty { return "Needs you" }
        if session.loopAlert != nil { return "Loop alert" }
        if session.collisionWarning != nil { return "Collision" }
        return "Needs you"
    }
}

@main
struct PixelPerchApp: App {
    @StateObject private var model = ShelfViewModel()

    var body: some Scene {
        MenuBarExtra {
            SessionPopoverView(model: model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "bird.fill")
                if model.snapshot.pendingApprovalCount > 0 {
                    Text("\(model.snapshot.pendingApprovalCount)")
                }
            }
            .accessibilityLabel("Pixel Perch: \(model.snapshot.sessions.count) live sessions, \(model.snapshot.pendingApprovalCount) awaiting input")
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
