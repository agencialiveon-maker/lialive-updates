// Lia Live — Pix Mercado Pago: codigo compartilhado das Edge
// Functions. PREPARADO, NAO DEPLOYADO (troca de provedor ->
// Mercado Pago a pedido do Marcio; deploy so com autorizacao).
//
// Docs oficiais (conferidas 2026-12-17):
//   POST https://api.mercadopago.com/v1/payments
//     Authorization: Bearer <Access Token>  (secret do servidor)
//     X-Idempotency-Key: <uuid>             (obrigatorio)
//     { transaction_amount, description, payment_method_id:"pix",
//       payer:{email,...}, external_reference, notification_url,
//       date_of_expiration }
//     Resposta pending + point_of_interaction.transaction_data
//       .qr_code (copia-e-cola) e .qr_code_base64 (imagem PNG).
//   GET  https://api.mercadopago.com/v1/payments/{id}
//     status: pending|approved|authorized|in_process|rejected|
//             cancelled|refunded|charged_back...
//   Webhook topico "payment": query data.id + headers x-signature
//     (ts=...,v1=HMAC-SHA256(secret, "id:<data.id>;request-id:
//     <x-request-id>;ts:<ts>;")) e x-request-id. Secret gerado em
//     Suas integracoes > Webhooks > Configurar notificacoes.
//
// Tokens: o Marcio cola no painel Admin (pagina Pix/API) e a
// funcao pix-config (admin-only) grava na tabela privada
// lia_pix_provider_config (so service_role; SQL-PIX-TOKENS-
// PAINEL.sql). Leitura: painel primeiro, secrets de ambiente
// MERCADOPAGO_ACCESS_TOKEN / MERCADOPAGO_WEBHOOK_SECRET como
// reserva. Token salvo nunca volta para o Admin (so sim/nao).
//
// Banco reaproveitado sem SQL novo: coin_packages, pix_orders
// (provider='mercadopago'), pix_webhook_events, coin_credit_ledger
// e RPC lia_pix_credit_order. A RPC exige p_provider_status='paid';
// aqui 'approved' do Mercado Pago e mapeado para 'paid' SOMENTE
// depois de reconsultar a API e conferir id+external_reference+
// valor. O status cru fica em provider_status apos o credito.
import { createClient } from "jsr:@supabase/supabase-js@2";

export const MP_BASE = "https://api.mercadopago.com";
export const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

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

export interface BaseCtx {
  // deno-lint-ignore no-explicit-any
  admin: any;
  // deno-lint-ignore no-explicit-any
  auth: any;
  supabaseUrl: string;
}

export interface Ctx extends BaseCtx {
  mpToken: string;
  mpWebhookSecret: string | null;
}

/** Contexto sem token MP (pix-config precisa dele p/ gravar o
 *  primeiro token; nao pode exigir token para existir). */
export function makeBaseCtx(): BaseCtx | null {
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
    supabaseUrl,
  };
}

export interface MpConfigStatus {
  accessToken: string | null;
  webhookSecret: string | null;
  accessTokenSource: "painel" | "servidor" | null;
  webhookSecretSource: "painel" | "servidor" | null;
  updatedAt: string | null;
  tableReady: boolean;
}

/** Tokens efetivos: painel (tabela privada) primeiro, ambiente
 *  como reserva. Tabela ausente nao quebra: cai p/ ambiente. */
export async function loadMpConfig(base: BaseCtx): Promise<MpConfigStatus> {
  const envToken = Deno.env.get("MERCADOPAGO_ACCESS_TOKEN")?.trim() || null;
  const envSecret =
    Deno.env.get("MERCADOPAGO_WEBHOOK_SECRET")?.trim() || null;
  let dbToken: string | null = null;
  let dbSecret: string | null = null;
  let updatedAt: string | null = null;
  let tableReady = false;
  try {
    const { data, error } = await base.admin
      .from("lia_pix_provider_config")
      .select("access_token, webhook_secret, updated_at")
      .eq("id", 1).maybeSingle();
    if (!error) {
      tableReady = true;
      dbToken = typeof data?.access_token === "string" &&
          data.access_token.trim()
        ? data.access_token.trim()
        : null;
      dbSecret = typeof data?.webhook_secret === "string" &&
          data.webhook_secret.trim()
        ? data.webhook_secret.trim()
        : null;
      updatedAt = data?.updated_at ?? null;
    }
  } catch { /* tabela ainda nao criada: usa ambiente */ }
  return {
    accessToken: dbToken ?? envToken,
    webhookSecret: dbSecret ?? envSecret,
    accessTokenSource: dbToken ? "painel" : envToken ? "servidor" : null,
    webhookSecretSource: dbSecret ? "painel" : envSecret ? "servidor" : null,
    updatedAt,
    tableReady,
  };
}

