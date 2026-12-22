// Loaded only in WebKit's isolated client world. The bookmark exists exclusively
// in the renderer's copy. A paragraph must match both its XML index and text.
function markParagraphs(zip, live) {
    const xml = new DOMParser().parseFromString(live.xml, "application/xml");
    const ns = xml.documentElement.namespaceURI;
    const body = xml.getElementsByTagNameNS(ns, "body")[0];
    let index = 0;
    function walk(node) {
        if (node.localName === "p") {
            const i = index++;
            if (omittedParagraph(node,live.mode)) { node.remove(); return; }

            const mark = xml.createElementNS(ns, "w:bookmarkStart");
            mark.setAttributeNS(ns, "w:name", token + i);
            mark.setAttributeNS(ns, "w:id", String(1000000 + i));
            node.append(mark);
        } else {
            for (const child of [...node.children]) walk(child);
        }
    }
    walk(body);
    if (index !== live.lines.length) throw Error("Paragraph count mismatch");
    zip.file(live.path, new XMLSerializer().serializeToString(xml));
}

// docx-preview positions a tab by replacing its em space with a nonbreaking
// space after layout. Only that span stands for a tab, never actual spaces.
function paragraphText(p) {
    if (!p.querySelector(".docx-tab-stop")) return p.textContent;
    const walker = document.createTreeWalker(p, NodeFilter.SHOW_TEXT);
    let text = "";
    for (let n; (n = walker.nextNode()); )
        text += n.parentElement.classList.contains("docx-tab-stop") && /^[\u2003\xa0]$/.test(n.data) ? "\t" : n.data;
    return text;
}

function bindParagraphs(surface, live) {
    for (const mark of surface.querySelectorAll("article span[id]")) {
        if (!mark.id.startsWith(token)) continue;
        const i = Number(mark.id.slice(token.length)), p = mark.closest("p");
        mark.remove();
        if (!p) continue;
        p.dataset.review = String(i);
        if (live.mode === "original" || live.lines[i] == null) continue;
        // Keep soft breaks in textContent so Range and the XML model agree.
        const breaks = [...p.querySelectorAll("br")];
        const separators = breaks.map(br => {
            const text = document.createTextNode("\u2028");
            br.replaceWith(text);
            return text;
        });
        if (paragraphText(p) !== live.lines[i]) {
            separators.forEach((text,k) => text.replaceWith(breaks[k]));
            continue;
        }
        for (const tab of p.querySelectorAll(".docx-tab-stop")) tab.contentEditable = "false";
        p.dataset.ld = String(i);
        p.contentEditable = "true";
        p.spellcheck = false;
        p.setAttribute("autocorrect", "off");
        p.setAttribute("aria-label", "Word 正文");
    }
}

async function startEditing(initial) {
    const send = (kind, data = {}) => webkit.messageHandlers.word.postMessage({kind, epoch, ...data});
    const style = document.createElement("style");
    style.textContent = [
        "body{background:#e5e5e8;padding:18px 0;color:black}",
        "section.docx{margin:0 auto 18px;background:white;box-shadow:0 1px 5px #0002}",
        "article p[data-ld]{cursor:text;caret-color:#006c59;outline:none;white-space:pre-wrap;overflow-wrap:anywhere}",
        "article p[data-ld]:empty:before{content:'\\200b'}",
        "article p[data-ld]:focus{outline:none}",
        "article p[data-ld]::selection,article p[data-ld] *::selection{background:#9fded7}"
    ].join("\n");
    document.head.append(style);
    let surface = document.createElement("div"), styles = document.createElement("div");
    let epoch = initial.epoch, lines = [], composing = false, hint = null, timer, serial = 0;
    let pending = null, running = false, currentPage = 0, findKey = "", hit = -1;
    let dragging = false;
    document.addEventListener("mousedown", e => {
        dragging = true;
        if (e.target.closest("article p:not([data-ld])")) send("readonly");
    });
    document.addEventListener("mouseup", () => { dragging = false; });
    addEventListener("blur", () => { dragging = false; });
    const fragments = i => [...surface.querySelectorAll('p[data-ld="'+i+'"]')];
    const paragraph = node => (node?.nodeType === 1 ? node : node?.parentElement)?.closest("p[data-ld]");
    function startOf(p) {
        let n = 0;
        for (const part of fragments(p.dataset.ld)) {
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
        if (!a || !b || !surface.contains(a) || a.dataset.ld !== b.dataset.ld) return null;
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
        for (const p of parts) {
            if (n <= p.textContent.length) return [p, ...point(p,n)];
            n -= p.textContent.length;
        }
        return null;
    }
    function place(s, focus = true) {
        if (!s) return;
        const a = locate(s.i,s.start), b = locate(s.i,s.end);
        if (!a || !b) return;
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
            if (!a || !b) continue;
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
    function changed(i, start, end, insert, through = i) {
        const old = lines[i], last = lines[through];
        const replacement = (old.slice(0,start)+insert+last.slice(end)).split("\n");
        send("edit",{i,through,start,end,insert,old,last});
        lines.splice(i,through-i+1,...replacement);
        serial++;
        hint = null;
        findKey = "";
        clearTimeout(timer);
        timer = setTimeout(() => { if (!composing) send("refresh",{serial}); }, 480);
    }
    function commit(p) {
        if (!p || !surface.contains(p) || composing) return;
        const i = +p.dataset.ld, old = lines[i];
        const raw = fragments(i).map(paragraphText).join("");
        if (raw === old) return;
        // Respect the actual selection when adjacent runs contain repeated text.
        let start = 0, tail = 0;
        if (hint?.i === i && raw.length >= old.length - hint.end + hint.start &&
            raw.startsWith(old.slice(0,hint.start)) && raw.endsWith(old.slice(hint.end))) {
            start = hint.start; tail = old.length - hint.end;
        } else {
            while (start < Math.min(old.length, raw.length) && old[start] === raw[start]) start++;
            if (start && /[\uD800-\uDBFF]/.test(old[start-1])) start--;
            while (tail < Math.min(old.length, raw.length)-start && old[old.length-tail-1] === raw[raw.length-tail-1]) tail++;
            if (tail && /[\uDC00-\uDFFF]/.test(old[old.length-tail])) tail--;
        }
        const insert = raw.slice(start, raw.length-tail);
        changed(i,start,old.length-tail,insert);
    }
    function shift(after, by) {
        for (const p of surface.querySelectorAll("p[data-ld]"))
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
        changed(s.i,s.start,s.end,value);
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
        const all = [...surface.querySelectorAll("p[data-ld]")], other = all[all.indexOf(p)+(back?-1:1)];
        if (!other) return;
        e.preventDefault();
        if (e.key.startsWith("Arrow")) {
            other.focus({preventScroll:true});
            const n = back ? other.textContent.length : 0;
            getSelection().collapse(...point(other,n));
            other.scrollIntoView({block:"nearest"});
            return;
        }
        const a = back ? other : p, b = back ? p : other, i = +a.dataset.ld;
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
                stage.style.cssText = "position:absolute;top:0;width:100%;visibility:hidden;pointer-events:none";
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
                    surface.removeAttribute("style");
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
    globalThis.wordPage = {display,go,find,place,selection,reveal};
    await display(initial);
    return true;
}
