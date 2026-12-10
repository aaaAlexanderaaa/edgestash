import Foundation

/// EdgeStash's copy catalog.
///
/// Copy is addressed by stable dotted identifiers rather than by product
/// strings, so English wording can be revised without touching call sites.
/// The app always uses this catalog, including when a legacy language setting
/// or the system locale selected another language.
enum L10n {
    private static let en: [String: String] = [
        "general.capture": "Capture scope",
        "general.selected": "Selected apps",
        "general.excluded": "All apps except excluded",
        "general.selectedNote": "Only selected apps stash on an edge drag. Shift-drag to stash another window once.",
        "general.excludedNote": "Edge dragging stashes windows unless you exclude their app. Shift-drag to stash a window once.",
        "general.defaults": "Default appearance & interaction",
        "general.hover": "On hover",
        "general.roster": "Show window roster",
        "general.expand": "Expand directly",
        "general.system": "System",
        "apps.exclude": "Exclude from edge stash",
        "apps.excludeFor": "Exclude %@ from edge stash",
        "apps.exclusions": "Excluded apps",
        "apps.selected": "Selected apps",
        "apps.exclusionNote": "Checked apps won’t stash when dragged to an edge.",
        "apps.useGlobalAppearance": "Use global appearance",
        "apps.useGlobalEdges": "Use global stash edges",
        "apps.manageShortcut": "Edit app shortcuts…",
        "apps.notSelected": "Edge dragging is off for this app.",
        "apps.excludedHint": "Edge dragging is excluded for this app.",
        "shortcuts.global": "Global actions",
        "shortcuts.apps": "App shortcuts",
        "shortcuts.labs": "Active Labs shortcuts",
        "shortcuts.expandAll.note": "Show every stashed window without changing its edge.",
        "apps.behaviorDetails": "Stash edges & app switching",
        "apps.enable": "Enable edge stash",
        "apps.enableFor": "Enable edge stash for %@",
        "apps.tryStash": "Drag the title bar until the window reaches an enabled left or right edge. Release to stash it. Click the marker to bring it back.",
        "apps.dockBlocksStash": "This app’s stash edge is reserved for the Dock. Choose Both sides under Stash edges & app switching.",
        "apps.awaitingControl": "Waiting for window control…",
        "apps.setUpAccess": "Set Up Accessibility",
        "apps.openToStash": "Open %@ to stash one of its windows.",
        "apps.stashEdges": "Stash edges",
        "appearance.title": "Appearance & motion",
        "appearance.material": "Signal style",
        "appearance.tint": "Accent color",
        "appearance.tintForApp": "Accent color: %@",
        "appearance.motion": "Window motion",
        "appearance.seamNote": "Window motion applies to exposed edges. Shared edges use system minimization.",
        "appearance.preview": "Preview",
        "appearance.desktop": "Switch preview desktop brightness",
        "appearance.scene": "Preview scene",
        "appearance.outer": "Exposed edge",
        "appearance.seam": "Shared edge",
        "appearance.reduced": "System Reduce Motion is on.",
        "appearance.replay": "Replay",
        "material.glass": "Glass",
        "material.glass.detail": "The desktop shows through the strip.",
        "material.enamel": "Enamel",
        "material.enamel.detail": "A tinted strip with a thin, bright rim.",
        "material.glow": "Glow",
        "material.glow.detail": "A bright center that fades toward the edges.",
        "material.prism": "Prism",
        "material.prism.detail": "Two colored highlights over the accent color.",
        "motion.slide": "Slide",
        "motion.slide.detail": "Travel the full path into or out of the edge.",
        "motion.nudge": "Nudge",
        "motion.nudge.detail": "Moves a short distance and fades.",
        "motion.fade": "Fade",
        "motion.fade.detail": "Fade in or out while staying in place.",

        // Labs branches
        "labs.capture.insetPocket.title": "Inset Pocket",
        "labs.capture.insetPocket.summary": "Hold Shift while dragging a window to an edge, then release inside the pocket.",
        "labs.capture.insetPocket.stashLeft": "Stash Left",
        "labs.capture.insetPocket.stashRight": "Stash Right",
        "labs.capture.directionalThrow.title": "Directional Throw",
        "labs.capture.directionalThrow.summary": "Use a shortcut to stash the focused window on the left or right.",
        "labs.capture.directionalThrow.left": "Throw Window Left",
        "labs.capture.directionalThrow.right": "Throw Window Right",
        "labs.capture.title": "Capture",
        "labs.capture.summary": "Choose gestures for stashing windows.",
        "labs.recall.hoverRoster.title": "Hover Roster",
        "labs.recall.hoverRoster.summary": "Hover over an edge marker to see its windows. Right-click for the roster in direct-expand mode.",
        "labs.recall.hoverRoster.pin": "Pin",
        "labs.recall.hoverRoster.unpin": "Unpin",
        "labs.recall.hoverRoster.release": "Release to desktop",
        "labs.recall.hoverRoster.pinned": "Pinned",
        "labs.recall.hoverRoster.seam": "Shared edge",
        "labs.recall.hoverRoster.oneOff": "One-off",
        "labs.recall.sessionAlias.title": "Window aliases",
        "labs.recall.sessionAlias.summary": "Give a stashed window a name until it returns to the desktop.",
        "labs.recall.sessionAlias.rename": "Rename",
        "labs.recall.sessionAlias.placeholder": "Window alias",
        "labs.recall.sessionAlias.cancel": "Cancel",
        "labs.recall.quickHud.title": "Quick Recall",
        "labs.recall.quickHud.summary": "Find and open a stashed window from the keyboard.",
        "labs.recall.quickHud.shortcut": "Open Quick Recall",
        "labs.recall.quickHud.search": "Search stashed windows",
        "labs.recall.quickHud.empty": "No windows are stashed right now.",
        "labs.recall.quickHud.noResults": "No matching windows.",
        "labs.recall.quickHud.stashFocused": "Stash Focused Window",
        "labs.recall.quickHud.footer": "↵ Open · Space Peek · ⌘⌫ Release · Esc Close",
        "labs.recall.quickHud.bindSlot": "Bind to Slot",
        "labs.recall.targetedPeek.title": "Targeted Peek",
        "labs.recall.targetedPeek.summary": "Assign up to three live windows to keyboard slots in Quick Recall.",
        "labs.recall.targetedPeek.slot1": "Slot 1",
        "labs.recall.targetedPeek.slot2": "Slot 2",
        "labs.recall.targetedPeek.slot3": "Slot 3",
        "labs.recall.menuBarCenter.title": "Menu Bar Center",
        "labs.recall.menuBarCenter.summary": "Find and control stashed windows from the menu bar.",
        "labs.recall.menuBarCenter.empty": "No Stashed Windows",
        "labs.recall.menuBarCenter.one": "1 Stashed Window",
        "labs.recall.menuBarCenter.count": "%d Stashed Windows",
        "labs.recall.menuBarCenter.more": "More…",
        "labs.recall.menuBarCenter.actions": "Window Actions",
        "labs.recall.menuBarCenter.pin": "Reveal & Pin",
        "labs.recall.menuBarCenter.peek": "Peek",
        "labs.recall.menuBarCenter.release": "Release to Desktop",
        "labs.recall.menuBarCenter.releaseNamed": "Release “%@”",
        "labs.recall.menuBarCenter.once": "Stash Focused Window Once",
        "labs.recall.menuBarCenter.collapse": "Collapse All Expanded",
        "labs.recall.menuBarCenter.otherDisplay": "Other Display",
        "labs.recall.title": "Recall",
        "labs.recall.summary": "Find a stashed window and bring it back.",
        "labs.interactions.momentaryPeek.title": "Momentary Peek",
        "labs.interactions.momentaryPeek.summary": "Hold a shortcut or hold Space over an edge marker to peek.",
        "labs.interactions.momentaryPeek.shortcut": "Hold to Peek",
        "labs.interactions.focusGuard.title": "Focus Guard",
        "labs.interactions.focusGuard.summary": "Keep a peek open when you click or type in it.",
        "labs.interactions.springPortal.title": "Spring Portal",
        "labs.interactions.springPortal.summary": "Drag a file, image, or text to an edge strip to peek at its window.",
        "labs.interactions.springPortal.springDelay": "Spring delay",
        "labs.interactions.springPortal.autoReturn": "Return after drop",
        "labs.interactions.springPortal.returnDelay": "Return delay",
        "labs.interactions.smartRestash.title": "Smart Restash",
        "labs.interactions.smartRestash.summary": "Return an unpinned peek to its edge when focus moves away.",
        "labs.interactions.title": "Interactions",
        "labs.interactions.summary": "Choose how windows peek and return to the edge.",
        "labs.capture.shakePocket.title": "Shake Pocket",
        "labs.capture.shakePocket.summary": "Shake a dragged window to show its pocket. Drop inside to stash it.",
        "labs.workspaces.spatialDecks.title": "Spatial Decks",
        "labs.workspaces.spatialDecks.summary": "Save groups of stashed windows and switch them together.",
        "labs.workspaces.spatialDecks.name": "Deck name",
        "labs.workspaces.spatialDecks.create": "Create from current stashes",
        "labs.workspaces.spatialDecks.prefer": "Suggest on this display setup",
        "labs.workspaces.spatialDecks.rename": "Rename",
        "labs.workspaces.spatialDecks.delete": "Delete",
        "labs.workspaces.spatialDecks.toggle": "Toggle",
        "labs.workspaces.spatialDecks.shortcut": "Deck shortcut",
        "labs.workspaces.spatialDecks.apply": "Apply",
        "labs.workspaces.spatialDecks.dismiss": "Dismiss",
        "labs.workspaces.spatialDecks.suggestion": "Apply “%@” on this display setup?",
        "labs.workspaces.spatialDecks.noWindows": "Stash windows to create a deck.",
        "labs.workspaces.title": "Workspaces",
        "labs.workspaces.summary": "Group windows for the displays you use together.",
        "labs.diagnostics.title": "Diagnostics",
        "labs.diagnostics.summary": "Inspect performance when you need to troubleshoot.",

        "core.merge.title": "Merged strips",
        "core.merge.summary": "Combine overlapping markers on the same edge.",
        "labs.diagnostics.perfRecorder.title": "Performance Recorder",
        "labs.diagnostics.perfRecorder.summary": "Record local CPU use to diagnose a slowdown.",
        "labs.pausedParent": "Paused · enable %@",
        "labs.requires": "Requires %@",

        // Tabs
        "tab.labs": "Labs",
        "tab.labs.summary": "Choose experimental features and adjust how they work.",
        "tab.apps": "Apps",
        "tab.general": "General",
        "tab.displays": "Displays",
        "tab.shortcuts": "Shortcuts",
        "tab.about": "About",
        "tab.apps.summary": "Choose which apps stash windows and adjust individual settings.",
        "tab.general.summary": "Choose what to capture and how your windows return.",
        "tab.displays.summary": "Choose the edges where windows can stash.",
        "tab.shortcuts.summary": "Set keyboard shortcuts for your windows.",
        "tab.about.summary": "What EdgeStash does.",

        // Apps page
        "apps.autoColorNote": "\"Follow system\" is black in Light, white in Dark.",
        "apps.emptyHint": "Open the app whose windows you want to stash.",
        "apps.search": "Search apps",
        "apps.searchEmpty": "No apps match your search.",
        "apps.clearSearch": "Clear search",
        "apps.listNote": "Open apps appear here. Enabled apps stay on the list after you quit them.",
        "apps.avoidDock": "Keep off the Dock",
        "apps.avoidDock.note": "Whichever side the Dock is on will not stash.",
        "apps.allStashedDock": "When every window is stashed, a Dock click",
        "apps.allStashedDock.leaveClosed": "Bring the app forward",
        "apps.allStashedDock.openMostRecent": "Open the most recent stash",
        "apps.allStashedDock.openOnPointerDisplay": "Open stashes on this display",
        "apps.allStashedDock.openAll": "Open all stashes",

        // Sides
        "side.leftOnly": "Left side only",
        "side.rightOnly": "Right side only",
        "side.both": "Both sides",

        // Dock
        "dock.blockedLeft": "EdgeStash skips the left edge while the Dock is there.",
        "dock.blockedRight": "EdgeStash skips the right edge while the Dock is there.",
        "dock.sideLeft": "Left",
        "dock.sideRight": "Right",
        "dock.sideBottom": "Bottom",
        "dock.unknown": "Not found",
        "dock.autoLabel": "Automatic",
        "dock.autoDetected": "Automatic · %@",
        "dock.atLeft": "Dock on the left",
        "dock.atRight": "Dock on the right",
        "dock.atBottom": "Dock at the bottom",

        // Interaction
        "behavior.revealDelay": "Expand delay",
        "behavior.revealDelay.note": "The pointer has to rest on the edge this long before the window expands. Clicking during the wait cancels it.",
        "behavior.bufferX": "Horizontal buffer",
        "behavior.bufferX.note": "The pointer has to move this far sideways off the window before it stashes.",
        "behavior.bufferY": "Vertical buffer",
        "behavior.bufferY.note": "The pointer has to move this far up or down off the window before it stashes.",
        "behavior.shortcutsEmpty": "To add a shortcut for a specific app, enable it in Apps.",
        "hover.reset": "Reset",
        "hover.resetFor": "Reset %@ to default",
        "hover.instant": "Instant",
        "hover.previewTitle": "Buffer preview",
        "hover.previewCaption": "The dashed outline shows the extra area that keeps the window open",
        "hover.sampleWindow": "Window",

        // Display boundaries
        "display.card": "Display edges",
        "display.intro": "Pick the left and right side of each display that may stash. Where two screens meet, the window is minimized.",
        "display.none": "No displays",
        "display.sharedNote": "Where screens meet, the window is minimized",
        "display.sharedUnavailable": "This Mac cannot stash at a screen seam yet (macOS 26.4 or later). Outer edges still work.",
        "display.sharedHowTo": "If a minimized window keeps its own Dock thumbnail, turn on \"Minimize windows into application icon\" under System Settings → Desktop & Dock.",
        "display.openDockPane": "Open Desktop & Dock",
        "display.primary": "Main",
        "display.safeDefaults": "Reset",
        "display.resetNamed": "Reset edges for %@",
        "display.namedEdge": "%@ edge, %@",
        "display.leftEdge": "Left",
        "display.rightEdge": "Right",
        "display.outerEdge": "Outer",
        "display.partialShared": "Slides off the exposed part; minimizes at the seam",
        "display.fullyShared": "Minimizes at the shared edge",
        "display.partialSharedUnavailable": "Partly shared · only the outer part can stash now",
        "display.fullySharedUnavailable": "Fully shared · cannot stash now",

        // Arrangement map
        "map.card": "Display arrangement",
        "map.intro": "Drawn at the sizes macOS uses. Click a left or right edge to preview that side on the real screen.",
        "map.stateOff": "Off",
        "map.stateOuter": "Slides off",
        "map.previewLeft": "Preview left edge",
        "map.previewRight": "Preview right edge",

        // Shortcuts
        "shortcut.stashFront": "Stash Window Once",
        "shortcut.stashFront.note": "Stash the focused window at the nearest edge without adding its app to your list.",
        "shortcut.scopeAll": "All stashed windows",
        "shortcut.scopeAll.note": "Turn off to use the most recent stash.",
        "menu.expandAll": "Expand All Stashed Windows",
        "system.persistenceFailure": "Local settings or recovery information could not be fully read or saved. Windows stay visible when recovery information cannot be saved. Check available disk space and permissions for the EdgeStash settings directory.",
        "shortcut.record": "Record Shortcut",
        "shortcut.pressKeys": "Press keys…",
        "shortcut.recordHint": "Press a modifier and a key together. Esc cancels.",
        "shortcut.recordFor": "Record shortcut for %@",
        "shortcut.cancelFor": "Cancel recording for %@",
        "shortcut.clearFor": "Clear shortcut for %@",
        "shortcut.notSet": "Not set",
        "shortcut.taken": "That shortcut is already used by “%@”.",
        "shortcut.appsOff": "Saved for apps that are off",
        "shortcut.heldByOffApp": "Clear the saved shortcut for %@ below to use it here.",
        "shortcut.systemClash": "Also used for %@.",

        // System controls
        "system.launchAtLogin": "Launch at login",
        "system.loginItemUpdating": "Updating login item…",
        "system.loginItemFailed": "Couldn’t change the login item.",
        "system.loginItemApproval": "Allow EdgeStash in Login Items to open it automatically.",
        "system.openLoginItems": "Open Login Items…",
        "system.menuBarIcon": "Keep the menu bar icon",
        "system.menuBarIcon.note": "If the icon is hidden, reopen EdgeStash in Finder to get this window back.",
        "system.ax": "Accessibility",
        "system.granted": "Granted",
        "system.grant": "Open System Settings…",
        "system.access.note": "Turn on EdgeStash in the Accessibility list so it can move and restore windows. It does not record your screen.",
        "system.chooseApps": "Choose Apps",

        // Motion / merge (shown on Behavior)
        "system.effects": "Animate edge markers",
        "system.effects.note": "Adds a brief sheen to individual markers without changing window motion.",
        "system.merged": "Group overlapping markers",
        "system.merged.note": "Each window keeps its own clickable segment.",
        "merge.windowOrdinal": "%@, window %ld of %ld",

        // Alerts & menu
        "alert.rescue.title": "Window recovery needs Accessibility",
        "alert.rescue.body": "Some stashed windows may still be hidden. Allow EdgeStash in System Settings to try restoring them.",
        "alert.rescue.openSettings": "Open System Settings…",
        "alert.rescue.later": "Later",
        "performance.title": "Performance recording",
        "performance.start": "Start Performance Recording",
        "performance.stop": "Stop and Save Report…",
        "performance.saveLast": "Save Last Performance Report…",
        "performance.starting": "Starting Recording…",
        "performance.stopping": "Finishing Report…",
        "performance.inUse": "Another Recording Is in Progress",
        "performance.detail": "Record WindowServer and EdgeStash CPU for up to an hour. Saved only on this Mac.",
        "performance.startFailed": "Couldn’t start recording. Check that EdgeStash is installed in full and there’s space on this Mac.",
        "performance.noReport": "This recording didn’t produce a readable report.",
        "performance.saveFailed": "Couldn’t save to that location. Choose Save Last Performance Report to try another folder.",
        "performance.ok": "OK",
        "menu.settings": "EdgeStash Settings…",
        "menu.quit": "Quit EdgeStash",

        // Seam availability — first-time only; everyday words, no invented nouns.
        "seam.limitation.title": "This window will not open here",
        "seam.fullscreenDisabled": "Leave full screen, then click this marker to bring the window back.",
        "seam.revealFailed": "Your window is still stashed. Return to a desktop on this display and try the marker again.",

        // Pin
        "pin.release": "Unpin",
        "pin.place": "Pin this window",

        // About
        "about.offlineLine": "No network. No screen capture.",
        "about.cardPrivacy": "Privacy",
        "about.privacy.body": "Your settings and saved window positions stay on this Mac.",
        "about.privacy.ax": "EdgeStash uses Accessibility to move and restore windows in other apps.",

        // Palette labels (accessibility only)
        "tint.adaptive": "Follow system",
        "tint.ivory": "White",
        "tint.graphite": "Black",
        "tint.amber": "Yellow",
        "tint.gold": "Gold",
        "tint.azure": "Blue",
        "tint.moss": "Green",
        "tint.crimson": "Red",
        "tint.violet": "Purple",
        "tint.rose": "Pink",
        "tint.custom": "Custom color",

        // System chord reference
        "chord.undo": "Undo",
        "chord.redo": "Redo",
        "chord.cut": "Cut",
        "chord.copy": "Copy",
        "chord.paste": "Paste",
        "chord.selectAll": "Select All",
        "chord.find": "Find",
        "chord.close": "Close Window",
        "chord.minimize": "Minimize",
        "chord.hide": "Hide App",
        "chord.quit": "Quit App",
        "chord.switchApp": "Switch Apps",
        "chord.switchWindow": "Switch Windows",
        "chord.spotlight": "Spotlight",
        "chord.screenshotFull": "Screenshot",
        "chord.screenshotArea": "Capture Area",
        "chord.screenshotPanel": "Capture & Record",
        "chord.forceQuit": "Force Quit",
    ]

