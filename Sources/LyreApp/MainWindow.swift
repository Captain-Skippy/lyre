import AVFoundation
import LyreCore
import ServiceManagement
import SwiftUI

/// Lyre's one window: what the user touches and nothing else. Recent dictations, the
/// dictionary, a few settings. Problems appear as one banner; otherwise it stays quiet.
@MainActor
final class AppModel: ObservableObject {
    enum Tab: String, CaseIterable { case home = "Home", dictionary = "Dictionary", settings = "Settings" }

    @Published var tab: Tab = .home
    @Published var recent: [HistoryEntry] = []
    @Published var proposals: [CorrectionDetector.Proposal] = []
    @Published var words: [DictionaryEntry] = []
    @Published var snippets: [Snippet] = []
    @Published var settings: LyreSettings
    @Published var devices: [AudioCapture.InputDevice] = []
    @Published var problem: String?
    @Published var problemAction: (() -> Void)?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    let controller: DictationController
    var openRecorder: () -> Void = {}
    private var timer: Timer?
    private var historyChanges = -1

    init(controller: DictationController) {
        self.controller = controller
        settings = controller.settings
        reloadDictionary()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        // Every dictation still kept (historyDays), reread only after the store changed.
        if controller.history.changes != historyChanges || recent.isEmpty {
            historyChanges = controller.history.changes
            let r = controller.history.recent(limit: .max)
            if r != recent { recent = r }
        }
        if controller.proposals != proposals { proposals = controller.proposals }
        let d = AudioCapture.inputDevices()
        if d != devices { devices = d }
        // One problem at a time, in the order that matters.
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            setProblem("Lyre needs the microphone to hear you.", "Allow") {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                else { Self.openPrivacy("Privacy_Microphone") }
            }
        } else if !AXIsProcessTrusted() {
            setProblem("Lyre needs Accessibility to type for you.", "Allow") {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                Self.openPrivacy("Privacy_Accessibility")
            }
        } else if !controller.tap.installed {
            setProblem("Lyre can't see the fn key yet.", "Allow") {
                _ = CGRequestListenEventAccess()
                Self.openPrivacy("Privacy_ListenEvent")
            }
        } else if controller.status.hasPrefix("Model load failed") {
            setProblem("Lyre couldn't start its speech engine.", "Try again") { [weak self] in
                Task { await self?.controller.loadModels() }
            }
        } else if !controller.ready {
            setProblem("Getting ready…", nil, nil)
        } else if problem != nil {
            problem = nil
            problemAction = nil
        }
    }

    /// Previews hold their sample data still.
    func stopRefreshing() { timer?.invalidate() }

    private var problemButton: String?
    var problemButtonTitle: String? { problemButton }

    private func setProblem(_ text: String, _ button: String?, _ action: (() -> Void)?) {
        if problem != text { problem = text; problemButton = button; problemAction = action }
    }

    static func openPrivacy(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    // MARK: Dictionary

    func reloadDictionary() {
        let (d, s) = DictionaryFile.load()
        words = d.entries.sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
        snippets = s.sorted { $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending }
    }

    func saveWord(original: String?, term: String, sounds: [String]) {
        var (d, s) = DictionaryFile.load()
        if let o = original, PersonalDictionary.fold(o) != PersonalDictionary.fold(term) { d.remove(term: o) }
        d.replace(DictionaryEntry(term: term, sounds: sounds, source: .manual))
        commit(d, s)
    }

    func deleteWord(_ term: String) {
        var (d, s) = DictionaryFile.load()
        d.remove(term: term)
        commit(d, s)
    }

    func saveSnippet(original: String?, trigger: String, expansion: String) {
        var (d, s) = DictionaryFile.load()
        s.removeAll { $0.trigger.lowercased() == (original ?? trigger).lowercased() || $0.trigger.lowercased() == trigger.lowercased() }
        s.append(Snippet(trigger: trigger, expansion: expansion))
        commit(d, s)
    }

    func deleteSnippet(_ trigger: String) {
        var (d, s) = DictionaryFile.load()
        s.removeAll { $0.trigger == trigger }
        commit(d, s)
    }

    private func commit(_ d: PersonalDictionary, _ s: [Snippet]) {
        try? DictionaryFile.save(d, s)
        controller.reloadDictionary()
        reloadDictionary()
    }

    func accept(_ p: CorrectionDetector.Proposal) { controller.accept(p); reloadDictionary(); refresh() }
    func dismiss(_ p: CorrectionDetector.Proposal) { controller.dismiss(p); refresh() }

    // MARK: Settings

    func update(_ change: (inout LyreSettings) -> Void) {
        change(&settings)
        try? settings.save()
        controller.update(settings)
    }

    func setLaunchAtLogin(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "launchAtLogin")  // the choice; main.swift keeps macOS to it
        if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    static func appName(_ bundleID: String?) -> String? {
        guard let id = bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

// MARK: - Design system

/// One spacing scale, one set of radii, one accent: everything in the window and the HUD uses these.
enum Space {
    static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24
}

enum Radius {
    static let card: CGFloat = 12, control: CGFloat = 8, key: CGFloat = 5
}

/// The look: always dark. A black ground, very dark grey cards with hairline edges, and one accent,
/// the icon's warm ivory, for text, the chosen tab and the one filled button on a screen. Colour
/// otherwise only carries meaning: amber for something to look at, red for recording and deleting.
enum Theme {
    private static func hex(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255, opacity: a)
    }

    static let ground = hex(0x000000)
    static let surface = hex(0x121211)      // cards, rows, fields
    static let raised = hex(0x1C1C1A)       // sheets
    static let mist = hex(0x1E1D1B)         // quiet fills: the chosen tab, keycaps, plain buttons
    static let hairline = hex(0x262522)     // separators and card edges
    static let ivory = hex(0xF4EDDF)        // the one accent, and body text: 18.6:1 on black
    static let quiet = hex(0x8E8A82)        // secondary text: 6.0:1 on black
    static let faint = hex(0x5F5B54)        // idle symbols and timestamps, never body text
    static let onIvory = Color.black
    static let amber = hex(0xFFB04F)        // a problem to act on; Rewrite in the HUD
    static let danger = hex(0xFF453A)       // recording, delete

    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let strong = Font.system(size: 13, weight: .medium)
    static let caption = Font.system(size: 11)
    /// Section labels: small, tracked capitals.
    static let label = Font.system(size: 10.5, weight: .semibold)
}

struct CardBackground: ViewModifier {
    var padding: CGFloat = Space.l
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Theme.hairline))
    }
}

