#if os(macOS)
import AgentAdapters
import AppKit
import ArtPacks
import FocusAdapters
import SessionCore
import SessionDiscovery
import SwiftUI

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
        hasShadow = true
        hidesOnDeactivate = false
        // Stay out of full-screen spaces by default so coding/writing stays undisturbed.
        collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
    }
}

/// Manages the optional compact corner floating perch window, showing or hiding it immediately
/// without ever activating the app or moving any user window.
@MainActor
final class FloatingPerchController {
    private var panel: QuietPerchPanel?

    func setVisible(_ visible: Bool, model: ShelfViewModel) {
        if visible {
            if panel == nil {
                let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
                let width: CGFloat = 240
                let height: CGFloat = 68
                let origin = NSPoint(
                    x: screenFrame.maxX - width - 16,
                    y: screenFrame.minY + 16
                )
                let created = QuietPerchPanel(contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)))
                created.contentView = NSHostingView(rootView: FloatingPerchStripView(model: model))
                panel = created
            }
            panel?.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
    }
}

/// Crisp procedural 8-bit pixel-art character renderer (8x8 pixel grid) with built-in palettes
/// for Owl, Robin, Cat, Penguin, Fox, and Frog — respecting Reduce Motion automatically.
struct PixelSpriteView: View {
    let characterId: String
    let animationState: CharacterAnimationState
    let reduceMotion: Bool
    var size: CGFloat = 24

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.35, paused: reduceMotion || animationState == .idle)) { timeline in
            let frame = reduceMotion ? 0 : Int(timeline.date.timeIntervalSinceReferenceDate * 3.0) % 2
            Canvas { context, canvasSize in
                let grid = Self.spriteGrid(for: characterId)
                let palette = Self.palette(for: characterId, state: animationState)
                let cols = 8
                let rows = 8
                let cellW = canvasSize.width / CGFloat(cols)
                let cellH = canvasSize.height / CGFloat(rows)
                let yOffset: CGFloat = (!reduceMotion && (animationState == .typing || animationState == .celebrate) && frame == 1) ? -cellH * 0.5 : 0

                for (r, rowStr) in grid.enumerated() {
                    for (c, ch) in rowStr.enumerated() {
                        guard let color = palette[ch] else { continue }
                        let rect = CGRect(
                            x: CGFloat(c) * cellW,
                            y: CGFloat(r) * cellH + yOffset,
                            width: ceil(cellW),
                            height: ceil(cellH)
                        )
                        context.fill(Path(rect), with: .color(color))
                    }
                }
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }

    private static func spriteGrid(for id: String) -> [String] {
        switch id {
        case "owl":
            return [
                "..P..P..",
                ".PPPPPP.",
                ".PWEPWE.",
                ".PPBBPP.",
                ".PPPPPP.",
                "..PCCP..",
                "..PPPP..",
                "..B..B.."
            ]
        case "cat":
            return [
                ".P....P.",
                ".PP..PP.",
                ".PPPPPP.",
                ".PWEPWE.",
                ".PPCCPP.",
                "..PPPP..",
                ".PPPPPP.",
                "..P..P.."
            ]
        case "penguin":
            return [
                "..PPPP..",
                ".PPPPPP.",
                ".PWEPWE.",
                ".PPBBPP.",
                ".PWWWWP.",
                ".PWWWWP.",
                "..PPPP..",
                "..B..B.."
            ]
        case "fox":
            return [
                ".P....P.",
                ".PP..PP.",
                ".PPPPPP.",
                ".PWEPWE.",
                ".PPWWPP.",
                "..PWWP..",
                "..PPPP..",
                "..B..B.."
            ]
        default: // robin / frog
            return [
                "..PPPP..",
                ".PPPPPP.",
                ".PWEPWE.",
                ".PPBBPP.",
                ".PCCCCP.",
                "..PPPP..",
                "..PPPP..",
                "..B..B.."
            ]
        }
    }

    private static func palette(for id: String, state: CharacterAnimationState) -> [Character: Color] {
        let primary: Color
        let chest: Color
        switch id {
        case "owl": primary = Color(red: 0.48, green: 0.36, blue: 0.68); chest = Color(red: 0.85, green: 0.80, blue: 0.92)
        case "robin": primary = Color(red: 0.25, green: 0.56, blue: 0.82); chest = Color(red: 0.91, green: 0.45, blue: 0.30)
        case "cat": primary = Color(red: 0.86, green: 0.55, blue: 0.28); chest = Color(red: 0.97, green: 0.88, blue: 0.74)
        case "penguin": primary = Color(red: 0.20, green: 0.24, blue: 0.32); chest = .white
        case "fox": primary = Color(red: 0.89, green: 0.42, blue: 0.18); chest = .white
        default: primary = Color(red: 0.26, green: 0.68, blue: 0.42); chest = Color(red: 0.76, green: 0.93, blue: 0.75)
        }
        let beak: Color = (state == .alert) ? .orange : Color(red: 0.95, green: 0.73, blue: 0.22)
        let dimOpacity: Double = (state == .sleeping) ? 0.55 : 1.0
        return [
            "P": primary.opacity(dimOpacity),
            "C": chest.opacity(dimOpacity),
            "W": Color.white.opacity(dimOpacity),
            "E": Color.black.opacity(dimOpacity),
            "B": beak
        ]
    }
}

