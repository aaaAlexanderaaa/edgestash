#!/usr/bin/env python3
"""Check the app target's Swift source membership without requiring Xcode."""
from pathlib import Path
import json
import os
import re
import sys


def parse(text):
    # OpenStep dictionaries and arrays used by Xcode. Skip comments, not the
    # group or file names in quoted strings that happen to contain slashes.
    tokens = re.finditer(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,"]+', text, re.S)
    stream = (m[0] for m in tokens if not m[0].startswith(("//", "/*")))
    current = next(stream, None)

    def take(expected=None):
        nonlocal current
        value = current
        if value is None or (expected is not None and value != expected):
            raise ValueError(f"expected {expected or 'value'}, got {value!r}")
        current = next(stream, None)
        return value

    def value():
        if current == "{":
            take("{")
            result = {}
            while current != "}":
                key = take()
                take("=")
                result[key.strip('"')] = value()
                take(";")
            take("}")
            return result
        if current == "(":
            take("(")
            result = []
            while current != ")":
                result.append(value())
                if current != ")":
                    take(",")
            take(")")
            return result
        raw = take()
        return json.loads(raw) if raw.startswith('"') else raw

    result = value()
    if current is not None:
        raise ValueError(f"unexpected trailing token {current!r}")
    return result


def target_sources(project):
    objects = project["objects"]
    root = objects[project["rootObject"]]
    targets = [objects[t] for t in root["targets"]
               if objects[t]["isa"] == "PBXNativeTarget" and objects[t]["name"] == "EdgeStash"]
    if len(targets) != 1:
        raise ValueError("expected one EdgeStash native target")
    phases = [objects[p] for p in targets[0]["buildPhases"] if objects[p]["isa"] == "PBXSourcesBuildPhase"]
    if not phases:
        raise ValueError("EdgeStash has no Sources build phase")

    parents = {}
    for group, obj in objects.items():
        if obj["isa"] == "PBXGroup":
            for child in obj["children"]:
                parents.setdefault(child, []).append(group)

    def path(ref, seen=()):
        if ref in seen:
            raise ValueError(f"group cycle at {ref}")
        obj = objects[ref]
        tree = obj["sourceTree"]
        if tree == "SOURCE_ROOT" or (ref == root["mainGroup"] and tree == "<group>"):
            base = Path()
        elif tree == "<group>" and len(parents.get(ref, [])) == 1:
            base = path(parents[ref][0], (*seen, ref))
        else:
            raise ValueError(f"cannot resolve {ref} ({obj.get('path', '')}, {tree}) to one project path")
        return base / obj.get("path", "")

    sources = set()
    for phase in phases:
        for build in phase["files"]:
            ref = objects[build]["fileRef"]
            obj = objects[ref]
            if obj["isa"] != "PBXFileReference" or "path" not in obj:
                raise ValueError(f"unresolved source file reference {ref} in build file {build}")
            if obj["path"].endswith(".swift"):
                name = Path(os.path.normpath(path(ref)))
                if Path("Sources/EdgeStash") not in name.parents:
                    raise ValueError(f"app Swift source outside Sources/EdgeStash: {name} ({ref})")
                if name in sources:
                    raise ValueError(f"duplicate Swift source in app target: {name}")
                sources.add(name)
    return sources


def main(root):
    project = "EdgeStash.xcodeproj/project.pbxproj"
    try:
        sources = target_sources(parse((root / project).read_text()))
    except (KeyError, TypeError, ValueError, OSError) as error:
        print(f"{project}: {error}", file=sys.stderr)
        return 1
    disk = {p.relative_to(root) for p in (root / "Sources/EdgeStash").rglob("*.swift") if p.is_file()}
    for label, paths in [("Missing from", disk - sources), ("Stale in", sources - disk)]:
        if paths:
            print(f"{label} {project}:", file=sys.stderr)
            for name in sorted(paths):
                print(f"  {name}", file=sys.stderr)
    if disk != sources:
        return 1
    print(f"Xcode app target matches all {len(sources)} Swift sources.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(Path(__file__).resolve().parents[1]))
