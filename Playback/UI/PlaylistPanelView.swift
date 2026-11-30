//  PlaylistPanelView.swift
//  MetalPlayer 重建工程 —— 播放列表面板（Phase 2）
//
//  原版骨架观测到的成员方法：
//      setItems([PlaylistItem], currentIndex: Int)
//      show() / hide()
//      deleteAction()
//      tableViewSelectionDidChange(Notification)
//
//  反射段给出的控件名与回调名（都用上了）：
//      scrollView  tableView  deleteButton  playlistPanelView
//      onSelectIndex  onDeleteIndex  onMoveItem  onAppendPlaylistURLs  onClose
//
//  `onMoveItem` + `PlayerWindowController.movePlaylistItem(from:to:)` 说明**支持拖拽排序**，
//  所以表格注册了自己的拖拽类型、实现了 validateDrop / acceptDrop。

import Foundation
import AppKit

final class PlaylistPanelView: NSView {

    // MARK: 回调（名字取自反射池）

    var onSelectIndex: ((Int) -> Void)?
    var onDeleteIndex: ((Int) -> Void)?
    var onMoveItem: ((Int, Int) -> Void)?
    var onAppendPlaylistURLs: (([URL]) -> Void)?
    var onOpenPlaylist: (() -> Void)?
    var onSavePlaylist: (() -> Void)?
    var onClosePanel: (() -> Void)?

    // MARK: 子视图

    private let headerLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let deleteButton = OverlayPillButton()
    private let openButton = OverlayPillButton()
    private let saveButton = OverlayPillButton()
    private let closeButton = OverlayPillButton()
    private let emptyState = NSStackView()

    // MARK: 数据

    private var items: [PlaylistItem] = []
    private var currentIndex: Int = -1

    /// `setItems` 里的程序化 `selectRowIndexes` 也会触发 `tableViewSelectionDidChange`，
    /// 用它屏蔽掉假回调，否则「刷新列表」会变成「重播当前曲」。
    /// 注意：必须是 stored property，只能放在主类体里 —— Swift 的 extension 不允许存属性。
    private var isProgrammaticSelection = false

    /// 拖拽排序用的私有类型。用 bundle ID 前缀避免与其它 view 的拖拽撞车。
    private static let rowDragType =
        NSPasteboard.PasteboardType("com.yingyejiulimeng.macrifeplayer.playlist-row")

    private static let panelWidth: CGFloat = 320

