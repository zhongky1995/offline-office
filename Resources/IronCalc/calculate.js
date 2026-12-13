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
`.trim().split(/\s+/));

function checkLocalFormula(formula, names) {
    const tokens = getTokens(formula.replace(/^=/, ""));
    for (const [index, {token}] of tokens.entries()) {
        if (typeof token !== "object" || token === null) continue;
        if (token.StructuredReference) {
            throw new Error("暂不支持结构化表引用的公式。");
        }
        if (token.Ident === undefined) continue;
        const name = token.Ident.toUpperCase().replace(/^_XLFN\./, "").replace(/^_XLWS\./, "");
        if (tokens[index + 1]?.token === "LeftParenthesis") {
            if (!localFormulaFunctions.has(name)) throw new Error(`暂不支持函数 ${name}。`);
        } else if (!names.has(name) && name !== "TRUE" && name !== "FALSE") {
            throw new Error(`暂无法解析公式中的名称 ${name}。`);
        }
    }
}

function calculateWorkbook(bytes, addresses, timezone) {
    const model = Model.fromXlsx(bytes, "本地文档", "en", timezone, "en");
    try {
        const sheetIndexes = new Map(model.getWorksheetsProperties().map((sheet, index) => [sheet.name, index]));
        const definitions = model.getDefinedNameList().filter(entry => !entry.name.match(/^_xlnm\./i));
        const names = new Set(definitions.map(entry => entry.name.toUpperCase()));
        for (const entry of definitions) checkLocalFormula(entry.formula, names);
        for (const [sheet, cells] of Object.entries(addresses)) {
            const sheetIndex = sheetIndexes.get(sheet);
            if (sheetIndex === undefined) throw new Error("计算引擎无法读取某个工作表。");
            for (const [row, column] of cells) {
                const formula = model.getCellContent(sheetIndex, row, column);
                if (!formula.startsWith("=")) throw new Error("计算引擎无法读取某个公式。");
                checkLocalFormula(formula, names);
            }
        }
        model.evaluate();
        return model.toXlsx();
    } finally {
        model.free();
    }
}
