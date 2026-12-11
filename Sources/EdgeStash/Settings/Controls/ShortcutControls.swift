import AppKit
import EdgeStashLogic
import SwiftUI

// MARK: - System chord reference

/// Common chords that are valid to save but may already be in use.
enum SystemChordCatalog {
    struct Entry {
        let modifiers: UInt
        let keyCode: UInt16
        let label: String
    }

    /// Modifier glyphs in canonical order, shared with the chord field.
    private static let modifierGlyphs: [(String, NSEvent.ModifierFlags)] = [
        ("⌃", .control), ("⌥", .option), ("⇧", .shift), ("⌘", .command)
    ]

    static func glyphs(for modifiers: UInt) -> String {
        modifierGlyphs
            .filter { modifiers & $0.1.rawValue != 0 }
            .map(\.0)
            .joined()
    }

    /// The reference table, regrouped by what the chord does.
    private static let entries: [Entry] = {
        let cmd = NSEvent.ModifierFlags.command.rawValue
        let cmdShift = cmd | NSEvent.ModifierFlags.shift.rawValue
        let cmdOption = cmd | NSEvent.ModifierFlags.option.rawValue

        return [
            // Text editing
            Entry(modifiers: cmd, keyCode: 8, label: L10n.chordCopy),
            Entry(modifiers: cmd, keyCode: 9, label: L10n.chordPaste),
            Entry(modifiers: cmd, keyCode: 7, label: L10n.chordCut),
            Entry(modifiers: cmd, keyCode: 6, label: L10n.chordUndo),
            Entry(modifiers: cmdShift, keyCode: 6, label: L10n.chordRedo),
            Entry(modifiers: cmd, keyCode: 0, label: L10n.chordSelectAll),
            Entry(modifiers: cmd, keyCode: 3, label: L10n.chordFind),
            // Windows and apps
            Entry(modifiers: cmd, keyCode: 12, label: L10n.chordQuit),
            Entry(modifiers: cmd, keyCode: 13, label: L10n.chordClose),
            Entry(modifiers: cmd, keyCode: 4, label: L10n.chordHide),
            Entry(modifiers: cmd, keyCode: 46, label: L10n.chordMinimize),
            Entry(modifiers: cmd, keyCode: 50, label: L10n.chordSwitchWindow),
            Entry(modifiers: cmd, keyCode: 48, label: L10n.chordSwitchApp),
            // System-wide
            Entry(modifiers: cmd, keyCode: 49, label: L10n.chordSpotlight),
            Entry(modifiers: cmdShift, keyCode: 20, label: L10n.chordScreenshotFull),
            Entry(modifiers: cmdShift, keyCode: 21, label: L10n.chordScreenshotArea),
            Entry(modifiers: cmdShift, keyCode: 23, label: L10n.chordScreenshotPanel),
            Entry(modifiers: cmdOption, keyCode: 53, label: L10n.chordForceQuit)
        ]
    }()

    static func clashNote(modifiers: UInt, keyCode: UInt16) -> String? {
        entries.first { $0.modifiers == modifiers && $0.keyCode == keyCode }?.label
    }
}

let transientChordTarget = "stash.front.temporary"
let expandAllChordTarget = "stash.global.expandAll"

/// A duplicate cannot replace the old binding; a common system chord is advisory.
func assignShortcut(
    modifiers: UInt, keyCode: UInt16, targetID: String, document: StoredDocumentV4,
    appEntries: [AppEntry], activeLabs: [(id: String, titleKey: String, chords: [AppChord])] = [],
    save: (UInt, UInt16) -> Void
) -> ChordComplaint? {
    let mods = AppShortcutPolicy.normalizedModifiers(modifiers)
    if targetID != transientChordTarget,
       document.transientMods.map(AppShortcutPolicy.normalizedModifiers) == mods,
       document.transientKey == keyCode {
        return .taken(L10n.shortcutStashFront)
    }
    if targetID != expandAllChordTarget, let chord = document.expandAllChord,
       AppShortcutPolicy.normalizedModifiers(chord.mods) == mods, chord.key == keyCode {
        return .taken(L10n.text("menu.expandAll"))
    }
    if let lab = activeLabs.first(where: { $0.chords.contains(AppChord(mods: mods, key: keyCode)) }) {
        return .taken(L10n.text(lab.titleKey))
    }
    for (ownerID, profile) in document.apps {
        guard ownerID != targetID, let chord = profile.chord,
              AppShortcutPolicy.normalizedModifiers(chord.mods) == mods, chord.key == keyCode else { continue }
        let name = chordOwnerName(for: ownerID, appEntries: appEntries)
        return document.admitsAppShortcut(ownerID) ? .taken(name) : .dormant(id: ownerID, name: name, chord: chord)
    }
    save(mods, keyCode)
    return SystemChordCatalog.clashNote(modifiers: mods, keyCode: keyCode).map(ChordComplaint.systemReserved)
}