    // MARK: - 构造

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        buildUI()
    }

    // MARK: - UI

    private func buildUI() {
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 0.98).cgColor
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        headerLabel.stringValue = L10n.t("playlist")
        headerLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        headerLabel.textColor = .white
        countLabel.font = .systemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = NSColor(white: 0.68, alpha: 1)

        let header = NSStackView(views: [headerLabel, countLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 3
        header.translatesAutoresizingMaskIntoConstraints = false

        configure(closeButton, symbol: "xmark", label: L10n.t("close"), action: #selector(closeAction(_:)))
        configure(deleteButton, symbol: "trash", label: MPText.t("从列表移除", "Remove from Playlist"),
                  action: #selector(deleteAction))
        configure(openButton, symbol: "folder", title: MPText.t("打开…", "Open…"),
                  label: L10n.t("open_playlist"), action: #selector(openAction(_:)))
        configure(saveButton, symbol: "square.and.arrow.down", title: MPText.t("保存…", "Save…"),
                  label: L10n.t("save_playlist"), action: #selector(saveAction(_:)))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("playlistItem"))
        column.width = Self.panelWidth - 20
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.style = .plain
        tableView.headerView = nil
        tableView.rowHeight = 50
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClick(_:))
        tableView.registerForDraggedTypes([Self.rowDragType])

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let emptyIcon = NSImageView()
        emptyIcon.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 25, weight: .regular))
        emptyIcon.contentTintColor = NSColor(white: 0.58, alpha: 1)
        let emptyTitle = NSTextField(labelWithString: MPText.t("列表为空", "Playlist is Empty"))
        emptyTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        emptyTitle.textColor = NSColor(white: 0.91, alpha: 1)
        let emptyHint = NSTextField(labelWithString: MPText.t("打开视频或载入播放列表", "Open a video or load a playlist"))
        emptyHint.font = .systemFont(ofSize: 11.5)
        emptyHint.textColor = NSColor(white: 0.68, alpha: 1)
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 7
        for view in [emptyIcon, emptyTitle, emptyHint] { emptyState.addArrangedSubview(view) }
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        for view in [header, closeButton, scrollView, emptyState, separator, deleteButton, openButton, saveButton] {
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.panelWidth),

            header.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scrollView.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -8),
            emptyState.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            deleteButton.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 10),
            deleteButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            deleteButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            openButton.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
            openButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            saveButton.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
            saveButton.trailingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: -8),
        ])
        setItems([], currentIndex: -1)
    }

    private func configure(_ button: OverlayPillButton, symbol: String, title: String = "",
                           label: String, action: Selector) {
        button.title = title
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        button.usesSymbolOnly = title.isEmpty
        button.imageHugsTitle = !title.isEmpty
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        button.widthAnchor.constraint(equalToConstant: title.isEmpty ? 30 : 84).isActive = true
    }

    // MARK: - 数据（观测方法）

    func setItems(_ items: [PlaylistItem], currentIndex: Int) {
        self.items = items
        self.currentIndex = currentIndex
        tableView.reloadData()
        countLabel.stringValue = MPText.t("\(items.count) 项", items.count == 1 ? "1 item" : "\(items.count) items")
        emptyState.isHidden = !items.isEmpty
        saveButton.isEnabled = !items.isEmpty
        deleteButton.isEnabled = currentIndex >= 0 && currentIndex < items.count

        // 程序化选中要屏蔽 selectionDidChange，否则「刷新列表」会被当成「用户点了这一行」→ 重播。
        isProgrammaticSelection = true
        if currentIndex >= 0, currentIndex < items.count {
            tableView.selectRowIndexes(IndexSet(integer: currentIndex), byExtendingSelection: false)
            tableView.scrollRowToVisible(currentIndex)
        } else {
            tableView.deselectAll(nil)
        }
        isProgrammaticSelection = false
    }

    // MARK: - 显示 / 隐藏（观测方法）

    private(set) var isShown = false

    func show() {
        guard !isShown else { return }
        isShown = true
        isHidden = false
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        isHidden = true
    }

    func toggle() { isShown ? hide() : show() }

    // MARK: - 动作（观测方法 deleteAction）

    @objc func deleteAction() {
        let row = tableView.selectedRow >= 0 ? tableView.selectedRow : currentIndex
        guard row >= 0, row < items.count else { return }
        onDeleteIndex?(row)
    }

    @objc private func closeAction(_ sender: Any?) { onClosePanel?() }

    @objc private func openAction(_ sender: Any?) { onOpenPlaylist?() }

    @objc private func saveAction(_ sender: Any?) { onSavePlaylist?() }

    @objc private func tableDoubleClick(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, row < items.count else { return }
        onSelectIndex?(row)
    }

    /// 把外部的 URL 追加进列表（由窗口控制器调用；也用于拖文件到面板上）。
    func acceptDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        onAppendPlaylistURLs?(urls)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty else {
            return false
        }
        acceptDroppedURLs(urls)
        return true
    }
}

// MARK: - 表格数据源 / 代理

