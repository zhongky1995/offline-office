import SwiftUI
import PDFKit
import UniformTypeIdentifiers

private let accent = Color(red: 0.08, green: 0.43, blue: 0.37)

private struct AdaptiveToolbar: ViewModifier {
    let narrow: Bool

    func body(content: Content) -> some View {
        if narrow {
            ScrollView(.horizontal, showsIndicators: false) {
                content.fixedSize(horizontal: true, vertical: false)
            }.fixedSize(horizontal: false, vertical: true)
        } else {
            content
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var workspace: Workspace
    @FocusState private var findFocused: Bool
    private static let versionLabel: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return [Workspace.appName, version].compactMap { $0 }.joined(separator: " ")
    }()

    private var versionBadge: some View {
        Text(verbatim: Self.versionLabel)
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editor = workspace.editor {
                if workspace.panels.toolbar {
                    documentToolbar(for: editor)
                        .modifier(AdaptiveToolbar(narrow: workspace.narrowWindow))
                    Divider()
                    if workspace.showingGrid {
                        SheetFormatBar(workspace: workspace)
                            .modifier(AdaptiveToolbar(narrow: workspace.narrowWindow))
                        Divider()
                    }
                    if workspace.canReplaceWord {
                        wordFormatting
                            .modifier(AdaptiveToolbar(narrow: workspace.narrowWindow))
                        Divider()
                    }
                }
                if workspace.showFind, workspace.canSearch {
                    findBar
                    Divider()
                }
                editorBody(for: editor)
                Divider()
                statusBar
            } else {
                welcome
                    .overlay(alignment: .bottomLeading) {
                        versionBadge.padding(.leading, 17).padding(.bottom, 10)
                    }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .frame(minWidth: 560, minHeight: 500)
        .onDrop(of: [.fileURL], isTargeted: nil) { items in
            guard !items.isEmpty else { return false }
            Task { @MainActor in
                var urls: [URL] = []
                for item in items {
                    let url: URL? = await withCheckedContinuation { continuation in
                        _ = item.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
                    }
                    if let url { urls.append(url) }
                }
                workspace.requestOpen(urls)
            }
            return true
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
               let icon = NSImage(contentsOf: iconURL) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 82, height: 82)
                    .padding(.leading, -8)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(Workspace.appName).font(.system(size: 39, weight: .semibold))
                Text("打开或拖入 Word、Excel、PowerPoint 和 PDF 文件。")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
            }
            Button { workspace.chooseFile() } label: {
                Label("打开文件…", systemImage: "folder")
                    .padding(.horizontal, 9).padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(.horizontal, 60)
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(colors: [accent.opacity(0.13), Color(nsColor: .windowBackgroundColor)],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
        }
    }

    private func documentToolbar(for editor: Workspace.Editor) -> some View {
        HStack(spacing: 12) {
            Button { workspace.chooseFile() } label: { Label("打开…", systemImage: "folder") }
            if let format = workspace.legacyFormat {
                Button { workspace.convertLegacy() } label: {
                    if workspace.convertingLegacy {
                        HStack { ProgressView().controlSize(.small); Text("正在转换…") }
                    } else {
                        Label("转为 " + format.rawValue.uppercased() + " 编辑…", systemImage: "doc.badge.plus")
                    }
                }.disabled(workspace.convertingLegacy).help(format.warning)
            } else {
                Button { workspace.save() } label: { Label("保存", systemImage: "square.and.arrow.down") }
                    .disabled(!workspace.isDirty)
                    .help("保存回原文件（⌘S）")
            }
            Button { workspace.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!workspace.canUndo).help("撤销（⌘Z）").accessibilityLabel("撤销")
            Button { workspace.undo(true) } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!workspace.canRedo).help("重做（⇧⌘Z）").accessibilityLabel("重做")
            if workspace.showingGrid {
                let painter = workspace.formatPainter
                Button {
                    let event = NSApp.currentEvent
                    let doubleClick = event?.type == .leftMouseUp && event?.clickCount == 2
                    workspace.toggleFormatPainter(continuous: doubleClick || event?.modifierFlags.contains(.shift) == true)
                } label: {
                    Label(painter?.continuous == true ? "连续刷" : "格式刷",
                          systemImage: painter == nil ? "paintbrush" : "paintbrush.fill")
                        .foregroundStyle(painter == nil ? Color.primary : accent)
                }
                .background(painter == nil ? Color.clear : accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                .fixedSize()
                .disabled(workspace.sheet?.canResize != true && painter == nil)
                .help("单击刷一次，双击或按住 ⇧ 点击可连续刷。点击或拖选目标区域，按 Esc 退出。")
                .contextMenu {
                    Button("连续格式刷") { workspace.toggleFormatPainter(continuous: true) }
                    if painter != nil { Button("取消格式刷") { workspace.cancelFormatPainter() } }
                }
            }
            Spacer()
            switch editor {
            case .word:
                Button { workspace.toggleWordNavigation() } label: { Label("导航", systemImage: "sidebar.left") }
                    .disabled(!workspace.canSearch)
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                    .disabled(!workspace.canSearch)
                if workspace.canReplaceWord {
                    Button { workspace.replaceWordText() } label: { Label("替换…", systemImage: "text.cursor") }
                        .disabled(workspace.reviewView == .original)
                    Button { workspace.toggleWordReview() } label: {
                        Label(workspace.reviewItems.isEmpty ? "审阅" : "审阅 \(workspace.reviewItems.count)",systemImage:"sidebar.right")
                    }
                }
                if workspace.canReplaceWord && workspace.hasWordChanges {
                    Menu("导出 PDF") {
                        Button("正文 PDF…") { workspace.exportWordPDF(.final) }
                        Button("红线版 PDF…") { workspace.exportWordPDF(.markup) }
                    }.fixedSize().disabled(!workspace.canExportWordPDF)
                        .help(workspace.isDirty ? "请先按 ⌘S 保存，再导出 PDF" : "选择导出版本，页面显示不会改变")
                } else {
                    Button { workspace.exportWordPDF(.final) } label: { Label("导出 PDF…", systemImage: "square.and.arrow.up") }
                        .disabled(!workspace.canExportWordPDF)
                        .help(workspace.isDirty ? "请先按 ⌘S 保存，再导出 PDF" : "导出正文 PDF")
                }
            case .workbook:
                if workspace.showingGrid, let sheet = workspace.sheet {
                    let frozen = sheet.frozen
                    let merged = sheet.intersectsMerge(workspace.selection)
                    let target = SheetFreeze(before: workspace.address)
                    Menu {
                        Button(target.isEmpty ? "按所选单元格冻结（请选 A1 以外的单元格）" :
                               "按 \(workspace.address.label) 冻结\(target.summary)") {
                            workspace.freezeAtSelection()
                        }.disabled(target.isEmpty || frozen == target)
                        Divider()
                        Toggle("冻结首行", isOn: Binding(get: { frozen.rows == 1 }, set: { on in
                            workspace.setFreeze(SheetFreeze(rows: on ? 1 : 0, columns: frozen.columns))
                        }))
                        Toggle("冻结首列", isOn: Binding(get: { frozen.columns == 1 }, set: { on in
                            workspace.setFreeze(SheetFreeze(rows: frozen.rows, columns: on ? 1 : 0))
                        }))
                        Button("同时冻结首行和首列") { workspace.setFreeze(.both) }.disabled(frozen == .both)
                        Divider()
                        Button("取消冻结") { workspace.setFreeze(.none) }.disabled(frozen.isEmpty)
                    } label: {
                        Label(frozen.isEmpty ? "冻结" : "已冻结 · \(frozen.boundary.label)", systemImage: "tablecells")
                    }
                    .fixedSize().disabled(!sheet.canResize)
                    .help(frozen.isEmpty ? "选中单元格，冻结它上方的行和左侧的列" : "已冻结\(frozen.summary)")
                    Button { workspace.mergeCells(unmerge: merged) } label: {
                        Label(merged ? "取消合并" : "合并单元格", systemImage: merged ? "arrow.left.and.right" : "arrow.left.and.right.square")
                    }
                    .disabled(!sheet.canResize || (!workspace.selection.multiple && !merged))
                    .help(merged ? "取消选区内的合并，保留原有内容" : "拖选区域后合并，只允许左上角已有内容")
                }
                exportButton
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                    .disabled(!workspace.canSearch)
            case .presentation:
                exportButton
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
            case .quickLook:
                EmptyView()
            case .pdf(let pdf):
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                Button { workspace.highlight() } label: { Label("高亮", systemImage: "highlighter") }
                    .disabled(!pdf.canComment || !workspace.hasPDFSelection)
                    .help("先选择 PDF 上的文字")
                Button { workspace.note() } label: { Label("批注", systemImage: "note.text") }
                    .disabled(!pdf.canComment)
                Button { workspace.toggleInspector() } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .accessibilityLabel("批注列表").help("批注列表")
                Button { workspace.mergePDF() } label: { Label("合并 PDF…", systemImage: "doc.on.doc") }
                    .disabled(!pdf.canAssemble)
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 17)
        .padding(.vertical, 11)
        .background(.bar)
    }

    private var exportButton: some View {
        Button { workspace.exportPDF() } label: {
            if workspace.exportingPDF { ProgressView().controlSize(.small) }
            else { Label("导出 PDF…", systemImage: "square.and.arrow.up") }
        }
        .disabled(!workspace.canExportPDF)
        .accessibilityLabel(workspace.exportTitle)
        .help(workspace.isDirty ? "请先按 ⌘S 保存，再导出 PDF" : workspace.exportTitle)
    }

    private var wordFormatting: some View {
        HStack(spacing: 9) {
            Group {
                if workspace.wordCanvas == nil {
                    Button { workspace.editWordSelection() } label: { Label("修改选中文字…", systemImage: "pencil") }
                }
                Button { workspace.editWordSelection(.bold) } label: { Image(systemName: "bold") }
                    .accessibilityLabel("粗体").help("切换粗体")
                Button { workspace.editWordSelection(.italic) } label: { Image(systemName: "italic") }
                    .accessibilityLabel("斜体").help("切换斜体")
                Button { workspace.editWordSelection(.underline) } label: { Image(systemName: "underline") }
                    .accessibilityLabel("下划线").help("切换下划线")
                Button("字号…") { workspace.editWordSelection(askForSize: true) }
            }
            .disabled(!workspace.canModifyWordSelection || workspace.trackingWord || workspace.reviewView == .original)
            Divider().frame(height:18)
            Button { workspace.askReviewNote() } label: { Label("批注", systemImage: "text.bubble") }
                .disabled(!workspace.hasPDFSelection || workspace.reviewView == .original)
            if workspace.previewBusy { ProgressView().controlSize(.small) }
            Spacer()
            if workspace.showReview || workspace.trackingWord {
                Toggle("记录修订", isOn: Binding(get: { workspace.trackingWord }, set: workspace.trackWord))
                    .toggleStyle(.switch).controlSize(.small)
                    .help("开启后记录正文增删。关闭后直接编辑，保留已有修订。")
            }
            if workspace.showReview && (!workspace.reviewItems.isEmpty || workspace.trackingWord) {
                Picker("显示内容", selection: Binding(get: { workspace.reviewView }, set: workspace.selectReviewView)) {
                    Text("正文").tag(ReviewView.final)
                    Text("红线").tag(ReviewView.markup)
                    if workspace.hasWordChanges { Text("修订前（只读）").tag(ReviewView.original) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: workspace.hasWordChanges ? 247 : 126)
            } else if !workspace.trackingWord {
                Label("普通编辑", systemImage: "pencil").font(.callout).foregroundStyle(.secondary)
                    .help("直接修改正文。需要记录增删时，请点「审阅」并开启「记录修订」。")
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 17)
        .frame(height: 39)
        .background(.bar)
    }

    @ViewBuilder private func editorBody(for editor: Workspace.Editor) -> some View {
        switch editor {
        case .workbook(let workbook):
            WorkbookView(workspace: workspace, workbook: workbook)
        case .quickLook(let url):
            LocalQuickLookView(url: url).id(url)
        case .presentation(let presentation):
            PresentationView(workspace: workspace, presentation: presentation)
        case .word:
            if let canvas = workspace.wordCanvas {
                HStack(spacing: 0) {
                    if workspace.panels.navigation {
                        PaperNavigation(workspace: workspace, canvas: canvas)
                        Divider()
                    }
                    WordPaper(canvas: canvas).id(ObjectIdentifier(canvas))
                        .overlay { if workspace.wordPageCount == 0 { ProgressView("正在排版…") } }
                    if workspace.inspectorVisible {
                        Divider()
                        ReviewSidebar(workspace:workspace)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    if workspace.panels.navigation, let view = workspace.pdfView {
                        WordNavigation(workspace: workspace, view: view)
                        Divider()
                    }
                    OfficePreview(workspace: workspace)
                }
                .id(workspace.url)
            }
        case .pdf(let pdf):
            HStack(spacing: 0) {
                PDFCanvas(document: pdf.document, workspace: workspace).id(pdf.url)
                if workspace.inspectorVisible {
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        Text("批注列表").font(.system(size: 19, weight: .semibold))
                        let notes = workspace.notes(in: pdf)
                        if notes.isEmpty {
                            Text("此文件没有文字批注。").font(.callout).foregroundStyle(.secondary)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 11) {
                                ForEach(notes) { note in
                                    Button { workspace.pdfView?.go(to: note.page) } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("第 \(note.number) 页").font(.caption)
                                            Text(note.text).font(.callout).foregroundStyle(.primary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .frame(width: 252, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                }
            }
        }
    }

    private var findBar: some View {
        HStack(spacing: 9) {
            if case .presentation = workspace.editor, let hit = workspace.findHit {
                Text(hit.description).font(.caption.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                Text(hit.excerpt).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(hit.excerpt)
            } else if let scope = workspace.officeSearchScope {
                Text(scope).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 5)
            TextField("查找文档", text: $workspace.findText)
                .focused($findFocused)
                .accessibilityLabel("查找文档")
                .onAppear { focusFind() }
                .onChange(of: workspace.findFocusRequest) { _ in focusFind() }
                .onSubmit { workspace.find() }
                .onExitCommand { workspace.closeFind() }
                .frame(width: 210)
            if workspace.findScanning {
                ProgressView().controlSize(.small).accessibilityLabel("正在查找")
            } else if workspace.hasSearched {
                Text(workspace.findCount == 0
                     ? (workspace.findSkippedPart ? "暂无匹配" : "无匹配")
                     : "\(workspace.findPosition) / \(workspace.findCount)\(workspace.findTruncated ? "+" : "")")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if workspace.findSkippedPart {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("部分内容无法读取")
                    .help("部分内容无法读取，搜索结果可能不完整。")
            }
            Button { workspace.find(-1) } label: { Image(systemName: "chevron.up") }
                .disabled(workspace.findText.isEmpty || workspace.findScanning).accessibilityLabel("上一个匹配")
            Button { workspace.find() } label: { Image(systemName: "chevron.down") }
                .disabled(workspace.findText.isEmpty || workspace.findScanning).accessibilityLabel("下一个匹配")
            Button { workspace.closeFind() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("关闭查找")
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 17)
        .frame(height: 39)
        .background(.bar)
    }

    private func focusFind() {
        DispatchQueue.main.async { findFocused = workspace.showFind }
    }

    @ViewBuilder private var compactNavigation: some View {
        if case .workbook(let book) = workspace.editor, !workspace.panels.toolbar {
            Picker("工作表", selection: Binding(get: { workspace.index }, set: workspace.selectSheet)) {
                ForEach(book.sheets.indices, id: \.self) { index in
                    Text(book.sheets[index].name).tag(index)
                }
            }
            .labelsHidden().pickerStyle(.menu).controlSize(.small)
            .frame(maxWidth: 130).accessibilityLabel("切换工作表")
            if workspace.showSheetLayout {
                Button("返回网格") { workspace.toggleSheetLayout() }.fixedSize()
            }
        }
    }

    private func panelButton(_ image: String, _ title: String, shortcut: String = "",
                             active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? accent : Color.primary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .help(shortcut.isEmpty ? title : "\(title)（\(shortcut)）")
    }

    private var layoutControls: some View {
        HStack(spacing: 4) {
            if case .presentation = workspace.editor, !workspace.slideOverview {
                panelButton("sidebar.left", workspace.panels.navigation ? "隐藏幻灯片列表" : "显示幻灯片列表",
                            active: workspace.panels.navigation, action: workspace.toggleSlideList)
            } else if case .word = workspace.editor, !workspace.panels.toolbar {
                panelButton("sidebar.left", workspace.panels.navigation ? "隐藏导航" : "显示导航",
                            active: workspace.panels.navigation, action: workspace.toggleWordNavigation)
            }
            if workspace.canToggleInspector {
                panelButton("sidebar.right", workspace.inspectorVisible ? "隐藏右侧栏" : "显示右侧栏",
                            shortcut: "⌥⌘S", active: workspace.inspectorVisible, action: workspace.toggleInspector)
            }
            panelButton(workspace.panels.toolbar ? "chevron.up" : "chevron.down",
                        workspace.panels.toolbar ? "隐藏工具栏" : "显示工具栏",
                        shortcut: "⌥⌘T", action: workspace.toggleToolbar)
            Button(action: workspace.toggleFocus) {
                Label(workspace.isFocused ? "退出专注" : "专注",
                      systemImage: workspace.isFocused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(accent)
                    .padding(.horizontal, 7).frame(height: 22)
                    .background(accent.opacity(workspace.isFocused ? 0.15 : 0.08), in: RoundedRectangle(cornerRadius: 5))
            }
            .accessibilityLabel(workspace.isFocused ? "退出专注查看" : "专注查看")
            .help(workspace.isFocused ? "恢复之前的布局（⇧⌘F）" : "收起工具栏和侧栏（⇧⌘F）")
        }.fixedSize()
    }

    private var statusBar: some View {
        HStack(spacing: workspace.narrowWindow ? 5 : 8) {
            versionBadge
                .help([workspace.message, workspace.calculationMessage].filter { !$0.isEmpty }.joined(separator: " · "))
            Divider().frame(height: 13)
            if workspace.trackingWord && !workspace.panels.toolbar {
                Label("记录修订中", systemImage: "pencil").foregroundStyle(accent).fixedSize()
            } else if let painter = workspace.formatPainter, !workspace.narrowWindow {
                Text("\(painter.pattern.label) · 点击或拖选目标，Esc 退出")
                    .foregroundStyle(accent).lineLimit(1).truncationMode(.middle)
            } else if !workspace.narrowWindow && !workspace.message.isEmpty {
                Text(workspace.message).foregroundStyle(workspace.isDirty ? .secondary : .primary)
                    .lineLimit(1).help(workspace.message)
            } else if !workspace.narrowWindow {
                Label("本地文件", systemImage: "internaldrive").foregroundStyle(.secondary)
            }
            if workspace.showingGrid {
                Button { workspace.refreshFormulas() } label: {
                    if workspace.narrowWindow { Image(systemName: "arrow.clockwise").accessibilityLabel("重算公式") }
                    else { Label("重算公式", systemImage: "arrow.clockwise") }
                }
                .disabled(!workspace.canRefreshFormulas)
                .help("离线重算整个工作簿，按 ⌘S 保存更新的结果")
            }
            if workspace.showingGrid && !workspace.formulaIssues.isEmpty {
                Button { workspace.showingIssues = true } label: {
                    Label("\(workspace.formulaIssues.count) 处待核查", systemImage: "exclamationmark.triangle")
                }
                .layoutPriority(1)
                .popover(isPresented: $workspace.showingIssues) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("公式检查").font(.headline)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(workspace.formulaIssues) { issue in
                                    Button {
                                        workspace.showingIssues = false
                                        workspace.selectFormulaIssue(issue)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(issue.id).fontWeight(.semibold).foregroundStyle(Color.accentColor)
                                            Text(issue.detail).fixedSize(horizontal: false, vertical: true)
                                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Divider()
                                }
                            }
                        }
                    }.padding().frame(width: 360, height: 310).font(.body).lineLimit(nil)
                }
            }
            if !workspace.narrowWindow && !workspace.calculationMessage.isEmpty {
                Divider().frame(height: 13)
                Text(workspace.calculationMessage)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(workspace.calculationMessage)
            }
            Spacer()
            compactNavigation
            if let canvas = workspace.wordCanvas {
                Button { canvas.go(workspace.pdfPage-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(workspace.pdfPage <= 1).accessibilityLabel("上一页")
                Text("\(workspace.pdfPage) / \(workspace.wordPageCount)").monospacedDigit()
                Button { canvas.go(workspace.pdfPage+1) } label: { Image(systemName: "chevron.right") }
                    .disabled(workspace.pdfPage >= workspace.wordPageCount).accessibilityLabel("下一页")
            } else if let document = workspace.readablePDF {
                Button { workspace.pdfView?.goToPreviousPage(nil) } label: { Image(systemName: "chevron.left") }
                    .disabled(workspace.pdfPage <= 1).accessibilityLabel("上一页")
                Text("\(workspace.pdfPage) / \(document.pageCount)")
                    .monospacedDigit().foregroundStyle(.secondary)
                Button { workspace.pdfView?.goToNextPage(nil) } label: { Image(systemName: "chevron.right") }
                    .disabled(workspace.pdfPage >= document.pageCount).accessibilityLabel("下一页")
            }
            if workspace.canZoom {
                Divider().frame(height: 13)
                Button { workspace.changeZoom(-1) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("缩小").help("缩小（⌘−）")
                if !workspace.narrowWindow {
                    Slider(value: Binding(
                        get: { Double(workspace.displayedZoom) },
                        set: { workspace.setZoom(Int($0.rounded())) }
                    ), in: workspace.zoomRange, step: 1)
                        .controlSize(.small)
                        .frame(width: 78)
                        .accessibilityLabel("缩放滑块")
                }
                Menu {
                    ForEach([50, 75, 100, 125, 150, 200, 300], id: \.self) { value in
                        Button("\(value)%") { workspace.setZoom(value) }
                    }
                } label: {
                    Text("\(workspace.displayedZoom)%").monospacedDigit().frame(minWidth: 34)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("缩放比例 \(workspace.displayedZoom)%")
                .help("选择缩放比例（⌘0 回到 100%）")
                Button { workspace.changeZoom(1) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("放大").help("放大（⌘+）")
                if !workspace.narrowWindow, workspace.canvasDocument != nil || workspace.slideCanvas != nil || workspace.wordCanvas != nil {
                    Divider().frame(height: 13)
                    Button("适合整页") { workspace.fitZoom(.page) }
                    Button("适合页宽") { workspace.fitZoom(.width) }
                }
            } else if workspace.isDirty {
                Text("⌘S 保存到原文件").foregroundStyle(.secondary)
            }
            Divider().frame(height: 13)
            layoutControls
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .padding(.horizontal, 17)
        .frame(height: 30)
        .background(.bar)
    }
}

private struct WorkbookView: View {
    @ObservedObject var workspace: Workspace
    let workbook: Workbook


    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if workspace.panels.toolbar {
                    HStack(spacing: 8) {
                        Picker("工作表", selection: Binding(get: { workspace.index }, set: workspace.selectSheet)) {
                            ForEach(workbook.sheets.indices, id: \.self) { index in
                                Text(workbook.sheets[index].name).tag(index)
                            }
                        }
                        .frame(maxWidth: 180)
                        Button { workspace.toggleSheetLayout() } label: {
                            Label(workspace.showSheetLayout ? "返回网格" : "版式预览",
                                  systemImage: workspace.showSheetLayout ? "tablecells" : "doc.richtext")
                        }
                        Button { workspace.openSheetFilter() } label: {
                            Label("筛选…", systemImage: workspace.sheet?.hasValueFilters == true
                                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        }
                        .disabled(workspace.showSheetLayout)
                        .popover(isPresented: $workspace.showSheetFilter, arrowEdge: .bottom) {
                            if let options = workspace.filterOptions { WorksheetFilterView(workspace: workspace, options: options) }
                        }
                        if !workspace.showSheetLayout {
                            Menu("排序与行列") {
                                Button("按 " + CellAddress.letters(workspace.address.column) + " 列排序…") { workspace.showSort = true }
                                Divider()
                                Button("在上方插入行") { workspace.changeSheet(.rows(workspace.address.row, 1)) }
                                Button("在下方插入行") { workspace.changeSheet(.rows(workspace.address.row + 1, 1)) }
                                Button("在左侧插入列") { workspace.changeSheet(.columns(workspace.address.column, 1)) }
                                Button("在右侧插入列") { workspace.changeSheet(.columns(workspace.address.column + 1, 1)) }
                                Divider()
                                Button("删除第 \(workspace.address.row) 行") { workspace.changeSheet(.rows(workspace.address.row, -1)) }
                                Button("删除 \(CellAddress.letters(workspace.address.column)) 列") { workspace.changeSheet(.columns(workspace.address.column, -1)) }
                            }
                            .fixedSize()
                            .disabled(workspace.sheet?.canResize != true)
                            .sheet(isPresented: $workspace.showSort) { SortSheet(workspace: workspace) }
                        }
                        if !workspace.showSheetLayout, workspace.sheet?.hasValueFilters == true {
                            Button("清除筛选") { workspace.clearSheetFilter() }
                        }
                        Spacer()
                        if !workspace.showSheetLayout {
                            TextField("例如 B12", text: $workspace.location)
                                .onSubmit(jump)
                                .frame(width: 70)
                                .accessibilityLabel("单元格地址")
                            Button("跳转", action: jump)
                        }
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 43)
                        .modifier(AdaptiveToolbar(narrow: workspace.narrowWindow))
                    Divider()
                }
                if workspace.showSheetLayout {
                    if let document = workspace.preview {
                        PDFCanvas(document: document, accessibilityName: "工作表版式", workspace: workspace)
                    } else {
                        OfficePreview(workspace: workspace)
                    }
                } else {
                    SheetGrid(workspace: workspace)
                    if workspace.panels.toolbar, workspace.sheet?.canResize == true {
                        Text("选中后输入覆盖 · 双击修改 · Esc 取消 · 拖右下角填充 · ⌥ 拖动重复原值")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 13).padding(.vertical, 5)
                    }
                }
            }
            if workspace.inspectorVisible {
                Divider()
                WorkbookSidebar(workspace: workspace)
            }
        }
    }

    private func jump() {
        if !workspace.location.isEmpty { workspace.jump(workspace.location) }
    }
}

private struct WorkbookSidebar: View {
    @ObservedObject var workspace: Workspace

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if workspace.showFind {
                    WorkbookSearchResults(workspace: workspace)
                        .frame(height: workspace.showSheetLayout || !workspace.panels.inspector ? geometry.size.height : geometry.size.height * 0.44)
                }
                if !workspace.showSheetLayout, workspace.panels.inspector {
                    if workspace.showFind { Divider() }
                    if workspace.selection.multiple {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(workspace.selection.label).font(.system(size: 19, weight: .semibold))
                            Text("仅复制或清空可见单元格，保留原格式。")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Button { workspace.copyCells() } label: { Label("复制选区  ⌘C", systemImage: "doc.on.doc") }
                            Button { workspace.pasteCells() } label: { Label("粘贴到选区  ⌘V", systemImage: "clipboard") }
                                .disabled(workspace.sheet?.hasActiveFilter == true)
                            Button { workspace.clearCells() } label: { Label("清空内容  ⌫", systemImage: "delete.left") }
                                .disabled(workspace.sheet?.canResize != true)
                            Text("单个值可填满选区。粘贴整块表格时，也可先单击起始格。")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        CellInspector(workspace: workspace)
                    }
                }
            }
        }
        .frame(width: 251)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

private struct WorkbookSearchResults: View {
    @ObservedObject var workspace: Workspace

    var body: some View {
        let hits = workspace.workbookFindHits
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("搜索结果").font(.headline)
                Spacer()
                if workspace.hasSearched, !workspace.findScanning {
                    Text("\(hits.count) 项").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            if workspace.findScanning {
                ProgressView("正在搜索工作簿…").controlSize(.small).padding(.horizontal, 16)
            } else if hits.isEmpty {
                Text(workspace.hasSearched ? "没有匹配的单元格" : "输入关键词后按回车")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(hits.indices, id: \.self) { offset in
                                resultRow(hits[offset], at: offset).id(offset)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .accessibilityLabel("Excel 搜索结果")
                    .onAppear { scrollToMatch(using: scroll) }
                    .onChange(of: workspace.findPosition) { _ in scrollToMatch(using: scroll) }
                }
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func resultRow(_ hit: DocumentSearchHit, at offset: Int) -> some View {
        let isCurrent = workspace.findPosition == offset + 1
        return Button { workspace.selectWorkbookMatch(at: offset) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(hit.description).font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                Text(hit.excerpt).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isCurrent ? accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(hit.description)，\(hit.excerpt)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .help("\(hit.description)\n\(hit.excerpt)")
    }

    private func scrollToMatch(using scroll: ScrollViewProxy) {
        if workspace.findPosition > 0 { scroll.scrollTo(workspace.findPosition - 1) }
    }
}

private struct SortSheet: View {
    @ObservedObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    private final class Options: ObservableObject {
        @Published var first = ""
        @Published var last = ""
        @Published var header = true
        @Published var ascending = true
    }
    @StateObject private var options = Options()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("按 \(CellAddress.letters(workspace.address.column)) 列排序").font(.headline)
            Text("所选行的所有列一起移动，空白排在最后。").foregroundStyle(.secondary)
            HStack {
                Text("从第")
                TextField("起始行", text: $options.first).frame(width: 80)
                Text("行到第")
                TextField("结束行", text: $options.last).frame(width: 80)
                Text("行")
            }
            Toggle("首行是表头，保持不动", isOn: $options.header)
            Picker("顺序", selection: $options.ascending) {
                Text("升序").tag(true)
                Text("降序").tag(false)
            }.pickerStyle(.segmented)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("排序") {
                    guard let a = Int(options.first), let b = Int(options.last), (1...CellAddress.maxRow).contains(a) else { return }
                    dismiss()
                    workspace.changeSheet(.sort(first: a + (options.header ? 1 : 0), last: b, column: workspace.address.column, ascending: options.ascending))
                }.keyboardShortcut(.defaultAction)
                 .disabled(!(1...CellAddress.maxRow).contains(Int(options.first) ?? 0) || !(1...CellAddress.maxRow).contains(Int(options.last) ?? 0))
            }
        }
        .padding(24)
        .onAppear {
            let filter = workspace.sheet?.savedFilterRange
            options.first = String(filter?.first.row ?? 1)
            options.last = String(filter?.last.row ?? workspace.sheet?.lastRow ?? 1)
        }
    }
}

private struct CellInspector: View {
    @ObservedObject var workspace: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("单元格 \(workspace.address.label)").font(.system(size: 19, weight: .semibold))
            if let issue = workspace.selectedFormulaIssue {
                Label(issue.detail, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Button { workspace.pasteCells() } label: { Label("批量粘贴到这里", systemImage: "clipboard") }
                .disabled(workspace.sheet?.hasActiveFilter == true)
                .help("把当前单元格作为左上角。也可在网格里按 ⌘V。")
            if workspace.canEdit {
                Picker("类型", selection: $workspace.draftKind) {
                    ForEach(CellKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Text("完整内容").font(.callout.weight(.semibold))
                Spacer()
                Button { workspace.copyCellContent() } label: { Label("复制", systemImage: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .disabled(workspace.cellContentToCopy.isEmpty)
                    .accessibilityLabel("复制单元格内容")
            }

            Group {
                if workspace.canEdit {
                    TextEditor(text: Binding(get: { workspace.draftText }, set: { text in
                        if text.hasPrefix("=") && !workspace.draftText.hasPrefix("=") { workspace.draftKind = .formula }
                        workspace.draftText = text
                    }))
                        .id(workspace.draftID)
                        .disableAutocorrection(true)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(5)
                        .accessibilityLabel("单元格完整内容")
                } else {
                    ScrollView {
                        readOnlyContent
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(9)
                    }
                    .accessibilityLabel("单元格完整内容")
                }
            }
            .id("\(workspace.index)-\(workspace.address.label)")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.65)))

            if workspace.canEdit {
                if workspace.draftKind == .formula {
                    Text(workspace.hasDraft || workspace.cellValue.formula == nil
                         ? "以 = 开头，例如 =SUM(B2:B10)。清空并应用可移除公式。"
                         : "结果  " + workspace.selectedGridText)
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(4)
                }
                if workspace.draftKind == .number, !workspace.hasDraft, workspace.selectedGridText != workspace.draftText {
                    Text("表格显示 \(workspace.selectedGridText)").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("应用修改", action: workspace.applyDraft)
                        .buttonStyle(.borderedProminent)
                        .disabled(!workspace.hasDraft)
                    if workspace.hasDraft { Button("取消") { workspace.undo() } }
                }
            } else if let restriction = workspace.cellValue.restriction {
                Text(restriction).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var readOnlyContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let formula = workspace.cellValue.formula, !formula.isEmpty {
                Text("=" + formula)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Divider()
                Text("计算结果").font(.caption).foregroundStyle(.secondary)
            }
            Text(workspace.selectedGridText.isEmpty ? "空白" : workspace.selectedGridText)
                .textSelection(.enabled)
        }
    }
}

private struct WorksheetFilterView: View {
    @ObservedObject var workspace: Workspace
    let options: Worksheet.FilterOptions

    var body: some View {
        let values = options.values.filter {
            workspace.filterQuery.isEmpty || ($0.isEmpty ? "空白" : $0).localizedCaseInsensitiveContains(workspace.filterQuery)
        }
        VStack(alignment: .leading, spacing: 10) {
            Text("筛选 \(CellAddress.letters(options.column)) 列").font(.headline)
            Text("范围 \(options.range.label)").font(.caption).foregroundStyle(.secondary)
            TextField("查找筛选值", text: $workspace.filterQuery)
            HStack {
                Button("全选当前值") { workspace.filterSelection.formUnion(values) }
                Button("取消选中当前值") { workspace.filterSelection.subtract(values) }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(values, id: \.self) { value in
                        Toggle(value.isEmpty ? "（空白）" : value, isOn: Binding(
                            get: { workspace.filterSelection.contains(value) },
                            set: { selected in
                                if selected { workspace.filterSelection.insert(value) }
                                else { workspace.filterSelection.remove(value) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(245, CGFloat(max(2, values.count)) * 25))
            HStack {
                Text("已选 \(workspace.filterSelection.count) 项").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("应用筛选") { workspace.applySheetFilter() }
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace.filterSelection.isEmpty)
            }
        }
        .padding(15)
        .frame(width: 305)
    }
}

private struct PresentationView: View {
    @ObservedObject var workspace: Workspace
    let presentation: Presentation

    var body: some View {
        VStack(spacing: 0) {
            pages
            Divider()
            HStack(spacing: 12) {
                if workspace.slideOverview {
                    Text("第 \(workspace.overviewIndex + 1) / \(presentation.paths.count) 张")
                        .monospacedDigit().fontWeight(.medium)
                    Text("方向键选择 · 回车打开 · Esc 返回").foregroundStyle(.secondary)
                } else {
                    turn(-1)
                    Text("\(workspace.index + 1) / \(presentation.paths.count)")
                        .monospacedDigit().fontWeight(.medium).frame(minWidth: 62)
                    turn(1)
                    Divider().frame(height: 20)
                }
                Button(action: workspace.toggleSlideOverview) {
                    Label(workspace.slideOverview ? "返回单页" : "全部缩略图",
                          systemImage: workspace.slideOverview ? "rectangle" : "square.grid.2x2")
                        .frame(minWidth: 112, minHeight: 34)
                        .foregroundStyle(accent)
                        .background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .disabled(!workspace.canShowSlides)
                .help(workspace.slideOverview ? "返回当前幻灯片（Esc）" : "查看全部幻灯片（⌘2）")
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(.bar)
        }
    }

    private func turn(_ step: Int) -> some View {
        Button { workspace.selectSlide(workspace.index + step) } label: {
            HStack(spacing: 7) {
                if step < 0 { Image(systemName: "chevron.left") }
                Text(step < 0 ? "上一张" : "下一张")
                if step > 0 { Image(systemName: "chevron.right") }
            }
            .frame(width: 100, height: 34)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .disabled(!presentation.paths.indices.contains(workspace.index + step))
        .accessibilityLabel(step < 0 ? "上一张幻灯片" : "下一张幻灯片")
        .help(step < 0 ? "上一张（← 或 ↑）" : "下一张（→ 或 ↓）")
    }

    // Signed files and decks that cannot use the live editor have a PDF preview.
    private func previewGrid(_ pdf: PDFDocument) -> some View {
        GeometryReader { area in
            let columns = max(1, Int((area.size.width - 24) / 240))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: columns), spacing: 18) {
                        ForEach(presentation.paths.indices, id: \.self) { i in
                            Button { workspace.selectSlide(i) } label: {
                                VStack {
                                    if let page = pdf.page(at: workspace.previewPage(for: i)) {
                                        Image(nsImage: page.thumbnail(of: NSSize(width: 520, height: 380), for: .mediaBox))
                                            .resizable().scaledToFit()
                                            .overlay(RoundedRectangle(cornerRadius: 4)
                                                .stroke(workspace.overviewIndex == i ? accent : .clear, lineWidth: 3))
                                    }
                                    Text(String(i + 1)).monospacedDigit()
                                }
                            }
                            .buttonStyle(.plain).id(i)
                        }
                    }.padding(24)
                }
                .onAppear { workspace.overviewColumns = columns; proxy.scrollTo(workspace.overviewIndex) }
                .onChange(of: columns) { workspace.overviewColumns = $0 }
                .onChange(of: workspace.overviewIndex) { proxy.scrollTo($0) }
            }
        }
    }

    private var pages: some View {
        HStack(spacing: 0) {
            if workspace.panels.navigation && !workspace.slideOverview {
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 5) {
                                ForEach(presentation.paths.indices, id: \.self) { index in
                                    Button { workspace.selectSlide(index) } label: {
                                        Text(String(index + 1))
                                            .font(.system(size: 14, weight: workspace.index == index ? .semibold : .regular, design: .monospaced))
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .background(workspace.index == index ? accent.opacity(0.16) : Color.clear,
                                                        in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).id(index)
                                    .accessibilityLabel("第 \(index + 1) 张幻灯片")
                                }
                            }.padding(8)
                        }
                        .onAppear { proxy.scrollTo(workspace.index) }
                        .onChange(of: workspace.index) { proxy.scrollTo($0) }
                    }
                    Divider()
                    HStack(spacing: 6) {
                        Button { workspace.moveSlide(-1) } label: { Image(systemName: "arrow.up").frame(width: 28, height: 28) }
                            .disabled(workspace.index == 0 || presentation.package.signed)
                            .accessibilityLabel("上移当前幻灯片").help("上移当前幻灯片")
                        Button { workspace.moveSlide(1) } label: { Image(systemName: "arrow.down").frame(width: 28, height: 28) }
                            .disabled(workspace.index + 1 >= presentation.paths.count || presentation.package.signed)
                            .accessibilityLabel("下移当前幻灯片").help("下移当前幻灯片")
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 9)
                }
                .frame(width: 76)
                .background(Color(nsColor: .controlBackgroundColor))
                Divider()
            }
            if let canvas = workspace.slideCanvas {
                VStack(spacing: 0) {
                    SlidePaper(canvas: canvas).id(ObjectIdentifier(canvas))
                        .allowsHitTesting(!workspace.hasDraft && !workspace.previewBusy)
                        .overlay {
                            if workspace.showSlideProgress && workspace.previewBusy {
                                ProgressView("正在排版…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                            }
                        }
                        .task(id: workspace.previewBusy) {
                            workspace.showSlideProgress = false
                            guard workspace.previewBusy else { return }
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            if !Task.isCancelled { workspace.showSlideProgress = true }
                        }
                    if workspace.hasDraft && !workspace.inspectorVisible {
                        Button("显示右侧栏以处理待应用的修改", action: workspace.toggleInspector)
                            .padding(.vertical, 5)
                    } else if workspace.hasDraft {
                        Text("请先应用或取消右侧修改")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    }
                }
            } else if workspace.slideOverview, let pdf = workspace.preview {
                previewGrid(pdf)
            } else {
                OfficePreview(workspace: workspace, slideIndex: workspace.slidePreviewIndex)
            }
            if workspace.inspectorVisible {
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("幻灯片 \(workspace.index + 1)").font(.system(size: 19, weight: .semibold))
                    if let slide = workspace.slide, !slide.pictures.isEmpty {
                        Menu {
                            ForEach(slide.pictures.indices, id: \.self) { position in
                                Button("\(position + 1). \(slide.pictures[position].name)") { workspace.replaceSlideImage(position) }
                            }
                        } label: { Label("换图…", systemImage: "photo") }
                        .disabled(presentation.package.signed)
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 7) {
                                ForEach(slide.pictures.indices, id: \.self) { position in
                                    Button { workspace.replaceSlideImage(position) } label: {
                                        VStack(spacing: 4) {
                                            if let image = workspace.slideImages[position] {
                                                Image(nsImage: image).resizable().scaledToFit().frame(width: 60, height: 42)
                                            } else {
                                                Image(systemName: "photo").frame(width: 60, height: 42)
                                            }
                                            Text(String(position + 1)).font(.caption2)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(presentation.package.signed)
                                    .accessibilityLabel("更换图片 \(position + 1) \(slide.pictures[position].name)")
                                }
                            }
                        }
                        .frame(height: 67)
                    }
                    if let slide = workspace.slide, !slide.runs.isEmpty {
                        Text("文字片段").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ScrollViewReader { scroller in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(slide.runs.indices, id: \.self) { index in
                                        let run = slide.runs[index]
                                        Button { workspace.selectRun(index) } label: {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text("文本框 \(run.box) · 第 \(run.paragraph) 段")
                                                    .font(.caption2).foregroundStyle(.secondary)
                                                Text(workspace.selectedRun == index ? workspace.draftText : run.text)
                                                    .font(.callout).lineLimit(2)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(7)
                                            .background(workspace.selectedRun == index ? accent.opacity(0.14) : .clear,
                                                        in: RoundedRectangle(cornerRadius: 6))
                                        }
                                        .id(index)
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("文字片段 \(index + 1) \(run.text)")
                                    }
                                }
                            }
                            .onChange(of: workspace.selectedRun) { run in
                                if let run { scroller.scrollTo(run) }
                            }
                        }
                        if workspace.canEdit {
                            Divider()
                            TextField("替换文字", text: $workspace.draftText)
                                .accessibilityLabel("替换文字")
                                .onSubmit(workspace.applyDraft)
                            HStack {
                                Button("应用修改", action: workspace.applyDraft).buttonStyle(.borderedProminent)
                                    .disabled(!workspace.hasDraft)
                                if workspace.hasDraft { Button("取消") { workspace.undo() } }
                            }
                            Text("⌘S 保存到原文件").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("此文件带有数字签名。").font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("此页没有可以直接修改的文本框。").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .padding(16)
                .frame(width: 275, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
    }
}

private struct OfficePreview: View {
    @ObservedObject var workspace: Workspace
    var slideIndex: Int?

    var body: some View {
        if let preview = workspace.preview {
            PDFCanvas(document: preview, slideIndex: slideIndex, workspace: workspace)
        } else {
            VStack(spacing: 8) {
                if workspace.previewMessage.hasPrefix("正在") { ProgressView().controlSize(.small) }
                Text(workspace.previewMessage).foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct WordNavigation: View {
    @ObservedObject var workspace: Workspace
    let view: PDFView

    var body: some View {
        let headings = workspace.headings(in: workspace.preview)
        VStack(spacing: 0) {
            if !headings.isEmpty {
                Picker("导航方式", selection: $workspace.showHeadings) {
                    Text("页面").tag(false)
                    Text("目录").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
            }
            if workspace.showHeadings, !headings.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(headings) { heading in
                            Button { view.go(to: heading.destination) } label: {
                                Text(heading.title)
                                    .font(.callout).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.leading, CGFloat(min(heading.level, 4)) * 10 + 9)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                PageThumbnails(view: view)
            }
        }
        .frame(width: 162)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

private struct PaperNavigation: View {
    @ObservedObject var workspace: Workspace
    let canvas: WordCanvas

    var body: some View {
        VStack {
            if !canvas.headings.isEmpty {
                Picker("导航方式", selection: $workspace.showHeadings) {
                    Text("页面").tag(false)
                    Text("目录").tag(true)
                }.pickerStyle(.segmented).labelsHidden().padding(8)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    if workspace.showHeadings && !canvas.headings.isEmpty {
                        ForEach(canvas.headings) { item in
                            Button { canvas.go(item.page) } label: {
                                Text(item.title).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.leading, CGFloat(min(item.level, 4))*10+9)
                            }
                        }
                    } else {
                        ForEach(0..<workspace.wordPageCount, id: \.self) { i in
                            Button { canvas.go(i+1) } label: {
                                VStack {
                                    if let pdf = workspace.preview, i < pdf.pageCount, let page = pdf.page(at: i) {
                                        Image(nsImage: page.thumbnail(of: NSSize(width: 124, height: 156), for: .mediaBox))
                                            .resizable().scaledToFit().frame(width: 124, height: 156)
                                    }
                                    Text("第 \(i+1) 页").foregroundStyle(i+1 == workspace.pdfPage ? accent : .secondary)
                                }
                            }
                        }
                    }
                }.buttonStyle(.plain).padding(8)
            }
        }.frame(width: 162).background(Color(nsColor: .controlBackgroundColor))
    }
}

private struct ReviewSidebar: View {
    @ObservedObject var workspace: Workspace

    private var authors: [String] {
        Set(workspace.reviewItems.map(\.author)).sorted()
    }
    private var visible: [ReviewItem] {
        workspace.reviewItems.filter { workspace.reviewFilter.isEmpty || $0.author == workspace.reviewFilter }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("文档审阅").font(.title3.bold())
                Text("\(visible.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("对比文档…") { workspace.compareWord() }
                    .help("选择修改后的 DOCX，另存一份红线对比文档")
                Button { workspace.toggleWordReview() } label: { Image(systemName:"xmark") }
                    .buttonStyle(.plain).accessibilityLabel("关闭审阅面板")
            }
            HStack {
                Button { workspace.askReviewer() } label: {
                    Label("署名 · " + workspace.reviewAuthor,systemImage:"person.crop.circle").lineLimit(1)
                }.buttonStyle(.borderless).help("修改自己的审阅署名")
                Spacer()
                Picker("筛选审阅人",selection:$workspace.reviewFilter) {
                    Text("全部审阅人").tag("")
                    ForEach(authors,id:\.self) { Text($0).tag($0) }
                }.labelsHidden().frame(maxWidth:146)
            }
            if workspace.reviewView == .original {
                Text("这里显示修订前的内容。切回「正文」可编辑。").font(.caption).foregroundStyle(.secondary)
            } else if !workspace.trackingWord {
                Text("直接编辑正文，不记录新修订。").font(.caption).foregroundStyle(.secondary)
            }
            if workspace.hasComplexChanges {
                Text("存在复杂修订。部分版式或移动记录仅供参考，请用 Word 核对。")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            if visible.isEmpty {
                VStack(spacing:12) {
                    Image(systemName:"text.badge.checkmark").font(.system(size:28)).foregroundStyle(accent)
                    Text("暂无修订或批注").font(.headline)
                    Text("开启「记录修订」后，正文增删会留下记录。选中同一段内的文字可添加批注。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                }.padding(12).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:12) {
                        ForEach(visible) { item in
                            ReviewRow(workspace:workspace,item:item)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(14).frame(width:298)
        .background(Color(nsColor:.controlBackgroundColor))
    }
}

private struct ReviewRow: View {
    @ObservedObject var workspace: Workspace
    let item: ReviewItem

    private var timestamp: String {
        if let value = ISO8601DateFormatter().date(from:item.date) {
            return value.formatted(.dateTime.year().month().day().hour().minute())
        }
        return item.date
    }

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            Button {
                if let i = item.paragraph { workspace.wordCanvas?.reveal(i) }
            } label: {
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text(item.kind).fontWeight(.semibold).foregroundStyle(accent)
                        Text(item.author).lineLimit(1)
                        Spacer()
                        if let i = item.paragraph {
                            Text("第 \(i+1) 段").font(.caption).foregroundStyle(.secondary)
                            Image(systemName:"arrow.up.forward").font(.caption2)
                        }
                    }
                    if !timestamp.isEmpty { Text(timestamp).font(.caption).foregroundStyle(.secondary) }
                    if !item.deleted.isEmpty {
                        Text(item.deleted).strikethrough().foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)
                    }
                    if !item.inserted.isEmpty {
                        Text(item.inserted).underline().foregroundStyle(.blue).fixedSize(horizontal:false,vertical:true)
                    }
                    if let parent = item.parentID,
                       let original = workspace.reviewItems.first(where: { $0.commentID == parent }) {
                        Text("回复 \(original.author) · \(original.note)").lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    }
                    if !item.note.isEmpty { Text(item.note).fixedSize(horizontal:false,vertical:true) }
                    if !item.limitation.isEmpty {
                        Text(item.limitation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("定位到正文段落")
            HStack {
                if item.canDecide {
                    Button { workspace.decideReview(item,accept:true) } label: { Label("接受",systemImage:"checkmark") }
                        .buttonStyle(.borderedProminent)
                    Button { workspace.decideReview(item,accept:false) } label: { Label("拒绝",systemImage:"xmark") }
                } else if item.commentID != nil {
                    Button { workspace.askReviewNote(item) } label: { Label("回复",systemImage:"arrowshape.turn.up.left") }
                }
            }.controlSize(.small)
        }.padding(.leading,item.parentID == nil ? 0 : 14)
    }
}
