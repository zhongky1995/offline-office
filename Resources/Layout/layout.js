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
section.docx {margin:0 0 12px; width:595pt; min-height:842pt; padding:72pt; box-shadow:none}
section.docx > * {flex-shrink:0}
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

async function showSlide(deck, slide, target = root) {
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
    target.replaceChildren(document.importNode(svg, true));
    const page = target.firstElementChild;
    const { width, height } = page.viewBox.baseVal;
    page.style.width = width + "px";
    page.style.height = height + "px";
    await ready();
    return { y: 0, width, height };
}

// Resolve page fields in the preview copy, including fields with a cached number.
const token = "__ld_" + Math.random().toString(36).slice(2) + "_";
function pageFields(xml) {
    const doc = new DOMParser().parseFromString(xml, "application/xml");
    const w = doc.documentElement.namespaceURI;
    const field = code => /^\s*(PAGE|NUMPAGES)\b/i.exec(code)?.[1].toUpperCase();
    function number(code) {
        const run = doc.createElementNS(w, "w:r"), text = doc.createElementNS(w, "w:t");
        text.textContent = token + code + "_";
        run.append(text);
        return run;
    }
    for (const simple of [...doc.getElementsByTagNameNS(w, "fldSimple")]) {
        const code = field(simple.getAttributeNS(w, "instr"));
        if (code) simple.replaceWith(number(code));
    }
    for (const p of doc.getElementsByTagNameNS(w, "p")) {
        let runs = [], instruction = "", depth = 0;
        for (const run of [...p.children]) {
            const type = run.getElementsByTagNameNS(w, "fldChar")[0]?.getAttributeNS(w, "fldCharType");
            if (type === "begin") depth++;
            if (!depth) continue;
            runs.push(run);
            instruction += run.getElementsByTagNameNS(w, "instrText")[0]?.textContent || "";
            if (type === "end" && --depth === 0) {
                const code = field(instruction);
                if (code) {
                    runs[0].before(number(code));
                    runs.forEach(r => r.remove());
                }
                runs = [];
                instruction = "";
            }
        }
    }
    return new XMLSerializer().serializeToString(doc);
}

// Split at a row or line boundary while retaining the original spans and run styles.
function splitBlock(block, bottom) {
    if (block.tagName === "TABLE") {
        const rows = [...block.rows];
        const end = rows.findIndex(row => row.getBoundingClientRect().bottom > bottom);
        if (end <= 0) return;
        const tail = block.cloneNode(false);
        for (const col of block.querySelectorAll(":scope > colgroup")) tail.append(col.cloneNode(true));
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
        const tail = splitBlock(block, block.getBoundingClientRect().bottom - overflow);
        if (tail) blocks.push(tail);
        else if (article.childElementCount > 1) {
            block.remove();
            blocks.push(block);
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

async function wordPages(bytes, live = null, surface = root, styles = document.createElement("div")) {
    const mode = live?.mode || (typeof reviewMode === "string" ? reviewMode : "markup");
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
        if (!live && mode !== "markup" && zip.file("word/document.xml")) {
            const part = zip.file("word/document.xml");
            const xml = new DOMParser().parseFromString(await part.async("string"),"application/xml");
            const ns = xml.documentElement.namespaceURI;
            const paragraphs = [...xml.getElementsByTagNameNS(ns,"p")].filter(p => omittedParagraph(p,mode));
            if (paragraphs.length) {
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
    const model = await docx.renderAsync(bytes, surface, styles, {
        renderChanges:true, inWrapper:false, useBase64URL:!!live, experimental:true, renderAltChunks:false, ignoreLastRenderedPageBreak:true
    });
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
    if (live) bindParagraphs(surface, live);
    surface.querySelectorAll("a").forEach(a => a.removeAttribute("href"));
    const headingClasses = new Map();
    for (const style of model.stylesPart?.styles || []) {
        const level = style.paragraphProps?.outlineLevel ?? (+/^(?:heading|标题)\s*([1-9])$/i.exec(style.name)?.[1] - 1);
        if (level >= 0 && level < 9 && style.cssName) headingClasses.set(style.cssName, level);
    }
    await ready();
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
        return {y, width, height, headings};
    });
}

const bytes = Uint8Array.from(atob(input), c => c.charCodeAt(0));
if (typeof editing !== "undefined") return isWord ? await startEditing(editing) : await startSlideEditor(editing,bytes);
if (isWord) return await wordPages(bytes);
const deck = await Slides.loadPresentation(bytes);
const slides = Slides.getSlides(deck);
globalThis.drawSlide = i => showSlide(deck, slides[i]);
return slides.length;
