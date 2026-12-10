import AppKit
import EdgeStashLogic
import SwiftUI

@MainActor
final class PerfRecorderFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let recorder: PerformanceRecordingController
    private var controls: RecorderControls?

    init(spec: FeatureSpec, recorder: PerformanceRecordingController = .shared) {
        self.spec = spec
        self.recorder = recorder
    }

    func activate(in context: EngineFeatureContext) {
        controls = RecorderControls(recorder: recorder, context: context)
    }

    func deactivate() {
        controls?.retire()
        controls = nil
    }

    func menuBarItems() -> [NSMenuItem] { controls?.items(refresh: true) ?? [] }

    static func finishingMenuItems() -> [NSMenuItem] {
        RecorderControls.finishing?.items(refresh: false) ?? []
    }

    static func finishingSettingsView(for id: String) -> AnyView? {
        guard let controls = RecorderControls.finishing, controls.featureID == id else { return nil }
        return controls.settingsView
    }

    func makeSettingsView(context: FeatureSettingsContext) -> AnyView? { controls?.settingsView }
}

// An already-started local job keeps its Stop action, not the disabled feature.
@MainActor
private final class RecorderControls: NSObject {
    static private(set) var finishing: RecorderControls?
    let featureID: String
    private let recorder: PerformanceRecordingController
    private weak var context: EngineFeatureContext?
    private let primary = NSMenuItem()
    private let save = NSMenuItem()

    init(recorder: PerformanceRecordingController, context: EngineFeatureContext) {
        self.recorder = recorder
        self.context = context
        self.featureID = context.featureID
        super.init()
        Self.finishing = nil
        primary.target = self
        save.target = self
        save.title = L10n.text("performance.saveLast")
        save.action = #selector(saveLast)
        recorder.changed = { [weak self] in MainActor.assumeIsolated { self?.update() } }
        update()
    }

    var settingsView: AnyView { AnyView(RecorderSettings(controls: self, recorder: recorder)) }

    var active: Bool { context?.isCurrent == true }
    var canFinish: Bool { Self.finishing === self && hasLocalJob }
    private var hasLocalJob: Bool {
        switch recorder.phase {
        case .starting, .recording, .stopping: return true
        case .idle, .anotherCopy: return false
        }
    }

    func retire() {
        context = nil
        if hasLocalJob { Self.finishing = self } else { recorder.changed = nil }
        update()
    }

    func refresh() {
        guard active else { return }
        recorder.refresh()
    }

    func items(refresh shouldRefresh: Bool) -> [NSMenuItem] {
        guard active || canFinish else { return [] }
        if shouldRefresh { refresh() }
        update()
        return [primary, save]
    }

    private func update() {
        let finishing = canFinish
        primary.title = recorder.primaryTitle
        primary.action = recorder.phase == .recording && (active || finishing) ? #selector(stop) :
            (recorder.phase == .idle && active ? #selector(start) : nil)
        primary.isEnabled = primary.action != nil
        primary.isHidden = !active && !finishing
        save.isHidden = !active || recorder.phase != .idle || recorder.latest == nil
        if Self.finishing === self && !finishing {
            Self.finishing = nil
            recorder.changed = nil
        }
    }

    @objc func start() {
        guard active else { return }
        recorder.start()
    }

    @objc func stop() {
        guard active || Self.finishing === self else { return }
        recorder.stopAndSave()
    }

    @objc func saveLast() {
        guard active else { return }
        recorder.saveLast()
    }
}

private struct RecorderSettings: View {
    let controls: RecorderControls
    @ObservedObject var recorder: PerformanceRecordingController

    var body: some View {
        if controls.active || controls.canFinish {
            HStack {
                if recorder.phase == .recording {
                    Button(recorder.primaryTitle, action: controls.stop)
                } else {
                    Button(recorder.primaryTitle, action: controls.start).disabled(!controls.active || !recorder.primaryEnabled)
                }
                if controls.active, recorder.phase == .idle, recorder.latest != nil {
                    Button(L10n.text("performance.saveLast"), action: controls.saveLast)
                }
            }
            .controlSize(.small)
            .onAppear { controls.refresh() }
        }
    }
}