extension View {
    func card(padding: CGFloat = Space.l) -> some View { modifier(CardBackground(padding: padding)) }
}

/// A separator inside a card.
struct Hairline: View {
    var inset: CGFloat = Space.l
    var body: some View { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, inset) }
}

/// A label over a group of cards, with an optional note on the right.
struct SectionHeader: View {
    let title: String
    var note: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased()).font(Theme.label).tracking(0.8).foregroundStyle(Theme.quiet)
            Spacer()
            if let note { Text(note).font(Theme.caption).foregroundStyle(Theme.faint) }
        }
        .padding(.horizontal, Space.xs)
    }
}

/// A key drawn as a key.
struct Keycap: View {
    let label: String
    var body: some View {
        Text(label)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Theme.ivory)
            .padding(.horizontal, 6)
            .frame(minWidth: 20, minHeight: 19)
            .background(RoundedRectangle(cornerRadius: Radius.key, style: .continuous).fill(Theme.mist))
            .overlay(RoundedRectangle(cornerRadius: Radius.key, style: .continuous).strokeBorder(Theme.hairline))
    }
}

/// The one filled button on a screen: ivory, black text.
struct FilledButton: ButtonStyle {
    var small = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 11 : 12, weight: .semibold))
            .foregroundStyle(Theme.onIvory)
            .padding(.horizontal, small ? 10 : 14)
            .frame(height: small ? 22 : 26)
            .background(Capsule().fill(Theme.ivory))
            .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

/// Every other button: a quiet capsule.
struct QuietButton: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: small ? 11 : 12, weight: .medium))
            .foregroundStyle(Theme.ivory)
            .padding(.horizontal, small ? 10 : 14)
            .frame(height: small ? 22 : 26)
            .background(Capsule().fill(Theme.mist))
            .overlay(Capsule().strokeBorder(Theme.hairline))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// A choice among a few: the chosen one in ivory on a quiet capsule, the others grey.
