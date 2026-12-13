# coffice 开发说明

[返回首页](../README.md)

## 本地排版

XLSX 使用 Core Graphics 和 PDFKit 在本地生成当前工作表的页面，可缩放、翻页。预览等待本次重算结束，读取包含未保存修改的临时副本，不会写回原件。支持常见纸型、横竖方向、页边距、矩形打印区域、分页符、合并区域、行高列宽、常用文本和数字格式、嵌入图片以及基础柱形、条形、折线和饼图。没有显式缩放设置时，适度缩放以适应页宽。超过 2,000 页时会提示缩小打印区域。

缺少字体、复杂条件格式、重复打印标题、页眉页脚、图表样式和自动分页可能与 Excel 不同。不支持的绘图对象以提示框标记。图表优先读取本地单行或单列数据，复杂引用可能沿用图表缓存。预览不会修改图表定义或替换原文件中的绘图。

DOCX 和 PPTX 在系统 WebKit 的非持久环境中使用随包组件排版。禁用文档脚本、外部导航和远程资源加载。DOCX 直接在分页画面上编辑，渲染副本用临时书签定位段落，原文档仅接受经过位置和原文核对的文字更改。缩略图和 PDF 导出按需生成。保存使用原有的 OOXML 部件更新流程。

常规段落、表格、图片、手动分页、常见页眉页脚和标题导航可预览。长文依据本机字体和行高自动分段分页。字体缺失时使用本机近似字体，原文件保留原字体声明。自动分页、分栏、浮动对象、跨页合并单元格和复杂域可能与 Office 有差异。PPTX 按静态页面显示，特殊图表、SmartArt、动画及视频可能简化或缺失。

## 许可证

源码采用 [MIT 许可证](../LICENSE)。

Excel 计算包含 [IronCalc v0.9.1](https://github.com/ironcalc/IronCalc/tree/v0.9.1) 的 `@ironcalc/wasm-xlsx` 构建产物。其 [MIT](../Resources/IronCalc/LICENSE-MIT)、[Apache 2.0](../Resources/IronCalc/LICENSE-Apache-2.0) 和[第三方授权声明](../Resources/IronCalc/THIRD-PARTY-NOTICES.md) 随 App 一起打包。

排版组件包括 docx-preview 0.4.1（[Apache 2.0](../Resources/Layout/DOCX-LICENSE)）、JSZip 3.10.2、@office-kit/pptx 0.30.0、@office-kit/pptx-preview 0.23.0 和 fflate 0.8.4。随包附有[许可文本](../Resources/Layout/LICENSES.md)和[PPTX 第三方声明](../Resources/Layout/PPTX-NOTICES.md)。

`Resources/Layout` 内的 Word 组件为 npm 包中原版 `dist/*.min.js`。PPT 组件只使用浏览器入口。要重建 `pptx.min.js`，在包含上述版本的 @office-kit 两个包和 fflate 的临时目录中，用 esbuild 0.28.1 运行以下命令。日常构建不需要此步骤。

```sh
echo 'export {loadPresentation, getSlides} from "@office-kit/pptx"; export {renderSlideToSvg} from "@office-kit/pptx-preview";' > layout-entry.mjs
esbuild layout-entry.mjs --bundle --minify --global-name=Slides --target=safari16 --outfile=pptx.min.js
```
