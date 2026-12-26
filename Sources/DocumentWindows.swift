import AppKit
import SwiftUI

final class DocumentWindow: NSWindow {
    let workspace = Workspace()

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, workspace.formatPainter != nil, attachedSheet == nil {
            workspace.cancelFormatPainter()
            return
        }
        if event.type == .keyDown, attachedSheet == nil, case .presentation = workspace.editor,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           !(firstResponder is NSText), !(firstResponder is NSTextField), !(firstResponder is NSSlider) {
            // WebKit handles its own keys so marked text, carets and drags keep priority.
            let responder = firstResponder as? NSView
            if let canvas = workspace.slideCanvas, responder === canvas.view || responder?.isDescendant(of: canvas.view) == true {
                super.sendEvent(event)
                return
            }
            let keys: [UInt16: String] = [123:"ArrowLeft",124:"ArrowRight",125:"ArrowDown",126:"ArrowUp",
                                          116:"PageUp",121:"PageDown",53:"Escape",36:"Enter",76:"Enter"]
            if let key = keys[event.keyCode], workspace.slideKey(key) { return }
        }
        super.sendEvent(event)
    }
}

// A window owns its document's editor, selection, undo history and pending work.
final class DocumentWindows: NSObject, NSWindowDelegate {
    private(set) var windows: [DocumentWindow] = []

    var current: DocumentWindow? {
        (NSApp.keyWindow as? DocumentWindow) ?? (NSApp.mainWindow as? DocumentWindow)
    }

    func showWindow() {
        if let window = current ?? windows.first {
            bringForward(window)
        } else {
            newWindow().makeKeyAndOrderFront(nil)
        }
    }

    func chooseFiles() {
        let window = current ?? windows.first ?? newWindow()
        bringForward(window)
        window.workspace.chooseFile()
    }

    private func bringForward(_ window: DocumentWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func newWindow() -> DocumentWindow {
        let window = DocumentWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 694),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                    backing: .buffered, defer: false)
        let workspace = window.workspace
        workspace.window = window
        workspace.openDocuments = { [weak self, weak window] urls in
            self?.open(urls, from: window)
        }
        let host = NSHostingView(rootView: WorkspaceView(workspace: workspace))
        host.sizingOptions = []
        window.contentView = host
        window.title = Workspace.appName
        window.contentMinSize = NSSize(width: 560, height: 500)
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let previous = windows.first, let screen = previous.screen {
            let visible = screen.visibleFrame
            var frame = window.frame
            frame.origin.x = previous.frame.minX + 24
            var top = previous.frame.maxY - 24
            if frame.maxX > visible.maxX { frame.origin.x = visible.minX }
            if top - frame.height < visible.minY { top = visible.maxY }
            frame.origin.y = top - frame.height
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
        } else {
            window.center()
        }
        windows.insert(window, at: 0)
        return window
    }

    private func existingWindow(for url: URL) -> DocumentWindow? {
        if let exact = windows.first(where: { $0.workspace.url == url }) { return exact }
        // Case variants and hard links can name the same file on macOS.
        guard let id = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else { return nil }
        return windows.first { window in
            guard let other = window.workspace.url,
                  let otherID = try? other.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else { return false }
            return id.isEqual(otherID)
        }
    }

    func open(_ urls: [URL], from source: DocumentWindow? = nil) {
        for input in urls {
            let url = input.standardizedFileURL.resolvingSymlinksInPath()
            if let window = existingWindow(for: url) {
                bringForward(window)
                continue
            }
            let empty = source.flatMap { candidate in
                windows.contains(candidate) && candidate.workspace.url == nil ? candidate : nil
            } ?? windows.first { $0.workspace.url == nil }
            let window = empty ?? newWindow()
            window.workspace.open(url)
            if window.workspace.url == nil, empty == nil, windows.count > 1 {
                window.close()
                continue
            }
            bringForward(window)
        }
    }

    private var pair: [DocumentWindow] {
        Array(windows.lazy.filter {
            $0.workspace.url != nil && !$0.styleMask.contains(.fullScreen) && $0.attachedSheet == nil
        }.prefix(2))
    }

    var canTile: Bool {
        guard let current, current.workspace.url != nil, !current.styleMask.contains(.fullScreen),
              let screen = current.screen, screen.visibleFrame.width >= 1120 else { return false }
        return pair.count == 2 && pair.first === current
    }

    func tile() {
        guard canTile, let screen = current?.screen else { return }
        let documents = pair
        let area = screen.visibleFrame
        let width = floor(area.width / 2)
        for (index, window) in documents.enumerated().reversed() {
            bringForward(window)
            let frame = NSRect(x: area.minX + CGFloat(index) * width, y: area.minY,
                               width: index == 0 ? width : area.width-width, height: area.height)
            if frame.width < 800 && !window.workspace.isFocused { window.workspace.toggleFocus() }
            window.setFrame(frame, display: true)
        }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        guard let window = notification.object as? DocumentWindow,
              let index = windows.firstIndex(of: window), index > 0 else { return }
        windows.remove(at: index)
        windows.insert(window, at: 0)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? DocumentWindow else { return }
        let narrow = window.frame.width < 800
        if window.workspace.narrowWindow != narrow { window.workspace.narrowWindow = narrow }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        (notification.object as? DocumentWindow)?.workspace.setFullScreen(true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        (notification.object as? DocumentWindow)?.workspace.setFullScreen(false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        (sender as? DocumentWindow)?.workspace.finishCurrent() ?? true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? DocumentWindow else { return }
        windows.removeAll { $0 === window }
        window.workspace.window = nil
        window.workspace.closeFileWithoutPrompt()
    }

    func confirmQuit() -> Bool {
        for window in windows where window.workspace.isDirty {
            bringForward(window)
            if !window.workspace.finishCurrent() { return false }
        }
        return true
    }
}