/** Contexto completo p/ falar com o Mercado Pago; null sem token. */
export async function makeCtx(): Promise<Ctx | null> {
  const base = makeBaseCtx();
  if (!base) return null;
  const cfg = await loadMpConfig(base);
  if (!cfg.accessToken) return null;
  return { ...base, mpToken: cfg.accessToken, mpWebhookSecret: cfg.webhookSecret };
}

/** Usuario logado a partir do JWT do app; null se invalido. */
export async function requireUser(ctx: BaseCtx, req: Request) {
  const token = (req.headers.get("Authorization") ?? "")
    .replace(/^Bearer\s+/i, "").trim();
  if (!token) return null;
  const { data, error } = await ctx.auth.auth.getUser(token);
  if (error || !data?.user) return null;
  return data.user;
}

/** Usuario Admin (profiles.role='admin'); null se nao for. */
export async function requireAdmin(ctx: BaseCtx, req: Request) {
  const user = await requireUser(ctx, req);
  if (!user) return null;
  const { data: profile } = await ctx.admin.from("profiles")
    .select("role").eq("id", user.id).maybeSingle();
  return profile?.role === "admin" ? user : null;
}

export interface MpPayment {
  id?: number | string;
  status?: string;
  status_detail?: string;
  transaction_amount?: number;
  external_reference?: string;
  date_of_expiration?: string;
  fee_details?: Array<{ type?: string; amount?: number }>;
  transaction_details?: { net_received_amount?: number };
  point_of_interaction?: {
    transaction_data?: {
      qr_code?: string;
      qr_code_base64?: string;
      ticket_url?: string;
    };
  };
}

