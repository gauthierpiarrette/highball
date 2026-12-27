import XCTest
@testable import HighballKit

/// Existing English copy assertions must not depend on the developer's macOS language.
/// The argument domain is process-local: no preference file or installed app is changed.
class EnglishCopyTestCase: XCTestCase {
    private var savedArguments: [String: Any] = [:]
    override func setUp() {
        super.setUp()
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = savedArguments
        arguments["HighballLanguage"] = "en"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
    override func tearDown() {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
        super.tearDown()
    }
}

final class L10nTests: EnglishCopyTestCase {
    private func use(_ language: String) {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["HighballLanguage"] = language
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func testOverrideAndSystemPreferenceOrder() {
        XCTAssertEqual(L10n.language(override: "zh-Hans", preferredLanguages: ["fr-FR"]), .zhHans)
        XCTAssertEqual(L10n.language(override: "en", preferredLanguages: ["zh-Hans-CN"]), .en)
        XCTAssertEqual(L10n.language(override: "fr", preferredLanguages: ["en-US"]), .fr)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["en-US", "zh-Hans"]), .en)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["fr-CA", "en"]), .fr)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["zh-CN"]), .zhHans)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["zh-Hans-SG"]), .zhHans)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["zh-Hant-TW", "en"]), .en)
        XCTAssertEqual(L10n.language(override: "invalid", preferredLanguages: ["fr"]), .fr)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["de-DE"]), .en)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: []), .en)
    }

    func testAllLanguagesAndFallbackPreserveUnknownContent() {
        for language in [L10n.Language.en, .fr, .ru, .zhHans] {
            let unknown = "New upstream text: 100% /tmp/game.exe\nWine DXVK DXMT D3DMetal"
            XCTAssertEqual(L10n.translate(unknown, language: language), unknown)
        }
        XCTAssertEqual(L10n.translate("Cancel", language: .en), "Cancel")
        XCTAssertEqual(L10n.translate("Cancel", language: .fr), "Annuler")
        XCTAssertEqual(L10n.translate("Cancel", language: .zhHans), "取消")
        XCTAssertEqual(L10n.translate("Finding your games…", language: .fr), "Recherche de vos jeux…")
        XCTAssertEqual(L10n.translate("Finding your games…", language: .zhHans), "Finding your games…")
        XCTAssertEqual(L10n.translate("Disconnect Epic", language: .en), "Disconnect Epic")
        XCTAssertEqual(L10n.translate("Disconnect Epic", language: .fr), "Déconnecter Epic")
        XCTAssertEqual(L10n.translate("Disconnect Epic", language: .zhHans), "断开 Epic 连接")
        use("fr")
        XCTAssertEqual(L10n.currentLanguage, .fr)
        XCTAssertEqual(L10n.translate("Cancel"), "Annuler")
    }

    func testRussianOverrideAndPreferredLanguages() {
        for tag in ["ru", "ru-RU", "ru_KZ", "RU-by"] {
            XCTAssertEqual(L10n.language(override: tag, preferredLanguages: ["fr"]), .ru)
            XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["de", tag, "en"]), .ru)
        }
        XCTAssertEqual(L10n.language(override: "en", preferredLanguages: ["ru"]), .en)
        XCTAssertEqual(L10n.language(override: nil, preferredLanguages: ["fr", "ru"]), .fr)
        XCTAssertEqual(L10n.language(override: "unknown", preferredLanguages: ["rus", "en"]), .en)
        use("ru-RU")
        XCTAssertEqual(L10n.currentLanguage, .ru)
        XCTAssertEqual(L10n.translate("Get started"), "Начать")
        XCTAssertEqual(L10n.translate("Play"), "Играть")
        XCTAssertEqual(L10n.translate("Play without updating"), "Играть без обновления")
        use("en")
        XCTAssertEqual(L10n.translate("Play"), "Play")
    }

    func testRussianFormattingPreservesGameNamesPathsAndNewlines() {
        use("ru")
        let title = "Highball 100% %@ /tmp/Игра.exe"
        XCTAssertEqual(L10n.format("Starting %@", title), "Запуск " + title)
        XCTAssertEqual(String(format: L10n.translate("%@%% of players"), "12"), "12% игроков")
        XCTAssertEqual(String(format: L10n.translate("Setting up %@: %@ (%d of %d)"), title, "VC++", 2, 3),
                       "Настройка " + title + " — VC++ (2 из 3)")
        let prompt = L10n.format("Installed version: %@\nAvailable version: %@\n\nUpdate now or play the installed version.", "1.1", "1.2")
        XCTAssertTrue(prompt.hasPrefix("Установленная версия: 1.1\nДоступная версия: 1.2\n\n"))
        let path = URL(fileURLWithPath: "/tmp/Игра 100%.")
        XCTAssertTrue(HighballPaths.windowsPathProblem(path, language: .ru)?.contains("«Игра 100%.»") == true)
        XCTAssertTrue(HighballPaths.windowsPathProblem(path)?.hasPrefix("Wine can't use") == true)
    }

    func testRussianContainersUseOneTermAcrossSettingsAndLegacyLabels() {
        use("ru")
        for key in ["Environments", "Bottles"] {
            XCTAssertEqual(L10n.translate(key), "Контейнеры")
        }
        XCTAssertEqual(L10n.translate("Environment"), "Контейнер")
        XCTAssertEqual(L10n.translate("New environment…"), "Новый контейнер…")
        XCTAssertEqual(L10n.translate("New Bottle"), "Новый контейнер")
        XCTAssertEqual(L10n.translate("Environment settings…"), "Настройки контейнера…")
    }

    func testRussianDiagnosticsKeepRawDetailsAndSubstitutions() {
        use("ru")
        let name = "Моя игра 100% %@"
        let message = "bottle '\(name)' already exists"
        let error = HighballError.invalid(message)
        XCTAssertEqual(Recovery.describe(error).headline, "Контейнер «\(name)» уже существует.")
        XCTAssertEqual(error.description, "invalid: " + message)
        let missing = Recovery.describe(HighballError.missing("winetricks in engine ID-42"))
        XCTAssertEqual(missing.meaning, "winetricks в движке ID-42")
        let epic = "Epic did not confirm that the repair completed. Try Play again to finish the repair."
        let details = "\n[log] 20% \n/tool/path"
        let title = Recovery.describe(HighballError.failed(epic + details)).headline
        XCTAssertTrue(title.hasPrefix("Epic не подтвердил"))
        XCTAssertTrue(title.hasSuffix(details))
        XCTAssertEqual(L10n.diagnostic("Play" + details), "Play" + details)
        let version = "The \(name) engine needs macOS 27.0 or later, and this Mac runs macOS 26.5."
        XCTAssertEqual(L10n.diagnostic(version), "Для движка \(name) требуется macOS 27.0 или новее. На этом Mac установлена macOS 26.5.")
        XCTAssertEqual(L10n.diagnostic("Third party: " + message), "Third party: " + message)
        XCTAssertEqual(L10n.diagnostic("A program is still running in " + name), "A program is still running in " + name)
        use("en")
        XCTAssertEqual(Recovery.describe(error).headline, message)
        XCTAssertEqual(L10n.diagnostic(version), version)
    }

    func testRussianDayForms() {
        use("ru")
        let start = Date(timeIntervalSince1970: 0)
        for (days, expected) in [(2, "2 дня назад"), (5, "5 дней назад"), (11, "11 дней назад"),
                                 (21, "21 день назад"), (22, "22 дня назад"), (25, "25 дней назад")] {
            let today = start.addingTimeInterval(Double(days) * 86_400)
            XCTAssertEqual(GamePageCopy.freshness("1970-01-01", today: today), expected)
        }
    }

    func testRussianDisplayDoesNotChangeProgressParsingOrRecovery() {
        use("ru")
        let stage = "Step 2 of 3 — Game %@.exe"
        XCTAssertEqual(L10n.activityStage(stage), "Шаг 2 из 3 — Game %@.exe")
        XCTAssertEqual(ActivityText.steps(in: stage)?.done, 2)
        XCTAssertEqual(ActivityText.transfer(received: 2 << 20, total: 4 << 20, rate: nil), "2 из 4 МБ")
        XCTAssertEqual(ActivityText.transfer(received: 512 * 1024, total: nil, rate: nil), "512 КБ")
        XCTAssertEqual(ActivityText.transfer(received: 1 << 30, total: 2 << 30, rate: 1.5 * 1_048_576),
                       "1,0 из 2,0 ГБ · 1,5 МБ/с")
        let error = Recovery.describe(HighballError.engineDamaged(engine: "ID-42", files: ["ntdll.dll"]))
        XCTAssertEqual(error.action, .reinstallEngine("ID-42"))
        XCTAssertTrue(error.meaning.contains("ntdll.dll"))
        XCTAssertTrue(error.meaning.contains("ID-42"))
        let route = Uninstall.Route.epic(appName: "Game")
        let prompt = Uninstall.confirmation(route: route, sizeOnDisk: 0, language: .ru)
        XCTAssertTrue(prompt.contains(L10n.translate("Keep save data")))
        XCTAssertTrue(prompt.contains(L10n.translate("Delete save data too")))
        XCTAssertTrue(Uninstall.confirmation(route: route, sizeOnDisk: 0).hasPrefix("The Epic tools"))
    }

    func testChineseDynamicValuesAndPositionalFormatting() {
        use("zh-Hans")
        let title = "Starting %@ 100% 游戏 /tmp/A.exe"
        XCTAssertEqual(L10n.format("Starting %@", title), "正在启动 " + title)
        XCTAssertEqual(String(format: L10n.translate("Try %@ for %@ next time?"), "DXMT", "Game"),
                       "下次运行 Game 时尝试使用 DXMT？")
        XCTAssertEqual(String(format: L10n.translate("%@%% of players"), "12"), "12% 的玩家")
        XCTAssertEqual(String(format: L10n.translate("Setting up %@: %@ (%d of %d)"), "Game", "VC++", 2, 3),
                       "正在配置 Game：VC++（第 2 项，共 3 项）")
    }

    func testPreferenceSwitchBetweenChineseAndEnglishKeepsFallback() {
        let newKey = "Future upstream feature %@"
        for (code, language, cancel) in [("zh-Hans", L10n.Language.zhHans, "取消"),
                                         ("en", .en, "Cancel"),
                                         ("zh-Hans", .zhHans, "取消")] {
            use(code)
            XCTAssertEqual(L10n.currentLanguage, language)
            XCTAssertEqual(L10n.translate("Cancel"), cancel)
            XCTAssertEqual(L10n.translate(newKey), newKey)
            XCTAssertEqual(L10n.format(newKey, "Game.exe"), "Future upstream feature Game.exe")
        }
    }

    func testChineseVerdictAndCurrentUpstreamPlan() throws {
        use("zh-Hans")
        let verdict = GamePageCopy.verdict(nil, myChip: "Apple M4 Pro")
        XCTAssertTrue(verdict.headline.contains("M4 Pro"))
        XCTAssertFalse(verdict.headline.contains("Nobody"))
        let plans = GamePageCopy.willDo(nil, recipe: nil, applied: false, bottleRenderer: .dxmt,
                                      explicit: true, needsDirect3D12: true)
        XCTAssertTrue(plans[0].text.contains("DirectX 12"))
        XCTAssertTrue(plans[0].text.contains("DXMT"))
        XCTAssertTrue(plans[0].text.contains("环境"))
        XCTAssertEqual(GamePageCopy.describe(.frameCap(60)), "将帧率限制为 60")
    }

    func testRecoveryPreservesActionAndArgumentOrder() {
        use("zh-Hans")
        let broken = Recovery.describe(HighballError.engineDamaged(engine: "engine-ID", files: ["ntdll.dll"]))
        XCTAssertTrue(broken.meaning.contains("ntdll.dll 从引擎 engine-ID 中丢失"))
        XCTAssertEqual(broken.action, .reinstallEngine("engine-ID"))
        let error = Recovery.describe(HighballError.processFailed(command: "gogdl download", status: 1, output: "raw error"))
        XCTAssertEqual(error.headline, "GOG 因错误而停止。")
        XCTAssertEqual(error.action, .retry)
        let raw = "Unknown upstream error: /tmp/Game.exe 100%"
        XCTAssertEqual(Recovery.describe(HighballError.failed(raw)).headline, raw)
    }

    func testUninstallExplainsSaveDataWithoutChangingRoute() {
        let route = Uninstall.Route.epic(appName: "Game")
        let text = Uninstall.confirmation(route: route, sizeOnDisk: 0, language: .zhHans)
        XCTAssertTrue(text.contains("不会备份任何内容"))
        XCTAssertTrue(text.contains("Epic 云存档都会保留"))
        XCTAssertTrue(Uninstall.isActionable(route))
        XCTAssertTrue(Uninstall.confirmation(route: route, sizeOnDisk: 0).hasPrefix("The Epic tools"))
    }

    func testChineseTransferKeepsGigabyteSupportAndStepParsing() {
        use("zh-Hans")
        XCTAssertEqual(ActivityText.transfer(received: 1 << 30, total: 2 << 30, rate: nil), "1.0 / 2.0 GB")
        XCTAssertEqual(ActivityText.transfer(received: 512 * 1024, total: 1024 * 1024, rate: nil), "0 / 1 MB")
        XCTAssertEqual(L10n.activityStage("Step 2 of 3 — Game %@.exe"), "第 2 步，共 3 步 — Game %@.exe")
        XCTAssertEqual(L10n.activityStage("Steam is updating itself — 1,000 of 2,000 KB"), "Steam 正在更新 — 1,000 / 2,000 KB")
        XCTAssertEqual(L10n.activityStage("Unrecognized future stage"), "Unrecognized future stage")
        XCTAssertEqual(ActivityText.steps(in: "Step 2 of 3 — Game.exe")?.done, 2)
        XCTAssertEqual(ActivityText.fraction(received: 50, total: 100), 0.5)
    }
}
