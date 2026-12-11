import EdgeStashLogic

func runLocalizationPolicyTests(_ expect: (Bool, String) -> Void) {
    expect(
        LocalizationPolicy.resolvedCode(preference: .en, preferredLanguages: ["zh-Hans-CN"]) == "en",
        "explicit English overrides a Simplified Chinese system locale"
    )
    expect(
        LocalizationPolicy.resolvedCode(preference: .zhHans, preferredLanguages: ["en-US"]) == "zh-Hans",
        "explicit Simplified Chinese overrides an English system locale"
    )
    for tag in ["zh-Hans", "zh-Hans-CN", "zh-Hans-SG", "zh-Hans-US", "zh-CN", "zh_CN", "zh-SG", "zh"] {
        expect(
            LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: [tag]) == "zh-Hans",
            "system locale \(tag) resolves to zh-Hans"
        )
    }
    for tag in ["zh-Hant", "zh-Hant-TW", "zh-Hant-HK", "zh-TW", "zh-HK", "zh-MO"] {
        expect(
            LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: [tag]) == "en",
            "unshipped Traditional Chinese tag \(tag) falls back to English"
        )
    }
    expect(
        LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: ["en-CN", "zh-Hans-CN"]) == "en",
        "primary English on a China-region Mac stays English"
    )
    expect(
        LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: ["ja-JP", "zh-Hans-CN"]) == "zh-Hans",
        "secondary Simplified Chinese matches when the primary language is unshipped"
    )
    expect(
        LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: ["fr-FR", "de-DE"]) == "en",
        "unsupported language lists fall back to English"
    )
    expect(
        LocalizationPolicy.resolvedCode(preference: .system, preferredLanguages: []) == "en",
        "empty system language lists fall back to English"
    )
}
