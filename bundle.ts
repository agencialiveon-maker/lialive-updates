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
      crystals: p.diamonds != null ? Number(p.diamonds) : null,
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


// ---------- Etapa 1: web igual ao APK (sessao web) ----------
// deno-lint-ignore no-explicit-any
function texto(v: any, padrao = ""): string {
  return typeof v === "string" && v.trim() ? v.trim() : padrao;
}
// deno-lint-ignore no-explicit-any
function numero(v: any): number {
  const n = Number(v ?? 0);
  return Number.isFinite(n) ? n : 0;
}
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// deno-lint-ignore no-explicit-any
async function slugJson(ctx: Ctx, slug: string): Promise<any> {
  const { data } = await ctx.admin.from("announcements")
    .select("body").eq("slug", slug).eq("active", true).maybeSingle();
  if (!data) return null;
  let body = data.body;
  for (let i = 0; i < 2 && typeof body === "string"; i++) {
    try { body = JSON.parse(body); } catch { return null; }
  }
  return body;
}

// deno-lint-ignore no-explicit-any
async function selosDoPerfil(ctx: Ctx, p: any): Promise<string[]> {
  const cfg = await slugJson(ctx, "seals_config");
  if (!cfg || typeof cfg !== "object") return [];
  const mapa = cfg.users && typeof cfg.users === "object" ? cfg.users : cfg;
  const chaves = [String(p.lia_id ?? ""), String(p.id ?? ""),
    texto(p.username)].filter(Boolean);
  // deno-lint-ignore no-explicit-any
  let bruto: any = null;
  for (const k of chaves) if (mapa[k] != null) { bruto = mapa[k]; break; }
  if (bruto == null) return [];
  const lista = Array.isArray(bruto) ? bruto
    : typeof bruto === "object" ? Object.keys(bruto).filter((k) => bruto[k])
    : [bruto];
  const ordem = ["seller", "adm", "host"];
  return lista.map((x: unknown) =>
    String(x).split("@")[0].trim().toLowerCase())
    .filter((x: string) => ordem.includes(x))
    .sort((a: string, b: string) => ordem.indexOf(a) - ordem.indexOf(b));
}

// deno-lint-ignore no-explicit-any
async function perfilCompleto(ctx: Ctx, userId: string): Promise<any> {
  const { data: p, error } = await ctx.admin.from("profiles")
    .select("*").eq("id", userId).maybeSingle();
  if (error || !p) return null;
  const [seg, segd, selos] = await Promise.all([
    ctx.admin.from("follows").select("following_id", { count: "exact", head: true })
      .eq("follower_id", userId),
    ctx.admin.from("follows").select("follower_id", { count: "exact", head: true })
      .eq("following_id", userId),
    selosDoPerfil(ctx, p),
  ]);
  const curtidasBruto = p.likes ?? p.like_count ?? p.hearts ?? null;
  return {
    id: String(p.id),
    lia_id: p.lia_id != null ? String(p.lia_id) : "",
    nome: texto(p.display_name, texto(p.username, "Usuario Lia Live")),
    username: texto(p.username),
    foto: texto(p.avatar_url),
    avatar_url: texto(p.avatar_url),
    capa: texto(p.cover_url ?? p.profile_cover_url ?? p.banner_url),
    bio: texto(p.bio ?? p.biography ?? p.about),
    vip: numero(p.vip_level),
    vip_level: numero(p.vip_level),
    nivel: numero(p.level),
    level: numero(p.level),
    verificado: !!(p.host_certified || p.verified || p.is_verified),
    selos,
    curtidas: curtidasBruto != null ? numero(curtidasBruto) : null,
    seguindo: seg?.count ?? 0,
    seguidores: segd?.count ?? 0,
    agencia_id: p.agency_id ? String(p.agency_id) : "",
    saldo: {
      coins: numero(p.coins),
      crystals: p.diamonds != null ? numero(p.diamonds) : null,
      cristais: p.diamonds != null ? numero(p.diamonds) : null,
    },
  };
}

