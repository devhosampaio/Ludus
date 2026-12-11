import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const origins = new Set(["https://devhosampaio.github.io", "http://localhost:5173", "http://127.0.0.1:5173"]);
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const statuses = ["open", "in_review", "resolved", "dismissed"];
function reply(origin: string, data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: {
    "Access-Control-Allow-Origin": origin, "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS", "Vary": "Origin", "Content-Type": "application/json",
  } });
}
Deno.serve(async (req: Request) => {
  const origin = req.headers.get("Origin") ?? "";
  if (!origins.has(origin)) return new Response("Forbidden", { status: 403 });
  if (req.method === "OPTIONS") return reply(origin, {});
  if (req.method !== "POST") return reply(origin, { error: "Método não permitido." }, 405);
  try {
    const url = Deno.env.get("SUPABASE_URL") ?? "";
    const secret = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
    const publicKey = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}").default;
    if (!url || !secret || !publicKey) return reply(origin, { error: "Serviço de moderação indisponível." }, 503);
    const authorization = req.headers.get("Authorization") ?? "";
    if (!authorization.startsWith("Bearer ")) return reply(origin, { error: "Autenticação necessária." }, 401);
    const callerClient = createClient(url, publicKey, { global: { headers: { Authorization: authorization } }, auth: { persistSession: false, autoRefreshToken: false } });
    const { data: auth, error: authError } = await callerClient.auth.getUser();
    if (authError || !auth?.user) return reply(origin, { error: "Sessão inválida. Entre novamente." }, 401);
    const admin = createClient(url, secret, { auth: { persistSession: false, autoRefreshToken: false } });
    // Check current metadata, rather than trusting the role in an old JWT.
    const { data: current, error: currentError } = await admin.auth.admin.getUserById(auth.user.id);
    const actor = current?.user;
    if (currentError || actor?.app_metadata?.role !== "admin" || (actor.banned_until && new Date(actor.banned_until).getTime() > Date.now())) {
      return reply(origin, { error: "Acesso restrito a administradores." }, 403);
    }
    const body = await req.json().catch(() => ({}));
    const action = String(body.action ?? "");
    if (action === "list") {
      const page = Math.max(1, Math.min(10000, Math.floor(Number(body.page) || 1)));
      const status = String(body.status ?? "open"), kind = String(body.kind ?? "all");
      if (![...statuses,"all"].includes(status) || !["all","review","comment"].includes(kind)) return reply(origin, { error: "Filtro inválido." }, 400);
      let query = admin.from("moderation_cases").select("*", { count: "exact" });
      if (status !== "all") query = query.eq("status", status);
      if (kind !== "all") query = query.eq("source_kind", kind);
      const search = String(body.query ?? "").trim().replace(/[^\p{L}\p{N} ._@-]/gu, "").slice(0, 80);
      if (search) {
        const safe = search.replace(/[_%]/g, "\\$&");
        query = query.or("target_username.ilike.*" + safe + "*,reporter_username.ilike.*" + safe + "*,game_title.ilike.*" + safe + "*");
      }
      const [result, ...counts] = await Promise.all([
        query.order("created_at", { ascending: false }).order("id").range((page - 1) * 20, page * 20 - 1),
        ...statuses.map(s => admin.from("moderation_cases").select("id", { count: "exact", head: true }).eq("status", s)),
      ]);
      if (result.error || counts.some(c => c.error)) return reply(origin, { error: "Não foi possível carregar as denúncias." }, 500);
      return reply(origin, { cases: result.data, total: result.count ?? 0, page, per_page: 20,
        counts: Object.fromEntries(statuses.map((s, i) => [s, counts[i].count ?? 0])) });
    }
    const caseId = String(body.case_id ?? "");
    if (!uuid.test(caseId)) return reply(origin, { error: "Denúncia inválida." }, 400);
    const { data: report, error: reportError } = await admin.from("moderation_cases").select("*").eq("id", caseId).maybeSingle();
    if (reportError) return reply(origin, { error: "Não foi possível carregar a denúncia." }, 500);
    if (!report) return reply(origin, { error: "Denúncia não encontrada." }, 404);
    if (action === "get") {
      const [events, jobs, content, user] = await Promise.all([
        admin.from("moderation_events").select("id, actor_username, action, note, created_at").eq("case_id", caseId).order("created_at").order("id"),
        admin.from("moderation_suspensions").select("id, duration_days, reason, state, created_at, finished_at").eq("case_id", caseId).order("created_at"),
        report.source_kind === "review"
          ? admin.from("reviews").select("body, moderation_hidden").eq("id", report.review_id).maybeSingle()
          : admin.from("review_comments").select("body, moderation_hidden").eq("id", report.comment_id).maybeSingle(),
        report.target_user_id ? admin.auth.admin.getUserById(report.target_user_id) : Promise.resolve({ data: { user: null }, error: null }),
      ]);
      if (events.error || jobs.error || content.error || (report.target_user_id && user.error)) return reply(origin, { error: "Não foi possível carregar os detalhes. Tente novamente." }, 500);
      const target = user.data?.user;
      return reply(origin, { report, events: events.data ?? [], suspensions: jobs.data ?? [], content: content.data,
        author: target ? { is_admin: target.app_metadata?.role === "admin", banned_until: target.banned_until ?? null, is_self: target.id === actor.id } : null });
    }
    if (action === "reconcile_suspension") {
      const jobId = String(body.job_id ?? "");
      if (!uuid.test(jobId)) return reply(origin, { error: "Operação inválida." }, 400);
      const { data: job } = await admin.from("moderation_suspensions").select("id").eq("id", jobId).eq("case_id", caseId).maybeSingle();
      if (!job) return reply(origin, { error: "Operação não encontrada." }, 404);
      const result = await admin.rpc("finish_report_suspension", { p_job: jobId, p_actor: actor.id, p_ready: false });
      if (result.error) return reply(origin, { error: result.error.message }, 409);
      return reply(origin, { success: true, suspension_state: result.data.state });
    }
    const allowed = ["start","take_over","dismiss","resolve","remove_content","restore","reopen","suspend"];
    if (!allowed.includes(action)) return reply(origin, { error: "Ação inválida." }, 400);
    const note = String(body.note ?? "").trim();
    const version = String(body.version ?? "");
    if (!version || Number.isNaN(Date.parse(version)) || note.length > 2000 || (action !== "start" && note.length < 5)) {
      return reply(origin, { error: "Informe uma justificativa válida e atualize a denúncia antes de continuar." }, 400);
    }
    const days = Number(body.duration_days);
    if (action === "suspend" && ![0,7,30,90].includes(days)) return reply(origin, { error: "Duração inválida." }, 400);
    const decision = await admin.rpc("moderate_case", {
      p_case: caseId, p_actor: actor.id, p_action: action === "suspend" ? "suspend_prepare" : action,
      p_note: note, p_version: version, p_days: action === "suspend" ? days : null,
    });
    if (decision.error) {
      console.error("[admin-reports:decision]", decision.error.code);
      return reply(origin, { error: decision.error.message }, decision.error.code === "42501" ? 403 : 409);
    }
    if (action === "suspend") {
      const job = decision.data.job_id;
      try {
        const { error } = await admin.auth.admin.updateUserById(decision.data.target_user_id, { ban_duration: days === 0 ? "876000h" : String(days * 24) + "h" });
        if (error) console.error("[admin-reports:suspend]", error.message);
      } catch (error) {
        console.error("[admin-reports:suspend]", error instanceof Error ? error.message : "unknown");
      }
      // Inspect actual Auth state even if the network response to updateUser was lost.
      const result = await admin.rpc("finish_report_suspension", { p_job: job, p_actor: actor.id, p_ready: true });
      if (result.error) return reply(origin, { error: "A suspensão foi solicitada, mas o resultado ainda não foi confirmado. Atualize e use Verificar suspensão." }, 503);
      if (result.data.state !== "applied") return reply(origin, { error: "Não foi possível suspender a conta. A tentativa foi registrada; atualize antes de tentar novamente." }, 502);
    }
    return reply(origin, { success: true });
  } catch (error) {
    console.error("[admin-reports]", error instanceof Error ? error.message : "unknown");
    return reply(origin, { error: "Não foi possível concluir a operação. Atualize a denúncia antes de tentar novamente." }, 500);
  }
});