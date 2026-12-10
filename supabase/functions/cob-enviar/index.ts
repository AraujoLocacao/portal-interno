// Envio das notificações da Cobrança (cobranca.html, aba Notificações; fila em supabase/cobranca_notificacoes.sql).
// Chamada pela página com o login de quem envia (verify_jwt): só quem entra na Cobrança envia. Corpo:
//   { ids: [uuid…] }                      envia as notificações pendentes escolhidas
//   { ids: [uuid…], teste_para: "e-mail" } manda uma cópia de cada uma para esse e-mail, com [TESTE] no assunto, e não marca nada
// E-mail pelo SMTP da Cobrança: segredos COB_SMTP_USER, COB_SMTP_PASS e COB_SMTP_FROM (ex.: "Cobranca Araujo Locacao
// <cobranca@araujolocacao.com.br>"); servidor e porta de COB_SMTP_HOST/COB_SMTP_PORT ou, se faltarem, de SMTP_HOST/SMTP_PORT.
// Sem os segredos da Cobrança nada é enviado de verdade; o TESTE usa o SMTP do portal (visitas@) enquanto isso.
// Cada envio leva cópia oculta para o próprio e-mail da Cobrança (o SMTP não guarda em "Enviados").
import { createClient } from "npm:@supabase/supabase-js@2";
// Envio SMTP direto (10/12/2026): a biblioteca denomailer levava ~18 s por e-mail neste servidor (Exim da Seven), que
// responde cada etapa em milissegundos. Uma conexão por chamada; mensagem MIME com texto e HTML em UTF-8 (base64).
const enc = new TextEncoder(), dec = new TextDecoder();
const b64 = (s: string) => { const b = enc.encode(s); let bin = ""; for (let i = 0; i < b.length; i += 0x8000) bin += String.fromCharCode(...b.subarray(i, i + 0x8000)); return btoa(bin); };
const quebra = (s: string) => s.replace(/.{1,76}/g, "$&\r\n");
const cab = (s: string) => /^[\x20-\x7e]*$/.test(s) ? s : `=?UTF-8?B?${b64(s)}?=`;
const so = (s: string) => (s.match(/<([^>]+)>/)?.[1] ?? s).trim();
class Smtp {
  private c!: Deno.TlsConn | Deno.TcpConn; private buf = new Uint8Array(8192);
  constructor(private host: string, private port: number) {}
  private async ler(): Promise<string> {
    let s = "";
    const limite = setTimeout(() => { try { this.c.close(); } catch { /* */ } }, 30000);
    try {
      for (;;) {
        const n = await this.c.read(this.buf); if (!n) throw new Error("O servidor de e-mail fechou a conexão");
        s += dec.decode(this.buf.subarray(0, n));
        const ls = s.trimEnd().split("\r\n"); if (/^\d{3} /.test(ls[ls.length - 1])) return ls[ls.length - 1];
      }
    } finally { clearTimeout(limite); }
  }
  private async cmd(linha: string, espera: RegExp) {
    await this.c.write(enc.encode(linha + "\r\n"));
    const r = await this.ler(); if (!espera.test(r)) throw new Error(`Servidor de e-mail recusou (${linha.split(" ")[0]}): ${r}`); return r;
  }
  async abrir(user: string, pass: string) {
    // O servidor às vezes recusa a conexão ("Connection refused") por alguns instantes: tenta 4 vezes, alternando 465 e 587.
    let ultimo: unknown;
    for (let t = 0; t < 4; t++) {
      try {
        // limite de 10 s por tentativa: às vezes o servidor não responde e a conexão ficaria presa
        await Promise.race([this.conectar(t % 2 === 0 ? this.port : (this.port === 465 ? 587 : 465), user, pass),
          new Promise((_, rej) => setTimeout(() => rej(new Error("O servidor de e-mail não respondeu em 10 s")), 10000))]);
        return;
      }
      catch (e) { ultimo = e; try { this.c?.close(); } catch { /* */ } await new Promise((r) => setTimeout(r, 2500)); }
    }
    throw ultimo;
  }
  private async conectar(porta: number, user: string, pass: string) {
    if (porta === 465) this.c = await Deno.connectTls({ hostname: this.host, port: porta });
    else {
      this.c = await Deno.connect({ hostname: this.host, port: porta });
      const g = await this.ler(); if (!/^220/.test(g)) throw new Error("Servidor de e-mail: " + g);
      await this.cmd("EHLO portal-interno.araujolocacao.com.br", /^250/);
      await this.cmd("STARTTLS", /^220/);
      this.c = await Deno.startTls(this.c as Deno.TcpConn, { hostname: this.host });
      await this.cmd("EHLO portal-interno.araujolocacao.com.br", /^250/);
      await this.cmd("AUTH PLAIN " + b64("\0" + user + "\0" + pass), /^235/);
      return;
    }
    const g = await this.ler(); if (!/^220/.test(g)) throw new Error("Servidor de e-mail: " + g);
    await this.cmd("EHLO portal-interno.araujolocacao.com.br", /^250/);
    await this.cmd("AUTH PLAIN " + b64("\0" + user + "\0" + pass), /^235/);
  }
  async enviar(m: { from: string; to: string[]; bcc?: string[]; replyTo?: string; subject: string; text: string; html: string }) {
    await this.cmd(`MAIL FROM:<${so(m.from)}>`, /^250/);
    for (const r of [...m.to, ...(m.bcc ?? [])]) await this.cmd(`RCPT TO:<${r}>`, /^25[01]/);
    await this.cmd("DATA", /^354/);
    const fr = "b" + crypto.randomUUID().replace(/-/g, "");
    const nome = m.from.match(/^(.*?)\s*</)?.[1]?.replace(/"/g, "") ?? "";
    const corpo = [
      `From: ${nome ? `${cab(nome)} <${so(m.from)}>` : so(m.from)}`, `To: ${m.to.join(", ")}`, ...(m.replyTo ? [`Reply-To: ${m.replyTo}`] : []),
      `Subject: ${cab(m.subject)}`, `Date: ${new Date().toUTCString().replace("GMT", "+0000")}`,
      `Message-ID: <${crypto.randomUUID()}@araujolocacao.com.br>`, "MIME-Version: 1.0", `Content-Type: multipart/alternative; boundary="${fr}"`, "",
      `--${fr}`, "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "", quebra(b64(m.text)),
      `--${fr}`, "Content-Type: text/html; charset=UTF-8", "Content-Transfer-Encoding: base64", "", quebra(b64(m.html)),
      `--${fr}--`, "",
    ].join("\r\n");
    await this.c.write(enc.encode(corpo + "\r\n.\r\n"));
    const r = await this.ler(); if (!/^250/.test(r)) throw new Error("Servidor de e-mail recusou a mensagem: " + r);
  }
  async fechar() { try { await this.c.write(enc.encode("QUIT\r\n")); await this.ler(); } catch { /* */ } try { this.c.close(); } catch { /* */ } }
}

const PORTAL = Deno.env.get("PORTAL_URL") ?? "https://portal-interno-rust.vercel.app";
// CORS: devolve os cabeçalhos que o navegador pedir (versões novas do supabase-js mandam cabeçalhos a mais).
let cors: Record<string, string> = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Max-Age": "86400" };
const json = (corpo: unknown, status = 200) => new Response(JSON.stringify(corpo), { status, headers: { ...cors, "Content-Type": "application/json" } });
// No máximo 12 e-mails por chamada: cada envio leva alguns segundos e a função tem tempo limitado. A página manda em lotes.
const MAX_POR_CHAMADA = 12;
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
const NOMES: Record<string, string> = { amigavel: "cobrança amigável", locador_8: "aviso ao locador (8º dia)", notificacao_15: "notificação extrajudicial (15º dia)", locador_15: "atualização ao locador (15º dia)", desocupacao_20: "notificação para desocupação (20º dia)", garantia_acionada: "aviso ao locador de garantia acionada" };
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
  await sb.from("cob_envios").insert({ por: email, teste: !!teste, tipo: "chamada", ok: true, erro: `Pedido recebido: ${ids.length} escolhida(s), ${fila?.length ?? 0} pendente(s)` });
  if (!fila?.length) return json({ erro: "As notificações escolhidas não estão mais pendentes. Recarregue a página (F5)." }, 400);

