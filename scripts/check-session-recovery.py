#!/usr/bin/env python3
"""Replay current session recovery and named requests with injected boundaries."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session-source", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    work = root / ".build/session-recovery-replay"
    work.mkdir(parents=True, exist_ok=True)
    environment = os.environ.copy()
    environment["CLANG_MODULE_CACHE_PATH"] = str(work / "module-cache")
    environment["SWIFTPM_MODULECACHE_OVERRIDE"] = str(work / "module-cache")
    xcode = Path("/Applications/Xcode.app/Contents/Developer")
    if xcode.is_dir() and "DEVELOPER_DIR" not in environment:
        environment["DEVELOPER_DIR"] = str(xcode)
    options = ["--disable-sandbox", "--cache-path", str(work / "swiftpm-cache"),
               "--config-path", str(work / "swiftpm-config"),
               "--security-path", str(work / "swiftpm-security")]
    subprocess.run(["swift", "build", *options, "--product", "EdgeStashLogicTests"],
                   cwd=root, env=environment, check=True)
    binary_dir = Path(subprocess.check_output(["swift", "build", *options, "--show-bin-path"],
                      cwd=root, env=environment, text=True).strip())
    source = args.session_source or root / "Sources/EdgeStash/Engine/StashSession.swift"
    driver = root / "NativeTests/SessionRecoveryReplay.swift"
    methods = ["reconcileScreenSetPresentation", "confirmScreenSetPresentation",
               "cancelPresentationConfirmation", "deferPendingPresentation",
               "cancelPendingRecovery", "cancelPendingPlacement", "prepareForScreenSetChange", "applyScreenSetSlot",
               "rehideCollapsed", "collapse", "confirmOwnedMinimize", "expand",
               "prepareAndExpandSharedMinimize", "placeSeamFrame", "commitSeamReveal",
               "advancePendingSeamReveal", "reconcilePendingWindowWrites",
               "finishScreenSetRepair", "finishExpand", "finishCollapse",
               "runPendingPresentation", "adoptSeamRecollapse", "refreshSeamSpaceAvailability",
               "requestPresentation", "performPresentation", "performExpand", "performCollapse",
               "setPresentation", "toggleFromShortcut", "expandFromDock", "mergeReveal", "mergeHide",
               "canBeginHoverReveal", "hideMarkerForSpaceChange", "undoPresentation", "releaseOwnedMinimize"]
    native = source.read_text()
    def extract(text, name, kind="func"):
        start = re.search(r"^    (?:private )?" + kind + " " + re.escape(name) + r"\b", text, re.M)
        if not start:
            raise SystemExit(f"Missing live {kind}: {name}")
        end = re.search(r"^    }$", text[start.start():], re.M)
        if not end:
            raise SystemExit(f"Missing end of {kind}: {name}")
        return text[start.start():start.start() + end.end()]
    extracted = [extract(native, name) for name in methods]
    bodies = "\n\n".join(extracted).replace("ProcessInfo.processInfo.systemUptime", "ReplayClock.now")
    engine = root / "Sources/EdgeStash/Engine/StashEngine.swift"
    rescue = root / "Sources/EdgeStash/Engine/StashRescue.swift"
    preference_types = root / "Sources/EdgeStash/Preferences/PreferenceTypes.swift"
    merge = root / "Sources/EdgeStash/Overlay/StashMergeCoordinator.swift"
    models = root / "Sources/EdgeStash/Overlay/StashMergeStrip.swift"
    engine_methods = ["handleAppShortcut", "applyPresentationCommand", "applyShowAll"]
    engine_methods += ["remember", "preferred"]
    driver_text = driver.read_text().replace("    // INSERT_CURRENT_SESSION_METHODS", bodies)
    session_state = [re.search(r"^    (?:private )?var " + name + r"[^\n]+", native, re.M).group()
                     for name in ["desiredPresentationIsExpanded", "acceptsPresentationRequests", "windowHiddenForSpace"]]
    session_state.append(extract(native, "markerHiddenForSpace", kind="var"))
    driver_text = driver_text.replace("    // INSERT_CURRENT_SESSION_STATE", "\n".join(session_state))
    rescue_text = rescue.read_text()
    rescue_body = rescue_text[rescue_text.index("    static func clear("):rescue_text.rindex("\n}")]
    driver_text = driver_text.replace("    // INSERT_CURRENT_RESCUE_METHODS",
                                     extract(rescue_text, "Deferred", kind="struct") + "\n\n"
                                     + rescue_body.replace("AXUIElementCreateApplication(", "replayApplicationElement("))
    driver_text = driver_text.replace("// INSERT_CURRENT_RESCUE_TYPES", preference_types.read_text())
    driver_text = driver_text.replace("    // INSERT_CURRENT_ENGINE_METHODS",
                                     "\n\n".join(extract(engine.read_text(), name) for name in engine_methods))
    # Whole coordinator, including reconciliation and both hover gates. Only
    # its clock and UI/session boundaries are injected, never its decisions.
    merge_text = merge.read_text().replace("Date()", "ReplayClock.date").replace(
        "ticket.deadline.timeIntervalSinceNow", "ticket.deadline.timeIntervalSince(ReplayClock.date)")
    driver_text = driver_text.replace("// INSERT_CURRENT_MERGE_COORDINATOR", merge_text)
    driver_text = driver_text.replace("// INSERT_CURRENT_MERGE_MODELS",
                                     models.read_text().split("final class StashMergeStrip:")[0])
    combined = work / "SessionRecoveryReplay.swift"
    combined.write_text(driver_text)
    objects = sorted((binary_dir / "EdgeStashLogic.build").glob("*.swift.o"))
    if not objects:
        raise SystemExit("No current EdgeStashLogic object files found")
    binary = work / "session-recovery-replay"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    "-module-cache-path", environment["CLANG_MODULE_CACHE_PATH"],
                    "-I", str(binary_dir / "Modules"), str(combined),
                    *map(str, objects), "-o", str(binary)], cwd=root, env=environment, check=True)
    replay = subprocess.run([str(binary)], cwd=root, env=environment, capture_output=True, text=True)
    try:
        result = json.loads(replay.stdout)
    except json.JSONDecodeError:
        raise SystemExit(replay.stderr or f"Session replay exited {replay.returncode} without JSON output")
    result["methods"] = methods
    result["engineMethods"] = engine_methods
    result["mergeCoordinator"] = "entire current StashMergeCoordinator with injected clock and UI"
    result["clockInjection"] = "ProcessInfo.processInfo.systemUptime replaced by ReplayClock.now"
    result["inputSHA256"] = {
        str(path.relative_to(root)) if path.is_relative_to(root) else str(path):
        hashlib.sha256(path.read_bytes()).hexdigest()
        for path in [source, engine, rescue, preference_types, merge, models, driver, Path(__file__).resolve(),
                     *sorted((root / "Sources/EdgeStashLogic").glob("*.swift"))]
    }
    output = json.dumps(result, indent=2, sort_keys=True) + "\n"
    (work / "result.json").write_text(output)
    print(output, end="")
    if replay.stderr:
        print(replay.stderr, end="")
    raise SystemExit(replay.returncode)


if __name__ == "__main__":
    main()
