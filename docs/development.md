# coffice 开发说明

[返回首页](../README.md)

## 旧版 Office 文件

0.6.6 在 Finder 中登记旧版文件的只读打开方式。仅查看时不在文档目录生成副本。要编辑时点工具栏「转为 XLSX 编辑…」「转为 DOCX 编辑…」，也可选「文件 → 转换为可编辑副本…」。选择新文件名后，coffice 在本机转换，回读验证后再打开新窗口。⌘S 只更新新文件。

| 旧格式 | 查看 | 可编辑副本 |
| --- | --- | --- |
| Excel `.xls`、`.xlt` | macOS 快速查看 | `.xlsx`，限未加密的二进制工作簿。最多 32 MiB，各工作表数据矩形合计不超过 1,000 万格 |
| Word `.doc`、`.dot` | macOS `textutil` 导入，本地排版 | `.docx`，复杂分页、图片、表格、批注和修订可能变化或丢失 |
| PowerPoint `.ppt`、`.pps`、`.pot` | macOS 快速查看 | 暂不转换 |

快速查看的效果取决于系统。Excel 转换以数据和常用公式为主，复杂公式、格式、图表及图片需要复核，不保留宏。扩展名为 `.xls` 的 HTML 和 XML 导出文件不属于二进制工作簿。合同审阅请保留旧版原件核对。应用不会把现代 Office 文件改名为旧格式写回。

## 多窗口查看

0.6.4 支持用 ⌘O 多选文件，也可以从 Finder 打开或一次拖入多份文档。每份文件使用独立窗口，重复打开同一文件会回到已有窗口。⌘S、⌘Z 和 ⌘W 分别保存、撤销和关闭当前窗口中的文档。

在普通窗口中选「窗口 → 与上一份文档左右并排」（⌃⌘2），当前文档放在左侧，最近使用的另一份普通文档放在右侧。屏幕可用宽度至少需要 1120 点。并排后单个窗口宽度不足 800 点时会自动进入专注查看，可在右下角恢复工具栏和侧栏。

`DocumentWindows.swift` 为每个窗口创建独立的 `Workspace`，按当前活动窗口分发菜单操作。`./Checks/editing.sh` 使用两份样例表验证重复打开、并行编辑、独立保存、重算和撤销，以及关闭最后一个窗口后重新打开文件。

## Excel 格式刷

0.6.5 在 Excel 顶部工具栏增加「格式刷」。选中来源单元格或区域后，单击格式刷，再点击目标起点或拖选范围。双击格式刷或按住 ⇧ 点击可连续使用，按 Esc 或再点一次按钮退出。每次松开鼠标完成一次操作，可用 ⌘Z 撤销，⌘S 保存。

同一工作簿内可跨工作表使用。格式刷记录可见单元格的样式，按来源排列重复填充拖选区域，跳过隐藏行列。它保留目标的值、公式和合并关系，不复制条件格式规则、行高或列宽。不同文件的样式索引各自独立，不能跨工作簿套用。

## Excel 离线重算

coffice 通过系统 JavaScriptCore 加载内置的 IronCalc 和本地适配代码。计算线程处理工作簿快照，应用只把核对过的单元格结果、数组范围及必要的元数据写回原有 OOXML 部件。修改数据和应用或清除筛选会触发重算。打开已有文件时先显示文件内保存的值。

0.6.2 对常见的有限小数加减乘除、百分比、求和、平均值和部分条件汇总，用原始数值和定点整数复算。只在临时计算模型中替换可精确表示的结果，再让依赖公式重算。不会统一保留两位小数，也不会改写源文件中的公式。旧文件若已保存有尾差，点「重算公式」后按 ⌘S 更新缓存。

十进制复算最多保留 30 位小数，每次最多访问 25 万次输入单元格。无法整除、超出范围、复杂条件、数组、循环引用等交回原计算引擎处理。复杂表达式仍可能存在浮点尾差，需要逐项按分结算时应在公式中明确使用 `ROUND`。

0.5.7 增加以下函数。函数名可被识别，具体参数组合仍受计算引擎限制。