    static func text(_ id: String) -> String {
        en[id] ?? id
    }

}

/// Named accessors so call sites read as prose and typos fail at compile time.
extension L10n {
    static var tabApps: String { text("tab.apps") }

    static var appsAutoColorNote: String { text("apps.autoColorNote") }
    static var appsEmptyHint: String { text("apps.emptyHint") }
    static var appsSearch: String { text("apps.search") }
    static var appsSearchEmpty: String { text("apps.searchEmpty") }
    static var appsListNote: String { text("apps.listNote") }
    static var appsAvoidDock: String { text("apps.avoidDock") }
    static var appsAvoidDockNote: String { text("apps.avoidDock.note") }
    static var appsAllStashedDock: String { text("apps.allStashedDock") }
    static var appsAllStashedDockLeaveClosed: String { text("apps.allStashedDock.leaveClosed") }
    static var appsAllStashedDockOpenMostRecent: String { text("apps.allStashedDock.openMostRecent") }
    static var appsAllStashedDockOpenOnPointerDisplay: String { text("apps.allStashedDock.openOnPointerDisplay") }
    static var appsAllStashedDockOpenAll: String { text("apps.allStashedDock.openAll") }

    static var sideLeftOnly: String { text("side.leftOnly") }
    static var sideRightOnly: String { text("side.rightOnly") }
    static var sideBoth: String { text("side.both") }

