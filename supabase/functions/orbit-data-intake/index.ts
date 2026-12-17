import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient, SupabaseClient } from "jsr:@supabase/supabase-js@2";
import { MAX_COLUMNS, parseCsv, rowsToObjects, requiredByDataset, allowedByDataset, normalizeRow, suggestMapping } from "./parser.ts";
import { parseWorkbook, workbookSheetNames } from "./xlsx.ts";
import { inspectPostgresSource, readPostgresRows } from "./connector.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const ANON = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const MAX_BYTES = 10 * 1024 * 1024;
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
  if (origin && (!originAllowlist.length || originAllowlist.includes(origin))) h["Access-Control-Allow-Origin"] = originAllowlist.length ? origin : "*";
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
  if (portal === "CENTRAL" && r === "Principal" && !staff.school_id) {
    return { error: { code: "CENTRAL_SCHOOL_SCOPE_REQUIRED", status: 403, message: "Principal intake requires an assigned school." } };
  }
  let parentPortal: "CENTRAL" | "CONTROL" | null = null;
  if (portal === "COMMAND") {
    parentPortal = String(parentPortalInput ?? "CENTRAL").toUpperCase() as "CENTRAL" | "CONTROL";
    if (!["CENTRAL", "CONTROL"].includes(parentPortal) || !["Command", "Superintendent"].includes(r)) {
      return { error: { code: "COMMAND_INTAKE_AUTHORITY_REQUIRED", status: 403, message: "Command intake requires delegated authority from Central or Control." } };
    }
    if (parentPortal === "CENTRAL" && r === "Command" && !staff.school_id) {
      return { error: { code: "COMMAND_SCHOOL_SCOPE_REQUIRED", status: 403, message: "Command must inherit an assigned Central school scope." } };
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
  if (portal === "BAY") {
    return { error: { code: "BAY_INTAKE_NOT_ENABLED", status: 403, message: "Bay intake is reserved for a future capability grant." } };
  }
  return { actor: { id: authData.user.id, tenantId: tenant, role: r, contractorId: staff.contractor_id, schoolId: staff.school_id, portal, parentPortal: portal === "COMMAND" ? parentPortal : null } };
}
async function audit(db: SupabaseClient, actor: Actor, batchId: string, eventType: string, eventData: Record<string, unknown> = {}) {
  const { error } = await db.from("orbit_intake_audit_events").insert({
    tenant_id: actor.tenantId, batch_id: batchId, actor_id: actor.id, event_type: eventType, event_data: eventData,
  });
  if (error) console.error("intake audit write failed", { code: error.code, eventType });
}
async function getBatch(db: SupabaseClient, actor: Actor, batchId: string) {
  let query = db.from("orbit_intake_batches").select("*").eq("id", batchId).eq("tenant_id", actor.tenantId);
  if (actor.portal === "CENTRAL") {
    query = query.or("portal_source.eq.CENTRAL,and(portal_source.eq.COMMAND,parent_portal.eq.CENTRAL)");
    if (actor.role === "Principal") query = query.eq("scope_type", "SCHOOL").eq("scope_id", actor.schoolId);
  }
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
    SHEET_SELECTION_REQUIRED: [409, "Choose a worksheet before parsing this workbook."],
    WORKSHEET_NOT_FOUND: [400, "The selected worksheet was not found or contains no data."],
    MALFORMED_CSV: [400, "The CSV contains an unterminated quoted field."],
    FORMULA_OR_LINK_NOT_ALLOWED: [400, "Workbook formulas and external links are not accepted."],
    FORMULA_TEXT_NOT_ALLOWED: [400, "Formula-like cell values are not accepted."],
    INVALID_XLSX_ARCHIVE: [400, "The XLSX archive is malformed or invalid."],
    XLSX_ARCHIVE_LIMIT_EXCEEDED: [413, "The XLSX archive exceeds safe expansion limits."],
    XLSX_ARCHIVE_RATIO_EXCEEDED: [413, "The XLSX archive compression ratio exceeds safe limits."],
    UNSAFE_XLSX_ENTRY: [400, "The XLSX archive contains an unsafe or unsupported entry."],
    EMPTY_WORKBOOK: [400, "The workbook contains no readable worksheet."],
    EMPTY_FILE: [400, "The uploaded file contains no header row."],
    BATCH_STATE_INVALID: [409, "The batch is not in a state that allows this operation."],
    MAPPING_REQUIRED: [409, "Map the required source columns before validation."],
    SOURCE_NOT_FOUND: [404, "The source profile was not found in this tenant."],
    INVALID_SOURCE_IDENTIFIER: [400, "Use simple lowercase PostgreSQL schema, table, and column identifiers."],
    INVALID_CONNECTION_STRING: [400, "The PostgreSQL connection details are incomplete."],
    POSTGRES_ONLY: [400, "The first database connector supports PostgreSQL sources."],
    SOURCE_HOST_NOT_ALLOWLISTED: [403, "This database host is not on Orbit's server-side allowlist."],
    SOURCE_ROLE_NOT_READ_ONLY: [403, "The source database account must be strictly read-only."],
    SOURCE_COLUMN_NOT_FOUND: [400, "The source key, update, or scope column does not exist in the selected table."],
    SOURCE_SCOPE_FILTER_REQUIRED: [400, "A school or contractor source filter is required for this module scope."],
    SOURCE_TABLE_NOT_BASE_TABLE: [400, "Select a base table, not a view or materialized view."],
    SOURCE_KEY_NULL: [400, "The source key must be populated for source records."],
    SOURCE_ROW_LIMIT_EXCEEDED: [413, "The source query returned more than 5,000 rows. Narrow the source scope."],
    DELTA_WATERMARK_REQUIRED: [409, "Recurring sync requires an updated-at column and a prior successful watermark."],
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
  const knownActions = new Set(["batches","sources","upload","parse","mapping","validate","approve","commit","sync","schedule"]);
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
      if (actor.portal === "CENTRAL") {
        query = query.or("portal_source.eq.CENTRAL,and(portal_source.eq.COMMAND,parent_portal.eq.CENTRAL)");
        if (actor.role === "Principal") query = query.eq("scope_type", "SCHOOL").eq("scope_id", actor.schoolId);
      }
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
        if (actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") return cfg.scope_id === actor.contractorId;
        if ((actor.portal === "COMMAND" || actor.portal === "CENTRAL") && actor.schoolId) return cfg.scope_type === "SCHOOL" && cfg.scope_id === actor.schoolId;
        return true;
      });
      return reply(req, { ok: true, sources: visible });
    }

    if (req.method === "POST" && action === "sources") {
      const sourceCode = typeof body.sourceCode === "string" ? body.sourceCode.trim().toUpperCase() : "";
      const displayName = typeof body.displayName === "string" ? body.displayName.trim() : "";
      const connectionString = typeof body.connectionString === "string" ? body.connectionString : "";
      const schemaName = typeof body.schemaName === "string" ? body.schemaName.trim() : "public";
      const tableName = typeof body.tableName === "string" ? body.tableName.trim() : "";
      const keyColumn = typeof body.keyColumn === "string" ? body.keyColumn.trim() : "";
      const updatedAtColumn = typeof body.updatedAtColumn === "string" ? body.updatedAtColumn.trim() : null;
      const scopeColumn = typeof body.scopeColumn === "string" ? body.scopeColumn.trim() : null;
      const scopeValue = typeof body.scopeValue === "string" ? body.scopeValue.trim() : null;
      const datasetType = String(body.datasetType ?? "").toUpperCase() as Dataset;
      const mapping = body.mapping;
      if (!/^[A-Z0-9_-]{2,40}$/.test(sourceCode) || !displayName || displayName.length > 120 ||
          !connectionString || !tableName || !keyColumn || !requiredByDataset[datasetType] ||
          !isObject(mapping) || Object.entries(mapping).some(([field, header]) => !allowedByDataset[datasetType]?.includes(field) || typeof header !== "string" || !header.trim())) {
        return fail(req, "INVALID_SOURCE_PROFILE", 400, "Provide a source code, display name, PostgreSQL connection, table, stable key, dataset, and field mapping.");
      }
      const needsScopeFilter = actor.portal === "CONTROL" || (actor.portal === "COMMAND" && (actor.parentPortal === "CONTROL" || Boolean(actor.schoolId))) || actor.role === "Principal";
      if (needsScopeFilter && (!scopeColumn || !scopeValue || scopeValue.length > 120)) return fail(req, "SOURCE_SCOPE_FILTER_REQUIRED", 400, "School- and contractor-scoped sources must provide a source scope column and exact scope value.");
      const allowedHosts = (Deno.env.get("ORBIT_INTAKE_DB_HOST_ALLOWLIST") ?? "").split(",").map((x) => x.trim().toLowerCase()).filter(Boolean);
      if (!allowedHosts.length) return fail(req, "DATABASE_CONNECTOR_NOT_CONFIGURED", 503, "The server-side database host allowlist has not been configured.");
      let inspected;
      try {
        inspected = await inspectPostgresSource(connectionString, allowedHosts, schemaName, tableName, keyColumn, updatedAtColumn, scopeColumn);
      } catch (error) {
        const mapped = mapError(error);
        return fail(req, mapped.code, mapped.status, mapped.message);
      }
      const providerType = actor.portal === "CENTRAL" || (actor.portal === "COMMAND" && actor.parentPortal === "CENTRAL") ? "SIS" : "IDENTITY";
      const scopeType = actor.portal === "CONTROL" || actor.parentPortal === "CONTROL" ? "CONTRACTOR" : (actor.portal === "COMMAND" && actor.schoolId) || actor.role === "Principal" ? "SCHOOL" : "DISTRICT";
      const scopeId = scopeType === "CONTRACTOR" ? actor.contractorId : scopeType === "SCHOOL" ? actor.schoolId : actor.tenantId;
      const configuration = {
        connector_type: "POSTGRESQL", connector_status: "VERIFIED", read_only_verified: true,
        verified_at: new Date().toISOString(), source_schema: schemaName, source_table: tableName,
        source_key_column: keyColumn, source_updated_at_column: updatedAtColumn, source_scope_column: scopeColumn, source_scope_value: scopeValue,
        dataset_type: datasetType, mapping, intake_owner_portal: actor.portal, parent_portal: actor.parentPortal,
        scope_type: scopeType, scope_id: scopeId, roster_sync_enabled: false, schedule_requested: false,
        source_database_label: inspected.database, source_host_label: inspected.host,
      };
      const { data: source, error: sourceError } = await db.from("orbit_integration_sources").insert({
        tenant_id: actor.tenantId, source_code: sourceCode, display_name: displayName,
        provider_type: providerType, connection_mode: "API", status: "ACTIVE", configuration,
      }).select("id,source_code,display_name,provider_type,connection_mode,status,configuration").single();
      if (sourceError || !source) return fail(req, "SOURCE_PROFILE_CREATE_FAILED", 409, "The source profile could not be created. Check for an existing source code.");
      const { error: secretError } = await db.rpc("orbit_intake_store_source_secret", {
        p_tenant_id: actor.tenantId, p_source_id: source.id, p_secret: connectionString,
      });
      if (secretError) {
        await db.from("orbit_integration_sources").delete().eq("id", source.id).eq("tenant_id", actor.tenantId);
        console.error("source credential storage failed", { code: secretError.code });
        return fail(req, "SOURCE_SECRET_STORAGE_FAILED", 500, "The connection secret could not be stored securely. No source was activated.");
      }
      const { error: auditError } = await db.from("orbit_overlay_audit_events").insert({
        tenant_id: actor.tenantId, event_type: "INTAKE_SOURCE_PROFILE_VERIFIED", actor_id: actor.id, source_id: source.id,
        data_domain: "IDENTITY_ACCESS", event_data: { portal_source: actor.portal, provider_type: providerType, connector_type: "POSTGRESQL", host: inspected.host, database: inspected.database, read_only_verified: true },
      });
      if (auditError) console.error("source audit write failed", { code: auditError.code });
      return reply(req, { ok: true, source: { ...source, configuration: { ...configuration, connectionString: undefined } }, connectorStatus: "VERIFIED", readOnlyVerified: true }, 201);
    }

    if (req.method === "PUT" && action === "schedule" && batchId) {
      const sourceId = batchId;
      const cadence = String(body.cadence ?? "").toLowerCase();
      if (!["hourly", "daily", "weekly"].includes(cadence)) return fail(req, "INVALID_SYNC_CADENCE", 400, "Choose hourly, daily, or weekly.");
      let sourceQuery = db.from("orbit_integration_sources").select("id,configuration").eq("id", sourceId).eq("tenant_id", actor.tenantId);
      const { data: source, error: sourceError } = await sourceQuery.maybeSingle();
      if (sourceError || !source) throw new Error("SOURCE_NOT_FOUND");
      const configuration = isObject(source.configuration) ? source.configuration : {};
      if (configuration.intake_owner_portal !== actor.portal ||
          (actor.portal === "COMMAND" && (configuration.parent_portal !== actor.parentPortal || (actor.schoolId && configuration.scope_id !== actor.schoolId))) ||
          ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && configuration.scope_id !== actor.contractorId) || (actor.portal === "CENTRAL" && actor.role === "Principal" && (configuration.scope_type !== "SCHOOL" || configuration.scope_id !== actor.schoolId))) throw new Error("SOURCE_NOT_FOUND");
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
      const idempotencyKey = typeof body.idempotencyKey === "string" ? body.idempotencyKey.trim() : "";
      if (idempotencyKey && (idempotencyKey.length < 16 || idempotencyKey.length > 128)) return fail(req, "INVALID_IDEMPOTENCY_KEY", 400, "The idempotency key must be 16–128 characters.");
      const allowedDatasets: Dataset[] = ["STUDENTS", "GUARDIANS", "EMPLOYEES", "DISPATCH_PERSONNEL"];
      if (!allowedDatasets.includes(dataset) || !["MANUAL_FILE", "DATABASE_MIGRATION", "RECURRING_SYNC"].includes(mode)) return fail(req, "INVALID_BATCH_REQUEST", 400, "Choose a supported dataset and intake mode.");
      if ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && !["EMPLOYEES", "DISPATCH_PERSONNEL"].includes(dataset)) {
        return fail(req, "CONTROL_DATASET_NOT_ALLOWED", 403, "Control intake is limited to employee and dispatch personnel records.");
      }
      const scopeType = actor.portal === "CONTROL" || (actor.portal === "COMMAND" && actor.parentPortal === "CONTROL") ? "CONTRACTOR" : actor.portal === "COMMAND" ? (actor.schoolId ? "SCHOOL" : "DISTRICT") : actor.portal === "CENTRAL" ? (actor.role === "Principal" ? "SCHOOL" : "DISTRICT") : "TENANT";
      const scopeId = scopeType === "CONTRACTOR" ? actor.contractorId : scopeType === "SCHOOL" ? actor.schoolId : actor.tenantId;
      if ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && !scopeId) return fail(req, "CONTROL_CONTRACTOR_SCOPE_REQUIRED", 403, "The staff member has no contractor assignment.");
      const sourceId = typeof body.sourceId === "string" ? body.sourceId : null;
      if (mode !== "MANUAL_FILE" && !sourceId) return fail(req, "SOURCE_REQUIRED", 400, "Database migration and recurring sync require a configured source profile.");
      if (sourceId) {
        const { data: source, error: sourceError } = await db.from("orbit_integration_sources").select("id,configuration").eq("id", sourceId).eq("tenant_id", actor.tenantId).maybeSingle();
        const cfg = source && isObject(source.configuration) ? source.configuration : {};
        if (sourceError || !source || cfg.intake_owner_portal !== actor.portal ||
            (actor.portal === "COMMAND" && (cfg.parent_portal !== actor.parentPortal || (actor.schoolId && cfg.scope_id !== actor.schoolId))) ||
            ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && cfg.scope_id !== actor.contractorId) || (actor.portal === "CENTRAL" && actor.role === "Principal" && (cfg.scope_type !== "SCHOOL" || cfg.scope_id !== actor.schoolId))) return fail(req, "SOURCE_NOT_FOUND", 404, "The source profile is not available in this module and tenant scope.");
      }
      const { data, error } = await db.from("orbit_intake_batches").insert({
        tenant_id: actor.tenantId, created_by: actor.id, portal_source: actor.portal, parent_portal: actor.parentPortal,
        dataset_type: dataset, intake_mode: mode, status: "CREATED",
        scope_type: scopeType, scope_id: scopeId, idempotency_key: idempotencyKey || null,
        source_id: sourceId,
        mapping: sourceId ? ((await db.from("orbit_integration_sources").select("configuration").eq("id", sourceId).eq("tenant_id", actor.tenantId).single()).data?.configuration?.mapping ?? {}) : {},
      }).select("id,status,dataset_type,intake_mode,portal_source,created_at").single();
      if (error) return fail(req, "BATCH_CREATE_FAILED", 400, "Orbit could not create the intake batch. Check the source and request details.");
      await audit(db, actor, data.id, "INTAKE_BATCH_CREATED", { dataset_type: dataset, intake_mode: mode, portal_source: actor.portal });
      return reply(req, { ok: true, batch: data }, 201);
    }

    if (req.method === "POST" && batchId && action === "upload") {
      const batch = await getBatch(db, actor, batchId);
      if (!["CREATED", "QUARANTINED", "PARSED", "MAPPED", "AWAITING_REVIEW"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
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
      if (batch.storage_path && batch.storage_path !== path) await db.storage.from(BUCKET).remove([batch.storage_path]);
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
      let matrix: string[][];
      if (ext === "csv") {
        matrix = parseCsv(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
      } else {
        const worksheets = await workbookSheetNames(bytes);
        const requestedSheet = typeof body.sheetName === "string" ? body.sheetName.trim() : (url.searchParams.get("sheet") ?? "").trim();
        if (worksheets.length > 1 && !requestedSheet) {
          return reply(req, { ok: false, error: "WORKSHEET_SELECTION_REQUIRED", message: "Choose the worksheet containing the roster data before parsing.", worksheets }, 409);
        }
        matrix = await parseWorkbook(bytes, requestedSheet || undefined);
      }
      const parsed = rowsToObjects(matrix);
      const headersForMapping = matrix[0] ?? [];
      const mappingSuggestions = suggestMapping(batch.dataset_type, headersForMapping.filter((h) => !/ssn|social.?security|dob|birth.?date|medical|allerg|custody|restricted.?adult|adult.?release|password|token|secret|government.?id/i.test(h)));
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
      const { error: purgeError } = await db.storage.from(BUCKET).remove([batch.storage_path]);
      if (purgeError) return fail(req, "RAW_QUARANTINE_PURGE_FAILED", 500, "The parsed rows are staged, but the quarantined source file could not be purged. Do not approve this batch until the file is removed.");
      const { error: batchError } = await db.from("orbit_intake_batches").update({ status: "PARSED", storage_path: null, counts: { total: parsed.length }, updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (batchError) return fail(req, "BATCH_UPDATE_FAILED", 500, "The parsed batch status could not be saved.");
      await audit(db, actor, batchId, "INTAKE_FILE_PARSED_AND_QUARANTINE_PURGED", { row_count: parsed.length, file_sha256: batch.file_sha256, restricted_rows_detected: parsed.filter((r) => r.restrictedDataDetected).length });
      return reply(req, { ok: true, batchId, status: "PARSED", rows: parsed.length, headers: headersForMapping, mappingSuggestions, restrictedRowsHeld: parsed.filter((r) => r.restrictedDataDetected).length, tenantPartitionRowsHeld: parsed.filter((r) => r.tenantPartitionDetected).length, note: "Sensitive identity, medical, custody, and credential columns were excluded from staged payloads. Rows containing populated restricted fields will be held for separate secure review." }, 202);
    }

    if (req.method === "PUT" && batchId && action === "mapping") {
      const batch = await getBatch(db, actor, batchId);
      if (!["PARSED", "MAPPED", "AWAITING_REVIEW"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const mapping = body.mapping;
      if (!isObject(mapping) || Object.keys(mapping).length > MAX_COLUMNS ||
          Object.entries(mapping).some(([field, header]) => !allowedByDataset[batch.dataset_type as Dataset]?.includes(field) || typeof header !== "string" || !header.trim() || header.length > 128)) {
        return fail(req, "INVALID_MAPPING", 400, "Map only supported fields to non-empty source column names.");
      }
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
      const schoolCodes = new Set<string>();
      if (["STUDENTS", "EMPLOYEES", "DISPATCH_PERSONNEL"].includes(batch.dataset_type)) {
        let schoolQuery = db.from("schools").select("school_code,id").eq("district_id", actor.tenantId).eq("tenant_id", actor.tenantId);
        if (batch.scope_type === "SCHOOL") schoolQuery = schoolQuery.eq("id", batch.scope_id);
        const { data: schools, error: schoolError } = await schoolQuery;
        if (schoolError) return fail(req, "SCHOOL_SCOPE_LOOKUP_FAILED", 500, "School scope could not be verified.");
        for (const school of schools ?? []) schoolCodes.add(String(school.school_code));
      }
      const contractorCodes = new Set<string>();
      if (["EMPLOYEES", "DISPATCH_PERSONNEL"].includes(batch.dataset_type)) {
        let contractorQuery = db.from("contractors").select("carrier_code,id").eq("tenant_id", actor.tenantId).eq("is_active", true);
        if (batch.scope_type === "CONTRACTOR") contractorQuery = contractorQuery.eq("id", batch.scope_id);
        const { data: contractors, error: contractorError } = await contractorQuery;
        if (contractorError) return fail(req, "CONTRACTOR_SCOPE_LOOKUP_FAILED", 500, "Contractor scope could not be verified.");
        for (const contractor of contractors ?? []) if (contractor.carrier_code) contractorCodes.add(String(contractor.carrier_code).trim().toLowerCase());
      }
      const seen = new Set<string>();
      let valid = 0, invalid = 0, duplicates = 0;
      const updates: Array<Record<string, unknown>> = [];
      for (const row of staged) {
        const normalized = normalizeRow(row.raw_payload as Record<string,string>, mapping);
        const issues: Array<{ field: string; code: string }> = [];
        const rawPayload = row.raw_payload as Record<string,string>;
        if (rawPayload._orbit_restricted_data_detected === "true") {
          issues.push({ field: "restricted_data", code: "RESTRICTED_DATA_REQUIRES_SECURE_REVIEW" });
        }
        if (rawPayload._orbit_tenant_partition_detected === "true") {
          issues.push({ field: "tenant_code", code: "TENANT_PARTITION_REQUIRED" });
        }
        for (const field of required) if (!normalized[field]?.trim()) issues.push({ field, code: "REQUIRED_FIELD_MISSING" });
        if (batch.dataset_type === "STUDENTS") {
          const enrollmentStatus = (normalized.enrollment_status ?? "").trim().toUpperCase();
          if (!enrollmentStatus) issues.push({ field: "enrollment_status", code: "ENROLLMENT_STATUS_REQUIRED" });
          else if (enrollmentStatus === "PENDING_VERIFY") issues.push({ field: "enrollment_status", code: "PENDING_VERIFICATION_NOT_ELIGIBLE" });
          else if (enrollmentStatus === "WITHDRAWN") issues.push({ field: "enrollment_status", code: "WITHDRAWN_REQUIRES_SEPARATE_RECONCILIATION" });
          else if (enrollmentStatus !== "ACTIVE") issues.push({ field: "enrollment_status", code: "UNSUPPORTED_ENROLLMENT_STATUS" });
        }
        if (batch.dataset_type === "EMPLOYEES" || batch.dataset_type === "DISPATCH_PERSONNEL") {
          const employmentStatus = (normalized.employment_status ?? "").trim().toUpperCase();
          if (employmentStatus && !["ACTIVE", "PENDING_ONBOARDING", "ON_LEAVE", "TERMINATED"].includes(employmentStatus)) {
            issues.push({ field: "employment_status", code: "UNSUPPORTED_EMPLOYMENT_STATUS" });
          }
          if (employmentStatus && employmentStatus !== "ACTIVE") {
            issues.push({ field: "employment_status", code: "EMPLOYMENT_STATUS_REQUIRES_IDENTITY_RECONCILIATION" });
          }
        }
        if (normalized.school_code && !schoolCodes.has(normalized.school_code)) {
          issues.push({ field: "school_code", code: "SCHOOL_CODE_OUTSIDE_TENANT_OR_SCOPE" });
        }
        if (["EMPLOYEES", "DISPATCH_PERSONNEL"].includes(batch.dataset_type)) {
          const contractorCode = (normalized.contractor_code ?? "").trim().toLowerCase();
          if (batch.scope_type === "CONTRACTOR" && !contractorCode) {
            issues.push({ field: "contractor_code", code: "CONTRACTOR_CODE_REQUIRED" });
          } else if (contractorCode && !contractorCodes.has(contractorCode)) {
            issues.push({ field: "contractor_code", code: "CONTRACTOR_CODE_OUTSIDE_TENANT_OR_SCOPE" });
          }
        }
        const keyField = batch.dataset_type === "STUDENTS" ? "source_student_id" : batch.dataset_type === "GUARDIANS" ? "source_person_id" : "employee_id";
        const key = normalized[keyField]?.trim().toLowerCase() ?? "";
        if (key && seen.has(key)) issues.push({ field: keyField, code: "DUPLICATE_SOURCE_KEY_IN_BATCH" });
        if (key) seen.add(key);
        if (normalized.email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(normalized.email)) issues.push({ field: "email", code: "INVALID_EMAIL_FORMAT" });
        const rowStatus = issues.some((x) => x.code === "DUPLICATE_SOURCE_KEY_IN_BATCH") ? "DUPLICATE" : issues.length ? "INVALID" : "VALID";
        if (rowStatus === "VALID") valid++; else if (rowStatus === "DUPLICATE") duplicates++; else invalid++;
        updates.push({
          id: row.id, tenant_id: actor.tenantId, source_record_key: key || null,
          normalized_payload: normalized, validation_issues: issues, row_status: rowStatus,
          change_action: rowStatus === "VALID" ? "CREATE" : rowStatus === "DUPLICATE" ? "CONFLICT" : "UNASSESSED",
        });
      }
      for (let i = 0; i < updates.length; i += 250) {
        const { error: writeError } = await db.from("orbit_intake_staged_rows").upsert(updates.slice(i, i + 250), { onConflict: "id" });
        if (writeError) return fail(req, "VALIDATION_WRITE_FAILED", 500, "Validation results could not be saved.");
      }
      const counts = { total: staged.length, valid, invalid, duplicates, conflicts: 0, updates: 0, creates: valid };
      const status = invalid || duplicates ? "AWAITING_REVIEW" : "VALIDATED";
      await db.from("orbit_intake_batches").update({ status, counts, updated_at: new Date().toISOString() }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      await audit(db, actor, batchId, "INTAKE_BATCH_VALIDATED", counts);
      return reply(req, { ok: true, batchId, status, counts, note: "Validation does not create Auth users, student accounts, guardian bindings, or employee login accounts." });
    }

    if (req.method === "POST" && batchId && action === "commit") {
      const batch = await getBatch(db, actor, batchId);
      if (body.confirm !== true) return fail(req, "EXPLICIT_CONFIRMATION_REQUIRED", 400, "Confirm the student roster commit.");
      if (batch.dataset_type !== "STUDENTS" || !["VALIDATED", "COMMITTED"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const { data, error } = await db.rpc("orbit_intake_commit_students", {
        p_tenant_id: actor.tenantId, p_batch_id: batchId, p_actor_id: actor.id,
      });
      if (error) {
        const message = String(error.message ?? "");
        const code = message.includes("SCHOOL_CODE_NOT_FOUND") ? "SCHOOL_CODE_NOT_FOUND" :
          message.includes("STUDENT_OUTSIDE_ASSIGNED_SCHOOL") ? "STUDENT_OUTSIDE_ASSIGNED_SCHOOL" :
          message.includes("EXISTING_STUDENT") ? "EXISTING_STUDENT_CONFLICT" :
          message.includes("STUDENT_COMMIT_PORTAL_NOT_ALLOWED") ? "STUDENT_COMMIT_PORTAL_NOT_ALLOWED" : "STUDENT_COMMIT_FAILED";
        return fail(req, code, 409, "The student batch was not committed. Resolve the school, tenant, or existing-record conflict and retry.");
      }
      if (batch.source_id && batch.source_watermark) {
        const { data: source } = await db.from("orbit_integration_sources").select("configuration").eq("id", batch.source_id).eq("tenant_id", actor.tenantId).maybeSingle();
        const cfg = source && isObject(source.configuration) ? source.configuration : {};
        await db.from("orbit_integration_sources").update({
          configuration: { ...cfg, last_sync_watermark: batch.source_watermark, last_staged_batch_id: batchId, last_committed_at: new Date().toISOString() },
          updated_at: new Date().toISOString(),
        }).eq("id", batch.source_id).eq("tenant_id", actor.tenantId);
      }
      return reply(req, { ok: true, batchId, status: "COMMITTED", result: data }, 200);
    }

    if (req.method === "POST" && batchId && action === "approve") {
      const batch = await getBatch(db, actor, batchId);
      if (batch.dataset_type === "STUDENTS") return fail(req, "STUDENT_COMMIT_ROUTE_REQUIRED", 409, "Student rosters must use the atomic SIS commit action after validation.");
      if (!["VALIDATED", "AWAITING_REVIEW"].includes(batch.status)) throw new Error("BATCH_STATE_INVALID");
      const counts = isObject(batch.counts) ? batch.counts : {};
      if (Number(counts.invalid ?? 0) > 0 || Number(counts.duplicates ?? 0) > 0 || Number(counts.valid ?? 0) < 1) {
        return fail(req, "BATCH_REQUIRES_RESOLUTION", 409, "Resolve invalid and duplicate rows before approving this batch.");
      }
      const { data: request, error: requestError } = await db.from("orbit_roster_sync_requests").insert({
        tenant_id: actor.tenantId, source_id: batch.source_id, requested_by: actor.id,
        portal_source: actor.portal, sync_mode: "MANUAL", scope_type: batch.scope_type, scope_id: batch.scope_id,
        status: batch.source_id ? "QUEUED" : "WAITING_FOR_CONNECTOR",
        metadata: { intake_batch_id: batchId, dataset_type: batch.dataset_type, approved_by: actor.id, approved_at: new Date().toISOString(), staged_row_count: counts.valid, connector_ready: Boolean(batch.source_id) },
      }).select("id,status").single();
      if (requestError) return fail(req, "SYNC_QUEUE_FAILED", 500, "The approved batch could not be placed in the roster sync queue.");
      const { error } = await db.from("orbit_intake_batches").update({
        status: "APPROVED_FOR_SYNC", sync_request_id: request.id, reviewed_by: actor.id,
        reviewed_at: new Date().toISOString(), updated_at: new Date().toISOString(),
      }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (error) return fail(req, "BATCH_APPROVAL_FAILED", 500, "The batch approval could not be recorded.");
      if (batch.source_id && batch.source_watermark) {
        const { data: source } = await db.from("orbit_integration_sources").select("configuration").eq("id", batch.source_id).eq("tenant_id", actor.tenantId).maybeSingle();
        const cfg = source && isObject(source.configuration) ? source.configuration : {};
        await db.from("orbit_integration_sources").update({
          configuration: { ...cfg, last_sync_watermark: batch.source_watermark, last_staged_batch_id: batchId, last_staged_at: new Date().toISOString() },
          updated_at: new Date().toISOString(),
        }).eq("id", batch.source_id).eq("tenant_id", actor.tenantId);
      }
      await audit(db, actor, batchId, "INTAKE_BATCH_APPROVED_FOR_SYNC", { sync_request_id: request.id, staged_row_count: counts.valid });
      return reply(req, { ok: true, batchId, status: "APPROVED_FOR_SYNC", syncRequestId: request.id, connectorStatus: "WAITING_FOR_CONNECTOR", note: "The batch is approved and queued. Canonical roster writes remain disabled until the tenant's source adapter and field reconciliation are enabled." }, 202);
    }

    if (req.method === "POST" && batchId && action === "sync") {
      const batch = await getBatch(db, actor, batchId);
      if (!["DATABASE_MIGRATION", "RECURRING_SYNC"].includes(batch.intake_mode)) return fail(req, "NOT_A_DATABASE_SOURCE", 400, "This batch was not created from a database source.");
      if (batch.status !== "CREATED") throw new Error("BATCH_STATE_INVALID");
      if (!batch.source_id) return fail(req, "SOURCE_REQUIRED", 400, "Select a configured database source profile.");
      const { data: source, error: sourceError } = await db.from("orbit_integration_sources").select("id,connection_mode,status,configuration").eq("id", batch.source_id).eq("tenant_id", actor.tenantId).maybeSingle();
      if (sourceError || !source || source.status !== "ACTIVE") throw new Error("SOURCE_NOT_FOUND");
      const sourceConfig = isObject(source.configuration) ? source.configuration : {};
      if (sourceConfig.connector_type !== "POSTGRESQL" || sourceConfig.connector_status !== "VERIFIED" ||
          sourceConfig.intake_owner_portal !== actor.portal || (actor.portal === "COMMAND" && (sourceConfig.parent_portal !== actor.parentPortal || (actor.schoolId && sourceConfig.scope_id !== actor.schoolId))) ||
          ((actor.portal === "CONTROL" || actor.parentPortal === "CONTROL") && sourceConfig.scope_id !== actor.contractorId) ||
          (actor.portal === "CENTRAL" && actor.role === "Principal" && (sourceConfig.scope_type !== "SCHOOL" || sourceConfig.scope_id !== actor.schoolId))) throw new Error("SOURCE_NOT_FOUND");
      const allowHosts = (Deno.env.get("ORBIT_INTAKE_DB_HOST_ALLOWLIST") ?? "").split(",").map((x) => x.trim().toLowerCase()).filter(Boolean);
      if (!allowHosts.length) return fail(req, "DATABASE_CONNECTOR_NOT_CONFIGURED", 503, "The server-side database host allowlist is not configured.");
      const { data: secret, error: secretError } = await db.rpc("orbit_intake_read_source_secret", { p_source_id: source.id });
      if (secretError || typeof secret !== "string" || !secret) return fail(req, "SOURCE_SECRET_UNAVAILABLE", 500, "The source credential is unavailable.");
      const sourceSpec = {
        schema: String(sourceConfig.source_schema),
        table: String(sourceConfig.source_table),
        keyColumn: String(sourceConfig.source_key_column),
        updatedAtColumn: typeof sourceConfig.source_updated_at_column === "string" ? sourceConfig.source_updated_at_column : null,
        scopeColumn: typeof sourceConfig.source_scope_column === "string" ? sourceConfig.source_scope_column : null,
        scopeValue: typeof sourceConfig.source_scope_value === "string" ? sourceConfig.source_scope_value : null,
      };
      await inspectPostgresSource(secret, allowHosts, sourceSpec.schema, sourceSpec.table, sourceSpec.keyColumn, sourceSpec.updatedAtColumn, sourceSpec.scopeColumn);
      const previousWatermark = typeof sourceConfig.last_sync_watermark === "string" ? sourceConfig.last_sync_watermark : null;
      const mode: "FULL" | "DELTA" = batch.intake_mode === "DATABASE_MIGRATION" || !previousWatermark ? "FULL" : "DELTA";
      if (batch.intake_mode === "RECURRING_SYNC" && !sourceSpec.updatedAtColumn) throw new Error("DELTA_WATERMARK_REQUIRED");
      const rawRows = await readPostgresRows(secret, allowHosts, sourceSpec, mode, previousWatermark);
      const mapping = isObject(batch.mapping) ? batch.mapping as Record<string,string> : {};
      if (!Object.keys(mapping).length) throw new Error("MAPPING_REQUIRED");
      const inserts = rawRows.map((raw, index) => ({
        tenant_id: actor.tenantId, batch_id: batchId, row_number: index + 1,
        source_record_key: raw[sourceSpec.keyColumn] ?? null, raw_payload: raw,
        normalized_payload: normalizeRow(raw, mapping), validation_issues: [],
        row_status: "PENDING", change_action: "UNASSESSED",
      }));
      const { error: clearError } = await db.from("orbit_intake_staged_rows").delete().eq("tenant_id", actor.tenantId).eq("batch_id", batchId);
      if (clearError) return fail(req, "STAGING_RESET_FAILED", 500, "Existing staged rows could not be safely replaced.");
      for (let i = 0; i < inserts.length; i += 250) {
        const { error: insertError } = await db.from("orbit_intake_staged_rows").insert(inserts.slice(i, i + 250));
        if (insertError) return fail(req, "STAGING_WRITE_FAILED", 500, "The database rows could not be staged.");
      }
      const watermark = sourceSpec.updatedAtColumn
        ? rawRows.map((r) => r[sourceSpec.updatedAtColumn!]).filter(Boolean).sort().at(-1) ?? previousWatermark
        : null;
      const { error: batchError } = await db.from("orbit_intake_batches").update({
        status: "PARSED", counts: { total: rawRows.length }, source_watermark: watermark, updated_at: new Date().toISOString(),
      }).eq("id", batchId).eq("tenant_id", actor.tenantId);
      if (batchError) return fail(req, "BATCH_UPDATE_FAILED", 500, "The database batch status could not be updated.");
      await audit(db, actor, batchId, "INTAKE_DATABASE_ROWS_STAGED", { row_count: rawRows.length, sync_mode: mode, source_id: source.id });
      return reply(req, { ok: true, batchId, status: "PARSED", rows: rawRows.length, syncMode: mode, sourceWatermark: watermark, headers: Object.keys(rawRows[0] ?? {}) }, 202);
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
