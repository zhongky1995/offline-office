function loadCalculationModule(bytes) {
    initSync({module: bytes});
}

// A conservative set keeps unsupported functions from silently producing a fallback
// inside IFERROR or an inactive branch. IronCalc may implement other Excel functions.
const localFormulaFunctions = new Set(`
    ABS AND AVERAGE AVERAGEIF AVERAGEIFS CEILING CONCAT CONCATENATE COUNT COUNTA COUNTBLANK
    COUNTIF COUNTIFS DATE DAY DAYS EXACT FILTER FIND FLOOR HLOOKUP IF IFERROR IFNA IFS
    INDEX INT ISBLANK ISERROR ISNA ISNUMBER ISTEXT LEFT LEN LOWER MATCH MAX MAXIFS MEDIAN
    MID MIN MINIFS MOD MONTH NOT NOW OR POWER PRODUCT REPLACE RIGHT ROUND ROUNDDOWN ROUNDUP
    SEARCH SORT SORTBY SQRT SUBSTITUTE SUM SUMIF SUMIFS SUMPRODUCT TEXT TEXTJOIN TODAY TRIM
    UNIQUE UPPER VALUE VLOOKUP WEEKDAY XLOOKUP XMATCH YEAR
    ADDRESS CHOOSE COLUMN COLUMNS INDIRECT LOOKUP OFFSET ROW ROWS SWITCH
    LARGE SMALL RANK RANK.EQ RANK.AVG STDEV STDEV.P STDEV.S VAR.P VAR.S PERCENTILE.INC QUARTILE.INC
    CEILING.MATH FLOOR.MATH EVEN ODD EXP LOG LOG10 LN PI SIN COS TAN GCD LCM FACT COMBIN
    MROUND QUOTIENT SIGN SUMSQ TRUNC
    ISLOGICAL ISERR ISNONTEXT ISODD ISEVEN ISFORMULA ISREF TYPE N T TRUE FALSE XOR NA
    EDATE EOMONTH YEARFRAC DATEDIF DAYS360 DATEVALUE WEEKNUM ISOWEEKNUM WORKDAY NETWORKDAYS
    TIME TIMEVALUE HOUR MINUTE SECOND
    CHAR CODE UNICHAR UNICODE REPT PROPER CLEAN TEXTBEFORE TEXTAFTER NUMBERVALUE FIXED
    PMT PV FV NPV NPER
    SUBTOTAL AGGREGATE LET FORMULATEXT ERROR.TYPE CELL SHEET SHEETS
    VSTACK HSTACK TAKE DROP CHOOSECOLS CHOOSEROWS SEQUENCE TRANSPOSE TOCOL TOROW
    TEXTSPLIT REGEXTEST REGEXEXTRACT REGEXREPLACE NETWORKDAYS.INTL WORKDAY.INTL
    IRR XIRR XNPV RATE IPMT PPMT MODE PERCENTILE QUARTILE AVERAGEA
    CEILING.PRECISE FLOOR.PRECISE RAND RANDBETWEEN CONVERT
    ANCHORARRAY MODE.SNGL PERCENTILE.EXC QUARTILE.EXC STDEVP VAR VARP
`.trim().split(/\s+/));

