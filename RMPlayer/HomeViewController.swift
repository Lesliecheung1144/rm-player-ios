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
        [2, 4, 2, 5, 1, 2][section]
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
            return makeCell(
                tableView, title: "重置菜单按钮位置",
                detail: "回到右上角",
                symbol: "arrow.counterclockwise",
                accessory: .disclosureIndicator)
        case (1, 3):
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
        case (1, 2):
            host.resetMenuButtonPosition()
            let alert = UIAlertController(
                title: "已重置",
                message: "☰ 菜单按钮已回到右上角。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(
                title: "好", style: .default))
            present(alert, animated: true)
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
        let container = UIView(frame: CGRect(
            x: 0, y: 0, width: view.bounds.width, height: 210))
        container.backgroundColor = .secondarySystemBackground
        preview.frame = container.bounds
        preview.autoresizingMask = [.flexibleWidth,
                                    .flexibleHeight]
        preview.isUserInteractionEnabled = false
        preview.applyLayout(VirtualKeyLayout.load())
        container.addSubview(preview)
        let caption = UILabel()
        caption.text = "预览（横屏游戏内效果）"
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

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        preview.applyLayout(VirtualKeyLayout.load())
        tableView.reloadData()
    }

    private func applyGlobal(size: Double? = nil,
                             opacity: Double? = nil) {
        var items = VirtualKeyLayout.load()
        for i in items.indices {
            if let size = size { items[i].size = size }
            if let opacity = opacity {
                items[i].opacity = opacity
            }
        }
        VirtualKeyLayout.save(items)
        if let size = size { settings.size = size }
        if let opacity = opacity {
            settings.opacity = opacity
        }
        settings.save()
        preview.applyLayout(items)
        host?.applyVirtualKeysSetting()
    }

    override func numberOfSections(
        in tableView: UITableView) -> Int { 3 }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int) -> String? {
        ["布局", "全部按钮", ""][section]
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int) -> String? {
        section == 0
            ? "编辑器里可拖动任意按钮到任意位置，"
              + "并按电脑键盘添加任意新按钮"
              + "（字母/数字/F1–F12/方向/标点等）。"
            : nil
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        [1, 3, 1][section]
    }

    override func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath) -> CGFloat {
        indexPath.section == 1 && indexPath.row < 2
            ? 76 : 44
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            return makeCell(
                tableView, title: "编辑布局（拖动 / 添加按钮）",
                detail: "\(VirtualKeyLayout.load().count) 个",
                symbol: "hand.draw",
                accessory: .disclosureIndicator)
        case (1, 0):
            let cell = SliderCell(
                title: "全部按钮大小", symbol: "square.resize",
                min: 36, max: 100, value: settings.size)
            cell.format = { "\(Int($0)) pt" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.applyGlobal(size: v)
            }
            return cell
        case (1, 1):
            let cell = SliderCell(
                title: "全部按钮透明度",
                symbol: "circle.lefthalf.filled",
                min: 0.10, max: 0.85, value: settings.opacity)
            cell.format = { "\(Int($0 * 100))%" }
            cell.refreshValue()
            cell.onChange = { [weak self] v in
                self?.applyGlobal(opacity: v)
            }
            return cell
        case (1, 2):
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
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            let editor = ButtonLayoutEditorViewController()
            editor.host = host
            navigationController?.pushViewController(
                editor, animated: true)
        case (2, 0):
            let alert = UIAlertController(
                title: "恢复默认布局？",
                message: "自定义位置和添加的按钮会被清除。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(
                title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(
                title: "恢复", style: .destructive) {
                [weak self] _ in
                VirtualKeySettings.reset()
                self?.settings = VirtualKeySettings.load()
                self?.preview.applyLayout(
                    VirtualKeyLayout.load())
                self?.host?.applyVirtualKeysSetting()
                self?.tableView.reloadData()
            })
            present(alert, animated: true)
        default:
            break
        }
    }
}

// MARK: - 按钮布局编辑器