struct Tabs<Value: Hashable>: View {
    let items: [(Value, String)]
    @Binding var selection: Value
    var small = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, title in
                let on = value == selection
                Button { selection = value } label: {
                    Text(title)
                        .font(.system(size: small ? 12 : 13, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Theme.ivory : Theme.quiet)
                        .padding(.horizontal, small ? 10 : 14)
                        .frame(height: small ? 24 : 28)
                        .background(Capsule().fill(on ? Theme.mist : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// A switch in the app's two tones: ivory when on.
struct IvorySwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Capsule().fill(on ? Theme.ivory : Theme.mist)
            .overlay(Capsule().strokeBorder(on ? .clear : Theme.hairline))
            .frame(width: 34, height: 20)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(on ? Theme.onIvory : Theme.quiet).frame(width: 14, height: 14).padding(3)
            }
            .contentShape(Capsule())
            .onTapGesture { withAnimation(.snappy(duration: 0.16)) { configuration.isOn.toggle() } }
    }
}

/// A text field on a card-coloured well.
struct WellField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain).font(Theme.body).foregroundStyle(Theme.ivory)
            .padding(.horizontal, Space.s)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Theme.hairline))
    }
}

extension View {
    func well() -> some View { modifier(WellField()) }
}

// MARK: - Window

extension HotkeyChoice {
    /// The dictation key as it is printed on the keyboard.
    var keycap: String {
        switch self {
        case .fn: "fn"
        case .rightOption: "right \u{2325}"
        case .rightCommand: "right \u{2318}"
        case .rightControl: "right \u{2303}"
        case .rightShift: "right \u{21E7}"
        }
    }
}

struct MainView: View {
    @ObservedObject var m: AppModel

    var body: some View {
        VStack(spacing: 0) {
            // The tabs sit in the title bar's row, clear of the traffic lights.
            Tabs(items: AppModel.Tab.allCases.map { ($0, $0.rawValue) }, selection: $m.tab)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
            Group {
                switch m.tab {
                case .home: HomeView(m: m)
                case .dictionary: DictionaryView(m: m)
                case .settings: SettingsPane(m: m)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 480, height: 600)
        .background(Theme.ground)
        .foregroundStyle(Theme.ivory)
        .tint(Theme.ivory)
        .preferredColorScheme(.dark)
    }
}

struct Banner: View {
    @ObservedObject var m: AppModel
    var body: some View {
        if let p = m.problem {
            let waiting = m.problemAction == nil
            HStack(spacing: Space.m) {
                if waiting { ProgressView().controlSize(.small).frame(width: 20, height: 20) } else {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 14)).foregroundStyle(Theme.amber)
                        .frame(width: 20, height: 20)
                }
                Text(p).font(Theme.strong).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.s)
                if let a = m.problemAction, let t = m.problemButtonTitle {
                    Button(t, action: a).buttonStyle(FilledButton())
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.m)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(waiting ? Theme.hairline : Theme.amber.opacity(0.45)))
        }
    }
}

// MARK: Home

/// How to use it, said once at the top of Home: the key, and the two things it also does.
struct Hero: View {
    let key: String
    var body: some View {
        HStack(alignment: .center, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.m) {
                HStack(spacing: Space.s) {
                    Text("Hold")
                    Keycap(label: key)
                    Text("and speak")
                }
                .font(.system(size: 22, weight: .semibold))
                HStack(spacing: Space.l) {
                    hint([key, "space"], "Hands-free")
                    hint(["esc"], "Cancel")
                }
            }
            Spacer(minLength: 0)
            Mark().foregroundStyle(Theme.ivory).frame(width: 52, height: 52)
        }
        .padding(.horizontal, Space.xs)
    }

    private func hint(_ keys: [String], _ text: String) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) { ForEach(keys, id: \.self) { Keycap(label: $0) } }
            Text(text).font(.system(size: 12)).foregroundStyle(Theme.quiet)
        }
        .fixedSize()
    }
}

