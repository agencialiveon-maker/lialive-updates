// lia-web-qr — login do Lia Live Web por QR Code (previa v2
// aprovada pelo Marcio): o site mostra o QR, o app ja logado
// escaneia e confirma no celular, e o site entra na MESMA conta
// com uma sessao web propria e revogavel.
//
// POST { acao, ... } com acoes:
//   criar_codigo  (site)  -> payload do QR + segredo de consulta
//   estado        (site)  -> polling aguardando/aprovado/...
//   detalhe       (app)   -> de onde veio o pedido, p/ confirmar
//   aprovar       (app)   -> confirma/recusa (JWT do app)
//   trocar        (site)  -> codigo aprovado vira sessao web
//   perfil        (web)   -> perfil + saldo pela sessao web
//   lives         (web)   -> lives ao vivo pela sessao web
//   sair          (web)   -> revoga esta sessao web
//   sair_todos    (app|web) -> revoga todas as sessoes web
//
// verify_jwt = false com autenticacao propria:
//  * detalhe/aprovar/sair_todos pelo app exigem JWT valido do
//    Supabase Auth no cabecalho Authorization; o user_id vem do
//    JWT conferido, nunca do corpo do pedido.
//  * acoes do site usam segredos opacos (consulta/sessao) cujo
//    hash sha256 fica no banco (SQL-LIA-LIVE-WEB-QR-3.23.169);
//    o token do app NUNCA volta para o navegador.
//  * CORS restrito a https://lialive.infinityfree.io (pedido de
//    navegador com outra origem e recusado; app nativo nao manda
//    Origin e segue o caminho do JWT).
// PREPARADO LOCALMENTE, NAO DEPLOYADO. Sem segredo embutido:
// chaves vem das variaveis que o Supabase injeta na funcao.
import { createClient } from "jsr:@supabase/supabase-js@2";

const ORIGEM_PERMITIDA = "https://lialive.infinityfree.io";
const CORS = {
  "Access-Control-Allow-Origin": ORIGEM_PERMITIDA,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Vary": "Origin",
};

// Prefixo do conteudo do QR: o app reconhece e extrai o codigo.
const PREFIXO_QR = "LIALIVE-WEB-LOGIN:v1:";

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

function erro(mensagem: string, status = 400): Response {
  return json({ ok: false, erro: mensagem, error: mensagem }, status);
}

// Mesmo padrao das funcoes Pix: aceita chave simples ou o JSON
// de chaves que o Supabase injeta nas variaveis novas.
function extractKey(raw: string | undefined): string | null {
  if (!raw) return null;
  const t = raw.trim();
  if (!t) return null;
  if (t.startsWith("{")) {
    try {
      const p = JSON.parse(t) as Record<string, unknown>;
      if (typeof p["default"] === "string" && p["default"]) {
        return p["default"];
      }
      for (const v of Object.values(p)) {
        if (typeof v === "string" && v) return v;
      }
      return null;
    } catch {
      return null;
    }
  }
  return t;
}

interface Ctx {
  // deno-lint-ignore no-explicit-any
  admin: any;
  // deno-lint-ignore no-explicit-any
  auth: any;
}