export async function mp(
  ctx: Ctx,
  method: string,
  path: string,
  body?: unknown,
  idempotencyKey?: string,
): Promise<{ status: number; data: MpPayment | null }> {
  const headers: Record<string, string> = {
    "Authorization": `Bearer ${ctx.mpToken}`,
    "Content-Type": "application/json",
  };
  if (idempotencyKey) headers["X-Idempotency-Key"] = idempotencyKey;
  const res = await fetch(`${MP_BASE}${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  let data: MpPayment | null = null;
  try {
    data = await res.json();
  } catch { /* corpo vazio */ }
  return { status: res.status, data };
}

// Status Mercado Pago -> status interno (check do pix_orders).
const STATUS_MAP: Record<string, string> = {
  pending: "pending",
  in_process: "review",
  authorized: "review",
  approved: "approved",
  rejected: "rejected",
  cancelled: "expired",
  refunded: "refunded",
  charged_back: "refunded",
};

/**
 * Reconsulta o pagamento no Mercado Pago, atualiza o pedido e
 * credita se (e somente se) status == approved, mesmo id, mesmo
 * external_reference (id do pedido) e mesmo valor.
 */
// deno-lint-ignore no-explicit-any
export async function syncOrder(ctx: Ctx, order: any): Promise<any> {
  if (!order?.provider_payment_id || order.credited_at) return order;
  const { status, data } = await mp(
    ctx,
    "GET",
    `/v1/payments/${encodeURIComponent(order.provider_payment_id)}`,
  );
  if (
    status !== 200 || !data ||
    String(data.id) !== String(order.provider_payment_id)
  ) {
    await ctx.admin.from("pix_orders")
      .update({ last_checked_at: new Date().toISOString() })
      .eq("id", order.id);
    return order;
  }
  const amountCents = Math.round(Number(data.transaction_amount) * 100);
  const rawStatus = String(data.status ?? "");
  const patch: Record<string, unknown> = {
    provider_status: rawStatus,
    last_checked_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  };
  const fee = (data.fee_details ?? [])
    .reduce((s, f) => s + (Number(f.amount) || 0), 0);
  if (fee > 0) patch.fee_cents = Math.round(fee * 100);
  const net = data.transaction_details?.net_received_amount;
  if (typeof net === "number") patch.liquid_cents = Math.round(net * 100);

  const refOk = !data.external_reference ||
    data.external_reference === order.id;
  if (rawStatus === "approved" && amountCents === order.price_cents && refOk) {
    // RPC atual exige 'paid': mapeado aqui apos a reconsulta.
    const { data: credit, error } = await ctx.admin.rpc(
      "lia_pix_credit_order",
      {
        p_order_id: order.id,
        p_provider_status: "paid",
        p_amount_cents: amountCents,
      },
    );
    if (!error && credit?.ok) {
      await ctx.admin.from("pix_orders")
        .update({ provider_status: "approved", ...patch, status: "credited" })
        .eq("id", order.id);
      const { data: fresh } = await ctx.admin.from("pix_orders")
        .select("*").eq("id", order.id).maybeSingle();
      return fresh ?? order;
    }
    console.error("pix-mp: credito recusado", order.id,
      error?.code ?? credit?.error);
    patch.status = "paid"; // aprovado sem credito: Admin confere
  } else if (rawStatus === "refunded" || rawStatus === "charged_back") {
    // Nao debita automatico (moedas podem ter sido gastas).
    patch.status = "refunded";
  } else {
    patch.status = STATUS_MAP[rawStatus] ?? order.status;
  }
  const { data: fresh } = await ctx.admin.from("pix_orders")
    .update(patch).eq("id", order.id).select("*").maybeSingle();
  return fresh ?? order;
}

// deno-lint-ignore no-explicit-any
export function publicOrder(o: any) {
  return {
    order_id: o.id,
    status: o.status,
    provider_status: o.provider_status,
    provider: "mercadopago",
    package_name: o.package_name,
    price_cents: o.price_cents,
    coins: o.coins,
    bonus_coins: o.bonus_coins,
    // qr_code_url guarda data URI PNG (qr_code_base64 do MP) ou
    // ticket_url; o app decodifica data: e baixa http(s).
    qr_code_url: o.qr_code_url,
    qr_copy_paste: o.qr_copy_paste,
    credited: !!o.credited_at,
    created_at: o.created_at,
  };
}

// site-pix — ponte servidor-a-servidor entre o site PHP e o
// Pix ja configurado no app (mesmos pacotes, mesmo Mercado Pago).
// POST { segredo, acao: "pacotes" | "criar" | "status", ... }
// verify_jwt = false: quem chama e o PHP do site (sem JWT de
// usuario); a seguranca e o segredo do site conferido no banco
// via lia_site_confere (service_role). Sem segredo valido, nada
// e feito. Token do Mercado Pago NUNCA sai daqui nem vai p/ o
// site: o pagamento nasce igual ao pix-create do app e o credito
// continua sendo do pix-webhook / lia_pix_credit_order, uma vez.
// PREPARADO LOCALMENTE, NAO DEPLOYADO.

const UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function erro(mensagem: string, status = 400): Response {
  return json({ ok: false, erro: mensagem, error: mensagem }, status);
}

function expirationIso(minutes: number): string {
  // Mesmo padrao do pix-create (America/Sao_Paulo -03).
  const d = new Date(Date.now() + minutes * 60_000 - 3 * 3600_000);
  return d.toISOString().replace("Z", "-03:00");
}

// deno-lint-ignore no-explicit-any
async function perfilPorLiaId(admin: any, liaId: string): Promise<any> {
  const colunas = "id, lia_id, display_name, username, status, coins";
  // lia_id pode ser texto ou numero conforme o banco: tenta os
  // dois formatos sem inventar conta.
  for (const valor of [liaId, Number(liaId)]) {
    try {
      const { data, error } = await admin.from("profiles")
        .select(colunas).eq("lia_id", valor).limit(1).maybeSingle();
      if (!error && data) return data;
    } catch { /* tenta o outro formato */ }
  }
  return null;
}

// deno-lint-ignore no-explicit-any
function clientePublico(profile: any, liaId: string) {
  return {
    lia_id: String(profile?.lia_id ?? liaId),
    nome: String(
      profile?.display_name || profile?.username || "Usuario Lia Live",
    ),
  };
}

const TEXTOS_PIX = [
  "title",
  "subtitle",
  "badge_popular",
  "badge_best_seller",
  "badge_best_value",
  "step1",
  "step2",
  "step3",
];

// Textos do Admin do app (announcements slug=pix_config).
// Faltar slug/coluna nao quebra: devolve {} e o site usa o padrao.
// deno-lint-ignore no-explicit-any
async function textosPix(admin: any): Promise<Record<string, string>> {
  try {
    const { data, error } = await admin.from("announcements")
      .select("body").eq("slug", "pix_config").limit(1).maybeSingle();
    if (error || !data) return {};
    let corpo: unknown = data.body;
    if (typeof corpo === "string") {
      try {
        corpo = JSON.parse(corpo);
      } catch {
        return {};
      }
    }
    if (!corpo || typeof corpo !== "object") return {};
    const saida: Record<string, string> = {};
    for (const chave of TEXTOS_PIX) {
      const v = (corpo as Record<string, unknown>)[chave];
      if (typeof v === "string" && v.trim()) {
        saida[chave] = v.trim().slice(0, 200);
      }
    }
    return saida;
  } catch {
    return {};
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS });
  }
  if (req.method !== "POST") return erro("Use POST.", 405);

  const base = makeBaseCtx();
  if (!base) return erro("Servidor do app nao configurado.", 503);

  let body: Record<string, unknown>;
  try {
    const parsed = await req.json();
    if (!parsed || typeof parsed !== "object") throw new Error("json");
    body = parsed as Record<string, unknown>;
  } catch {
    return erro("JSON invalido.", 400);
  }

  // Segredo obrigatorio em toda acao, conferido no banco.
  const segredo = typeof body.segredo === "string" ? body.segredo : "";
  if (!segredo) return erro("Segredo do site nao informado.", 401);
  const { data: confere, error: confErr } = await base.admin.rpc(
    "lia_site_confere",
    { p_segredo: segredo },
  );
  if (confErr || confere !== true) {
    return erro("Segredo do site invalido.", 401);
  }

  const acao = typeof body.acao === "string" ? body.acao : "";

  if (acao === "pacotes") {
    const { data: pacotes, error } = await base.admin
      .from("coin_packages")
      .select("id, name, price_cents, coins, bonus_coins, sort_order")
      .eq("active", true)
      .order("sort_order", { ascending: true })
      .order("price_cents", { ascending: true })
      .order("created_at", { ascending: true });
    if (error) {
      console.error("site-pix pacotes:", error.code ?? "");
      return erro("Nao foi possivel carregar os pacotes do app.", 502);
    }
    const cfg = await loadMpConfig(base);
    return json({
      ok: true,
      fonte: "app",
      pix_disponivel: !!cfg.accessToken,
      textos: await textosPix(base.admin),
      pacotes: (pacotes ?? []).map((p: Record<string, unknown>) => ({
        id: p.id,
        nome: p.name,
        preco_centavos: p.price_cents,
        coins: p.coins,
        bonus_coins: p.bonus_coins ?? 0,
        total_coins: Number(p.coins ?? 0) + Number(p.bonus_coins ?? 0),
        ordem: p.sort_order ?? 0,
      })),
    });
  }

  if (acao === "criar") {
    const liaId = typeof body.lia_id === "string"
      ? body.lia_id.replace(/\D/g, "")
      : "";
    const packageId = typeof body.package_id === "string"
      ? body.package_id
      : "";
    const clientRequestId = typeof body.client_request_id === "string"
      ? body.client_request_id
      : "";
    const email = typeof body.email === "string" ? body.email.trim() : "";
    if (liaId.length < 3 || liaId.length > 12) {
      return erro("Digite seu Lia ID (so numeros).", 422);
    }
    if (!UUID.test(packageId) || !UUID.test(clientRequestId)) {
      return erro("Pacote invalido. Recarregue a pagina e tente de novo.", 400);
    }
    if (!EMAIL.test(email)) {
      return erro("Informe um e-mail valido para o Pix.", 422);
    }

    const profile = await perfilPorLiaId(base.admin, liaId);
    if (!profile) {
      return erro("Lia ID nao encontrado. Confira no seu perfil do app.", 404);
    }
    if (profile.status === "blocked" || profile.status === "banned") {
      return erro("Conta nao pode recarregar.", 403);
    }
    const cliente = clientePublico(profile, liaId);

    // Idempotencia: mesma tentativa nao gera dois pedidos.
    const { data: existing } = await base.admin.from("pix_orders")
      .select("*").eq("user_id", profile.id)
      .eq("client_request_id", clientRequestId).maybeSingle();
    if (existing) {
      if (["error", "expired", "rejected"].includes(existing.status)) {
        return erro(
          "A tentativa anterior nao gerou Pix. Toque em comprar de novo.",
          409,
        );
      }
      return json({ ok: true, ...publicOrder(existing), cliente });
    }

    const { data: pkg } = await base.admin.from("coin_packages")
      .select("*").eq("id", packageId).eq("active", true).maybeSingle();
    if (!pkg) return erro("Pacote indisponivel.", 404);
    if (pkg.price_cents < 500) return erro("Valor minimo R$ 5,00.", 400);

    const ctx = await makeCtx();
    if (!ctx) {
      return erro(
        "Pix do app ainda nao configurado. Configure no Admin do app, em Pix.",
        503,
      );
    }

    // Reusa QR pendente do mesmo pacote/provedor (15 min), igual
    // ao pix-create do app.
    const since = new Date(Date.now() - 15 * 60_000).toISOString();
    const { data: pending } = await base.admin.from("pix_orders")
      .select("*").eq("user_id", profile.id)
      .eq("package_id", packageId).eq("provider", "mercadopago")
      .eq("status", "pending").gte("created_at", since)
      .order("created_at", { ascending: false }).limit(1).maybeSingle();
    if (pending?.qr_copy_paste) {
      return json({ ok: true, ...publicOrder(pending), cliente });
    }

    const { data: order, error: insErr } = await base.admin
      .from("pix_orders").insert({
        user_id: profile.id,
        package_id: pkg.id,
        package_name: pkg.name,
        price_cents: pkg.price_cents,
        coins: pkg.coins,
        bonus_coins: pkg.bonus_coins,
        client_request_id: clientRequestId,
        status: "creating",
        provider: "mercadopago",
      }).select("*").maybeSingle();
    if (insErr || !order) {
      console.error("site-pix criar pedido:", insErr?.code ?? "");
      return erro("Nao foi possivel criar o pedido. Tente de novo.", 500);
    }

    const { status, data } = await mp(ctx, "POST", "/v1/payments", {
      transaction_amount: pkg.price_cents / 100,
      description: `Lia Live - ${pkg.name} (site)`,
      payment_method_id: "pix",
      payer: { email },
      external_reference: order.id,
      notification_url: `${ctx.supabaseUrl}/functions/v1/pix-webhook`,
      date_of_expiration: expirationIso(15),
      metadata: { order_id: order.id, user_id: profile.id, origem: "site" },
    }, clientRequestId);

    const td = data?.point_of_interaction?.transaction_data;
    if ((status !== 200 && status !== 201) || !data?.id || !td?.qr_code) {
      await base.admin.from("pix_orders")
        .update({ status: "error", provider_status: `http_${status}` })
        .eq("id", order.id);
      console.error("site-pix: Mercado Pago recusou", status,
        data?.status_detail ?? "");
      if (status === 401 || status === 403) {
        return erro(
          "Pix do app recusado pelo Mercado Pago. Confira o Access Token no Admin do app, em Pix.",
          502,
        );
      }
      return erro("Nao foi possivel gerar o Pix. Tente de novo.", 502);
    }

    const qrUrl = td.qr_code_base64
      ? `data:image/png;base64,${td.qr_code_base64}`
      : (td.ticket_url ?? null);
    const { data: fresh } = await base.admin.from("pix_orders").update({
      provider_payment_id: String(data.id),
      status: "pending",
      provider_status: data.status ?? "pending",
      qr_code_url: qrUrl,
      qr_copy_paste: td.qr_code,
      updated_at: new Date().toISOString(),
    }).eq("id", order.id).select("*").maybeSingle();
    return json(
      { ok: true, ...publicOrder(fresh ?? order), cliente },
      201,
    );
  }

  if (acao === "status") {
    const liaId = typeof body.lia_id === "string"
      ? body.lia_id.replace(/\D/g, "")
      : "";
    const orderId = typeof body.order_id === "string" ? body.order_id : "";
    if (!UUID.test(orderId) || liaId.length < 3 || liaId.length > 12) {
      return erro("Pedido invalido.", 400);
    }
    const profile = await perfilPorLiaId(base.admin, liaId);
    if (!profile) return erro("Pedido nao encontrado.", 404);
    const { data: order } = await base.admin.from("pix_orders")
      .select("*").eq("id", orderId).eq("user_id", profile.id)
      .maybeSingle();
    if (!order) return erro("Pedido nao encontrado.", 404);

    // Reconsulta/credita pelo mesmo caminho do app (syncOrder ->
    // lia_pix_credit_order). Sem token, devolve o status gravado
    // (o webhook ainda pode ter creditado).
    const ctx = await makeCtx();
    const fresh = ctx ? await syncOrder(ctx, order) : order;
    let balance: number | null = null;
    if (fresh.credited_at) {
      const { data: p } = await base.admin.from("profiles")
        .select("coins").eq("id", profile.id).maybeSingle();
      balance = p?.coins ?? null;
    }
    return json({
      ok: true,
      ...publicOrder(fresh),
      balance,
      cliente: clientePublico(profile, liaId),
    });
  }

  return erro("Acao invalida.", 400);
});