const dynamicFunction = /\b(?:FILTER|UNIQUE|SORT|SORTBY|SEQUENCE|TRANSPOSE|VSTACK|HSTACK|TEXTSPLIT|TAKE|DROP|CHOOSECOLS|CHOOSEROWS|TOCOL|TOROW|REGEXEXTRACT|LET|ANCHORARRAY)\s*\(/i;
const upperName = s => s.toUpperCase().replace(/^_XLFN\./, "").replace(/^_XLWS\./, "").replace(/^_XLPM\./, "");
const locationOf = (row, col) => columnNameFromNumber(col) + row;
const sheetPrefix = sheet => "'" + sheet.name.replace(/'/g, "''") + "'!";
const overlaps = (a,b) => a.r <= b.bottom && b.r <= a.bottom && a.c <= b.right && b.c <= a.right;

function reference(token, sheet, sheets) {
    const ref = token.Reference || token.Range;
    if (!ref) return null;
    const target = ref.sheet ? sheets.get(ref.sheet.toUpperCase()) : sheet;
    if (!target) throw Error("找不到引用的工作表。");
    const a = ref.left || ref, b = ref.right || ref;
    return {sheet:target, r:Math.min(a.row,b.row), c:Math.min(a.column,b.column),
            bottom:Math.max(a.row,b.row), right:Math.max(a.column,b.column)};
}

// Translate only the calculation copy. Table XML and the user's formula stay in the file.
function expandTables(source, cell, tables) {
    if (!source.includes("[")) return source;
    let result = "";
    for (let i = 0; i < source.length;) {
        const ch = source[i];
        if (ch === '"' || ch === "'") {
            const start = i++;
            while (i < source.length) {
                if (source[i++] !== ch) continue;
                if (source[i] !== ch) break;
                i++;
            }
            result += source.slice(start,i);
            continue;
        }
        if (ch !== "[") { result += ch; i++; continue; }
        const name = result.match(/[\p{L}\p{M}\p{N}_.\\]+$/u)?.[0] || "";
        const start = i;
        let level = 0;
        do {
            if (source[i] === "'") i++;
            else if (source[i] === "[") level++;
            else if (source[i] === "]") level--;
            i++;
        } while (level && i < source.length);
        const table = name ? tables.get(name.toUpperCase()) : cell.sheet.tables.find(t => overlaps(t,cell));
        if (!table || level || source[i] === "!") throw Error("无法定位结构化表，或引用了外部文件。");
        const text = source.slice(start+1,i-1);
        let first = table.r + table.header, last = table.bottom - table.total;
        let current = false, headers = false, totals = false, data = false;
        const names = [];
        for (let part of text.split(/\]\s*[:,]\s*\[/)) {
            if (part.startsWith("@")) { current = true; part = part.slice(1); }
            part = part.replace(/^\[|\]$/g, "");
            switch (part.toUpperCase()) {
                case "#ALL": headers = data = totals = true; break;
                case "#HEADERS": headers = true; break;
                case "#TOTALS": totals = true; break;
                case "#DATA": data = true; break;
                case "#THIS ROW": current = true; break;
                default:
                    if (part) names.push(part.replace(/'([#'@\[\]])/g,"$1").toUpperCase());
            }
        }
        if (current) {
            if (cell.r < first || cell.r > last) throw Error("当前行不在表的数据区域。");
            first = last = cell.r;
        } else {
            if (headers) { if (!data) last = first-1; first = table.r; }
            if (totals) { if (!data) first = last+1; last = table.bottom; }
        }
        const columns = table.columns.map(x => x.toUpperCase());
        let left = table.c, right = table.right;
        if (names.length) {
            left += columns.indexOf(names[0]);
            right = table.c + columns.indexOf(names[names.length-1]);
        }
        if (left < table.c || right < left || last < first || names.length > 2) throw Error("表列或数据范围不存在。");
        result = result.slice(0,result.length - name.length);
        if (!result.endsWith("!")) result += sheetPrefix(table.sheet);
        result += locationOf(first,left);
        if (last !== first || left !== right) result += ":" + locationOf(last,right);
    }
    return result;
}

// Token offsets in IronCalc count Unicode scalars, not UTF-16 code units.
function argumentsOf(tokens, open) {
    const args = [];
    let depth = 0, start = open+1;
    for (let j = start; j < tokens.length; j++) {
        const t = tokens[j].token;
        if (!depth && (t === "Comma" || t === "RightParenthesis")) {
            args.push(tokens.slice(start,j));
            if (t === "RightParenthesis") return {args, end:j};
            start = j+1;
        } else if (t === "LeftParenthesis") depth++;
        else if (t === "RightParenthesis") depth--;
    }
    throw Error("公式括号不匹配。");
}