    static var dockBlockedLeft: String { text("dock.blockedLeft") }
    static var dockBlockedRight: String { text("dock.blockedRight") }
    static var dockSideLeft: String { text("dock.sideLeft") }
    static var dockSideRight: String { text("dock.sideRight") }
    static var dockSideBottom: String { text("dock.sideBottom") }
    static var dockUnknown: String { text("dock.unknown") }
    static var dockAutoLabel: String { text("dock.autoLabel") }
    static func dockAutoDetected(_ side: String) -> String {
        String(format: text("dock.autoDetected"), side)
    }
    static var dockAtLeft: String { text("dock.atLeft") }
    static var dockAtRight: String { text("dock.atRight") }
    static var dockAtBottom: String { text("dock.atBottom") }

    static var behaviorRevealDelay: String { text("behavior.revealDelay") }
    static var behaviorRevealDelayNote: String { text("behavior.revealDelay.note") }
    static var behaviorBufferX: String { text("behavior.bufferX") }
    static var behaviorBufferXNote: String { text("behavior.bufferX.note") }
    static var behaviorBufferY: String { text("behavior.bufferY") }
    static var behaviorBufferYNote: String { text("behavior.bufferY.note") }
    static var behaviorShortcutsEmpty: String { text("behavior.shortcutsEmpty") }
    static var hoverReset: String { text("hover.reset") }
    static func hoverResetLabel(_ title: String) -> String {
        String(format: text("hover.resetFor"), title)
    }
    static var hoverInstant: String { text("hover.instant") }
    static var hoverPreviewTitle: String { text("hover.previewTitle") }
    static var hoverPreviewCaption: String { text("hover.previewCaption") }
    static var hoverSampleWindow: String { text("hover.sampleWindow") }

