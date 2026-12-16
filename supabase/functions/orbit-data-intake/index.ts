import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient, SupabaseClient } from "jsr:@supabase/supabase-js@2";
import ExcelJS from "npm:exceljs@4.4.0";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const MAX_BYTES = 10 * 1024 * 1024;
const MAX_ROWS = 5000;
const MAX_COLUMNS = 64;
const MAX_CELL = 2048;
const BUCKET = "orbit-intake-quarantine";

type Portal = "CENTRAL" | "CONTROL" | "COMMAND" | "BAY";
type Dataset = "STUDENTS" | "GUARDIANS" | "EMPLOYEES" | "DISPATCH_PERSONNEL";
type Actor = { id: string; tenantId: string; role: string; contractorId: string | null; schoolId: string | null; portal: Portal; parentPortal: "CENTRAL" | "CONTROL" | null };

const originAllowlist = (Deno.env.get("ORBIT_INTAKE_ALLOWED_ORIGINS") ?? "")
  .split(",").map((x) => x.trim()).filter(Boolean);

function headers(req: Request) {
  const origin = req.headers.get("origin") ?? "";
  const h: Record<string, string> = {
    "Content-Type": "application/json",
    "Vary": "Origin",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "GET, POST, PUT, OPTIONS",
  };
  if (origin && originAllowlist.includes(origin)) h["Access-Control-Allow-Origin"] = origin;
  return h;
}
function reply(req: Request, body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: headers(req) });
}
function fail(req: Request, code: string, status: number, message: string) {
  return reply(req, { ok: false, error: code, message }, status);
}
function serviceClient() {
  return createClient(SUPABASE_URL, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });
}
function userClient(token: string) {
  return createClient(SUPABASE_URL, ANON, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: `Bearer ${token}` } },
  });
}
function safeFileName(name: string) {
  return name.normalize("NFKC").replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 120) || "upload";
}
function isObject(v: unknown): v is Record<string, unknown> {
  return !!v && typeof v === "object" && !Array.isArray(v);
}
async function authorize(req: Request, portalInput: unknown, parentPortalInput: unknown): Promise<{ actor?: Actor; error?: { code: string; status: number; message: string } }> {
  const token = req.headers.get("authorization")?.replace(/^Bearer\s+/i, "") ?? "";
  if (!token) return { error: { code: "AUTH_REQUIRED", status: 401, message: "Sign in to use Orbit intake." } };
  const user = userClient(token);
  const { data: authData, error: authError } = await user.auth.getUser(token);
  if (authError || !authData.user) return { error: { code: "INVALID_SESSION", status: 401, message: "Your session is invalid or expired." } };

  const [{ data: tenant, error: tenantError }, { data: role, error: roleError }, { data: staff, error: staffError }] = await Promise.all([
    user.rpc("jwt_tenant_id"),
    user.rpc("get_my_role"),
    user.from("staff_profiles").select("id,tenant_id,contractor_id,school_id,is_active,archived_at").eq("id", authData.user.id).maybeSingle(),
  ]);
  if (tenantError || roleError || staffError || !tenant || !role || !staff ||
      staff.tenant_id !== tenant || staff.is_active !== true || staff.archived_at) {
    return { error: { code: "ACTIVE_TENANT_STAFF_REQUIRED", status: 403, message: "An active staff assignment in the current tenant is required." } };
  }
  const portal = String(portalInput ?? "").toUpperCase() as Portal;
  if (!["CENTRAL", "CONTROL", "COMMAND", "BAY"].includes(portal)) {
    return { error: { code: "INVALID_PORTAL", status: 400, message: "Choose a valid intake portal." } };
  }
  const r = String(role);
  if (portal === "CENTRAL" && !["Central", "Superintendent", "Principal"].includes(r)) {
    return { error: { code: "CENTRAL_INTAKE_AUTHORITY_REQUIRED", status: 403, message: "Central intake requires an authorized district or school administrator." } };
  }
  let parentPortal: "CENTRAL" | "CONTROL" | null = null;
  if (portal === "COMMAND") {
    parentPortal = String(parentPortalInput ?? "CENTRAL").toUpperCase() as "CENTRAL" | "CONTROL";
    if (!["CENTRAL", "CONTROL"].includes(parentPortal) || !["Command", "Superintendent"].includes(r)) {
      return { error: { code: "COMMAND_INTAKE_AUTHORITY_REQUIRED", status: 403, message: "Command intake requires delegated authority from Central or Control." } };
    }
    if (parentPortal === "CONTROL") {
      if (!staff.contractor_id) return { error: { code: "COMMAND_CONTRACTOR_SCOPE_REQUIRED", status: 403, message: "Command must inherit an assigned contractor scope." } };
      const { data: allowed, error } = await user.rpc("orbit_has_operator_permission", {
        p_permission_code: "ROSTER_SYNC_FORCE", p_scope_type: "CONTRACTOR", p_scope_id: staff.contractor_id,
      });
      if (error || allowed !== true) return { error: { code: "COMMAND_PARENT_PERMISSION_REQUIRED", status: 403, message: "The parent Control contractor must delegate roster intake permission." } };
    }
  }
  if (portal === "CONTROL") {
    if (r !== "Control" || !staff.contractor_id) {
      return { error: { code: "CONTROL_CONTRACTOR_SCOPE_REQUIRED", status: 403, message: "Control intake requires an assigned contractor." } };
    }
    const { data: allowed, error } = await user.rpc("orbit_has_operator_permission", {
      p_permission_code: "ROSTER_SYNC_FORCE",
      p_scope_type: "CONTRACTOR",
      p_scope_id: staff.contractor_id,
    });
    if (error || allowed !== true) return { error: { code: "CONTROL_INTAKE_PERMISSION_REQUIRED", status: 403, message: "The contractor roster-sync permission is required." } };
  }
  if (portal === "BAY" && Deno.env.get("ORBIT_BAY_INTAKE_ENABLED") !== "true") {
    return { error: { code: "BAY_INTAKE_NOT_ENABLED", status: 403, message: "Bay intake is reserved for a future capability grant." } };
  }
  return { actor: { id: authData.user.id, tenantId: tenant, role: r, contractorId: staff.contractor_id, schoolId: staff.school_id, portal, parentPortal: portal === "COMMAND" ? parentPortal : null } };
}
function parseCsv(input: string): string[][] {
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
async function parseWorkbook(bytes: Uint8Array): Promise<string[][]> {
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
function rowsToObjects(rows: string[][]) {
  if (!rows.length) throw new Error("EMPTY_FILE");
  const headers = rows[0].map((h) => h.trim());
  if (!headers.length || headers.length > MAX_COLUMNS || headers.some((h) => !h) ||
      new Set(headers.map((h) => h.toLowerCase())).size !== headers.length) throw new Error("INVALID_HEADERS");
  if (rows.length - 1 > MAX_ROWS) throw new Error("ROW_LIMIT_EXCEEDED");
  return rows.slice(1).map((values, i) => {
    if (values.length > MAX_COLUMNS) throw new Error("COLUMN_LIMIT_EXCEEDED");
    const obj: Record<string, string> = {};
    headers.forEach((h, index) => { obj[h] = (values[index] ?? "").trim(); });
    return { rowNumber: i + 2, raw: obj };
  });
}
const requiredByDataset: Record<Dataset, string[]> = {
  STUDENTS: ["source_student_id", "full_name", "school_code"],
  GUARDIANS: ["source_person_id", "email", "relationship", "source_student_id"],
  EMPLOYEES: ["employee_id", "full_name", "role"],
  DISPATCH_PERSONNEL: ["employee_id", "full_name", "role"],
};
function normalizeRow(raw: Record<string, string>, mapping: Record<string, string>) {
  const out: Record<string, string> = {};
  for (const [field, header] of Object.entries(mapping)) {
    if (typeof header === "string" && Object.hasOwn(raw, header)) out[field] = raw[header];
  }
  return out;
}
async function audit(db: SupabaseClient, actor: Actor, batchId: string, eventType: string, eventData: Record<string, unknown> = {}) {
  const { error } = await db.from("orbit_intake_audit_events").insert({
    tenant_id: actor.tenantId, batch_id: batchId, actor_id: actor.id, event_type: eventType, event_data: eventData,
  });
  if (error) console.error("intake audit write failed", { code: error.code, eventType });
}
async function getBatch(db: SupabaseClient, actor: Actor, batchId: string) {
  let query = db.from("orbit_intake_batches").select("*").eq("id", batchId).eq("tenant_id", actor.tenantId);
  if (actor.portal === "CENTRAL") query = query.or("portal_source.eq.CENTRAL,and(portal_source.eq.COMMAND,parent_portal.eq.CENTRAL)");
  else if (actor.portal === "CONTROL") query = query.or("portal_source.eq.CONTROL,and(portal_source.eq.COMMAND,parent_portal.eq.CONTROL)").eq("scope_type", "CONTRACTOR").eq("scope_id", actor.contractorId);
  else query = query.eq("portal_source", actor.portal);
  if (actor.portal === "COMMAND") query = query.eq("parent_portal", actor.parentPortal);
  const { data, error } = await query.maybeSingle();
  if (error) throw new Error("BATCH_LOOKUP_FAILED");
  if (!data) throw new Error("BATCH_NOT_FOUND");
  return data;
}
function mapError(e: unknown) {
  const m = e instanceof Error ? e.message : "INTAKE_FAILED";
  const known: Record<string, [number, string]> = {
    BATCH_NOT_FOUND: [404, "The intake batch was not found in this tenant."],
    FILE_LIMIT_EXCEEDED: [413, "The file exceeds the supported row, column, or workbook limits."],
    ROW_LIMIT_EXCEEDED: [413, "The file contains more than 5,000 data rows."],
    COLUMN_LIMIT_EXCEEDED: [413, "The file contains more than 64 columns."],
    CELL_TOO_LARGE: [413, "A cell exceeds the 2,048-character limit."],
    INVALID_HEADERS: [400, "The first row must contain unique, non-empty column names."],
    MALFORMED_CSV: [400, "The CSV contains an unterminated quoted field."],
    FORMULA_OR_LINK_NOT_ALLOWED: [400, "Workbook formulas and external links are not accepted."],
    EMPTY_WORKBOOK: [400, "The workbook contains no readable worksheet."],
    EMPTY_FILE: [400, "The uploaded file contains no header row."],
    BATCH_STATE_INVALID: [409, "The batch is not in a state that allows this operation."],
    MAPPING_REQUIRED: [409, "Map the required source columns before validation."],
    SOURCE_NOT_FOUND: [404, "The source profile was not found in this tenant."],
    CONNECTOR_NOT_CONFIGURED: [409, "The database connector is not configured. The request remains safely queued."],
  };
  const [status, message] = known[m] ?? [400, "Orbit could not process this intake request."];
  return { code: m, status, message };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: headers(req) });
  if (!SUPABASE_URL || !ANON || !SERVICE) return fail(req, "SERVER_CONFIGURATION_ERROR", 500, "Orbit intake is not configured.");
  if (!["GET", "POST", "PUT"].includes(req.method)) return fail(req, "METHOD_NOT_ALLOWED", 405, "Method not allowed.");

  const url = new globalThis.URL(req.url);
  const parts = url.pathname.split("/").filter(Boolean);
  const action = parts.at(-1) ?? "";
  const knownActions = new Set(["batches","sources","upload","parse","mapping","validate","approve","sync","schedule"]);
  const batchId = parts.at(-2) === "orbit-data-intake" ? "" : knownActions.has(action) ? (parts.at(-2) ?? "") : action;
  let body: Record<string, unknown> = {};
  if (req.method !== "GET" && !req.headers.get("content-type")?.includes("multipart/form-data")) {
    try { const value = await req.json(); if (!isObject(value)) return fail(req, "INVALID_REQUEST", 400, "A JSON object is required."); body = value; }
    catch { return fail(req, "INVALID_REQUEST", 400, "The request body could not be read."); }
  }

  const auth = await authorize(req, body.portalSource ?? url.searchParams.get("portal"), body.parentPortal ?? url.searchParams.get("parentPortal"));
  if (auth.error) return fail(req, auth.error.code, auth.error.status, auth.error.message);
  const actor = auth.actor!;
  const db = serviceClient();

  try {
    if (req.method === "GET" && action === "batches") {
      let query = db.from("orbit_intake_batches").select("id,portal_source,parent_portal,dataset_type,intake_mode,status,counts,created_at,updated_at,sync_request_id").eq("tenant_id", actor.tenantId).order("created_at", { ascending: false }).limit(100);
      if (actor.portal === "CENTRAL") query = query.or("portal_source.eq.CENTRAL,and(portal_source.eq.COMMAND,parent_portal.eq.CENTRAL)");
      else if (actor.portal === "CONTROL") query = query.or("portal_source.eq.CONTROL,and(portal_source.eq.COMMAND,parent_portal.eq.CONTROL)").eq("scope_type", "CONTRACTOR").eq("scope_id", actor.contractorId);
      else query = query.eq("portal_source", actor.portal);
      if (actor.portal === "COMMAND") query = query.eq("parent_portal", actor.parentPortal);
      const { data, error } = await query;
      if (error) return fail(req, "BATCH_LIST_FAILED", 500, "The intake history could not be loaded.");
      return reply(req, { ok: true, batches: data ?? [] });
    }

    if (req.method === "GET" && action === "sources") {
      let query = db.from("orbit_integration_sources").select("id,source_code,display_name,provider_type,connection_mode,status,configuration,created_at").eq("tenant_id", actor.tenantId).order("created_at", { ascending: false }).limit(100);
      const { data, error } = await query;
      if (error) return fail(req, "SOURCE_LIST_FAILED", 500, "The source profile list could not be loaded.");
      const visible = (data ?? []).filter((source) => {
        const cfg = isObject(source.configuration) ? source.configuration : {};
        if (cfg.intake_owner_portal !== actor.portal && !(actor.portal === "CENTRAL" && cfg.intake_owner_portal === "COMMAND" && cfg.parent_portal === "CENTRAL") &&
            !(actor.portal === "CONTROL" && cfg.intake_owner_portal === "COMMAND" && cfg.parent_portal === "CONTROL")) return false;
        return actor.portal !== "CONTROL" || cfg.scope_id === actor.contractorId;
      });
      return reply(req, { ok: true, sources: visible });
    }

    if (req.method === "POST" && action === "sources") {
      const sourceCode = typeof body.sourceCode === "string" ? body.sourceCode.trim().toUpperCase() : "";
      const displayName = typeof body.displayName === "string" ? body.displayName.trim() : "";
      const providerType = actor.portal === "CENTRAL" || actor.portal === "COMMAND" ? "SIS" : "IDENTITY";
      if (!/^[A-Z0-9_-]{2,40}$/.test(sourceCode) || !displayName || displayName.length > 120) return fail(req, "INVALID_SOURCE_PROFILE", 400, "Provide a source code and display name.");
      const { data, error } = await db.from("orbit_integration_sources").insert({
        tenant_id: actor.tenantId, source_code: sourceCode, display_name: displayName,
        provider_type: providerType, connection_mode: "MANUAL", status: "ACTIVE",
        configuration: { connector_status: "NOT_CONFIGURED", roster_sync_enabled: false, schedule_requested: false, intake_owner_portal: actor.portal, parent_portal: actor.parentPortal, scope_type: actor.portal === "CONTROL" || actor.parentPortal === "CONTROL" ? "CONTRACTOR" : "DISTRICT", scope_id: actor.portal === "CONTROL" || actor.parentPortal === "CONTROL" ? actor.contractorId : actor.tenantId },
      }).select("id,source_code,display_name,provider_type,connection_mode,status,configuration").single();
      if (error) return fail(req, "SOURCE_PROFILE_CREATE_FAILED", 409, "The source profile could not be created. Check for an existing source code.");
      const { error: auditError } = await db.from("orbit_overlay_audit_events").insert({
        tenant_id: actor.tenantId, event_type: "INTAKE_SOURCE_PROFILE_CREATED", actor_id: actor.id, source_id: data.id,
        data_domain: "IDENTITY_ACCESS", event_data: { portal_source: actor.portal, provider_type: providerType, connector_status: "NOT_CONFIGURED" },
      });
      if (auditError) console.error("source audit write failed", { code: auditError.code });
      return reply(req, { ok: true, source: data, connectorStatus: "NOT_CONFIGURED" }, 201);
    }

    if (req.method === "PUT" && action === "schedule" && batchId) {
      const sourceId = batchId;
      const cadence = String(body.cadence ?? "").toLowerCase();
      if (!["hourly", "daily", "weekly"].includes(cadence)) return fail(req, "INVALID_SYNC_CADENCE", 400, "Choose hourly, daily, or weekly.");
      let sourceQuery = db.from("orbit_integration_sources").select("id,configuration").eq("id", sourceId).eq("tenant_id", actor.tenantId);
      const { data: source, error: sourceError } = await sourceQuery.maybeSingle();
      if (sourceError || !source) throw new Error("SOURCE_NOT_FOUND");
      const configuration = isObject(source.configuration) ? source.configuration : {};
      const nextConfig = { ...configuration, schedule_requested: body.enabled === true, schedule_cadence: cadence, roster_sync_enabled: false, connector_status: "NOT_CONFIGURED" };
      const { error } = await db.from("orbit_integration_sources").update({ configuration: nextConfig, updated_at: new Date().toISOString() }).eq("id", sourceId).eq("tenant_id", actor.tenantId);
      if (error) return fail(req, "SCHEDULE_SAVE_FAILED", 500, "The requested sync schedule could not be saved.");
      await db.from("orbit_overlay_audit_events").insert({
        tenant_id: actor.tenantId, event_type: "INTAKE_SYNC_SCHEDULE_REQUESTED", actor_id: actor.id, source_id: sourceId,
        data_domain: "IDENTITY_ACCESS", event_data: { cadence, requested_enabled: body.enabled === true, effective_enabled: false, reason: "CONNECTOR_NOT_CONFIGURED" },
      });
      return reply(req, { ok: true, sourceId, requested: body.enabled === true, enabled: false, cadence, connectorStatus: "NOT_CONFIGURED", message: "Schedule preference saved. Automatic runs remain disabled until a secure read-only connector is configured and verified." });
    }

    if (req.method === "POST" && action === "batches") {
      const dataset = String(body.datasetType ?? "").toUpperCase() as Dataset;
      const mode = String(body.mode ?? "MANUAL_FILE").toUpperCase();
      const allowedDatasets: Dataset[] = ["STUDENTS", "GUARDIANS", "EMPLOYEES", "DISPATCH_PERSONNEL"];
      if (!allowedDatasets.includes(dataset) || !["MANUAL_FILE", "DATABASE_MIGRATION", "RECURRING_SYNC"].includes(mode)) return fail(req, "INVALID_BATCH_REQUEST", 400, "Choose a supported dataset and intake mode.");
      const scopeType = actor.portal === "CONTROL" || (actor.portal === "COMMAND" && actor.parentPortal === "CONTROL") ? "CONTRACTOR" : actor.portal === "COMMAND" ? (actor.schoolId ? "SCHOOL" : "DISTRICT") : actor.portal === "CENTRAL" ? "DISTRICT" : "TENANT";
      const scopeId = scopeType === "CONTRACTOR" ? actor.contractorId : scopeType === "SCHOOL" ? actor.schoolId : actor.tenantId;
      if ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && !scopeId) return fail(req, "CONTROL_CONTRACTOR_SCOPE_REQUIRED", 403, "The staff member has no contractor assignment.");
      const sourceId = typeof body.sourceId === "string" ? body.sourceId : null;
      if (mode !== "MANUAL_FILE" && !sourceId) return fail(req, "SOURCE_REQUIRED", 400, "Database migration and recurring sync require a configured source profile.");
      if (sourceId) {
        const { data: source, error: sourceError } = await db.from("orbit_integration_sources").select("id,configuration").eq("id", sourceId).eq("tenant_id", actor.tenantId).maybeSingle();
        const cfg = source && isObject(source.configuration) ? source.configuration : {};
        if (sourceError || !source || cfg.intake_owner_portal !== actor.portal ||
            (actor.portal === "COMMAND" && cfg.parent_portal !== actor.parentPortal) ||
            ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && cfg.scope_id !== actor.contractorId)) return fail(req, "SOURCE_NOT_FOUND", 404, "The source profile is not available in this module and tenant scope.");
      }
      const { data, error } = await db.from("orbit_intake_batches").insert({
        tenant_id: actor.tenantId, created_by: actor.id, portal_source: actor.portal, parent_portal: actor.parentPortal,
        dataset_type: dataset, intake_mode: mode, status: "CREATED",
        scope_type: scopeType, scope_id: scopeId, idempotency_key: typeof body.idempotencyKey === "string" ? body.idempotencyKey.slice(0,128) : null,
        source_id: sourceId,
      }).select("id,status,dataset_type,intake_mode,portal_source,created_at").single();
      if (error) return fail(req, "BATCH_CREATE_FAILED", 400, "Orbit could not create the intake batch. Check the source and request details.");
      await audit(db, actor, data.id, "INTAKE_BATCH_CREATED", { dataset_type: dataset, intake_mode: mode, portal_source: actor.portal });
      return reply(req, { ok: true, batch: data }, 201);
    }

    if (req.method === "POST" && batchId && action === "upload") {
      const batch = await getBatch(db, actor, batchId);
      if (batch.status !== "CREATED" && batch.status !== "QUARANTINED") throw new Error("BATCH_STATE_INVALID");
      const form = await req.formData();
      const file = form.get("file");
      if (!(file instanceof File)) return fail(req, "FILE_REQUIRED", 400, "Choose a CSV or XLSX file.");
      if (file.size < 1 || file.size > MAX_BYTES) throw new Error("FILE_LIMIT_EXCEEDED");
      const name = safeFileName(file.name);
      const ext = name.toLowerCase().split(".").pop();
      if (!["csv", "xlsx"].includes(ext ?? "")) return fail(req, "UNSUPPORTED_FILE_TYPE", 415, "Upload a CSV or XLSX file. Database migration uses a configured read-only source connector.");
      const bytes = new Uint8Array(await file.arrayBuffer());
      const digest = await crypto.subtle.digest("SHA-256", bytes);
      const sha = [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
      const path = `${actor.tenantId}/${batchId}/${crypto.randomUUID()}-${name}`;
      const { error: storageError } = await db.storage.from(BUCKET).upload(path, bytes, { contentType: ext === "csv" ? "text/csv" : "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", upsert: false });
      if (storageError) return fail(req, "QUARANTINE_UPLOAD_FAILED", 500, "The file could not be securely quarantined.");
      const { error } = await db.from("orbit_intake_batches").update({
        status: "QUARANTINED", storage_path: path, file_name: name, file_size_bytes: file.size, file_sha256: sha, updated_at: new Date().toISOString(),
      }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (error) { await db.storage.from(BUCKET).remove([path]); return fail(req, "BATCH_UPDATE_FAILED", 500, "The quarantined file could not be attached to the batch."); }
      await audit(db, actor, batchId, "INTAKE_FILE_QUARANTINED", { file_name: name, file_size_bytes: file.size, sha256: sha });
      return reply(req, { ok: true, batchId, status: "QUARANTINED", fileName: name, sizeBytes: file.size }, 202);
    }

    if (req.method === "POST" && batchId && action === "parse") {
      const batch = await getBatch(db, actor, batchId);
      if (batch.status !== "QUARANTINED" || !batch.storage_path) throw new Error("BATCH_STATE_INVALID");
      const { data: file, error } = await db.storage.from(BUCKET).download(batch.storage_path);
      if (error || !file) return fail(req, "QUARANTINE_READ_FAILED", 500, "The quarantined file could not be read.");
      const bytes = new Uint8Array(await file.arrayBuffer());
      const ext = String(batch.file_name).toLowerCase().split(".").pop();
      const matrix = ext === "csv" ? parseCsv(new TextDecoder("utf-8", { fatal: true }).decode(bytes)) : await parseWorkbook(bytes);
      const parsed = rowsToObjects(matrix);
      const inserts = parsed.map((r) => ({
        tenant_id: actor.tenantId, batch_id: batchId, row_number: r.rowNumber,
        raw_payload: r.raw, normalized_payload: {}, validation_issues: [], row_status: "PENDING", change_action: "UNASSESSED",
      }));
      const { error: clearError } = await db.from("orbit_intake_staged_rows").delete().eq("tenant_id", actor.tenantId).eq("batch_id", batchId);
      if (clearError) return fail(req, "STAGING_RESET_FAILED", 500, "Existing staged rows could not be safely replaced.");
      for (let i = 0; i < inserts.length; i += 250) {
        const { error: insertError } = await db.from("orbit_intake_staged_rows").insert(inserts.slice(i, i + 250));
        if (insertError) return fail(req, "STAGING_WRITE_FAILED", 500, "The parsed rows could not be staged.");
      }
      await db.from("orbit_intake_batches").update({ status: "PARSED", counts: { total: parsed.length }, updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      await audit(db, actor, batchId, "INTAKE_FILE_PARSED", { row_count: parsed.length, file_sha256: batch.file_sha256 });
      return reply(req, { ok: true, batchId, status: "PARSED", rows: parsed.length, headers: matrix[0] }, 202);
    }

    if (req.method === "PUT" && batchId && action === "mapping") {
      const batch = await getBatch(db, actor, batchId);
      if (!["PARSED", "MAPPED"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const mapping = body.mapping;
      if (!isObject(mapping) || Object.keys(mapping).length > MAX_COLUMNS) return fail(req, "INVALID_MAPPING", 400, "Provide a valid field-to-column mapping.");
      const { error } = await db.from("orbit_intake_batches").update({ mapping, status: "MAPPED", updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (error) return fail(req, "MAPPING_SAVE_FAILED", 500, "The field mapping could not be saved.");
      await audit(db, actor, batchId, "INTAKE_MAPPING_SAVED", { mapped_fields: Object.keys(mapping) });
      return reply(req, { ok: true, batchId, status: "MAPPED" });
    }

    if (req.method === "POST" && batchId && action === "validate") {
      const batch = await getBatch(db, actor, batchId);
      if (!["PARSED", "MAPPED"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const mapping = isObject(batch.mapping) ? batch.mapping as Record<string,string> : {};
      if (!Object.keys(mapping).length) throw new Error("MAPPING_REQUIRED");
      const { data: staged, error } = await db.from("orbit_intake_staged_rows").select("id,row_number,raw_payload").eq("tenant_id", actor.tenantId).eq("batch_id", batchId).order("row_number");
      if (error || !staged) return fail(req, "STAGING_READ_FAILED", 500, "Staged rows could not be read.");
      const required = requiredByDataset[batch.dataset_type as Dataset];
      const seen = new Set<string>();
      let valid = 0, invalid = 0, duplicates = 0;
      for (const row of staged) {
        const normalized = normalizeRow(row.raw_payload as Record<string,string>, mapping);
        const issues: Array<{ field: string; code: string }> = [];
        for (const field of required) if (!normalized[field]?.trim()) issues.push({ field, code: "REQUIRED_FIELD_MISSING" });
        const keyField = batch.dataset_type === "STUDENTS" ? "source_student_id" : batch.dataset_type === "GUARDIANS" ? "source_person_id" : "employee_id";
        const key = normalized[keyField]?.trim().toLowerCase() ?? "";
        if (key && seen.has(key)) issues.push({ field: keyField, code: "DUPLICATE_SOURCE_KEY_IN_BATCH" });
        if (key) seen.add(key);
        if (normalized.email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(normalized.email)) issues.push({ field: "email", code: "INVALID_EMAIL_FORMAT" });
        const rowStatus = issues.some((x) => x.code === "DUPLICATE_SOURCE_KEY_IN_BATCH") ? "DUPLICATE" : issues.length ? "INVALID" : "VALID";
        if (rowStatus === "VALID") valid++; else if (rowStatus === "DUPLICATE") duplicates++; else invalid++;
        const { error: rowError } = await db.from("orbit_intake_staged_rows").update({
          normalized_payload: normalized, validation_issues: issues, row_status: rowStatus,
          change_action: rowStatus === "VALID" ? "CREATE" : rowStatus === "DUPLICATE" ? "CONFLICT" : "UNASSESSED",
        }).eq("id", row.id).eq("tenant_id", actor.tenantId);
        if (rowError) return fail(req, "VALIDATION_WRITE_FAILED", 500, "Validation results could not be saved.");
      }
      const counts = { total: staged.length, valid, invalid, duplicates, conflicts: 0, updates: 0, creates: valid };
      const status = invalid || duplicates ? "AWAITING_REVIEW" : "VALIDATED";
      await db.from("orbit_intake_batches").update({ status, counts, updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      await audit(db, actor, batchId, "INTAKE_BATCH_VALIDATED", counts);
      return reply(req, { ok: true, batchId, status, counts, note: "Validation does not create Auth users, student accounts, guardian bindings, or employee login accounts." });
    }

    if (req.method === "POST" && batchId && action === "approve") {
      const batch = await getBatch(db, actor, batchId);
      if (!["VALIDATED", "AWAITING_REVIEW"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const counts = isObject(batch.counts) ? batch.counts : {};
      if (Number(counts.invalid ?? 0) > 0 || Number(counts.duplicates ?? 0) > 0 || Number(counts.valid ?? 0) < 1) {
        return fail(req, "BATCH_REQUIRES_RESOLUTION", 409, "Resolve invalid and duplicate rows before approving this batch.");
      }
      const { data: request, error: requestError } = await db.from("orbit_roster_sync_requests").insert({
        tenant_id: actor.tenantId, source_id: batch.source_id, requested_by: actor.id,
        portal_source: actor.portal, sync_mode: "MANUAL", scope_type: batch.scope_type, scope_id: batch.scope_id,
        status: "WAITING_FOR_CONNECTOR",
        metadata: { intake_batch_id: batchId, dataset_type: batch.dataset_type, approved_by: actor.id, approved_at: new Date().toISOString(), staged_row_count: counts.valid },
      }).select("id,status").single();
      if (requestError) return fail(req, "SYNC_QUEUE_FAILED", 500, "The approved batch could not be placed in the roster sync queue.");
      const { error } = await db.from("orbit_intake_batches").update({
        status: "APPROVED_FOR_SYNC", sync_request_id: request.id, reviewed_by: actor.id,
        reviewed_at: new Date().toISOString(), updated_at: new Date().toISOString(),
      }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (error) return fail(req, "BATCH_APPROVAL_FAILED", 500, "The batch approval could not be recorded.");
      await audit(db, actor, batchId, "INTAKE_BATCH_APPROVED_FOR_SYNC", { sync_request_id: request.id, staged_row_count: counts.valid });
      return reply(req, { ok: true, batchId, status: "APPROVED_FOR_SYNC", syncRequestId: request.id, connectorStatus: "WAITING_FOR_CONNECTOR", note: "The batch is approved and queued. Canonical roster writes remain disabled until the tenant's source adapter and field reconciliation are enabled." }, 202);
    }

    if (req.method === "POST" && batchId && action === "sync") {
      const batch = await getBatch(db, actor, batchId);
      if (batch.intake_mode === "MANUAL_FILE") return fail(req, "NOT_A_DATABASE_SOURCE", 400, "This batch was created from a file, not a database source.");
      if (!batch.source_id) return fail(req, "SOURCE_REQUIRED", 400, "Select a configured database source profile.");
      const { data: source, error: sourceError } = await db.from("orbit_integration_sources").select("id,connection_mode,status,configuration").eq("id", batch.source_id).eq("tenant_id", actor.tenantId).maybeSingle();
      if (sourceError || !source) throw new Error("SOURCE_NOT_FOUND");
      const sourceConfig = isObject(source.configuration) ? source.configuration : {};
      if (sourceConfig.intake_owner_portal !== actor.portal || (actor.portal === "COMMAND" && sourceConfig.parent_portal !== actor.parentPortal) ||
          ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && sourceConfig.scope_id !== actor.contractorId)) throw new Error("SOURCE_NOT_FOUND");
      const mode = batch.intake_mode === "DATABASE_MIGRATION" ? "FULL" : "DELTA";
      const { data: request, error } = await userClient(req.headers.get("authorization")!.replace(/^Bearer\s+/i, "")).rpc("orbit_request_roster_sync", {
        p_portal_source: actor.portal, p_source_id: source.id, p_mode: mode, p_scope_type: batch.scope_type, p_scope_id: batch.scope_id,
      });
      if (error) return fail(req, "SYNC_REQUEST_DENIED", 403, "The database sync request was denied by Orbit's roster-sync authorization.");
      await db.from("orbit_intake_batches").update({ status: "APPROVED_FOR_SYNC", sync_request_id: request.request_id, updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      await audit(db, actor, batchId, "INTAKE_DATABASE_SYNC_QUEUED", { sync_request_id: request.request_id, sync_mode: mode });
      return reply(req, { ok: true, batchId, syncRequest: request, connectorStatus: source.connection_mode === "MANUAL" ? "WAITING_FOR_CONNECTOR" : "QUEUED" }, 202);
    }

    if (req.method === "GET" && batchId) {
      const batch = await getBatch(db, actor, batchId);
      const { data: rows, error } = await db.from("orbit_intake_staged_rows").select("id,row_number,normalized_payload,validation_issues,row_status,change_action").eq("tenant_id", actor.tenantId).eq("batch_id", batchId).order("row_number").limit(200);
      if (error) return fail(req, "BATCH_DETAIL_FAILED", 500, "The intake review could not be loaded.");
      return reply(req, { ok: true, batch, rows, rowsTruncated: Number(batch.counts?.total ?? 0) > 200 });
    }

    return fail(req, "ROUTE_NOT_FOUND", 404, "The requested intake operation was not found.");
  } catch (e) {
    const mapped = mapError(e);
    return fail(req, mapped.code, mapped.status, mapped.message);
  }
});
