import ExcelJS from "npm:exceljs@4.4.0";

export const MAX_ROWS = 5000;
export const MAX_COLUMNS = 64;
export const MAX_CELL = 2048;

function assertSafeXlsxArchive(bytes: Uint8Array) {
  if (bytes.length < 22 || bytes[0] !== 0x50 || bytes[1] !== 0x4b) throw new Error("INVALID_XLSX_ARCHIVE");
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const min = Math.max(0, bytes.length - 65557);
  let eocd = -1;
  for (let i = bytes.length - 22; i >= min; i--) {
    if (view.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("INVALID_XLSX_ARCHIVE");
  const entries = view.getUint16(eocd + 10, true);
  const centralSize = view.getUint32(eocd + 12, true);
  const centralOffset = view.getUint32(eocd + 16, true);
  if (!entries || entries > 256 || centralSize > 20 * 1024 * 1024 || centralOffset + centralSize > eocd) throw new Error("XLSX_ARCHIVE_LIMIT_EXCEEDED");
  let cursor = centralOffset, inflated = 0;
  for (let i = 0; i < entries; i++) {
    if (cursor + 46 > bytes.length || view.getUint32(cursor, true) !== 0x02014b50) throw new Error("INVALID_XLSX_ARCHIVE");
    const compressed = view.getUint32(cursor + 20, true);
    const uncompressed = view.getUint32(cursor + 24, true);
    const nameLength = view.getUint16(cursor + 28, true);
    const extraLength = view.getUint16(cursor + 30, true);
    const commentLength = view.getUint16(cursor + 32, true);
    const name = new TextDecoder().decode(bytes.slice(cursor + 46, cursor + 46 + nameLength));
    if (name.includes("../") || name.startsWith("/") || /vbaProject\.bin|externalLinks/i.test(name)) throw new Error("UNSAFE_XLSX_ENTRY");
    if (compressed === 0 && uncompressed > 0 || compressed > 0 && uncompressed / compressed > 100) throw new Error("XLSX_ARCHIVE_RATIO_EXCEEDED");
    inflated += uncompressed;
    if (inflated > 20 * 1024 * 1024) throw new Error("XLSX_ARCHIVE_LIMIT_EXCEEDED");
    cursor += 46 + nameLength + extraLength + commentLength;
  }
  if (cursor > centralOffset + centralSize) throw new Error("INVALID_XLSX_ARCHIVE");
}

export async function workbookSheetNames(bytes: Uint8Array): Promise<string[]> {
  assertSafeXlsxArchive(bytes);
  const workbook = new ExcelJS.Workbook();
  await workbook.xlsx.load(bytes);
  return workbook.worksheets.filter((sheet) => sheet.rowCount > 0).map((sheet) => sheet.name);
}

export async function parseWorkbook(bytes: Uint8Array, sheetName?: string): Promise<string[][]> {
  assertSafeXlsxArchive(bytes);
  const workbook = new ExcelJS.Workbook();
  await workbook.xlsx.load(bytes);
  const sheets = workbook.worksheets.filter((sheet) => sheet.rowCount > 0);
  if (!sheets.length) throw new Error("EMPTY_WORKBOOK");
  if (!sheetName && sheets.length > 1) throw new Error("SHEET_SELECTION_REQUIRED");
  const sheet = sheetName ? workbook.getWorksheet(sheetName) : sheets[0];
  if (!sheet || sheet.rowCount === 0) throw new Error("WORKSHEET_NOT_FOUND");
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