const aggregates = ["","AVERAGE","COUNT","COUNTA","MAX","MIN","PRODUCT","STDEV.S","STDEV.P",
    "SUM","VAR.S","VAR.P","MEDIAN","MODE.SNGL","LARGE","SMALL","PERCENTILE.INC","QUARTILE.INC","PERCENTILE.EXC","QUARTILE.EXC"];

// Split references at hidden rows and nested totals; a 9 subtotal includes
// manually hidden rows, while 109 also excludes those. Both skip filtered rows.
function summarize(kind,args,chars,cell,sheets) {
    const literal = a => a?.length === 1 ? a[0].token.Number : undefined;
    const subtotal = kind === "SUBTOTAL";
    let fn = literal(args.shift());
    const option = subtotal ? (fn >= 101 ? 1 : 0) : literal(args.shift());
    if (subtotal && option) fn -= 100;
    if (!Number.isInteger(fn) || fn < 1 || fn > (subtotal ? 11 : 19) ||
        !Number.isInteger(option) || option < 0 || option > 7) throw Error("请使用有效的汇总编号和选项。");
    let k = "";
    if (fn >= 14) {
        const arg = args.pop();
        if (!arg?.length) throw Error("缺少排名或分位数参数。");
        k = chars.slice(arg[0].start,arg[arg.length-1].end).join("");
    }
    if (!args.length) throw Error("缺少汇总区域。");
    const ignoreErrors = [2,3,6,7].includes(option);
    const parts = [];
    for (const arg of args) {
        const area = arg.length === 1 && reference(arg[0].token,cell.sheet,sheets);
        if (!area) throw Error("汇总参数需要单元格或连续区域。");
        const sheet = area.sheet;
        const ignored = option % 2 ? sheet.hidden : sheet.filtered;
        const stop = Math.min(area.bottom, sheet.last);
        if (area.right - area.c > 2048) throw Error("请缩小汇总范围。");
        for (let c = area.c; c <= area.right; c++) {
            const skip = new Set(ignored);
            if (ignoreErrors) for (const row of sheet.errors.get(c) || []) skip.add(row);
            if (option < 4) for (const row of sheet.totals.get(c) || []) skip.add(row);
            let from = area.r;
            function append(to) {
                if (to < from) return;
                const a = sheetPrefix(sheet) + locationOf(from,c);
                parts.push(a + ":" + locationOf(to,c));
                if (parts.length > 8192) throw Error("汇总区域过于分散。");
            }
            for (const row of [...skip].sort((a,b)=>a-b)) {
                if (row < from || row > stop) continue;
                append(row-1);
                from = row+1;
            }
            append(stop);
        }
    }
    if (!parts.length) return [1,7,8,10,11].includes(fn) ? "(1/0)" : fn >= 12 ? "NA()" : "0";
    let inputs = parts;
    if (k && inputs.length > 1) inputs = ["VSTACK("+inputs.join(",")+")"];
    return aggregates[fn] + "(" + inputs.join(",") + (k ? ","+k : "") + ")";
}

