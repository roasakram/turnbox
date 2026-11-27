// Turnbox: a native corner card when a Claude Code session finishes and waits on you.
// The turnbox mod writes ~/.claude/turnbox/cards/<session>.json; this app draws one card
// per session in the top-right corner and writes ~/.claude/turnbox/replies/<session>.json
// when you answer, which the mod sends into that session as the next prompt.

import AppKit
import Combine
import SwiftUI

// MARK: - Model

struct Card: Codable, Identifiable, Equatable {
    let sessionId: String
    var title: String
    var project: String
    var summary: String
    var options: [String]
    var createdAt: Double
    /// The desktop app's id for the session (local_…); absent for a terminal session.
    var hostSessionId: String?
    var id: String { sessionId }
}

/// Appends a line to ~/.claude/turnbox/debug.log (kept under 200 KB).
func trace(_ format: String, _ args: CVarArg...) {
    let url = Paths.base.appendingPathComponent("debug.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(String(format: format, arguments: args))\n"
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), size > 200_000 {
        try? FileManager.default.removeItem(at: url)
    }
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

enum Paths {
    static let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/turnbox")
    static let cards = base.appendingPathComponent("cards")
    static let replies = base.appendingPathComponent("replies")
}

let lifetime: Double = 30
let maxAge: Double = 24 * 3600
let maxVisible = 3
let cardWidth: CGFloat = 360
let panelInset: CGFloat = 12 // room around the cards for the shadow and the close button
let appear = Animation.spring(response: 0.42, dampingFraction: 0.86)

@MainActor
final class CardStore: ObservableObject {
    /// Every pending card: on screen, or faded and waiting behind the menu bar button.
    @Published private(set) var cards: [Card] = []
    /// Pending cards that faded out; the menu bar button brings them back.
    @Published private(set) var hidden: Set<String> = []
    var visible: [Card] { cards.filter { !hidden.contains($0.id) } }
    private var remaining: [String: Double] = [:]
    private var paused: Set<String> = []
    private var dismissed: [String: Double] = [:]
    private var source: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var ticks = 0

    init() {
        let fm = FileManager.default
        for dir in [Paths.base, Paths.cards, Paths.replies] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        watch()
        rescan()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func watch() {
        let fd = open(Paths.cards.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.rescan() } }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    func rescan() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.cards, includingPropertiesForKeys: nil)) ?? []
        var found: [Card] = []
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
            guard let data = try? Data(contentsOf: file), let card = try? JSONDecoder().decode(Card.self, from: data) else { continue }
            if let gone = dismissed[card.id], gone >= card.createdAt { continue }
            if Date().timeIntervalSince1970 * 1000 - card.createdAt > maxAge * 1000 {
                try? FileManager.default.removeItem(at: file) // a day-old card its session never cleared
                continue
            }
            found.append(card)
        }
        found.sort { $0.createdAt > $1.createdAt }
        var shown = hidden
        for card in found where cards.first(where: { $0.id == card.id }) != card {
            remaining[card.id] = lifetime // a new card, or a newer reply from the same session
            shown.remove(card.id)
        }
        let ids = Set(found.map(\.id))
        remaining = remaining.filter { ids.contains($0.key) }
        paused = paused.filter { ids.contains($0) }
        shown = shown.filter { ids.contains($0) }
        if found != cards || shown != hidden {
            withAnimation(appear) {
                cards = found
                hidden = shown
            }
        }
    }

    private func tick() {
        ticks += 1
        if ticks % 4 == 0 { rescan() } // safety net beside the folder watch
        for card in visible.prefix(maxVisible) where !paused.contains(card.id) {
            let left = (remaining[card.id] ?? lifetime) - 0.25
            remaining[card.id] = left
            if left <= 0 { hide(card.id) }
        }
    }

    /// Fades a card off screen; it stays pending behind the menu bar button.
    func hide(_ id: String) {
        trace("hide %@", id)
        paused.remove(id)
        withAnimation(appear) { _ = hidden.insert(id) }
    }

    func showAll() {
        trace("showAll %d cards, %d hidden", cards.count, hidden.count)
        for card in cards { remaining[card.id] = lifetime }
        withAnimation(appear) { hidden.removeAll() }
    }

    func hideAll() {
        paused.removeAll()
        withAnimation(appear) { hidden = Set(cards.map(\.id)) }
    }

    func clearAll() {
        trace("clearAll")
        for card in cards { dismiss(card.id) }
    }

    func setPaused(_ id: String, _ isPaused: Bool) {
        if isPaused { paused.insert(id) } else { paused.remove(id) }
    }

    func dismiss(_ id: String) {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        trace("dismiss %@", id)
        dismissed[id] = card.createdAt
        try? FileManager.default.removeItem(at: Paths.cards.appendingPathComponent("\(id).json"))
        paused.remove(id)
        remaining[id] = nil
        withAnimation(appear) {
            cards.removeAll { $0.id == id }
            hidden.remove(id)
        }
    }

    func send(_ card: Card, _ text: String) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return }
        let body: [String: Any] = ["sessionId": card.sessionId, "text": reply, "at": Date().timeIntervalSince1970 * 1000]
        if let data = try? JSONSerialization.data(withJSONObject: body) {
            let tmp = Paths.replies.appendingPathComponent(".\(card.sessionId).tmp")
            let dest = Paths.replies.appendingPathComponent("\(card.sessionId).json")
            if (try? data.write(to: tmp, options: .atomic)) != nil {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
                _ = rename(tmp.path, dest.path)
            }
        }
        dismiss(card.id)
    }
}

