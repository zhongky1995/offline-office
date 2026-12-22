from pathlib import Path
import sys
from zipfile import ZipFile, ZIP_DEFLATED

root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)
rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
pkg = "http://schemas.openxmlformats.org/package/2006/relationships"
content = "http://schemas.openxmlformats.org/package/2006/content-types"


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
        archive.writestr("[Content_Types].xml", f'<Types xmlns="{content}"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="bin" ContentType="application/octet-stream"/>{overrides}</Types>')
        archive.writestr("_rels/.rels", relations(("rId1", "officeDocument", main)))
        for part, xml in files.items():
            archive.writestr(part, xml)


w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
def fixture(name, price, extra='', settings=''):
    main = 'word/document.xml'
    types = {main:'wordprocessingml.document.main'}
    parts = {'word/media/kept.bin':b'roundtrip'}
    if settings:
        parts["word/settings.xml"] = f'<w:settings xmlns:w="{w}">{settings}</w:settings>'
        parts["word/_rels/document.xml.rels"] = relations(('rId2','settings','settings.xml'))
        types['word/settings.xml'] = 'wordprocessingml.settings'
    parts[main] = f'''<w:document xmlns:w="{w}"><w:body>
<w:p><w:r><w:t>服务合同</w:t></w:r></w:p>
<w:p><w:r><w:t>验收后</w:t></w:r>{price}<w:r><w:t>日内付款。</w:t></w:r></w:p>
{extra}<w:p><w:r><w:t>服务期限为一年。</w:t></w:r></w:p>
<w:tbl><w:tblPr><w:tblW w:w="5000" w:type="dxa"/></w:tblPr><w:tblGrid><w:gridCol w:w="5000"/></w:tblGrid><w:tr><w:tc><w:tcPr><w:tcW w:w="5000" w:type="dxa"/></w:tcPr><w:p><w:r><w:t>比例{'20%' if extra else '10%'}</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>'''
    office(name+'.docx',main,parts,types)
plain='<w:r><w:rPr><w:b/></w:rPr><w:t>30</w:t></w:r>'
fixture('base',plain)
fixture('edits',plain)
fixture('next',plain.replace('30','60'),'<w:p><w:r><w:t>新增交付条款。</w:t></w:r></w:p>')
fixture('protected',plain,settings='<w:documentProtection w:enforcement="1" w:edit="readOnly"/>')
fixture('tracked','''<w:del w:id="42" w:author="甲方" w:date="2026-12-01T08:00:00Z"><w:r><w:delText>30</w:delText></w:r></w:del><w:ins w:id="43" w:author="甲方" w:date="2026-12-01T08:00:00Z"><w:r><w:t>60</w:t></w:r></w:ins>''',settings='<w:trackRevisions/>')
fixture('aligned', '<w:r><w:rPr><w:b/></w:rPr><w:t>金额</w:t><w:tab/></w:r><w:r><w:tab/><w:t>30</w:t><w:br/><w:t>备注</w:t></w:r>',
        '<w:p><w:r><w:t>详见</w:t></w:r><w:hyperlink w:anchor="ref"><w:r><w:t>附件</w:t></w:r></w:hyperlink><w:r><w:t>说明</w:t></w:r></w:p>'
        '<w:p><w:r><w:t>页末</w:t><w:br w:type="page"/></w:r></w:p>')

