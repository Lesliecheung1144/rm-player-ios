import UIKit

/// Home UI (v2.0): two native tabs -- 读取 (library) and
/// 设置 (settings). Apple-native styling only: inset
/// grouped lists, SF Symbols, system colors/fonts,
/// switches and sliders; adapts to dark mode, safe areas
/// and portrait/landscape. The game page stays alive
/// underneath in GameViewController; this controller only
/// reads/writes settings through `host` and asks it to
/// apply them live (reload-gated ones go through the
/// host's confirm flows).
final class HomeViewController: UITabBarController {
    weak var host: GameViewController?
    private let library = LibraryViewController()
    private let settings = SettingsViewController()

    override func viewDidLoad() {
        super.viewDidLoad()
        library.host = host
        settings.host = host
        let libraryNav = UINavigationController(
            rootViewController: library)
        libraryNav.tabBarItem = UITabBarItem(
            title: "读取",
            image: UIImage(systemName: "folder"),
            selectedImage: UIImage(systemName: "folder.fill"))
        let settingsNav = UINavigationController(
            rootViewController: settings)
        settingsNav.tabBarItem = UITabBarItem(
            title: "设置",
            image: UIImage(systemName: "gearshape"),
            selectedImage: UIImage(
                systemName: "gearshape.fill"))
        viewControllers = [libraryNav, settingsNav]
    }

    func refresh() {
        library.host = host
        settings.host = host
        library.reload()
        settings.reload()
    }

    func setLibraryStatus(_ message: String?) {
        library.setStatus(message)
    }

    func setLibraryBusy(_ busy: Bool) {
        library.setBusy(busy)
    }
}

// MARK: - Shared cell helpers

private func makeCell(
    _ tableView: UITableView, title: String,
    detail: String? = nil, symbol: String? = nil,
    accessory: UITableViewCell.AccessoryType = .none,
    titleColor: UIColor? = nil
) -> UITableViewCell {
    let cell = UITableViewCell(style: .value1,
                               reuseIdentifier: nil)
    cell.textLabel?.text = title
    if let titleColor = titleColor {
        cell.textLabel?.textColor = titleColor
    }
    cell.detailTextLabel?.text = detail
    if let symbol = symbol {
        cell.imageView?.image = UIImage(systemName: symbol)
        cell.imageView?.tintColor = .systemBlue
    }
    cell.accessoryType = accessory
    return cell
}

private func switchCell(
    _ tableView: UITableView, title: String,
    symbol: String, isOn: Bool,
    action: @escaping (Bool) -> Void
) -> UITableViewCell {
    let cell = makeCell(tableView, title: title,
                        symbol: symbol)
    cell.selectionStyle = .none
    let toggle = UISwitch()
    toggle.isOn = isOn
    toggle.addAction(UIAction { _ in action(toggle.isOn) },
                     for: .valueChanged)
    cell.accessoryView = toggle
    return cell
}

private final class SliderCell: UITableViewCell {
    let slider = UISlider()
    let valueLabel = UILabel()
    var onChange: ((Double) -> Void)?
    var format: (Double) -> String = { "\(Int($0))" }

    init(title: String, symbol: String, min: Double,
         max: Double, value: Double) {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        imageView?.image = UIImage(systemName: symbol)
        imageView?.tintColor = .systemBlue
        textLabel?.text = title
        slider.minimumValue = Float(min)
        slider.maximumValue = Float(max)
        slider.value = Float(value)
        slider.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = .monospacedDigitSystemFont(
            ofSize: 14, weight: .regular)
        valueLabel.textColor = .secondaryLabel
        valueLabel.textAlignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(slider)
        contentView.addSubview(valueLabel)
        NSLayoutConstraint.activate([
            slider.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor, constant: 52),
            slider.trailingAnchor.constraint(
                equalTo: valueLabel.leadingAnchor, constant: -8),
            slider.bottomAnchor.constraint(
                equalTo: contentView.bottomAnchor, constant: -10),
            valueLabel.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor, constant: -16),
            valueLabel.centerYAnchor.constraint(
                equalTo: slider.centerYAnchor),
            valueLabel.widthAnchor.constraint(
                greaterThanOrEqualToConstant: 52),
        ])
        slider.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            let v = Double(self.slider.value)
            self.valueLabel.text = self.format(v)
            self.onChange?(v)
        }, for: .valueChanged)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshValue() {
        valueLabel.text = format(Double(slider.value))
    }
}