    static var displayCard: String { text("display.card") }
    static var displayIntro: String { text("display.intro") }
    static var displayNone: String { text("display.none") }
    static var displaySharedNote: String { text("display.sharedNote") }
    static var displaySharedUnavailable: String { text("display.sharedUnavailable") }
    static var displaySharedHowTo: String { text("display.sharedHowTo") }
    static var displayOpenDockPane: String { text("display.openDockPane") }
    static var displayPrimary: String { text("display.primary") }
    static var displaySafeDefaults: String { text("display.safeDefaults") }
    static var displayLeftEdge: String { text("display.leftEdge") }
    static var displayRightEdge: String { text("display.rightEdge") }
    static var displayOuterEdge: String { text("display.outerEdge") }
    static var displayPartialShared: String { text("display.partialShared") }
    static var displayFullyShared: String { text("display.fullyShared") }
    static var displayPartialSharedUnavailable: String { text("display.partialSharedUnavailable") }
    static var displayFullySharedUnavailable: String { text("display.fullySharedUnavailable") }

    static var mapCard: String { text("map.card") }
    static var mapIntro: String { text("map.intro") }
    static var mapStateOff: String { text("map.stateOff") }
    static var mapStateOuter: String { text("map.stateOuter") }

    static var shortcutStashFront: String { text("shortcut.stashFront") }
    static var shortcutStashFrontNote: String { text("shortcut.stashFront.note") }
    static var shortcutScopeAll: String { text("shortcut.scopeAll") }
    static var shortcutScopeAllNote: String { text("shortcut.scopeAll.note") }
    static func shortcutTaken(_ owner: String) -> String {
        String(format: text("shortcut.taken"), owner)
    }
    static func shortcutSystemClash(_ note: String) -> String {
        String(format: text("shortcut.systemClash"), note)
    }

