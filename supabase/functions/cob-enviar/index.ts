// Envio das notificações da Cobrança (cobranca.html, aba Notificações; fila em supabase/cobranca_notificacoes.sql).
// Chamada pela página com o login de quem envia (verify_jwt): só quem entra na Cobrança envia. Corpo:
//   { ids: [uuid…] }                      envia as notificações pendentes escolhidas
//   { ids: [uuid…], teste_para: "e-mail" } manda uma cópia de cada uma para esse e-mail, com [TESTE] no assunto, e não marca nada
// E-mail pelo SMTP da Cobrança: segredos COB_SMTP_USER, COB_SMTP_PASS e COB_SMTP_FROM (ex.: "Cobranca Araujo Locacao
// <cobranca@araujolocacao.com.br>"); servidor e porta de COB_SMTP_HOST/COB_SMTP_PORT ou, se faltarem, de SMTP_HOST/SMTP_PORT.
// Sem os segredos da Cobrança nada é enviado de verdade; o TESTE usa o SMTP do portal (visitas@) enquanto isso.
// Cada envio leva cópia oculta para o próprio e-mail da Cobrança (o SMTP não guarda em "Enviados").
import { createClient } from "npm:@supabase/supabase-js@2";
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

const PORTAL = Deno.env.get("PORTAL_URL") ?? "https://portal-interno-rust.vercel.app";
// CORS: devolve os cabeçalhos que o navegador pedir (versões novas do supabase-js mandam cabeçalhos a mais).
let cors: Record<string, string> = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Max-Age": "86400" };
const json = (corpo: unknown, status = 200) => new Response(JSON.stringify(corpo), { status, headers: { ...cors, "Content-Type": "application/json" } });
// No máximo 12 e-mails por chamada: cada envio leva alguns segundos e a função tem tempo limitado. A página manda em lotes.
const MAX_POR_CHAMADA = 12;
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
const NOMES: Record<string, string> = { amigavel: "cobrança amigável", locador_8: "aviso ao locador (8º dia)", notificacao_15: "notificação extrajudicial (15º dia)", locador_15: "atualização ao locador (15º dia)", desocupacao_20: "notificação para desocupação (20º dia)" };
// providência do cartão marcada como feita quando a notificação sai
const ACAO: Record<string, string> = { amigavel: "amigavel", locador_8: "locador", notificacao_15: "notificacao", desocupacao_20: "saida" };

function html(texto: string) {
  const corpo = esc(texto).replace(/(https?:\/\/[^\s<]+)/g, '<a href="$1" style="color:#004AAD">$1</a>').replace(/\n/g, "<br>");
  return `<!doctype html><html lang="pt-BR"><body style="margin:0;background:#f4f6f9;font-family:Arial,Helvetica,sans-serif;color:#1d2730">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f4f6f9;padding:24px 12px"><tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:640px;background:#ffffff;border-radius:14px;border:1px solid #dde3ea">
<tr><td align="center" style="padding:18px;border-bottom:4px solid #7FA3D0"><img src="${PORTAL}/logo-araujo.jpg" alt="Araujo Locação" height="52" style="height:52px;width:auto"></td></tr>
<tr><td style="padding:24px 26px;font-size:14px;line-height:1.55">${corpo}</td></tr></table></td></tr></table></body></html>`;
}

