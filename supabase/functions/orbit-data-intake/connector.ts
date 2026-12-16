import postgres from "npm:postgres@3.4.7";

const IDENTIFIER = /^[a-z_][a-z0-9_]{0,62}$/;
function assertIdentifier(value: string) {
  if (!IDENTIFIER.test(value)) throw new Error("INVALID_SOURCE_IDENTIFIER");
  return '"' + value + '"';
}
function parseAllowedConnection(connectionString: string, allowedHosts: string[]) {
  let parsed: URL;
  try { parsed = new URL(connectionString); } catch { throw new Error("INVALID_CONNECTION_STRING"); }
  if (!["postgres:", "postgresql:"].includes(parsed.protocol)) throw new Error("POSTGRES_ONLY");
  if (!parsed.hostname || !allowedHosts.includes(parsed.hostname.toLowerCase())) throw new Error("SOURCE_HOST_NOT_ALLOWLISTED");
  if (parsed.username.length < 1 || !parsed.password || parsed.pathname.length < 2) throw new Error("INVALID_CONNECTION_STRING");
  return parsed;
}

export async function inspectPostgresSource(
  connectionString: string,
  allowedHosts: string[],
  schemaName: string,
  tableName: string,
  keyColumn: string,
  updatedAtColumn?: string | null,
  scopeColumn?: string | null,
) {
  const parsed = parseAllowedConnection(connectionString, allowedHosts.map((h) => h.toLowerCase()));
  const schema = assertIdentifier(schemaName);
  const table = assertIdentifier(tableName);
  const key = assertIdentifier(keyColumn);
  const updated = updatedAtColumn ? assertIdentifier(updatedAtColumn) : null;
  const scope = scopeColumn ? assertIdentifier(scopeColumn) : null;
  const sql = postgres(connectionString, {
    ssl: "require",
    connect_timeout: 5,
    idle_timeout: 1,
    max: 1,
    prepare: false,
    onnotice: () => {},
  });
  try {
    return await sql.begin(async (tx) => {
      await tx.unsafe("SET TRANSACTION READ ONLY");
      const [role] = await tx.unsafe(
        "select r.rolsuper, r.rolcreaterole, r.rolcreatedb, r.rolreplication, r.rolbypassrls, " +
        "has_database_privilege(current_user,current_database(),'CREATE') as db_create, " +
        "has_schema_privilege(current_user,$1,'CREATE') as schema_create, " +
        "has_table_privilege(current_user,to_regclass($2),'INSERT') as table_insert, " +
        "has_table_privilege(current_user,to_regclass($2),'UPDATE') as table_update, " +
        "has_table_privilege(current_user,to_regclass($2),'DELETE') as table_delete, " +
        "has_table_privilege(current_user,to_regclass($2),'TRUNCATE') as table_truncate " +
        "from pg_roles r where r.rolname=current_user",
        [schemaName, schemaName + "." + tableName],
      );
      if (!role || role.rolsuper || role.rolcreaterole || role.rolcreatedb || role.rolreplication || role.rolbypassrls ||
          role.db_create || role.schema_create || role.table_insert || role.table_update || role.table_delete || role.table_truncate) {
        throw new Error("SOURCE_ROLE_NOT_READ_ONLY");
      }
      const [tableInfo] = await tx.unsafe(
        "select table_type from information_schema.tables where table_schema=$1 and table_name=$2",
        [schemaName, tableName],
      );
      if (!tableInfo || tableInfo.table_type !== "BASE TABLE") throw new Error("SOURCE_TABLE_NOT_BASE_TABLE");
      const columns = await tx.unsafe(
        "select column_name from information_schema.columns where table_schema=$1 and table_name=$2",
        [schemaName, tableName],
      );
      const names = new Set(columns.map((c: { column_name: string }) => c.column_name));
      if (!names.has(keyColumn) || (updatedAtColumn && !names.has(updatedAtColumn)) || (scopeColumn && !names.has(scopeColumn))) throw new Error("SOURCE_COLUMN_NOT_FOUND");
      const [sample] = await tx.unsafe(`select ${key} from ${schema}.${table} limit 1`);
      if (sample && sample[keyColumn] == null) throw new Error("SOURCE_KEY_NULL");
      return {
        host: parsed.hostname.toLowerCase(),
        database: decodeURIComponent(parsed.pathname.slice(1)),
        schema: schemaName,
        table: tableName,
        keyColumn,
        updatedAtColumn: updatedAtColumn ?? null,
        scopeColumn: scopeColumn ?? null,
        columns: [...names],
      };
    });
  } finally {
    await sql.end({ timeout: 1 });
  }
}

export async function readPostgresRows(
  connectionString: string,
  allowedHosts: string[],
  source: { schema: string; table: string; keyColumn: string; updatedAtColumn?: string | null; scopeColumn?: string | null; scopeValue?: string | null },
  mode: "FULL" | "DELTA",
  watermark?: string | null,
) {
  parseAllowedConnection(connectionString, allowedHosts.map((h) => h.toLowerCase()));
  const schema = assertIdentifier(source.schema);
  const table = assertIdentifier(source.table);
  const key = assertIdentifier(source.keyColumn);
  const updated = source.updatedAtColumn ? assertIdentifier(source.updatedAtColumn) : null;
  const scope = source.scopeColumn ? assertIdentifier(source.scopeColumn) : null;
  if (scope && !source.scopeValue) throw new Error("SOURCE_SCOPE_FILTER_REQUIRED");
  if (mode === "DELTA" && (!updated || !watermark)) throw new Error("DELTA_WATERMARK_REQUIRED");
  const sql = postgres(connectionString, {
    ssl: "require", connect_timeout: 5, idle_timeout: 1, max: 1, prepare: false, onnotice: () => {},
  });
  try {
    return await sql.begin(async (tx) => {
      await tx.unsafe("SET TRANSACTION READ ONLY");
      const query = mode === "DELTA"
        ? \`select * from \${schema}.\${table} where \${scope ? scope + " = $1 and " : ""}\${updated} > \${scope ? "$2" : "$1"} order by \${updated} asc, \${key} asc limit 5001\`
        : `select * from ${schema}.${table} ${scope ? "where " + scope + " = $1 " : ""}order by ${key} asc limit 5001`;
      const params = mode === "DELTA"
        ? (scope ? [source.scopeValue, watermark] : [watermark])
        : (scope ? [source.scopeValue] : []);
      const rows = await tx.unsafe(query, params);
      if (rows.length > 5000) throw new Error("SOURCE_ROW_LIMIT_EXCEEDED");
      return rows.map((row: Record<string, unknown>) => {
        const raw: Record<string, string> = {};
        for (const [k, v] of Object.entries(row)) {
          if (v == null) raw[k] = "";
          else if (v instanceof Date) raw[k] = v.toISOString();
          else if (typeof v === "object") raw[k] = JSON.stringify(v);
          else raw[k] = String(v);
          if (raw[k].length > 2048) throw new Error("CELL_TOO_LARGE");
        }
        return raw;
      });
    });
  } finally {
    await sql.end({ timeout: 1 });
  }
}
