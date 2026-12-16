import { assertEquals, assertThrows } from "jsr:@std/assert@1.0.14";
import { parseCsv, rowsToObjects, normalizeRow, requiredByDataset } from "./parser.ts";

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
  assertEquals(requiredByDataset.STUDENTS, ["source_student_id", "full_name", "school_code"]);
  assertEquals(requiredByDataset.GUARDIANS, ["source_person_id", "email", "relationship", "source_student_id"]);
});

Deno.test("parser rejects formula injection in CSV cells", () => {
  assertThrows(() => parseCsv("name\\n=HYPERLINK(1)"));
});

Deno.test("parser enforces cell length bounds", () => {
  assertThrows(() => parseCsv("name\n" + "x".repeat(2049)));
});
