// Only the isolated client world receives the original package. Bind to
// slide-local shape ids, then verify paragraph text before enabling input.
async function startSlideEditor(initial, raw) {
    const EMU = 9525;
    const style = document.createElement("style");
    style.textContent = [
        "html,body{height:100%;background:#e5e5e8}",
        "body{display:flex;box-sizing:border-box;padding:32px;min-width:max-content;min-height:max-content}",
        "#paper{position:relative;margin:auto;flex:none;background:white;box-shadow:0 1px 6px #0003}",
        "#paper svg{display:block;-webkit-user-select:none}",
        "#paper [data-edit]{cursor:text;outline:none;caret-color:currentColor}",
        "#paper [data-edit],#paper [data-edit] *{-webkit-user-select:text}",
        "#paper [data-edit]::selection,#paper [data-edit] *::selection{background:#83d4cc99}",
        "#paper .object{cursor:move}",
        "#border{position:absolute;box-sizing:border-box;outline:1.5px solid #087e72;pointer-events:none;z-index:2}",
        "#border b{position:absolute;box-sizing:border-box;pointer-events:auto;touch-action:none}",
        "#border [data-edge]{background:white;border:1.5px solid #087e72;width:10px;height:10px;border-radius:2px;transform:translate(-50%,-50%)}",
        "#border .bar{cursor:move}",
        "#border .grip{height:16px;width:36px;border-radius:6px;background:#087e72;color:white;left:50%;top:-21px;transform:translateX(-50%);text-align:center;font:700 13px/12px system-ui;cursor:move}",
        "body.busy{cursor:progress}body.busy #paper{pointer-events:none}"
    ].join("\n");
    document.head.append(style);
    const paper = document.createElement("div"), art = document.createElement("div"), border = document.createElement("div");
    paper.id = "paper"; border.id = "border"; border.hidden = true;
    paper.append(art,border); root.replaceChildren(paper);
    let deck, epoch, svg, width, height, scale = 1, zoom = "page";
    let selected = null, drag = null, composing = false, hint = null, request = 0;
    let items = new Map();
    const send = (kind,data={}) => webkit.messageHandlers.slide.postMessage({kind,epoch,...data});
    const css = n => n + "px";
    function outline() {
        border.hidden = !selected || !(selected.move || selected.resize);
        if (border.hidden) return;
        const [x,y,w,h] = selected.frame.map(n=>n*scale/EMU);
        Object.assign(border.style,{left:css(x),top:css(y),width:css(w),height:css(h)});
    }
    function select(item, notify=true) {
        if (selected === item) return;
        selected = item;
        border.replaceChildren();
        function handle(edge, rules, name) {
            const b = document.createElement("b");
            b.className = name;
            if (edge) b.dataset.edge = edge;
            b.style.cssText = rules;
            if (name === "grip") { b.textContent = "···"; b.title = "拖动移动"; }
            border.append(b);
        }
        if (item?.move) {
            for (const pos of ["left","right"]) handle("",pos+":-4px;top:0;bottom:0;width:8px","bar");
            for (const pos of ["top","bottom"]) handle("",pos+":-4px;left:0;right:0;height:8px","bar");
            handle("","","grip");
        }
        if (item?.resize) {
            for (const edge of ["nw","n","ne","e","se","s","sw","w"]) {
                if (!item.move && /[nw]/.test(edge)) continue;
                const x = edge.includes("w")?0:edge.includes("e")?100:50;
                const y = edge.includes("n")?0:edge.includes("s")?100:50;
                handle(edge,"left:"+x+"%;top:"+y+"%;cursor:"+edge+"-resize","knob");
            }
        }
        outline();
        if (notify && item) send("select",{id:item.id});
    }
    function size(mode) {
        if (mode !== undefined) zoom = mode;
        if (!svg) return;
        if (drag) endDrag(false);
        const w = (innerWidth - 64)/width, h = (innerHeight - 64)/height;
        scale = typeof zoom === "number" ? zoom*0.0075 : Math.max(0.075,Math.min(3.75,zoom==="width"?w:Math.min(w,h)));
        // Keep the SVG viewport and foreignObject line boxes at export
        // dimensions. Scale only the art, leaving drag handles in CSS pixels.
        paper.style.width = css(width*scale);
        paper.style.height = css(height*scale);
        art.style.cssText = "width:100%;height:100%;overflow:clip";
        svg.style.transformOrigin = "0 0";
        svg.style.transform = "scale(" + scale + ")";
        outline();
        send("zoom",{percent:Math.round(scale/0.0075)});
    }
    addEventListener("resize",()=>size());

    // Transform the artwork (including clipping paths) as a unit. Compensate
    // the text's scale separately so changing a frame reflows its text.
    function draw(item, frame) {
        const [a,b,c,d] = item.origin.map(v=>v/EMU), [x,y,w,h] = frame.map(v=>v/EMU);
        const sx=w/c, sy=h/d;
        item.wrapper.setAttribute("transform","matrix("+[sx,0,0,sy,x-a*sx,y-b*sy].join(" ")+")");
        for (const t of item.textBoxes) {
            t.box.setAttribute("width",Math.max(1,w-(c-t.width)));
            t.box.setAttribute("height",Math.max(1,h-(d-t.height)));
            t.box.setAttribute("transform","translate("+a+" "+b+") scale("+1/sx+" "+1/sy+") translate("+(-a)+" "+(-b)+")");
        }
        item.frame = frame;
        outline();
    }
    function startDrag(e,item,edge) {
        if (drag || e.button!==0 || !(edge?item.resize:item.move)) return;
        e.preventDefault();
        const rect = svg.getBoundingClientRect();
        drag = {item,edge,old:item.frame.slice(),x:e.clientX,y:e.clientY,
                kx:EMU*width/rect.width,ky:EMU*height/rect.height,pointer:e.pointerId};
        paper.setPointerCapture(e.pointerId);
    }
    function adjust(e) {
        if (!drag || drag.pointer !== e.pointerId) return;
        const {item,old,edge,kx,ky} = drag;
        const dx = Math.round((e.clientX-drag.x)*kx), dy = Math.round((e.clientY-drag.y)*ky);
        if (!dx && !dy) {
            if (item.frame !== old && item.frame.some((n,i)=>n!==old[i])) draw(item,old);
            return;
        }
        let [x,y,w,h] = old;
        const min = 8*EMU;
        if (!edge) { x+=dx; y+=dy; }
        else {
            if (edge.includes("e")) w=Math.max(min,w+dx);
            if (edge.includes("s")) h=Math.max(min,h+dy);
            if (edge.includes("w")) w=Math.max(min,w-dx);
            if (edge.includes("n")) h=Math.max(min,h-dy);
            if ((item.aspect || (item.picture !== e.shiftKey && edge.length===2))) {
                const factor = Math.max(min/old[2],min/old[3],Math.abs(w/old[2]-1)>Math.abs(h/old[3]-1)?w/old[2]:h/old[3]);
                w=Math.round(old[2]*factor); h=Math.round(old[3]*factor);
            }
            if (edge.includes("w")) x+=old[2]-w;
            if (edge.includes("n")) y+=old[3]-h;
        }
        // Leave a selectable strip on the slide even after a large drag.
        if (!edge) {
            x=Math.max(Math.min(min,w)-w,Math.min(x,Math.round(width*EMU)-Math.min(min,w)));
            y=Math.max(Math.min(min,h)-h,Math.min(y,Math.round(height*EMU)-Math.min(min,h)));
        }
        draw(item,[x,y,w,h]);
    }
    function endDrag(apply) {
        if (!drag) return;
        const {item,old,pointer} = drag;
        drag = null;
        if (paper.hasPointerCapture(pointer)) paper.releasePointerCapture(pointer);
        if (!apply) draw(item,old);
        else if (old.some((v,i)=>v!==item.frame[i])) send("frame",{id:item.id,old,frame:item.frame});
    }
    border.addEventListener("pointerdown",e=>{
        if (e.target.tagName==="B" && selected) startDrag(e,selected,e.target.dataset.edge||"");
    });
    paper.addEventListener("pointermove",adjust);
    paper.addEventListener("pointerup",e=>{ if (drag && drag.pointer===e.pointerId) { adjust(e); endDrag(true); } });
    paper.addEventListener("pointercancel",()=>endDrag(false));
    paper.addEventListener("lostpointercapture",()=>endDrag(false));
    document.addEventListener("dragstart",e=>e.preventDefault());
    document.addEventListener("drop",e=>e.preventDefault());
    document.addEventListener("pointerdown",e=>{
        if (!border.contains(e.target) && !e.target.closest("[data-object]")) select(null);
    });
    document.addEventListener("keydown",e=>{
        if (e.isComposing || composing) return;
        if (e.key==="Escape") {
            e.preventDefault();
            if (drag) endDrag(false);
            else { document.activeElement?.blur(); select(null); }
        } else if (e.key==="Enter" && e.target.closest("[data-edit]")) {
            e.preventDefault(); e.target.blur();
        } else if (e.metaKey && e.key.toLowerCase()==="z") {
            e.preventDefault(); send(e.shiftKey?"redo":"undo");
        }
    });
    function offsets(p) {
        const s = getSelection();
        if (!s.rangeCount) return null;
        const r = s.getRangeAt(0);
        if (!p.contains(r.commonAncestorContainer)) return null;
        const before = document.createRange();
        before.selectNodeContents(p);
        before.setEnd(r.startContainer,r.startOffset);
        const start = before.toString().length;
        return {p,start,end:start+r.toString().length};
    }
    function editable(p,item,paragraph,parts) {
        let original = parts.map(run=>run.text).join("");
        if (!parts.length || p.textContent!==original || p.querySelector("br,img,svg")) return;
        p.contentEditable="true"; p.dataset.edit=paragraph; p.spellcheck=false;
        p.setAttribute("autocorrect","off");
        p.setAttribute("aria-label","幻灯片文字");
        const style = p.querySelector("span")?.style;
        const font = style?.fontSize || "24px";
        if (!original.length) p.style.fontSize=font;
        const commit = () => {
            if (composing) return;
            const next = p.textContent;
            if (next===original) return;
            let start=0, tail=0;
            if (hint?.p===p && next.length>=original.length-hint.end+hint.start &&
                next.startsWith(original.slice(0,hint.start)) && next.endsWith(original.slice(hint.end))) {
                start=hint.start; tail=original.length-hint.end;
            } else {
                const limit = Math.min(next.length,original.length);
                while (start<limit && next[start]===original[start]) start++;
                if (start && /[\uD800-\uDBFF]/.test(original[start-1])) start--;
                while (tail<limit-start && next[next.length-tail-1]===original[original.length-tail-1]) tail++;
                if (tail && /[\uDC00-\uDFFF]/.test(original[original.length-tail])) tail--;
            }
            const insert = next.slice(start,next.length-tail);
            send("edit",{id:item.id,paragraph,original,start,end:original.length-tail,insert});
            original = next;
            hint = null;
            if (!next.length || !p.querySelector("span")) {
                p.style.fontSize=font;
                if (style) { p.style.color=style.color; p.style.fontWeight=style.fontWeight; p.style.fontFamily=style.fontFamily; }
            }
        };
        p.addEventListener("focus",()=>select(item));
        p.addEventListener("compositionstart",()=>{ composing=true; hint=offsets(p); });
        p.addEventListener("compositionend",()=>{ composing=false; commit(); });
        p.addEventListener("beforeinput",e=>{
            if (composing || e.isComposing) return;
            hint=offsets(p);
            if (!hint || /^(format|history|insertParagraph|insertLineBreak|insertFromDrop)/.test(e.inputType)) e.preventDefault();
        });
        p.addEventListener("input",e=>{ if (!e.isComposing) commit(); });
        p.addEventListener("paste",e=>{
            e.preventDefault();
            const value=e.clipboardData?.getData("text/plain");
            if (value) document.execCommand("insertText",false,value.replace(/[\r\n]+/g," "));
        });
    }

    function bind(item) {
        const groups = svg.querySelectorAll('g[data-pptx-shape-id="'+item.id+'"]');
        if (groups.length!==1) return;
        const g = groups[0];
        if (g.parentElement.closest("[data-pptx-shape-id]")) return;
        if (!item.frame && item.placeholder) {
            const rect = g.querySelector("rect");
            if (rect) item.frame = ["x","y","width","height"].map(k=>Math.round(Number(rect.getAttribute(k))*EMU));
        }
        if (!item.frame || !item.frame.every(Number.isSafeInteger) || item.frame[2]<=0 || item.frame[3]<=0) {
            item.move=false; item.resize=false;
        }
        const wrapper = document.createElementNS(svg.namespaceURI,"g");
        g.before(wrapper); wrapper.append(g);
        item.origin=item.frame?.slice();
        item.wrapper=wrapper;
        item.textBoxes=[...g.querySelectorAll("foreignObject")].map(box=>({
            box,width:Number(box.getAttribute("width")),height:Number(box.getAttribute("height"))
        }));
        if (item.textBoxes.some(t=>t.box.hasAttribute("transform"))) item.resize=false;
        wrapper.dataset.object=item.id;
        if (item.move) wrapper.classList.add("object");
        if (item.move || item.resize) {
            const rect = document.createElementNS(svg.namespaceURI,"rect");
            ["x","y","width","height"].forEach((k,i)=>rect.setAttribute(k,item.frame[i]/EMU));
            rect.setAttribute("fill","transparent");
            wrapper.prepend(rect);
        }
        for (const p of g.querySelectorAll("p[data-pptx-paragraph]")) {
            const n=Number(p.dataset.pptxParagraph);
            const runs = item.paragraphs[n];
            if (runs) editable(p,item,n,runs);
        }
        wrapper.addEventListener("pointerdown",e=>{
            select(item);
            if (!e.target.closest("[data-edit]") && item.move) startDrag(e,item,"");
        });
        items.set(item.id,item);
    }
    function highlight(id) {
        if (drag) return;
        select(items.get(id)||null,false);
        if (selected && !border.hidden) border.scrollIntoView({block:"nearest",inline:"nearest"});
    }
    async function display(data, inputBytes) {
        const turn=++request;
        endDrag(false);
        select(null); composing=false; hint=null;
        root.classList.add("busy");
        if (inputBytes) {
            const next=await Slides.loadPresentation(inputBytes);
            if (turn!==request) return;
            deck=next;
        }
        const stage = document.createElement("div");
        await showSlide(deck,Slides.getSlides(deck)[data.index],stage);
        if (turn!==request) return;
        epoch=data.epoch;
        items.clear();
        svg=stage.firstElementChild;
        art.replaceChildren(svg);
        width=svg.viewBox.baseVal.width; height=svg.viewBox.baseVal.height;
        for (const item of data.objects) bind(item);
        size();
        // The detached stage cannot request web fonts until it is mounted.
        await ready();
        if (turn !== request) return;
        root.classList.remove("busy");
        send("ready",{});
    }
    globalThis.slidePage={display,highlight,size};
    await display(initial,raw);
    return true;
}
