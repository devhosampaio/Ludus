import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const allowedOrigins = new Set([
  "https://devhosampaio.github.io",
  "http://localhost:5173",
]);

function response(data: unknown, status = 200, origin = "") {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Access-Control-Allow-Origin": origin,
      "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Vary": "Origin",
      "Content-Type": "application/json",
    },
  });
}

async function recoverPassword(body: Record<string, unknown>, origin: string) {
  const identifier = String(body.identifier ?? "").trim();
  const username = identifier.replace(/^@/, "");
  const isEmail = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(identifier);
  if (identifier.length > 254 || (!isEmail && !/^[A-Za-z0-9._-]{3,24}$/.test(username))) {
    return response({ error: "Informe um e-mail ou nome de usuário válido." }, 400, origin);
  }
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const secretKey = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}").default;
  const publishableKey = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}").default;
  if (!url || !secretKey || !publishableKey) {
    return response({ error: "A recuperação está indisponível. Tente novamente mais tarde." }, 503, origin);
  }
  let email = isEmail ? identifier.toLowerCase() : "";
  if (!isEmail) {
    const admin = createClient(url, secretKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: profile, error } = await admin.from("profiles").select("id").eq("username", username).maybeSingle();
    if (error) throw error;
    if (!profile) return response({ success: true }, 200, origin);
    const { data, error: userError } = await admin.auth.admin.getUserById(profile.id);
    if (userError) throw userError;
    email = data.user?.email ?? "";
    if (!email) return response({ success: true }, 200, origin);
  }
  const client = createClient(url, publishableKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const redirectTo = origin === "http://localhost:5173" ? origin + "/" : "https://devhosampaio.github.io/Ludus/";
  const { error } = await client.auth.resetPasswordForEmail(email, { redirectTo });
  if (error) {
    return response({ error: error.status === 429
      ? "Aguarde alguns minutos antes de solicitar outro link."
      : "Não foi possível solicitar a recuperação agora. Tente novamente." }, 400, origin);
  }
  // Never return the resolved email or disclose whether an account exists.
  return response({ success: true }, 200, origin);
}
Deno.serve(async (req: Request) => {
  const origin = req.headers.get("Origin") ?? "";
  if (!allowedOrigins.has(origin)) return new Response("Forbidden", { status: 403 });
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: {
        "Access-Control-Allow-Origin": origin,
        "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Vary": "Origin",
      },
    });
  }
  if (req.method !== "POST") return response({ error: "Método não permitido." }, 405, origin);

  try {
    const body = await req.json();
    if (body?.action === "recover") return await recoverPassword(body, origin);
    const username = String(body?.username ?? "").trim().replace(/^@/, "");
    const password = String(body?.password ?? "");
    // Permite nomes antigos com até 24 caracteres; novos cadastros usam até 16.
    if (!/^[A-Za-z0-9._-]{3,24}$/.test(username) || password.length < 6 || password.length > 128) {
      return response({ error: "Usuário ou senha incorretos." }, 400, origin);
    }

    const url = Deno.env.get("SUPABASE_URL") ?? "";
    const secretKeys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    const publishableKeys = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}");
    const secretKey = secretKeys.default;
    const publishableKey = publishableKeys.default;
    if (!url || !secretKey || !publishableKey) {
      return response({ error: "O serviço de autenticação está indisponível." }, 503, origin);
    }

    const admin = createClient(url, secretKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: profile, error: profileError } = await admin
      .from("profiles")
      .select("id")
      .eq("username", username)
      .maybeSingle();

    if (profileError || !profile) {
      return response({ error: "Usuário ou senha incorretos." }, 401, origin);
    }

    const { data: userData, error: userError } = await admin.auth.admin.getUserById(profile.id);
    const email = userData?.user?.email;
    if (userError || !email) {
      return response({ error: "Usuário ou senha incorretos." }, 401, origin);
    }

    const authClient = createClient(url, publishableKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data, error } = await authClient.auth.signInWithPassword({ email, password });
    if (error || !data.session) {
      return response({ error: "Usuário ou senha incorretos." }, 401, origin);
    }

    return response({ session: data.session }, 200, origin);
  } catch (error) {
    console.error("[username-login]", error instanceof Error ? error.message : "unknown");
    return response({ error: "Não foi possível entrar agora. Tente novamente." }, 500, origin);
  }
});