/// Generic single-choice list (画质 / 画面缩放）.
private final class ChoiceViewController: UITableViewController {
    private let options: [(title: String, detail: String)]
    private var selected: Int
    private let onSelect: (Int) -> Void

    init(title: String,
         options: [(title: String, detail: String)],
         selected: Int,
         onSelect: @escaping (Int) -> Void) {
        self.options = options
        self.selected = selected
        self.onSelect = onSelect
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        options.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let option = options[indexPath.row]
        let cell = UITableViewCell(style: .subtitle,
                                   reuseIdentifier: nil)
        cell.textLabel?.text = option.title
        cell.detailTextLabel?.text = option.detail
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.accessoryType = indexPath.row == selected
            ? .checkmark : .none
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        selected = indexPath.row
        tableView.reloadData()
        onSelect(indexPath.row)
    }
}

// MARK: - 读取 (library)

private final class LibraryViewController: UITableViewController {
    weak var host: GameViewController?
    private let statusLabel = UILabel()
    private let activity = UIActivityIndicatorView(style: .medium)

    init() {
        super.init(style: .insetGrouped)
        title = "RM Player"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        let footer = UIView()
        footer.addSubview(statusLabel)
        footer.addSubview(activity)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        activity.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(
                equalTo: footer.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(
                equalTo: footer.trailingAnchor, constant: -24),
            statusLabel.topAnchor.constraint(
                equalTo: footer.topAnchor, constant: 8),
            activity.centerXAnchor.constraint(
                equalTo: footer.centerXAnchor),
            activity.topAnchor.constraint(
                equalTo: statusLabel.bottomAnchor, constant: 8),
            activity.bottomAnchor.constraint(
                equalTo: footer.bottomAnchor, constant: -8),
        ])
        footer.frame = CGRect(x: 0, y: 0,
                              width: view.bounds.width,
                              height: 72)
        tableView.tableFooterView = footer
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    func reload() {
        if isViewLoaded { tableView.reloadData() }
    }

    func setStatus(_ message: String?) {
        statusLabel.text = message
    }

    func setBusy(_ busy: Bool) {
        if busy { activity.startAnimating() }
        else { activity.stopAnimating() }
    }

    private var currentGameName: String? {
        GameStore.shared.savedDisplayName
    }

    private var currentEngine: String {
        if let engine = host?.lastCandidate?.engine {
            return engine
        }
        let recent = GameStore.shared.recentGames
        if let first = recent.first, !first.engine.isEmpty {
            return first.engine
        }
        return ""
    }