| 类别 | 函数 |
| --- | --- |
| 筛选汇总 | `SUBTOTAL`、`AGGREGATE` |
| 数组与文本 | `VSTACK`、`HSTACK`、`TEXTSPLIT`、`TAKE`、`DROP`、`CHOOSECOLS`、`CHOOSEROWS`、`SEQUENCE`、`TRANSPOSE`、`TOCOL`、`TOROW`、`LET` |
| 工作日与诊断 | `WORKDAY.INTL`、`NETWORKDAYS.INTL`、`FORMULATEXT`、`ERROR.TYPE` |
| 正则表达式 | `REGEXTEST`、`REGEXEXTRACT`、`REGEXREPLACE` |
| 财务 | `IRR`、`XIRR`、`XNPV`、`RATE`、`IPMT`、`PPMT` |
| 统计 | `MODE`、`MODE.SNGL`、`PERCENTILE`、`QUARTILE`、`PERCENTILE.EXC`、`QUARTILE.EXC`、`AVERAGEA`、`STDEVP`、`VAR`、`VARP` |
| 取整、随机数与单位 | `CEILING.PRECISE`、`FLOOR.PRECISE`、`RAND`、`RANDBETWEEN`、`CONVERT` |
| 工作簿信息 | `SHEET`、`SHEETS`、`CELL` |

- `SUBTOTAL`、`AGGREGATE` 支持直接写明的编号、选项和单元格区域。复杂数组运算作为汇总参数时可能提示未更新。复杂筛选文件若无法区分手动隐藏和筛选隐藏，汇总结果需复核。
- 支持已有 Excel 表的列、连续多列、当前行、表头和汇总行引用。普通单元格区域不会自动变成命名表。计算引擎只在临时副本中把表引用转成地址。动态数组应放在表格和合并区域之外，`A1#` 在文件中按 `_xlfn.ANCHORARRAY(A1)` 存储。
- 不支持的函数、外部引用和可追踪的依赖链沿用原缓存。若同一工作簿有未更新的公式，无法确定目标的 `INDIRECT`、`OFFSET` 也会提示复核。使用 1904 日期系统的工作簿暂不重算。
- `./Checks/run.sh --calculation-only` 在禁止对外联网及访问 LibreOffice 的沙箱中运行合成工作簿。`./Checks/editing.sh` 另测输入、错误定位、撤销和保存。

## Word 修订与批注

从 0.6.7 起，普通 DOCX 打开后直接显示可编辑的正文。点「审阅」可展开工具。文件里有修订或批注时，打开审阅面板可查看标记，关闭面板会回到正文。只有存在待处理的修订时才提供「修订前（只读）」用于对照。普通文档直接导出 PDF，有待处理修订时可分别导出正文或红线 PDF。

编辑器和 XML 模型都按 UTF-16 偏移定位。行内 `w:tab` 和普通 `w:br` 各占一个位置，后者使用 U+2028 与分段换行区分。编辑时仅将排版组件生成的制表位空格映射回制表符。保存时恢复对应的 XML 元素。普通编辑支持简单超链接内的文字，禁止跨链接边界整体替换。

从 0.6.8 起，`WordTextRegions.swift` 将含图片、分页符、脚注引用、隐藏文字或字段的段落分成独立的可编辑文字区。字段深度跨段传递，目录和页码等字段的缓存值只用于显示。普通编辑还支持简单智能标记、未锁定且无数据绑定的普通富文本控件。锁定控件、绑定值、签名与文档保护仍受保护。

`word-editor.js` 在排版副本中标出每个文字区，按段落和区间核对文字。即使同一个 `w:r` 内有图片和文字，保存时也只更新选中的文字区。分隔符 U+FFFC 只在内存中定位，临时书签与分隔符都不写入文档。无法匹配的区域保持只读。含对象的段落暂不支持跨对象替换、回车拆段和新建范围批注。

