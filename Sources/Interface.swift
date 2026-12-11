import SwiftUI
import PDFKit
import UniformTypeIdentifiers

private let accent = Color(red: 0.08, green: 0.43, blue: 0.37)

struct WorkspaceView: View {
    @ObservedObject var workspace: Workspace
    @FocusState private var findFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let editor = workspace.editor {
                documentToolbar(for: editor)
                Divider()
                if workspace.canReplaceWord {
                    wordFormatting
                    Divider()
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
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .frame(minWidth: 800, minHeight: 500)
        .onDrop(of: [.fileURL], isTargeted: nil) { items in
            guard let item = items.first else { return false }
            _ = item.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { workspace.open(url) } }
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
                Text("本地文档").font(.system(size: 39, weight: .semibold))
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
            Button { workspace.save() } label: { Label("保存", systemImage: "square.and.arrow.down") }
                .disabled(!workspace.isDirty)
                .help("保存回原文件（⌘S）")
            Spacer()
            switch editor {
            case .word:
                Button { workspace.showNavigation.toggle() } label: { Label("导航", systemImage: "sidebar.left") }
                    .disabled(workspace.preview == nil)
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                    .disabled(workspace.preview == nil)
                if workspace.canReplaceWord {
                    Button { workspace.replaceWordText() } label: { Label("替换文字…", systemImage: "text.cursor") }
                }
                Button { workspace.exportWordPDF() } label: { Label("导出 PDF…", systemImage: "square.and.arrow.up") }
                    .disabled(!workspace.canExportWordPDF)
                libreOfficeButton
            case .pdf(let pdf):
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                Button { workspace.highlight() } label: { Label("高亮", systemImage: "highlighter") }
                    .disabled(!pdf.canComment || !workspace.hasPDFSelection)
                    .help("先选择 PDF 上的文字")
                Button { workspace.note() } label: { Label("批注", systemImage: "note.text") }
                    .disabled(!pdf.canComment)
                Button { workspace.showPDFNotes.toggle() } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .accessibilityLabel("批注列表").help("批注列表")
                Button { workspace.mergePDF() } label: { Label("合并 PDF…", systemImage: "doc.on.doc") }
                    .disabled(!pdf.canAssemble)
            default:
                Button { workspace.openFind() } label: { Label("查找", systemImage: "magnifyingglass") }
                libreOfficeButton
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 17)
        .padding(.vertical, 11)
        .background(.bar)
    }

    private var wordFormatting: some View {
        HStack(spacing: 9) {
            Group {
                Button { workspace.editWordSelection() } label: { Label("修改选中文字…", systemImage: "pencil") }
                Button { workspace.editWordSelection(.bold) } label: { Image(systemName: "bold") }
                    .accessibilityLabel("粗体").help("切换粗体")
                Button { workspace.editWordSelection(.italic) } label: { Image(systemName: "italic") }
                    .accessibilityLabel("斜体").help("切换斜体")
                Button { workspace.editWordSelection(.underline) } label: { Image(systemName: "underline") }
                    .accessibilityLabel("下划线").help("切换下划线")
                Button("字号…") { workspace.editWordSelection(askForSize: true) }
            }
            .disabled(!workspace.canModifyWordSelection)
            if workspace.previewBusy {
                ProgressView().controlSize(.small)
                Text("正在更新版面…").font(.caption).foregroundStyle(.secondary)
            } else if !workspace.hasPDFSelection {
                Text("在页面上选中文字后可编辑或设置格式。").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 17)
        .frame(height: 39)
        .background(.bar)
    }

    private var libreOfficeButton: some View {
        Button { workspace.openInLibreOffice() } label: {
            Label("在 LibreOffice 中打开", systemImage: "arrow.up.right.square")
        }
    }

    @ViewBuilder private func editorBody(for editor: Workspace.Editor) -> some View {
        switch editor {
        case .workbook(let workbook):
            WorkbookView(workspace: workspace, workbook: workbook)
        case .presentation(let presentation):
            PresentationView(workspace: workspace, presentation: presentation)
        case .word:
            HStack(spacing: 0) {
                if workspace.showNavigation, let view = workspace.pdfView {
                    WordNavigation(workspace: workspace, view: view)
                    Divider()
                }
                OfficePreview(workspace: workspace)
            }
            .id(workspace.url)
        case .pdf(let pdf):
            HStack(spacing: 0) {
                PDFCanvas(document: pdf.document, workspace: workspace).id(pdf.url)
                if workspace.showPDFNotes {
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

    private var statusBar: some View {
        HStack(spacing: 8) {
            if !workspace.message.isEmpty {
                Text(workspace.message).foregroundStyle(workspace.isDirty ? .secondary : .primary)
            } else {
                Label("本地文件", systemImage: "internaldrive").foregroundStyle(.secondary)
            }
            Spacer()
            if let document = workspace.readablePDF {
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
                Slider(value: Binding(
                    get: { Double(workspace.displayedZoom) },
                    set: { workspace.setZoom(Int($0.rounded())) }
                ), in: workspace.zoomRange, step: 1)
                    .controlSize(.small)
                    .frame(width: 78)
                    .accessibilityLabel("缩放滑块")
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
                if workspace.canvasDocument != nil {
                    Divider().frame(height: 13)
                    Button("适合整页") { workspace.fitZoom(.page) }
                    Button("适合页宽") { workspace.fitZoom(.width) }
                }
            } else if workspace.isDirty {
                Text("⌘S 保存到原文件").foregroundStyle(.secondary)
            }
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
                HStack(spacing: 12) {
                    Picker("工作表", selection: Binding(get: { workspace.index }, set: workspace.selectSheet)) {
                        ForEach(workbook.sheets.indices, id: \.self) { index in
                            Text(workbook.sheets[index].name).tag(index)
                        }
                    }
                    .frame(maxWidth: 210)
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
                Divider()
                if workspace.showSheetLayout {
                    if let document = workspace.preview, let index = workspace.sheetLayoutIndex {
                        PDFCanvas(document: document, slideIndex: index,
                                  accessibilityName: "工作表版式", workspace: workspace)
                    } else if workspace.preview != nil {
                        Text("这份文档无法将版式与当前工作表对应。")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        OfficePreview(workspace: workspace)
                    }
                } else {
                    SheetGrid(workspace: workspace)
                    if workspace.sheet?.canResize == true {
                        Text("拖列标右缘调列宽，拖行号下缘调行高")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 13).padding(.vertical, 5)
                    }
                }
            }
            if workspace.showFind || !workspace.showSheetLayout {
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
                        .frame(height: workspace.showSheetLayout ? geometry.size.height : geometry.size.height * 0.44)
                }
                if !workspace.showSheetLayout {
                    if workspace.showFind { Divider() }
                    CellInspector(workspace: workspace)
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

private struct CellInspector: View {
    @ObservedObject var workspace: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("单元格 \(workspace.address.label)").font(.system(size: 19, weight: .semibold))
            Button { workspace.pasteCells() } label: { Label("批量粘贴到这里", systemImage: "clipboard") }
                .disabled(workspace.sheet?.hasActiveFilter == true)
                .help("把当前单元格作为左上角。也可在网格里按 ⌘V。")
            if workspace.canEdit {
                Picker("内容类型", selection: $workspace.draftKind) {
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
                    TextEditor(text: $workspace.draftText)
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
                if workspace.draftKind == .number, !workspace.hasDraft, workspace.selectedGridText != workspace.draftText {
                    Text("表格显示 \(workspace.selectedGridText)").font(.caption).foregroundStyle(.secondary)
                }
                Button("应用修改", action: workspace.applyDraft)
                    .buttonStyle(.borderedProminent)
                    .disabled(!workspace.hasDraft)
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
                Text("已保存的结果").font(.caption).foregroundStyle(.secondary)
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
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(presentation.paths.indices, id: \.self) { index in
                        Button { workspace.selectSlide(index) } label: {
                            Text(String(index + 1))
                                .font(.system(size: 12, weight: workspace.index == index ? .semibold : .regular, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .frame(height: 31)
                                .background(workspace.index == index ? accent.opacity(0.16) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("第 \(index + 1) 张幻灯片")
                    }
                }
                    .padding(9)
                }
                Divider()
                HStack(spacing: 6) {
                    Button { workspace.moveSlide(-1) } label: { Image(systemName: "arrow.up") }
                        .disabled(workspace.index == 0 || presentation.package.signed)
                        .accessibilityLabel("上移当前幻灯片").help("上移当前幻灯片")
                    Button { workspace.moveSlide(1) } label: { Image(systemName: "arrow.down") }
                        .disabled(workspace.index + 1 >= presentation.paths.count || presentation.package.signed)
                        .accessibilityLabel("下移当前幻灯片").help("下移当前幻灯片")
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 9)
            }
            .frame(width: 64)
            .background(Color(nsColor: .controlBackgroundColor))
            Divider()
            OfficePreview(workspace: workspace, slideIndex: workspace.slidePreviewIndex)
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
                        Button("应用修改", action: workspace.applyDraft).buttonStyle(.borderedProminent)
                            .disabled(!workspace.hasDraft)
                        Text("保存后刷新版面预览。").font(.caption).foregroundStyle(.secondary)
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
