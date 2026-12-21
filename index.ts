// Lia Live — Edge Function saque-facial-luxand (3.23.65/171)
// App envia 1 frame facial (consentimento no dialogo) + Pix.
// Aqui: autentica o usuario, le a chave Luxand privada guardada
// pelo Admin (RPC service_role), chama Luxand:
//   1) POST /photo/liveness/v2  (photo) -> result "real"
//   2) POST /photo/search/v2    (photo) -> busca 1:N (dedupe)
//   3) POST /v2/person          (name=user_id, photos, store=1)
// e finaliza no SQL (vinculo 1 facial/conta + metodo aprovado).
// A chave Luxand NUNCA vai ao app nem volta na resposta.
// Foto crua nao e gravada no Lia Live; Luxand guarda template.
// Deploy: supabase functions deploy saque-facial-luxand
// (verify_jwt padrao ligado; SUPABASE_URL/SERVICE_ROLE_KEY sao
// injetadas pela plataforma.)

const SUPABASE_URL = (Deno.env.get("SUPABASE_URL") ?? "").replace(/\/$/, "");
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const MATCH_MIN = 0.8; // probabilidade minima p/ considerar mesma pessoa

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
function fail(message: string, status = 200, code = "facial_erro") {
  return json({ ok: false, code, message }, status);
}

async function rpc(fn: string, body: Record<string, unknown>) {
  const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      apikey: SERVICE_KEY,
      Authorization: `Bearer ${SERVICE_KEY}`,
    },
    body: JSON.stringify(body),
  });
  const text = await r.text();
  let data: any = null;
  try { data = JSON.parse(text); } catch { /* mantem null */ }
  if (!r.ok) throw new Error(`rpc ${fn} HTTP ${r.status}: ${text.slice(0, 200)}`);
  return data;
}

async function luxand(base: string, token: string, path: string,
    form: FormData): Promise<{ status: number; data: any; text: string }> {
  const r = await fetch(`${base.replace(/\/$/, "")}${path}`, {
    method: "POST",
    headers: { token },
    body: form,
  });
  const text = await r.text();
  let data: any = null;
  try { data = JSON.parse(text); } catch { /* mantem null */ }
  return { status: r.status, data, text };
}

function photoForm(photo: Blob, field = "photo"): FormData {
  const f = new FormData();
  f.append(field, photo, "rosto.jpg");
  return f;
}