// MARK: - Claude app

enum Claude {
    static let url: URL? =
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop")
        ?? (FileManager.default.fileExists(atPath: "/Applications/Claude.app") ? URL(fileURLWithPath: "/Applications/Claude.app") : nil)

    static let icon: NSImage? = url.map { NSWorkspace.shared.icon(forFile: $0.path) }

    static func bringToFront() {
        guard let url else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Opens that session in the Claude app; just the app when the session isn't one of its own.
    static func open(_ card: Card) {
        if let id = card.hostSessionId,
           id.range(of: "^local_[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil,
           let link = URL(string: "claude://code/continue?session=\(id)&source=turnbox") {
            trace("open session %@", id)
            NSWorkspace.shared.open(link)
        } else {
            bringToFront()
        }
    }
}

// MARK: - Views

struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct StackView: View {
    @ObservedObject var store: CardStore
    let onHeight: (CGFloat) -> Void

    var body: some View {
        StackContent(store: store)
            .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
            .onPreferenceChange(HeightKey.self) { onHeight($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    }
}

/// The cards themselves, at their natural height: drawn by StackView, measured off screen.
struct StackContent: View {
    @ObservedObject var store: CardStore

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(store.visible.prefix(maxVisible)) { card in
                CardView(card: card, store: store)
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
                    ))
            }
            if store.visible.count > maxVisible {
                Text("+\(store.visible.count - maxVisible) more")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .modifier(Glass(radius: 12))
                    .transition(.opacity)
            }
        }
        .padding(panelInset)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CardView: View {
    let card: Card
    @ObservedObject var store: CardStore
    @State private var draft = ""
    @State private var isHovering = false
    @FocusState private var isFocused: Bool

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isPaused: Bool { isHovering || isFocused || !draft.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                header
                Text(card.summary)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture { openSession() }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens the session")

            if !card.options.isEmpty {
                Flow(spacing: 6) {
                    ForEach(card.options, id: \.self) { option in
                        Button(option) { store.send(card, option) }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.regular)
                            .accessibilityHint("Sends this reply")
                    }
                }
            }

            replyField
        }
        .padding(14)
        .frame(width: cardWidth, alignment: .leading)
        .modifier(Glass(radius: 22))
        .overlay(alignment: .topLeading) {
            if isHovering {
                Button { trace("close button %@", card.id); store.hide(card.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(.regularMaterial, in: Circle())
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .offset(x: -7, y: -7)
                .transition(.opacity)
                .accessibilityLabel("Hide")
                .help("Hide (stays in the menu bar)")
            }
        }
        .onHover { hovering in withAnimation(.easeOut(duration: 0.15)) { isHovering = hovering } }
        .onChange(of: isPaused, initial: true) { _, paused in store.setPaused(card.id, paused) }
        .onChange(of: card.createdAt) { _, _ in draft = "" }
        .onExitCommand { trace("escape %@", card.id); store.hide(card.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.title), \(card.project)")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = Claude.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "sparkle").foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(card.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(card.project)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(Self.ago(card.createdAt, now: context.date))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Button(action: openSession) {
                    HStack(spacing: 3) {
                        Text("Open Session")
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.09), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .help(card.hostSessionId == nil ? "Open Claude" : "Open this session in Claude")
                .accessibilityLabel("Open session \(card.title)")
            }
            .fixedSize()
        }
    }

    private func openSession() {
        Claude.open(card)
        store.hide(card.id)
    }

    private var replyField: some View {
        HStack(spacing: 6) {
            TextField("", text: $draft, prompt: Text("Reply…").foregroundStyle(.secondary), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...4)
                .focused($isFocused)
                .onSubmit(send)
                .accessibilityLabel("Reply to \(card.title)")
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(trimmed.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty)
            .keyboardShortcut(.return, modifiers: [])
            .accessibilityLabel("Send reply")
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(isFocused ? 0.9 : 0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: isFocused ? 1.5 : 0.5)
        )
        .animation(.easeOut(duration: 0.15), value: isFocused)
    }

    private func send() {
        guard !trimmed.isEmpty else { return }
        store.send(card, trimmed)
        draft = ""
    }

    static func ago(_ ms: Double, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince1970 - ms / 1000)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        return "\(Int(seconds / 3600))h ago"
    }
}