struct HomeView: View {
    @ObservedObject var m: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                Hero(key: m.settings.dictationKey.keycap)
                Banner(m: m)
                if !m.proposals.isEmpty {
                    VStack(alignment: .leading, spacing: Space.s) {
                        SectionHeader(title: "Learned from your edits")
                        VStack(spacing: 0) {
                            ForEach(Array(m.proposals.enumerated()), id: \.element) { i, p in
                                if i > 0 { Hairline() }
                                ProposalRow(p: p, add: { m.accept(p) }, dismiss: { m.dismiss(p) })
                            }
                        }
                        .card(padding: 0)
                    }
                }
                if m.recent.isEmpty {
                    EmptyRecent(key: m.settings.dictationKey.keycap, days: m.settings.historyDays)
                } else {
                    LazyVStack(alignment: .leading, spacing: Space.xl) {
                        ForEach(RecentDay.group(m.recent)) { day in
                            VStack(alignment: .leading, spacing: Space.s) {
                                SectionHeader(title: day.title)
                                VStack(spacing: 0) {
                                    ForEach(Array(day.entries.enumerated()), id: \.element.id) { i, e in
                                        if i > 0 { Hairline() }
                                        RecentRow(e: e, copy: { m.controller.copy(e) }, insert: { NSApp.hide(nil); m.controller.reinsert(e) })
                                    }
                                }
                                .card(padding: 0)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
        }
        .scrollIndicators(.never)
    }
}

struct ProposalRow: View {
    let p: CorrectionDetector.Proposal
    let add: () -> Void
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text(p.heard).strikethrough(color: Theme.faint).foregroundStyle(Theme.quiet)
                Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.faint)
                Text(p.corrected).fontWeight(.semibold)
            }
            .font(Theme.body)
            .lineLimit(1)
            Spacer(minLength: Space.s)
            Button("Add to dictionary", action: add).buttonStyle(QuietButton(small: true))
            IconButton(symbol: "xmark", help: "Dismiss", action: dismiss)
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.m)
        .padding(.vertical, Space.m)
    }
}

struct RecentRow: View {
    let e: HistoryEntry
    let copy: () -> Void
    let insert: () -> Void
    @State private var copied = false
    @State private var hover = false
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.unitsStyle = .full; return f }()

    private var appIcon: NSImage? {
        guard let id = e.app, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(e.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(Theme.body).lineSpacing(3).lineLimit(5).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if let icon = appIcon { Image(nsImage: icon).resizable().frame(width: 14, height: 14) }
                Text(AppModel.appName(e.app) ?? "Unknown app").font(Theme.caption).foregroundStyle(Theme.quiet)
                Text(Self.rel.localizedString(for: e.at, relativeTo: Date())).font(Theme.caption).foregroundStyle(Theme.faint)
                Spacer(minLength: Space.s)
                HStack(spacing: 2) {
                    IconButton(symbol: copied ? "checkmark" : "doc.on.doc", help: "Copy", tint: copied ? Theme.ivory : nil) {
                        copy()
                        withAnimation(.snappy) { copied = true }
                        Task { try? await Task.sleep(for: .seconds(1.4)); withAnimation(.snappy) { copied = false } }
                    }
                    IconButton(symbol: "text.insert", help: "Type it again into the app you were in", label: "Insert", action: insert)
                }
                .foregroundStyle(hover ? Theme.ivory : Theme.faint)
            }
        }
        .padding(.leading, Space.l)
        .padding(.trailing, Space.m)
        .padding(.top, Space.m)
        .padding(.bottom, Space.s)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .contextMenu { Button("Copy", action: copy); Button("Insert", action: insert) }
    }
}

/// Recent dictations by local calendar day, newest first: "Today", "Yesterday", then dates.
struct RecentDay: Identifiable {
    let id: Date
    let title: String
    let entries: [HistoryEntry]
    let isFirst: Bool

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEE MMMd")
        return f
    }()

    static func group(_ entries: [HistoryEntry], calendar: Calendar = .current) -> [RecentDay] {
        var days: [(Date, [HistoryEntry])] = []
        for e in entries {
            let d = calendar.startOfDay(for: e.at)
            if days.last?.0 == d { days[days.count - 1].1.append(e) } else { days.append((d, [e])) }
        }
        return days.enumerated().map { i, day in
            let title = calendar.isDateInToday(day.0) ? "Today"
                : calendar.isDateInYesterday(day.0) ? "Yesterday" : dateFormat.string(from: day.0)
            return RecentDay(id: day.0, title: title, entries: day.1, isFirst: i == 0)
        }
    }
}

