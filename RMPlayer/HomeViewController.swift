import UIKit

/// Home UI (v2.0): two native tabs -- 游戏库 (library) and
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
            title: "游戏库",
            image: UIImage(systemName: "gamecontroller"),
            selectedImage: UIImage(
                systemName: "gamecontroller.fill"))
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

// MARK: - 游戏库 (library)
//
// v2.2 redesign. Diagnosis of the v2.0/v2.1 table: it was
// a settings-style list, not a game library -- "继续游戏"
// was one plain row among many, recent games were text
// rows with a clock icon (nothing to recognise a game by),
// import/diagnostics sat at the bottom, and there was no
// search, sort, or way to remove a record. Now: a big
// continue hero card with cover art, a cover grid for
// recent games (long-press for actions), prominent import
// in the nav bar, search + sort, and an empty-state guide.

private final class LibraryViewController: UIViewController,
    UICollectionViewDataSource, UICollectionViewDelegate,
    UISearchResultsUpdating {
    weak var host: GameViewController?
    private var collectionView: UICollectionView!
    private let statusLabel = UILabel()
    private let activity = UIActivityIndicatorView(style: .medium)
    private var searchText = ""
    private var sortMode: Int {
        get {
            UserDefaults.standard.integer(
                forKey: "librarySortMode")
        }
        set {
            UserDefaults.standard.set(
                newValue, forKey: "librarySortMode")
        }
    }
    private var items: [(index: Int, game: GameStore.RecentGame)] = []
    private let coverCache = NSCache<NSString, UIImage>()
    private var coverLoading: Set<String> = []
    /// Failed cover loads retry at most every 60s (a
    /// missing/encrypted cover must not spin the disk on
    /// every cell reuse), and log their reason once.
    private var coverFailedAt: [String: Date] = [:]
    private var coverLogged: Set<String> = []
    private var sortButton: UIButton?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "游戏库"
        view.backgroundColor = .systemGroupedBackground
        navigationController?.navigationBar
            .prefersLargeTitles = true

        let search = UISearchController(
            searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "搜索游戏"
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false

        // Icon + text label (v2.4): three bare icons in the
        // corner were unguessable (device screenshot).
        func labeledItem(symbol: String, label: String,
                         action: Selector)
            -> (UIBarButtonItem, UIButton) {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: symbol)
            config.title = label
            config.imagePlacement = .top
            config.imagePadding = 1
            config.contentInsets = NSDirectionalEdgeInsets(
                top: 2, leading: 4, bottom: 2, trailing: 4)
            config.titleTextAttributesTransformer =
                UIConfigurationTextAttributesTransformer {
                    var attrs = $0
                    attrs.font = .systemFont(ofSize: 10)
                    return attrs
                }
            let button = UIButton(configuration: config)
            button.addTarget(self, action: action,
                             for: .touchUpInside)
            button.accessibilityLabel = label
            button.widthAnchor.constraint(
                greaterThanOrEqualToConstant: 44).isActive = true
            return (UIBarButtonItem(customView: button),
                    button)
        }
        let (importItem, _) = labeledItem(
            symbol: "folder.badge.plus", label: "导入",
            action: #selector(importTapped))
        let (sortItem, sortBtn) = labeledItem(
            symbol: "arrow.up.arrow.down", label: "排序",
            action: #selector(sortTapped))
        sortButton = sortBtn
        let (diagItem, _) = labeledItem(
            symbol: "stethoscope", label: "诊断",
            action: #selector(diagTapped))
        navigationItem.rightBarButtonItems =
            [importItem, sortItem, diagItem]

        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: makeLayout())
        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(
            HeroCell.self,
            forCellWithReuseIdentifier: "hero")
        collectionView.register(
            GameGridCell.self,
            forCellWithReuseIdentifier: "game")
        collectionView.register(
            EmptyCell.self,
            forCellWithReuseIdentifier: "empty")
        collectionView.register(
            SectionHeader.self,
            forSupplementaryViewOfKind:
                UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: "header")
        view.addSubview(collectionView)

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.isHidden = true
        statusLabel.adjustsFontForContentSizeCategory = true
        view.addSubview(statusLabel)
        view.addSubview(activity)

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        activity.translatesAutoresizingMaskIntoConstraints = false
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(
                equalTo: safe.topAnchor),
            collectionView.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(
                equalTo: statusLabel.topAnchor, constant: -4),
            statusLabel.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(
                equalTo: safe.trailingAnchor, constant: -24),
            statusLabel.bottomAnchor.constraint(
                equalTo: safe.bottomAnchor, constant: -6),
            activity.centerXAnchor.constraint(
                equalTo: view.centerXAnchor),
            activity.centerYAnchor.constraint(
                equalTo: view.centerYAnchor),
        ])
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    func reload() {
        items = GameStore.libraryItems(
            GameStore.shared.recentGames,
            query: searchText, sortMode: sortMode)
        if isViewLoaded {
            collectionView.reloadData()
        }
    }

    func setStatus(_ message: String?) {
        guard isViewLoaded else { return }
        let text = message?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        statusLabel.text = text
        statusLabel.isHidden = (text?.isEmpty != false)
    }

    func setBusy(_ busy: Bool) {
        guard isViewLoaded else { return }
        if busy { activity.startAnimating() }
        else { activity.stopAnimating() }
    }

    func updateSearchResults(
        for searchController: UISearchController) {
        searchText = searchController.searchBar.text ?? ""
        reload()
    }

    @objc private func importTapped() {
        host?.pickFolderFromHome()
    }

    @objc private func diagTapped() {
        host?.showHomeDiagnostics()
    }

    @objc private func sortTapped() {
        let alert = UIAlertController(
            title: "排序", message: nil,
            preferredStyle: .actionSheet)
        for (mode, name) in [(0, "最近游玩"), (1, "名称")] {
            alert.addAction(UIAlertAction(
                title: (sortMode == mode ? "✓ " : "　") + name,
                style: .default) { [weak self] _ in
                self?.sortMode = mode
                self?.reload()
            })
        }
        alert.addAction(UIAlertAction(
            title: "取消", style: .cancel))
        if let pop = alert.popoverPresentationController {
            pop.sourceView = sortButton
            pop.sourceRect = sortButton?.bounds ?? .zero
        }
        present(alert, animated: true)
    }

    // MARK: Layout

    private func makeLayout()
        -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout {
            [weak self] section, env in
            let width = env.container.contentSize.width
            if section == 0 {
                let item = NSCollectionLayoutItem(
                    layoutSize: NSCollectionLayoutSize(
                        widthDimension: .fractionalWidth(1),
                        heightDimension: .fractionalHeight(1)))
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: NSCollectionLayoutSize(
                        widthDimension: .fractionalWidth(1),
                        heightDimension: .estimated(256)),
                    subitems: [item])
                let s = NSCollectionLayoutSection(group: group)
                s.contentInsets = NSDirectionalEdgeInsets(
                    top: 12, leading: 16, bottom: 8,
                    trailing: 16)
                return s
            }
            let columns = width > 700 ? 4 : (width > 480 ? 3 : 2)
            let item = NSCollectionLayoutItem(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(
                        1.0 / CGFloat(columns)),
                    heightDimension: .fractionalHeight(1)))
            item.contentInsets = NSDirectionalEdgeInsets(
                top: 0, leading: 6, bottom: 0, trailing: 6)
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: .estimated(212)),
                subitems: [item])
            let s = NSCollectionLayoutSection(group: group)
            s.contentInsets = NSDirectionalEdgeInsets(
                top: 4, leading: 10, bottom: 16,
                trailing: 10)
            s.interGroupSpacing = 14
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: .absolute(34)),
                elementKind: UICollectionView
                    .elementKindSectionHeader,
                alignment: .top)
            s.boundarySupplementaryItems = [header]
            _ = self
            return s
        }
    }

    // MARK: Data

    private var hasCurrentGame: Bool {
        GameStore.shared.savedDisplayName != nil
    }

    func numberOfSections(
        in collectionView: UICollectionView) -> Int { 2 }

    func collectionView(
        _ collectionView: UICollectionView,
        numberOfItemsInSection section: Int) -> Int {
        if section == 0 { return 1 }
        return items.isEmpty ? 1 : items.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        viewForSupplementaryElementOfKind kind: String,
        at indexPath: IndexPath)
        -> UICollectionReusableView {
        let header = collectionView
            .dequeueReusableSupplementaryView(
                ofKind: kind, withReuseIdentifier: "header",
                for: indexPath) as! SectionHeader
        if items.isEmpty {
            header.label.text = searchText.isEmpty
                ? "游戏库" : "搜索结果"
        } else {
            header.label.text = "最近游戏（长按更多操作）"
        }
        return header
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath)
        -> UICollectionViewCell {
        if indexPath.section == 0 {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: "hero",
                for: indexPath) as! HeroCell
            configureHero(cell)
            return cell
        }
        if items.isEmpty {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: "empty",
                for: indexPath) as! EmptyCell
            if searchText.isEmpty {
                cell.configure(
                    message: "还没有游戏\n选择游戏最外层文件夹"
                        + "即可，壳会自动查找游戏根目录，"
                        + "文件在原位置读取不复制。",
                    buttonTitle: "选择游戏文件夹")
                cell.onImport = { [weak self] in
                    self?.host?.pickFolderFromHome()
                }
            } else {
                cell.configure(
                    message: "没有找到「\(searchText)」\n"
                        + "换个关键词，或清除搜索看全部游戏。",
                    buttonTitle: "清除搜索")
                cell.onImport = { [weak self] in
                    guard let self = self else { return }
                    self.searchText = ""
                    self.navigationItem.searchController?
                        .searchBar.text = ""
                    self.reload()
                }
            }
            return cell
        }
        let item = items[indexPath.item]
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: "game",
            for: indexPath) as! GameGridCell
        cell.configure(
            name: item.game.displayTitle,
            detail: detailText(for: item.game),
            cover: coverImage(forRecentIndex: item.index,
                              game: item.game))
        return cell
    }

    private func detailText(
        for game: GameStore.RecentGame) -> String {
        var parts: [String] = []
        if !game.engine.isEmpty { parts.append(game.engine) }
        if game.displayTitle != game.displayName {
            parts.append("文件夹「\(game.displayName)」")
        }
        if game.lastPlayed.timeIntervalSince1970 > 0 {
            let f = DateFormatter()
            f.dateFormat = "MM-dd HH:mm"
            parts.append(f.string(from: game.lastPlayed))
        }
        return parts.joined(separator: " · ")
    }

    private func configureHero(_ cell: HeroCell) {
        let name = GameStore.shared.savedDisplayTitle
        let folder = GameStore.shared.savedDisplayName
        let running = host?.isGameRunning == true
            && host?.pageLoaded == true
        var detailParts: [String] = []
        if let engine = host?.lastCandidate?.engine,
           !engine.isEmpty {
            detailParts.append(engine)
        } else if let first = GameStore.shared
            .recentGames.first, !first.engine.isEmpty {
            detailParts.append(first.engine)
        }
        if let name = name, let folder = folder,
           name != folder {
            detailParts.append("文件夹「\(folder)」")
        }
        if let counts = host?.lastCandidate?.subdirCounts,
           let img = counts["img"], img >= 0 {
            detailParts.append("图片 \(img) 张")
        }
        // Hero cover comes from the current game record
        // (recent index 0), NOT the search-filtered grid
        // items: filtering used to blank/swap the cover.
        let cover: UIImage?
        if let first = GameStore.shared.recentGames.first {
            cover = coverImage(forRecentIndex: 0, game: first)
        } else {
            cover = nil
        }
        cell.configure(
            name: name ?? "尚未选择游戏",
            detail: name == nil
                ? "点右上角「导入」，或下方按钮选择"
                  + "游戏最外层文件夹"
                : detailParts.joined(separator: " · "),
            buttonTitle: name == nil
                ? "选择游戏文件夹"
                : (running ? "回到游戏" : "继续游戏"),
            cover: cover)
        cell.onAction = { [weak self] in
            guard let self = self else { return }
            if GameStore.shared.savedDisplayName == nil {
                self.host?.pickFolderFromHome()
            } else {
                self.host?.continueGame()
            }
        }
    }

    /// Async cover load with thumbnail cache; placeholder
    /// (nil) until loaded. Failures are logged with their
    /// reason (v2.4: silent failure left only a placeholder
    /// icon) and retried at most every 60 seconds. A
    /// learned gameTitle refreshes the library names.
    private func coverImage(
        forRecentIndex index: Int,
        game: GameStore.RecentGame) -> UIImage? {
        let keyString = game.displayName + "|"
            + game.relativePath
        let key = keyString as NSString
        if let cached = coverCache.object(forKey: key) {
            return cached
        }
        if let failedAt = coverFailedAt[keyString],
           Date().timeIntervalSince(failedAt) < 60 {
            return nil
        }
        if !coverLoading.contains(keyString) {
            coverLoading.insert(keyString)
            DispatchQueue.global(qos: .utility).async {
                [weak self] in
                let result = GameStore.shared
                    .coverResult(forRecentAt: index)
                var thumb: UIImage?
                if let data = result.data,
                   let image = UIImage(data: data) {
                    thumb = Self.thumbnail(image, max: 480)
                }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.coverLoading.remove(keyString)
                    if !self.coverLogged.contains(keyString) {
                        self.coverLogged.insert(keyString)
                        self.host?.noteLibraryDiagnostic(
                            result.diagnostic)
                    }
                    if let thumb = thumb {
                        self.coverCache.setObject(
                            thumb, forKey: key)
                        self.coverFailedAt[keyString] = nil
                    } else {
                        self.coverFailedAt[keyString] = Date()
                        if result.data != nil {
                            self.host?.noteLibraryDiagnostic(
                                result.diagnostic
                                + " but UIImage decode failed")
                        }
                    }
                    // Reload either way: cover arrival, or a
                    // learned gameTitle replacing the folder
                    // name on hero + grid.
                    self.reload()
                }
            }
        }
        return nil
    }

    private static func thumbnail(
        _ image: UIImage, max: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > max || size.height > max,
              size.width > 0, size.height > 0 else {
            return image
        }
        let scale = min(max / size.width, max / size.height)
        let target = CGSize(width: size.width * scale,
                            height: size.height * scale)
        return UIGraphicsImageRenderer(size: target)
            .image { _ in
                image.draw(in: CGRect(origin: .zero,
                                      size: target))
            }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didSelectItemAt indexPath: IndexPath) {
        guard indexPath.section == 1,
              !items.isEmpty else { return }
        host?.selectRecentGame(at: items[indexPath.item].index)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint) -> UIContextMenuConfiguration? {
        guard indexPath.section == 1,
              !items.isEmpty else { return nil }
        let item = items[indexPath.item]
        return UIContextMenuConfiguration(
            identifier: nil, previewProvider: nil) {
            [weak self] _ in
            let launch = UIAction(
                title: "启动",
                image: UIImage(systemName: "play.fill")) { _ in
                self?.host?.selectRecentGame(at: item.index)
            }
            let info = UIAction(
                title: "游戏信息",
                image: UIImage(systemName: "info.circle")) { _ in
                self?.showInfo(for: item.game)
            }
            let remove = UIAction(
                title: "移除记录",
                image: UIImage(systemName: "trash"),
                attributes: .destructive) { _ in
                GameStore.shared.removeRecentGame(
                    at: item.index)
                self?.reload()
            }
            return UIMenu(children: [launch, info, remove])
        }
    }

    private func showInfo(for game: GameStore.RecentGame) {
        let alert = UIAlertController(
            title: game.displayTitle,
            message: detailText(for: game)
                + "\n移除记录只删列表条目，不删游戏文件与存档。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: "好", style: .default))
        present(alert, animated: true)
    }
}