/// The system's Liquid Glass (NSGlassEffectView, macOS 26+) looked up at run time, since
/// the Command Line Tools SDK predates it; the popover material where it doesn't exist.
let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type

struct Glass: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if glassClass != nil {
            content
                .background(shape.fill(Tint.color))
                .background(GlassBackground(radius: radius))
                .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        } else {
            content
                .background(GlassBackground(radius: radius).clipShape(shape))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        }
    }
}

/// A see-through wash of the window colour between the glass and the text, so the card reads
/// the same whether it is active or not and over any background. Strength:
/// `defaults write io.github.roasakram.turnbox tintOpacity -float 0...0.9` (default 0.55).
enum Tint {
    static let opacity: Double = {
        let value = UserDefaults.standard.object(forKey: "tintOpacity") as? Double ?? 0.55
        return min(max(value, 0), 0.9)
    }()
    static let color = Color(nsColor: .windowBackgroundColor).opacity(opacity)
}

struct GlassBackground: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSView {
        if let glassClass {
            let view = glassClass.init(frame: .zero)
            view.setValue(radius, forKey: "cornerRadius")
            // How see-through the card is: `defaults write io.github.roasakram.turnbox glassStyle -int 0|1`
            // (0 regular, the default; 1 clear) and `glassOpacity -float 0.3...1`; read at launch.
            let prefs = UserDefaults.standard
            let style = prefs.object(forKey: "glassStyle") as? Int ?? 0
            if style != 0, view.responds(to: NSSelectorFromString("setStyle:")) { view.setValue(style, forKey: "style") }
            let opacity = prefs.object(forKey: "glassOpacity") as? Double ?? 1
            view.alphaValue = CGFloat(min(max(opacity, 0.3), 1))
            return view
        }
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Lays out the suggestion buttons left to right, wrapping to a new row when full.
struct Flow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Window

final class TurnPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: TurnPanel!
    private var host: NSHostingView<StackView>!
    private let store = CardStore()
    private var height: CGFloat = 0
    private var shrink: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()