    static var systemLaunchAtLogin: String { text("system.launchAtLogin") }
    static var systemMenuBarIcon: String { text("system.menuBarIcon") }
    static var systemMenuBarIconNote: String { text("system.menuBarIcon.note") }
    static var systemAx: String { text("system.ax") }
    static var systemGranted: String { text("system.granted") }
    static var systemGrant: String { text("system.grant") }
    static var systemAccessNote: String { text("system.access.note") }

    static var systemEffects: String { text("system.effects") }
    static var systemEffectsNote: String { text("system.effects.note") }
    static var systemMergedStrip: String { text("system.merged") }
    static var systemMergedStripNote: String { text("system.merged.note") }

    static var alertRescueTitle: String { text("alert.rescue.title") }
    static var alertRescueBody: String { text("alert.rescue.body") }
    static var alertRescueOpenSettings: String { text("alert.rescue.openSettings") }
    static var alertRescueLater: String { text("alert.rescue.later") }
    static var menuSettings: String { text("menu.settings") }
    static var menuQuit: String { text("menu.quit") }

    static var seamLimitationTitle: String { text("seam.limitation.title") }
    static var seamFullscreenDisabled: String { text("seam.fullscreenDisabled") }
    static var seamRevealFailed: String { text("seam.revealFailed") }