private final class SectionHeader: UICollectionReusableView {
    let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .preferredFont(forTextStyle: .headline)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: 6),
            label.bottomAnchor.constraint(
                equalTo: bottomAnchor, constant: -4),
        ])
    }
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class HeroCell: UICollectionViewCell {
    var onAction: (() -> Void)?
    private let coverView = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let button = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemGroupedBackground
        contentView.layer.cornerRadius = 18
        contentView.clipsToBounds = true
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.backgroundColor = .tertiarySystemFill
        nameLabel.font = .preferredFont(forTextStyle: .title3)
        nameLabel.numberOfLines = 2
        nameLabel.adjustsFontForContentSizeCategory = true
        detailLabel.font = .preferredFont(
            forTextStyle: .subheadline)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 2
        detailLabel.adjustsFontForContentSizeCategory = true
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.image = UIImage(systemName: "play.fill")
        config.imagePadding = 6
        button.configuration = config
        button.titleLabel?.font = .boldSystemFont(ofSize: 17)
        button.addAction(UIAction { [weak self] _ in
            self?.onAction?()
        }, for: .touchUpInside)
        for v in [coverView, nameLabel, detailLabel, button] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            coverView.topAnchor.constraint(
                equalTo: contentView.topAnchor),
            coverView.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor),
            coverView.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor),
            coverView.heightAnchor.constraint(
                equalToConstant: 118),
            nameLabel.topAnchor.constraint(
                equalTo: coverView.bottomAnchor, constant: 10),
            nameLabel.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor,
                constant: 16),
            nameLabel.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor,
                constant: -16),
            detailLabel.topAnchor.constraint(
                equalTo: nameLabel.bottomAnchor, constant: 2),
            detailLabel.leadingAnchor.constraint(
                equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(
                equalTo: nameLabel.trailingAnchor),
            button.leadingAnchor.constraint(
                equalTo: nameLabel.leadingAnchor),
            // The button must sit BELOW the subtitle
            // (v2.3 fixed 210pt card + bottom-pinned button
            // covered half the subtitle). With an estimated
            // group height the card grows instead: long
            // names / large Dynamic Type push the button
            // down, never over the text.
            button.topAnchor.constraint(
                greaterThanOrEqualTo: detailLabel.bottomAnchor,
                constant: 10),
            button.bottomAnchor.constraint(
                equalTo: contentView.bottomAnchor,
                constant: -14),
            button.heightAnchor.constraint(
                equalToConstant: 44),
            button.widthAnchor.constraint(
                greaterThanOrEqualToConstant: 160),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(name: String, detail: String,
                   buttonTitle: String, cover: UIImage?) {
        nameLabel.text = name
        detailLabel.text = detail
        button.configuration?.title = buttonTitle
        coverView.image = cover
            ?? UIImage(systemName: "gamecontroller.fill")
        coverView.contentMode = cover == nil
            ? .center : .scaleAspectFill
        coverView.tintColor = .tertiaryLabel
    }
}