function makeCtx(): Ctx | null {
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const publicKey = extractKey(Deno.env.get("SUPABASE_ANON_KEY")) ??
    extractKey(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS"));
  const secretKey = extractKey(Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")) ??
    extractKey(Deno.env.get("SUPABASE_SECRET_KEYS"));
  if (!supabaseUrl || !publicKey || !secretKey) return null;
  const opts = { auth: { persistSession: false, autoRefreshToken: false } };
  return {
    admin: createClient(supabaseUrl, secretKey, opts),
    auth: createClient(supabaseUrl, publicKey, opts),
  };
}

/** Codigo de 6 numeros p/ digitar no app (pedido do Marcio).
 *  Uso unico, ~60s, so hash no banco. Colisao com outro codigo
 *  ativo e tratada repetindo a geracao (hash unico no banco). */
function codigo6Numeros(): string {
  const buf = new Uint32Array(1);
  // rejeicao simples p/ nao enviesar os digitos
  do { crypto.getRandomValues(buf); } while (buf[0] >= 4294000000);
  return String(buf[0] % 1000000).padStart(6, "0");
}

/** Segredo opaco aleatorio (base64url, sem padding). */
function segredoAleatorio(bytes: number): string {
  const buf = new Uint8Array(bytes);
  crypto.getRandomValues(buf);
  let bin = "";
  for (const b of buf) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_")
    .replace(/=+$/, "");
}

/** IP resumido: mascara o fim (IPv4 /24, IPv6 prefixo curto). */
function ipResumo(req: Request): string {
  const bruto = (req.headers.get("x-forwarded-for") ?? "")
    .split(",")[0].trim() ||
    (req.headers.get("cf-connecting-ip") ?? "").trim();
  if (!bruto) return "";
  const v4 = bruto.match(/^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$/);
  if (v4) return `${v4[1]}.0`;
  if (bruto.includes(":")) return bruto.split(":").slice(0, 4).join(":") + "::";
  return bruto.slice(0, 45);
}

function uaResumo(req: Request): string {
  return (req.headers.get("user-agent") ?? "").trim().slice(0, 180);
}

/** Usuario logado a partir do JWT do app; null se invalido. */
async function usuarioDoApp(ctx: Ctx, req: Request) {
  const token = (req.headers.get("Authorization") ?? "")
    .replace(/^Bearer\s+/i, "").trim();
  if (!token) return null;
  const { data, error } = await ctx.auth.auth.getUser(token);
  if (error || !data?.user) return null;
  return data.user;
}

// deno-lint-ignore no-explicit-any
async function rpc(ctx: Ctx, nome: string, args: Record<string, unknown>): Promise<any> {
  const { data, error } = await ctx.admin.rpc(nome, args);
  if (error) {
    console.error("lia-web-qr rpc:", nome, error.code ?? "");
    return null;
  }
  return data;
}

/** Perfil publico + saldo da conta (mesma conta do app). */
// deno-lint-ignore no-explicit-any
async function perfilESaldo(ctx: Ctx, userId: string): Promise<any> {
  const { data: p, error } = await ctx.admin.from("profiles")
    .select("*").eq("id", userId).maybeSingle();
  if (error || !p) return null;
  // So campos conhecidos saem daqui; a linha crua nunca volta.
  return {
    lia_id: p.lia_id != null ? String(p.lia_id) : "",
    nome: String(p.display_name || p.username || "Usuario Lia Live"),
    username: p.username ? String(p.username) : "",
    avatar_url: typeof p.avatar_url === "string" ? p.avatar_url : "",
    saldo: {
      coins: Number(p.coins ?? 0),
      crystals: p.crystals != null ? Number(p.crystals) : null,
    },
  };
}

/** Valida a sessao web e devolve o user_id, ou null. */
async function usuarioDaSessaoWeb(
  ctx: Ctx,
  body: Record<string, unknown>,
): Promise<string | null> {
  const sessao = typeof body.sessao === "string" ? body.sessao : "";
  if (sessao.length < 32) return null;
  const r = await rpc(ctx, "lia_web_sessao_validar", { p_sessao: sessao });
  return r?.ok && typeof r.user_id === "string" ? r.user_id : null;
}

Deno.serve(async (req) => {
  // CORS restrito: navegador de outra origem nao usa a funcao.
  // O app nativo nao envia Origin e autentica pelo JWT.
  const origem = req.headers.get("Origin");
  if (origem && origem !== ORIGEM_PERMITIDA) {
    return erro("Origem nao permitida.", 403);
  }
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS });
  }
  if (req.method !== "POST") return erro("Use POST.", 405);

  const ctx = makeCtx();
  if (!ctx) return erro("Servidor do app nao configurado.", 503);

  let body: Record<string, unknown>;
  try {
    const parsed = await req.json();
    if (!parsed || typeof parsed !== "object") throw new Error("json");
    body = parsed as Record<string, unknown>;
  } catch {
    return erro("JSON invalido.", 400);
  }

  const acao = typeof body.acao === "string" ? body.acao : "";

  // ---- Site pede um QR novo ----------------------------------
  if (acao === "criar_codigo") {
    // Dois segredos separados: o do QR (quem escaneia aprova) e
    // o de consulta (so o navegador que pediu acompanha/troca).
    const consulta = segredoAleatorio(32);
    let codigo = "";
    let r = null;
    for (let tentativa = 0; tentativa < 8; tentativa++) {
      codigo = codigo6Numeros();
      r = await rpc(ctx, "lia_web_qr_criar", {
        p_codigo: codigo,
        p_consulta: consulta,
        p_ip_resumo: ipResumo(req),
        p_user_agent_resumo: uaResumo(req),
      });
      if (!r || r.ok || r.erro !== "Codigo em uso") break;
    }
    if (!r) return erro("Nao foi possivel gerar o QR Code.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel gerar o QR Code."), 429);
    return json({
      ok: true,
      qr_payload: PREFIXO_QR + codigo,
      consulta,
      expira_em: r.expira_em,
      expira_segundos: r.expira_segundos ?? 60,
    }, 201);
  }

  // ---- Site acompanha o estado (polling) ---------------------
  if (acao === "estado") {
    const consulta = typeof body.consulta === "string" ? body.consulta : "";
    if (consulta.length < 32) return erro("Codigo invalido.", 400);
    const r = await rpc(ctx, "lia_web_qr_estado", { p_consulta: consulta });
    if (!r) return erro("Nao foi possivel consultar o codigo.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Codigo nao encontrado."), 404);
    return json({
      ok: true,
      estado: r.estado,
      expira_em: r.expira_em,
      segundos_restantes: r.segundos_restantes ?? 0,
    });
  }

  // ---- App escaneou: detalhe p/ tela de confirmacao ----------
  if (acao === "detalhe") {
    const user = await usuarioDoApp(ctx, req);
    if (!user) return erro("Entre no app para confirmar.", 401);
    const codigo = extrairCodigo(body);
    if (!codigo) return erro("QR Code invalido.", 400);
    const r = await rpc(ctx, "lia_web_qr_detalhe", {
      p_codigo: codigo,
      p_user_id: user.id,
    });
    if (!r) return erro("Nao foi possivel ler o codigo.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Codigo nao encontrado."), 404);
    return json({
      ok: true,
      estado: r.estado,
      criado_em: r.criado_em,
      expira_em: r.expira_em,
      ip_resumo: r.ip_resumo ?? "",
      user_agent_resumo: r.user_agent_resumo ?? "",
    });
  }

  // ---- App confirma/recusa (JWT obrigatorio) -----------------
  if (acao === "aprovar") {
    const user = await usuarioDoApp(ctx, req);
    if (!user) return erro("Entre no app para confirmar.", 401);
    const codigo = extrairCodigo(body);
    if (!codigo) return erro("QR Code invalido.", 400);
    const aprovar = body.aprovar !== false;
    const r = await rpc(ctx, "lia_web_qr_aprovar", {
      p_codigo: codigo,
      p_user_id: user.id,
      p_aprovar: aprovar,
    });
    if (!r) return erro("Nao foi possivel confirmar.", 502);
    if (!r.ok) {
      return erro(String(r.erro ?? "Nao foi possivel confirmar."), 409);
    }
    return json({ ok: true, estado: r.estado });
  }

  // ---- Site troca o codigo aprovado pela sessao web ----------
  if (acao === "trocar") {
    const consulta = typeof body.consulta === "string" ? body.consulta : "";
    if (consulta.length < 32) return erro("Codigo invalido.", 400);
    const sessao = segredoAleatorio(48);
    const r = await rpc(ctx, "lia_web_qr_trocar", {
      p_consulta: consulta,
      p_sessao: sessao,
      p_ip_resumo: ipResumo(req),
      p_user_agent_resumo: uaResumo(req),
    });
    if (!r) return erro("Nao foi possivel entrar.", 502);
    if (!r.ok) {
      return erro(String(r.erro ?? "Codigo nao aprovado ou expirado."), 409);
    }
    const perfil = await perfilESaldo(ctx, String(r.user_id));
    return json({
      ok: true,
      sessao,
      sessao_expira_em: r.sessao_expira_em,
      perfil,
    });
  }

  // ---- Perfil + saldo pela sessao web ------------------------
  if (acao === "perfil") {
    const userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) return erro("Sessao expirada. Entre de novo pelo QR Code.", 401);
    const perfil = await perfilESaldo(ctx, userId);
    if (!perfil) return erro("Conta nao encontrada.", 404);
    return json({ ok: true, perfil });
  }

  // ---- Lives ao vivo pela sessao web -------------------------
  if (acao === "lives") {
    const userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) return erro("Sessao expirada. Entre de novo pelo QR Code.", 401);
    const { data: rooms, error } = await ctx.admin.from("rooms")
      .select("id, title, room_type, viewer_count, cover_url, host_id, is_official, created_at")
      .eq("status", "live")
      .order("viewer_count", { ascending: false })
      .limit(24);
    if (error) {
      console.error("lia-web-qr lives:", error.code ?? "");
      return erro("Nao foi possivel carregar as lives.", 502);
    }
    const hostIds = [...new Set(
      (rooms ?? []).map((r: Record<string, unknown>) => r.host_id)
        .filter((v: unknown) => typeof v === "string"),
    )];
    const hosts = new Map<string, Record<string, unknown>>();
    if (hostIds.length) {
      const { data: perfis } = await ctx.admin.from("profiles")
        .select("id, display_name, username, avatar_url, lia_id")
        .in("id", hostIds);
      for (const p of perfis ?? []) hosts.set(String(p.id), p);
    }
    return json({
      ok: true,
      lives: (rooms ?? []).map((r: Record<string, unknown>) => {
        const host = hosts.get(String(r.host_id ?? ""));
        return {
          id: r.id,
          titulo: String(r.title || "Live Lia Live"),
          tipo: String(r.room_type || "video"),
          publico: Math.max(0, Number(r.viewer_count ?? 0)),
          capa: typeof r.cover_url === "string" ? r.cover_url : "",
          oficial: !!r.is_official,
          host: {
            nome: String(
              host?.display_name || host?.username || "Host Lia Live",
            ),
            foto: typeof host?.avatar_url === "string"
              ? host.avatar_url
              : "",
            lia_id: host?.lia_id != null ? String(host.lia_id) : "",
          },
        };
      }),
    });
  }

  // ---- Sair desta sessao web ---------------------------------
  if (acao === "sair") {
    const sessao = typeof body.sessao === "string" ? body.sessao : "";
    if (sessao.length < 32) return erro("Sessao invalida.", 400);
    const r = await rpc(ctx, "lia_web_sessao_sair", { p_sessao: sessao });
    if (!r) return erro("Nao foi possivel sair.", 502);
    return json({ ok: true });
  }

  // ---- Sair de todos os aparelhos (app logado ou web) --------
  if (acao === "sair_todos") {
    let userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) {
      const user = await usuarioDoApp(ctx, req);
      userId = user?.id ?? null;
    }
    if (!userId) return erro("Entre para sair de todos os aparelhos.", 401);
    const r = await rpc(ctx, "lia_web_sessoes_sair_todos", {
      p_user_id: userId,
    });
    if (!r) return erro("Nao foi possivel sair de todos os aparelhos.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel sair."), 400);
    return json({ ok: true, sessoes_revogadas: r.sessoes_revogadas ?? 0 });
  }

  return erro("Acao invalida.", 400);
});

/** Aceita o payload inteiro do QR ou so o codigo. */
function extrairCodigo(body: Record<string, unknown>): string | null {
  const bruto = typeof body.codigo === "string"
    ? body.codigo.trim()
    : typeof body.qr_payload === "string"
    ? body.qr_payload.trim()
    : "";
  const codigo = (bruto.startsWith(PREFIXO_QR)
    ? bruto.slice(PREFIXO_QR.length)
    : bruto).replace(/[\s-]/g, "");
  return /^[0-9]{6}$/.test(codigo) ? codigo : null;
}