// deno-lint-ignore no-explicit-any
async function mapaPerfis(ctx: Ctx, ids: string[]): Promise<Map<string, any>> {
  const mapa = new Map();
  const unicos = [...new Set(ids.filter((i) => UUID_RE.test(i)))];
  if (!unicos.length) return mapa;
  const { data } = await ctx.admin.from("profiles_public")
    .select("id, display_name, username, avatar_url, lia_id, level, vip_level")
    .in("id", unicos);
  for (const p of data ?? []) mapa.set(String(p.id), p);
  return mapa;
}

// deno-lint-ignore no-explicit-any
function pessoaPublica(p: any): any {
  return {
    id: String(p.id),
    nome: texto(p.display_name, texto(p.username, "Host Lia Live")),
    foto: texto(p.avatar_url),
    lia_id: p.lia_id != null ? String(p.lia_id) : "",
    vip: numero(p.vip_level),
    nivel: numero(p.level),
  };
}

// deno-lint-ignore no-explicit-any
async function livesLista(ctx: Ctx): Promise<any[]> {
  const { data: rooms } = await ctx.admin.from("rooms")
    .select("id, title, room_type, viewer_count, cover_url, host_id, is_official, created_at")
    .eq("status", "live").order("viewer_count", { ascending: false }).limit(24);
  const hosts = await mapaPerfis(ctx,
    (rooms ?? []).map((r: Record<string, unknown>) => String(r.host_id ?? "")));
  // deno-lint-ignore no-explicit-any
  return (rooms ?? []).map((r: any) => {
    const h = hosts.get(String(r.host_id ?? ""));
    return {
      id: String(r.id),
      titulo: texto(r.title, "Live Lia Live"),
      tipo: texto(r.room_type, "video"),
      publico: Math.max(0, numero(r.viewer_count)),
      capa: texto(r.cover_url),
      oficial: !!r.is_official,
      host_id: String(r.host_id ?? ""),
      host: h ? pessoaPublica(h).nome : "Host Lia Live",
      host_foto: h ? texto(h.avatar_url) : "",
      host_lia_id: h?.lia_id != null ? String(h.lia_id) : "",
      criada_em: r.created_at ?? null,
    };
  });
}

// deno-lint-ignore no-explicit-any
async function videosLista(ctx: Ctx): Promise<any[]> {
  const { data } = await ctx.admin.from("announcements")
    .select("slug, body").like("slug", "youtube_videos_%")
    .eq("active", true).limit(60);
  const brutos = new Map<string, string>();
  for (const row of data ?? []) {
    let cfg = row.body;
    for (let i = 0; i < 2 && typeof cfg === "string"; i++) {
      try { cfg = JSON.parse(cfg); } catch { cfg = null; }
    }
    if (!cfg || typeof cfg !== "object") continue;
    const dono = String(cfg.user_id ?? "");
    const lista = Array.isArray(cfg.videos) ? cfg.videos
      : String(cfg.videos ?? "").split(",");
    for (const item of lista) {
      let vid = String(item).trim();
      const m = vid.match(/(?:v=|youtu\.be\/|shorts\/)([A-Za-z0-9_-]{11})/);
      if (m) vid = m[1];
      if (/^[A-Za-z0-9_-]{11}$/.test(vid) && !brutos.has(vid)) {
        brutos.set(vid, dono);
      }
    }
  }
  const hosts = await mapaPerfis(ctx, [...brutos.values()]);
  return [...brutos.entries()].map(([id, dono]) => {
    const h = hosts.get(dono);
    return {
      id,
      host: h ? pessoaPublica(h).nome : "Host Lia Live",
      host_foto: h ? texto(h.avatar_url) : "",
      capa: `https://i.ytimg.com/vi/${id}/hqdefault.jpg`,
      url: `https://www.youtube.com/watch?v=${id}`,
    };
  });
}