    static var pinRelease: String { text("pin.release") }
    static var pinPlace: String { text("pin.place") }

    static var aboutOfflineLine: String { text("about.offlineLine") }
    static var aboutCardPrivacy: String { text("about.cardPrivacy") }
    static var aboutPrivacyBody: String { text("about.privacy.body") }
    static var aboutPrivacyAx: String { text("about.privacy.ax") }

    static var tintCustom: String { text("tint.custom") }

    static var chordUndo: String { text("chord.undo") }
    static var chordRedo: String { text("chord.redo") }
    static var chordCut: String { text("chord.cut") }
    static var chordCopy: String { text("chord.copy") }
    static var chordPaste: String { text("chord.paste") }
    static var chordSelectAll: String { text("chord.selectAll") }
    static var chordFind: String { text("chord.find") }
    static var chordClose: String { text("chord.close") }
    static var chordMinimize: String { text("chord.minimize") }
    static var chordHide: String { text("chord.hide") }
    static var chordQuit: String { text("chord.quit") }
    static var chordSwitchApp: String { text("chord.switchApp") }
    static var chordSwitchWindow: String { text("chord.switchWindow") }
    static var chordSpotlight: String { text("chord.spotlight") }
    static var chordScreenshotFull: String { text("chord.screenshotFull") }
    static var chordScreenshotArea: String { text("chord.screenshotArea") }
    static var chordScreenshotPanel: String { text("chord.screenshotPanel") }
    static var chordForceQuit: String { text("chord.forceQuit") }
}