private func chordOwnerName(for bundleID: String, appEntries: [AppEntry]) -> String {
    if let match = appEntries.first(where: { $0.id == bundleID }) {
        let duplicate = appEntries.contains { $0.id != bundleID && $0.name == match.name }
        return duplicate ? "\(match.name) (\(bundleID))" : match.name
    }
    return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
}

// MARK: - Recorder

/// Owns the in-window key capture. One recording session at a time; Escape
/// cancels, any chord commits.
final class ChordRecorder: ObservableObject {
    static let shared = ChordRecorder()

    @Published private(set) var activeTarget: String?
    private(set) var inputRevision: UInt = 0
    private weak var ownerWindow: NSWindow?
    private var lastPress: (mods: UInt, key: UInt16, time: TimeInterval, carbon: Bool)?
    private var monitor: Any?
    private var commit: ((UInt, UInt16) -> Void)?

    func begin(targetID: String, onCommit: @escaping (UInt, UInt16) -> Void) {
        if activeTarget == targetID {
            end()
            return
        }
        end()
        guard let window = NSApp.keyWindow else { return }
        inputRevision &+= 1
        let revision = inputRevision
        ownerWindow = window
        activeTarget = targetID
        commit = onCommit
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = self.consume(modifiers: event.modifierFlags.rawValue, keyCode: event.keyCode,
                                        timestamp: event.timestamp, fromCarbon: false,
                                        revision: revision, matchesOwner: event.window === self.ownerWindow)
            return consumed ? nil : event
        }
        if monitor == nil { end() }
    }

    /// A registered chord may reach Carbon instead of the local key monitor.
    func acceptRegisteredChord(modifiers: UInt, keyCode: UInt16, timestamp: TimeInterval) -> Bool {
        consume(modifiers: modifiers, keyCode: keyCode, timestamp: timestamp, fromCarbon: true,
                revision: inputRevision, matchesOwner: true)
    }

    /// Both native routes can report the same press. Only its counterpart is consumed.
    func consumeDuplicate(modifiers: UInt, keyCode: UInt16, timestamp: TimeInterval, fromCarbon: Bool) -> Bool {
        guard let press = lastPress else { return false }
        guard press.time == timestamp, press.key == keyCode,
              press.mods == AppShortcutPolicy.normalizedModifiers(modifiers) else {
            lastPress = nil
            return false
        }
        guard press.carbon != fromCarbon else { return false }
        lastPress = nil
        return true
    }

    private func consume(modifiers: UInt, keyCode: UInt16, timestamp: TimeInterval, fromCarbon: Bool,
                         revision: UInt, matchesOwner: Bool) -> Bool {
        if consumeDuplicate(modifiers: modifiers, keyCode: keyCode, timestamp: timestamp, fromCarbon: fromCarbon) {
            return true
        }
        let ownsKeyWindow = matchesOwner && NSApp.isActive && ownerWindow?.isKeyWindow == true
        switch ShortcutRecordingPolicy.action(
            activeGeneration: activeTarget == nil ? nil : inputRevision, monitorGeneration: revision,
            ownsKeyWindow: ownsKeyWindow, keyCode: keyCode, modifiers: modifiers
        ) {
        case .pass: return false
        case .cancelAndPass: end(); return false
        case .cancel: end(); return true
        case let .record(normalized):
            if timestamp.isFinite, timestamp > 0 { lastPress = (normalized, keyCode, timestamp, fromCarbon) }
            let finish = commit
            end()
            finish?(normalized, keyCode)
            return true
        }
    }

    func end(ifTarget targetID: String) {
        if activeTarget == targetID { end() }
    }

    func end() {
        guard activeTarget != nil || monitor != nil else { return }
        inputRevision &+= 1
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ownerWindow = nil
        commit = nil
        activeTarget = nil
    }
}

// MARK: - Shortcut settings

/// The field owns recording and its feedback; each row only supplies its setting.
@MainActor
struct ShortcutEditor<Title: View>: View {
    let targetID: String
    let targetName: String
    let modifiers: UInt?
    let keyCode: UInt16?
    @ObservedObject var model: ShortcutsSettingsModel
    let apps: [AppEntry]
    let save: (UInt, UInt16) -> Void
    let clear: () -> Void
    var canRecord = true
    @ViewBuilder var title: () -> Title