// deno-lint-ignore no-explicit-any
async function rankingLista(ctx: Ctx): Promise<any[]> {
  const inicio = new Date();
  inicio.setUTCMinutes(0, 0, 0);
  const { data } = await ctx.admin.from("gift_transactions")
    .select("receiver_id, points_awarded, created_at")
    .gte("created_at", inicio.toISOString())
    .order("created_at", { ascending: false }).limit(1000);
  const pontos = new Map<string, number>();
  for (const g of data ?? []) {
    const id = String(g.receiver_id ?? "");
    if (id) pontos.set(id, (pontos.get(id) ?? 0) + Math.max(0, numero(g.points_awarded)));
  }
  const top = [...pontos.entries()].filter(([, v]) => v > 0)
    .sort((a, b) => b[1] - a[1]).slice(0, 30);
  const hosts = await mapaPerfis(ctx, top.map(([id]) => id));
  return top.map(([id, pts], i) => {
    const h = hosts.get(id);
    return {
      posicao: i + 1,
      nome: h ? pessoaPublica(h).nome : "Host Lia Live",
      foto: h ? texto(h.avatar_url) : "",
      lia_id: h?.lia_id != null ? String(h.lia_id) : "",
      pontos: pts,
    };
  });
}

function limparChat(bruto: string): { texto: string; tipo: string } {
  let t = bruto;
  let tipo = "normal";
  if (t.includes("[[lia-gift:") || t.includes("[[natal-treno:")) tipo = "presente";
  if (t.includes("[[lia-hongbao:")) tipo = "hongbao";
  t = t.replace(/\[\[[^\]]*\]\]/g, "").trim();
  return { texto: t, tipo };
}

// deno-lint-ignore no-explicit-any
async function chatLista(ctx: Ctx, roomId: string): Promise<any[]> {
  const { data } = await ctx.admin.from("chat_messages")
    .select("id, room_id, user_id, body, created_at")
    .eq("room_id", roomId).order("created_at", { ascending: false }).limit(60);
  const linhas = [...(data ?? [])].reverse();
  const autores = await mapaPerfis(ctx,
    linhas.map((m: Record<string, unknown>) => String(m.user_id ?? "")));
  // deno-lint-ignore no-explicit-any
  return linhas.map((m: any) => {
    const a = autores.get(String(m.user_id ?? ""));
    const limpo = limparChat(String(m.body ?? ""));
    return {
      id: String(m.id),
      user_id: String(m.user_id ?? ""),
      nome: a ? pessoaPublica(a).nome : "Lia Live",
      foto: a ? texto(a.avatar_url) : "",
      vip: a ? numero(a.vip_level) : 0,
      nivel: a ? numero(a.level) : 0,
      texto: limpo.texto,
      tipo: limpo.tipo,
      criado_em: m.created_at ?? null,
    };
  }).filter((m: { texto: string }) => m.texto !== "");
}

// deno-lint-ignore no-explicit-any
async function presentesLista(ctx: Ctx): Promise<any[]> {
  const { data } = await ctx.admin.from("gifts")
    .select("id, name, emoji, icon_url, price_coins, points, is_luck, category, tag, sort_order")
    .eq("active", true).order("sort_order", { ascending: true }).limit(120);
  // Basicos da etapa 1: sorte/multiplicacao e exclusivo sao etapa 3.
  // deno-lint-ignore no-explicit-any
  return (data ?? []).filter((g: any) => {
    const cat = String(g.category ?? "").toLowerCase();
    return !g.is_luck && !cat.includes("sorte") && !cat.includes("exclusiv")
      && numero(g.price_coins) > 0;
  // deno-lint-ignore no-explicit-any
  }).map((g: any) => ({
    id: String(g.id),
    nome: texto(g.name, "Presente"),
    emoji: texto(g.emoji, "🎁"),
    icone: texto(g.icon_url),
    preco: numero(g.price_coins),
    categoria: texto(g.category),
  }));
}