    override func numberOfSections(
        in tableView: UITableView) -> Int { 3 }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int) -> String? {
        ["当前游戏", "最近游戏", "操作"][section]
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int) -> String? {
        section == 0
            ? "只选最外层文件夹即可，壳会自动查找游戏根目录；"
              + "游戏文件在原位置读取，不复制数据。"
            : nil
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 2
        case 1:
            return max(GameStore.shared.recentGames.count, 1)
        default: return 2
        }
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case 0:
            if indexPath.row == 0 {
                let name = currentGameName ?? "尚未选择游戏"
                var detail = currentEngine
                if let counts = host?.lastCandidate?.subdirCounts {
                    let img = counts["img"] ?? -1
                    if img >= 0 {
                        detail += detail.isEmpty ? "" : " · "
                        detail += "图片 \(img) 张"
                    }
                }
                let cell = makeCell(
                    tableView, title: name,
                    detail: detail.isEmpty ? nil : detail,
                    symbol: "gamecontroller")
                cell.selectionStyle = .none
                return cell
            }
            let running = host?.isGameRunning == true
                && host?.pageLoaded == true
            return makeCell(
                tableView,
                title: running ? "回到游戏" : "继续游戏",
                symbol: "play.circle.fill",
                titleColor: .systemBlue)
        case 1:
            let recent = GameStore.shared.recentGames
            if recent.isEmpty {
                let cell = makeCell(
                    tableView, title: "暂无记录",
                    symbol: "clock")
                cell.selectionStyle = .none
                cell.textLabel?.textColor = .secondaryLabel
                return cell
            }
            let game = recent[indexPath.row]
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm"
            var detail = game.engine
            if game.lastPlayed.timeIntervalSince1970 > 0 {
                detail += detail.isEmpty ? "" : " · "
                detail += formatter.string(from: game.lastPlayed)
            }
            return makeCell(tableView, title: game.displayName,
                            detail: detail.isEmpty ? nil : detail,
                            symbol: "clock.arrow.circlepath",
                            accessory: .disclosureIndicator)
        default:
            if indexPath.row == 0 {
                return makeCell(
                    tableView,
                    title: currentGameName == nil
                        ? "选择游戏文件夹" : "更换游戏文件夹",
                    symbol: "folder.badge.plus",
                    accessory: .disclosureIndicator)
            }
            return makeCell(tableView, title: "诊断信息",
                            symbol: "stethoscope",
                            accessory: .disclosureIndicator)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch (indexPath.section, indexPath.row) {
        case (0, 1):
            host?.continueGame()
        case (1, let row):
            if !GameStore.shared.recentGames.isEmpty {
                host?.selectRecentGame(at: row)
            }
        case (2, 0):
            host?.pickFolderFromHome()
        case (2, 1):
            host?.showHomeDiagnostics()
        default:
            break
        }
    }
}

// MARK: - 设置 (settings)

private final class SettingsViewController: UITableViewController {
    weak var host: GameViewController?