    @ObservedObject private var recorder = ChordRecorder.shared
    @State private var complaint: ChordComplaint?
    @FocusState private var fieldFocused: Bool

    private var isRecording: Bool { recorder.activeTarget == targetID }

    private var chordTitle: String? {
        guard let modifiers, let keyCode else { return nil }
        return SystemChordCatalog.glyphs(for: modifiers) + KeyGlyphs.label(for: keyCode)
    }

    var body: some View {
        let feedback = complaint?.current(in: model.document.apps, enabled: model.document.admitsAppShortcut)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                title()
                Spacer(minLength: 8)
                if canRecord {
                    Button(action: toggleRecording) {
                        Text(isRecording ? L10n.text("shortcut.pressKeys") : chordTitle ?? L10n.text("shortcut.record"))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .focused($fieldFocused)
                    .accessibilityLabel(Text(String(format: L10n.text(isRecording ? "shortcut.cancelFor" : "shortcut.recordFor"), targetName)))
                    .accessibilityValue(Text(chordTitle ?? L10n.text("shortcut.notSet")))
                    .accessibilityHint(Text(isRecording ? L10n.text("shortcut.recordHint") : feedback?.message ?? ""))
                } else if let chordTitle {
                    Text(chordTitle).font(.callout).foregroundStyle(.secondary)
                }
                if chordTitle != nil {
                    Button {
                        recorder.end(ifTarget: targetID)
                        if canRecord { fieldFocused = true }
                        clear()
                        complaint = nil
                    } label: {
                        Image(systemName: "xmark.circle").frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(String(format: L10n.text("shortcut.clearFor"), targetName)))
                    .help(String(format: L10n.text("shortcut.clearFor"), targetName))
                }
            }
            if isRecording {
                Text(L10n.text("shortcut.recordHint")).font(.caption).foregroundStyle(.secondary)
            } else if let feedback {
                ComplaintLine(complaint: feedback)
            }
        }
        .onChange(of: fieldFocused) { focused in
            if !focused { recorder.end(ifTarget: targetID) }
        }
        .onDisappear { recorder.end(ifTarget: targetID) }
    }

    private func toggleRecording() {
        complaint = nil
        fieldFocused = true
        recorder.begin(targetID: targetID) { mods, key in
            complaint = assignShortcut(modifiers: mods, keyCode: key, targetID: targetID,
                                       document: model.document, appEntries: apps, activeLabs: model.labShortcuts, save: save)
        }
    }
}

@MainActor
struct AppChordRow: View {
    let app: AppEntry
    @ObservedObject var model: ShortcutsSettingsModel
    let appInfos: [AppEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let chord = model.document.apps[app.id]?.chord
            let enabled = model.document.admitsAppShortcut(app.id)
            let name = chordOwnerName(for: app.id, appEntries: appInfos)
            ShortcutEditor(targetID: app.id, targetName: name, modifiers: chord?.mods, keyCode: chord?.key,
                           model: model, apps: appInfos,
                           save: { model.setAppChord(AppChord(mods: $0, key: $1), for: app.id) },
                           clear: {
                               if let chord { model.clearAppChord(chord, for: app.id, expectedEnabled: enabled) }
                           }, canRecord: enabled) {
                AppIdentityIcon(app: app).frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name).font(.callout).lineLimit(1)
                    if name != app.name {
                        Text(app.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }

            if enabled {
                Toggle(isOn: Binding(
                    get: { AppShortcutPolicy.resolvedScope(model.document.apps[app.id]?.chordScope) == .allManagedWindows },
                    set: { model.setScope($0 ? .allManagedWindows : .recentWindow, for: app.id) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.shortcutScopeAll).font(.caption.weight(.medium))
                        Text(L10n.shortcutScopeAllNote).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.leading, 28)
                .accessibilityLabel(Text(verbatim: String(format: L10n.text("shortcut.appScopeLabel"), app.name, L10n.shortcutScopeAll)))
                .accessibilityHint(Text(L10n.shortcutScopeAllNote))
            }
        }
    }
}

@MainActor
struct GlobalChordRow: View {
    let title: String
    let note: String
    let symbol: String
    let targetID: String
    let modifiers: UInt?
    let keyCode: UInt16?
    @ObservedObject var model: ShortcutsSettingsModel
    let apps: [AppEntry]
    let update: (AppChord?) -> Void

