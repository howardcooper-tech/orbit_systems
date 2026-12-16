import ExcelJS from "npm:exceljs@4.4.0";

export const MAX_ROWS = 5000;
export const MAX_COLUMNS = 64;
export const MAX_CELL = 2048;

export function parseCsv(input: string): string[][] {
  const rows: string[][] = [];
  let row: string[] = [], cell = "", quoted = false;
  for (let i = 0; i < input.length; i++) {
    const ch = input[i];
    if (quoted) {
      if (ch === '"' && input[i + 1] === '"') { cell += '"'; i++; }
      else if (ch === '"') quoted = false;
      else cell += ch;
    } else if (ch === '"' && cell.length === 0) quoted = true;
    else if (ch === ",") { row.push(cell); cell = ""; }
    else if (ch === "\n") { row.push(cell.replace(/\r$/, "")); rows.push(row); row = []; cell = ""; }
    else cell += ch;
    if (cell.length > MAX_CELL) throw new Error("CELL_TOO_LARGE");
  }
  if (quoted) throw new Error("MALFORMED_CSV");
  if (cell.length || row.length) { row.push(cell.replace(/\r$/, "")); rows.push(row); }
  return rows.filter((r) => r.some((v) => v.trim() !== ""));
}

export async function parseWorkbook(bytes: Uint8Array): Promise<string[][]> {
  const workbook = new ExcelJS.Workbook();
  await workbook.xlsx.load(bytes);
  const sheet = workbook.worksheets[0];
  if (!sheet) throw new Error("EMPTY_WORKBOOK");
  if (sheet.rowCount > MAX_ROWS + 1 || sheet.columnCount > MAX_COLUMNS) throw new Error("FILE_LIMIT_EXCEEDED");
  const rows: string[][] = [];
  sheet.eachRow({ includeEmpty: false }, (r) => {
    const values: string[] = [];
    r.eachCell({ includeEmpty: true }, (cell, col) => {
      if (col > MAX_COLUMNS) throw new Error("FILE_LIMIT_EXCEEDED");
      const v = cell.value;
      if (v && typeof v === "object" && ("formula" in v || "sharedFormula" in v || "hyperlink" in v)) throw new Error("FORMULA_OR_LINK_NOT_ALLOWED");
      const text = v == null ? "" : String(v);
      if (text.length > MAX_CELL) throw new Error("CELL_TOO_LARGE");
      values[col - 1] = text;
    });
    rows.push(values.map((v) => v ?? ""));
  });
  return rows;
}

export function rowsToObjects(rows: string[][]) {
  if (!rows.length) throw new Error("EMPTY_FILE");
  const headers = rows[0].map((h) => h.trim());
  if (!headers.length || headers.length > MAX_COLUMNS || headers.some((h) => !h) ||
      new Set(headers.map((h) => h.toLowerCase())).size !== headers.length) throw new Error("INVALID_HEADERS");
  if (rows.length - 1 > MAX_ROWS) throw new Error("ROW_LIMIT_EXCEEDED");
  return rows.slice(1).map((values, i) => {
    if (values.length > MAX_COLUMNS) throw new Error("COLUMN_LIMIT_EXCEEDED");
    const raw: Record<string, string> = {};
    headers.forEach((h, index) => { raw[h] = (values[index] ?? "").trim(); });
    return { rowNumber: i + 2, raw };
  });
}

export const requiredByDataset: Record<string, string[]> = {
  STUDENTS: ["source_student_id", "full_name", "school_code"],
  GUARDIANS: ["source_person_id", "email", "relationship", "source_student_id"],
  EMPLOYEES: ["employee_id", "full_name", "role"],
  DISPATCH_PERSONNEL: ["employee_id", "full_name", "role"],
};

export function normalizeRow(raw: Record<string, string>, mapping: Record<string, string>) {
  const out: Record<string, string> = {};
  for (const [field, header] of Object.entries(mapping)) {
    if (typeof header === "string" && Object.hasOwn(raw, header)) out[field] = raw[header];
  }
  return out;
}