    init() {
        super.init(style: .insetGrouped)
        title = "设置"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    func reload() {
        if isViewLoaded { tableView.reloadData() }
    }

    override func numberOfSections(
        in tableView: UITableView) -> Int { 6 }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int) -> String? {
        ["画面", "显示", "虚拟按键", "游戏", "危险区", "关于"][section]
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return "画质切换需要重新加载游戏（会先确认）；"
                + "画面缩放立即生效。"
        case 3:
            return "禁用游戏作弊菜单默认开：搬运人添加的作弊"
                + "脚本不运行，改用壳内作弊菜单；切换需重载。"
        default:
            return nil
        }
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        [2, 3, 2, 5, 1, 2][section]
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let host = host else {
            return UITableViewCell()
        }
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            return makeCell(tableView, title: "画质",
                            detail: host.resolutionModeName,
                            symbol: "photo",
                            accessory: .disclosureIndicator)
        case (0, 1):
            return makeCell(tableView, title: "画面缩放",
                            detail: host.displayScaleModeName,
                            symbol: "arrow.up.left.and.arrow.down.right",
                            accessory: .disclosureIndicator)
        case (1, 0):
            return switchCell(
                tableView, title: "帧率 + 内存显示（左上）",
                symbol: "gauge", isOn: host.fpsEnabled) {
                [weak self] on in
                self?.host?.fpsEnabled = on
                self?.host?.applyFpsSetting()
            }
        case (1, 1):
            return switchCell(
                tableView, title: "诊断日志浮层",
                symbol: "list.bullet.rectangle",
                isOn: host.diagEnabled) { [weak self] on in
                self?.host?.diagEnabled = on
                self?.host?.applyDiagSetting()
            }
        case (1, 2):
            return switchCell(
                tableView, title: "游戏时防息屏",
                symbol: "sun.max", isOn: host.keepAwakeEnabled) {
                [weak self] on in
                self?.host?.keepAwakeEnabled = on
                self?.host?.applyKeepAwake()
            }
        case (2, 0):
            return switchCell(
                tableView, title: "虚拟按键",
                symbol: "gamecontroller",
                isOn: host.virtualKeysEnabled) {
                [weak self] on in
                self?.host?.virtualKeysEnabled = on
                self?.host?.applyVirtualKeysSetting()
            }
        case (2, 1):
            return makeCell(tableView, title: "自定义按键",
                            symbol: "slider.horizontal.3",
                            accessory: .disclosureIndicator)
        case (3, 0):
            return switchCell(
                tableView, title: "禁用游戏作弊菜单",
                symbol: "shield",
                isOn: host.disableCheatMenuEnabled) {
                [weak self] _ in
                self?.host?.toggleDisableCheatMenuFromSettings()
                self?.reload()
            }
        case (3, 1):
            return makeCell(tableView, title: "作弊菜单",
                            detail: "游戏内打开",
                            symbol: "wand.and.stars",
                            accessory: .disclosureIndicator)
        case (3, 2):
            return makeCell(tableView, title: "复制精简日志",
                            symbol: "doc.on.doc",
                            accessory: .disclosureIndicator)
        case (3, 3):
            return makeCell(tableView, title: "复制完整日志",
                            symbol: "doc.text",
                            accessory: .disclosureIndicator)
        case (3, 4):
            return makeCell(tableView, title: "立即释放内存",
                            symbol: "memorychip",
                            accessory: .disclosureIndicator)
        case (4, 0):
            return makeCell(tableView, title: "清除存档数据…",
                            symbol: "trash",
                            titleColor: .systemRed)
        case (5, 0):
            let cell = makeCell(tableView, title: "版本",
                                detail: host.appVersionText,
                                symbol: "info.circle")
            cell.selectionStyle = .none
            return cell
        default:
            let cell = makeCell(
                tableView, title: "Bundle ID",
                detail: Bundle.main.bundleIdentifier ?? "-",
                symbol: "app.badge")
            cell.selectionStyle = .none
            return cell
        }
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let host = host else { return }
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let choice = ChoiceViewController(
                title: "画质",
                options: [
                    ("原画", "原始渲染分辨率，画面最清晰"),
                    ("低清 960×540", "画布封顶，动态场景更稳"),
                    ("超低清 640×360",
                     "回收最激进，爆内存时最稳，画面变糊"),
                ],
                selected: host.resolutionMode) {
                [weak self] mode in
                self?.host?.chooseResolutionMode(mode)
                self?.reload()
            }
            navigationController?.pushViewController(
                choice, animated: true)
        case (0, 1):
            let choice = ChoiceViewController(
                title: "画面缩放",
                options: [
                    ("适配", "等比最大化（默认），可能有黑边"),
                    ("铺满", "等比铺满屏幕，边缘可能被裁切"),
                    ("拉伸", "满屏显示，画面比例变形"),
                    ("原始", "游戏自带缩放，不做干预"),
                ],
                selected: host.displayScaleMode) {
                [weak self] mode in
                self?.host?.displayScaleMode = mode
                self?.host?.applyDisplayScaleSetting()
                self?.reload()
            }
            navigationController?.pushViewController(
                choice, animated: true)
        case (2, 1):
            let vk = VirtualKeySettingsViewController()
            vk.host = host
            navigationController?.pushViewController(
                vk, animated: true)
        case (3, 1):
            host.openCheatMenuFromSettings()
        case (3, 2):
            host.copyLogFromSettings(compact: true)
        case (3, 3):
            host.copyLogFromSettings(compact: false)
        case (3, 4):
            host.releaseMemoryFromSettings()
        case (4, 0):
            host.clearSavesFromSettings()
        default:
            break
        }
    }
}

// MARK: - 自定义按键

