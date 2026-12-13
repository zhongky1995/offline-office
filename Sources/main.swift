import AppKit
import SwiftUI

final class OfficeApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let workspace = Workspace()
    private var window: NSWindow?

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
        add("放大", #selector(zoomIn), "=", to: viewMenu)
        add("缩小", #selector(zoomOut), "-", to: viewMenu)
        add("原始大小", #selector(actualSize), "0", to: viewMenu)
        viewMenu.addItem(.separator())
        add("适合整页", #selector(fitPage), "", to: viewMenu)
        add("适合页宽", #selector(fitWidth), "", to: viewMenu)
        view.submenu = viewMenu
        menu.addItem(view)
        NSApp.mainMenu = menu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        displayWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func displayWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 694),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: WorkspaceView(workspace: workspace))
        window.title = workspace.url?.lastPathComponent ?? Workspace.appName
        window.contentMinSize = NSSize(width: 800, height: 500)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        workspace.window = window
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    private func add(_ title: String, _ action: Selector, _ shortcut: String, to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: shortcut)
        item.target = self
    }

    private var fieldUndo: UndoManager? {
        guard let view = NSApp.keyWindow?.firstResponder as? NSTextView,
              view.isFieldEditor || NSApp.keyWindow !== window else { return nil }
        return view.undoManager
    }
    @objc private func undoEdit() {
        if let fieldUndo { fieldUndo.undo() } else { workspace.undo() }
    }
    @objc private func redoEdit() {
        if let fieldUndo { fieldUndo.redo() } else { workspace.undo(true) }
    }
    @objc private func openFile() { displayWindow(); workspace.chooseFile() }
    @objc private func saveFile() { workspace.save() }
    @objc private func closeFile() { workspace.closeFile() }
    @objc private func findDocument() { workspace.openFind() }
    @objc private func findNext() { workspace.find() }
    @objc private func findPrevious() { workspace.find(-1) }
    @objc private func zoomIn() { workspace.changeZoom(1) }
    @objc private func zoomOut() { workspace.changeZoom(-1) }
    @objc private func actualSize() { workspace.fitZoom(.manual) }
    @objc private func fitPage() { workspace.fitZoom(.page) }
    @objc private func fitWidth() { workspace.fitZoom(.width) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoEdit): return fieldUndo?.canUndo ?? workspace.canUndo
        case #selector(redoEdit): return fieldUndo?.canRedo ?? workspace.canRedo
        case #selector(saveFile): return workspace.isDirty
        case #selector(closeFile): return workspace.url != nil
        case #selector(findDocument): return workspace.canSearch
        case #selector(findNext), #selector(findPrevious):
            return workspace.canSearch && workspace.showFind && !workspace.findText.isEmpty && !workspace.findScanning
        case #selector(fitWidth), #selector(fitPage): return workspace.canvasDocument != nil || workspace.slideCanvas != nil || workspace.wordCanvas != nil
        case #selector(zoomIn), #selector(zoomOut), #selector(actualSize): return workspace.canZoom
        default: return true
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        displayWindow()
        if let url = urls.first { workspace.open(url) }
    }

    func applicationShouldHandleReopen(_ application: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        displayWindow()
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard workspace.finishCurrent() else { return false }
        workspace.closeFileWithoutPrompt()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        workspace.finishCurrent() ? .terminateNow : .terminateCancel
    }
}

let application = NSApplication.shared
let delegate = OfficeApp()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