/// Full-screen landscape editor (v2.1): drag any
/// button anywhere, add arbitrary PC-keyboard buttons,
/// per-button size/opacity/label, copy/delete.
/// Positions are relative (0-1) and saved on every
/// change; preview is the real VirtualKeysView, so
/// what you see is what the game shows.
private final class ButtonLayoutEditorViewController:
    UIViewController {
    weak var host: GameViewController?
    private var items: [VirtualButtonItem] =
        VirtualKeyLayout.load()
    private var selectedID: String?
    private let canvas = VirtualKeysView(frame: .zero)
    private let warningLabel = UILabel()
    private let sizeSlider = UISlider()
    private let opacitySlider = UISlider()
    private let sizeLabel = UILabel()
    private let opacityLabel = UILabel()
    private let selectionLabel = UILabel()

    override var supportedInterfaceOrientations:
        UIInterfaceOrientationMask { .landscape }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "编辑布局"
        view.backgroundColor = .black
        canvas.editing = true
        canvas.applyLayout(items)
        canvas.onSelectItem = { [weak self] id in
            self?.selectedID = id
            self?.syncPanel()
        }
        canvas.onMoveItem = { [weak self] id, x, y in
            guard let self = self,
                  let idx = self.items.firstIndex(
                      where: { $0.id == id }) else { return }
            self.items[idx].x = x
            self.items[idx].y = y
            self.items[idx] = self.items[idx].clamped()
            self.persist()
        }
        view.addSubview(canvas)

        let bar = UIStackView()
        bar.axis = .horizontal
        bar.spacing = 14
        bar.alignment = .center
        func barButton(_ title: String,
                       _ action: @escaping () -> Void)
            -> UIButton {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .boldSystemFont(ofSize: 15)
            b.addAction(UIAction { _ in action() },
                        for: .touchUpInside)
            return b
        }
        bar.addArrangedSubview(barButton("＋ 添加") {
            [weak self] in self?.addButton()
        })
        bar.addArrangedSubview(barButton("复制") {
            [weak self] in self?.copySelected()
        })
        bar.addArrangedSubview(barButton("改标签") {
            [weak self] in self?.renameSelected()
        })
        bar.addArrangedSubview(barButton("删除") {
            [weak self] in self?.deleteSelected()
        })
        selectionLabel.textColor = .white
        selectionLabel.font = .systemFont(ofSize: 13)
        bar.addArrangedSubview(selectionLabel)
        view.addSubview(bar)

        warningLabel.textColor = .systemYellow
        warningLabel.font = .systemFont(ofSize: 12)
        warningLabel.numberOfLines = 1
        view.addSubview(warningLabel)

        for (slider, label, text, lo, hi) in [
            (sizeSlider, sizeLabel, "大小", Float(36),
             Float(100)),
            (opacitySlider, opacityLabel, "透明度",
             Float(0.10), Float(0.85)),
        ] {
            slider.minimumValue = lo
            slider.maximumValue = hi
            label.text = text
            label.textColor = .white
            label.font = .systemFont(ofSize: 13)
            view.addSubview(label)
            view.addSubview(slider)
        }
        sizeSlider.addAction(UIAction { [weak self] _ in
            self?.applyPanel(size: Double(
                self?.sizeSlider.value ?? 58))
        }, for: .valueChanged)
        opacitySlider.addAction(UIAction { [weak self] _ in
            self?.applyPanel(opacity: Double(
                self?.opacitySlider.value ?? 0.3))
        }, for: .valueChanged)

        canvas.translatesAutoresizingMaskIntoConstraints =
            false
        bar.translatesAutoresizingMaskIntoConstraints = false
        warningLabel.translatesAutoresizingMaskIntoConstraints =
            false
        for v in [sizeSlider, opacitySlider, sizeLabel,
                  opacityLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            canvas.topAnchor.constraint(
                equalTo: view.topAnchor),
            canvas.bottomAnchor.constraint(
                equalTo: view.bottomAnchor),
            bar.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 12),
            bar.topAnchor.constraint(
                equalTo: safe.topAnchor, constant: 6),
            warningLabel.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 12),
            warningLabel.topAnchor.constraint(
                equalTo: bar.bottomAnchor, constant: 4),
            sizeLabel.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 12),
            sizeLabel.bottomAnchor.constraint(
                equalTo: safe.bottomAnchor, constant: -10),
            sizeSlider.leadingAnchor.constraint(
                equalTo: sizeLabel.trailingAnchor,
                constant: 8),
            sizeSlider.widthAnchor.constraint(
                equalToConstant: 170),
            sizeSlider.centerYAnchor.constraint(
                equalTo: sizeLabel.centerYAnchor),
            opacityLabel.leadingAnchor.constraint(
                equalTo: sizeSlider.trailingAnchor,
                constant: 16),
            opacityLabel.centerYAnchor.constraint(
                equalTo: sizeLabel.centerYAnchor),
            opacitySlider.leadingAnchor.constraint(
                equalTo: opacityLabel.trailingAnchor,
                constant: 8),
            opacitySlider.widthAnchor.constraint(
                equalToConstant: 170),
            opacitySlider.centerYAnchor.constraint(
                equalTo: sizeLabel.centerYAnchor),
        ])
        syncPanel()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(
                .iOS(interfaceOrientations: .landscape)) {
                _ in }
        }
    }

    private func persist() {
        VirtualKeyLayout.save(items)
        host?.applyVirtualKeysSetting()
        updateWarning()
    }

    private func refreshCanvas() {
        canvas.applyLayout(items)
        canvas.selectedID = selectedID
        updateWarning()
    }

    private func updateWarning() {
        // ☰ lives top-right in game and is always
        // brought to front, so overlap is allowed but
        // flagged: the button under it is hard to tap.
        let clash = items.contains {
            $0.x > 0.90 && $0.y < 0.20
        }
        warningLabel.text = clash
            ? "⚠ 有按钮在右上 ☰ 区域，游戏内会被 ☰ 挡住"
            : "拖动按钮调整位置，点选后可改大小/透明度/标签"
    }

    private var selectedIndex: Int? {
        guard let id = selectedID else { return nil }
        return items.firstIndex(where: { $0.id == id })
    }

    private func syncPanel() {
        if let idx = selectedIndex {
            let item = items[idx]
            selectionLabel.text =
                "已选：\(item.label)（\(item.code)）"
            sizeSlider.value = Float(item.size)
            opacitySlider.value = Float(item.opacity)
        } else {
            selectionLabel.text = "未选中（滑杆改全部）"
        }
        updateWarning()
    }

    private func applyPanel(size: Double? = nil,
                            opacity: Double? = nil) {
        if let idx = selectedIndex {
            if let size = size { items[idx].size = size }
            if let opacity = opacity {
                items[idx].opacity = opacity
            }
            items[idx] = items[idx].clamped()
        } else {
            for i in items.indices {
                if let size = size { items[i].size = size }
                if let opacity = opacity {
                    items[i].opacity = opacity
                }
                items[i] = items[i].clamped()
            }
        }
        persist()
        refreshCanvas()
    }

    private func addButton() {
        let picker = KeyboardPickerViewController()
        picker.onPick = { [weak self] spec in
            guard let self = self else { return }
            let id = "k" + String(
                UUID().uuidString.prefix(8)).lowercased()
            let offset = Double(self.items.count % 5) * 0.03
            let item = VirtualButtonItem(
                id: id, label: spec.label, key: spec.key,
                code: spec.code, keyCode: spec.keyCode,
                name: "custom-" + id,
                x: 0.5 + offset, y: 0.45 + offset,
                size: 58, opacity: 0.30).clamped()
            self.items.append(item)
            self.selectedID = id
            self.persist()
            self.refreshCanvas()
            self.syncPanel()
        }
        navigationController?.pushViewController(
            picker, animated: true)
    }

    private func copySelected() {
        guard let idx = selectedIndex else { return }
        var copy = items[idx]
        let id = "k" + String(
            UUID().uuidString.prefix(8)).lowercased()
        copy.id = id
        if copy.name.hasPrefix("custom-") {
            copy.name = "custom-" + id
        }
        copy.x += 0.05
        copy.y += 0.08
        copy = copy.clamped()
        items.append(copy)
        selectedID = id
        persist()
        refreshCanvas()
        syncPanel()
    }

    private func deleteSelected() {
        guard let idx = selectedIndex else { return }
        items.remove(at: idx)
        selectedID = nil
        persist()
        refreshCanvas()
        syncPanel()
    }

    private func renameSelected() {
        guard let idx = selectedIndex else { return }
        let alert = UIAlertController(
            title: "按钮标签", message: nil,
            preferredStyle: .alert)
        alert.addTextField {
            $0.text = self.items[idx].label
            $0.placeholder = "标签文字"
        }
        alert.addAction(UIAlertAction(
            title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(
            title: "好", style: .default) {
            [weak self] _ in
            guard let self = self,
                  let text = alert.textFields?.first?.text,
                  !text.isEmpty,
                  let i = self.selectedIndex else { return }
            self.items[i].label = String(text.prefix(6))
            self.persist()
            self.refreshCanvas()
            self.syncPanel()
        })
        present(alert, animated: true)
    }
}

private final class KeyboardPickerViewController:
    UITableViewController {
    var onPick: ((KeyboardKeySpec) -> Void)?

    init() {
        super.init(style: .insetGrouped)
        title = "添加按钮（电脑键盘）"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func numberOfSections(
        in tableView: UITableView) -> Int {
        KeyboardCatalog.sections.count
    }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int) -> String? {
        KeyboardCatalog.sections[section].title
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        KeyboardCatalog.sections[section].keys.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath)
        -> UITableViewCell {
        let spec = KeyboardCatalog.sections[indexPath.section]
            .keys[indexPath.row]
        let cell = UITableViewCell(style: .value1,
                                   reuseIdentifier: nil)
        cell.textLabel?.text = spec.label
        cell.detailTextLabel?.text =
            "\(spec.code) · keyCode \(spec.keyCode)"
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let spec = KeyboardCatalog.sections[indexPath.section]
            .keys[indexPath.row]
        onPick?(spec)
        navigationController?.popViewController(
            animated: true)
    }
}
