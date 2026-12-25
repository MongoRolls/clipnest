import AppKit

enum PanelAppearance: String, CaseIterable {
    case system, dark, light
    var title: String { self == .system ? L("跟随系统") : (self == .dark ? L("深色") : L("浅色")) }
    var nsAppearance: NSAppearance? { self == .dark ? NSAppearance(named: .darkAqua) : (self == .light ? NSAppearance(named: .aqua) : nil) }
}

@MainActor
final class AppSettings {
    enum Key: String {
        case appearance = "panelAppearance", keyboard = "keyboardSettings"
        case language, directPaste, plainTextByDefault, paused, ignoredBundleIDs, historyLimit, backgroundIntensity, imageOCR
        case ignoreRemoteClipboard
        case windowPrivacy
    }

    static let historyLimits = Limits.historyChoices, backgroundIntensities = 5...30, defaultBackgroundIntensity = 8
    static let defaultIgnoredBundleOrder = ["com.apple.keychainaccess", "com.apple.Passwords"], defaultIgnoredBundleIDs = Set(defaultIgnoredBundleOrder)

    private let defaults: UserDefaults
    var mergeFormat: MergeFormat {
        get { defaults.string(forKey: "mergeFormat").flatMap(MergeFormat.init(rawValue:)) ?? .newline }
        set { defaults.set(newValue.rawValue, forKey: "mergeFormat") }
    }
    private var changingHistoryLimit = false
    var onChange: ((Key) -> Void)?
    var beforeKeyboardChange: ((KeyboardSettings, Set<HotKey.Slot>) throws -> Void)?
    var applyHistoryLimit: ((Int, @escaping (Result<Void, Error>) -> Void) -> Void)?
    private(set) var keyboard = KeyboardSettings(), keyboardLoadError: Error?, historyLimit: Int

    // 偏好在初始化时全量读入内存缓存，写入经 didSet 同步至 UserDefaults（init 不触发 didSet）。
    var appearance: PanelAppearance { didSet { sync(.appearance, oldValue, appearance) { $0.rawValue } } }
    var directPaste: Bool { didSet { sync(.directPaste, oldValue, directPaste) } }
    var plainTextByDefault: Bool { didSet { sync(.plainTextByDefault, oldValue, plainTextByDefault) } }
    var paused: Bool { didSet { sync(.paused, oldValue, paused) } }
    var windowPrivacy: Bool { didSet { sync(.windowPrivacy, oldValue, windowPrivacy) } }
    var ignoreRemoteClipboard: Bool { didSet { sync(.ignoreRemoteClipboard, oldValue, ignoreRemoteClipboard) } }
    var imageOCR: Bool { didSet { sync(.imageOCR, oldValue, imageOCR) } }
    var ignoredBundleIDs: Set<String> { didSet { sync(.ignoredBundleIDs, oldValue, ignoredBundleIDs) { $0.sorted() } } }
    var backgroundIntensity: Int {
        didSet {
            guard Self.backgroundIntensities.contains(backgroundIntensity) else { backgroundIntensity = oldValue; return }
            sync(.backgroundIntensity, oldValue, backgroundIntensity)
        }
    }
    var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            if language == .system { defaults.removeObject(forKey: "AppleLanguages") } else { defaults.set([language.rawValue], forKey: "AppleLanguages") }
            save(language.rawValue, for: .language)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let obj: (Key) -> Any? = { defaults.object(forKey: $0.rawValue) }
        appearance = (obj(.appearance) as? String).flatMap(PanelAppearance.init(rawValue:)) ?? .system
        language = Self.language(in: defaults)
        directPaste = obj(.directPaste) as? Bool ?? true
        plainTextByDefault = defaults.bool(forKey: Key.plainTextByDefault.rawValue)
        let savedBG = defaults.integer(forKey: Key.backgroundIntensity.rawValue)
        backgroundIntensity = Self.backgroundIntensities.contains(savedBG) ? savedBG : Self.defaultBackgroundIntensity
        paused = defaults.bool(forKey: Key.paused.rawValue)
        windowPrivacy = defaults.bool(forKey: Key.windowPrivacy.rawValue)
        ignoreRemoteClipboard = defaults.bool(forKey: Key.ignoreRemoteClipboard.rawValue)
        imageOCR = obj(.imageOCR) as? Bool ?? true
        ignoredBundleIDs = (obj(.ignoredBundleIDs) as? [String]).map(Set.init) ?? Self.defaultIgnoredBundleIDs
        let savedLim = defaults.integer(forKey: Key.historyLimit.rawValue)
        historyLimit = Self.historyLimits.contains(savedLim) ? savedLim : Limits.defaultHistory
        do { keyboard = try Self.readKeyboard(from: defaults) } catch { keyboardLoadError = error }
    }

    static func language(in defaults: UserDefaults) -> AppLanguage {
        defaults.string(forKey: Key.language.rawValue).flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    static func readKeyboard(from defaults: UserDefaults) throws -> KeyboardSettings {
        let key = Key.keyboard.rawValue
        guard defaults.object(forKey: key) != nil else { return KeyboardSettings() }
        guard let data = defaults.data(forKey: key) else { throw AppError(L("按键设置格式无效。")) }
        let value = try PropertyListDecoder().decode(KeyboardSettings.self, from: data)
        try value.validate(preserving: value)
        return value
    }

    func updateClicker(_ edit: (inout ClickerSettings) -> Void) throws {
        var next = keyboard
        edit(&next.clicker)
        try setKeyboard(next, retrying: [.clicker])
    }

    func setKeyboard(_ value: KeyboardSettings, retrying slots: Set<HotKey.Slot> = []) throws {
        try value.validate(preserving: keyboard)
        let data = try PropertyListEncoder().encode(value)
        try beforeKeyboardChange?(value, slots)
        guard keyboardLoadError != nil || keyboard != value else { return }
        (keyboard, keyboardLoadError) = (value, nil)
        save(data, for: .keyboard)
    }

    private func save(_ value: Any, for key: Key) { defaults.set(value, forKey: key.rawValue); onChange?(key) }
    private func sync<T: Equatable>(_ key: Key, _ old: T, _ new: T, encode: (T) -> Any = { $0 }) { if new != old { save(encode(new), for: key) } }

    func setHistoryLimit(_ value: Int, completion: @escaping (Result<Void, Error>) -> Void) {
        guard Self.historyLimits.contains(value) else { return completion(.failure(AppError(L("请选择有效的历史保留条数。")))) }
        guard !changingHistoryLimit else { return completion(.failure(AppError(L("正在调整历史保留条数，请稍后再试。")))) }
        guard value != historyLimit else { return completion(.success(())) }
        guard let applyHistoryLimit else { historyLimit = value; save(value, for: .historyLimit); return completion(.success(())) }
        // 数据库完成裁剪后再保存偏好，写入失败时两边保持原值。
        changingHistoryLimit = true
        applyHistoryLimit(value) { result in
            self.changingHistoryLimit = false
            if case .success = result { self.historyLimit = value; self.save(value, for: .historyLimit) }
            completion(result)
        }
    }
}