    var body: some View {
        ShortcutEditor(targetID: targetID, targetName: title, modifiers: modifiers, keyCode: keyCode,
                       model: model, apps: apps,
                       save: { update(AppChord(mods: $0, key: $1)) }, clear: { update(nil) }) {
            Image(systemName: symbol).frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout)
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Feedback

enum ChordComplaint: Equatable {
    case taken(String)
    case dormant(id: String, name: String, chord: AppChord)
    case systemReserved(String)

    func current(in profiles: [String: AppStashProfile], enabled: ((String) -> Bool)? = nil) -> Self? {
        guard case let .dormant(id, name, chord) = self else { return self }
        guard let owner = profiles[id], owner.chord == chord else { return nil }
        return (enabled?(id) ?? owner.stashOn) ? .taken(name) : self
    }

    var message: String {
        switch self {
        case .taken(let owner):
            return L10n.shortcutTaken(owner)
        case let .dormant(_, name, _):
            return String(format: L10n.text("shortcut.heldByOffApp"), name)
        case .systemReserved(let note):
            return L10n.shortcutSystemClash(note)
        }
    }

    var isBlocking: Bool {
        switch self {
        case .taken, .dormant: return true
        case .systemReserved: return false
        }
    }
}

private struct ComplaintLine: View {
    let complaint: ChordComplaint

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: complaint.isBlocking ? "xmark.circle" : "exclamationmark.triangle")
                .font(.caption)
            Text(complaint.message)
                .font(.caption)
        }
        .foregroundStyle(complaint.isBlocking ? AnyShapeStyle(.red) : AnyShapeStyle(.orange))
    }
}

// MARK: - Key glyph lookup

/// Human labels for key codes. Tables are assembled from physical row
/// orderings rather than one flat literal.
enum KeyGlyphs {
    private static let base: [UInt16: String] = {
        var map: [UInt16: String] = [:]
        func pair(_ code: UInt16, _ glyph: String) { map[code] = glyph }

        // Home row and friends, physical order.
        let letterRows: [(codes: [UInt16], glyphs: [Character])] = [
            ([12, 13, 14, 15, 17, 16, 32, 34, 31, 35], Array("QWERTYUIOP")),
            ([0, 1, 2, 3, 5, 4, 6, 7, 8, 9], Array("ASDFGHZXCV")),
            ([38, 40, 37, 11, 45, 46], Array("JKLBNM"))
        ]
        for row in letterRows where row.codes.count == row.glyphs.count {
            for (code, glyph) in zip(row.codes, row.glyphs) {
                pair(code, String(glyph))
            }
        }

        // Digits, including the keyboard's shifted 5/6 quirk.
        let digitGlyphs = Array("1234567890")
        let digitCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
        for (code, glyph) in zip(digitCodes, digitGlyphs) {
            pair(code, String(glyph))
        }

        // Punctuation and editing keys.
        let punctuation: [(UInt16, String)] = [
            (27, "-"), (24, "="), (33, "["), (30, "]"), (39, "'"), (41, ";"),
            (42, "\\"), (43, ","), (44, "/"), (47, "."), (50, "`"),
            (49, "Space"), (48, "Tab"), (36, "↩"), (51, "⌫"), (53, "Esc"),
            (114, "Help"), (115, "Home"), (116, "Page Up"), (117, "Forward Delete"),
            (119, "End"), (121, "Page Down")
        ]
        for (code, glyph) in punctuation { pair(code, glyph) }

        // Function keys arrive out of order on the hardware; list them as-is.
        let functionKeys: [(UInt16, String)] = [
            (122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"), (96, "F5"), (97, "F6"),
            (98, "F7"), (100, "F8"), (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12"),
            (105, "F13"), (107, "F14"), (113, "F15"), (106, "F16"),
            (64, "F17"), (79, "F18"), (80, "F19"), (90, "F20")
        ]
        for (code, glyph) in functionKeys { pair(code, glyph) }

        // Keypad bindings are distinct from the number row and Return.
        let keypad: [(UInt16, String)] = [
            (82, "0"), (83, "1"), (84, "2"), (85, "3"), (86, "4"),
            (87, "5"), (88, "6"), (89, "7"), (91, "8"), (92, "9"),
            (65, "Decimal"), (67, "×"), (69, "+"), (71, "Clear"), (75, "/"),
            (76, "Enter"), (78, "−"), (81, "="), (95, "Comma")
        ]
        for (code, glyph) in keypad { pair(code, "Keypad \(glyph)") }

        // Arrow cluster.
        pair(123, "←"); pair(124, "→"); pair(125, "↓"); pair(126, "↑")

        return map
    }()

    static func label(for code: UInt16) -> String {
        base[code] ?? String(format: L10n.text("shortcut.keyFallback"), Int(code))
    }
}