从 0.6.9 起，Word 编辑和 PDF 在相同的 WebKit 布局比例下测量纸张。待字体与图片就绪后，按原稿制表位绘制填空线，再按行和段落分页。编辑器仅缩放排好的页面。固定布局的表格使用原稿列网格，跨页时尽量保留合并行组，重复表头只供显示。最小行高采用预留单元格上下内边距的近似算法。页脚支持同一文字块或多个文字块组成的 PAGE 和 NUMPAGES。这里只更改渲染副本。

排版回归使用 `Checks/Review/fixtures.py` 的虚构表单。检查四档缩放、制表位、最小行高、重复表头、页码和 PDF 分页。字体替代、浮动对象、超长单行表格、分栏和分节重新编号仍可能与 Microsoft Word 不同。

从 0.6.10 起，Word 预览和导出共用 `PDFTextMap.swift`。针对本机 Quartz 生成的 PDF，按页收集原文字种，用 Core Text 核对实际字体中的字形编号。仅当一个部首编码能唯一对应原文汉字时，才增量更新该字体的 ToUnicode 映射。原稿使用的部首、无法确认的映射和导入的 PDF 保持原样。跨列复制的顺序由 PDF 阅读器决定。回归用例直接检查 PDFKit 的选区和搜索结果，不预先转换字符。

「记录修订」控制新输入是否留痕，独立于标记的显示方式。已开启记录的文档沿用文件设置，工具栏会显示开启的开关。切换视图不会改变文件。关闭开关后再输入，可直接修改普通正文，旧修订和批注仍然保留。其他人尚未确认的插入文字需先接受或拒绝，才能直接改写。

`WordReview.swift` 在正文 XML 中维护 `w:ins`、`w:del` 和 `w:delText`，用 `w:trackRevisions` 保存记录开关。普通文本修订可逐条处理，相邻且署名和时间相同的删除、插入可成对处理。支持 `comments.xml`、范围锚点和 `commentReference`，回复通过 `commentsExtended.xml` 的段落标识关联到父批注。审阅人署名在本机应用设置中保存。撤销首次添加的审阅内容时，相应的新增 ZIP 部件也会移除。

`WordComparison.swift` 在原稿快照内生成修订，按段落对齐、比较文字，保留成组的数字。对比结果写入新文件前会核对最终文字，并重新打开临时文件检查修订。当前两份文档合计限 6,000 段，过长的差异段落会整体替换。表格结构不同、已有未处理修订或无法安全匹配的段落会中止对比。

`./Checks/review.sh` 在断网且禁止访问 LibreOffice 的环境中使用虚构合同，验证三种视图、键盘录入、接受与拒绝、批注与回复、保存后撤销重做、原件保护、PDF 内容和修订回读。它不替代 Microsoft Word 实机互操作测试。

## 本地排版

从 0.6.12 起，PPTX 单页模式支持 ← / ↑ 上一张、→ / ↓ 下一张，也可按 Page Up / Page Down。文字编辑、输入法组字和拖动时保留原有按键行为。点底部「全部缩略图」或按 ⌘2 进入总览，单击缩略图即可跳转，也可用方向键选择后按回车。Esc 返回进入总览前的页面。浏览和切换视图不会写入文件。

可编辑的幻灯片用同一个 WebKit 视图绘制单页和总览。总览按可见区域加载，移出附近区域后释放图形节点，最多缓存六张未绑定编辑控件的页面。右栏图片在后台缩小，切页会取消旧任务。连续翻页只保留最后一次待绘制请求。只读 PDF 预览使用 PDFKit 生成缩略图。

从 0.6.11 起，Excel 和 PowerPoint 的工具栏与「文件」菜单提供 PDF 导出。若有修改，先按 ⌘S 保存。Excel 导出当前工作表，保留筛选和打印区域，已打开版式预览时直接使用预览的 PDF 数据。PowerPoint 按保存的页序导出整份静态演示文稿。导出期间切换工作表、修改内容或关闭文件，会放弃过期结果。

Excel 将列宽换算为与行高、字号相同的点数，网格、冻结区、合并区和打印页共用文字绘制逻辑。能在一页放下的合并单元格尽量避开自动分页线，手动分页优先。幻灯片按原尺寸排版并等待字体加载，编辑器缩放只影响显示。三种格式都使用 `PDFTextMap.swift`，按实际使用同一字体子集的页面核对汉字。字形对应多个原文字符时保留原映射。图片内文字不做 OCR。

