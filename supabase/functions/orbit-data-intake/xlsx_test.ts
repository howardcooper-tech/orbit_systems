import { assertEquals, assertRejects } from "jsr:@std/assert@1.0.14";
import ExcelJS from "npm:exceljs@4.4.0";
import { parseWorkbook, workbookSheetNames } from "./xlsx.ts";

async function sampleWorkbook() {
  const workbook = new ExcelJS.Workbook();
  workbook.addWorksheet("Dashboard").addRows([["Orbit HR intake"], ["Summary only"]]);
  workbook.addWorksheet("Employee_Intake").addRows([
    ["employee_id", "first_name", "last_name", "orbit_portal_role"],
    ["EMP-001", "Ada", "Lovelace", "PILOT"],
  ]);
  return new Uint8Array(await workbook.xlsx.writeBuffer());
}

Deno.test("multi-sheet XLSX exposes worksheet names", async () => {
  const bytes = await sampleWorkbook();
  assertEquals(await workbookSheetNames(bytes), ["Dashboard", "Employee_Intake"]);
});

Deno.test("multi-sheet XLSX requires explicit worksheet selection", async () => {
  const bytes = await sampleWorkbook();
  await assertRejects(() => parseWorkbook(bytes), Error, "SHEET_SELECTION_REQUIRED");
});

Deno.test("XLSX parser reads only the explicitly selected employee worksheet", async () => {
  const bytes = await sampleWorkbook();
  const rows = await parseWorkbook(bytes, "Employee_Intake");
  assertEquals(rows, [
    ["employee_id", "first_name", "last_name", "orbit_portal_role"],
    ["EMP-001", "Ada", "Lovelace", "PILOT"],
  ]);
});

Deno.test("XLSX parser rejects unknown worksheet names", async () => {
  const bytes = await sampleWorkbook();
  await assertRejects(() => parseWorkbook(bytes, "Missing"), Error, "WORKSHEET_NOT_FOUND");
});