  const cobUser = Deno.env.get("COB_SMTP_USER"), cobPass = Deno.env.get("COB_SMTP_PASS");
  const temCobranca = !!(cobUser && cobPass);
  if (!temCobranca && !teste) return json({ erro: "O e-mail da Cobrança ainda não foi configurado (senha do cobranca@ no Supabase). Por enquanto só dá para enviar teste." }, 400);
  const host = Deno.env.get("COB_SMTP_HOST") ?? Deno.env.get("SMTP_HOST");
  const port = Number(Deno.env.get("COB_SMTP_PORT") ?? Deno.env.get("SMTP_PORT") ?? 465);
  const user = temCobranca ? cobUser! : Deno.env.get("SMTP_USER");
  const pass = temCobranca ? cobPass! : Deno.env.get("SMTP_PASS");
  const from = temCobranca ? (Deno.env.get("COB_SMTP_FROM") ?? cobUser!) : (Deno.env.get("SMTP_FROM") ?? user);
  if (!host || !user || !pass || !from) return json({ erro: "Servidor de e-mail não configurado." }, 500);

  const smtp = new Smtp(host, port);
  const enviadas: string[] = [], puladas: { id: string; motivo: string }[] = [], erros: { id: string; erro: string }[] = [];
  try {
    try { await smtp.abrir(user, pass); } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      let ip = "?"; try { ip = (await (await fetch("https://api.ipify.org")).text()).trim(); } catch { /* */ }
      await sb.from("cob_envios").insert({ por: email, teste: !!teste, remetente: from, ok: false, erro: (`Conexão com ${host}:${port} saindo de ${ip}: ` + msg).slice(0, 1000) });
      return json({ erro: "Não consegui entrar no e-mail da Cobrança: " + msg }, 502);
    }
    for (const n of fila ?? []) {
      if (!teste && n.pendencia && !n.editada) { puladas.push({ id: n.id, motivo: n.pendencia }); continue; }
      const para: string[] = teste ? [teste] : (n.para ?? []);
      if (!para.length) { puladas.push({ id: n.id, motivo: "Sem e-mail" }); continue; }
      const assunto = (teste ? `[TESTE para ${(n.para ?? []).join(", ") || "sem e-mail"}] ` : "") + (n.assunto ?? "Araujo Locação");
      try {
        await smtp.enviar({ from, to: para, ...(teste ? {} : { bcc: [user] }), replyTo: "cobranca@araujolocacao.com.br", subject: assunto, text: n.corpo ?? "", html: html(n.corpo ?? "") });
        await sb.from("cob_envios").insert({ por: email, teste: !!teste, notificacao_id: n.id, tipo: n.tipo, para, remetente: from, ok: true });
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
        await sb.from("cob_envios").insert({ por: email, teste: !!teste, notificacao_id: n.id, tipo: n.tipo, para, remetente: from, ok: false, erro: msg.slice(0, 1000) });
        if (!teste) await sb.from("cob_notificacoes").update({ erro: msg, atualizado_em: new Date().toISOString() }).eq("id", n.id);
        // depois de um erro no meio do envio, a conversa com o servidor pode ter ficado pela metade: recomeça
        await smtp.fechar(); try { await smtp.abrir(user, pass); } catch { break; }
      }
    }
  } finally {
    await smtp.fechar();
  }
  return json({ teste: !!teste, enviadas: enviadas.length, puladas, erros });
});
