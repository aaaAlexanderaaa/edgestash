#!/usr/bin/env python3
"""Compile and run the session replay with the production sources and an isolated home."""
import argparse
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logic-dir", type=Path, help="Reuse the native runner's logic library and bridge.")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    env = os.environ.copy()
    xcode = Path("/Applications/Xcode.app/Contents/Developer")
    if xcode.is_dir():
        env.setdefault("DEVELOPER_DIR", str(xcode))
    elif (
        "SDKROOT" not in env
        and not Path("/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib").exists()
        and Path("/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk").is_dir()
    ):
        env["SDKROOT"] = "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"

    with tempfile.TemporaryDirectory(prefix="edgestash-session-replay-") as tmp:
        work = Path(tmp).resolve()
        home = work / "home"
        home.mkdir()
        artifacts = args.logic_dir.resolve() if args.logic_dir else work
        target = f"{platform.machine()}-apple-macosx12.0"
        flags = ["-swift-version", "5", "-target", target, "-module-cache-path",
                 str(artifacts / "module-cache"), "-parse-as-library", "-whole-module-optimization"]

        def run(argv, **kwargs):
            subprocess.run(argv, cwd=root, env=env, check=True, **kwargs)

        if not args.logic_dir:
            run(["xcrun", "swiftc", *flags, "-module-name", "EdgeStashLogic",
                 "-emit-module", "-emit-module-path", artifacts / "EdgeStashLogic.swiftmodule",
                 "-emit-library", "-static", "-o", artifacts / "libEdgeStashLogic.a",
                 *sorted((root / "Sources/EdgeStashLogic").glob("*.swift"))])
            run(["xcrun", "clang", "-target", target, "-fobjc-arc", "-c",
                 root / "Sources/EdgeStash/Engine/DisplaySpaceBridge.m", "-o", artifacts / "bridge.o"])

        app = sorted(p for p in (root / "Sources/EdgeStash").rglob("*.swift") if p.name != "main.swift")
        executable = work / "session-recovery-replay"
        # Private state is accessible only to this replay executable, for exact lifecycle fixtures.
        run(["xcrun", "swiftc", *flags, "-Xfrontend", "-disable-access-control", "-module-name",
             "SessionRecoveryReplay", "-I", artifacts, "-L", artifacts, "-lEdgeStashLogic",
             *app, artifacts / "bridge.o", root / "NativeTests/SessionRecoveryReplay.swift", "-o", executable])
        for lproj in sorted((root / "Sources/EdgeStash/Resources").glob("*.lproj")):
            if lproj.is_dir():
                shutil.copytree(lproj, work / lproj.name)
        env["CFFIXED_USER_HOME"] = str(home)
        started = time.monotonic()
        run([executable], timeout=3)
        print(f"Session replay runtime: {time.monotonic() - started:.2f}s.")


if __name__ == "__main__":
    main()