Deno.serve(async (req) => {
  const pedidos = req.headers.get("Access-Control-Request-Headers");
  if (pedidos) cors = { ...cors, "Access-Control-Allow-Headers": pedidos };
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const auth = req.headers.get("Authorization") ?? "";
  const url = Deno.env.get("SUPABASE_URL")!;
  const usuario = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
  const { data: u } = await usuario.auth.getUser();
  const email = u?.user?.email;
  if (!email) return json({ erro: "Entre de novo no portal." }, 401);
  const { data: pode } = await usuario.rpc("pode_cobranca");
  if (pode !== true) return json({ erro: "Sem acesso à Cobrança." }, 403);

  let body: { ids?: string[]; teste_para?: string } = {};
  try { body = await req.json(); } catch { /* vazio */ }
  const ids = (body.ids ?? []).filter((x) => /^[0-9a-f-]{36}$/i.test(x));
  if (ids.length > MAX_POR_CHAMADA) return json({ erro: `No máximo ${MAX_POR_CHAMADA} e-mails por vez.` }, 400);
  const teste = (body.teste_para ?? "").trim().toLowerCase();
  if (teste && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(teste)) return json({ erro: "E-mail de teste inválido." }, 400);
  if (!ids.length) return json({ erro: "Nenhuma notificação escolhida." }, 400);

  const sb = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: fila, error } = await sb.from("cob_notificacoes").select("*").in("id", ids).eq("situacao", "pendente");
  if (error) return json({ erro: error.message }, 500);

  const cobUser = Deno.env.get("COB_SMTP_USER"), cobPass = Deno.env.get("COB_SMTP_PASS");
  const temCobranca = !!(cobUser && cobPass);
  if (!temCobranca && !teste) return json({ erro: "O e-mail da Cobrança ainda não foi configurado (senha do cobranca@ no Supabase). Por enquanto só dá para enviar teste." }, 400);
  const host = Deno.env.get("COB_SMTP_HOST") ?? Deno.env.get("SMTP_HOST");
  const port = Number(Deno.env.get("COB_SMTP_PORT") ?? Deno.env.get("SMTP_PORT") ?? 465);
  const user = temCobranca ? cobUser! : Deno.env.get("SMTP_USER");
  const pass = temCobranca ? cobPass! : Deno.env.get("SMTP_PASS");
  const from = temCobranca ? (Deno.env.get("COB_SMTP_FROM") ?? cobUser!) : (Deno.env.get("SMTP_FROM") ?? user);
  if (!host || !user || !pass || !from) return json({ erro: "Servidor de e-mail não configurado." }, 500);

  const smtp = new SMTPClient({ connection: { hostname: host, port, tls: port === 465, auth: { username: user, password: pass } } });
  const enviadas: string[] = [], puladas: { id: string; motivo: string }[] = [], erros: { id: string; erro: string }[] = [];
  try {
    for (const n of fila ?? []) {
      if (!teste && n.pendencia && !n.editada) { puladas.push({ id: n.id, motivo: n.pendencia }); continue; }
      const para: string[] = teste ? [teste] : (n.para ?? []);
      if (!para.length) { puladas.push({ id: n.id, motivo: "Sem e-mail" }); continue; }
      const assunto = (teste ? `[TESTE para ${(n.para ?? []).join(", ") || "sem e-mail"}] ` : "") + (n.assunto ?? "Araujo Locação");
      try {
        await smtp.send({ from, to: para, ...(teste ? {} : { bcc: user }), replyTo: "cobranca@araujolocacao.com.br", subject: assunto, content: n.corpo ?? "", html: html(n.corpo ?? "") });
        if (!teste) {
          await sb.from("cob_notificacoes").update({ situacao: "enviada", enviada_em: new Date().toISOString(), enviada_por: email, erro: null, atualizado_em: new Date().toISOString() }).eq("id", n.id);
          await sb.from("cob_historico").insert({ cartao_id: n.cartao_id, tipo: "acao", autor: email, texto: `E-mail enviado: ${NOMES[n.tipo] ?? n.tipo}, para ${para.join(", ")}. Assunto: ${n.assunto}` });
          const k = ACAO[n.tipo];
          if (k) {
            const { data: c } = await sb.from("cob_cartoes").select("acoes").eq("id", n.cartao_id).single();
            const acoes = { ...(c?.acoes ?? {}) };
            if (!acoes[k]) { acoes[k] = { em: new Date().toISOString().slice(0, 10), por: email }; await sb.from("cob_cartoes").update({ acoes }).eq("id", n.cartao_id); }
          }
        }
        enviadas.push(n.id);
      } catch (e) {
        const msg = e instanceof Error ? e.message : String(e);
        erros.push({ id: n.id, erro: msg });
        if (!teste) await sb.from("cob_notificacoes").update({ erro: msg, atualizado_em: new Date().toISOString() }).eq("id", n.id);
      }
    }
  } finally {
    await smtp.close().catch(() => {});
  }
  return json({ teste: !!teste, enviadas: enviadas.length, puladas, erros });
});
