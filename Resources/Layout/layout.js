// Runs only in the isolated WebKit world. The original Office archive is never exported here.
const root = document.body;
const fonts = document.createElement("style");
const substitutes = {
    "宋体": "Songti SC", SimSun: "Songti SC", "新宋体": "Songti SC",
    "仿宋": "STFangsong", FangSong: "STFangsong", "楷体": "Kaiti SC", KaiTi: "Kaiti SC",
    "微软雅黑": "PingFang SC", "Microsoft YaHei": "PingFang SC",
    "黑体": "Heiti SC", SimHei: "Heiti SC", Calibri: "Helvetica Neue", Aptos: "Helvetica Neue",
    Cambria: "Times New Roman"
};
fonts.textContent = Object.entries(substitutes).map(([name, fallback]) =>
    `@font-face {font-family:"${name}";src:local("${name}"),local("${fallback}");}`
).join("\n") + `
body {margin:0; background:white; font-variant-ligatures:none; font-family:"Times New Roman", "Songti SC", serif}
body > svg {display:block}
svg p[data-pptx-paragraph] {white-space:pre-wrap}
section.docx {margin:0 0 12px; width:595pt; min-height:842pt; padding:72pt; box-shadow:none}
section.docx > * {flex-shrink:0}
section.docx > footer {display:flex;flex-direction:column;justify-content:flex-end}
section.docx article p {white-space:pre-wrap;overflow-wrap:anywhere}
section.docx .docx-tab-stop {display:inline-block;position:relative;width:0;height:0;line-height:0;vertical-align:bottom}
section.docx .docx-tab-stop[data-leader]:not([data-leader="none"])::after {content:"";position:absolute;left:0;right:0;bottom:.18em;border-bottom:.45pt solid currentColor}
section.docx .docx-tab-stop:is([data-leader="dot"],[data-leader="middleDot"])::after {border-bottom-style:dotted}
section.docx .docx-tab-stop[data-leader="hyphen"]::after {border-bottom-style:dashed}
section.docx .docx-tab-stop[data-leader="heavy"]::after {border-bottom-width:1.5pt}
section.docx ins,section.docx ins * {color:#005ba8!important;text-decoration:underline!important}
section.docx del,section.docx del * {color:#b32130!important;text-decoration:line-through!important}
section.docx del + ins::before {content:"→";display:inline-block;color:#555;text-decoration:none;margin:0 .18em;font:normal .9em system-ui}
section.docx del[data-old]::before {content:attr(data-old);color:#b32130;text-decoration:line-through;white-space:pre-wrap}
section.docx [data-focus-review] {outline:2px solid #148472;outline-offset:3px;background:#effbf7}
::highlight(cofficeComments) {background:#ffec99}
`;
document.head.append(fonts);

async function ready() {
    root.offsetHeight; // Force layout before awaiting web fonts.
    await document.fonts.ready;
    await Promise.all([...document.images].map(img => img.decode().catch(() => {})));
}

function pageCharacters(page) {
    return [...new Set(page.textContent.match(/[\u2E80-\u2FDF\u3400-\u9FFF\uF900-\uFAFF]/g))].join("");
}

