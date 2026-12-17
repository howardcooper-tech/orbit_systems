import { assertEquals, assertThrows } from "jsr:@std/assert@1.0.14";
import { parseCsv, rowsToObjects, normalizeRow, requiredByDataset, suggestMapping } from "./parser.ts";

Deno.test("CSV parser handles quoted commas and escaped quotes", () => {
  const matrix = parseCsv('student_id,name,note\r\nS-1,"Cooper, Jaixde","said ""hello"""\r\n');
  assertEquals(matrix, [
    ["student_id", "name", "note"],
    ["S-1", "Cooper, Jaixde", 'said "hello"'],
  ]);
});

Deno.test("CSV parser rejects unterminated quoted cells", () => {
  assertThrows(() => parseCsv('id,name\n1,"broken'));
});

Deno.test("row normalization uses explicit field mapping only", () => {
  const normalized = normalizeRow(
    { "Student Number": "S-100", "Student Name": "Synthetic Student", "Grade": "4" },
    { source_student_id: "Student Number", full_name: "Student Name", grade: "Grade" },
  );
  assertEquals(normalized, { source_student_id: "S-100", full_name: "Synthetic Student", grade: "4" });
});

Deno.test("header validation rejects duplicate and blank headers", () => {
  assertThrows(() => rowsToObjects([["ID", "id"], ["1", "2"]]));
  assertThrows(() => rowsToObjects([["ID", " "], ["1", "2"]]));
});

Deno.test("student and guardian datasets require stable external identifiers", () => {
  assertEquals(requiredByDataset.STUDENTS, ["source_student_id", "full_name", "school_code", "enrollment_status"]);
  assertEquals(requiredByDataset.GUARDIANS, ["source_person_id", "email", "relationship", "source_student_id"]);
  assertEquals(requiredByDataset.EMPLOYEES, ["employee_id", "full_name", "role", "employment_status"]);
  assertEquals(requiredByDataset.DISPATCH_PERSONNEL, ["employee_id", "full_name", "role", "employment_status"]);
});

Deno.test("parser rejects formula injection in CSV cells", () => {
  assertThrows(() => parseCsv("name\n=HYPERLINK(1)"));
});

Deno.test("parser enforces cell length bounds", () => {
  assertThrows(() => parseCsv("name\n" + "x".repeat(2049)));
});

Deno.test("restricted identity and safety columns are removed from staged payloads", () => {
  const rows = rowsToObjects([["Student ID", "Student Name", "SSN", "DOB", "Custody Restriction", "Medical Allergy"], ["S-1", "Synthetic Student", "not-retained", "not-retained", "restricted", "not-retained"]]);
  assertEquals(rows[0].raw, {
    "Student ID": "S-1",
    "Student Name": "Synthetic Student",
    _orbit_restricted_data_detected: "true",
  });
  assertEquals(rows[0].restrictedDataDetected, true);
});

Deno.test("empty restricted columns do not block ordinary roster intake", () => {
  const rows = rowsToObjects([["Student ID", "Student Name", "SSN"], ["S-1", "Synthetic Student", ""]]);
  assertEquals(rows[0].restrictedDataDetected, false);
  assertEquals(rows[0].raw, { "Student ID": "S-1", "Student Name": "Synthetic Student" });
});

Deno.test("HR worksheet headers receive suggestions but not automatic mappings", () => {
  assertEquals(suggestMapping("EMPLOYEES", ["Employee ID", "Employee Name", "Role", "Job Title", "Employment Status"]), {
    employee_id: "Employee ID",
    full_name: "Employee Name",
    role: "Role",
    title: "Job Title",
    employment_status: "Employment Status",
  });
});

Deno.test("mixed-tenant exports are marked for mandatory tenant splitting", () => {
  const rows = rowsToObjects([["Employee ID", "Tenant Code"], ["E-1", "DUVAL-SIM"]]);
  assertEquals(rows[0].raw, { "Employee ID": "E-1", _orbit_tenant_partition_detected: "true" });
  assertEquals(rows[0].tenantPartitionDetected, true);
});

Deno.test("Orbit HR workbook headers map without turning source roles into access grants", () => {
  const mapping = suggestMapping("EMPLOYEES", [
    "employee_id", "first_name", "last_name", "role_title", "orbit_portal_role",
    "work_email", "phone_number", "employment_status", "contractor_id", "school_code",
  ]);
  assertEquals(mapping, {
    employee_id: "employee_id",
    first_name: "first_name",
    last_name: "last_name",
    role: "orbit_portal_role",
    title: "role_title",
    school_code: "school_code",
    contractor_code: "contractor_id",
    email: "work_email",
    phone: "phone_number",
    employment_status: "employment_status",
  });
});

Deno.test("employee full name is derived from mapped first and last names", () => {
  const mapping = suggestMapping("EMPLOYEES", ["first_name", "last_name"]);
  assertEquals(normalizeRow({ first_name: "Ada", last_name: "Lovelace" }, mapping), {
    first_name: "Ada",
    last_name: "Lovelace",
    full_name: "Ada Lovelace",
  });
});

Deno.test("safe restricted-data marker holds true rows but not false rows", () => {
  const rows = rowsToObjects([["student_id", "restricted_data_present"], ["S-1", "true"], ["S-2", "false"]]);
  assertEquals(rows[0].restrictedDataDetected, true);
  assertEquals(rows[1].restrictedDataDetected, false);
});

Deno.test("false or none safety flags do not create false-positive holds", () => {
  const rows = rowsToObjects([
    ["requires_adult_release", "restricted_adult_flag", "medical_alert_flag"],
    ["false", "none", "none"],
    ["true", "no_contact", "none"],
  ]);
  assertEquals(rows[0].restrictedDataDetected, false);
  assertEquals(rows[1].restrictedDataDetected, true);
});