private final class VirtualKeySettingsViewController:
    UITableViewController {
    weak var host: GameViewController?
    private var settings = VirtualKeySettings.load()
    private let preview = VirtualKeysView(frame: .zero)

    init() {
        super.init(style: .insetGrouped)
        title = "自定义按键"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Live preview: the real VirtualKeysView in a
        // rounded container; touches disabled so slider
        // drags never fire keys.
        let container = UIView(frame: CGRect(
            x: 0, y: 0, width: view.bounds.width, height: 190))
        container.backgroundColor = .secondarySystemBackground
        preview.frame = container.bounds
        preview.autoresizingMask = [.flexibleWidth,
                                    .flexibleHeight]
        preview.isUserInteractionEnabled = false
        preview.applySettings(settings)
        container.addSubview(preview)
        let caption = UILabel()
        caption.text = "预览（实际位置以游戏内为准）"
        caption.font = .preferredFont(forTextStyle: .footnote)
        caption.textColor = .secondaryLabel
        caption.textAlignment = .center
        caption.frame = CGRect(x: 0, y: 6,
                               width: container.bounds.width,
                               height: 18)
        caption.autoresizingMask = [.flexibleWidth]
        container.addSubview(caption)
        tableView.tableHeaderView = container
    }

    private func apply() {
        settings.save()
        preview.applySettings(settings)
        host?.applyVirtualKeysSetting()
    }

    override func numberOfSections(
        in tableView: UITableView) -> Int { 3 }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int) -> String? {
        ["外观", "布局与显隐", ""][section]
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        [4, 8, 1][section]
    }

    override func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath) -> CGFloat {
        indexPath.section == 0 ? 76 : 44
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let cell = SliderCell(
                title: "按钮大小", symbol: "square.resize",
                min: 40, max: 88, value: settings.size)
            cell.format = { "\(Int($0)) pt" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.settings.size = v
                self?.apply()
            }
            return cell
        case (0, 1):
            let cell = SliderCell(
                title: "透明度", symbol: "circle.lefthalf.filled",
                min: 0.10, max: 0.85, value: settings.opacity)
            cell.format = { "\(Int($0 * 100))%" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.settings.opacity = v
                self?.apply()
            }
            return cell
        case (0, 2):
            let cell = SliderCell(
                title: "按钮间距", symbol: "arrow.left.and.right",
                min: 2, max: 18, value: settings.spacing)
            cell.format = { "\(Int($0)) pt" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.settings.spacing = v
                self?.apply()
            }
            return cell
        case (0, 3):
            let cell = SliderCell(
                title: "边缘距离", symbol: "rectangle.inset.filled",
                min: 4, max: 48, value: settings.margin)
            cell.format = { "\(Int($0)) pt" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.settings.margin = v
                self?.apply()
            }
            return cell
        case (1, 0):
            return switchCell(
                tableView, title: "左右手互换",
                symbol: "arrow.left.arrow.right",
                isOn: settings.leftHanded) { [weak self] on in
                self?.settings.leftHanded = on
                self?.apply()
            }
        case (1, 1):
            return switchCell(
                tableView, title: "显示方向键",
                symbol: "dpad", isOn: settings.showDirection) {
                [weak self] on in
                self?.settings.showDirection = on
                self?.apply()
            }
        case (1, 2):
            return switchCell(
                tableView, title: "显示确定键",
                symbol: "checkmark.circle",
                isOn: settings.showConfirm) { [weak self] on in
                self?.settings.showConfirm = on
                self?.apply()
            }
        case (1, 3):
            return switchCell(
                tableView, title: "显示取消键",
                symbol: "xmark.circle",
                isOn: settings.showCancel) { [weak self] on in
                self?.settings.showCancel = on
                self?.apply()
            }
        case (1, 4):
            return switchCell(
                tableView, title: "显示菜单键",
                symbol: "line.3.horizontal",
                isOn: settings.showMenu) { [weak self] on in
                self?.settings.showMenu = on
                self?.apply()
            }
        case (1, 5):
            return switchCell(
                tableView, title: "显示冲刺键",
                symbol: "forward.fill",
                isOn: settings.showShift) { [weak self] on in
                self?.settings.showShift = on
                self?.apply()
            }
        case (1, 6):
            return switchCell(
                tableView, title: "图标样式（✓ ✕ ☰ »）",
                symbol: "textformat",
                isOn: settings.iconLabels) { [weak self] on in
                self?.settings.iconLabels = on
                self?.apply()
            }
        case (1, 7):
            return switchCell(
                tableView, title: "虚拟按键总开关",
                symbol: "gamecontroller",
                isOn: host?.virtualKeysEnabled ?? false) {
                [weak self] on in
                self?.host?.virtualKeysEnabled = on
                self?.host?.applyVirtualKeysSetting()
            }
        default:
            return makeCell(tableView, title: "恢复默认布局",
                            symbol: "arrow.counterclockwise",
                            titleColor: .systemBlue)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 2 {
            VirtualKeySettings.reset()
            settings = VirtualKeySettings.load()
            apply()
            tableView.reloadData()
        }
    }
}
