from pathlib import Path
import sys
import struct
import zlib
from xml.sax.saxutils import escape
from zipfile import ZipFile, ZIP_DEFLATED

root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)
rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
pkg = "http://schemas.openxmlformats.org/package/2006/relationships"
content = "http://schemas.openxmlformats.org/package/2006/content-types"
sheet = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
pres = "http://schemas.openxmlformats.org/presentationml/2006/main"
draw = "http://schemas.openxmlformats.org/drawingml/2006/main"


def relations(*items):
    entries = "".join(
        f'<Relationship Id="{identifier}" Type="{rel}/{kind}" Target="{target}"/>'
        for identifier, kind, target in items
    )
    return f'<Relationships xmlns="{pkg}">{entries}</Relationships>'


def office(name, main, files, types):
    overrides = "".join(f'<Override PartName="/{part}" ContentType="application/vnd.openxmlformats-officedocument.{kind}+xml"/>'
                        for part, kind in types.items())
    with ZipFile(root / name, "w", ZIP_DEFLATED) as archive:
        archive.writestr("[Content_Types].xml", f'<Types xmlns="{content}"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/>{overrides}</Types>')
        archive.writestr("_rels/.rels", relations(("rId1", "officeDocument", main)))
        for part, xml in files.items():
            archive.writestr(part, xml)


office("样例.xlsx", "xl/workbook.xml", {
    "xl/workbook.xml": f'<workbook xmlns="{sheet}" xmlns:r="{rel}"><sheets><sheet name="费用" sheetId="1" r:id="rId1"/><sheet name="另一页" sheetId="2" r:id="rId2"/></sheets></workbook>',
    "xl/_rels/workbook.xml.rels": relations(("rId1", "worksheet", "worksheets/sheet1.xml"),
                                           ("rId2", "worksheet", "worksheets/sheet2.xml"),
                                           ("rId3", "sharedStrings", "sharedStrings.xml"),
                                           ("rId4", "styles", "styles.xml")),
    "xl/worksheets/sheet1.xml": f'<worksheet xmlns="{sheet}"><dimension ref="A1:D5"/><sheetViews><sheetView workbookViewId="0"/></sheetViews><sheetFormatPr defaultRowHeight="19"/><cols><col min="1" max="1" width="23" customWidth="1"/><col min="4" max="4" width="19" customWidth="1"/><col min="5" max="5" width="0" hidden="1" customWidth="1"/><col min="6" max="8" width="16" style="2" customWidth="1"/></cols><sheetData><row r="1" ht="32" customHeight="1"><c r="A1" s="1" t="s"><v>0</v></c><c r="B1" s="2"><v>12</v></c><c r="C1"><f>B1*2</f><v>24</v></c><c r="D1" t="s"><v>0</v></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>华东</t></is></c><c r="B2" s="4"><v>120</v></c><c r="D2" s="3"><v>0.125</v></c></row><row r="3"><c r="A3" t="inlineStr"><is><t>华南</t></is></c><c r="B3"><v>80</v></c><c r="D3" s="5"><v>46002</v></c></row><row r="4" hidden="1" outlineLevel="1"><c r="A4" t="inlineStr"><is><t>华东</t></is></c><c r="B4"><v>200</v></c></row><row r="5"><c r="A5" t="inlineStr"><is><t>合并区</t></is></c></row><row r="9"><c r="F9" t="inlineStr"><is><t xml:space="preserve">这是一条用于核对侧栏的多行长备注，第一段会在窄列里截断，但是选中单元格后可以在右侧完整阅读。&#10;第二段保留人工换行，可以滚动查看并复制。简短提示也不会覆盖已设置的列宽和文字格式。&#10;完整内容结束。</t></is></c></row></sheetData><mergeCells count="1"><mergeCell ref="A5:B5"/></mergeCells></worksheet>',
    "xl/worksheets/sheet2.xml": f'<worksheet xmlns="{sheet}"><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>保留内容</t></is></c></row></sheetData></worksheet>',
    "xl/sharedStrings.xml": f'<sst xmlns="{sheet}" count="2" uniqueCount="1"><si><t>原始文字</t></si></sst>',
    "xl/styles.xml": f'''<styleSheet xmlns="{sheet}">
<numFmts count="2"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/><numFmt numFmtId="165" formatCode="&quot;$&quot;#,##0.00"/></numFmts>
<fonts count="2"><font><sz val="11"/><name val="Arial"/></font><font><b/><sz val="14"/><color rgb="FFFFFFFF"/><name val="Arial"/></font></fonts>
<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>
<fill><patternFill patternType="solid"><fgColor rgb="FF176856"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border><left/><right/><top/><bottom style="thick"><color rgb="FF0B362D"/></bottom><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="6"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center"/></xf>
<xf numFmtId="2" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="10" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>''',
}, {
    "xl/workbook.xml": "spreadsheetml.sheet.main",
    "xl/worksheets/sheet1.xml": "spreadsheetml.worksheet",
    "xl/worksheets/sheet2.xml": "spreadsheetml.worksheet",
    "xl/sharedStrings.xml": "spreadsheetml.sharedStrings",
    "xl/styles.xml": "spreadsheetml.styles",
})


