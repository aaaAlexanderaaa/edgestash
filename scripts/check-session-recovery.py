#!/usr/bin/env python3
"""Replay current session recovery and named requests with injected boundaries."""
import argparse
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile


def build_logic(root: Path, work: Path, env: dict[str, str], flags: list[str]) -> Path:
    sources = sorted((root / "Sources/EdgeStashLogic").glob("*.swift"))
    subprocess.run(
        [
            "xcrun", "swiftc", *flags, "-parse-as-library",
            "-module-name", "EdgeStashLogic",
            "-emit-module", "-emit-module-path", str(work / "EdgeStashLogic.swiftmodule"),
            "-emit-library", "-static", "-o", str(work / "libEdgeStashLogic.a"),
            *map(str, sources),
        ],
        cwd=root, env=env, check=True,
    )
    return work


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session-source", type=Path)
    parser.add_argument("--logic-dir", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    env = os.environ.copy()
    xcode = Path("/Applications/Xcode.app/Contents/Developer")
    if xcode.is_dir() and "DEVELOPER_DIR" not in env:
        env["DEVELOPER_DIR"] = str(xcode)

    with tempfile.TemporaryDirectory(prefix="edgestash-session-replay-") as tmp:
        work = Path(tmp)
        module_cache = work / "module-cache"
        module_cache.mkdir()
        flags = ["-swift-version", "5", "-target", f"{platform.machine()}-apple-macosx12.0",
                 "-module-cache-path", str(module_cache)]
        logic_dir = args.logic_dir or build_logic(root, work, env, flags)

        source = args.session_source or root / "Sources/EdgeStash/Engine/StashSession.swift"
        driver = root / "NativeTests/SessionRecoveryReplay.swift"
        methods = [
            "reconcileScreenSetPresentation", "confirmScreenSetPresentation",
            "cancelPresentationConfirmation", "deferPendingPresentation",
            "cancelPendingRecovery", "cancelPendingPlacement", "prepareForScreenSetChange", "applyScreenSetSlot",
            "rehideCollapsed", "collapse", "confirmOwnedMinimize", "expand",
            "prepareAndExpandSharedMinimize", "placeSeamFrame", "commitSeamReveal",
            "advancePendingSeamReveal", "reconcilePendingWindowWrites",
            "finishScreenSetRepair", "finishExpand", "finishCollapse",
            "runPendingPresentation", "adoptSeamRecollapse", "refreshSeamSpaceAvailability",
            "requestPresentation", "performPresentation", "performExpand", "performCollapse",
            "setPresentation", "toggleFromShortcut", "expandFromDock", "mergeReveal", "mergeHide",
            "canBeginHoverReveal", "hideMarkerForSpaceChange", "undoPresentation", "releaseOwnedMinimize",
        ]
        native = source.read_text()

        def extract(text: str, name: str, kind: str = "func") -> str:
            start = re.search(r"^    (?:private )?" + kind + " " + re.escape(name) + r"\b", text, re.M)
            if not start:
                raise SystemExit(f"Missing live {kind}: {name}")
            end = re.search(r"^    }$", text[start.start():], re.M)
            if not end:
                raise SystemExit(f"Missing end of {kind}: {name}")
            return text[start.start():start.start() + end.end()]

        bodies = "\n\n".join(extract(native, name) for name in methods).replace(
            "ProcessInfo.processInfo.systemUptime", "ReplayClock.now"
        )
        engine = root / "Sources/EdgeStash/Engine/StashEngine.swift"
        rescue = root / "Sources/EdgeStash/Engine/StashRescue.swift"
        preference_types = root / "Sources/EdgeStash/Preferences/PreferenceTypes.swift"
        merge = root / "Sources/EdgeStash/Overlay/StashMergeCoordinator.swift"
        models = root / "Sources/EdgeStash/Overlay/StashMergeStrip.swift"
        engine_methods = ["handleAppShortcut", "applyPresentationCommand", "applyShowAll", "remember", "preferred"]

        driver_text = driver.read_text().replace("    // INSERT_CURRENT_SESSION_METHODS", bodies)
        session_state = [
            re.search(r"^    (?:private )?var " + name + r"[^\n]+", native, re.M).group()
            for name in ["desiredPresentationIsExpanded", "acceptsPresentationRequests", "windowHiddenForSpace"]
        ]
        session_state.append(extract(native, "markerHiddenForSpace", kind="var"))
        driver_text = driver_text.replace("    // INSERT_CURRENT_SESSION_STATE", "\n".join(session_state))

        rescue_text = rescue.read_text()
        rescue_body = rescue_text[rescue_text.index("    static func clear("):rescue_text.rindex("\n}")]
        driver_text = driver_text.replace(
            "    // INSERT_CURRENT_RESCUE_METHODS",
            extract(rescue_text, "Deferred", kind="struct") + "\n\n"
            + rescue_body.replace("AXUIElementCreateApplication(", "replayApplicationElement("),
        )
        driver_text = driver_text.replace("// INSERT_CURRENT_RESCUE_TYPES", preference_types.read_text())
        driver_text = driver_text.replace(
            "    // INSERT_CURRENT_ENGINE_METHODS",
            "\n\n".join(extract(engine.read_text(), name) for name in engine_methods),
        )
        merge_text = merge.read_text().replace("Date()", "ReplayClock.date").replace(
            "ticket.deadline.timeIntervalSinceNow", "ticket.deadline.timeIntervalSince(ReplayClock.date)"
        )
        driver_text = driver_text.replace("// INSERT_CURRENT_MERGE_COORDINATOR", merge_text)
        driver_text = driver_text.replace(
            "// INSERT_CURRENT_MERGE_MODELS",
            models.read_text().split("final class StashMergeStrip:")[0],
        )

        combined = work / "SessionRecoveryReplay.swift"
        combined.write_text(driver_text)
        binary = work / "session-recovery-replay"
        subprocess.run(
            [
                "xcrun", "swiftc", *flags, "-parse-as-library",
                "-I", str(logic_dir), "-L", str(logic_dir), "-lEdgeStashLogic",
                str(combined), "-o", str(binary),
            ],
            cwd=root, env=env, check=True,
        )
        replay = subprocess.run([str(binary)], cwd=root, env=env)
        raise SystemExit(replay.returncode)


if __name__ == "__main__":
    main()