function slideArtwork(deck, slide) {
    const markup = Slides.renderSlideToSvg(deck, slide);
    const svg = new DOMParser().parseFromString(markup, "image/svg+xml").documentElement;
    if (svg.localName !== "svg") throw Error("Invalid slide");
    // Only static drawing primitives and embedded images belong on the preview surface.
    for (const node of [svg, ...svg.querySelectorAll("*")]) {
        if (/^(script|iframe|object|embed|link|meta|base|audio|video|animate|set)$/i.test(node.localName)) {
            node.remove();
            continue;
        }
        for (const attr of [...node.attributes]) {
            if (/^on/i.test(attr.localName) || (/^(href|src)$/i.test(attr.localName) &&
                !/^(#|data:image\/)/i.test(attr.value))) node.removeAttributeNode(attr);
        }
    }
    // Avoid a separate compositing layer for text inside transformed foreignObjects.
    for (const div of svg.querySelectorAll("foreignObject > div")) {
        const offset = div.style.translate.match(/^(-?[\d.]+)px(?: (-?[\d.]+)px)?$/);
        if (!offset) continue;
        const box = div.parentNode;
        box.setAttribute("x", Number(box.getAttribute("x")) + Number(offset[1]));
        box.setAttribute("y", Number(box.getAttribute("y")) + Number(offset[2] || 0));
        div.style.translate = "none";
    }
    return {page:document.adoptNode(svg), cost:markup.length};
}

async function showSlide(deck, slide, target = root) {
    const {page} = slideArtwork(deck, slide);
    target.replaceChildren(page);
    const { width, height } = page.viewBox.baseVal;
    page.style.width = width + "px";
    page.style.height = height + "px";
    await ready();
    return { y: 0, width, height, characters: target === root ? pageCharacters(page) : "" };
}

// Resolve page fields in the preview copy, including fields with a cached number.
const token = "__ld_" + Math.random().toString(36).slice(2) + "_";
function pageFields(xml) {
    const doc = new DOMParser().parseFromString(xml, "application/xml");
    const w = doc.documentElement.namespaceURI;
    const field = code => /^\s*(PAGE|NUMPAGES)\b/i.exec(code)?.[1].toUpperCase();
    function number(code, source) {
        const run = doc.createElementNS(w, "w:r"), text = doc.createElementNS(w, "w:t");
        text.textContent = token + code + "_";
        const formatting = [...source.children].find(n => n.localName === "rPr");
        if (formatting) run.append(formatting.cloneNode(true));
        run.append(text);
        return run;
    }
    for (const simple of [...doc.getElementsByTagNameNS(w, "fldSimple")]) {
        const code = field(simple.getAttributeNS(w, "instr"));
        if (code) simple.replaceWith(number(code,simple.getElementsByTagNameNS(w,"r")[0] || simple));
    }
    for (const p of doc.getElementsByTagNameNS(w, "p")) {
        let runs = [], instruction = "", depth = 0;
        for (const run of [...p.children]) {
            // Some producers store begin, instruction and end in one run.
            if (depth) runs.push(run);
            for (const child of [...run.children]) {
                const type = child.localName === "fldChar" && child.getAttributeNS(w,"fldCharType");
                if (type === "begin" && depth++ === 0) runs.push(run);
                if (!depth) continue;
                if (child.localName === "instrText") instruction += child.textContent;
                if (type === "end" && --depth === 0) {
                    const code = field(instruction);
                    if (code) {
                        runs[0].before(number(code,runs[0]));
                        runs.forEach(r => r.remove());
                    }
                    runs = [];
                    instruction = "";
                }
            }
        }
    }
    return new XMLSerializer().serializeToString(doc);
}

// Split at a row or line boundary while retaining the original spans and run styles.
function splitBlock(block, bottom) {
    if (block.tagName === "TABLE") {
        const rows = [...block.rows];
        let end = rows.findIndex(row => row.getBoundingClientRect().bottom > bottom);
        if (end <= 0) return;
        // Back up to a complete group of vertically merged cells.
        for (let i = end - 1; i >= 0; i--)
            if ([...rows[i].cells].some(cell => i + cell.rowSpan > end)) end = i;
        const headers = rows.findIndex(row => !row.classList.contains("ld-header"));
        if (headers < 0 || end <= headers) return;
        const tail = block.cloneNode(false);
        for (const col of block.querySelectorAll(":scope > colgroup")) tail.append(col.cloneNode(true));
        for (const row of rows.slice(0,headers)) {
            const copy = row.cloneNode(true);
            copy.inert = true;
            for (const node of copy.querySelectorAll("[data-ld],[data-review],[id],[contenteditable]")) {
                for (const key of ["data-ld","data-review","id","contenteditable"]) node.removeAttribute(key);
            }
            tail.append(copy);
        }
        tail.append(...rows.slice(end));
        return tail;
    }
    if (block.tagName !== "P") return;
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
    const range = document.createRange();
    let node;
    while ((node = walker.nextNode())) {
        range.selectNodeContents(node);
        if (range.getBoundingClientRect().bottom <= bottom) continue;
        let lo = 0, hi = node.length;
        while (lo < hi) {
            const mid = (lo + hi + 1) >> 1;
            range.setEnd(node, mid);
            if (range.getBoundingClientRect().bottom <= bottom) lo = mid;
            else hi = mid - 1;
        }
        if (!lo && node === block.querySelector("span")?.firstChild) return;
        range.selectNodeContents(block);
        range.setEnd(node, lo);
        if (!range.toString().length) return;
        const tail = block.cloneNode(false);
        range.selectNodeContents(block);
        range.setStart(node, lo);
        tail.append(range.extractContents());
        tail.style.textIndent = "0";
        tail.style.marginTop = "0";
        return tail;
    }
}

function paginate(page) {
    // Preserve explicit page/section breaks. Reflow ordinary prose and long tables.
    const height = parseFloat(getComputedStyle(page).minHeight);
    if (!height || page.getBoundingClientRect().height <= height + 1) return;
    const articles = [...page.querySelectorAll(":scope > article")];
    if (articles.length !== 1 || parseInt(articles[0].style.columnCount) > 1) return;
    let article = articles[0];
    const notes = [...page.querySelectorAll(":scope > ol")];
    notes.forEach(list => list.remove());
    const blocks = [...article.children].reverse();
    article.replaceChildren();
    const template = page.cloneNode(true);
    let count = 0;
    while (blocks.length) {
        const block = blocks.pop();
        article.append(block);
        const overflow = page.getBoundingClientRect().height - height;
        if (overflow <= 1) continue;
        const keepLines = article.childElementCount > 1 && block.classList.contains("ld-keep-lines");
        const tail = !keepLines && splitBlock(block, block.getBoundingClientRect().bottom - overflow);
        if (tail) blocks.push(tail);
        else if (article.childElementCount > 1) {
            block.remove();
            blocks.push(block);
            // Move a heading with its following block, but never create an
            // empty page if a keep chain itself is longer than the paper.
            let from = article.lastElementChild;
            while (from?.classList.contains("ld-keep-next")) from = from.previousElementSibling;
            while (from && article.lastElementChild !== from) {
                blocks.push(article.lastElementChild);
                article.lastElementChild.remove();
            }
        } // Keep indivisible oversize objects intact, on a taller page.
        if (!blocks.length) break;
        if (++count > 2000) throw Error("Too many pages");
        const next = template.cloneNode(true);
        page.after(next);
        page = next;
        article = page.querySelector(":scope > article");
    }
    article.after(...notes);
}

const load = isWord ? JSZip.loadAsync.bind(JSZip) : null;
let editingArchive;

// A whole inserted/deleted paragraph carries two changes: the text and
// the paragraph mark. Don't leave a blank line in original or clean output.
function omittedParagraph(p, mode) {
    if (mode === "markup" || p.parentElement?.localName !== "body" || p.children.length !== 2) return false;
    const kind = mode === "original" ? "ins" : "del";
    const [props, body] = p.children;
    if (props.localName !== "pPr" || body.localName !== kind) return false;
    const style = [...props.children].find(el => el.localName === "rPr");
    return !!style && [...style.children].some(el => el.localName === kind) &&
        ![...props.children].some(el => el.localName === "sectPr");
}

// Project cached results and legacy inline characters for display only.
// Never evaluate instructions or replace the original field definitions.
function displayWordControls(xml) {
    const ns = xml.documentElement.namespaceURI;
    let changed = false;
    // docx-preview reads val for tblLayout, OOXML stores it in type.
    for (const layout of xml.getElementsByTagNameNS(ns,"tblLayout")) {
        const type = layout.getAttributeNS(ns,"type");
        if (type) {
            layout.setAttributeNS(ns,"w:val",type);
            changed = true;
        }
    }
    // In the reference renderer the minimum writing area still has cell
    // insets above and below it. CSS tr height already includes both.
    for (const height of xml.getElementsByTagNameNS(ns,"trHeight")) {
        const rule = height.getAttributeNS(ns,"hRule") || "atLeast";
        const min = Number(height.getAttributeNS(ns,"val"));
        if (rule !== "atLeast" || !(min > 0)) continue;
        const row = height.parentElement?.parentElement;
        const child = (el,key) => el && [...el.children].find(n => n.localName === key);
        const defaults = child(child(row?.parentElement,"tblPr"),"tblCellMar");
        let padding = 0;
        for (const cell of row?.children || []) {
            if (cell.localName !== "tc") continue;
            const margins = child(child(cell,"tcPr"),"tcMar");
            const inset = edge => {
                const m = child(margins,edge) || child(defaults,edge);
                return m?.getAttributeNS(ns,"type") === "dxa" ? Number(m.getAttributeNS(ns,"w")) || 0 : 0;
            };
            padding = Math.max(padding,inset("top") + inset("bottom"));
        }
        if (padding) {
            height.setAttributeNS(ns,"w:val",String(min + padding));
            changed = true;
        }
    }
    // An empty on/off element means enabled, including <w:tblHeader/>.
    for (const flag of xml.getElementsByTagNameNS(ns,"tblHeader")) {
        if (!flag.hasAttributeNS(ns,"val")) {
            flag.setAttributeNS(ns,"w:val","1");
            changed = true;
        }
    }
    for (const tag of ["fldSimple", "cr", "noBreakHyphen", "softHyphen"]) {
        for (const el of [...xml.getElementsByTagNameNS(ns,tag)]) {
            if (tag === "fldSimple") {
                if (el.parentElement?.localName !== "p") continue;
                el.replaceWith(...el.childNodes);
            } else {
                if (el.parentElement?.localName !== "r") continue;
                const replacement = xml.createElementNS(ns,tag === "cr" ? "w:br" : "w:t");
                if (tag !== "cr") replacement.textContent = tag === "noBreakHyphen" ? "\u2011" : "\u00ad";
                el.replaceWith(replacement);
            }
            changed = true;
        }
    }
    return changed;
}

// Work on docx-preview's transient model. Its experimental tabs run on a
// timer, after pagination and sometimes after a PDF snapshot. Keep a marker
// in each run instead so both renderers can measure the final fonts first.
function preparePaper(model) {
    const paragraphs = [];
    const styles = new Map((model.stylesPart?.styles || []).map(s => [s.id, s.paragraphProps]));
    const add = (node, cls) => node.className = [node.className,cls].filter(Boolean).join(" ");
    function visit(node, p) {
        if (node.type === "paragraph") {
            p = node;
            const style = styles.get(node.styleName);
            const spacing = node.lineSpacing;
            if (spacing?.line > 0 && spacing.lineRule === "atLeast")
                node.cssStyle["line-height"] = "max(1.15em," + spacing.line/20 + "pt)";
            if (spacing?.lineRule === "exact") {
                // A paragraph's invisible default-font strut can increase an
                // exact line box even when every visible run uses a smaller font.
                const runs = node.children.filter(c => c.type === "run");
                for (const key of ["font-size","font-family"]) {
                    const value = runs[0]?.cssStyle?.[key];
                    if (value && runs.every(r => r.cssStyle?.[key] === value)) node.cssStyle[key] = value;
                }
            }
            if (node.keepNext ?? style?.keepNext) add(node,"ld-keep-next");
            if (node.keepLines ?? style?.keepLines) add(node,"ld-keep-lines");
        } else if (node.type === "table" && node.cssStyle?.["table-layout"] === "fixed" &&
                   (!node.cssStyle.width || node.cssStyle.width === "auto") && node.columns?.length) {
            // CSS ignores fixed layout on auto-width tables. Use the authored
            // grid, otherwise cell padding redistributes the column widths.
            const widths = node.columns.map(c => parseFloat(c.width));
            if (widths.every(w => w > 0 && isFinite(w)))
                node.cssStyle.width = widths.reduce((sum,w) => sum + w, 0) + "pt";
        } else if (node.type === "row" && node.isHeader) {
            add(node,"ld-header");
        } else if (node.type === "tab" && p) {
            node.type = "bookmarkStart";
            node.name = token + "tab" + paragraphs.length;
            paragraphs.push(p);
        }
        for (const child of node.children || []) visit(child, p);
    }
    visit(model.documentPart.body);
    return paragraphs;
}

function paperTabs(surface, paragraphs) {
    const groups = new Map();
    const prefix = token + "tab";
    for (const tab of surface.querySelectorAll('span[id^="' + prefix + '"]')) {
        const p = tab.closest("p"), props = paragraphs[Number(tab.id.slice(prefix.length))];
        tab.removeAttribute("id");
        tab.className = "docx-tab-stop";
        tab.textContent = "\u00a0"; // one UTF-16 unit, like the original tab
        if (!p || !props) continue;
        if (!groups.has(p)) {
            const stops = (props.tabs || []).map(t => ({...t, x:parseFloat(t.position) / .75}))
                .filter(t => t.style !== "clear" && t.style !== "bar" && isFinite(t.x)).sort((a,b) => a.x-b.x);
            groups.set(p,{p, stops, tabs:[]});
        }
        groups.get(p).tabs.push(tab);
    }
    return [...groups.values()];
}

function alignTabs(groups, spacing) {
    const step = parseFloat(spacing) / .75 || 48;
    // Read all first stops, then write their widths together, and so on.
    // The stop origin is the text area, before the paragraph's left indent.
    for (let i = 0; groups.length; i++) {
        const widths = [];
        for (const {p, tabs, stops} of groups) {
            const tab = tabs[i], box = p.getBoundingClientRect();
            const left = box.left - parseFloat(getComputedStyle(p).marginLeft);
            const x = tab.getBoundingClientRect().left - left;
            const stop = stops.find(t => t.x > x + .5);
            let target = stop?.x ?? (Math.floor((x + .5) / step) + 1) * step;
            if (["right","end","center","decimal"].includes(stop?.style)) {
                const range = document.createRange();
                range.selectNodeContents(p);
                range.setStartAfter(tab);
                if (tabs[i+1]) range.setEndBefore(tabs[i+1]);
                if (stop.style === "decimal") {
                    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
                    for (let n; (n = walker.nextNode()); ) {
                        const at = n.data.indexOf(".");
                        if (at >= 0 && range.isPointInRange(n,at)) { range.setEnd(n,at); break; }
                    }
                }
                target -= range.getBoundingClientRect().width / (stop.style === "center" ? 2 : 1);
            }
            widths.push([tab,Math.max(0,Math.min(target,box.right-left-.25)-x),stop?.leader]);
        }
        for (const [tab,width,leader] of widths) {
            tab.style.width = width + "px";
            if (leader) tab.dataset.leader = leader;
        }
        groups = groups.filter(g => g.tabs.length > i+1);
    }
}

async function wordPages(bytes, live = null, surface = root, styles = document.createElement("div")) {
    const mode = live?.mode || (typeof reviewMode === "string" ? reviewMode : "final");
    JSZip.loadAsync = async input => {
        // Reuse image, font and style parts during repagination. Only the
        // main XML changes; the archive in this world never goes to disk.
        if (live && editingArchive) {
            markParagraphs(editingArchive, live);
            return editingArchive;
        }
        const zip = await load(input);
        if (live) {
            markParagraphs(zip, live);
            editingArchive = zip;
        }
        if (!live && zip.file("word/document.xml")) {
            const part = zip.file("word/document.xml");
            const xml = new DOMParser().parseFromString(await part.async("string"),"application/xml");
            const ns = xml.documentElement.namespaceURI;
            const paragraphs = [...xml.getElementsByTagNameNS(ns,"p")].filter(p => omittedParagraph(p,mode));
            if (displayWordControls(xml) || paragraphs.length) {
                for (const p of paragraphs) p.remove();
                zip.file(part.name,new XMLSerializer().serializeToString(xml));
            }
        }
        const numbering = zip.file("word/numbering.xml");
        if (numbering) {
            // Windows Symbol and Wingdings use private-use codes for common bullets.
            const xml = await numbering.async("string");
            zip.file(numbering.name, xml.replaceAll("\uF0B7", "•").replaceAll("\uF0A7", "▪")
                .replaceAll("\uF0D8", "➢").replaceAll("\uF0FC", "✓"));
        }
        for (const file of zip.file(/^word\/(header|footer)\d*\.xml$/i)) {
            const xml = await file.async("string");
            if (/\b(PAGE|NUMPAGES)\b/i.test(xml)) zip.file(file.name, pageFields(xml));
        }
        return zip;
    };
    if (!live) document.head.append(styles);
    const options = {
        renderChanges:true, inWrapper:false, useBase64URL:!!live, renderAltChunks:false, ignoreLastRenderedPageBreak:true
    };
    const model = await docx.parseAsync(bytes, options);
    const paragraphs = preparePaper(model);
    for (const node of await docx.renderDocument(model, options))
        (node.nodeName === "STYLE" ? styles : surface).append(node);
    for (const node of surface.querySelectorAll("del,ins")) {
        const deleted = node.localName === "del";
        if (mode !== "markup") {
            if (deleted === (mode === "final")) node.remove();
            else node.replaceWith(...node.childNodes);
        } else if (live && deleted && !node.querySelector("img,svg,table")) {
            // Redline glyphs should never become editable characters. WebKit
            // selection offsets and the Swift model both count final text.
            node.dataset.old = node.textContent;
            node.replaceChildren();
            node.contentEditable = "false";
            node.setAttribute("aria-label","删除 " + node.dataset.old);
        }
    }
    const tabs = paperTabs(surface, paragraphs);
    if (live) bindParagraphs(surface, live);
    surface.querySelectorAll("a").forEach(a => a.removeAttribute("href"));
    const headingClasses = new Map();
    for (const style of model.stylesPart?.styles || []) {
        const level = style.paragraphProps?.outlineLevel ?? (+/^(?:heading|标题)\s*([1-9])$/i.exec(style.name)?.[1] - 1);
        if (level >= 0 && level < 9 && style.cssName) headingClasses.set(style.cssName, level);
    }
    await ready();
    alignTabs(tabs, model.settingsPart?.settings?.defaultTabStop);
    for (const page of surface.querySelectorAll("section.docx")) paginate(page);
    const pages = [...surface.querySelectorAll("section.docx")];
    for (const [i, page] of pages.entries()) {
        for (const el of page.querySelectorAll("header span, footer span")) {
            if (el.childElementCount === 0 && el.textContent.includes(token))
                el.textContent = el.textContent.replace(token+"PAGE"+"_", i+1).replace(token+"NUMPAGES"+"_", pages.length);
        }
    }
    return pages.map(page => {
        const {y, width, height} = page.getBoundingClientRect();
        const headings = [];
        for (const p of page.querySelectorAll("article p[class]")) {
            for (const name of p.classList) {
                const level = headingClasses.get(name) ?? (+/^docx_(?:heading|标题)-?([1-9])$/i.exec(name)?.[1] - 1);
                if (level >= 0 && p.textContent.trim()) {
                    headings.push({level, title:p.textContent.trim(), top:p.getBoundingClientRect().top - y});
                    break;
                }
            }
        }
        // Only the distinct source characters are needed for PDF font maps.
        const characters = live ? "" : pageCharacters(page);
        return {y, width, height, headings, characters};
    });
}

// Uint8Array.from(string, callback) iterates the entire archive as characters.
function decodeArchive(value) {
    if (Uint8Array.fromBase64) return Uint8Array.fromBase64(value);
    const raw = atob(value), bytes = new Uint8Array(raw.length);
    for (let i=0;i<raw.length;i++) bytes[i]=raw.charCodeAt(i);
    return bytes;
}
const bytes = decodeArchive(input);
if (typeof editing !== "undefined") return isWord ? await startEditing(editing) : await startSlideEditor(editing,bytes);
if (isWord) return await wordPages(bytes);
const deck = await Slides.loadPresentation(bytes);
const slides = Slides.getSlides(deck);
globalThis.drawSlide = i => showSlide(deck, slides[i]);
return slides.length;
