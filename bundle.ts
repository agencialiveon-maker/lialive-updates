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
  // Link na Bio: mesma trava do app/servidor (slug
  // perfil_msg_config: link_bio_liberado/link_bio_vip_minimo,
  // padrao ligado/VIP 10; trigger lia_bio_link_guard).
  const cfgLink = await slugJson(ctx, "perfil_msg_config");
  const linkLiberado = cfgLink?.link_bio_liberado !== false;
  const linkVipMinimo = cfgLink?.link_bio_vip_minimo != null
    ? Math.max(0, Math.floor(numero(cfgLink.link_bio_vip_minimo)))
    : 10;
  const vipAte = p.vip_until ? Date.parse(String(p.vip_until)) : 0;
  const vipOk = numero(p.vip_level) >= linkVipMinimo &&
    (!p.vip_until || vipAte > Date.now());
  const nascimento = p.birth_date
    ? String(p.birth_date).slice(0, 10) : "";
  return {
    id: String(p.id),
    lia_id: p.lia_id != null ? String(p.lia_id) : "",
    nome: texto(p.display_name, texto(p.username, "Usuario Lia Live")),
    username: texto(p.username),
    foto: texto(p.avatar_url),
    avatar_url: texto(p.avatar_url),
    capa: texto(p.cover_url ?? p.profile_cover_url ?? p.banner_url),
    cover_url: texto(p.cover_url ?? p.profile_cover_url ?? p.banner_url),
    bio: texto(p.bio ?? p.biography ?? p.about),
    // Colunas reais do Editar Perfil do app (3.23.73).
    gender: texto(p.gender),
    sexo: texto(p.gender),
    birth_date: nascimento,
    aniversario: nascimento,
    city: texto(p.city),
    local: texto(p.city),
    cidade: texto(p.city),
    bio_link: texto(p.bio_link),
    link: texto(p.bio_link),
    link_bio: {
      liberado: linkLiberado,
      vip_minimo: linkVipMinimo,
      pode: linkLiberado && vipOk,
    },
    vip_until: p.vip_until ?? null,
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
function liveDaSala(r: any, h: any, hongbao = false): any {
  return {
    id: String(r.id),
    titulo: texto(r.title, "Live Lia Live"),
    tipo: texto(r.room_type, "video"),
    publico: Math.max(0, numero(r.viewer_count)),
    capa: texto(r.cover_url),
    oficial: !!r.is_official,
    demo: false,
    host_id: String(r.host_id ?? ""),
    host: h ? pessoaPublica(h).nome : "Host Lia Live",
    host_foto: h ? texto(h.avatar_url) : "",
    host_lia_id: h?.lia_id != null ? String(h.lia_id) : "",
    host_vip: h ? numero(h.vip_level) : 0,
    host_nivel: h ? numero(h.level) : 0,
    criada_em: r.created_at ?? null,
    hongbao,
  };
}

// Lives reais; erro de rooms NUNCA silencioso (volta em erro).
async function livesReais(
  ctx: Ctx,
  // deno-lint-ignore no-explicit-any
): Promise<{ lives: any[]; erro: string | null }> {
  const { data: rooms, error } = await ctx.admin.from("rooms")
    .select("id, title, room_type, viewer_count, cover_url, host_id, is_official, created_at")
    .eq("status", "live").order("viewer_count", { ascending: false }).limit(24);
  if (error) {
    console.error("lia-web-qr rooms:", error.code ?? "");
    return { lives: [], erro: "Nao foi possivel carregar as lives reais." };
  }
  const hosts = await mapaPerfis(ctx,
    (rooms ?? []).map((r: Record<string, unknown>) => String(r.host_id ?? "")));
  // Selo TEM HONGBAO das capas: hongbao ativo nao vencido na sala.
  const comHongbao = new Set<string>();
  if ((rooms ?? []).length) {
    const { data: hbs } = await ctx.admin.from("lia_hongbaos")
      .select("room_id").eq("status", "ativo")
      .gt("expira_em", new Date().toISOString())
      .in("room_id", (rooms ?? []).map(
        (r: Record<string, unknown>) => String(r.id)));
    for (const h of hbs ?? []) comHongbao.add(String(h.room_id));
  }
  return {
    // deno-lint-ignore no-explicit-any
    lives: (rooms ?? []).map((r: any) => liveDaSala(r,
      hosts.get(String(r.host_id ?? "")), comHongbao.has(String(r.id)))),
    erro: null,
  };
}

// Lives demo: MESMO formato que o Admin grava e o app le
// (announcements slug demo_config: {demo_enabled,
// show_demo_label, demo_lives:[{type,host,title,viewers,
// cover_url}]}; padrao do app: ligado). Sem demo_lives, valem
// as 10 lives padrao embutidas no APK. Capa/avatar demo sao
// assets do APK (demo-capa-<slug>.webp/demo-avatar-<slug>.webp):
// capa/host_foto so vem se o Admin gravou cover_url; o nome do
// asset vai em capa_asset/host_foto_asset p/ a tela mapear.
// VIP/nivel: perfil estavel do DemoLiveReal (conhecidos ou
// hash do nome, igual ao app).
const DEMO_CONHECIDOS: Record<string,
  { slug: string; vip: number; nivel: number }> = {
  "lia host": { slug: "lia", vip: 3, nivel: 42 },
  "bia souza": { slug: "bia", vip: 2, nivel: 37 },
  "gabi lima": { slug: "gabi", vip: 0, nivel: 28 },
  "rafa cantor": { slug: "rafa", vip: 1, nivel: 31 },
  "mia doce": { slug: "mia", vip: 0, nivel: 12 },
  "luna star": { slug: "luna", vip: 2, nivel: 35 },
  "theo voz": { slug: "theo", vip: 1, nivel: 24 },
  "sofia mel": { slug: "sofia", vip: 2, nivel: 33 },
  "duda fit": { slug: "duda", vip: 0, nivel: 19 },
  "casal rosa": { slug: "casal", vip: 1, nivel: 26 },
};
const DEMO_SLUGS = ["lia", "bia", "gabi", "rafa", "mia",
  "luna", "theo", "sofia", "duda", "casal"];
const DEMO_PADRAO = [
  { type: "video", host: "Lia Host", title: "Noite rosa com vocês 💗", viewers: 12840 },
  { type: "pk", host: "Bia Souza", title: "Batalha PK valendo coroa 👑", viewers: 9320 },
  { type: "audio", host: "Gabi Galáxia", title: "Festa Rosa — sala de áudio", viewers: 4210 },
  { type: "video", host: "Rafa Cantor", title: "Violão e pedidos ao vivo", viewers: 7650 },
  { type: "video", host: "Mia Neon", title: "Primeira live, vem me conhecer", viewers: 860 },
  { type: "pk", host: "Luna Rosa", title: "PK de dança — time Luna!", viewers: 6110 },
  { type: "audio", host: "Theo Voz", title: "Bate-papo da madrugada", viewers: 1980 },
  { type: "video", host: "Nina Cristal", title: "Maquiagem rosa passo a passo", viewers: 5430 },
  { type: "video", host: "Duda Fit", title: "Treino leve com música", viewers: 1240 },
  { type: "audio", host: "Casal Rosa", title: "Festa de aniversário da sala", viewers: 3870 },
];

function perfilDemo(host: string) {
  const conhecido = DEMO_CONHECIDOS[host.trim().toLowerCase()];
  if (conhecido) return conhecido;
  // String.hashCode do Java (int32), como no DemoLiveReal.
  let h = 0;
  for (let i = 0; i < host.length; i++) {
    h = (Math.imul(31, h) + host.charCodeAt(i)) | 0;
  }
  const abs = Math.abs(h);
  return { slug: DEMO_SLUGS[abs % DEMO_SLUGS.length],
    vip: abs % 4, nivel: 8 + (abs % 38) };
}

async function livesDemo(
  ctx: Ctx,
  // deno-lint-ignore no-explicit-any
): Promise<{ lives: any[]; ativo: boolean }> {
  const cfg = await slugJson(ctx, "demo_config");
  if (cfg && cfg.demo_enabled === false) {
    return { lives: [], ativo: false };
  }
  const brutas = Array.isArray(cfg?.demo_lives) && cfg.demo_lives.length
    ? cfg.demo_lives : DEMO_PADRAO;
  // deno-lint-ignore no-explicit-any
  const lives = brutas.slice(0, 24).map((d: any, i: number) => {
    const host = texto(d?.host, "Lia Live");
    const tipoBruto = texto(d?.type, "video").toLowerCase();
    const tipo = ["video", "audio", "pk"].includes(tipoBruto)
      ? tipoBruto : "video";
    const perfil = perfilDemo(host);
    const capa = texto(d?.cover_url);
    return {
      id: `demo:${perfil.slug}-${i}`,
      titulo: texto(d?.title, "Live"),
      tipo,
      publico: Math.max(0, Math.floor(numero(d?.viewers))),
      capa: capa && capa !== "null" ? capa : "",
      capa_asset: `demo-capa-${perfil.slug}.webp`,
      oficial: false,
      demo: true,
      host_id: "",
      host,
      host_foto: "",
      host_foto_asset: `demo-avatar-${perfil.slug}.webp`,
      host_lia_id: "",
      host_vip: perfil.vip,
      host_nivel: perfil.nivel,
      criada_em: null,
      hongbao: false,
    };
  });
  return { lives, ativo: true };
}

// deno-lint-ignore no-explicit-any
async function livesLista(ctx: Ctx): Promise<any[]> {
  const [reais, demo] = await Promise.all([
    livesReais(ctx), livesDemo(ctx)]);
  return [...reais.lives, ...demo.lives];
}

// Banner da Sala Oficial: sala is_official independente do
// status (prefere a que esta live; senao a mais antiga, como o
// findOfficialRoom do app). home_luxo_config so grava o modelo
// ({model}) no Admin/app: a arte do banner e o asset do APK
// sala-oficial-nova.webp (arte_asset); se um dia a config
// trouxer URL de arte, ela sai em arte.
async function bannerOficial(ctx: Ctx) {
  const [{ data: rooms, error }, cfg] = await Promise.all([
    ctx.admin.from("rooms")
      .select("id, title, room_type, status, viewer_count, cover_url, host_id, is_official, created_at")
      .eq("is_official", true)
      .order("created_at", { ascending: true }).limit(10),
    slugJson(ctx, "home_luxo_config"),
  ]);
  if (error) {
    console.error("lia-web-qr oficial:", error.code ?? "");
    return null;
  }
  // deno-lint-ignore no-explicit-any
  const lista: any[] = rooms ?? [];
  const room = lista.find((r) => r.status === "live") ?? lista[0];
  if (!room) return null;
  const hosts = await mapaPerfis(ctx, [String(room.host_id ?? "")]);
  const arte = texto(cfg?.banner_oficial_url ?? cfg?.oficial_url ??
    cfg?.arte_url ?? cfg?.banner_url);
  return {
    ...liveDaSala(room, hosts.get(String(room.host_id ?? ""))),
    status: texto(room.status),
    arte,
    arte_asset: "sala-oficial-nova.webp",
    home_modelo: texto(cfg?.model ?? cfg?.modelo),
  };
}

// Hosts em Destaque ativos: slug destaque_agencia_<agencia>
// (body {host_id,host_nome,avatar_url,lia_id,agencia_id,
// agencia_nome,inicio,expira} em ms, 1h) + reserva do app no
// marcador DestaqueHost: da descricao da agencia.
async function destaquesLista(ctx: Ctx) {
  const agora = Date.now();
  // deno-lint-ignore no-explicit-any
  const porHost = new Map<string, any>();
  // deno-lint-ignore no-explicit-any
  const considerar = (cfg: any) => {
    if (!cfg || typeof cfg !== "object") return;
    const expira = numero(cfg.expira);
    const hostId = texto(cfg.host_id);
    if (!hostId || expira <= agora) return;
    const atual = porHost.get(hostId);
    if (atual && numero(atual.inicio) >= numero(cfg.inicio)) return;
    porHost.set(hostId, {
      host_id: hostId,
      host: texto(cfg.host_nome, "Host"),
      host_nome: texto(cfg.host_nome, "Host"),
      foto: texto(cfg.avatar_url),
      avatar_url: texto(cfg.avatar_url),
      lia_id: cfg.lia_id != null ? String(cfg.lia_id) : "",
      agencia_id: texto(cfg.agencia_id),
      agencia_nome: texto(cfg.agencia_nome),
      inicio: numero(cfg.inicio),
      expira,
      minutos_restantes: Math.max(0,
        Math.ceil((expira - agora) / 60000)),
    });
  };
  const [{ data: slugs }, { data: agencias }] = await Promise.all([
    ctx.admin.from("announcements").select("slug, body")
      .like("slug", "destaque_agencia_%").eq("active", true).limit(20),
    ctx.admin.from("agencies").select("id, name, description")
      .limit(100),
  ]);
  for (const row of slugs ?? []) {
    let cfg = row.body;
    for (let i = 0; i < 2 && typeof cfg === "string"; i++) {
      try { cfg = JSON.parse(cfg); } catch { cfg = null; }
    }
    considerar(cfg);
  }
  for (const ag of agencias ?? []) {
    for (const linha of String(ag.description ?? "").split("\n")) {
      const p = linha.indexOf("DestaqueHost:");
      if (p < 0) continue;
      try {
        considerar(JSON.parse(linha.slice(p + 13).trim()));
      } catch { /* marcador quebrado nao derruba a home */ }
    }
  }
  return [...porHost.values()]
    .sort((a, b) => numero(b.inicio) - numero(a.inicio));
}

// deno-lint-ignore no-explicit-any
async function videosLista(ctx: Ctx, userId = ""): Promise<any[]> {
  const { data } = await ctx.admin.from("announcements")
    .select("slug, body").like("slug", "youtube_videos_%")
    .eq("active", true).limit(60);
  // Mesmo formato do app: slug youtube_videos_<uuid>, body JSON
  // {user_id, videos: "id1,id2"} (+ titulos {id: titulo} da web;
  // o app ignora a chave extra e pode apaga-la ao regravar).
  const brutos = new Map<string, { dono: string; titulo: string }>();
  for (const row of data ?? []) {
    let cfg = row.body;
    for (let i = 0; i < 2 && typeof cfg === "string"; i++) {
      try { cfg = JSON.parse(cfg); } catch { cfg = null; }
    }
    if (!cfg || typeof cfg !== "object") continue;
    const dono = String(cfg.user_id ??
      String(row.slug ?? "").replace("youtube_videos_", ""));
    const titulos = cfg.titulos && typeof cfg.titulos === "object"
      ? cfg.titulos : {};
    const lista = Array.isArray(cfg.videos) ? cfg.videos
      : String(cfg.videos ?? "").split(",");
    for (const item of lista) {
      let vid = String(item).trim();
      const m = vid.match(/(?:v=|youtu\.be\/|shorts\/)([A-Za-z0-9_-]{11})/);
      if (m) vid = m[1];
      if (/^[A-Za-z0-9_-]{11}$/.test(vid) && !brutos.has(vid)) {
        brutos.set(vid, { dono,
          titulo: texto(titulos[vid]).slice(0, 80) });
      }
    }
  }
  const hosts = await mapaPerfis(ctx,
    [...brutos.values()].map((v) => v.dono));
  const videos = [...brutos.entries()].map(([id, v]) => {
    const h = hosts.get(v.dono);
    return {
      id,
      titulo: v.titulo,
      user_id: v.dono,
      meu: !!userId && v.dono === userId,
      host: h ? pessoaPublica(h).nome : "Host Lia Live",
      host_foto: h ? texto(h.avatar_url) : "",
      lia_id: h?.lia_id != null ? String(h.lia_id) : "",
      capa: `https://i.ytimg.com/vi/${id}/hqdefault.jpg`,
      url: `https://www.youtube.com/watch?v=${id}`,
    };
  });
  // Meus primeiro (destaque), depois os dos hosts.
  return videos.sort((a, b) => Number(b.meu) - Number(a.meu));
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
  // v5: catalogo inteiro com tipo marcado; a tela separa as
  // abas Presentes/Sorte/Interacao e cada envio usa sua acao
  // (presente_enviar basico, sorte_enviar sorte/multiplicacao).
  // deno-lint-ignore no-explicit-any
  return (data ?? []).filter((g: any) => numero(g.price_coins) > 0)
  // deno-lint-ignore no-explicit-any
  .map((g: any) => {
    const cat = String(g.category ?? "").toLowerCase();
    return {
      id: String(g.id),
      nome: texto(g.name, "Presente"),
      emoji: texto(g.emoji, "🎁"),
      icone: texto(g.icon_url),
      preco: numero(g.price_coins),
      categoria: texto(g.category),
      sorte: !!g.is_luck || cat.includes("sorte"),
      exclusivo: cat.includes("exclusiv"),
    };
  });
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

// ---------- Web 100% igual ao APK (v5): acoes da sessao web ----------
// Leituras direto nas tabelas reais (service_role, filtro sempre
// pelo user_id da sessao validada); escrita/dinheiro sempre pela
// RPC lia_web_acao (SQL-LIA-LIVE-WEB-100-3.23.173), que define
// auth.uid() = dono da sessao e reaproveita as RPCs do app
// (send_gift/send_gift_recipients, lia_hongbao_criar,
// lia_crystal_*, buy_accessory, lia_revenda_*). Nenhum segredo
// ou token do app sai daqui; so o token LiveKit curto da sala.

// deno-lint-ignore no-explicit-any
function limparSegredos(v: any): any {
  if (Array.isArray(v)) return v.map(limparSegredos);
  if (v && typeof v === "object") {
    // deno-lint-ignore no-explicit-any
    const saida: any = {};
    for (const [k, valor] of Object.entries(v)) {
      if (/token|segredo|secret|senha|password|api_key/i.test(k)) continue;
      saida[k] = limparSegredos(valor);
    }
    return saida;
  }
  return v;
}

async function acaoSql(
  ctx: Ctx, userId: string, acao: string,
  // deno-lint-ignore no-explicit-any
  params: Record<string, any>,
  // deno-lint-ignore no-explicit-any
): Promise<any> {
  const r = await rpc(ctx, "lia_web_acao", {
    p_user_id: userId, p_acao: acao, p_params: params,
  });
  if (!r) return null;
  if (r.ok === false) return r;
  return { ok: true, resultado: limparSegredos(r.resultado ?? r) };
}

async function tokenLiveKitHost(
  userId: string, nome: string, roomName: string, roomType: string,
): Promise<{ server_url: string; token: string } | null> {
  const url = Deno.env.get("LIVEKIT_URL");
  const apiKey = Deno.env.get("LIVEKIT_API_KEY");
  const apiSecret = Deno.env.get("LIVEKIT_API_SECRET");
  if (!url || !apiKey || !apiSecret) return null;
  const agora = Math.floor(Date.now() / 1000);
  const enc = new TextEncoder();
  const header = b64url(enc.encode(JSON.stringify({ alg: "HS256", typ: "JWT" })));
  const audio = roomType === "audio";
  const payload = b64url(enc.encode(JSON.stringify({
    iss: apiKey,
    sub: `web:${userId}`,
    name: nome,
    nbf: agora,
    exp: agora + 4 * 60 * 60,
    metadata: JSON.stringify({ role: "host", room_type: roomType, web: true }),
    video: {
      roomJoin: true, room: roomName, canPublish: true,
      canPublishData: true,
      canPublishSources: audio ? ["microphone"] : ["camera", "microphone"],
      canSubscribe: true,
      roomAdmin: true, roomCreate: true, roomRecord: false,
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

// deno-lint-ignore no-explicit-any
async function oficiaisLista(ctx: Ctx): Promise<any[]> {
  const { data } = await ctx.admin.from("official_messages")
    .select("id, title, body, image_url, created_at")
    .eq("active", true).order("created_at", { ascending: false })
    .limit(30);
  // deno-lint-ignore no-explicit-any
  return (data ?? []).map((m: any) => ({
    id: String(m.id), titulo: texto(m.title, "Lia Live"),
    texto: texto(m.body), imagem: texto(m.image_url),
    criado_em: m.created_at ?? null,
  }));
}

async function acoes100(
  ctx: Ctx, userId: string, acao: string,
  body: Record<string, unknown>,
): Promise<Response> {
  const perfil = await perfilCompleto(ctx, userId);
  if (!perfil) return erro("Conta nao encontrada.", 404);
  const saldo = perfil.saldo;
  const chave = texto(body.chave).slice(0, 120);
  const exigeChave = () => chave.length >= 8;

  if (acao === "vip_assinar") {
    if (!exigeChave()) return erro("Chave invalida.", 400);
    const nivel = Math.floor(numero(body.quantidade ?? body.nivel));
    if (nivel < 1 || nivel > 10) return erro("VIP invalido.", 400);
    const r = await acaoSql(ctx, userId, acao,
      { nivel, quantidade: nivel, chave });
    if (!r) return erro("VIP aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel assinar."), 409);
    const novo = await perfilCompleto(ctx, userId);
    return json({ ok: true, resultado: r.resultado ?? {},
      perfil: novo, saldo: novo?.saldo ?? saldo });
  }

  if (acao === "live_criar" || acao === "live_encerrar") {
    if (acao === "live_encerrar") {
      const roomId = texto(body.room_id);
      if (!UUID_RE.test(roomId)) return erro("Sala invalida.", 400);
      const r = await acaoSql(ctx, userId, acao, { room_id: roomId });
      if (!r) return erro("Aguardando ativacao no servidor.", 502);
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel encerrar."), 409);
      return json({ ok: true, resultado: r.resultado });
    }
    const tipo = texto(body.tipo, "video").toLowerCase();
    if (!["video", "audio", "pk"].includes(tipo)) {
      return erro("Tipo de live invalido.", 400);
    }
    const r = await acaoSql(ctx, userId, acao, {
      tipo, titulo: texto(body.titulo).slice(0, 80),
      capa: texto(body.capa).slice(0, 500),
    });
    if (!r) return erro("Abrir live aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel abrir a live."), 409);
    const sala = r.resultado?.sala ?? {};
    const roomName = String(sala.livekit_room_name ?? sala.id ?? "");
    const lk = await tokenLiveKitHost(userId, perfil.nome, roomName,
      tipo === "pk" ? "video" : tipo);
    if (!lk) return erro("Transmissao nao configurada no servidor.", 502);
    return json({ ok: true, sala: {
        id: String(sala.id ?? ""), titulo: texto(sala.title, "Live Lia Live"),
        tipo: texto(sala.room_type, tipo), status: texto(sala.status, "live"),
        publico: Math.max(0, numero(sala.viewer_count)),
        capa: texto(sala.cover_url), host_id: userId,
        host: perfil.nome, host_foto: perfil.foto,
      },
      server_url: lk.server_url, token: lk.token, room_name: roomName,
      perfil, saldo });
  }

  if (acao === "msg_lista") {
    const [{ data: dms }, oficiais] = await Promise.all([
      ctx.admin.from("direct_messages")
        .select("id, sender_id, receiver_id, body, read_at, created_at")
        .or(`sender_id.eq.${userId},receiver_id.eq.${userId}`)
        .order("created_at", { ascending: false }).limit(500),
      oficiaisLista(ctx),
    ]);
    // deno-lint-ignore no-explicit-any
    const porPessoa = new Map<string, any>();
    for (const m of dms ?? []) {
      const outro = String(m.sender_id) === userId
        ? String(m.receiver_id) : String(m.sender_id);
      if (!porPessoa.has(outro)) {
        porPessoa.set(outro, { user_id: outro,
          ultima: limparChat(String(m.body ?? "")).texto,
          criado_em: m.created_at ?? null, nao_lidas: 0 });
      }
      if (String(m.receiver_id) === userId && !m.read_at) {
        porPessoa.get(outro).nao_lidas++;
      }
    }
    const mapa = await mapaPerfis(ctx, [...porPessoa.keys()]);
    const conversas = [...porPessoa.values()].map((c) => {
      const pp = mapa.get(c.user_id);
      return { ...c, nome: pp ? pessoaPublica(pp).nome : "Lia Live",
        foto: pp ? texto(pp.avatar_url) : "",
        lia_id: pp?.lia_id != null ? String(pp.lia_id) : "",
        vip: pp ? numero(pp.vip_level) : 0,
        nivel: pp ? numero(pp.level) : 0 };
    });
    const ultimaOficial = oficiais[0];
    return json({ ok: true,
      conversas: [{
        user_id: "oficial", oficial: true,
        nome: "Mensagens Oficiais", foto: "", lia_id: "",
        vip: 0, nivel: 0, nao_lidas: 0,
        ultima: ultimaOficial
          ? (ultimaOficial.titulo || ultimaOficial.texto) : "",
        criado_em: ultimaOficial?.criado_em ?? null,
      }, ...conversas],
      oficiais: { nome: "Mensagens Oficiais", mensagens: oficiais } });
  }

  if (acao === "msg_conversa" || acao === "msg_enviar") {
    const outro = texto(body.user_id ?? body.outro_id);
    if (outro === "oficial" || outro === "oficiais") {
      if (acao === "msg_enviar") {
        return erro("Mensagens Oficiais sao so leitura.", 409);
      }
      return json({ ok: true, oficial: true,
        mensagens: await oficiaisLista(ctx) });
    }
    if (!UUID_RE.test(outro) || outro === userId) {
      return erro("Conversa invalida.", 400);
    }
    if (acao === "msg_enviar") {
      const mensagem = texto(body.texto).slice(0, 1000);
      if (!mensagem) return erro("Escreva uma mensagem.", 400);
      const r = await acaoSql(ctx, userId, acao,
        { user_id: outro, texto: mensagem });
      if (!r) return erro("Mensagens aguardando ativacao no servidor.", 502);
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel enviar."), 409);
    } else {
      // Marcar como lidas nao trava a abertura da conversa.
      await acaoSql(ctx, userId, "msg_ler", { user_id: outro });
    }
    const { data } = await ctx.admin.from("direct_messages")
      .select("id, sender_id, receiver_id, body, read_at, created_at")
      .or(`and(sender_id.eq.${userId},receiver_id.eq.${outro}),`
        + `and(sender_id.eq.${outro},receiver_id.eq.${userId})`)
      .order("created_at", { ascending: false }).limit(100);
    const mapa = await mapaPerfis(ctx, [outro]);
    const pp = mapa.get(outro);
    return json({ ok: true,
      pessoa: pp ? pessoaPublica(pp) : { id: outro, nome: "Lia Live" },
      mensagens: [...(data ?? [])].reverse().map((m) => ({
        id: String(m.id), minha: String(m.sender_id) === userId,
        texto: limparChat(String(m.body ?? "")).texto,
        criado_em: m.created_at ?? null, lida: !!m.read_at,
      })).filter((m) => m.texto !== "") });
  }

  if (acao === "saldo_detalhe" || acao === "historico") {
    const cfg = limparSegredos(await slugJson(ctx, "saldo_config") ?? {});
    if (acao === "saldo_detalhe") {
      return json({ ok: true, perfil, saldo, config: cfg });
    }
    const r = await acaoSql(ctx, userId, "historico", {});
    if (!r) return erro("Historico aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel carregar."), 409);
    // lia_crystal_history devolve {exchanges, withdrawals};
    // normaliza p/ uma lista so (titulo/valor/status/quando).
    const bruto = r.resultado ?? {};
    // deno-lint-ignore no-explicit-any
    const itens: any[] = [];
    for (const x of bruto.exchanges ?? []) {
      itens.push({ titulo: "Troca de cristais",
        valor: numero(x.coins), status: texto(x.status),
        quando: x.created_at ?? null,
        detalhe: `${numero(x.crystals)} cristais` });
    }
    for (const x of bruto.withdrawals ?? []) {
      itens.push({ titulo: "Saque via Pix",
        valor: -numero(x.crystals), status: texto(x.status),
        quando: x.requested_at ?? null,
        detalhe: texto(x.metodo_mascarado) });
    }
    itens.sort((a, b) =>
      String(b.quando ?? "").localeCompare(String(a.quando ?? "")));
    return json({ ok: true, saldo, config: cfg, historico: itens });
  }

  if (acao === "pacotes_pix") {
    const { data } = await ctx.admin.from("coin_packages")
      .select("*").eq("active", true).limit(50);
    // deno-lint-ignore no-explicit-any
    const pacotes = (data ?? []).map((p: any) => {
      const preco = numero(p.price_cents ?? p.preco_centavos
        ?? p.price_centavos ?? (p.price_brl != null
          ? Math.round(numero(p.price_brl) * 100) : 0));
      return { id: String(p.id), nome: texto(p.name ?? p.nome, "Pacote de moedas"),
        coins: numero(p.coins), bonus_coins: numero(p.bonus_coins),
        total: numero(p.coins) + numero(p.bonus_coins),
        preco_centavos: preco, ordem: numero(p.sort_order ?? p.ordem) };
    }).filter((p) => p.coins > 0 && p.preco_centavos > 0)
      .sort((a, b) => a.ordem - b.ordem || a.preco_centavos - b.preco_centavos);
    return json({ ok: true, pacotes, saldo,
      textos: limparSegredos(await slugJson(ctx, "pix_config") ?? {}) });
  }

  if (acao === "trocar_cristais" || acao === "sacar") {
    if (!exigeChave()) return erro("Chave invalida.", 400);
    const cristais = Math.floor(numero(body.cristais ?? body.crystals));
    if (cristais <= 0) return erro("Quantidade invalida.", 400);
    const params = acao === "trocar_cristais"
      ? { cristais, chave }
      : { cristais, chave,
          pix_nome: texto(body.pix_nome ?? body.nome).slice(0, 120),
          pix_chave: texto(body.pix_chave ?? body.chave_pix).slice(0, 160) };
    if (acao === "sacar" && (!params.pix_nome || !params.pix_chave)) {
      return erro("Informe nome e chave Pix do saque.", 400);
    }
    const r = await acaoSql(ctx, userId, acao, params);
    if (!r) return erro("Aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel concluir."), 409);
    const novo = await perfilCompleto(ctx, userId);
    return json({ ok: true, resultado: r.resultado,
      saldo: novo?.saldo ?? saldo });
  }

  if (acao === "loja" || acao === "loja_comprar") {
    if (acao === "loja_comprar") {
      const item = texto(body.item_key ?? body.item).slice(0, 120);
      if (!item) return erro("Item invalido.", 400);
      const r = await acaoSql(ctx, userId, acao, { item_key: item });
      if (!r) return erro("Loja aguardando ativacao no servidor.", 502);
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel comprar."), 409);
      const novo = await perfilCompleto(ctx, userId);
      return json({ ok: true, resultado: r.resultado,
        saldo: novo?.saldo ?? saldo });
    }
    const { data: partes } = await ctx.admin.from("announcements")
      .select("slug, body").like("slug", "accessory_shop%")
      .eq("active", true).limit(20);
    // deno-lint-ignore no-explicit-any
    const itens: any[] = [];
    for (const row of partes ?? []) {
      let cfg = row.body;
      for (let i = 0; i < 2 && typeof cfg === "string"; i++) {
        try { cfg = JSON.parse(cfg); } catch { cfg = null; }
      }
      for (const item of cfg?.items ?? []) {
        if (item && item.active !== false) itens.push(limparSegredos(item));
      }
    }
    itens.sort((a, b) => numero(a.sort_order) - numero(b.sort_order));
    const estado = await acaoSql(ctx, userId, "loja_estado", {});
    const possuidos = new Set<string>(
      estado?.ok && Array.isArray(estado.resultado?.owned)
        ? estado.resultado.owned.map(String) : []);
    // Catalogo real: {key, category: frame|bubble|vehicle, name,
    // emoji, price_coins}; normaliza p/ a tela e marca comprado.
    const categoriaWeb: Record<string, string> = {
      frame: "molduras", bubble: "acessorios", vehicle: "veiculos",
    };
    const normalizados = itens.map((item) => ({
      item_key: texto(item.key ?? item.item_key),
      nome: texto(item.name ?? item.nome, "Item"),
      emoji: texto(item.emoji, "👑"),
      imagem: texto(item.image_url ?? item.icon_url ?? item.imagem),
      preco: numero(item.price_coins ?? item.preco),
      categoria: categoriaWeb[String(item.category ?? "")] ??
        texto(item.category, "molduras"),
      vip_level: numero(item.vip_level),
      comprado: possuidos.has(texto(item.key ?? item.item_key)),
    })).filter((item) => item.item_key && item.preco > 0);
    return json({ ok: true, itens: normalizados, saldo,
      estado: estado?.ok ? estado.resultado : null });
  }

  if (acao === "agencias" || acao === "agencia_entrar"
      || acao === "agencia_criar" || acao === "agencia_gerenciar") {
    if (acao !== "agencias") {
      const params: Record<string, unknown> = {
        codigo: texto(body.codigo).replace(/\D/g, "").slice(0, 6),
        agencia_id: texto(body.agencia_id),
        nome: texto(body.nome).slice(0, 80),
        descricao: texto(body.descricao).slice(0, 1000),
        contato_tipo: texto(body.contato_tipo).slice(0, 40),
        contato: texto(body.contato).slice(0, 80),
        hosts: Math.floor(numero(body.hosts)),
        experiencia: texto(body.experiencia).slice(0, 500),
        operacao: texto(body.operacao).slice(0, 40),
        host_id: texto(body.host_id),
        motivo: texto(body.motivo).slice(0, 300),
      };
      const alias: Record<string, string> = { adicionar: "adicionar_host",
        remover: "remover_host", fechar: "fechar_live" };
      if (alias[params.operacao as string]) {
        params.operacao = alias[params.operacao as string];
      }
      if (!params.host_id && texto(body.lia_id)) {
        const { data: alvo } = await ctx.admin.from("profiles")
          .select("id").eq("lia_id",
            Number(texto(body.lia_id).replace(/\D/g, "")))
          .maybeSingle();
        if (alvo) params.host_id = String(alvo.id);
      }
      const r = await acaoSql(ctx, userId, acao, params);
      if (!r) return erro("Agencias aguardando ativacao no servidor.", 502);
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel concluir."), 409);
      const res = r.resultado ?? {};
      if (acao === "agencia_gerenciar" && res.agencia) {
        const ag = res.agencia;
        return json({ ok: true, resultado: res, perfil, saldo,
          agencia: { id: String(ag.id ?? ""),
            nome: texto(ag.name ?? ag.nome, "Minha agencia"),
            descricao: texto(ag.description ?? ag.descricao),
            status: texto(ag.status),
            codigo: ag.lia_code != null ? String(ag.lia_code) : "",
            foto: texto(ag.logo_url ?? ag.foto), dono: true },
          // deno-lint-ignore no-explicit-any
          membros: (res.membros ?? []).map((m: any) => ({
            id: String(m.id ?? ""), user_id: String(m.id ?? ""),
            nome: texto(m.nome, "Host"), foto: texto(m.avatar_url),
            lia_id: m.lia_id != null ? String(m.lia_id) : "",
            vip: numero(m.vip_level), nivel: numero(m.level),
          })),
          solicitacoes: res.solicitacoes ?? [],
          mensagens: res.mensagens ?? [] });
      }
      return json({ ok: true, ...res, resultado: res, perfil, saldo });
    }
    const codigo = texto(body.codigo).replace(/\D/g, "");
    let consulta = ctx.admin.from("agencies")
      .select("id, name, description, status, owner_id, lia_code, logo_url, created_at")
      .eq("status", "active").limit(50);
    if (/^[0-9]{6}$/.test(codigo)) {
      consulta = consulta.eq("lia_code", Number(codigo));
    }
    const { data: lista } = await consulta;
    // deno-lint-ignore no-explicit-any
    const publica = (a: any) => a ? {
      id: String(a.id), nome: texto(a.name, "Agencia"),
      descricao: texto(a.description), status: texto(a.status),
      codigo: a.lia_code != null ? String(a.lia_code) : "",
      foto: texto(a.logo_url), dono: String(a.owner_id ?? "") === userId,
    } : null;
    const { data: minha } = perfil.agencia_id
      ? await ctx.admin.from("agencies")
        .select("id, name, description, status, owner_id, lia_code, logo_url")
        .eq("id", perfil.agencia_id).maybeSingle()
      : { data: null };
    const { data: donoDe } = await ctx.admin.from("agencies")
      .select("id, name, description, status, owner_id, lia_code, logo_url")
      .eq("owner_id", userId).limit(1).maybeSingle();
    return json({ ok: true, agencias: (lista ?? []).map(publica),
      minha_agencia: publica(minha), agencia_do_dono: publica(donoDe),
      perfil, saldo });
  }

  if (acao.startsWith("revenda")) {
    if (!["revenda", "revenda_vender", "revenda_comprar_estoque",
        "revenda_sacar", "revenda_loja"].includes(acao)) {
      return erro("Acao invalida.", 400);
    }
    if (acao !== "revenda" && !exigeChave()
        && acao !== "revenda_loja") {
      return erro("Chave invalida.", 400);
    }
    const r = await acaoSql(ctx, userId, acao, {
      chave, ativar: body.ativar === true,
      cliente_lia_id: texto(body.cliente_lia_id ?? body.lia_id)
        .replace(/\D/g, "").slice(0, 20),
      coins: Math.floor(numero(body.coins)),
      preco_centavos: Math.floor(numero(body.preco_centavos)),
      valor_centavos: Math.floor(numero(body.valor_centavos)),
      chave_pix: texto(body.chave_pix).slice(0, 160),
      nome_loja: texto(body.nome_loja).slice(0, 80),
      operacao: texto(body.operacao).slice(0, 40),
      codigo: texto(body.codigo).slice(0, 80),
    });
    if (!r) return erro("Revenda aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel concluir."), 409);
    const novo = await perfilCompleto(ctx, userId);
    // lia_revenda_estado: {revendedor, pedidos, historico, ...}
    // no topo p/ a tela; liberado = ativo e nao bloqueado.
    const res = { ...(r.resultado ?? {}) };
    if (res.revendedor && typeof res.revendedor === "object") {
      const rev = { ...res.revendedor };
      delete rev.chave_pix;
      res.revendedor = rev;
    }
    const liberado = !!(res.revendedor &&
      res.revendedor.status === "ativo" && !res.revendedor.bloqueado);
    // Pacotes de estoque reais do Admin (revenda_config), so os
    // campos de preco/limite que a tela precisa.
    let estoqueOpcoes: unknown[] = [];
    if (acao === "revenda") {
      const cfg = await slugJson(ctx, "revenda_config");
      const coinsLista = Array.isArray(cfg?.estoque_coins)
        ? cfg.estoque_coins : [];
      const precos = Array.isArray(cfg?.estoque_precos_centavos)
        ? cfg.estoque_precos_centavos : [];
      estoqueOpcoes = coinsLista.map((coins: unknown, i: number) => ({
        coins: numero(coins),
        preco_centavos: numero(precos[i]),
      })).filter((o: { coins: number }) => o.coins > 0);
    }
    return json({ ok: true, ...res, resultado: res, liberado,
      estoque_opcoes: estoqueOpcoes,
      saldo: novo?.saldo ?? saldo });
  }

  if (acao === "sorte_enviar" || acao === "hongbao_criar") {
    const roomId = texto(body.room_id);
    if (!UUID_RE.test(roomId)) return erro("Sala invalida.", 400);
    if (acao === "hongbao_criar") {
      const r = await acaoSql(ctx, userId, acao, {
        room_id: roomId,
        valor: Math.floor(numero(body.valor)),
        quantia: Math.floor(numero(body.quantia)),
        tempo_seg: Math.floor(numero(body.tempo_seg) || 300),
        requisito: texto(body.requisito, "sem").slice(0, 30),
        aviso_geral: body.aviso_geral === true,
        modo: texto(body.modo, "coins").slice(0, 20),
      });
      if (!r) return erro("Hongbao aguardando ativacao no servidor.", 502);
      if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel criar."), 409);
      const novo = await perfilCompleto(ctx, userId);
      return json({ ok: true, resultado: r.resultado,
        saldo: novo?.saldo ?? saldo, chat: await chatLista(ctx, roomId) });
    }
    if (!exigeChave()) return erro("Chave invalida.", 400);
    const giftId = texto(body.gift_id);
    const quantidade = Math.floor(numero(body.quantidade) || 1);
    const marcados = Array.isArray(body.marcados)
      ? body.marcados.filter((x: unknown) =>
          typeof x === "string" && UUID_RE.test(x)).slice(0, 12)
      : [];
    if (!UUID_RE.test(giftId) || quantidade < 1 || quantidade > 1000) {
      return erro("Presente da sorte invalido.", 400);
    }
    const r = await acaoSql(ctx, userId, acao, {
      room_id: roomId, gift_id: giftId, quantidade,
      marcados, chave,
    });
    if (!r) return erro("Sorte aguardando ativacao no servidor.", 502);
    if (!r.ok) return erro(String(r.erro ?? "Nao foi possivel enviar."), 409);
    const novo = await perfilCompleto(ctx, userId);
    return json({ ok: true, resultado: r.resultado,
      saldo: novo?.saldo ?? saldo, chat: await chatLista(ctx, roomId) });
  }

  if (acao === "video_adicionar" || acao === "video_excluir") {
    const bruto = texto(body.url ?? body.video_id);
    const m = bruto.match(
      /(?:youtube\.com\/(?:watch\?[^#]*v=|shorts\/|embed\/|live\/)|youtu\.be\/)([A-Za-z0-9_-]{11})/);
    const vid = m ? m[1]
      : (/^[A-Za-z0-9_-]{11}$/.test(bruto) ? bruto : "");
    if (!vid) return erro("Cole um link valido do YouTube.", 400);
    const slug = `youtube_videos_${userId}`;
    const { data: atual } = await ctx.admin.from("announcements")
      .select("body").eq("slug", slug).maybeSingle();
    let cfg: Record<string, unknown> = {};
    if (atual) {
      let parsed = atual.body;
      for (let i = 0; i < 2 && typeof parsed === "string"; i++) {
        try { parsed = JSON.parse(parsed); } catch { parsed = null; }
      }
      if (parsed && typeof parsed === "object") cfg = parsed;
    }
    let ids = (Array.isArray(cfg.videos) ? cfg.videos
      : String(cfg.videos ?? "").split(","))
      .map((x: unknown) => String(x).trim())
      .filter((x: string) => /^[A-Za-z0-9_-]{11}$/.test(x));
    const titulos: Record<string, string> =
      cfg.titulos && typeof cfg.titulos === "object"
        ? { ...(cfg.titulos as Record<string, string>) } : {};
    if (acao === "video_excluir") {
      if (!ids.includes(vid)) {
        return erro("So quem postou o link pode excluir este video.", 403);
      }
      ids = ids.filter((x: string) => x !== vid);
      delete titulos[vid];
    } else {
      ids = [vid, ...ids.filter((x: string) => x !== vid)].slice(0, 30);
      const titulo = texto(body.titulo).slice(0, 80);
      if (titulo) titulos[vid] = titulo;
    }
    const corpo = JSON.stringify(
      { user_id: userId, videos: ids.join(","), titulos });
    const escrita = atual
      ? await ctx.admin.from("announcements")
        .update({ body: corpo, active: true }).eq("slug", slug)
      : await ctx.admin.from("announcements").insert({
          slug, title: "Vídeos do YouTube", body: corpo,
          active: true,
        });
    if (escrita.error) {
      console.error("lia-web-qr video:", escrita.error.code ?? "");
      return erro("Nao foi possivel salvar o video agora.", 502);
    }
    return json({ ok: true, videos: await videosLista(ctx, userId) });
  }

  if (acao === "perfil_editar") {
    // Mesmos campos/limites do Editar Perfil do app:
    // apelido 60, bio 300, sexo da lista, aniversario
    // (birth_date), local (city) 60 e Link na Bio 200 so
    // com o recurso ligado e VIP minimo do Admin
    // (perfil_msg_config; trigger no servidor confere).
    const tem = (k: string) => body[k] !== undefined;
    const nome = tem("nome")
      ? texto(body.nome).slice(0, 60) : perfil.nome;
    if (!nome) return erro("Digite seu apelido.", 400);
    const bio = tem("bio") && typeof body.bio === "string"
      ? body.bio.trim().slice(0, 300) : perfil.bio;
    const sexoBruto = tem("gender") ? texto(body.gender)
      : tem("sexo") ? texto(body.sexo) : perfil.gender;
    const sexos = ["Masculino", "Feminino", "Outro",
      "Prefiro não dizer"];
    if (sexoBruto && !sexos.includes(sexoBruto)) {
      return erro("Sexo invalido.", 400);
    }
    const nascBruto = tem("birth_date") ? texto(body.birth_date)
      : tem("aniversario") ? texto(body.aniversario)
      : perfil.birth_date;
    if (nascBruto) {
      const m = nascBruto.match(/^(\d{4})-(\d{2})-(\d{2})$/);
      const d = m ? new Date(Date.UTC(+m[1], +m[2] - 1, +m[3]))
        : null;
      if (!m || !d || d.getUTCFullYear() !== +m[1] ||
          d.getUTCMonth() !== +m[2] - 1 ||
          d.getUTCDate() !== +m[3] || +m[1] < 1900 ||
          d.getTime() > Date.now()) {
        return erro("Aniversario invalido.", 400);
      }
    }
    const local = (tem("city") ? texto(body.city)
      : tem("local") ? texto(body.local)
      : tem("cidade") ? texto(body.cidade)
      : perfil.city).slice(0, 60);
    const link = (tem("bio_link") ? texto(body.bio_link)
      : tem("link") ? texto(body.link)
      : perfil.bio_link).slice(0, 200);
    if (link && link !== perfil.bio_link) {
      // Mesmo reconhecimento de link do app (LiaPerfilMsgCfg).
      const reLink = /^(?:https?:\/\/|www\.)[^\s<>"']+$|^[a-z0-9][a-z0-9-]*\.(?:com\.br|com|net|org|br|io|app|live|me|tv|gg|co|xyz|online|site)(?:\/[^\s<>"']*)?$/i;
      if (!reLink.test(link)) {
        return erro("Coloca um link valido, ex.: instagram.com/voce", 400);
      }
      if (!perfil.link_bio.liberado) {
        return erro("Link na Bio desativado pelo administrador.", 403);
      }
      if (!perfil.link_bio.pode) {
        return erro(`Exclusivo VIP ${perfil.link_bio.vip_minimo}: ` +
          "so quem e VIP pode colocar link na bio.", 403);
      }
    }
    const completo: Record<string, unknown> = {
      display_name: nome,
      bio: bio || null,
      city: local || null,
      gender: sexoBruto || null,
      birth_date: nascBruto || null,
      bio_link: link || null,
    };
    let { error } = await ctx.admin.from("profiles")
      .update(completo).eq("id", userId);
    let aviso = "";
    if (error) {
      const msg = String(error.message ?? "").toLowerCase();
      const colunaNova = /bio_link|gender|birth_date|schema cache|column/
        .test(msg);
      if (!colunaNova) {
        console.error("lia-web-qr perfil_editar:", error.code ?? "");
        return erro("Nao foi possivel salvar o perfil agora.", 502);
      }
      // Servidor sem as colunas novas: salva o basico e avisa,
      // igual ao app (sem fingir que salvou tudo).
      ({ error } = await ctx.admin.from("profiles").update({
        display_name: nome, bio: bio || null, city: local || null,
      }).eq("id", userId));
      if (error) {
        console.error("lia-web-qr perfil_editar:", error.code ?? "");
        return erro("Nao foi possivel salvar o perfil agora.", 502);
      }
      aviso = "Apelido, biografia e local salvos. Sexo, " +
        "aniversario e Link na Bio aguardam ativacao no servidor.";
    }
    const novo = await perfilCompleto(ctx, userId);
    return json({ ok: true, perfil: novo,
      saldo: novo?.saldo ?? saldo, ...(aviso ? { aviso } : {}) });
  }

  if (acao === "perfil_foto") {
    // Foto do perfil/capa: mesmo bucket e caminho do app
    // (avatars/<user>/avatar.jpg e profile-cover.jpg, colunas
    // avatar_url/cover_url). Aceita base64 pequeno (ate
    // ~1,5 MB decodificado) ou URL https pronta.
    const campoBruto = texto(body.campo ?? body.tipo, "avatar")
      .toLowerCase();
    const ehCapa = ["cover", "capa", "cover_url"].includes(campoBruto);
    if (!ehCapa && !["avatar", "foto", "avatar_url"]
        .includes(campoBruto)) {
      return erro("Foto invalida.", 400);
    }
    const coluna = ehCapa ? "cover_url" : "avatar_url";
    const arquivo = ehCapa ? "profile-cover.jpg" : "avatar.jpg";
    let urlFinal = texto(body.url).slice(0, 500);
    if (urlFinal && !/^https:\/\//i.test(urlFinal)) {
      return erro("URL da foto invalida.", 400);
    }
    if (!urlFinal) {
      const bruto = typeof body.imagem_base64 === "string"
        ? body.imagem_base64 : typeof body.base64 === "string"
        ? body.base64 : "";
      const b64 = bruto.replace(/^data:image\/[a-z+]+;base64,/i, "")
        .replace(/\s/g, "");
      if (!b64 || b64.length > 2100000 ||
          !/^[A-Za-z0-9+/]+={0,2}$/.test(b64)) {
        return erro("Foto invalida ou grande demais (max. 1,5 MB).", 400);
      }
      let bytes: Uint8Array;
      try {
        const bin = atob(b64);
        bytes = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) {
          bytes[i] = bin.charCodeAt(i);
        }
      } catch {
        return erro("Foto invalida.", 400);
      }
      const ehJpeg = bytes[0] === 0xff && bytes[1] === 0xd8;
      const ehPng = bytes[0] === 0x89 && bytes[1] === 0x50;
      const ehWebp = bytes[0] === 0x52 && bytes[1] === 0x49 &&
        bytes[8] === 0x57 && bytes[9] === 0x45;
      if (!ehJpeg && !ehPng && !ehWebp) {
        return erro("Envie uma foto JPG, PNG ou WebP.", 400);
      }
      const caminho = `${userId}/${arquivo}`;
      const subida = await ctx.admin.storage.from("avatars")
        .upload(caminho, bytes, {
          contentType: ehPng ? "image/png"
            : ehWebp ? "image/webp" : "image/jpeg",
          upsert: true,
        });
      if (subida.error) {
        console.error("lia-web-qr perfil_foto:",
          subida.error.message?.slice(0, 80) ?? "");
        return erro("Nao foi possivel enviar a foto agora.", 502);
      }
      const publica = ctx.admin.storage.from("avatars")
        .getPublicUrl(caminho);
      urlFinal = `${publica.data.publicUrl}?v=${Date.now()}`;
    }
    const { error } = await ctx.admin.from("profiles")
      .update({ [coluna]: urlFinal }).eq("id", userId);
    if (error) {
      console.error("lia-web-qr perfil_foto:", error.code ?? "");
      return erro("Nao foi possivel salvar a foto agora.", 502);
    }
    const novo = await perfilCompleto(ctx, userId);
    return json({ ok: true, perfil: novo,
      saldo: novo?.saldo ?? saldo, [coluna]: urlFinal });
  }

  if (acao === "amigos") {
    const { data: linhas } = await ctx.admin.from("friendships")
      .select("requester_id, addressee_id, status, created_at")
      .or(`requester_id.eq.${userId},addressee_id.eq.${userId}`)
      .order("created_at", { ascending: false }).limit(200);
    const aceitos = ["accepted", "approved", "friend", "friends"];
    const ids: string[] = [];
    for (const f of linhas ?? []) {
      if (!aceitos.includes(String(f.status ?? ""))) continue;
      const outro = String(f.requester_id) === userId
        ? String(f.addressee_id) : String(f.requester_id);
      if (UUID_RE.test(outro) && outro !== userId && !ids.includes(outro)) {
        ids.push(outro);
      }
    }
    const [mapa, presenca] = await Promise.all([
      mapaPerfis(ctx, ids),
      ids.length
        ? ctx.admin.from("lia_presence")
          .select("user_id, last_seen_at, hidden").in("user_id", ids)
        : Promise.resolve({ data: [] }),
    ]);
    const online = new Set<string>();
    for (const pr of presenca.data ?? []) {
      const visto = Date.parse(String(pr.last_seen_at ?? ""));
      if (!pr.hidden && visto > 0 && Date.now() - visto < 90000) {
        online.add(String(pr.user_id));
      }
    }
    const amigos = ids.map((id) => {
      const pp = mapa.get(id);
      return { id, user_id: id,
        nome: pp ? pessoaPublica(pp).nome : "Lia Live",
        foto: pp ? texto(pp.avatar_url) : "",
        lia_id: pp?.lia_id != null ? String(pp.lia_id) : "",
        vip: pp ? numero(pp.vip_level) : 0,
        nivel: pp ? numero(pp.level) : 0,
        online: online.has(id) };
    }).sort((a, b) => Number(b.online) - Number(a.online));
    return json({ ok: true, amigos });
  }

  return erro("Acao invalida.", 400);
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
    const [reais, demo, banner, destaques] = await Promise.all([
      livesReais(ctx), livesDemo(ctx), bannerOficial(ctx),
      destaquesLista(ctx)]);
    if (reais.erro && !demo.lives.length) {
      return erro("Nao foi possivel carregar as lives.", 502);
    }
    return json({
      ok: true,
      ...(reais.erro ? { lives_erro: reais.erro } : {}),
      banner_oficial: banner,
      destaques,
      lives: [...reais.lives, ...demo.lives].map((l) => ({
        ...l,
        host_nome: l.host,
        host: {
          nome: l.host,
          foto: l.host_foto,
          lia_id: l.host_lia_id,
          vip: l.host_vip,
          nivel: l.host_nivel,
        },
      })),
    });
  }

  // ---- Etapa 1: telas do app pela sessao web ----------------
  const acoesWeb = ["inicio", "buscar", "videos", "ranking", "sala",
    "chat", "chat_enviar", "presentes", "presente_enviar", "livekit"];
  const acoes100Lista = ["live_criar", "live_encerrar", "msg_lista",
    "msg_conversa", "msg_enviar", "saldo_detalhe", "pacotes_pix",
    "trocar_cristais", "sacar", "historico", "loja", "loja_comprar",
    "agencias", "agencia_entrar", "agencia_criar",
    "agencia_gerenciar", "revenda", "revenda_vender",
    "revenda_comprar_estoque", "revenda_sacar", "revenda_loja",
    "sorte_enviar", "hongbao_criar", "vip_assinar", "video_adicionar",
    "video_excluir", "perfil_editar", "perfil_foto", "amigos"];
  if (acoes100Lista.includes(acao)) {
    const userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) {
      return erro("Sessao expirada. Entre de novo pelo QR Code.", 401);
    }
    return await acoes100(ctx, userId, acao, body);
  }
  if (acoesWeb.includes(acao)) {
    const userId = await usuarioDaSessaoWeb(ctx, body);
    if (!userId) {
      return erro("Sessao expirada. Entre de novo pelo QR Code.", 401);
    }
    if (acao === "inicio") {
      const [perfil, reais, demo, banner, destaques, videos,
        ranking] = await Promise.all([
        perfilCompleto(ctx, userId), livesReais(ctx),
        livesDemo(ctx), bannerOficial(ctx), destaquesLista(ctx),
        videosLista(ctx, userId), rankingLista(ctx),
      ]);
      if (!perfil) return erro("Conta nao encontrada.", 404);
      return json({ ok: true, perfil, saldo: perfil.saldo,
        lives: [...reais.lives, ...demo.lives],
        lives_reais: reais.lives.length,
        demo_ativo: demo.ativo,
        // Erro de rooms nao e silencioso: a tela avisa e as
        // demo seguem aparecendo.
        ...(reais.erro ? { lives_erro: reais.erro } : {}),
        banner_oficial: banner,
        oficial: banner,
        destaques,
        destaque: destaques[0] ?? null,
        videos, ranking });
    }
    if (acao === "videos") return json({ ok: true, videos: await videosLista(ctx, userId) });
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
      const publicar = body.publicar === true &&
        String(room.host_id ?? "") === userId &&
        !room.is_official;
      const lk = publicar
        ? await tokenLiveKitHost(userId,
            perfil?.nome ?? "Host",
            String(room.livekit_room_name ?? room.id),
            String(room.room_type ?? "video"))
        : await tokenLiveKitEspectador(userId,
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
    // Meta da sala (moedinha das Tarefas do Host): mesma fonte
    // do app, RPC lia_host_task_room(p_host) via lia_web_acao
    // (auth.uid() da sessao). Sem fonte/erro: meta null +
    // meta_erro, nunca numero inventado.
    let meta: unknown = null;
    let metaErro = "";
    if (UUID_RE.test(String(room.host_id ?? ""))) {
      const rMeta = await acaoSql(ctx, userId, "meta_sala",
        { host_id: String(room.host_id) });
      const hoje = rMeta?.ok ? rMeta.resultado?.today : null;
      if (hoje && typeof hoje === "object") {
        meta = {
          luck_meta: Math.max(0, numero(hoje.luck_meta)),
          valor: Math.max(0, numero(hoje.luck_meta)),
          video_min: Math.max(0, numero(hoje.video_min)),
          audio_min: Math.max(0, numero(hoje.audio_min)),
          dia: rMeta.resultado?.day ?? null,
        };
      } else {
        metaErro = String(rMeta?.erro ??
          "Meta aguardando ativacao no servidor.");
      }
    }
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
        host_lia_id: host?.lia_id != null ? String(host.lia_id) : "",
        host_vip: host ? numero(host.vip_level) : 0,
        host_nivel: host ? numero(host.level) : 0,
        demo: false,
        meta,
        ...(metaErro ? { meta_erro: metaErro } : {}),
        cadeiras: (participantes.data ?? [])
          .filter((x: Record<string, unknown>) =>
            x.seat_number != null || x.role === "seated" || x.role === "cohost")
          // deno-lint-ignore no-explicit-any
          .map((x: any) => {
            const pp = mapa.get(String(x.user_id ?? ""));
            return { numero: x.seat_number ?? null,
              user_id: String(x.user_id ?? ""),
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
