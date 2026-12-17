import ExcelJS from "npm:exceljs@4.4.0";

export const MAX_ROWS = 5000;
export const MAX_COLUMNS = 64;
export const MAX_CELL = 2048;

const RESTRICTED_HEADER = /(?:^|[_\\s-])(ssn|social.?security|dob|birth.?date|date.?of.?birth|medical|allerg|diagnos|health|disabilit|iep|504|custody|court.?order|restricted.?adult|adult.?release|pickup.?restriction|authorized.?pickup|password|passcode|token|secret|government.?id|license.?number)(?:$|[_\\s-])/i;

function headerKey(value: string) {
  return value.toLowerCase().replace(/[^a-z0-9]/g, "");
}

export function isRestrictedHeader(header: string) {
  return RESTRICTED_HEADER.test(header) || /^(ssn|dob|medical|allergy|custody|password|token|secret)/i.test(headerKey(header));
}

export function parseCsv(input: string): string[][] {
  input = input.replace(/^\\uFEFF/, "");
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
    else if (ch === "\\n") { row.push(cell.replace(/\\r$/, "")); rows.push(row); row = []; cell = ""; }
    else cell += ch;
    if (cell.length > MAX_CELL) throw new Error("CELL_TOO_LARGE");
  }
  if (quoted) throw new Error("MALFORMED_CSV");
  if (cell.length || row.length) { row.push(cell.replace(/\\r$/, "")); rows.push(row); }
  const nonEmpty = rows.filter((r) => r.some((v) => v.trim() !== ""));
  if (nonEmpty.some((r) => r.some((v) => /^(?:[=+@]|-(?!\\d))/.test(v.trimStart())))) throw new Error("FORMULA_TEXT_NOT_ALLOWED");
  return nonEmpty;
}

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
    if (name.includes("../") || name.startsWith("/") || /vbaProject\\.bin|externalLinks/i.test(name)) throw new Error("UNSAFE_XLSX_ENTRY");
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

export function rowsToObjects(rows: string[][]) {
  if (!rows.length) throw new Error("EMPTY_FILE");
  const headers = rows[0].map((h) => h.trim());
  if (!headers.length || headers.length > MAX_COLUMNS || headers.some((h) => !h) ||
      new Set(headers.map((h) => h.toLowerCase())).size !== headers.length) throw new Error("INVALID_HEADERS");
  if (rows.length - 1 > MAX_ROWS) throw new Error("ROW_LIMIT_EXCEEDED");
  return rows.slice(1).map((values, i) => {
    if (values.length > MAX_COLUMNS) throw new Error("COLUMN_LIMIT_EXCEEDED");
    const raw: Record<string, string> = {};
    let restrictedDataDetected = false;
    headers.forEach((h, index) => {
      const value = (values[index] ?? "").trim();
      if (isRestrictedHeader(h)) {
        if (value) restrictedDataDetected = true;
        return;
      }
      raw[h] = value;
    });
    if (Object.values(raw).some((v) => /^[=+@]/.test(v.trimStart()))) throw new Error("FORMULA_TEXT_NOT_ALLOWED");
    if (restrictedDataDetected) raw._orbit_restricted_data_detected = "true";
    return { rowNumber: i + 2, raw, restrictedDataDetected };
  });
}

const aliases: Record<string, Record<string, string[]>> = {
  STUDENTS: {
    source_student_id: ["studentid", "studentnumber", "sisid", "localstudentid", "sourceid"],
    full_name: ["fullname", "studentname", "name", "legalname"],
    school_code: ["schoolcode", "schoolid", "schoolnumber", "school"],
    grade: ["grade", "gradelevel", "currentgrade"],
    homeroom: ["homeroom", "homeroomteacher", "classroom"],
    enrollment_status: ["enrollmentstatus", "status", "studentstatus"],
  },
  EMPLOYEES: {
    employee_id: ["employeeid", "employeenumber", "staffid", "hrid", "personnelid"],
    full_name: ["fullname", "employeename", "staffname", "name"],
    first_name: ["firstname", "givenname"],
    last_name: ["lastname", "surname", "familyname"],
    role: ["role", "orbitsystemrole", "portalrole", "jobrole"],
    title: ["title", "jobtitle", "position"],
    department: ["department", "division"],
    school_code: ["schoolcode", "schoolid", "school"],
    contractor_code: ["contractorcode", "vendorcode", "providerid"],
    employment_status: ["employmentstatus", "status", "employeestatus"],
  },
  DISPATCH_PERSONNEL: {
    employee_id: ["employeeid", "employeenumber", "staffid", "hrid", "personnelid"],
    full_name: ["fullname", "employeename", "staffname", "name"],
    first_name: ["firstname", "givenname"],
    last_name: ["lastname", "surname", "familyname"],
    role: ["role", "orbitsystemrole", "portalrole", "jobrole"],
    title: ["title", "jobtitle", "position"],
    department: ["department", "division"],
    school_code: ["schoolcode", "schoolid", "school"],
    contractor_code: ["contractorcode", "vendorcode", "providerid"],
    employment_status: ["employmentstatus", "status", "employeestatus"],
  },
  GUARDIANS: {
    source_person_id: ["personid", "guardianid", "contactid", "sourcepersonid"],
    full_name: ["fullname", "guardianname", "contactname", "name"],
    email: ["email", "emailaddress", "guardianemail"],
    phone: ["phone", "phonenumber", "mobile", "guardianphone"],
    relationship: ["relationship", "relationshiptostudent", "relation"],
    source_student_id: ["studentid", "studentnumber", "sisid", "sourceStudentId".toLowerCase()],
    authorization_status: ["authorizationstatus", "status"],
    effective_from: ["effectivefrom", "startdate"],
    effective_until: ["effectiveuntil", "enddate"],
  },
};

export function suggestMapping(dataset: string, headers: string[]) {
  const profile = aliases[dataset] ?? {};
  const normalizedHeaders = new Map(headers.map((header) => [headerKey(header), header]));
  const suggestions: Record<string, string> = {};
  for (const [field, candidates] of Object.entries(profile)) {
    const match = candidates.map((candidate) => normalizedHeaders.get(candidate)).find(Boolean);
    if (match) suggestions[field] = match;
  }
  return suggestions;
}

export const allowedByDataset: Record<string, string[]> = {
  STUDENTS: ["source_student_id", "full_name", "school_code", "grade", "homeroom", "enrollment_status"],
  GUARDIANS: ["source_person_id", "full_name", "email", "phone", "relationship", "source_student_id", "authorization_status", "effective_from", "effective_until"],
  EMPLOYEES: ["employee_id", "full_name", "first_name", "last_name", "email", "phone", "role", "title", "department", "school_code", "contractor_code", "employment_status"],
  DISPATCH_PERSONNEL: ["employee_id", "full_name", "first_name", "last_name", "email", "phone", "role", "title", "department", "school_code", "contractor_code", "employment_status"],
};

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
