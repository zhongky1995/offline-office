import AppKit
import SwiftUI

struct SheetFormatBar: View {
    @ObservedObject var workspace: Workspace
    private final class Panels: ObservableObject {
        @Published var fonts = false
        @Published var ink = false
        @Published var fill = false
        @Published var query = ""
        static let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }.sorted()
    }
    @StateObject private var panels = Panels()

    private var style: SheetCellStyle { workspace.sheet?.cellStyle(workspace.address) ?? SheetCellStyle() }

    var body: some View {
        let current = style
        let face = current.typeface
        HStack(spacing: 7) {
            Button {
                panels.query = ""
                panels.fonts = true
            } label: {
                HStack {
                    Text(face.family ?? "系统字体").lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.down").font(.caption2)
                }.frame(width: 110)
            }
            .help("字体").accessibilityLabel("字体")
            .popover(isPresented: $panels.fonts) { fontList }
            Menu {
                ForEach([8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 26, 28, 32, 36, 40, 48, 54, 60, 72], id: \.self) { size in
                    Button(String(size)) { workspace.formatCells(.size(size)) }
                }
            } label: { Text(String(format: "%g", Double(face.size))) }
                .frame(width: 55).help("字号").accessibilityLabel("字号")
            Divider()
            HStack(spacing: 1) {
                tool("bold", "粗体", face.bold, .bold(!face.bold))
                tool("italic", "斜体", face.italic, .italic(!face.italic))
                tool("underline", "下划线", face.underlined, .underline(!face.underlined))
                colorTool("textformat", "文字颜色", face.color ?? .black, $panels.ink, fill: false)
                colorTool("paintbrush.fill", "填充颜色", current.fill ?? .white, $panels.fill, fill: true)
            }
            Divider()
            HStack(spacing: 1) {
                tool("text.alignleft", "左对齐", current.horizontal == .left, .horizontal("left"))
                tool("text.aligncenter", "居中", current.horizontal == .center, .horizontal("center"))
                tool("text.alignright", "右对齐", current.horizontal == .right, .horizontal("right"))
                Menu {
                    Button("水平自动") { workspace.formatCells(.horizontal("general")) }
                    Divider()
                    Button("顶端对齐") { workspace.formatCells(.vertical("top")) }
                    Button("垂直居中") { workspace.formatCells(.vertical("center")) }
                    Button("底端对齐") { workspace.formatCells(.vertical("bottom")) }
                } label: { Image(systemName: "arrow.up.and.down") }
                    .frame(width: 42).help("更多对齐方式").accessibilityLabel("更多对齐方式")
                tool("return", "自动换行", current.wrap, .wrap(!current.wrap))
            }
            Divider()
            Menu("边框") {
                ForEach(SheetFormat.Border.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { workspace.formatCells(.border(mode)) }
                }
            }.frame(width: 70)
            Menu(workspace.sheet?.numberFormat(workspace.address)?.rawValue ?? "自定义") {
                ForEach(SheetFormat.Number.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { workspace.formatCells(.number(mode)) }
                }
            }.frame(width: 120).help("数字格式").accessibilityLabel("数字格式")
            Spacer(minLength: 0)
        }
        .disabled(workspace.sheet?.canResize != true)
        .controlSize(.regular)
        .padding(.horizontal, 17)
        .padding(.vertical, 7)
        .frame(height: 40)
        .background(.bar)
    }

    private func tool(_ symbol: String, _ label: String, _ active: Bool, _ change: SheetFormat) -> some View {
        Button { workspace.formatCells(change) } label: {
            Image(systemName: symbol).frame(width: 27, height: 25)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .background(active ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    private var fontList: some View {
        VStack {
            TextField("搜索本机字体", text: $panels.query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Panels.families.filter { panels.query.isEmpty || $0.localizedCaseInsensitiveContains(panels.query) }, id: \.self) { family in
                        Button {
                            panels.fonts = false
                            workspace.formatCells(.family(family))
                        } label: {
                            HStack {
                                Text(family).lineLimit(1)
                                Spacer()
                                if family == style.typeface.family { Image(systemName: "checkmark") }
                            }.padding(4).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }.padding(12).frame(width: 254, height: 320)
    }

    private func colorTool(_ symbol: String, _ label: String, _ color: NSColor,
                           _ shown: Binding<Bool>, fill: Bool) -> some View {
        Button { shown.wrappedValue = true } label: {
            VStack(spacing: 2) {
                if fill { Image(systemName: symbol) } else { Text("A").font(.system(size: 13, weight: .semibold)) }
                Rectangle().fill(Color(nsColor: color)).frame(width: 17, height: 4)
                    .overlay(Rectangle().stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
            }.frame(width: 28, height: 25).contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
            .popover(isPresented: shown) {
                SheetPalette(fill: fill) { rgb in
                    shown.wrappedValue = false
                    workspace.formatCells(fill ? .fill(rgb) : .textColor(rgb))
                }
            }
    }
}

private struct SheetPalette: View {
    let fill: Bool
    let choose: (String?) -> Void
    private final class Input: ObservableObject { @Published var hex = "" }
    @StateObject private var input = Input()
    private let swatches = [
        "FFFFFF","E5E7EB","9CA3AF","64748B","334155","1F2937","000000",
        "FEE2E2","FFEDD5","FEF3C7","DCFCE7","CCFBF1","DBEAFE","EDE9FE",
        "FCA5A5","FDBA74","FDE047","86EFAC","5EEAD4","93C5FD","C4B5FD",
        "FF0000","F97316","FFFF00","22C55E","0D9488","2563EB","9333EA",
        "991B1B","9A3412","854D0E","166534","115E59","1E3A8A","581C87"
    ]
    private var code: String {
        let raw = input.hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let value = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        return value.count == 6 && value.allSatisfy({ $0.isHexDigit }) ? value : ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(fill ? "无填充" : "自动文字颜色") { choose(nil) }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(23), spacing: 5), count: 7), spacing: 5) {
                ForEach(swatches, id: \.self) { rgb in
                    let n = Int(rgb, radix: 16) ?? 0
                    Button { choose(rgb) } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(red: Double(n >> 16) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.25)))
                            .frame(width: 23, height: 23)
                    }.buttonStyle(.plain).help("#" + rgb).accessibilityLabel("#" + rgb)
                }
            }
            HStack {
                TextField("#RRGGBB", text: $input.hex).onSubmit { if !code.isEmpty { choose(code) } }
                Button("应用") { choose(code) }.disabled(code.isEmpty)
            }
        }.padding(14).frame(width: 220)
    }
}
