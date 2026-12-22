// Loaded only in WebKit's isolated client world. The bookmark exists exclusively
// in the renderer's copy. A paragraph must match both its XML index and text.
function markParagraphs(zip, live) {
    const xml = new DOMParser().parseFromString(live.xml, "application/xml");
    const ns = xml.documentElement.namespaceURI;
    const body = xml.getElementsByTagNameNS(ns, "body")[0];
    let index = 0, bookmark = 0;
    function walk(node) {
        if (node.localName === "p") {
            const i = index++;
            if (omittedParagraph(node,live.mode)) { node.remove(); return; }

            function marker(suffix) {
                const mark = xml.createElementNS(ns, "w:bookmarkStart");
                mark.setAttributeNS(ns, "w:name", token + i + suffix);
                mark.setAttributeNS(ns, "w:id", String(1000000 + bookmark++));
                return mark;
            }
            // Split the renderer's copy at exactly the XML boundaries selected
            // by Swift. Work backwards so earlier offsets stay valid.
            const parts = live.regions[i];
            if (parts && live.mode !== "original") {
                const nodes = [...node.children];
                function split(run, at) {
                    const children = [...run.children].filter(c => c.localName !== "rPr");
                    if (at < 0 || at >= children.length) return;
                    const tail = run.cloneNode(false);
                    for (const c of [...run.children]) if (c.localName === "rPr") tail.append(c.cloneNode(true));
                    tail.append(...children.slice(at));
                    run.after(tail);
                    return tail;
                }
                for (let k = parts.length - 1; k >= 0; k--) {
                    const [first,lo,last,hi] = parts[k];
                    split(nodes[last],hi);
                    nodes[last].after(marker("_"+k+"_end"));
                    const start = lo ? split(nodes[first],lo) : nodes[first];
                    start?.before(marker("_"+k));
                }
            }
            node.append(marker(""));
        } else {
            for (const child of [...node.children]) walk(child);
        }
    }
    walk(body);
    displayWordControls(xml);
    if (index !== live.lines.length) throw Error("Paragraph count mismatch");
    zip.file(live.path, new XMLSerializer().serializeToString(xml));
}

// Only a renderer-owned spacer stands for a tab, never actual spaces.
function paragraphText(p) {
    if (!p.querySelector(".docx-tab-stop")) return p.textContent;
    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    let text = "";
    for (let n; (n = walker.nextNode()); )
        text += n.parentElement.classList.contains("docx-tab-stop") && /^[\u2003\xa0]$/.test(n.data) ? "\t" : n.data;
    return text;
}