struct EmptyRecent: View {
    let key: String
    let days: Int
    var body: some View {
        VStack(spacing: Space.s) {
            Mark().foregroundStyle(Theme.faint).frame(width: 48, height: 48).padding(.bottom, Space.xs)
            Text("Nothing dictated yet").font(Theme.strong)
            Text("Your dictations from the last \(days) days appear here.")
                .font(Theme.caption).foregroundStyle(Theme.quiet).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}

// MARK: Dictionary

struct DictionaryView: View {
    @ObservedObject var m: AppModel
    enum Kind: String, CaseIterable { case words = "Words", snippets = "Snippets" }
    @State private var kind: Kind = .words
    @State private var search = ""
    @State private var editingWord: DictionaryEntry?
    @State private var editingSnippet: Snippet?
    @State private var addingWord = false
    @State private var addingSnippet = false

    private var words: [DictionaryEntry] { m.words.filter { search.isEmpty || $0.term.localizedCaseInsensitiveContains(search) } }
    private var snippets: [Snippet] {
        m.snippets.filter { search.isEmpty || $0.trigger.localizedCaseInsensitiveContains(search) || $0.expansion.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                SearchField(text: $search)
                Button { if kind == .words { addingWord = true } else { addingSnippet = true } } label: {
                    Label(kind == .words ? "Add word" : "Add snippet", systemImage: "plus")
                }
                .buttonStyle(FilledButton())
            }
            HStack(alignment: .center) {
                Tabs(items: [(Kind.words, "Words \(m.words.count)"), (Kind.snippets, "Snippets \(m.snippets.count)")], selection: $kind, small: true)
                    .padding(.leading, -6)
                Spacer(minLength: Space.s)
                Text(kind == .words ? "Spelled your way, every time." : "Say the phrase, get the text.")
                    .font(Theme.caption).foregroundStyle(Theme.faint)
                    .padding(.trailing, Space.xs)
            }
            list
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.s)
        .padding(.bottom, Space.xl)
        .sheet(isPresented: $addingWord) { WordEditor(m: m, original: nil) }
        .sheet(item: $editingWord) { w in WordEditor(m: m, original: w) }
        .sheet(isPresented: $addingSnippet) { SnippetEditor(m: m, original: nil) }
        .sheet(item: $editingSnippet) { s in SnippetEditor(m: m, original: s) }
    }

    @ViewBuilder private var list: some View {
        let empty = kind == .words ? words.isEmpty : snippets.isEmpty
        if empty {
            VStack(spacing: Space.xs) {
                Text(!search.isEmpty ? "No matches for \u{201C}\(search)\u{201D}" : kind == .words ? "No words yet" : "No snippets yet")
                    .font(Theme.strong)
                if search.isEmpty {
                    Text(kind == .words ? "Add a name Lyre gets wrong, with the ways it mishears it."
                                        : "Add a phrase like \u{201C}my email\u{201D} and the text it stands for.")
                        .font(Theme.caption).foregroundStyle(Theme.quiet).multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if kind == .words {
                        ForEach(Array(words.enumerated()), id: \.element.term) { i, w in
                            Row(title: w.term, subtitle: w.sounds.isEmpty ? nil : "Heard as " + w.sounds.joined(separator: ", "),
                                divider: i > 0, edit: { editingWord = w }, delete: { m.deleteWord(w.term) })
                        }
                    } else {
                        ForEach(Array(snippets.enumerated()), id: \.element.trigger) { i, s in
                            Row(title: "\u{201C}\(s.trigger)\u{201D}", subtitle: s.expansion.replacingOccurrences(of: "\n", with: " "),
                                divider: i > 0, edit: { editingSnippet = s }, delete: { m.deleteSnippet(s.trigger) })
                        }
                    }
                }
            }
            .scrollIndicators(.automatic)
            .frame(maxHeight: .infinity)
            .card(padding: 0)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
    }

    struct Row: View {
        let title: String
        let subtitle: String?
        let divider: Bool
        let edit: () -> Void
        let delete: () -> Void
        @State private var hover = false
        var body: some View {
            HStack(spacing: Space.s) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Theme.strong).lineLimit(1)
                    if let s = subtitle { Text(s).font(Theme.caption).foregroundStyle(Theme.quiet).lineLimit(1) }
                }
                Spacer(minLength: Space.s)
                HStack(spacing: 2) {
                    IconButton(symbol: "pencil", help: "Edit", action: edit)
                    IconButton(symbol: "trash", help: "Delete", action: delete)
                }
                .foregroundStyle(Theme.quiet)
                .opacity(hover ? 1 : 0)
            }
            .padding(.leading, Space.l)
            .padding(.trailing, Space.m)
            .padding(.vertical, Space.s)
            .frame(minHeight: 46)
            .background(hover ? Theme.mist : .clear)
            .overlay(alignment: .top) { if divider { Hairline() } }
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture(count: 2, perform: edit)
            .contextMenu { Button("Edit", action: edit); Button("Delete", role: .destructive, action: delete) }
        }
    }
}