office("无样式.xlsx", "xl/workbook.xml", {
    "xl/workbook.xml": f'<workbook xmlns="{sheet}" xmlns:r="{rel}"><sheets><sheet name="数据" sheetId="1" r:id="rId1"/></sheets></workbook>',
    "xl/_rels/workbook.xml.rels": relations(("rId1", "worksheet", "worksheets/sheet1.xml")),
    "xl/worksheets/sheet1.xml": f'<worksheet xmlns="{sheet}"><sheetData><row r="1"><c r="A1"><v>46002</v></c></row></sheetData></worksheet>',
}, {
    "xl/workbook.xml": "spreadsheetml.sheet.main",
    "xl/worksheets/sheet1.xml": "spreadsheetml.worksheet",
})


def sample_image(alternate=False):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    size = 96
    dark = (196, 87, 35) if alternate else (28, 113, 98)
    light = (242, 179, 111) if alternate else (177, 223, 204)
    rows = []
    for y in range(size):
        row = b"".join(bytes(dark) if (x // 16 + y // 16) % 2 == 0 else bytes(light)
                       for x in range(size))
        rows.append(b"\0" + row)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


(root / "替换图.png").write_bytes(sample_image(alternate=True))


def slide(text):
    return f'''<p:sld xmlns:p="{pres}" xmlns:a="{draw}" xmlns:r="{rel}">
<p:cSld><p:spTree>
<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>
<p:sp><p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
<p:spPr><a:xfrm><a:off x="700000" y="1000000"/><a:ext cx="7500000" cy="1000000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
<p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="zh-CN" sz="4000" b="1"><a:solidFill><a:srgbClr val="166253"/></a:solidFill></a:rPr><a:t>{escape(text)}</a:t></a:r><a:r><a:t> · 保留格式</a:t></a:r></a:p></p:txBody>
</p:sp>
<p:pic><p:nvPicPr><p:cNvPr id="3" name="Shared picture"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr>
<p:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>
<p:spPr><a:xfrm><a:off x="700000" y="2400000"/><a:ext cx="1500000" cy="1500000"/></a:xfrm>
<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>
</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr>
</p:sld>'''


office("样例.pptx", "ppt/presentation.xml", {
    "ppt/presentation.xml": f'<p:presentation xmlns:p="{pres}" xmlns:r="{rel}"><p:sldIdLst><p:sldId id="256" r:id="rId1"/><p:sldId id="257" r:id="rId2"/></p:sldIdLst><p:sldSz cx="9144000" cy="5143500"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>',
    "ppt/_rels/presentation.xml.rels": relations(("rId1", "slide", "slides/slide1.xml"), ("rId2", "slide", "slides/slide2.xml")),
    "ppt/slides/slide1.xml": slide("方案摘要"),
    "ppt/slides/slide2.xml": slide("保留的页面"),
    "ppt/slides/_rels/slide1.xml.rels": relations(("rId1", "image", "../media/shared.png")),
    "ppt/slides/_rels/slide2.xml.rels": relations(("rId1", "image", "../media/shared.png")),
    "ppt/media/shared.png": sample_image(),
}, {
    "ppt/presentation.xml": "presentationml.presentation.main",
    "ppt/slides/slide1.xml": "presentationml.slide",
    "ppt/slides/slide2.xml": "presentationml.slide",
})


word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
wp = "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
picture = "http://schemas.openxmlformats.org/drawingml/2006/picture"




word_main = f'''<w:document xmlns:w="{word}" xmlns:r="{rel}" xmlns:wp="{wp}" xmlns:a="{draw}" xmlns:pic="{picture}"><w:body>
<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Local Word preview</w:t></w:r></w:p>
<w:p><w:r><w:t>第一页正文</w:t></w:r></w:p>
<w:p><w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">Project </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>Alpha</w:t></w:r></w:p>
<w:p><w:r><w:rPr><w:b/></w:rPr><w:t xml:space="preserve">Mixed </w:t></w:r><w:r><w:rPr><w:i/></w:rPr><w:t>Color</w:t></w:r></w:p>
<w:tbl><w:tblPr><w:tblW w:w="8000" w:type="dxa"/><w:tblBorders>
<w:top w:val="single" w:sz="12" w:color="14594F"/><w:left w:val="single" w:sz="12" w:color="14594F"/>
<w:bottom w:val="single" w:sz="12" w:color="14594F"/><w:right w:val="single" w:sz="12" w:color="14594F"/>
</w:tblBorders></w:tblPr><w:tblGrid><w:gridCol w:w="4000"/><w:gridCol w:w="4000"/></w:tblGrid>
<w:tr><w:tc><w:tcPr><w:shd w:val="clear" w:fill="D8F0E5"/></w:tcPr><w:p><w:r><w:t>Table cell</w:t></w:r></w:p></w:tc>
<w:tc><w:p><w:r><w:t>Layout check</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
<w:p><w:r><w:t>图片前</w:t><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="914400" cy="914400"/><wp:docPr id="1" name="Sample image"/>
<a:graphic><a:graphicData uri="{picture}"><pic:pic><pic:nvPicPr><pic:cNvPr id="0" name="Sample.png"/><pic:cNvPicPr/></pic:nvPicPr>
<pic:blipFill><a:blip r:embed="rId3"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>
<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="914400" cy="914400"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>
</pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing><w:t>图片后</w:t></w:r></w:p>
<w:p><w:r><w:br w:type="page"/></w:r></w:p>
<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Second page text</w:t></w:r></w:p>
<w:sectPr><w:footerReference w:type="default" r:id="rId4"/><w:headerReference w:type="default" r:id="rId2"/><w:pgSz w:w="11906" w:h="16838"/>
<w:pgMar w:top="1080" w:right="1080" w:bottom="1080" w:left="1080" w:header="450" w:footer="450" w:gutter="0"/></w:sectPr>
</w:body></w:document>'''
word_styles = f'''<w:styles xmlns:w="{word}">
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:rPr>
<w:rFonts w:ascii="Arial" w:hAnsi="Arial"/><w:sz w:val="24"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:basedOn w:val="Normal"/>
<w:pPr><w:spacing w:after="240"/><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:color w:val="14594F"/><w:sz w:val="46"/></w:rPr></w:style>
</w:styles>'''
office("阅读样例.docx", "word/document.xml", {
    "word/document.xml": word_main,
    "word/styles.xml": word_styles,
    "word/header1.xml": f'<w:hdr xmlns:w="{word}"><w:p><w:r><w:t>Layout sample header</w:t></w:r></w:p></w:hdr>',
    "word/footer1.xml": f'<w:ftr xmlns:w="{word}"><w:p><w:fldSimple w:instr="PAGE"/></w:p></w:ftr>',
    "word/media/sample.png": sample_image(),
    "word/_rels/document.xml.rels": relations(("rId1", "styles", "styles.xml"),
                                               ("rId2", "header", "header1.xml"), ("rId4", "footer", "footer1.xml"),
                                               ("rId3", "image", "media/sample.png")),
}, {"word/document.xml": "wordprocessingml.document.main", "word/styles.xml": "wordprocessingml.styles",
    "word/header1.xml": "wordprocessingml.header", "word/footer1.xml": "wordprocessingml.footer"})

paragraphs = "".join(f"<w:p><w:r><w:t>Paragraph [{i}]</w:t></w:r></w:p>" for i in range(1, 81))
office("长文.docx", "word/document.xml", {
    "word/document.xml": f'<w:document xmlns:w="{word}"><w:body>{paragraphs}<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>',
    "word/_rels/document.xml.rels": relations(),
}, {"word/document.xml": "wordprocessingml.document.main"})


def pdf(path, text):
    stream = f"BT /F1 24 Tf 48 205 Td ({text}) Tj ET\n".encode()
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 540 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    data = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for index, content in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(f"{index} 0 obj\n".encode() + content + b"\nendobj\n")
    xref = len(data)
    data.extend(f"xref\n0 {len(offsets)}\n0000000000 65535 f \n".encode())
    for offset in offsets[1:]:
        data.extend(f"{offset:010} 00000 n \n".encode())
    data.extend(f"trailer\n<< /Size {len(offsets)} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    path.write_bytes(data)


pdf(root / "批注样例.pdf", "Local PDF review")
pdf(root / "附页.pdf", "Merged page")

# A real table definition, deliberately stale caches, and mixed formula types.
with ZipFile(root / "样例.xlsx") as template:
    styles = template.read("xl/styles.xml")
    main = template.read("xl/workbook.xml").decode().replace('费用', '数据').replace('另一页', '汇总')
office("扩展公式.xlsx", "xl/workbook.xml", {
    "xl/workbook.xml": main,
    "xl/styles.xml": styles,
    "xl/_rels/workbook.xml.rels": relations(("rId1","worksheet","worksheets/sheet1.xml"),
                                           ("rId2","worksheet","worksheets/sheet2.xml"),
                                           ("rId3","styles","styles.xml")),
    "xl/worksheets/_rels/sheet1.xml.rels": relations(("rId1","table","../tables/table1.xml")),
    "xl/tables/table1.xml": f'''<table xmlns="{sheet}" id="1" name="报价表" displayName="报价表" ref="A1:C3" totalsRowShown="0">
<autoFilter ref="A1:C3"/><tableColumns count="3"><tableColumn id="1" name="数量"/><tableColumn id="2" name="单价"/><tableColumn id="3" name="金额"/></tableColumns></table>''',
    "xl/worksheets/sheet1.xml": f'''<worksheet xmlns="{sheet}" xmlns:r="{rel}"><sheetData>
<row r="1"><c r="A1" t="inlineStr"><is><t>数量</t></is></c><c r="B1" t="inlineStr"><is><t>单价</t></is></c><c r="C1" t="inlineStr"><is><t>金额</t></is></c>
<c r="E1"><f>IFERROR(UNKNOWN_FN(1),0)</f><v>777</v></c><c r="F1"><f>SUM(E1:E3)</f><v>888</v></c></row>
<row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>100</v></c><c r="C2"><f>[@数量]*[@单价]</f><v>0</v></c></row>
<row r="3"><c r="A3"><v>2</v></c><c r="B3"><v>200</v></c><c r="C3"><f>报价表[[#This Row],[数量]]*报价表[[#This Row],[单价]]</f><v>0</v></c></row>
</sheetData><tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>''',
    "xl/worksheets/sheet2.xml": f'''<worksheet xmlns="{sheet}"><sheetData><row r="1"><c r="A1"><f>数据!F1+1</f><v>889</v></c></row></sheetData></worksheet>'''
}, {"xl/workbook.xml":"spreadsheetml.sheet.main","xl/styles.xml":"spreadsheetml.styles",
    "xl/worksheets/sheet1.xml":"spreadsheetml.worksheet","xl/worksheets/sheet2.xml":"spreadsheetml.worksheet",
    "xl/tables/table1.xml":"spreadsheetml.table"})

if "--export" in sys.argv:
    # The two arrows have the same physical pen width. One uses nested
    # mirrored group coordinates (5 x 127), the other uses slide coordinates.
    def arrow(identifier, width, height, x=0, y=0):
        return f'''<p:cxnSp><p:nvCxnSpPr><p:cNvPr id="{identifier}" name="Arrow"/><p:cNvCxnSpPr/><p:nvPr/></p:nvCxnSpPr>
        <p:spPr><a:xfrm><a:off x="{x}" y="{y}"/><a:ext cx="{width}" cy="{height}"/></a:xfrm>
        <a:prstGeom prst="straightConnector1"><a:avLst/></a:prstGeom>
        <a:ln w="19050"><a:solidFill><a:srgbClr val="11C040"/></a:solidFill>
        <a:prstDash val="sysDash"/><a:tailEnd type="triangle"/></a:ln></p:spPr></p:cxnSp>'''

    def group(identifier, contents, unit, factor, offset):
        return f'''<p:grpSp><p:nvGrpSpPr><p:cNvPr id="{identifier}" name="Group"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
        <p:grpSpPr><a:xfrm flipH="{int(identifier == 4)}"><a:off x="{offset}" y="{offset}"/>
        <a:ext cx="{2*unit*factor}" cy="{unit*factor}"/><a:chOff x="0" y="0"/>
        <a:chExt cx="{2*unit}" cy="{unit}"/></a:xfrm></p:grpSpPr>{contents}</p:grpSp>'''

    grouped = group(4, group(5, arrow(6, 3000, 1500), 1500, 127, 0), 190500, 5, 3048000)
    arrows = grouped + arrow(7, 1905000, 952500, 6000000, 3048000)

    # A very flat group must not squash the pen or stretch the arrowhead.
    flat = group(8, arrow(9, 3000, 1500), 1500, 635, 2500000).replace('cy="952500"', 'cy="1500"')
    def bold_title(identifier, text, x):
        return f"""<p:sp><p:nvSpPr><p:cNvPr id="{identifier}" name="Bold"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
        <p:spPr><a:xfrm><a:off x="{x}" y="4100000"/><a:ext cx="3050542" cy="1000000"/></a:xfrm>
        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
        <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:pPr marL="12700"><a:lnSpc><a:spcPct val="90000"/></a:lnSpc></a:pPr><a:r><a:rPr lang="zh-CN" sz="2800" b="1">
        <a:solidFill><a:srgbClr val="223344"><a:alpha val="50000"/></a:srgbClr></a:solidFill>
        <a:latin typeface="Arial"/><a:ea typeface="微软雅黑"/></a:rPr><a:t>{text}</a:t></a:r></a:p></p:txBody></p:sp>"""
    extra = flat + bold_title(10, "工作方向目标汇总", 200000) + bold_title(11, "项目工作总结与规划", 5100000)

    # Use a single font subset on both printed pages, including a character
    # whose Songti radical cannot be repaired by Unicode normalization.
    for ext in ["xlsx", "pptx"]:
        with ZipFile(root / ("样例." + ext)) as src, ZipFile(root / ("中文导出." + ext), "w", ZIP_DEFLATED) as dst:
            for name in src.namelist():
                data = src.read(name)
                if name == "xl/styles.xml":
                    data = data.replace(b'Arial', b'Songti SC')
                elif name == "xl/worksheets/sheet1.xml":
                    data = (data.decode().replace("华东","接口变化，又到付款日。").replace("华南","甲方与乙方")
                            .replace("合并区","窗口与日期").replace('width="23"','width="36"')
                            .replace("</worksheet>",'<rowBreaks><brk id="2" man="1"/></rowBreaks></worksheet>')).encode()
                elif name.startswith("ppt/slides/slide") and name.endswith(".xml"):
                    data = (data.decode().replace("方案摘要","接口变化，又到付款日。").replace("保留的页面","甲方与乙方  窗口")
                            .replace("</p:spTree>", arrows + "</p:spTree>")
                            .replace('sz="4000"','sz="2500"')
                            .replace("</a:rPr>",'<a:latin typeface="Songti SC"/><a:ea typeface="Songti SC"/></a:rPr>')).encode()
                    if name == "ppt/slides/slide2.xml":
                        data = data.replace(b"</p:spTree>", extra.encode() + b"</p:spTree>")
                dst.writestr(name,data)
