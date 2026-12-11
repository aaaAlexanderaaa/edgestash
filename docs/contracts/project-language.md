---
doc_type: contract
status: current
authority: normative
implementation: implemented
verification_status: partial
updated: 2026-12-11
---

# Project language and app localization

Engineering text uses English throughout the repository, while the EdgeStash
application interface is localized in English (`en`) and Simplified Chinese
(`zh-Hans`).

- Source code, code comments, contracts, design documents, diagnostic tools,
  diagnostic logs, and GitHub release notes use English. `README_cn.md` remains
  the Chinese introduction.
- Application copy lives in standard macOS `.lproj` resource tables under
  `Sources/EdgeStash/Resources/{en,zh-Hans}.lproj/` (`Localizable.strings` and
  `InfoPlist.strings`) and is declared in `Sources/Info.plist` via
  `CFBundleLocalizations`.
- The interface follows macOS preferred languages by default (`system`):
  Simplified Chinese tags (`zh-Hans`, `zh-Hans-CN`, `zh-CN`, `zh-SG`, `zh`)
  resolve to `zh-Hans`; unsupported locales fall back to `en`.
- Users can also choose **Follow system**, **English**, or **Simplified Chinese** live in
  Settings → General → System, stored in schema v4 as `appLanguage`.
- `scripts/check-project-language.py`, invoked by the expectation check:
  1. Rejects CJK ideographs outside `README_cn.md` and
     `Sources/EdgeStash/Resources/*.lproj/*.strings`.
  2. Validates `.strings` syntax, duplicate keys, key parity across all shipped
     `.lproj` catalogs, format-specifier parity (`%@`, `%d`, `%ld`, positional
     specifiers), and coverage of every literal `L10n.text("...")` call site in
     `Sources/EdgeStash`.

Window behavior, permissions, local-first boundaries, and the behavior grammar
retain their existing rules.