/// A symbol that is a button. It takes the colour around it unless `tint` is given.
struct IconButton: View {
    let symbol: String
    let help: String
    var label: String?
    var tint: Color?
    let action: () -> Void
    var body: some View {
        let button = Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(label ?? help)
        if let tint { button.foregroundStyle(tint) } else { button }
    }
}

struct SearchField: View {
    @Binding var text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.quiet)
            TextField("Search", text: $text).textFieldStyle(.plain).font(Theme.body)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.faint) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Capsule().fill(Theme.surface))
        .overlay(Capsule().strokeBorder(Theme.hairline))
    }
}

extension DictionaryEntry: Identifiable { public var id: String { term } }
extension Snippet: Identifiable { public var id: String { trigger } }

/// The shared frame of the word and snippet sheets.
struct EditorSheet<Fields: View>: View {
    let title: String
    let canSave: Bool
    let save: () -> Void
    @ViewBuilder let fields: Fields
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text(title).font(Theme.title)
            fields
            HStack(spacing: Space.s) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(QuietButton())
                Button("Save") { save(); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(FilledButton()).disabled(!canSave)
            }
            .padding(.top, Space.xs)
        }
        .padding(Space.xl)
        .frame(width: 380)
        .background(Theme.raised)
        .foregroundStyle(Theme.ivory)
        .tint(Theme.ivory)
        .preferredColorScheme(.dark)
    }
}

struct Field<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(Theme.caption).foregroundStyle(Theme.quiet)
            content
        }
    }
}

struct WordEditor: View {
    @ObservedObject var m: AppModel
    let original: DictionaryEntry?
    @State private var term = ""
    @State private var sounds = ""

    var body: some View {
        EditorSheet(title: original == nil ? "Add a word" : "Edit word",
                    canSave: !term.trimmingCharacters(in: .whitespaces).isEmpty,
                    save: {
                        m.saveWord(original: original?.term, term: term.trimmingCharacters(in: .whitespaces),
                                   sounds: sounds.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                    }) {
            Field(label: "Spelling") { TextField("Kai Merrow", text: $term).well() }
            Field(label: "Sometimes heard as (optional, comma separated)") {
                TextField("kai marrow, kai mero", text: $sounds).well()
            }
        }
        .onAppear { term = original?.term ?? ""; sounds = original?.sounds.joined(separator: ", ") ?? "" }
    }
}

struct SnippetEditor: View {
    @ObservedObject var m: AppModel
    let original: Snippet?
    @State private var trigger = ""
    @State private var expansion = ""

