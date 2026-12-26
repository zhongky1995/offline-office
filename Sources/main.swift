import AppKit

final class OfficeApp: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let documents = DocumentWindows()
    private var window: DocumentWindow? { documents.current }
    private var workspace: Workspace? { window?.workspace }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let app = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 \(Workspace.appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 \(Workspace.appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 \(Workspace.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.submenu = appMenu
        menu.addItem(app)

        let file = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        add("打开文件…", #selector(openFile), "o", to: fileMenu)
        add("保存", #selector(saveFile), "s", to: fileMenu)
        add("导出 PDF…", #selector(exportPDF), "", to: fileMenu)
        add("转换为可编辑副本…", #selector(convertLegacy), "", to: fileMenu)
        add("关闭文档", #selector(closeFile), "w", to: fileMenu)
        file.submenu = fileMenu
        menu.addItem(file)

        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        add("撤销", #selector(undoEdit), "z", to: editMenu)
        add("重做", #selector(redoEdit), "Z", to: editMenu)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        add("查找文档", #selector(findDocument), "f", to: editMenu)
        add("查找下一个", #selector(findNext), "g", to: editMenu)
        add("查找上一个", #selector(findPrevious), "G", to: editMenu)
        edit.submenu = editMenu
        menu.addItem(edit)

        let view = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        add("全部幻灯片", #selector(toggleSlides), "2", to: viewMenu)
        add("专注查看", #selector(toggleFocus), "f", to: viewMenu, modifiers: [.command, .shift])
        add("隐藏工具栏", #selector(toggleToolbar), "t", to: viewMenu, modifiers: [.command, .option])
        add("隐藏右侧栏", #selector(toggleInspector), "s", to: viewMenu, modifiers: [.command, .option])
        viewMenu.addItem(.separator())
        add("放大", #selector(zoomIn), "=", to: viewMenu)
        add("缩小", #selector(zoomOut), "-", to: viewMenu)
        add("原始大小", #selector(actualSize), "0", to: viewMenu)
        viewMenu.addItem(.separator())
        add("适合整页", #selector(fitPage), "", to: viewMenu)
        add("适合页宽", #selector(fitWidth), "", to: viewMenu)
        viewMenu.addItem(.separator())
        add("进入全屏", #selector(toggleWindowFullScreen), "f", to: viewMenu, modifiers: [.command, .control])
        view.submenu = viewMenu
        menu.addItem(view)
        let windows = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        add("与上一份文档左右并排", #selector(tileDocuments), "2", to: windowMenu, modifiers: [.command, .control])
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "全部移到前面", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windows.submenu = windowMenu
        menu.addItem(windows)
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if documents.windows.isEmpty { documents.showWindow() }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func add(_ title: String, _ action: Selector, _ shortcut: String, to menu: NSMenu,
                     modifiers: NSEvent.ModifierFlags = .command) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: shortcut)
        if modifiers != .command { item.keyEquivalentModifierMask = modifiers }
        item.target = self
    }

    private var fieldUndo: UndoManager? {
        guard let view = NSApp.keyWindow?.firstResponder as? NSTextView,
              view.isFieldEditor || NSApp.keyWindow !== window else { return nil }
        return view.undoManager
    }
    @objc private func undoEdit() {
        if let fieldUndo { fieldUndo.undo() } else { workspace?.undo() }
    }
    @objc private func redoEdit() {
        if let fieldUndo { fieldUndo.redo() } else { workspace?.undo(true) }
    }
    @objc private func openFile() { documents.chooseFiles() }
    @objc private func convertLegacy() { workspace?.convertLegacy() }
    @objc private func exportPDF() { workspace?.exportPDF() }
    @objc private func saveFile() { workspace?.save() }
    @objc private func closeFile() { window?.performClose(nil) }
    @objc private func findDocument() { workspace?.openFind() }
    @objc private func findNext() { workspace?.find() }
    @objc private func findPrevious() { workspace?.find(-1) }
    @objc private func toggleInspector() { workspace?.toggleInspector() }
    @objc private func toggleToolbar() { workspace?.toggleToolbar() }
    @objc private func toggleSlides() { workspace?.toggleSlideOverview() }
    @objc private func toggleFocus() { workspace?.toggleFocus() }
    @objc private func toggleWindowFullScreen() { window?.toggleFullScreen(nil) }

    @objc private func tileDocuments() { documents.tile() }

    @objc private func zoomIn() { workspace?.changeZoom(1) }
    @objc private func zoomOut() { workspace?.changeZoom(-1) }
    @objc private func actualSize() { workspace?.fitZoom(.manual) }
    @objc private func fitPage() { workspace?.fitZoom(.page) }
    @objc private func fitWidth() { workspace?.fitZoom(.width) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openFile): return true
        case #selector(tileDocuments): return documents.canTile
        case #selector(undoEdit): return fieldUndo?.canUndo ?? workspace?.canUndo ?? false
        case #selector(redoEdit): return fieldUndo?.canRedo ?? workspace?.canRedo ?? false
        default: break
        }
        guard let workspace else { return false }
        switch menuItem.action {
        case #selector(toggleSlides):
            menuItem.title = workspace.slideOverview ? "返回单页" : "全部幻灯片"
            return workspace.canShowSlides
        case #selector(toggleFocus):
            menuItem.title = workspace.isFocused ? "退出专注查看" : "专注查看"
            return workspace.editor != nil
        case #selector(toggleToolbar):
            menuItem.title = workspace.panels.toolbar ? "隐藏工具栏" : "显示工具栏"
            return workspace.editor != nil
        case #selector(toggleInspector):
            menuItem.title = workspace.inspectorVisible ? "隐藏右侧栏" : "显示右侧栏"
            return workspace.canToggleInspector
        case #selector(toggleWindowFullScreen):
            menuItem.title = window?.styleMask.contains(.fullScreen) == true ? "退出全屏" : "进入全屏"
            return window?.isVisible == true
        case #selector(convertLegacy): return workspace.legacyFormat != nil && !workspace.convertingLegacy
        case #selector(exportPDF):
            menuItem.title = workspace.exportTitle
            return workspace.canExportPDF
        case #selector(saveFile): return workspace.isDirty
        case #selector(closeFile): return true
        case #selector(findDocument): return workspace.canSearch
        case #selector(findNext), #selector(findPrevious):
            return workspace.canSearch && workspace.showFind && !workspace.findText.isEmpty && !workspace.findScanning
        case #selector(fitWidth), #selector(fitPage): return !workspace.slideOverview && (workspace.canvasDocument != nil || workspace.slideCanvas != nil || workspace.wordCanvas != nil)
        case #selector(zoomIn), #selector(zoomOut), #selector(actualSize): return workspace.canZoom
        default: return true
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        documents.open(urls)
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        documents.showWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        documents.confirmQuit() ? .terminateNow : .terminateCancel
    }
}

let application = NSApplication.shared
let delegate = OfficeApp()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