@MainActor
final class ShelfViewModel: ObservableObject {
    @Published var snapshot: ShelfSnapshot = ShelfSnapshot(
        generatedAt: Date(),
        sessions: [],
        listOrder: [],
        pendingApprovalCount: 0,
        unreadCount: 0
    )
    @Published var selectedSessionId: String?
    @Published var connectionReports: [AgentConnectionReport] = []
    @Published var lastStatusBanner: String?
    @Published var showFloatingPerch: Bool = false {
        didSet {
            floatingController.setVisible(showFloatingPerch, model: self)
        }
    }
    @Published var activeArtPack: LoadedArtPack = ArtPackLoader.builtInPack

    private let store = SessionStore()
    private let discovery = SessionDiscovery()
    private let journal = LocalEventJournal()
    private let configManager = HookConfigManager()
    private let focusCoordinator = FocusCoordinator()
    private let floatingController = FloatingPerchController()
    private var pollTask: Task<Void, Never>?

    init() {
        refreshConnections()
        startPolling()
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

    func connectDetectedAgents() {
        let detected = configManager.detectedAgents()
        let targets = detected.isEmpty ? SessionCandidate.Agent.allCases : detected
        var errors: [String] = []
        for agent in targets {
            do {
                _ = try configManager.connect(agent)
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

    func refreshNow() async {
        _ = await journal.replay(into: store)
        if let discovered = try? discovery.scan() {
            await store.reconcile(discovered: discovered)
        }
        let next = await store.snapshot()
        // Keep the user's currently selected row stable across live event bursts!
        if let current = selectedSessionId, !next.listOrder.contains(where: { $0.id == current }) {
            selectedSessionId = next.listOrder.first?.id
        } else if selectedSessionId == nil {
            selectedSessionId = next.listOrder.first?.id
        }
        snapshot = next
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

    func focus(session: SessionSnapshot) {
        let displayedRevision = session.revision
        let target = FocusTarget(
            agent: session.provider,
            process: session.process,
            terminal: session.terminal,
            terminalApp: session.terminalApp ?? .unknown,
            workingDirectory: session.workingDirectory
        )
        let outcome = focusCoordinator.focus(target: target)
        switch outcome {
        case let .focused(destination):
            lastStatusBanner = "Focused \(destination)"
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

/// Compact floating corner strip showing up to 6 perched 8-bit characters + overflow badge.
struct FloatingPerchStripView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if model.snapshot.sessions.isEmpty {
                PixelSpriteView(characterId: "owl", animationState: .sleeping, reduceMotion: reduceMotion, size: 24)
                Text("Quiet perch")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.snapshot.sessions.prefix(6), id: \.id) { session in
                    Button {
                        model.focus(session: session)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            PixelSpriteView(
                                characterId: session.characterId,
                                animationState: session.animationState,
                                reduceMotion: reduceMotion,
                                size: 26
                            )
                            if session.needsAttention {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 7, height: 7)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help("\(session.projectName) (\(session.provider.displayName)) — \(session.digestSummary)")
                    .accessibilityLabel(session.accessibleStatusLabel)
                }
                if model.snapshot.sessions.count > 6 {
                    Text("+\(model.snapshot.sessions.count - 6)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                model.showFloatingPerch = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Hide floating perch")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
    }
}

struct SessionPopoverView: View {
    @ObservedObject var model: ShelfViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Pixel Perch")
                    .font(.headline)
                Spacer()
                if model.snapshot.pendingApprovalCount > 0 {
                    Text("\(model.snapshot.pendingApprovalCount) needs input")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.2))
                        .clipShape(Capsule())
                }
            }

            if model.snapshot.listOrder.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Waiting for first session")
                        .font(.subheadline.weight(.medium))
                    Text("Open Claude Code, Codex CLI, or Antigravity in your terminal or IDE. Sessions appear automatically without stealing focus.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(model.connectionReports, id: \.agent) { report in
                        HStack(spacing: 6) {
                            Image(systemName: report.status == .connected ? "checkmark.circle.fill" : (report.status == .malformedConfig ? "exclamationmark.triangle.fill" : "circle"))
                                .foregroundStyle(report.status == .connected ? .green : (report.status == .malformedConfig ? .orange : .secondary))
                                .font(.caption)
                            Text(report.agent.displayName)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(report.status == .connected ? "Connected" : (report.detectedOnSystem ? "Detected" : "Not found"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button("Connect Detected Agents") {
                        model.connectDetectedAgents()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.snapshot.listOrder, id: \.id) { session in
                            Button {
                                model.selectedSessionId = session.id
                                model.focus(session: session)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    PixelSpriteView(
                                        characterId: session.characterId,
                                        animationState: session.animationState,
                                        reduceMotion: reduceMotion,
                                        size: 24
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(session.projectName)
                                                .font(.subheadline.weight(.semibold))
                                            Text(session.provider.displayName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            if session.needsAttention {
                                                Circle()
                                                    .fill(Color.orange)
                                                    .frame(width: 7, height: 7)
                                                    .accessibilityLabel("Awaiting input")
                                            }
                                        }
                                        Text(session.digestSummary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    if !session.focusAvailable {
                                        Text("No focus")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(6)
                                .background(model.selectedSessionId == session.id ? Color.accentColor.opacity(0.14) : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(session.accessibleStatusLabel)
                        }
                    }
                }
                .frame(maxHeight: 320)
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
                Spacer()
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 350)
        .focusable()
        .onKeyPress(.upArrow) {
            model.moveSelection(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            model.moveSelection(delta: 1)
            return .handled
        }
        .onKeyPress(.return) {
            model.focusSelected()
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.snapshot.sessions.count)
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