# Repeated labels on both sides make an incorrect edit target observable.
mixed = '''
<w:p><w:r><w:rPr><w:b/></w:rPr><w:t>同名</w:t><w:br w:type="page"/><w:t>同名</w:t></w:r></w:p>
<w:p><w:r><w:t>前文</w:t><w:lastRenderedPageBreak/><w:t>后文</w:t></w:r></w:p>
<w:p><w:r><w:t>第</w:t></w:r><w:r><w:fldChar w:fldCharType="begin"/></w:r>
<w:r><w:instrText> PAGE </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>12</w:t></w:r>
<w:r><w:fldChar w:fldCharType="end"/></w:r><w:r><w:t>页</w:t></w:r></w:p>
<w:p><w:r><w:t>目录前</w:t><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText> TOC </w:instrText></w:r></w:p>
<w:p><w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>目录项</w:t></w:r></w:p>
<w:p><w:r><w:fldChar w:fldCharType="end"/><w:t>目录后</w:t></w:r></w:p>
<w:p><w:r><w:t>可见</w:t></w:r><w:r><w:rPr><w:vanish/></w:rPr><w:t>隐藏</w:t></w:r><w:r><w:t>正文</w:t></w:r></w:p>
<w:p><w:r><w:t>引用</w:t><w:footnoteReference w:id="1"/><w:t>结论</w:t></w:r></w:p>
<w:p><w:r><w:t>左侧</w:t></w:r><w:sdt><w:sdtPr><w:lock w:val="contentLocked"/></w:sdtPr><w:sdtContent><w:r><w:t>锁定</w:t></w:r></w:sdtContent></w:sdt><w:r><w:t>右侧</w:t></w:r></w:p>
<w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:rPr><w:vanish w:val="0"/></w:rPr><w:t>编号条款</w:t></w:r></w:p>
<w:p><w:r><w:t>前缀</w:t></w:r><w:fldSimple w:instr="DATE"><w:r><w:t>2026</w:t></w:r></w:fldSimple><w:r><w:t>后缀</w:t></w:r></w:p>
<w:p><w:r><w:t>甲方</w:t><w:sym w:font="Symbol" w:char="00B7"/><w:t>乙方</w:t></w:r></w:p>
<w:p><w:r><w:t>之前</w:t><w:br w:type="column"/><w:t>之后</w:t></w:r></w:p>
<w:p><w:r><w:t>合同</w:t><w:cr/><w:t>附件</w:t></w:r></w:p>
<w:p><w:r><w:t>题注</w:t></w:r><w:r><w:pict/></w:r><w:r><w:t>说明</w:t></w:r></w:p>
<w:p><w:r><w:t>标题</w:t><w:noBreakHyphen/><w:t>文字</w:t></w:r></w:p>
<w:p><w:r><w:t>首</w:t></w:r><w:r><w:rPr><w:rPrChange w:id="55" w:author="A"><w:rPr/></w:rPrChange></w:rPr><w:t>格式</w:t></w:r><w:r><w:t>末</w:t></w:r></w:p>
<w:sdt><w:sdtPr><w:alias w:val="title"/></w:sdtPr><w:sdtContent><w:p><w:r><w:t>一般容器</w:t></w:r></w:p></w:sdtContent></w:sdt>
<w:sdt><w:sdtPr><w:lock w:val="contentLocked"/></w:sdtPr><w:sdtContent><w:p><w:r><w:t>锁定容器</w:t></w:r></w:p></w:sdtContent></w:sdt>
<w:p><w:r><w:t>说明</w:t><w:lastRenderedPageBreak/></w:r><w:hyperlink w:anchor="section1"><w:r><w:t>条款</w:t></w:r></w:hyperlink></w:p>
<w:p><w:sdt><w:sdtPr><w:id w:val="89"/></w:sdtPr><w:sdtContent><w:r><w:t>内容</w:t></w:r></w:sdtContent></w:sdt></w:p>
<w:p><w:smartTag w:uri="urn:local" w:element="label"><w:r><w:t>标签</w:t></w:r></w:smartTag></w:p>
<w:p><w:sdt><w:sdtPr><w:dataBinding w:xpath="/test"/></w:sdtPr><w:sdtContent><w:r><w:t>绑定值</w:t></w:r></w:sdtContent></w:sdt></w:p>
'''
fixture('objects', plain, mixed)
fixture('trackingObjects', plain, mixed.split('<w:p><w:r><w:t>标题')[0], '<w:trackRevisions/>')

# Explicit stops, a fixed grid, a repeating header, and two field encodings.
def paper_row(index):
    header = '<w:tblHeader/>' if not index else ''
    label = f'条款{index}' if index else '编号'
    return f'''<w:tr><w:trPr>{header}<w:trHeight w:val="500"/></w:trPr>
<w:tc><w:p><w:r><w:t>{label}</w:t></w:r></w:p></w:tc>
<w:tc><w:p><w:r><w:t>验收记录</w:t></w:r></w:p></w:tc></w:tr>'''

office('paper.docx', 'word/document.xml', {
    'word/_rels/document.xml.rels': relations(('rId1','footer','footer1.xml')),
    'word/footer1.xml': f'''<w:ftr xmlns:w="{w}"><w:p>
<w:r><w:fldChar w:fldCharType="begin"/><w:instrText>PAGE</w:instrText><w:fldChar w:fldCharType="end"/></w:r>
<w:r><w:t>/</w:t></w:r><w:fldSimple w:instr="NUMPAGES"/></w:p></w:ftr>''',
    'word/document.xml': f'''<w:document xmlns:w="{w}" xmlns:r="{rel}"><w:body>
<w:p><w:pPr><w:spacing w:lineRule="exact" w:line="420"/><w:tabs>
<w:tab w:val="left" w:pos="1440"/><w:tab w:val="left" w:pos="6000" w:leader="underscore"/>
</w:tabs></w:pPr><w:r><w:t>甲方</w:t><w:tab/><w:tab/><w:t>签字</w:t></w:r></w:p>
<w:tbl><w:tblPr><w:tblLayout w:type="fixed"/><w:tblW w:type="auto" w:w="0"/>
<w:tblCellMar><w:top w:type="dxa" w:w="40"/><w:bottom w:type="dxa" w:w="40"/></w:tblCellMar></w:tblPr>
<w:tblGrid><w:gridCol w:w="1800"/><w:gridCol w:w="6200"/></w:tblGrid>
{''.join(paper_row(i) for i in range(37))}</w:tbl>
<w:sectPr><w:footerReference w:type="default" r:id="rId1"/>
<w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:left="1440" w:right="1440" w:top="1440" w:bottom="1440" w:footer="720"/></w:sectPr>
</w:body></w:document>'''
}, {'word/document.xml':'wordprocessingml.document.main','word/footer1.xml':'wordprocessingml.footer'})

# Songti maps the radical U+2F1C to the glyph for 口, unlike PingFang.
# Test both fonts and a literal radical without a normalization pass.
def copy_line(font, text, style=''):
    return (f'<w:p><w:r><w:rPr><w:rFonts w:ascii="{font}" w:eastAsia="{font}"/>{style}</w:rPr>'
            f'<w:t>{text}</w:t></w:r></w:p>')

fixture('copy', plain, copy_line('Songti SC', '接口变化，又到付款日。') +
        copy_line('Songti SC', '甲方与乙方确认使用人。', '<w:b/>') +
        copy_line('PingFang SC', '又一个窗口。'))
fixture('radical', plain, copy_line('Songti SC', '部首符号⼜'))