    private var panelWidth: CGFloat { cardWidth + panelInset * 2 }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = TurnPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 10),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none

        host = NSHostingView(rootView: StackView(store: store) { [weak self] h in self?.fit(h) })
        host.sizingOptions = []
        panel.contentView = host

        Publishers.CombineLatest(store.$cards, store.$hidden)
            .map { cards, hidden in cards.contains { !hidden.contains($0.id) } }
            .removeDuplicates()
            .sink { [weak self] anyShown in self?.setShown(anyShown) }
            .store(in: &cancellables)

        setUpStatusItem()
        store.$cards
            .map(\.count)
            .removeDuplicates()
            .sink { [weak self] count in self?.updateStatus(count) }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.place() } }

        // `kill -USR1 <pid>` writes ~/.claude/turnbox/snapshot.png of the corner: a testing aid.
        signal(SIGUSR1, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.snapshot() } }
        usr1.resume()
        snapshotSource = usr1
        // `kill -USR2 <pid>` does what a click on the menu bar button does.
        signal(SIGUSR2, SIG_IGN)
        let usr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        usr2.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.toggleCards() }
        }
        usr2.resume()
        keySource = usr2
    }

    private var keySource: DispatchSourceSignal?

    private var snapshotSource: DispatchSourceSignal?

    // MARK: Menu bar button: the pending count; click shows or hides the cards, right-click for more.

    private var statusItem: NSStatusItem!

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        updateStatus(0)
    }

    private func updateStatus(_ count: Int) {
        guard let button = statusItem?.button else { return }
        let image = NSImage(systemSymbolName: count > 0 ? "text.bubble.fill" : "text.bubble", accessibilityDescription: "Turnbox")
        image?.isTemplate = true
        button.image = image
        button.title = count > 0 ? "\(count)" : ""
        button.toolTip = count == 1 ? "1 pending card" : "\(count) pending cards"
        button.setAccessibilityLabel(button.toolTip)
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        trace("status click type %d", Int(event?.type.rawValue ?? 0))
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu()
        } else {
            toggleCards()
        }
    }

    @objc private func toggleCards() {
        trace("toggle, %d visible, %d pending", store.visible.count, store.cards.count)
        if !store.visible.isEmpty { store.hideAll() } else { store.showAll() }
    }

    @objc private func clearCards() { store.clearAll() }

    @objc private func quit() { NSApp.terminate(nil) }

    private func showStatusMenu() {
        let menu = NSMenu()
        let toggle = menu.addItem(withTitle: store.visible.isEmpty ? "Show Cards" : "Hide Cards", action: #selector(toggleCards), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !store.cards.isEmpty
        let clear = menu.addItem(withTitle: "Clear All", action: #selector(clearCards), keyEquivalent: "")
        clear.target = self
        clear.isEnabled = !store.cards.isEmpty
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Turnbox", action: #selector(quit), keyEquivalent: "q").target = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func snapshot() {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage"),
              let screen = NSScreen.screens.first else { return }
        let create = unsafeBitCast(sym, to: CreateImage.self)
        let f = panel.frame
        // From the top of the screen, so the menu bar button is in the picture too.
        let bottom = panel.isVisible ? screen.frame.maxY - f.minY + 20 : 60
        let rect = CGRect(x: screen.frame.maxX - 700, y: 0, width: 700, height: bottom)
        // 1<<0 on-screen only; 1<<3 best resolution
        guard let image = create(rect, 1 << 0, 0, 1 << 3)?.takeRetainedValue() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: Paths.base.appendingPathComponent("snapshot.png"))
    }

    /// The window stays on screen from the first card on, so SwiftUI keeps drawing and animating;
    /// with no card showing it is a transparent strip that lets every click through.
    private func setShown(_ shown: Bool) {
        trace("setShown %d height %.0f", shown ? 1 : 0, height)
        if shown {
            panel.ignoresMouseEvents = false
            place()
            if !panel.isVisible { panel.orderFrontRegardless() }
            for delay in [0.0, 0.05, 0.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refit() }
            }
        } else {
            panel.ignoresMouseEvents = true
        }
    }

    private lazy var measurer = NSHostingController(rootView: StackContent(store: store))

    private func refit() {
        let measured = measurer.sizeThatFits(in: NSSize(width: panelWidth, height: 5000)).height
        trace("refit %.0f", measured)
        if measured > height { fit(measured) }
    }

    /// Grows at once; shrinks after the removal animation so nothing is clipped mid-fade.
    private func fit(_ newHeight: CGFloat) {
        guard newHeight > 0 else { return }
        shrink?.cancel()
        if newHeight >= height {
            height = newHeight
            place()
        } else {
            let work = DispatchWorkItem { [weak self] in
                self?.height = newHeight
                self?.place()
            }
            shrink = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    /// Top-right of the menu-bar screen, just under the menu bar, where banners sit.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let h = max(height, 10)
        let frame = NSRect(
            x: visible.maxX - panelWidth - 4,
            y: visible.maxY - h + panelInset - 6,
            width: panelWidth,
            height: h
        )
        panel.setFrame(frame, display: true)
    }
}

@main
enum TurnboxMain {
    static func main() {
        // One copy only: a second launch (login, launchd, the mod) finds the lock held and leaves.
        try? FileManager.default.createDirectory(at: Paths.base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(Paths.base.appendingPathComponent(".app.lock").path, O_CREAT | O_RDWR, 0o600)
        if lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0 { exit(0) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // TURNBOX_DOCK=1 gives it a Dock icon, for testing tools that only see regular apps.
        app.setActivationPolicy(ProcessInfo.processInfo.environment["TURNBOX_DOCK"] == "1" ? .regular : .accessory)
        app.run()
    }
}