private final class GameGridCell: UICollectionViewCell {
    private let coverView = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.backgroundColor = .tertiarySystemFill
        coverView.layer.cornerRadius = 12
        nameLabel.font = .preferredFont(
            forTextStyle: .subheadline)
        nameLabel.numberOfLines = 2
        nameLabel.adjustsFontForContentSizeCategory = true
        detailLabel.font = .preferredFont(
            forTextStyle: .caption1)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 2
        detailLabel.adjustsFontForContentSizeCategory = true
        for v in [coverView, nameLabel, detailLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            coverView.topAnchor.constraint(
                equalTo: contentView.topAnchor),
            coverView.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor),
            coverView.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor),
            coverView.heightAnchor.constraint(
                equalTo: coverView.widthAnchor,
                multiplier: 0.72),
            nameLabel.topAnchor.constraint(
                equalTo: coverView.bottomAnchor, constant: 6),
            nameLabel.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor,
                constant: 2),
            nameLabel.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor,
                constant: -2),
            detailLabel.topAnchor.constraint(
                equalTo: nameLabel.bottomAnchor, constant: 1),
            detailLabel.leadingAnchor.constraint(
                equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(
                equalTo: nameLabel.trailingAnchor),
            detailLabel.bottomAnchor.constraint(
                lessThanOrEqualTo: contentView.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(name: String, detail: String,
                   cover: UIImage?) {
        nameLabel.text = name
        detailLabel.text = detail
        coverView.image = cover
            ?? UIImage(systemName: "gamecontroller")
        coverView.contentMode = cover == nil
            ? .center : .scaleAspectFill
        coverView.tintColor = .tertiaryLabel
    }
}

private final class EmptyCell: UICollectionViewCell {
    var onImport: (() -> Void)?
    private let label = UILabel()
    private let button = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        let icon = UIImageView(image: UIImage(
            systemName: "folder.badge.plus"))
        icon.tintColor = .tertiaryLabel
        icon.contentMode = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.textAlignment = .center
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        button.configuration = config
        button.addAction(UIAction { [weak self] _ in
            self?.onImport?()
        }, for: .touchUpInside)
        let stack = UIStackView(
            arrangedSubviews: [icon, label, button])
        stack.axis = .vertical
        stack.spacing = 14
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(
                equalTo: contentView.centerXAnchor),
            stack.centerYAnchor.constraint(
                equalTo: contentView.centerYAnchor),
            stack.leadingAnchor.constraint(
                greaterThanOrEqualTo: contentView.leadingAnchor,
                constant: 24),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: contentView.trailingAnchor,
                constant: -24),
            stack.topAnchor.constraint(
                greaterThanOrEqualTo: contentView.topAnchor,
                constant: 16),
            stack.bottomAnchor.constraint(
                lessThanOrEqualTo: contentView.bottomAnchor,
                constant: -16),
            icon.heightAnchor.constraint(equalToConstant: 52),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(message: String, buttonTitle: String) {
        label.text = message
        button.configuration?.title = buttonTitle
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
                + "记住原生兜底：某游戏证明切后台后只能靠"
                + "原生播放恢复声音后，下次回前台直接原生"
                + "接管，不再等采样判定（约 1 秒出声）。"
        default:
            return nil
        }
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int) -> Int {
        [2, 4, 2, 9, 1, 2][section]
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
        case (3, 5):
            return makeCell(
                tableView, title: "切后台声音恢复",
                detail: host.audioBackgroundStrategyName,
                symbol: "speaker.wave.2",
                accessory: .disclosureIndicator)
        case (3, 6):
            return switchCell(
                tableView, title: "原生音频兜底",
                symbol: "speaker.wave.3",
                isOn: host.nativeAudioFallbackEnabled) {
                [weak self] on in
                self?.host?.nativeAudioFallbackEnabled = on
            }
        case (3, 7):
            return switchCell(
                tableView, title: "记住原生兜底（加速恢复）",
                symbol: "bolt",
                isOn: host.nativeAudioMemoryEnabled) {
                [weak self] on in
                self?.host?.nativeAudioMemoryEnabled = on
            }
        case (3, 8):
            return makeCell(
                tableView, title: "清除兜底记忆",
                detail: host.nativeAudioMemoryCount > 0
                    ? "\(host.nativeAudioMemoryCount) 个游戏"
                    : "无",
                symbol: "eraser",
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
        case (3, 5):
            let choice = ChoiceViewController(
                title: "切后台声音恢复",
                options: [
                    ("标准暂停",
                     "切后台先暂停音频、回前台恢复（默认，"
                     + "参考 Empo 启动器）"),
                    ("保活（旧）",
                     "后台循环近静音保活音频会话"
                     + "（v2.1 以前的方式）"),
                ],
                selected: host.audioBackgroundStrategy) {
                [weak self] mode in
                self?.host?.audioBackgroundStrategy = mode
                self?.reload()
            }
            navigationController?.pushViewController(
                choice, animated: true)
        case (3, 8):
            let alert = UIAlertController(
                title: "清除兜底记忆？",
                message: "已记住的 \(host.nativeAudioMemoryCount) "
                    + "个游戏下次切后台回前台会重新走采样判定"
                    + "（慢几秒），证明后会再次记住。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(
                title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(
                title: "清除", style: .destructive) {
                [weak self] _ in
                self?.host?.clearNativeAudioMemory()
                self?.reload()
            })
            present(alert, animated: true)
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
        caption.text = "预览（横屏游戏内效果）· 布局按游戏分别保存"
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

/// Dashed XY alignment guides drawn over the editor
/// canvas while dragging (v2.2). Non-interactive.
private final class SnapGuidesView: UIView {
    var guides: [SnapGuide] = [] {
        didSet { setNeedsDisplay() }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(),
              !guides.isEmpty else { return }
        ctx.setStrokeColor(
            UIColor.systemYellow.cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [6, 4])
        for g in guides {
            ctx.beginPath()
            if g.vertical {
                ctx.move(to: CGPoint(
                    x: CGFloat(g.position), y: 0))
                ctx.addLine(to: CGPoint(
                    x: CGFloat(g.position),
                    y: bounds.height))
            } else {
                ctx.move(to: CGPoint(
                    x: 0, y: CGFloat(g.position)))
                ctx.addLine(to: CGPoint(
                    x: bounds.width,
                    y: CGFloat(g.position)))
            }
            ctx.strokePath()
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
    private let guidesView = SnapGuidesView()
    private let panel = UIView()
    private var panelCollapsed = false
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
        canvas.onGuidesChanged = { [weak self] guides in
            self?.guidesView.guides = guides
        }
        view.addSubview(canvas)
        view.addSubview(guidesView)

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
        bar.addArrangedSubview(barButton("收起面板") {
            [weak self] in self?.togglePanel()
        })
        selectionLabel.textColor = .white
        selectionLabel.font = .systemFont(ofSize: 13)
        bar.addArrangedSubview(selectionLabel)
        view.addSubview(bar)

        panel.backgroundColor = UIColor(white: 0, alpha: 0.55)
        panel.layer.cornerRadius = 14
        view.addSubview(panel)
        warningLabel.textColor = .systemYellow
        warningLabel.font = .systemFont(ofSize: 12)
        warningLabel.numberOfLines = 1
        panel.addSubview(warningLabel)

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
            panel.addSubview(label)
            panel.addSubview(slider)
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
        guidesView.translatesAutoresizingMaskIntoConstraints =
            false
        panel.translatesAutoresizingMaskIntoConstraints = false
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
            guidesView.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            guidesView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            guidesView.topAnchor.constraint(
                equalTo: view.topAnchor),
            guidesView.bottomAnchor.constraint(
                equalTo: view.bottomAnchor),
            panel.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 8),
            panel.trailingAnchor.constraint(
                lessThanOrEqualTo: safe.trailingAnchor,
                constant: -8),
            panel.bottomAnchor.constraint(
                equalTo: safe.bottomAnchor, constant: -6),
            bar.leadingAnchor.constraint(
                equalTo: safe.leadingAnchor, constant: 12),
            bar.topAnchor.constraint(
                equalTo: safe.topAnchor, constant: 6),
            warningLabel.leadingAnchor.constraint(
                equalTo: panel.leadingAnchor, constant: 12),
            warningLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: panel.trailingAnchor,
                constant: -12),
            warningLabel.topAnchor.constraint(
                equalTo: panel.topAnchor, constant: 6),
            sizeLabel.leadingAnchor.constraint(
                equalTo: panel.leadingAnchor, constant: 12),
            sizeLabel.topAnchor.constraint(
                equalTo: warningLabel.bottomAnchor,
                constant: 6),
            sizeLabel.bottomAnchor.constraint(
                equalTo: panel.bottomAnchor, constant: -10),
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

    private func togglePanel() {
        panelCollapsed.toggle()
        panel.isHidden = panelCollapsed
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
            : "拖动按钮调整位置（靠近其它按钮自动对齐吸附），点选后可改大小/透明度/标签"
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