function bindParagraphs(surface, live) {
    const marks = new Map();
    for (const mark of surface.querySelectorAll("article span[id]")) {
        if (mark.id.startsWith(token)) marks.set(mark.id.slice(token.length),mark);
    }
    for (const [key,mark] of marks) {
        const [index, part, suffix] = key.split("_");
        const i = Number(index), p = mark.closest("p");
        if (!p || suffix) continue;
        p.dataset.review = index;
        if (live.mode === "original" || live.lines[i] == null) continue;
        let host = p, expected = live.lines[i];
        if (part != null) {
            const end = marks.get(key+"_end");
            if (!end || end.parentNode !== mark.parentNode ||
                !(mark.compareDocumentPosition(end) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
            const [, , , , start, stop] = live.regions[i][+part];
            host = document.createElement("span");
            host.dataset.part = part;
            host.dataset.start = start;
            host.dataset.length = stop - start;
            expected = expected.slice(start,stop);
            mark.before(host);
            while (mark.nextSibling !== end) host.append(mark.nextSibling);
        } else if (live.regions[i]) continue;
        const breaks = [...host.querySelectorAll("br")];
        const separators = breaks.map(br => {
            const text = document.createTextNode("\u2028");
            br.replaceWith(text);
            return text;
        });
        if (paragraphText(host) !== expected) {
            separators.forEach((text,k) => text.replaceWith(breaks[k]));
            if (host !== p) host.replaceWith(...host.childNodes);
            continue;
        }
        for (const tab of host.querySelectorAll(".docx-tab-stop")) tab.contentEditable = "false";
        host.dataset.ld = index;
        host.contentEditable = "true";
        host.spellcheck = false;
        host.setAttribute("autocorrect", "off");
        host.setAttribute("aria-label", "Word 正文");
    }
    for (const mark of marks.values()) mark.remove();
}

async function startEditing(initial) {
    const send = (kind, data = {}) => webkit.messageHandlers.word.postMessage({kind, epoch, ...data});
    const style = document.createElement("style");
    style.textContent = [
        "body{background:#e5e5e8;padding:18px 0;color:black}",
        "section.docx{margin:0 auto 18px;background:white;box-shadow:0 1px 5px #0002}",
        "article [data-ld]{cursor:text;caret-color:#006c59;outline:none}",
        "article [data-ld]:empty:before{content:'\\200b'}",
        "article [data-ld]:focus{outline:none}",
        "article [data-ld]::selection,article [data-ld] *::selection{background:#9fded7}"
    ].join("\n");
    document.head.append(style);
    let surface = document.createElement("div"), styles = document.createElement("div");
    // WebKit pageZoom rounds glyph advances before wrapping. Scale the
    // finished paper instead, sizing the scroll area in display coordinates.
    const viewport = document.createElement("div");
    viewport.style.cssText = "position:relative;margin:0 auto;overflow:clip";
    root.append(viewport);
    let scale = initial.scale, paperWidth = 0;
    function zoom(next) {
        const ratio = next / scale;
        scale = next;
        if (!paperWidth) return;
        const y = scrollY, x = scrollX;
        viewport.style.width = Math.ceil(paperWidth * scale) + "px";
        viewport.style.height = Math.ceil(surface.offsetHeight * scale) + "px";
        surface.style.transform = "scale(" + scale + ")";
        scrollTo(x * ratio, y * ratio);
        visiblePage();
    }
    let epoch = initial.epoch, lines = [], composing = false, hint = null, timer, serial = 0;
    let pending = null, running = false, currentPage = 0, findKey = "", hit = -1;
    let dragging = false;
    document.addEventListener("mousedown", e => {
        dragging = true;
        if (!paragraph(e.target) && e.target.closest("article p")) send("readonly");
    });
    document.addEventListener("mouseup", () => { dragging = false; });
    addEventListener("blur", () => { dragging = false; });
    const fragments = i => [...surface.querySelectorAll('[data-ld="'+i+'"]')];
    const paragraph = node => (node?.nodeType === 1 ? node : node?.parentElement)?.closest("[data-ld]");
    function startOf(p) {
        let n = Number(p.dataset.start || 0);
        for (const part of fragments(p.dataset.ld)) {
            if (part.dataset.part !== p.dataset.part) continue;
            if (part === p) break;
            n += part.textContent.length;
        }
        return n;
    }
    function offset(p, node, at) {
        const range = document.createRange();
        range.setStart(p, 0);
        range.setEnd(node, at);
        return range.toString().length;
    }
    function selection() {
        const sel = getSelection();
        if (!sel.rangeCount) return null;
        const r = sel.getRangeAt(0), a = paragraph(r.startContainer), b = paragraph(r.endContainer);
        if (!a || !b || !surface.contains(a) || a.dataset.ld !== b.dataset.ld || a.dataset.part !== b.dataset.part) return null;
        return {i:+a.dataset.ld, start:startOf(a)+offset(a,r.startContainer,r.startOffset),
                end:startOf(b)+offset(b,r.endContainer,r.endOffset)};
    }
    function point(p, n) {
        const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
        for (let node; (node = walker.nextNode()); ) {
            if (n <= node.length) {
                const tab = node.parentElement;
                if (tab.classList.contains("docx-tab-stop"))
                    return [tab.parentNode, Array.prototype.indexOf.call(tab.parentNode.childNodes,tab) + (n ? 1 : 0)];
                return [node,n];
            }
            n -= node.length;
        }
        return [p, p.childNodes.length];
    }
    function locate(i, n) {
        const parts = fragments(i);
        let part, local = n;
        for (const p of parts) {
            if (part !== p.dataset.part) {
                part = p.dataset.part;
                local = n - Number(p.dataset.start);
            }
            if (local < 0) return null;
            if (local <= p.textContent.length) return [p, ...point(p,local)];
            local -= p.textContent.length;
        }
        return null;
    }
    function place(s, focus = true) {
        if (!s) return;
        const a = locate(s.i,s.start), b = locate(s.i,s.end);
        if (!a || !b || a[0].dataset.part !== b[0].dataset.part) return;
        if (focus) a[0].focus({preventScroll:true});
        getSelection().setBaseAndExtent(a[1],a[2],b[1],b[2]);
        const rect = getSelection().getRangeAt(0).getBoundingClientRect();
        if (focus && rect.height && (rect.top < 0 || rect.bottom > innerHeight))
            scrollBy(0, rect.top - innerHeight/2);
    }
    function reveal(i) {
        const p = surface.querySelector('p[data-review="'+i+'"]');
        surface.querySelectorAll("[data-focus-review]").forEach(node => node.removeAttribute("data-focus-review"));
        if (p) {
            p.dataset.focusReview = "";
            p.scrollIntoView({block:"center"});
            setTimeout(()=>p.removeAttribute("data-focus-review"),3000);
        }
    }
    function highlights(data) {
        if (!CSS.highlights || !globalThis.Highlight) return;
        CSS.highlights.delete("cofficeComments");
        if (data.mode !== "markup" || !data.comments?.length) return;
        const marks = new Highlight();
        for (const s of data.comments) {
            const a = locate(s.i,s.start), b = locate(s.i,s.end);
            if (!a || !b || a[0].dataset.part != null) continue;
            const range = document.createRange();
            range.setStart(a[1],a[2]); range.setEnd(b[1],b[2]);
            marks.add(range);
        }
        CSS.highlights.set("cofficeComments",marks);
    }
    function visiblePage() {
        const pages = [...surface.querySelectorAll("section.docx")];
        const n = pages.findIndex(p => p.getBoundingClientRect().bottom > innerHeight * 0.35);
        const page = n < 0 ? pages.length : n + 1;
        if (page && page !== currentPage) { currentPage = page; send("page",{page}); }
    }
    addEventListener("scroll", visiblePage, {passive:true});
    function go(page) {
        const p = surface.querySelectorAll("section.docx")[page-1];
        if (p) scrollBy(0,p.getBoundingClientRect().top - 16);
    }
    function changed(i, start, end, insert, through = i, part = null) {
        const old = lines[i], last = lines[through];
        const replacement = (old.slice(0,start)+insert+last.slice(end)).split("\n");
        send("edit",{i,through,start,end,insert,old,last});
        lines.splice(i,through-i+1,...replacement);
        if (part != null) {
            for (const host of fragments(i)) {
                if (host.dataset.part == null) continue;
                const delta = insert.length - (end-start);
                if (+host.dataset.part > +part) host.dataset.start = +host.dataset.start + delta;
                if (host.dataset.part === part) host.dataset.length = +host.dataset.length + delta;
            }
        }
        serial++;
        hint = null;
        findKey = "";
        clearTimeout(timer);
        timer = setTimeout(() => { if (!composing) send("refresh",{serial}); }, 480);
    }
    function commit(p) {
        if (!p || !surface.contains(p) || composing) return;
        const i = +p.dataset.ld, old = lines[i];
        const group = fragments(i).filter(q => q.dataset.part === p.dataset.part);
        const at = Number(p.dataset.start || 0);
        const rawText = group.map(paragraphText).join("");
        // Each protected boundary occupies one position in the private map.
        // A different region may contain identical text, so constrain diffing.
        const previous = p.dataset.part == null ? old : old.slice(at, at + Number(p.dataset.length));
        const raw = p.dataset.part == null ? rawText : old.slice(0,at) + rawText + old.slice(at + previous.length);
        if (raw === old) return;
        // Respect the actual selection when adjacent runs contain repeated text.
        let start = 0, tail = 0;
        if (hint?.i === i && hint.start >= at && hint.end <= at+previous.length && raw.length >= old.length - hint.end + hint.start &&
            raw.startsWith(old.slice(0,hint.start)) && raw.endsWith(old.slice(hint.end))) {
            start = hint.start; tail = old.length - hint.end;
        } else {
            start = at;
            tail = old.length - at - previous.length;
            while (start < Math.min(old.length, raw.length)-tail && old[start] === raw[start]) start++;
            if (start && /[\uD800-\uDBFF]/.test(old[start-1])) start--;
            while (tail < Math.min(old.length, raw.length)-start && old[old.length-tail-1] === raw[raw.length-tail-1]) tail++;
            if (tail && /[\uDC00-\uDFFF]/.test(old[old.length-tail])) tail--;
        }
        const insert = raw.slice(start, raw.length-tail);
        changed(i,start,old.length-tail,insert,i,p.dataset.part);
    }
    function shift(after, by) {
        for (const p of surface.querySelectorAll("[data-ld]"))
            if (+p.dataset.ld > after) p.dataset.ld = String(+p.dataset.ld + by);
    }
    function paste(value) {
        const s = selection();
        if (!s) return;
        const range = getSelection().getRangeAt(0);
        if (paragraph(range.startContainer) !== paragraph(range.endContainer)) {
            send("warn", {reason:"range"});
            return;
        }
        const p = paragraph(range.startContainer), pieces = value.split("\n");
        if (pieces.length > 1 && p.dataset.part != null) { send("warn",{reason:"object"}); return; }
        if (pieces.length > 5000) { send("warn"); return; }
        range.deleteContents();
        const node = document.createTextNode(pieces[0]);
        range.insertNode(node);
        if (pieces.length > 1) {
            const tail = document.createRange();
            tail.selectNodeContents(p);
            tail.setStartAfter(node);
            const rest = tail.extractContents();
            shift(s.i,pieces.length-1);
            let previous = p;
            for (let k=1; k<pieces.length; k++) {
                const next = p.cloneNode(false);
                next.dataset.ld = String(s.i+k);
                next.textContent = pieces[k];
                previous.after(next);
                previous = next;
            }
            previous.append(rest);
            for (const part of fragments(s.i)) {
                if (part !== p && (p.compareDocumentPosition(part) & Node.DOCUMENT_POSITION_FOLLOWING))
                    part.dataset.ld = previous.dataset.ld;
            }
        }
        changed(s.i,s.start,s.end,value,s.i,p.dataset.part);
        const n = pieces.at(-1).length + (pieces.length === 1 ? s.start : 0);
        place({i:s.i+pieces.length-1,start:n,end:n});
    }
    document.addEventListener("paste", e => {
        if (!paragraph(e.target)) return;
        e.preventDefault();
        const value = e.clipboardData?.getData("text/plain");
        if (value) paste(value.replace(/\r\n?/g,"\n"));
    });
    document.addEventListener("drop", e=>e.preventDefault());
    document.addEventListener("compositionstart", () => { composing = true; serial++; hint = selection(); });
    document.addEventListener("compositionend", e => { composing = false; commit(paragraph(e.target)); });
    document.addEventListener("beforeinput", e => {
        const p = paragraph(e.target);
        if (!p || composing || e.isComposing) return;
        const s = selection();
        hint = s;
        if (!s) { e.preventDefault(); send("warn",{reason:"range"}); return; }
        if (["insertParagraph","insertLineBreak"].includes(e.inputType)) {
            e.preventDefault(); paste("\n");
        } else if (e.inputType.startsWith("format") || e.inputType.startsWith("history") ||
                   ["insertFromDrop","insertFromPaste"].includes(e.inputType)) e.preventDefault();
    });
    document.addEventListener("input", e => { if (!e.isComposing) commit(paragraph(e.target)); });
    document.addEventListener("keydown", e => {
        if (composing || e.isComposing) return;
        if (e.metaKey && e.key.toLowerCase()==="z") {
            e.preventDefault(); send(e.shiftKey ? "redo" : "undo"); return;
        }
        const s = selection();
        if (!s || s.start !== s.end || e.shiftKey || e.metaKey || e.altKey) return;
        const p = paragraph(getSelection().anchorNode);
        const back = ["ArrowLeft","Backspace","ArrowUp"].includes(e.key);
        const forward = ["ArrowRight","Delete","ArrowDown"].includes(e.key);
        if (!back && !forward) return;
        const partStart = startOf(p);
        if (e.key === "ArrowUp" || e.key === "ArrowDown") {
            const rect = getSelection().getRangeAt(0).getBoundingClientRect();
            const box = p.getBoundingClientRect();
            if (rect.height && (back ? rect.top-box.top : box.bottom-rect.bottom) > rect.height*0.8) return;
        } else if (back ? s.start !== partStart : s.end !== partStart+p.textContent.length) return;
        const all = [...surface.querySelectorAll("[data-ld]")], other = all[all.indexOf(p)+(back?-1:1)];
        if (!other) {
            if (p.dataset.part != null && !e.key.startsWith("Arrow")) e.preventDefault();
            return;
        }
        e.preventDefault();
        if (e.key.startsWith("Arrow")) {
            other.focus({preventScroll:true});
            const n = back ? other.textContent.length : 0;
            getSelection().collapse(...point(other,n));
            other.scrollIntoView({block:"nearest"});
            return;
        }
        const a = back ? other : p, b = back ? p : other, i = +a.dataset.ld;
        if ((a.dataset.part != null || b.dataset.part != null) &&
            (a.dataset.ld !== b.dataset.ld || a.dataset.part !== b.dataset.part)) {
            send("warn",{reason:"object"});
            return;
        }
        if (+b.dataset.ld === i) {
            const n = back ? other.textContent.length : 0;
            other.focus(); getSelection().collapse(...point(other,n));
            document.execCommand(back ? "delete" : "forwardDelete");
        } else if (+b.dataset.ld === i+1 && a.nextElementSibling === b &&
                   a.closest("td") === b.closest("td")) {
            const n = lines[i].length;
            a.append(...b.childNodes);
            b.remove();
            for (const q of fragments(i+1)) q.dataset.ld = String(i);
            shift(i+1,-1);
            changed(i,n,0,"",i+1);
            place({i,start:n,end:n});
        }
    });
    document.addEventListener("selectionchange", () => {
        if (composing) return;
        const s = selection();
        send("selection",s && s.end > s.start ? s : {});
    });
    function find(query, direction) {
        const hits = [];
        if (query) for (const p of surface.querySelectorAll("p")) {
            if (p.closest("tr[inert]")) continue;
            const str = p.textContent.toLocaleLowerCase(), q = query.toLocaleLowerCase();
            let i = 0;
            while ((i=str.indexOf(q,i)) >= 0) { hits.push([p,i]); i += q.length; }
        }
        if (hits.length) {
            hit = (query === findKey ? hit+direction+hits.length : direction>0?0:hits.length-1)%hits.length;
            const [p,i] = hits[hit];
            const range = document.createRange();
            range.setStart(...point(p,i)); range.setEnd(...point(p,i+query.length));
            const highlights = CSS.highlights;
            if (highlights) highlights.set("ldfind",new Highlight(range));
            p.scrollIntoView({block:"center"});
        } else { CSS.highlights?.delete("ldfind"); hit = -1; }
        findKey = query;
        send("found",{count:hits.length, position:hit+1,query});
    }
    style.textContent += "::highlight(ldfind){background:#ffe08a;color:black}";
    async function display(data) {
        // Typeset off-screen and swap only if the user hasn't typed since.
        // Explicit undo/format requests supersede in-flight background layouts.
        if (data.force) {
            clearTimeout(timer);
            surface.inert = true;
            epoch = data.epoch;
            serial = 0;
        } else if (data.serial !== serial || data.epoch !== epoch || composing) return;
        pending = data;
        if (running) return;
        running = true;
        try {
            while (pending) {
                const task = pending;
                pending = null;
                const stage = document.createElement("div"), css = document.createElement("div");
                stage.style.cssText = "position:absolute;top:0;width:1280px;visibility:hidden;pointer-events:none";
                root.append(stage); document.head.append(css);
                try {
                    const pages = await wordPages(bytes,task,stage,css);
                    if (pending || task.epoch !== epoch || (!task.force && (serial !== task.serial || composing))) continue;
                    if (!pages.length) throw Error("No pages");
                    if (dragging && !task.force) {
                        clearTimeout(timer);
                        timer = setTimeout(() => { if (!composing) send("refresh",{serial}); }, 480);
                        continue;
                    }
                    const focus = surface.contains(document.activeElement);
                    const target = task.caret || selection();
                    const x = scrollX, y = scrollY;
                    styles.remove(); surface.remove();
                    surface = stage; styles = css;
                    paperWidth = Math.max(...pages.map(p => p.width));
                    surface.style.cssText = "display:flow-root;transform-origin:0 0;width:" + paperWidth + "px";
                    viewport.append(surface);
                    zoom(scale);
                    lines = task.lines;
                    highlights(task);
                    scrollTo(x,y);
                    if (target && (focus || task.caret)) place(target);
                    if (findKey) {
                        hit--;
                        find(findKey,1);
                    }
                    currentPage = 0;
                    send("pages",{count:pages.length,width:pages[0].width,height:pages[0].height,
                        headings:pages.flatMap((p,k)=>p.headings.map(h=>({...h,page:k+1})))});
                    visiblePage();
                } finally {
                    if (stage !== surface) { stage.remove(); css.remove(); }
                }
            }
        } finally { running = false; surface.inert = false; }
    }
    globalThis.wordPage = {display,zoom,go,find,place,selection,reveal};
    await display(initial);
    return true;
}