function b64url(bytes: Uint8Array): string {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
async function tokenLiveKitEspectador(
  userId: string, nome: string, roomName: string, roomType: string,
): Promise<{ server_url: string; token: string } | null> {
  const url = Deno.env.get("LIVEKIT_URL");
  const apiKey = Deno.env.get("LIVEKIT_API_KEY");
  const apiSecret = Deno.env.get("LIVEKIT_API_SECRET");
  if (!url || !apiKey || !apiSecret) return null;
  const agora = Math.floor(Date.now() / 1000);
  const enc = new TextEncoder();
  const header = b64url(enc.encode(JSON.stringify({ alg: "HS256", typ: "JWT" })));
  const payload = b64url(enc.encode(JSON.stringify({
    iss: apiKey,
    sub: `web:${userId}`,
    name: nome,
    nbf: agora,
    exp: agora + 2 * 60 * 60,
    metadata: JSON.stringify({ role: "viewer", room_type: roomType, web: true }),
    video: {
      roomJoin: true, room: roomName, canPublish: false,
      canPublishData: true, canPublishSources: [], canSubscribe: true,
      roomAdmin: false, roomCreate: false, roomRecord: false,
    },
  })));
  const chave = await crypto.subtle.importKey(
    "raw", enc.encode(apiSecret), { name: "HMAC", hash: "SHA-256" },
    false, ["sign"]);
  const assinatura = await crypto.subtle.sign(
    "HMAC", chave, enc.encode(`${header}.${payload}`));
  return {
    server_url: url,
    token: `${header}.${payload}.${b64url(new Uint8Array(assinatura))}`,
  };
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
    const perfil = await perfilCompleto(ctx, userId);
    if (!perfil) return erro("Conta nao encontrada.", 404);
    return json({ ok: true, perfil, saldo: perfil.saldo });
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


  // ---- Etapa 1: telas do app pela sessao web ----------------
  const acoesWeb = ["inicio", "buscar", "videos", "ranking", "sala",
    "chat", "chat_enviar", "presentes", "presente_enviar", "livekit"];
  if (acoesWeb.includes(acao)) {
    const userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) {
      return erro("Sessao expirada. Entre de novo pelo QR Code.", 401);
    }
    if (acao === "inicio") {
      const [perfil, lives, videos, ranking] = await Promise.all([
        perfilCompleto(ctx, userId), livesLista(ctx),
        videosLista(ctx), rankingLista(ctx),
      ]);
      if (!perfil) return erro("Conta nao encontrada.", 404);
      return json({ ok: true, perfil, saldo: perfil.saldo, lives,
        oficial: lives.find((l: { oficial: boolean }) => l.oficial) ?? null,
        videos, ranking });
    }
    if (acao === "videos") return json({ ok: true, videos: await videosLista(ctx) });
    if (acao === "ranking") {
      return json({ ok: true, ranking: await rankingLista(ctx) });
    }
    if (acao === "buscar") {
      const termo = texto(body.termo).slice(0, 60);
      if (termo.length < 2) return json({ ok: true, pessoas: [], lives: [] });
      // deno-lint-ignore no-explicit-any
      let pessoas: any[] = [];
      if (/^[0-9]+$/.test(termo)) {
        const { data } = await ctx.admin.from("profiles_public")
          .select("id, display_name, username, avatar_url, lia_id, level, vip_level")
          .eq("lia_id", Number(termo)).limit(20);
        pessoas = (data ?? []).map(pessoaPublica);
      }
      if (!pessoas.length) {
        const seguro = termo.replace(/[%_,()]/g, " ").trim();
        const { data } = await ctx.admin.from("profiles_public")
          .select("id, display_name, username, avatar_url, lia_id, level, vip_level")
          .or(`display_name.ilike.%${seguro}%,username.ilike.%${seguro}%`)
          .limit(20);
        pessoas = (data ?? []).map(pessoaPublica);
      }
      const lives = (await livesLista(ctx)).filter(
        (l: { titulo: string; host: string }) =>
          (l.titulo + " " + l.host).toLowerCase()
            .includes(termo.toLowerCase()));
      return json({ ok: true, pessoas, lives });
    }
    const roomId = texto(body.room_id);
    if (!UUID_RE.test(roomId)) return erro("Sala invalida.", 400);
    const { data: room } = await ctx.admin.from("rooms")
      .select("id, title, room_type, status, viewer_count, cover_url, host_id, is_official, livekit_room_name, created_at")
      .eq("id", roomId).maybeSingle();
    if (!room) return erro("Sala nao encontrada.", 404);
    if (acao === "chat") {
      return json({ ok: true, chat: await chatLista(ctx, roomId) });
    }
    if (acao === "chat_enviar") {
      if (room.status !== "live") return erro("Esta live ja encerrou.", 409);
      const mensagem = texto(body.texto).slice(0, 190);
      if (!mensagem) return erro("Escreva uma mensagem.", 400);
      const { error } = await ctx.admin.from("chat_messages")
        .insert({ room_id: roomId, user_id: userId, body: mensagem });
      if (error) return erro("Nao foi possivel enviar a mensagem.", 502);
      return json({ ok: true, chat: await chatLista(ctx, roomId) });
    }
    if (acao === "presentes") {
      return json({ ok: true, presentes: await presentesLista(ctx) });
    }
    if (acao === "presente_enviar") {
      if (room.status !== "live") return erro("Esta live ja encerrou.", 409);
      const giftId = texto(body.gift_id);
      const quantidade = Math.floor(numero(body.quantidade) || 1);
      const chave = texto(body.chave).slice(0, 120);
      if (!UUID_RE.test(giftId) || quantidade < 1 || quantidade > 1000
          || chave.length < 8) {
        return erro("Presente invalido.", 400);
      }
      const r = await rpc(ctx, "lia_web_enviar_presente", {
        p_sender_id: userId, p_room_id: roomId, p_gift_id: giftId,
        p_quantity: quantidade, p_idempotency_key: chave,
      });
      if (!r) {
        return erro("Presentes web aguardando ativacao no servidor.", 502);
      }
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel enviar."), 409);
      const perfil = await perfilCompleto(ctx, userId);
      return json({ ok: true, resultado: r, saldo: perfil?.saldo ?? null,
        chat: await chatLista(ctx, roomId) });
    }
    if (acao === "livekit") {
      if (room.status === "ended") return erro("Esta live ja encerrou.", 409);
      const perfil = await perfilCompleto(ctx, userId);
      const lk = await tokenLiveKitEspectador(userId,
        perfil?.nome ?? "Participante",
        String(room.livekit_room_name ?? room.id),
        String(room.room_type ?? "video"));
      if (!lk) return erro("Transmissao nao configurada no servidor.", 502);
      return json({ ok: true, server_url: lk.server_url, token: lk.token,
        room_name: String(room.livekit_room_name ?? room.id) });
    }
    // sala: detalhes + chat + presentes + saldo
    const [perfil, chat, presentes, participantes] = await Promise.all([
      perfilCompleto(ctx, userId), chatLista(ctx, roomId),
      presentesLista(ctx),
      ctx.admin.from("room_participants")
        .select("user_id, role, seat_number")
        .eq("room_id", roomId).is("left_at", null).limit(60),
    ]);
    const ids = [String(room.host_id ?? ""),
      ...((participantes.data ?? []).map(
        (x: Record<string, unknown>) => String(x.user_id ?? "")))];
    const mapa = await mapaPerfis(ctx, ids);
    const host = mapa.get(String(room.host_id ?? ""));
    return json({
      ok: true,
      sala: {
        id: String(room.id),
        titulo: texto(room.title, "Live Lia Live"),
        tipo: texto(room.room_type, "video"),
        status: texto(room.status),
        publico: Math.max(0, numero(room.viewer_count)),
        capa: texto(room.cover_url),
        oficial: !!room.is_official,
        host_id: String(room.host_id ?? ""),
        host: host ? pessoaPublica(host).nome : "Host Lia Live",
        host_foto: host ? texto(host.avatar_url) : "",
        cadeiras: (participantes.data ?? [])
          .filter((x: Record<string, unknown>) =>
            x.seat_number != null || x.role === "seated" || x.role === "cohost")
          // deno-lint-ignore no-explicit-any
          .map((x: any) => {
            const pp = mapa.get(String(x.user_id ?? ""));
            return { numero: x.seat_number ?? null,
              nome: pp ? pessoaPublica(pp).nome : "Lia Live",
              foto: pp ? texto(pp.avatar_url) : "" };
          }),
      },
      chat, presentes, perfil, saldo: perfil?.saldo ?? null,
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
