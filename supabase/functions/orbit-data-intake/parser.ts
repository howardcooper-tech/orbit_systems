export const MAX_ROWS = 5000;
export const MAX_COLUMNS = 64;
export const MAX_CELL = 2048;

const RESTRICTED_HEADER = /(?:^|[_\s-])(ssn|social.?security|dob|birth.?date|date.?of.?birth|medical|allerg|diagnos|health|disabilit|iep|504|custody|court.?order|restricted.?adult|adult.?release|pickup.?restriction|authorized.?pickup|password|passcode|token|secret|government.?id|restricted.?data|license|cdl|endorsement|background.?check|current.?age|qa.?test.?notes|assigned.?bus|supervisor.?employee|is.?also.?guardian)(?:$|[_\s-])/i;

function headerKey(value: string) {
  return value.toLowerCase().replace(/[^a-z0-9]/g, "");
}

export function isRestrictedHeader(header: string) {
  return RESTRICTED_HEADER.test(header) || /^(ssn|dob|medical|allergy|custody|password|token|secret)/i.test(headerKey(header));
}

export function parseCsv(input: string): string[][] {
  input = input.replace(/^\uFEFF/, "");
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
  const nonEmpty = rows.filter((r) => r.some((v) => v.trim() !== ""));
  if (nonEmpty.some((r) => r.some((v) => /^(?:[=+@]|-(?!\d))/.test(v.trimStart())))) throw new Error("FORMULA_TEXT_NOT_ALLOWED");
  return nonEmpty;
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
    let tenantPartitionDetected = false;
    headers.forEach((h, index) => {
      const value = (values[index] ?? "").trim();
      const key = headerKey(h);
      if (key === "tenantcode") {
        if (value) tenantPartitionDetected = true;
        return;
      }
      if (key === "restricteddatapresent") {
        if (["true", "1", "yes", "y"].includes(value.toLowerCase())) restrictedDataDetected = true;
        return;
      }
      if (isRestrictedHeader(h)) {
        if (value && !["false", "0", "no", "none", "n/a", "na"].includes(value.toLowerCase())) restrictedDataDetected = true;
        return;
      }
      raw[h] = value;
    });
    if (Object.values(raw).some((v) => /^[=+@]/.test(v.trimStart()))) throw new Error("FORMULA_TEXT_NOT_ALLOWED");
    if (restrictedDataDetected) raw._orbit_restricted_data_detected = "true";
    if (tenantPartitionDetected) raw._orbit_tenant_partition_detected = "true";
    return { rowNumber: i + 2, raw, restrictedDataDetected, tenantPartitionDetected };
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
    role: ["role", "orbitsystemrole", "orbitportalrole", "portalrole", "jobrole"],
    title: ["title", "jobtitle", "roletitle", "position"],
    department: ["department", "division"],
    school_code: ["schoolcode", "school"],
    contractor_code: ["contractorcode", "contractorid", "vendorcode", "providerid"],
    email: ["email", "emailaddress", "workemail", "workemailaddress"],
    phone: ["phone", "phonenumber", "mobile", "workphone"],
    employment_status: ["employmentstatus", "status", "employeestatus"],
  },
  DISPATCH_PERSONNEL: {
    employee_id: ["employeeid", "employeenumber", "staffid", "hrid", "personnelid"],
    full_name: ["fullname", "employeename", "staffname", "name"],
    first_name: ["firstname", "givenname"],
    last_name: ["lastname", "surname", "familyname"],
    role: ["role", "orbitsystemrole", "orbitportalrole", "portalrole", "jobrole"],
    title: ["title", "jobtitle", "roletitle", "position"],
    department: ["department", "division"],
    school_code: ["schoolcode", "school"],
    contractor_code: ["contractorcode", "contractorid", "vendorcode", "providerid"],
    email: ["email", "emailaddress", "workemail", "workemailaddress"],
    phone: ["phone", "phonenumber", "mobile", "workphone"],
    employment_status: ["employmentstatus", "status", "employeestatus"],
  },
  GUARDIANS: {
    source_person_id: ["personid", "guardianid", "contactid", "sourcepersonid"],
    full_name: ["fullname", "guardianname", "contactname", "name"],
    email: ["email", "emailaddress", "guardianemail"],
    phone: ["phone", "phonenumber", "mobile", "guardianphone"],
    relationship: ["relationship", "relationshiptostudent", "relation"],
    source_student_id: ["studentid", "studentnumber", "sisid", "sourcestudentid"],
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
  STUDENTS: ["source_student_id", "full_name", "school_code", "enrollment_status"],
  GUARDIANS: ["source_person_id", "email", "relationship", "source_student_id"],
  EMPLOYEES: ["employee_id", "full_name", "role", "employment_status"],
  DISPATCH_PERSONNEL: ["employee_id", "full_name", "role", "employment_status"],
};

export function normalizeRow(raw: Record<string, string>, mapping: Record<string, string>) {
  const out: Record<string, string> = {};
  for (const [field, header] of Object.entries(mapping)) {
    if (typeof header === "string" && Object.hasOwn(raw, header)) out[field] = raw[header];
  }
  if (!out.full_name && (out.first_name || out.last_name)) {
    out.full_name = [out.first_name, out.last_name].filter(Boolean).join(" ").trim();
  }
  return out;
}