function rewriteTotals(source,cell,sheets) {
    if (!/\b(SUBTOTAL|AGGREGATE)\s*\(/i.test(source)) return source;
    const tokens = getTokens(source), chars = Array.from(source);
    let start = 0, result = "";
    for (let i = 0; i < tokens.length; i++) {
        const name = upperName(tokens[i].token.Ident || "");
        if (!["AGGREGATE","SUBTOTAL"].includes(name) || tokens[i+1]?.token !== "LeftParenthesis") continue;
        const {args,end} = argumentsOf(tokens,i+1);
        result += chars.slice(start,tokens[i].start).join("") + summarize(name,args,chars,cell,sheets);
        i = end;
        start = tokens[end].end;
    }
    return result + chars.slice(start).join("");
}
function inspectFormula(source,cell,book,seen = new Set()) {
    const tokens = getTokens(source.replace(/^=/,""));
    const locals = new Set();
    for (const [i, {token}] of tokens.entries()) {
        if (token.Illegal || token.StructuredReference || token === "LeftBracket") throw Error("无法解析公式或外部引用。");
        const area = reference(token,cell.sheet,book.sheets);
        if (area) cell.dependencies.push(area);
        if (!token.Ident) continue;
        const name = upperName(token.Ident);
        if (tokens[i+1]?.token === "LeftParenthesis") {
            if (!localFormulaFunctions.has(name)) throw Error("暂不支持函数 " + name + "。");
            if (name === "LET") {
                const {args} = argumentsOf(tokens,i+1);
                for (let j = 0; j < args.length-1; j += 2) {
                    const id = args[j][0]?.token.Ident;
                    if (!id || args[j].length !== 1) throw Error("LET 变量名无效。");
                    locals.add(upperName(id));
                }
            }
            if (name === "INDIRECT" || name === "OFFSET") {
                const {args} = argumentsOf(tokens,i+1);
                if (name === "INDIRECT" && args[0]?.length === 1 && args[0][0].token.String) {
                    const ref = getTokens(args[0][0].token.String);
                    const target = ref.length === 1 && reference(ref[0].token,cell.sheet,book.sheets);
                    if (target) cell.dependencies.push(target);
                    else cell.indirect = true;
                } else if (name === "OFFSET" && args[0]?.length === 1) {
                    const start = reference(args[0][0].token,cell.sheet,book.sheets);
                    const offset = arg => {
                        if (arg?.length === 1) return arg[0].token.Number;
                        if (arg?.length === 2 && arg[0].token.Addition === "Minus") return -arg[1].token.Number;
                    };
                    const dy = offset(args[1]), dx = offset(args[2]);
                    const h = args[3] ? offset(args[3]) : start && start.bottom-start.r+1;
                    const w = args[4] ? offset(args[4]) : start && start.right-start.c+1;
                    if (start && [dy,dx,h,w].every(Number.isInteger) && h>0 && w>0) {
                        const r = start.r+dy, c = start.c+dx;
                        cell.dependencies.push({sheet:start.sheet,r,c,bottom:r+h-1,right:c+w-1});
                    } else cell.indirect = true;
                } else cell.indirect = true;
            }
            if (name === "SEQUENCE") {
                const {args} = argumentsOf(tokens,i+1);
                if ((args[0][0]?.token.Number || 1) * (args[1]?.[0]?.token.Number || 1) > 1000000)
                    throw Error("数组过大，请缩小输出范围。");
            }
        } else if (!locals.has(name) && name !== "TRUE" && name !== "FALSE") {
            const def = book.names.get(cell.sheet.index+":"+name) || book.names.get(name);
            if (!def) throw Error("无法解析名称 " + name + "。");
            if (!seen.has(def)) {
                seen.add(def);
                inspectFormula(def,cell,book,seen);
            }
        }
    }
}

// Use scaled integers for finite decimal arithmetic. Only replace a scalar
// in the transient model when the exact answer round-trips as a number.
// Excel formulas and their dependencies in the source file stay untouched.
function decimalCorrections(model, book, cells, literal) {
    if (!literal) return;
    const unit = 10n ** 30n, limit = unit * unit;
    const fallback = Symbol("engine");
    function divide(a,b) {
        if (!b || a % b) throw fallback;
        return a/b;
    }
    function decimal(text) {
        if (!text || text.length > 80) throw fallback;
        const m = /^([+-]?)(\d*)\.?(\d*)(?:[eE]([+-]?\d+))?$/.exec(text);
        if (!m || !(m[2] || m[3])) throw fallback;
        const places = 30 + Number(m[4] || 0) - m[3].length;
        if (places < 0 || places > 60) throw fallback;
        const n = BigInt(m[2]+m[3]) * 10n ** BigInt(places);
        if (n >= limit) throw fallback;
        return m[1] === "-" ? -n : n;
    }

    const key = (r,c) => r*16384+c;
    const observed = [];
    for (const sheet of book.sheets.values()) sheet.formulas = new Map();
    for (const cell of cells) {
        cell.sheet.formulas.set(key(cell.r,cell.c),cell);
        if (/\bFORMULATEXT\s*\(/i.test(cell.raw)) observed.push(...cell.dependencies);
    }
    let budget = 250000;
    function input(sheet,r,c,aggregate) {
        if (--budget < 0) throw fallback;
        const at = [sheet.index,r,c];
        if (model.getCellArrayStructure(...at) !== "SingleCell") throw fallback;
        const type = model.getCellType(...at);
        if (type !== 1) {
            if (aggregate && (type === 2 || type === 4)) return null;
            throw fallback;
        }
        const formula = sheet.formulas.get(key(r,c));
        if (formula) return evaluate(formula);
        const raw = literal(sheet.inputIndex,r,c);
        if (raw === "") return aggregate ? null : 0n;
        return decimal(raw);
    }
    function evaluate(cell) {
        if (cell.exact === fallback) throw fallback; // cycle or unsupported expression
        if (cell.exact !== undefined) return cell.exact;
        cell.exact = fallback;
        if (!cell.expression || cell.blocked || cell.kind !== "normal" ||
            model.getCellType(...cell.at) !== 1 || model.getCellArrayStructure(...cell.at) !== "SingleCell") throw fallback;
        const tokens = getTokens(cell.expression);
        const chars = Array.from(cell.expression);
        let pos = 0;
        const peek = () => tokens[pos]?.token;
        function requireToken(token) {
            if (peek() !== token) throw fallback;
            pos++;
        }
        function aggregate(name) {
            requireToken("LeftParenthesis");
            let total = name === "PRODUCT" ? unit : 0n, count = 0n;
            function add(n) {
                if (n === null) return;
                total = name === "PRODUCT" ? divide(total*n,unit) : total+n;
                if (total >= limit || total <= -limit) throw fallback;
                count++;
            }
            while (true) {
                const t = peek();
                const next = tokens[pos+1]?.token;
                if ((t?.Range || t?.Reference) && (next === "Comma" || next === "RightParenthesis")) {
                    const area = reference(t,cell.sheet,book.sheets);
                    const stop = Math.min(area.bottom,area.sheet.last);
                    if ((stop-area.r+1)*(area.right-area.c+1) > budget) throw fallback;
                    for (let r=area.r;r<=stop;r++) for (let c=area.c;c<=area.right;c++)
                        add(input(area.sheet,r,c,true));
                    pos++;
                } else add(sum());
                if (peek() !== "Comma") break;
                pos++;
            }
            requireToken("RightParenthesis");
            return name === "AVERAGE" ? divide(total,count) : count ? total : 0n;
        }
        // Restrict conditional sums to aligned ranges and simple numeric
        // criteria. Let IronCalc handle coercions, wildcards and empty criteria.
        function ranged(name) {
            const {args,end} = argumentsOf(tokens,pos);
            pos = end+1;
            function area(arg) {
                if (arg?.length !== 1) throw fallback;
                const a = reference(arg[0].token,cell.sheet,book.sheets);
                if (!a) throw fallback;
                return a;
            }
            const product = name === "SUMPRODUCT";
            const single = name.endsWith("IF");
            const values = area(single ? args[2] || args[0] : args.shift());
            if (single && args.length === 3) args.pop();
            const filters = [];
            while (args.length) {
                const a = area(args.shift());
                if (a.right-a.c !== values.right-values.c || a.bottom-a.r !== values.bottom-values.r) throw fallback;
                if (product) { filters.push({a}); continue; }
                const arg = args.shift();
                if (arg?.length !== 1) throw fallback;
                const token = arg[0].token;
                const match = /^(>=|<=|<>|=|>|<)?([+-]?(?:\d+\.?\d*|\.\d+))$/.exec(token.String ?? token.Number);
                if (!match) throw fallback;
                filters.push({a,op:match[1] || "=",target:decimal(match[2])});
            }
            let total = 0n, count = 0n;
            const rows = Math.min(values.bottom,values.sheet.last)-values.r+1;
            if (rows*(values.right-values.c+1) > budget) throw fallback;
            for (let i=0;i<rows;i++) for (let j=0;j<=values.right-values.c;j++) {
                let n = input(values.sheet,values.r+i,values.c+j,true);
                if (n === null) continue;
                for (const {a,op,target} of filters) {
                    const k = input(a.sheet,a.r+i,a.c+j,true);
                    if (product) { n = divide(n*(k ?? 0n),unit); continue; }
                    if (k === null) throw fallback;
                    if (!({"=":k===target,"<>":k!==target,">":k>target,">=":k>=target,"<":k<target,"<=":k<=target})[op]) {
                        n = null;
                        break;
                    }
                }
                if (n !== null) { total += n; count++; }
            }
            return name.startsWith("AVERAGE") ? divide(total,count) : total;
        }
        function atom() {
            let sign = 1n;
            while (peek()?.Addition) if (tokens[pos++].token.Addition === "Minus") sign = -sign;
            const item = tokens[pos++], t = item?.token;
            let n;
            if (t?.Number !== undefined) n = decimal(chars.slice(item.start,item.end).join(""));
            else if (t?.Reference) {
                const a = reference(t,cell.sheet,book.sheets);
                n = input(a.sheet,a.r,a.c,false);
            } else if (t === "LeftParenthesis") {
                n = sum();
                requireToken("RightParenthesis");
            } else if (t?.Ident && /^(SUM|AVERAGE|PRODUCT)$/i.test(t.Ident)) n = aggregate(t.Ident.toUpperCase());
            else if (t?.Ident && /^(SUMPRODUCT|SUMIFS?|AVERAGEIFS?)$/i.test(t.Ident)) n = ranged(t.Ident.toUpperCase());
            else throw fallback;
            while (peek() === "Percent") { pos++; n = divide(n,100n); }
            return sign*n;
        }
        function product() {
            let n = atom();
            while (peek()?.Product) {
                const op = tokens[pos++].token.Product, rhs = atom();
                n = op === "Times" ? divide(n*rhs,unit) : divide(n*unit,rhs);
                if (n >= limit || n <= -limit) throw fallback;
            }
            return n;
        }
        function sum() {
            let n = product();
            while (peek()?.Addition) {
                const sign = tokens[pos++].token.Addition === "Minus" ? -1n : 1n;
                n += sign*product();
            }
            return n;
        }
        const n = sum();
        if (pos !== tokens.length || n >= limit || n <= -limit) throw fallback;
        cell.exact = n;
        return n;
    }
    function asNumber(n) {
        const text = String(Number(String(n)+"e-30"));
        if (decimal(text) !== n) throw fallback;
        return text;
    }
    function replaceBranch(cell) {
        // Leave the predicate and branch selection to the engine. Only fold
        // pure numeric expressions, never a bare reference or a text branch.
        const tokens = getTokens(cell.expression);
        const {args,end} = argumentsOf(tokens,1);
        if (end !== tokens.length-1 || args.length !== 3) throw fallback;
        const chars = Array.from(cell.expression);
        let changed = false;
        for (const arg of args.slice(1).reverse()) {
            if (arg.length < 3) continue;
            const start = arg[0].start, stop = arg[arg.length-1].end;
            const expression = chars.slice(start,stop).join("");
            try {
                const text = asNumber(evaluate({...cell,expression,exact:undefined}));
                chars.splice(start,stop-start,text);
                changed = true;
            } catch (err) { if (err !== fallback) throw err; }
        }
        if (!changed) throw fallback;
        return chars.join("");
    }
    const changes = [];
    for (const cell of cells) {
        if (budget <= 0) break;
        if (!cell.expression || !/[.+\-*/%]|SUM|AVERAGE|PRODUCT/i.test(cell.expression)) continue;
        try {
            if (observed.some(a=>a.sheet===cell.sheet && overlaps(a,cell))) continue;
            const text = /^IF\(/i.test(cell.expression) ? replaceBranch(cell) : asNumber(evaluate(cell));
            if (text !== cell.expression) changes.push([cell,text]);
        } catch (err) {
            if (err !== fallback && !(err instanceof RangeError)) throw err;
        }
    }
    if (!changes.length) return;
    model.pauseEvaluation();
    for (const [cell,text] of changes) model.setUserInput(...cell.at,"="+text);
    model.resumeEvaluation();
    model.evaluate();
}

function calculateWorkbook(bytes,context,timezone,literal) {
    const input = JSON.parse(context);
    const model = Model.fromXlsx(bytes,"coffice","en",timezone,"en");
    try {
        const book = {sheets:new Map(), names:new Map(), tables:new Map()};
        const cells = [];
        const properties = model.getWorksheetsProperties();
        for (const [index,sheet] of input.entries()) {
            sheet.inputIndex = index;
            sheet.index = properties.findIndex(p=>p.name === sheet.name);
            if (sheet.index < 0) throw Error("计算引擎无法读取工作表 " + sheet.name);
            book.sheets.set(sheet.name.toUpperCase(),sheet);
            for (const t of sheet.tables) {
                t.sheet = sheet;
                for (const name of t.names) book.tables.set(name.toUpperCase(),t);
            }
            sheet.totals = new Map();
            sheet.errors = new Map();
            for (const [r,c,raw,kind,old,fresh] of sheet.cells) {
                const cell = {sheet,r,c,raw,kind,old,fresh,bottom:r,right:c,dependencies:[],at:[sheet.index,r,c]};
                cells.push(cell);
                if (/\b(?:SUBTOTAL|AGGREGATE)\s*\(/i.test(raw)) {
                    if (!sheet.totals.has(c)) sheet.totals.set(c,[]);
                    sheet.totals.get(c).push(r);
                }
            }
        }
        for (const entry of model.getDefinedNameList()) {
            const prefix = entry.scope == null ? "" : entry.scope+":";
            book.names.set(prefix+entry.name.toUpperCase(),entry.formula);
        }
        model.pauseEvaluation();
        for (const cell of cells) {
            try {
                if (cell.kind === "dataTable") throw Error("模拟运算表暂不支持。");
                const raw = cell.raw || model.getCellContent(...cell.at).replace(/^=/,"");
                if (!raw) throw Error("无法读取公式。");
                // Some producers include the editor's leading '=' in <f>.
                // Normalize on the calculation copy before setUserInput adds it.
                const expanded = expandTables(raw.replace(/^=/,""),cell,book.tables);
                const source = rewriteTotals(expanded,cell,book.sheets);
                if (/\bAGGREGATE\s*\(/i.test(expanded)) cell.aggregate = expanded;
                inspectFormula(source,cell,book);
                cell.expression = source;
                // An imported scalar formula can have implicit intersection (@).
                // Re-enter array expressions only in the temporary model to allow spills.
                if (cell.kind !== "fixed" && (source !== raw || dynamicFunction.test(source) ||
                    source.includes("#") || (cell.fresh && source.includes(":")) || cell.kind === "dynamic")) {
                    model.setUserInput(...cell.at,"="+source);
                }
            } catch (err) { cell.blocked = err.message || String(err); }
        }
        model.resumeEvaluation();
        model.evaluate();
        // Use actual error types, not formatted text or IFERROR(...,0).
        // Rewriting zeroes into averages, counts or rankings changes the answer.
        const aggregatesToCheck = cells.filter(c=>c.aggregate && !c.blocked);
        if (aggregatesToCheck.length) {
            for (const sheet of input) {
                for (const [r,c] of sheet.errorCells) {
                    if (!sheet.errors.has(c)) sheet.errors.set(c,[]);
                    sheet.errors.get(c).push(r);
                }
            }
            for (const cell of cells) {
                if (model.getCellType(...cell.at) !== 16) continue;
                const errors = cell.sheet.errors;
                if (!errors.has(cell.c)) errors.set(cell.c,[]);
                errors.get(cell.c).push(cell.r);
            }
            model.pauseEvaluation();
            for (const cell of aggregatesToCheck) {
                try {
                    const next = rewriteTotals(cell.aggregate,cell,book.sheets);
                    cell.expression = next;
                    model.setUserInput(...cell.at,"="+next);
                } catch (error) { cell.blocked = error.message || String(error); }
            }
            model.resumeEvaluation();
            model.evaluate();
        }
        decimalCorrections(model,book,cells,literal);
        const ordinaryErrors = new Set(["#DIV/0!","#N/A","#NULL!","#NUM!","#REF!","#VALUE!","#SPILL!","#CALC!"]);
        for (const cell of cells) {
            try {
                const shape = model.getCellArrayStructure(...cell.at)?.DynamicAnchor;
                if (shape) {
                    if (!cell.sheet.canSpill) cell.blocked = "工作簿中的专用元数据与新数组不兼容。";
                    cell.right += shape[0]-1;
                    cell.bottom += shape[1]-1;
                    if ((shape[0]>1 || shape[1]>1) &&
                        (cell.sheet.tables.some(t=>overlaps(cell,t)) || cell.sheet.merges.some(m=>overlaps(cell,m)))) {
                        cell.blocked = "数组展开区域与合并单元格或表格重叠。";
                    }
                }
                if (model.getCellType(...cell.at) === 16) {
                    const value = model.getFormattedCellValue(...cell.at);
                    if (ordinaryErrors.has(value)) cell.error = value;
                    else if (!cell.blocked) cell.blocked = "计算引擎返回 " + value;
                }
            } catch (err) { cell.blocked = err.message || String(err); }
        }
        // Use the dependency graph even for IFERROR, where engine errors could
        // otherwise be turned into plausible but stale numbers.
        const blocked = cells.filter(x=>x.blocked);
        if (blocked.length) {
            const readers = new Map();
            for (const cell of cells) {
                if (cell.blocked) continue;
                if (cell.indirect) {
                    cell.blocked = "存在未更新的公式，动态引用需要核对。";
                    blocked.push(cell);
                    continue;
                }
                for (const dep of cell.dependencies) {
                    if (!readers.has(dep.sheet)) readers.set(dep.sheet,{direct:new Map(),areas:[]});
                    const index = readers.get(dep.sheet);
                    if (dep.r === dep.bottom && dep.c === dep.right) {
                        const key = dep.r*16384 + dep.c;
                        if (!index.direct.has(key)) index.direct.set(key,[]);
                        index.direct.get(key).push(cell);
                    } else index.areas.push({dep,cell});
                }
            }
            for (const origin of blocked) {
                const index = readers.get(origin.sheet);
                if (!index) continue;
                const invalidate = target => {
                    if (target.blocked) return;
                    target.blocked = "依赖 " + origin.sheet.name + "!" + locationOf(origin.r,origin.c) + "，结果待核对。";
                    blocked.push(target);
                };
                const reach = {...origin,right:Math.max(origin.right,origin.old[1]),bottom:Math.max(origin.bottom,origin.old[0])};
                if (reach.right === origin.c && reach.bottom === origin.r) {
                    for (const cell of index.direct.get(origin.r*16384+origin.c) || []) invalidate(cell);
                } else {
                    for (const [key,list] of index.direct) {
                        const r = Math.floor((key-1)/16384), c = key-r*16384;
                        if (r>=reach.r && r<=reach.bottom && c>=reach.c && c<=reach.right) list.forEach(invalidate);
                    }
                }
                for (const {dep,cell} of index.areas) if (!cell.blocked && overlaps(reach,dep)) invalidate(cell);
            }
        }
        const issues = [];
        for (const x of cells) if (x.blocked || x.error) issues.push({
            sheet:x.sheet.name,row:x.r,column:x.c,reason:x.blocked || x.error,keep:!!x.blocked
        });
        return {bytes:model.toXlsx(),report:JSON.stringify(issues)};
    } finally { model.free(); }
}