extension PlaylistPanelView: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = PlaylistRowView()
        rowView.isCurrent = row == currentIndex
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("playlistCell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? PlaylistCellView ?? PlaylistCellView()
        cell.identifier = id
        cell.configure(item: items[row], isCurrent: row == currentIndex)
        return cell
    }

    /// 观测方法：选中变化 → 通知外部切曲。
    /// 注意：只在**用户点击**时回调。`setItems` 里的程序化 `selectRowIndexes`
    /// 也会触发这个通知，所以用 `isProgrammaticSelection` 屏蔽掉 —— 否则
    /// 「列表刷新」会变成「重新播一遍当前曲」，是死循环。
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelection else { return }
        let row = tableView.selectedRow
        deleteButton.isEnabled = row >= 0 && row < items.count
        guard row >= 0, row < items.count, row != currentIndex else { return }
        onSelectIndex?(row)
    }

    // MARK: 拖拽排序（对应 movePlaylistItem(from:to:)）

    func tableView(_ tableView: NSTableView,
                   pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let entry = NSPasteboardItem()
        entry.setString(String(row), forType: Self.rowDragType)
        return entry
    }

    func tableView(_ tableView: NSTableView,
                   validateDrop info: NSDraggingInfo,
                   proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation)
    -> NSDragOperation {
        // 只接受「插到某行之前」，且来源必须是本表格
        guard dropOperation == .above,
              info.draggingSource as? NSTableView === tableView else { return [] }
        return .move
    }

    func tableView(_ tableView: NSTableView,
                   acceptDrop info: NSDraggingInfo,
                   row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let raw = info.draggingPasteboard.string(forType: Self.rowDragType),
              let from = Int(raw) else { return false }
        // 目标行是「插入点」，从后面往前移时要减一
        var to = row
        if from < to { to -= 1 }
        guard from != to, from >= 0, from < items.count else { return false }
        onMoveItem?(from, to)
        return true
    }
}

private final class PlaylistRowView: NSTableRowView {
    var isCurrent = false

    override func drawBackground(in dirtyRect: NSRect) {
        guard isCurrent, !isSelected else { return }
        drawHighlight(color: NSColor(srgbRed: 0.16, green: 0.23, blue: 0.38, alpha: 1))
    }

    override func drawSelection(in dirtyRect: NSRect) {
        drawHighlight(color: isCurrent
            ? NSColor(srgbRed: 0.16, green: 0.29, blue: 0.51, alpha: 1)
            : NSColor(white: 1, alpha: 0.12))
    }

    private func drawHighlight(color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 0), xRadius: 9, yRadius: 9).fill()
    }
}

private final class PlaylistCellView: NSTableCellView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let iconTile = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconTile.wantsLayer = true
        iconTile.layer?.cornerRadius = 7
        iconTile.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconTile.addSubview(icon)
        addSubview(iconTile)

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.lineBreakMode = .byTruncatingTail
        for label in [titleLabel, detailLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [titleLabel, detailLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        labels.translatesAutoresizingMaskIntoConstraints = false
        addSubview(labels)
        textField = titleLabel

        NSLayoutConstraint.activate([
            iconTile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconTile.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconTile.widthAnchor.constraint(equalToConstant: 32),
            iconTile.heightAnchor.constraint(equalToConstant: 32),
            icon.centerXAnchor.constraint(equalTo: iconTile.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 17),
            icon.heightAnchor.constraint(equalToConstant: 17),
            labels.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: 9),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.widthAnchor.constraint(equalTo: labels.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: labels.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(item: PlaylistItem, isCurrent: Bool) {
        let missing = item.isMissing
        titleLabel.stringValue = item.title
        titleLabel.textColor = NSColor(white: missing ? 0.63 : 0.98, alpha: 1)
        detailLabel.textColor = NSColor(white: 0.75, alpha: 1)
        let format = item.url.pathExtension.uppercased()
        let size = item.byteSize
        let fileInfo = [format, size > 0 ? ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        detailLabel.stringValue = missing ? MPText.t("文件不存在", "File Missing") : fileInfo
        toolTip = item.title + "\n" + item.url.path

        icon.image = NSImage(systemSymbolName: missing ? "exclamationmark.circle" : isCurrent ? "play.fill" : "film",
                             accessibilityDescription: nil)
        icon.contentTintColor = isCurrent ? .white : NSColor(white: 0.77, alpha: 1)
        iconTile.layer?.backgroundColor = (isCurrent
            ? NSColor(srgbRed: 0.20, green: 0.37, blue: 0.67, alpha: 1)
            : NSColor(white: 1, alpha: 0.08)).cgColor
        if isCurrent && !missing {
            icon.setAccessibilityLabel(MPText.t("当前项目", "Current Item"))
        } else {
            icon.setAccessibilityLabel(nil)
        }
    }
}