    var body: some View {
        EditorSheet(title: original == nil ? "Add a snippet" : "Edit snippet",
                    canSave: !trigger.trimmingCharacters(in: .whitespaces).isEmpty && !expansion.isEmpty,
                    save: { m.saveSnippet(original: original?.trigger, trigger: trigger.trimmingCharacters(in: .whitespaces), expansion: expansion) }) {
            Field(label: "When I say") { TextField("my email", text: $trigger).well() }
            Field(label: "Type this") {
                TextEditor(text: $expansion).font(Theme.body).scrollContentBackground(.hidden)
                    .padding(Space.xs)
                    .frame(height: 96)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Theme.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Theme.hairline))
            }
        }
        .onAppear { trigger = original?.trigger ?? ""; expansion = original?.expansion ?? "" }
    }
}

// MARK: Settings

struct SettingsPane: View {
    @ObservedObject var m: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    VStack(alignment: .leading, spacing: Space.s) {
                        SectionHeader(title: "Microphone")
                        VStack(alignment: .leading, spacing: 0) {
                            SettingRow(title: "Input",
                                       detail: "Automatic uses the Mac's built-in microphone, so AirPods stay in music mode; a headset or external mic only when the Mac has none. Choosing AirPods puts them in call mode, where music drops out briefly whenever a sound starts or stops.") {
                                Picker("Microphone", selection: Binding(get: { m.settings.microphone }, set: { v in m.update { $0.microphone = v } })) {
                                    Text("Automatic").tag("automatic")
                                    Text("Built-in microphone").tag("builtin")
                                    let others = m.devices.filter { !$0.builtIn }
                                    if !others.isEmpty { Divider() }
                                    ForEach(others) { d in Text(d.name).tag(d.uid) }
                                }
                                .labelsHidden().fixedSize()
                            }
                            Hairline()
                            SettingRow(title: "Keep the microphone warm",
                                       detail: "Stays on for 10 minutes after dictating, so the next dictation starts instantly and catches words said as you press the key. The orange mic dot shows while it is on.") {
                                Switch(isOn: Binding(get: { m.settings.warmMicMinutes > 0 }, set: { v in m.update { $0.warmMicMinutes = v ? 10 : 0 } }))
                            }
                        }
                        .card(padding: 0)
                    }
                    VStack(alignment: .leading, spacing: Space.s) {
                        SectionHeader(title: "General")
                        VStack(alignment: .leading, spacing: 0) {
                            SettingRow(title: "Sounds when recording starts and stops", detail: "Played in headphones only.") {
                                Switch(isOn: Binding(get: { m.settings.sounds }, set: { v in m.update { $0.sounds = v } }))
                            }
                            Hairline()
                            SettingRow(title: "Open Lyre at login") {
                                Switch(isOn: Binding(get: { m.launchAtLogin }, set: { m.setLaunchAtLogin($0) }))
                            }
                        }
                        .card(padding: 0)
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.s)
                .padding(.bottom, Space.l)
            }
            .scrollIndicators(.never)
            HStack {
                Text("Lyre \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                    .font(Theme.caption).foregroundStyle(Theme.faint)
                Spacer()
                Button("Quit Lyre") { NSApp.terminate(nil) }.buttonStyle(QuietButton())
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.l)
        }
    }
}

struct SettingRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let control: Control
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Space.l) {
                Text(title).font(Theme.body)
                Spacer(minLength: 0)
                control
            }
            if let detail {
                Text(detail).font(Theme.caption).foregroundStyle(Theme.quiet).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 48)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(minHeight: 46)
    }
}

struct Switch: View {
    @Binding var isOn: Bool
    var body: some View {
        Toggle("", isOn: $isOn).labelsHidden().toggleStyle(IvorySwitch())
    }
}

// MARK: - Design previews

