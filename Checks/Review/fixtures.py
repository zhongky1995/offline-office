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
