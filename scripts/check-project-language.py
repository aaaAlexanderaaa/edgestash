#!/usr/bin/env python3
"""Check project language boundaries and .lproj localization catalog parity."""
from collections import Counter
from pathlib import Path
import platform
import re
import subprocess
import sys


LOCALES = ("en", "zh-Hans")
TABLES = ("Localizable.strings", "InfoPlist.strings")
# Matches printf-style Objective-C/Foundation format specifiers (skipping '%%').
FORMAT_SPEC = re.compile(
    r"%%|%(?:(\d+)\$)?[-+#0 ]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|L|z|t|j)?([@dDuUxXoOfeEgGcCsSpaAF])"
)


def parse_strings(path: Path) -> tuple[dict[str, str], list[str]]:
    """Parse an Apple .strings file, reporting syntax errors and duplicate keys."""
    text = path.read_text(encoding="utf-8")
    errors: list[str] = []
    entries: dict[str, str] = {}
    i, n = 0, len(text)

    def skip_ws_and_comments():
        nonlocal i
        while i < n:
            if text[i].isspace():
                i += 1
            elif text.startswith("//", i):
                nl = text.find("\n", i)
                i = n if nl == -1 else nl + 1
            elif text.startswith("/*", i):
                end = text.find("*/", i + 2)
                if end == -1:
                    errors.append(f"{path}: unterminated block comment")
                    i = n
                    return
                i = end + 2
            else:
                break

    def read_quoted() -> str | None:
        nonlocal i
        if i >= n or text[i] != '"':
            return None
        i += 1
        out: list[str] = []
        while i < n:
            ch = text[i]
            if ch == '"':
                i += 1
                return "".join(out)
            if ch == "\\":
                i += 1
                if i >= n:
                    errors.append(f"{path}: unterminated escape sequence")
                    return None
                esc = text[i]
                i += 1
                if esc == "n":
                    out.append("\n")
                elif esc == "r":
                    out.append("\r")
                elif esc == "t":
                    out.append("\t")
                elif esc in ('"', "\\"):
                    out.append(esc)
                elif esc.upper() == "U" and i + 4 <= n:
                    out.append(chr(int(text[i : i + 4], 16)))
                    i += 4
                else:
                    out.append(esc)
            else:
                out.append(ch)
                i += 1
        errors.append(f"{path}: unterminated string literal")
        return None

    while True:
        skip_ws_and_comments()
        if i >= n:
            break
        key = read_quoted()
        if key is None:
            line = text.count("\n", 0, i) + 1
            errors.append(f"{path}:{line}: expected quoted key")
            break
        skip_ws_and_comments()
        if i >= n or text[i] != "=":
            line = text.count("\n", 0, i) + 1
            errors.append(f"{path}:{line}: expected '=' after key {key!r}")
            break
        i += 1
        skip_ws_and_comments()
        value = read_quoted()
        if value is None:
            line = text.count("\n", 0, i) + 1
            errors.append(f"{path}:{line}: expected quoted value for key {key!r}")
            break
        skip_ws_and_comments()
        if i >= n or text[i] != ";":
            line = text.count("\n", 0, i) + 1
            errors.append(f"{path}:{line}: expected ';' after value for key {key!r}")
            break
        i += 1
        if key in entries:
            errors.append(f"{path}: duplicate key {key!r}")
        entries[key] = value
    return entries, errors


def format_signature(value: str) -> Counter[str]:
    """Return multiset of format specifier types so localized strings remain format-safe."""
    specs: list[str] = []
    for match in FORMAT_SPEC.finditer(value):
        if match.group(0) == "%%":
            continue
        # Preserve length modifier + conversion specifier (e.g. 'ld', '@', 'd')
        token = match.group(0)
        body = re.sub(r"^%(?:\d+\$)?[-+#0 ]*(?:\d+|\*)?(?:\.(?:\d+|\*))?", "", token)
        specs.append(body)
    return Counter(specs)


def is_localized_resource(path: Path, root: Path) -> bool:
    try:
        rel = path.relative_to(root / "Sources/EdgeStash/Resources")
    except ValueError:
        return False
    return len(rel.parts) == 2 and rel.parts[0].endswith(".lproj") and rel.parts[1].endswith(".strings")


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    listed = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        cwd=root, capture_output=True, check=True,
    )
    paths = sorted({root / name.decode() for name in listed.stdout.split(b"\0") if name})
    ideograph = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\U00020000-\U000323af]")
    failures: list[str] = []

    for path in paths:
        if not path.is_file():
            continue
        if path == root / "README_cn.md" or is_localized_resource(path, root):
            continue
        try:
            contents = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for line, text in enumerate(contents.splitlines(), 1):
            if ideograph.search(text):
                failures.append(f"{path.relative_to(root)}:{line}: non-English project text")

    res_root = root / "Sources/EdgeStash/Resources"
    parsed: dict[tuple[str, str], dict[str, str]] = {}
    for table in TABLES:
        for locale in LOCALES:
            file_path = res_root / f"{locale}.lproj" / table
            if not file_path.is_file():
                failures.append(f"missing localization file: {file_path.relative_to(root)}")
                continue
            entries, errors = parse_strings(file_path)
            failures.extend(errors)
            parsed[(locale, table)] = entries
            if platform.system() == "Darwin":
                lint = subprocess.run(["plutil", "-lint", "-s", str(file_path)], capture_output=True, text=True)
                if lint.returncode != 0:
                    failures.append(f"plutil lint failed for {file_path.relative_to(root)}: {lint.stderr.strip() or lint.stdout.strip()}")

        base = parsed.get(("en", table), {})
        for locale in LOCALES[1:]:
            other = parsed.get((locale, table), {})
            missing = sorted(set(base) - set(other))
            extra = sorted(set(other) - set(base))
            if missing:
                failures.append(f"{locale}.lproj/{table}: missing {len(missing)} key(s): {', '.join(missing[:10])}")
            if extra:
                failures.append(f"{locale}.lproj/{table}: extra {len(extra)} key(s): {', '.join(extra[:10])}")
            for key in sorted(set(base) & set(other)):
                if not other[key].strip():
                    failures.append(f"{locale}.lproj/{table}: empty value for {key!r}")
                if format_signature(base[key]) != format_signature(other[key]):
                    failures.append(
                        f"{locale}.lproj/{table}: format specifier mismatch for {key!r}: "
                        f"en={dict(format_signature(base[key]))} vs {locale}={dict(format_signature(other[key]))}"
                    )

    known = set(parsed.get(("en", "Localizable.strings"), {}))
    for path in (root / "Sources/EdgeStash").rglob("*.swift"):
        contents = path.read_text(encoding="utf-8")
        for identifier in re.findall(r'\b(?:L10n\.)?text\("([\w.]+)"\)', contents):
            if identifier not in known:
                failures.append(f"{path.relative_to(root)}: missing localized copy: {identifier}")

    for failure in failures:
        print(failure, file=sys.stderr)
    if failures:
        return 1
    print(
        f"Localization OK: {len(known)} Localizable entries and "
        f"{len(parsed.get(('en', 'InfoPlist.strings'), {}))} InfoPlist entries across {', '.join(LOCALES)}."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
