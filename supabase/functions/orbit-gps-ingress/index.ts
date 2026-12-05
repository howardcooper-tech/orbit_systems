import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL") ?? "";
const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const forwardToken = Deno.env.get("TRACCAR_FORWARD_TOKEN") ?? "";
if (!url || !serviceKey) throw new Error("Missing required Supabase server environment variables.");
const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" },
});
const object = (v: unknown): Record<string, unknown> | null =>
  v !== null && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : null;
const finite = (v: unknown): number | null => {
  if (typeof v === "number" && Number.isFinite(v)) return v;
  if (typeof v === "string" && v.trim()) { const n = Number(v); return Number.isFinite(n) ? n : null; }
  return null;
};
function constantTimeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204 });
  if (req.method !== "POST") return json({ ok: false, error: "METHOD_NOT_ALLOWED" }, 405);
  if (!forwardToken) return json({ ok: false, error: "INGRESS_NOT_CONFIGURED" }, 503);
  const supplied = (req.headers.get("Authorization") ?? "").match(/^Bearer\s+(.+)$/i)?.[1]?.trim() ?? "";
  if (!supplied || !constantTimeEqual(supplied, forwardToken)) return json({ ok: false, error: "UNAUTHORIZED" }, 401);
  const length = Number(req.headers.get("content-length") ?? "0");
  if (length > 65536) return json({ ok: false, error: "PAYLOAD_TOO_LARGE" }, 413);

  let body: Record<string, unknown>;
  try { const parsed = object(await req.json()); if (!parsed) return json({ ok: false, error: "INVALID_PAYLOAD" }, 400); body = parsed; }
  catch { return json({ ok: false, error: "INVALID_JSON" }, 400); }
  const position = object(body.position), device = object(body.device);
  if (!position || !device) return json({ ok: false, error: "INVALID_TRACCAR_ENVELOPE" }, 400);
  const deviceId = typeof device.uniqueId === "string" ? device.uniqueId.trim() : "";
  if (!deviceId || deviceId.length > 160 || device.disabled === true) return json({ ok: false, error: "INVALID_OR_DISABLED_DEVICE" }, 400);
  if (position.valid !== true) return json({ ok: false, error: "INVALID_GPS_FIX" }, 422);
  const lat = finite(position.latitude), lon = finite(position.longitude);
  if (lat === null || lon === null || lat < -90 || lat > 90 || lon < -180 || lon > 180) return json({ ok: false, error: "INVALID_COORDINATES" }, 400);
  const rawTime = position.fixTime ?? position.deviceTime;
  if (typeof rawTime !== "string" && typeof rawTime !== "number") return json({ ok: false, error: "MISSING_FIX_TIME" }, 400);
  const fixTime = new Date(rawTime);
  if (!Number.isFinite(fixTime.getTime())) return json({ ok: false, error: "INVALID_FIX_TIME" }, 400);
  const accuracy = finite(position.accuracy), knots = finite(position.speed), heading = finite(position.course), altitude = finite(position.altitude);
  const speedKph = knots === null ? null : knots * 1.852;
  if (speedKph !== null && (speedKph < 0 || speedKph > 300)) return json({ ok: false, error: "INVALID_SPEED" }, 400);
  if (heading !== null && (heading < 0 || heading > 360)) return json({ ok: false, error: "INVALID_HEADING" }, 400);

  const { data, error } = await admin.rpc("orbit_ingest_gps_position", {
    p_provider: "traccar", p_provider_device_id: deviceId,
    p_provider_position_id: position.id == null ? fixTime.toISOString() : String(position.id).slice(0, 160),
    p_fix_time: fixTime.toISOString(), p_received_at: new Date().toISOString(),
    p_latitude: lat, p_longitude: lon, p_accuracy_m: accuracy,
    p_speed_kph: speedKph, p_heading: heading, p_altitude_m: altitude,
  });
  if (error) { console.error("GPS persistence failed", { code: error.code, message: error.message }); return json({ ok: false, error: "GPS_PERSISTENCE_UNAVAILABLE" }, 503); }
  if (!data?.ok) {
    const code = typeof data?.error === "string" ? data.error : "GPS_POSITION_REJECTED";
    const status = code === "DEVICE_NOT_REGISTERED" ? 404 : code === "DEVICE_TENANT_MISMATCH" ? 403 : code === "POSITION_TIME_OUT_OF_RANGE" ? 422 : 400;
    return json({ ok: false, error: code }, status);
  }
  return json({ ok: true, accepted: data.accepted === true, duplicate: data.duplicate === true, current_position: data.is_current_position === true });
});