XLSX 使用 Core Graphics 和 PDFKit 在本地生成当前工作表的页面，可缩放、翻页。预览等待本次重算结束，读取包含未保存修改的临时副本，不会写回原件。支持常见纸型、横竖方向、页边距、矩形打印区域、分页符、合并区域、行高列宽、常用文本和数字格式、嵌入图片以及基础柱形、条形、折线和饼图。没有显式缩放设置时，适度缩放以适应页宽。超过 2,000 页时会提示缩小打印区域。

缺少字体、复杂条件格式、重复打印标题、页眉页脚、图表样式和自动分页可能与 Excel 不同。不支持的绘图对象以提示框标记。图表优先读取本地单行或单列数据，复杂引用可能沿用图表缓存。预览不会修改图表定义或替换原文件中的绘图。

DOCX 和 PPTX 在系统 WebKit 的非持久环境中使用随包组件排版。禁用文档脚本、外部导航和远程资源加载。DOCX 直接在分页画面上编辑，渲染副本用临时书签定位段落，原文档仅接受经过位置和原文核对的文字更改。缩略图和 PDF 导出按需生成。保存使用原有的 OOXML 部件更新流程。

常规段落、表格、图片、手动分页、常见页眉页脚和标题导航可预览。长文依据本机字体和行高自动分段分页。字体缺失时使用本机近似字体，原文件保留原字体声明。自动分页、分栏、浮动对象、跨页合并单元格和复杂域可能与 Office 有差异。PPTX 按静态页面显示，特殊图表、SmartArt、动画及视频可能简化或缺失。

## 许可证

源码采用 [MIT 许可证](../LICENSE)。

旧版 Excel 转换按需使用 [SheetJS CE 0.20.3](https://docs.sheetjs.com/docs/getting-started/installation/standalone/)，随包附带 [Apache 2.0 许可证](../Resources/LegacyExcel/LICENSE)。使用[官方发行包](https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz)中的 `package/dist/LICENSE` 及 `package/dist/xlsx.full.min.js`。脚本原文 SHA-256 为 `cc015130aa8521e7f088f88898eba949ccdcbfb38df0bd129b44b7273c3a6f41`，用 `gzip -nc9` 压缩到 `Resources/LegacyExcel/xlsx.full.min.js.gz`。运行时由本机 JavaScriptCore 加载，不访问 CDN。

Excel 计算包含 [IronCalc v0.9.1](https://github.com/ironcalc/IronCalc/tree/v0.9.1) 的 `@ironcalc/wasm-xlsx` 构建产物。其 [MIT](../Resources/IronCalc/LICENSE-MIT)、[Apache 2.0](../Resources/IronCalc/LICENSE-Apache-2.0) 和[第三方授权声明](../Resources/IronCalc/THIRD-PARTY-NOTICES.md) 随 App 一起打包。

排版组件包括 docx-preview 0.4.1（[Apache 2.0](../Resources/Layout/DOCX-LICENSE)）、JSZip 3.10.2、@office-kit/pptx 0.30.0、@office-kit/pptx-preview 0.23.0 和 fflate 0.8.4。随包附有[许可文本](../Resources/Layout/LICENSES.md)和[PPTX 第三方声明](../Resources/Layout/PPTX-NOTICES.md)。

`Resources/Layout` 内的 Word 组件为 npm 包中原版 `dist/*.min.js`。PPT 组件只使用浏览器入口。要重建 `pptx.min.js`，在包含上述版本的 @office-kit 两个包和 fflate 的临时目录中，用 esbuild 0.28.1 运行以下命令。日常构建不需要此步骤。

```sh
echo 'export {loadPresentation, getSlides} from "@office-kit/pptx"; export {renderSlideToSvg} from "@office-kit/pptx-preview";' > layout-entry.mjs
esbuild layout-entry.mjs --bundle --minify --global-name=Slides --target=safari16 --outfile=pptx.min.js
```