// Extrai candidatos da busca sem inventar formato: aceita array
// direto ou objeto com lista; cada item com uuid/id, name e
// probabilidade (probability/confidence/score) quando presente.
function candidates(data: any): Array<{ uuid: string; name: string; prob: number | null }> {
  let list: any[] = [];
  if (Array.isArray(data)) list = data;
  else if (data && Array.isArray(data.results)) list = data.results;
  else if (data && Array.isArray(data.matches)) list = data.matches;
  else if (data && Array.isArray(data.persons)) list = data.persons;
  else if (data && typeof data === "object" && (data.uuid || data.id)) list = [data];
  return list.map((x) => {
    const raw = x?.probability ?? x?.confidence ?? x?.score ?? null;
    let prob: number | null = null;
    if (typeof raw === "number") prob = raw > 1 ? raw / 100 : raw;
    return {
      uuid: String(x?.uuid ?? x?.id ?? ""),
      name: String(x?.name ?? ""),
      prob,
    };
  }).filter((c) => c.uuid.length >= 8 || c.name.length > 0);
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return fail("Método inválido.", 405);
  if (!SUPABASE_URL || !SERVICE_KEY) {
    return fail("Servidor facial não configurado. Avise o administrativo.", 500, "sem_servidor");
  }
  try {
    const auth = req.headers.get("Authorization") ?? "";
    if (!auth.toLowerCase().startsWith("bearer ")) {
      return fail("Entre com sua conta para sacar.", 401, "sem_login");
    }
    const userRes = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
      headers: { apikey: SERVICE_KEY, Authorization: auth },
    });
    if (!userRes.ok) return fail("Sessão expirada. Entre de novo.", 401, "sem_login");
    const user = await userRes.json();
    const userId = String(user?.id ?? "");
    if (!userId) return fail("Entre com sua conta para sacar.", 401, "sem_login");

    const body = await req.json().catch(() => null);
    const pixName = String(body?.pix_name ?? "").trim();
    const pixKey = String(body?.pix_key ?? "").trim();
    const b64 = String(body?.photo_base64 ?? "");
    if (body?.consent !== true) {
      return fail("Falta seu consentimento para a verificação facial.", 400, "sem_consentimento");
    }
    if (pixName.length < 3 || pixKey.length < 3) {
      return fail("Preencha nome completo e chave Pix.", 400, "pix_incompleto");
    }
    if (b64.length < 1000 || b64.length > 4_000_000) {
      return fail("Foto do rosto inválida. Toque Modificar e tente de novo.", 400, "foto_invalida");
    }
    let photo: Blob;
    try {
      const bin = atob(b64);
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      photo = new Blob([bytes], { type: "image/jpeg" });
    } catch {
      return fail("Foto do rosto inválida. Toque Modificar e tente de novo.", 400, "foto_invalida");
    }

    const ctx = await rpc("lia_saque_facial_luxand_context", { p_user: userId });
    if (ctx?.facial_status === "bloqueada") {
      const out = await rpc("lia_saque_facial_luxand_finalizar", {
        p_user: userId, p_outcome: "bloqueada", p_person_uuid: "",
        p_pix_name: pixName, p_pix_key: pixKey, p_detail: {},
      });
      return json(out);
    }
    const token = String(ctx?.api_key ?? "").trim();
    const base = String(ctx?.verify_url ?? "").trim() || "https://api.luxand.cloud";
    if (!token) {
      return fail("Provedor facial ainda não configurado no Admin. Método não aprovado.", 200, "sem_provedor");
    }

    // 1) Prova de vida (resposta documentada: result == "real").
    const live = await luxand(base, token, "/photo/liveness/v2", photoForm(photo));
    if (live.status === 401 || live.status === 403) {
      return fail("Token do provedor facial inválido. Avise o administrativo.", 200, "token_invalido");
    }
    if (live.status === 429) {
      return fail("Limite mensal do provedor facial atingido. Tente no próximo mês ou avise o administrativo.", 200, "limite_provedor");
    }
    if (live.status < 200 || live.status >= 300 || !live.data) {
      return fail("Prova de vida não concluída. Rosto de frente, boa luz, tente de novo.", 200, "liveness_erro");
    }
    const liveResult = String(live.data.result ?? live.data.status ?? "").toLowerCase();
    if (liveResult !== "real") {
      return fail("Prova de vida não aprovada. Use seu rosto ao vivo, de frente e com boa luz.", 200, "liveness_recusado");
    }

    // 2) Busca 1:N — mesma facial em outra conta bloqueia.
    const search = await luxand(base, token, "/photo/search/v2", photoForm(photo));
    if (search.status === 429) {
      return fail("Limite mensal do provedor facial atingido. Tente no próximo mês ou avise o administrativo.", 200, "limite_provedor");
    }
    if (search.status < 200 || search.status >= 300) {
      return fail("Verificação facial não concluída. Tente de novo em instantes.", 200, "search_erro");
    }
    const found = candidates(search.data)
      .filter((c) => c.prob === null || c.prob >= MATCH_MIN)
      .sort((a, b) => (b.prob ?? 0) - (a.prob ?? 0));
    const other = found.find((c) => c.name && c.name !== userId);
    if (other) {
      const out = await rpc("lia_saque_facial_luxand_finalizar", {
        p_user: userId, p_outcome: "segunda_conta", p_person_uuid: "",
        p_pix_name: pixName, p_pix_key: pixKey,
        p_detail: { match_probability: other.prob },
      });
      return json(out);
    }
    const own = found.find((c) => c.name === userId && c.uuid.length >= 8);

    // 3) Cadastro (enroll) se ainda não existe nesta conta.
    let personUuid = own?.uuid ?? "";
    if (!personUuid) {
      const form = photoForm(photo, "photos");
      form.append("name", userId);
      form.append("store", "1");
      form.append("collections", "lia-live-saque");
      const enroll = await luxand(base, token, "/v2/person", form);
      if (enroll.status === 429) {
        return fail("Limite mensal do provedor facial atingido. Tente no próximo mês ou avise o administrativo.", 200, "limite_provedor");
      }
      personUuid = String(enroll.data?.uuid ?? enroll.data?.id ?? "");
      if (enroll.status < 200 || enroll.status >= 300 || personUuid.length < 8) {
        return fail("Cadastro facial não concluído. Rosto de frente, boa luz, tente de novo.", 200, "enroll_erro");
      }
    }

    const out = await rpc("lia_saque_facial_luxand_finalizar", {
      p_user: userId, p_outcome: "aprovado", p_person_uuid: personUuid,
      p_pix_name: pixName, p_pix_key: pixKey,
      p_detail: { liveness: "real", reused: !!own },
    });
    return json(out);
  } catch (e) {
    console.error("saque-facial-luxand", e instanceof Error ? e.message : e);
    return fail("Verificação facial indisponível agora. Tente de novo em instantes.", 500, "erro_servidor");
  }
});