/// `Lyre --snapshot DIR`: render each tab of the window and each HUD phase to PNG and exit
/// (for design review).
@MainActor func snapshot(to dir: String) {
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let model = AppModel(controller: DictationController())
    model.stopRefreshing()
    func sample(_ problem: Bool) {
        model.recent = [HistoryEntry(at: Date().addingTimeInterval(-90), app: "com.apple.Terminal", raw: "",
                                     text: "Can you check the README and make sure the install steps still work?", inserted: true),
                        HistoryEntry(at: Date().addingTimeInterval(-600), app: "com.apple.MobileSMS", raw: "",
                                     text: "Running 10 min late, save me a seat", inserted: true),
                        HistoryEntry(at: Date().addingTimeInterval(-86_400 - 3600), app: "com.apple.mail", raw: "",
                                     text: "Thanks, I'll send the draft over tonight.", inserted: true)]
        model.proposals = [CorrectionDetector.Proposal(heard: "Sara", corrected: "Sarah"),
                           CorrectionDetector.Proposal(heard: "kai marrow", corrected: "Kai Merrow")]
        model.words = [DictionaryEntry(term: "Kai Merrow", sounds: ["kai marrow", "kai mero"], source: .manual),
                       DictionaryEntry(term: "Lyre", sounds: [], source: .manual),
                       DictionaryEntry(term: "Tailscale", sounds: ["tail scale"], source: .manual),
                       DictionaryEntry(term: "Qwen", sounds: ["quen", "gwen"], source: .manual)]
        model.snippets = [Snippet(trigger: "my email", expansion: "sam@example.com"),
                          Snippet(trigger: "sign off", expansion: "Thanks,\nSam")]
        if problem { model.problem = "Lyre needs Accessibility to type for you."; model.problemAction = {} } else { model.problem = nil; model.problemAction = nil }
    }
    func render(_ view: NSView, _ size: NSSize, _ name: String, chrome: Bool = true) {
        view.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: view.frame, styleMask: chrome ? [.titled, .closable, .miniaturizable, .fullSizeContentView] : [.borderless], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let frame = chrome ? view.superview ?? view : view // the window frame, with its traffic lights
        guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
    let size = NSSize(width: 480, height: 600)
    for tab in AppModel.Tab.allCases {
        sample(false)
        model.tab = tab
        render(NSHostingView(rootView: MainView(m: model).environment(\.controlActiveState, .key)), size, tab.rawValue)
    }
    model.tab = .home
    sample(true)
    render(NSHostingView(rootView: MainView(m: model).environment(\.controlActiveState, .key)), size, "Home-problem")
    sample(false)
    model.recent = []; model.proposals = []
    render(NSHostingView(rootView: MainView(m: model)), size, "Home-empty")
    sample(false)
    let word = NSHostingView(rootView: WordEditor(m: model, original: model.words[0]).environment(\.controlActiveState, .key))
    render(word, word.fittingSize, "WordEditor", chrome: false)
    let snip = NSHostingView(rootView: SnippetEditor(m: model, original: model.snippets[1]).environment(\.controlActiveState, .key))
    render(snip, snip.fittingSize, "SnippetEditor", chrome: false)

    let phases: [(String, HUDModel.Phase)] = [("recording", .recording(handsFree: false, command: false)),
                                               ("handsfree", .recording(handsFree: true, command: false)),
                                               ("rewrite", .recording(handsFree: false, command: true)),
                                               ("rewrite-handsfree", .recording(handsFree: true, command: true)),
                                               ("control", .recording(handsFree: false, command: false, control: true)),
                                               ("control-handsfree", .recording(handsFree: true, command: false, control: true)),
                                               ("processing", .processing),
                                               ("message", .message("Learned \u{201C}Sarah\u{201D}. Open Lyre to add it.")),
                                               ("message-long", .message(String(repeating: "A very long message that keeps going ", count: 4)))]
    for (name, phase) in phases {
        let hud = HUDModel()
        hud.phase = phase
        for (i, v) in [0.2, 0.5, 0.8, 0.6, 0.9, 0.4, 0.7, 1.0, 0.5, 0.3, 0.6, 0.45, 0.25, 0.1].enumerated() { hud.levels[i] = v }
        // Over a light page and a dark one: the pill has to hold on both.
        for dark in [false, true] {
            let backdrop = ZStack {
                LinearGradient(colors: dark ? [Color(white: 0.12), Color(white: 0.2)] : [Color(white: 0.97), Color(red: 0.85, green: 0.9, blue: 0.95)],
                               startPoint: .top, endPoint: .bottom)
                HUDView(model: hud)
            }
            render(NSHostingView(rootView: backdrop), HUDController.size, "HUD-\(name)-\(dark ? "dark" : "light")", chrome: false)
        }
    }
}
