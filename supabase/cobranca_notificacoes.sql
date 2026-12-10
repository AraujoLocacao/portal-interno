-- Notificações da Cobrança por e-mail (pedido da gerência em 02/12/2026; textos aprovados em 04/12/2026).
-- Régua (dias de atraso de cada cobrança):
--   amigavel        1º–4º dia   locatário   texto "cobranca_umdia" da Blip, com o link da 2ª via
--   locador_8       8º–14º dia  locador     primeiro aviso ao locador
--   notificacao_15  15º–19º dia locatário   aviso da notificação extrajudicial + carta "Notificação de cobrança" (48 horas)
--   locador_15      15º–19º dia locador     atualização ao locador
--   desocupacao_20  20º–30º dia locatário   carta "Notificação extrajudicial de cobrança para desocupação" (30 dias)
-- Nada sai sozinho: a tarefa diária (automacoes/cobranca) lê o Superlógica, chama cob_sincronizar, que atualiza o quadro e
-- monta a fila; a Cobrança confere em cobranca.html (aba Notificações) e envia pela função cob-enviar (e-mail cobranca@).
-- Fora da fila: situação Acordo ou Jurídico, cobrança paga antes do envio (a notificação é descartada sozinha).
-- Rodar depois de supabase/cobranca.sql.

alter table public.cob_cobrancas add column if not exists label text, add column if not exists link text, add column if not exists itens jsonb;
alter table public.cob_cartoes add column if not exists contatos jsonb not null default '{}',
  add column if not exists emails_manuais jsonb not null default '{}', add column if not exists sincronizado_em timestamptz;
-- E-mails corrigidos pela Cobrança: {"locatario": "a@b.com; c@d.com", "locador": "..."}
grant update (emails_manuais) on public.cob_cartoes to authenticated;

create table if not exists public.cob_notificacoes (
  id uuid primary key default gen_random_uuid(),
  cartao_id uuid not null references public.cob_cartoes (id) on delete cascade,
  tipo text not null,                        -- amigavel, locador_8, notificacao_15, locador_15, desocupacao_20, garantia_acionada
  cobrancas text[] not null,                 -- ids internos que motivaram (a mesma cobrança não gera o mesmo tipo duas vezes)
  dias integer,
  para text[] not null default '{}',
  para_nome text,
  assunto text,
  corpo text,
  pendencia text,                            -- "Sem e-mail…", "Dados incompletos: …" (bloqueia o envio até a Cobrança editar)
  editada boolean not null default false,
  situacao text not null default 'pendente' check (situacao in ('pendente', 'enviada', 'descartada', 'erro')),
  erro text,
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  enviada_em timestamptz,
  enviada_por text,
  descartada_por text
);
create index if not exists cob_notificacoes_cartao_idx on public.cob_notificacoes (cartao_id, tipo);
create index if not exists cob_notificacoes_situacao_idx on public.cob_notificacoes (situacao);

alter table public.cob_notificacoes enable row level security;
drop policy if exists cob_notificacoes_ler on public.cob_notificacoes;
create policy cob_notificacoes_ler on public.cob_notificacoes for select to authenticated using ((select public.pode_cobranca()));
revoke all on public.cob_notificacoes from anon, authenticated;
grant select on public.cob_notificacoes to authenticated;

-- Registro de cada tentativa de envio (inclusive os testes), gravado pela função cob-enviar: para conferir entregas.
create table if not exists public.cob_envios (
  id bigint generated always as identity primary key,
  quando timestamptz not null default now(),
  por text,
  teste boolean not null default false,
  notificacao_id uuid,
  tipo text,
  para text[],
  remetente text,                            -- conta que enviou (cobranca@ ou a do portal, nos testes)
  ok boolean not null,
  erro text
);
alter table public.cob_envios enable row level security;
drop policy if exists cob_envios_ler on public.cob_envios;
create policy cob_envios_ler on public.cob_envios for select to authenticated using ((select public.pode_cobranca()));
revoke all on public.cob_envios from anon, authenticated;
grant select on public.cob_envios to authenticated;

-- Utilidades de texto
create or replace function public.cob_mes_nome(p int) returns text language sql immutable as $$
  select (array['janeiro','fevereiro','março','abril','maio','junho','julho','agosto','setembro','outubro','novembro','dezembro'])[p];
$$;
create or replace function public.cob_data_extenso(p date) returns text language sql immutable as $$
  select extract(day from p)::int || ' de ' || public.cob_mes_nome(extract(month from p)::int) || ' de ' || extract(year from p)::int;
$$;
create or replace function public.cob_hoje() returns date language sql stable as $$
  select (now() at time zone 'America/Sao_Paulo')::date;
$$;
-- "a@b.com; c@d.com" → {a@b.com, c@d.com}, só os que parecem e-mail
create or replace function public.cob_emails(p text) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct lower(trim(e))) filter (where trim(e) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'), '{}')
    from regexp_split_to_table(coalesce(p, ''), '[;,\s]+') e;
$$;
create or replace function public.cob_nome_bonito(p text) returns text language sql immutable as $$
  select regexp_replace(initcap(lower(trim(coalesce(p, '')))), '\m(Da|De|Do|Das|Dos|E)\M', lower('\1'), 'g');
$$;

-- Monta destinatário, assunto e texto de uma notificação, com as cobranças em aberto do cliente.
create or replace function public.cob_render(p_cartao uuid, p_tipo text,
  out para text[], out para_nome text, out assunto text, out corpo text, out pendencia text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  k public.cob_cartoes; ct jsonb; loc jsonb; v_lista text := ''; v_lista_carta text := ''; v_total numeric := 0; v_link text;
  v_mais_antiga date; v_meses text; v_ref text; v_end text; v_nome text; v_primeiro text; v_falta text[] := '{}';
  v_gar text; v_locadores text; v_doc text; v_pj boolean; v_qualif text; c record; v_assin text;
begin
  select * into k from public.cob_cartoes where id = p_cartao;
  loc := k.contatos -> 'locatario';
  -- contrato: o do imóvel do cartão, ativo primeiro
  select x into ct from jsonb_array_elements(coalesce(k.contatos -> 'contratos', '[]')) x
   order by (x ->> 'imovel') = any (k.refs_base) desc, (x ->> 'ativo')::boolean desc nulls last, x ->> 'inicio' desc nulls last limit 1;
  v_nome := public.cob_nome_bonito(coalesce(nullif(loc ->> 'nome', ''), k.cliente));
  v_primeiro := split_part(v_nome, ' ', 1);
  v_ref := coalesce(nullif(ct ->> 'imovel', ''), array_to_string(k.referencias, ', '));
  v_end := nullif(ct ->> 'endereco', '');
  v_gar := nullif(k.garantia, '');
  -- caução e aluguel antecipado não se 'acionam': a frase da garantia fica de fora
  if upper(coalesce(v_gar, '')) in ('CAUÇÃO', 'GARANTIA CAUÇÃO', 'ALUGUEL ANTECIPADO', 'SEM GARANTIA', 'FIADOR') then v_gar := null; end if;
  v_assin := E'\n\nAtenciosamente,\nCobrança – Araujo Locação\nWhatsApp (47) 99900-0671 · cobranca@araujolocacao.com.br';

  for c in select * from public.cob_cobrancas where cartao_id = p_cartao and aberta order by vencimento loop
    v_total := v_total + c.valor;
    v_mais_antiga := coalesce(v_mais_antiga, c.vencimento);
    v_lista := v_lista || format(E'\n• Vencimento %s – %s', to_char(c.vencimento, 'DD/MM/YYYY'), public.cob_brl(c.valor));
    v_lista_carta := v_lista_carta || format(E'\nVencido em: %s\nValor original: %s\n', to_char(c.vencimento, 'DD/MM/YYYY'), public.cob_brl(c.valor));
    v_link := coalesce(nullif(c.link, ''), v_link);
  end loop;
  select string_agg(distinct public.cob_mes_nome(extract(month from vencimento)::int) || ' de ' || extract(year from vencimento)::int, ', ')
    into v_meses from public.cob_cobrancas where cartao_id = p_cartao and aberta;
  v_link := coalesce(v_link, 'https://adm056107.superlogica.net/clients/areadocliente');

  if p_tipo in ('locador_8', 'locador_15', 'garantia_acionada') then
    para := public.cob_emails(coalesce(nullif(k.emails_manuais ->> 'locador', ''),
      (select string_agg(l ->> 'email', ';') from jsonb_array_elements(coalesce(ct -> 'locadores', '[]')) l)));
    v_locadores := (select string_agg(public.cob_nome_bonito(l ->> 'nome'), ' e ') from jsonb_array_elements(coalesce(ct -> 'locadores', '[]')) l);
    para_nome := v_locadores;
    if p_tipo = 'locador_8' then
      assunto := 'Aluguel em atraso – ' || v_ref;
      corpo := format(E'Olá%s, tudo bem?\n\nAqui é da Cobrança da Araujo Locação. Escrevemos para informar que o aluguel do seu imóvel %s%s, locado para %s, está em atraso:\n%s\n\nJá iniciamos a cobrança junto ao locatário. Enquanto o pagamento não entrar, o repasse desse valor fica pendente.%s\n\nVamos manter o(a) senhor(a) informado(a) a cada novidade. Se tiver qualquer dúvida, é só responder este e-mail ou chamar no WhatsApp (47) 99900-0671.',
        coalesce(', ' || nullif(split_part(v_locadores, ' ', 1), ''), ''), v_ref, coalesce(' (' || v_end || ')', ''), v_nome, v_lista,
        case when v_gar is not null and v_gar <> 'SEM GARANTIA' then format(' O contrato tem garantia %s, e estamos acompanhando o prazo para acioná-la, se for preciso.', v_gar) else '' end);
    elsif p_tipo = 'garantia_acionada' then
      -- pedido da gerência (10/12/2026): avisar o locador quando a Cobrança marca a garantia como acionada
      assunto := 'Garantia acionada – ' || v_ref;
      corpo := format(E'Olá%s, tudo bem?\n\nInformamos que, como o aluguel do imóvel %s%s, locado para %s, continua em aberto (%s, desde %s), acionamos %s.\n\nA partir de agora acompanhamos a análise junto à garantia. Se ela pedir algum documento do(a) senhor(a), entraremos em contato. Assim que a garantia responder e informar a previsão de pagamento, avisaremos o(a) senhor(a).\n\nSe tiver qualquer dúvida, é só responder este e-mail ou chamar no WhatsApp (47) 99900-0671.',
        coalesce(', ' || nullif(split_part(v_locadores, ' ', 1), ''), ''), v_ref, coalesce(' (' || v_end || ')', ''), v_nome, public.cob_brl(v_total),
        to_char(v_mais_antiga, 'DD/MM/YYYY'), coalesce('a garantia ' || nullif(k.garantia, ''), 'a garantia do contrato'));
    else
      assunto := 'Atualização sobre o aluguel em atraso – ' || v_ref;
      corpo := format(E'Olá%s, tudo bem?\n\nPassando para atualizar sobre o aluguel em atraso do imóvel %s, locado para %s (%s em aberto, desde %s).\n\nComo o pagamento não foi feito, hoje enviamos ao locatário a notificação extrajudicial de cobrança, com prazo de 48 horas para quitar, e seguimos com a negativação do CPF/CNPJ.%s\n\nSe o pagamento não for regularizado, os próximos passos são a notificação para desocupação e, depois, o encaminhamento à assessoria jurídica. Avisaremos o(a) senhor(a) antes de cada etapa.',
        coalesce(', ' || nullif(split_part(v_locadores, ' ', 1), ''), ''), v_ref, v_nome, public.cob_brl(v_total), to_char(v_mais_antiga, 'DD/MM/YYYY'),
        case when v_gar is not null and v_gar <> 'SEM GARANTIA' then format(' Também estamos tratando o acionamento da garantia %s dentro do prazo.', v_gar) else '' end);
    end if;
    corpo := corpo || v_assin;
    if cardinality(para) = 0 then pendencia := 'Sem e-mail do locador no Superlógica: informe o e-mail para enviar.'; end if;
    return;
  end if;

  -- Locatário
  para := public.cob_emails(coalesce(nullif(k.emails_manuais ->> 'locatario', ''), nullif(loc ->> 'email', ''),
    (select string_agg(nullif(i ->> 'email', ''), ';') from jsonb_array_elements(coalesce(k.contatos -> 'emails_cobranca', '[]')) i)));
  para_nome := v_nome;
  if p_tipo = 'amigavel' then
    assunto := 'Boleto em aberto – ' || v_ref;
    corpo := format(E'Olá, %s, tudo bem?\n\nEstou entrando em contato para informar que há um boleto em aberto, com vencimento no mês de %s.\n\nRessaltamos que o pagamento pode ser realizado via Pix até o 4º dia de inadimplência. A 2ª via atualizada está neste link:\n%s\n\nCaso possa nos retornar para conversarmos a respeito, pedimos a gentileza de responder este e-mail com um "ok".\n\nFicamos à disposição para qualquer dúvida ou esclarecimento.',
      v_primeiro, v_meses, v_link) || v_assin;
  elsif p_tipo = 'notificacao_15' then
    assunto := 'Notificação extrajudicial de cobrança – ' || v_ref;
    corpo := format(E'Prezado(a) %s,\n\nInformamos que o seu boleto de locação permanece em aberto.\n\nEm razão do prazo decorrido, formalizamos a Notificação Extrajudicial (abaixo) e daremos andamento aos procedimentos legais e à negativação de CPF/CNPJ junto aos órgãos de proteção ao crédito.\n\nPara regularizar a situação e interromper esse procedimento ainda hoje, utilize o link a seguir e efetue o pagamento:\n%s\n\nDúvidas ou acordos: entre em contato urgente com a nossa equipe no (47) 99900-0671.\n\n────────────────────────────\n\nARAUJO LOCAÇÕES LTDA - ITAJAÍ, %s.\n\nA(o)\n%s,\nPrezado(a) Locatário(a),\n\nNa qualidade de proprietário(a) do imóvel, conforme vosso contrato de locação, vem se utilizar da presente, através da Administradora Araujo Locações LTDA, para notificá-lo(a) que até a presente data não foi identificado em nossos sistemas o pagamento da(s) fatura(s) abaixo:\n%s\nRessalta-se que, conforme estipulado no contrato de locação de imóvel firmado entre as partes, corroborado com o artigo 23, inciso I da Lei do Inquilinato, é dever do(a) locatário(a) pagar pontualmente o aluguel e os encargos da locação no prazo convencionado, sob pena de ensejar em descumprimento contratual por parte do mesmo.\n\nNeste sentido, requer-se o pagamento dos valores em atraso no prazo máximo de 48 (quarenta e oito) horas, contadas do recebimento desta notificação.\n\nCaso o pagamento já tenha sido efetuado, solicitamos que seja encaminhado o comprovante para a devida baixa junto ao departamento financeiro.\n\nEsclarece-se que caso não ocorra o pagamento voluntário e a quitação de todos os débitos pendentes dentro do prazo estabelecido, bem como, dos demais aluguéis e acessórios da locação vencidos se houver e vincendos, cada qual na data de seu vencimento, será ajuizada a competente ação judicial visando o despejo e o cumprimento da obrigação, havendo incidência de custas e honorários advocatícios na proporção de 20%% (vinte por cento).\n\nSaliento, ainda, estar à disposição para eventuais esclarecimentos e possíveis negociações.',
      v_nome, v_link, public.cob_data_extenso(public.cob_hoje()), upper(v_nome), v_lista_carta) || v_assin;
  else -- desocupacao_20
    v_doc := regexp_replace(coalesce(loc ->> 'documento', ''), '\D', '', 'g');
    v_pj := length(v_doc) > 11;
    if v_doc = '' then v_falta := array_append(v_falta, 'CPF/CNPJ'::text); end if;
    if coalesce(loc ->> 'residencia', '') = '' and v_end is null then v_falta := array_append(v_falta, 'endereço'::text); end if;
    if v_end is null then v_falta := array_append(v_falta, 'endereço do imóvel'::text); end if;
    if coalesce(ct ->> 'inicio', '') = '' then v_falta := array_append(v_falta, 'data do contrato'::text); end if;
    if not v_pj then
      if coalesce(loc ->> 'nacionalidade', '') = '' then v_falta := array_append(v_falta, 'nacionalidade'::text); end if;
      if coalesce(loc ->> 'estado_civil', '') = '' then v_falta := array_append(v_falta, 'estado civil'::text); end if;
      if coalesce(loc ->> 'profissao', '') = '' then v_falta := array_append(v_falta, 'profissão'::text); end if;
      if coalesce(loc ->> 'rg', '') = '' then v_falta := array_append(v_falta, 'RG'::text); end if;
      v_qualif := format('%s, de nacionalidade %s, %s, %s, portador(a) da cédula de identidade RG %s%s, inscrito(a) no CPF sob o nº %s, residente e domiciliado(a), nesta data, à %s',
        upper(v_nome), lower(coalesce(nullif(loc ->> 'nacionalidade', ''), '[NACIONALIDADE]')), lower(coalesce(nullif(loc ->> 'estado_civil', ''), '[ESTADO CIVIL]')),
        lower(coalesce(nullif(loc ->> 'profissao', ''), '[PROFISSÃO]')), coalesce(nullif(loc ->> 'rg', ''), '[RG]'), coalesce('/' || nullif(loc ->> 'orgao_rg', ''), ''),
        coalesce(nullif(loc ->> 'documento', ''), '[CPF]'), coalesce(nullif(loc ->> 'residencia', ''), v_end, '[ENDEREÇO]'));
    else
      v_qualif := format('%s, pessoa jurídica de direito privado, inscrita no CNPJ sob o nº %s, com sede à %s',
        upper(v_nome), loc ->> 'documento', coalesce(nullif(loc ->> 'residencia', ''), v_end, '[ENDEREÇO]'));
    end if;
    assunto := 'Notificação extrajudicial de cobrança para desocupação – ' || v_ref;
    corpo := format(E'NOTIFICAÇÃO EXTRAJUDICIAL DE COBRANÇA PARA DESOCUPAÇÃO DE IMÓVEL\n\nADMINISTRADORA: ARAUJO LOCAÇÕES LTDA – CNPJ nº 42.412.540/0001-22\n\nA(o) %s.\n\nNa qualidade de proprietário(a) do imóvel, conforme referência %s, sendo 01 (um) %s situado na %s, vem se utilizar da presente através da Administradora Araujo Locação LTDA, para notificá-lo(a) que até a presente data não identificamos em nosso sistema o pagamento da(s) fatura(s) dos boletos de aluguéis com vencimento em %s:\n%s\nPortanto, conforme estipulado no Contrato de Locação firmado entre as partes no dia %s, corroborado com o Artigo 23, Inciso I da Lei do Inquilinato, é dever do(a) LOCATÁRIO(A) pagar pontualmente o aluguel e os encargos da locação no prazo convencionado sob pena de ensejar em descumprimento contratual por parte do mesmo. Desta forma, como não ocorreu o pagamento voluntário e a quitação do aluguel e acessórios da locação no prazo estabelecido, ou seja, na data do seu vencimento, solicitamos a desocupação voluntária do imóvel no prazo máximo de 30 (trinta) dias contados da presente data.\n\nEsclarece-se que caso não ocorra o pagamento voluntário e a quitação de todos os débitos pendentes dentro do prazo estabelecido, bem como, dos demais aluguéis e acessórios da locação vencidos se houver e vincendos, cada qual na data de seu vencimento, será ajuizada a competente ação judicial visando o despejo e o cumprimento da obrigação, havendo incidência de custas e honorários advocatícios na proporção de 20%% (vinte por cento).\n\nSaliento, ainda, estar à disposição para eventuais esclarecimentos e possíveis negociações.\n\nPara pagar, use a 2ª via atualizada: %s\n\nItajaí/SC, %s.',
      v_qualif, v_ref, case when coalesce(ct ->> 'tipo', '') ~ '^[A-Za-zÀ-ú ]{3,}$' then lower(ct ->> 'tipo') else 'imóvel' end, coalesce(v_end, '[ENDEREÇO DO IMÓVEL]'), v_meses, v_lista || E'\n',
      coalesce(public.cob_data_extenso((ct ->> 'inicio')::date), '[DATA DO CONTRATO]'), v_link, public.cob_data_extenso(public.cob_hoje())) || v_assin;
    if cardinality(v_falta) > 0 then pendencia := 'Dados incompletos no cadastro do Superlógica: ' || array_to_string(v_falta, ', ') || '. Complete o texto antes de enviar.'; end if;
  end if;
  if cardinality(para) = 0 then pendencia := concat_ws(' ', 'Sem e-mail do locatário no Superlógica: informe o e-mail para enviar.', pendencia); end if;
end;
$$;
revoke execute on function public.cob_render(uuid, text) from public, anon, authenticated;

-- Monta a fila do dia. Uma notificação por cliente e tipo, com as cobranças que entraram na janela daquele tipo e ainda não
-- tiveram esse tipo de notificação (enviada, descartada ou pendente). Notificação pendente cujas cobranças foram todas pagas
-- é descartada sozinha.
create or replace function public.cob_gerar_notificacoes()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_hoje date := public.cob_hoje(); v_novas int := 0; v_atual int := 0; v_desc int := 0; r record; v_id uuid; v_ids text[]; rd record;
begin
  -- pagas antes do envio
  with x as (
    update public.cob_notificacoes n set situacao = 'descartada', erro = 'Paga ou baixada antes do envio', atualizado_em = now()
     where n.situacao = 'pendente' and not exists (select 1 from public.cob_cobrancas c where c.id_interno = any (n.cobrancas) and c.aberta)
    returning 1) select count(*) into v_desc from x;
  -- passou da hora: o texto não serve mais (ex.: amigável fala em Pix até o 4º dia). Limite = fim da janela + alguns dias.
  update public.cob_notificacoes n set situacao = 'descartada', erro = 'Passou do prazo desta notificação sem envio', atualizado_em = now()
   where n.situacao = 'pendente'
     and (select max(v_hoje - c.vencimento) from public.cob_cobrancas c where c.id_interno = any (n.cobrancas) and c.aberta)
         > case n.tipo when 'amigavel' then 7 when 'locador_8' then 17 when 'notificacao_15' then 22 when 'locador_15' then 22
                       when 'garantia_acionada' then 100000 else 35 end;
  -- acordo ou jurídico: tira da fila
  update public.cob_notificacoes n set situacao = 'descartada', erro = 'Cliente em acordo ou no jurídico', atualizado_em = now()
   from public.cob_cartoes k where k.id = n.cartao_id and n.situacao = 'pendente' and (k.situacao <> 'auto' or k.arquivado);

  for r in
    with janelas(tipo, de, ate) as (values ('amigavel', 1, 4), ('locador_8', 8, 14), ('notificacao_15', 15, 19), ('locador_15', 15, 19), ('desocupacao_20', 20, 30)),
    cand as (
      select c.cartao_id, j.tipo, c.id_interno, v_hoje - c.vencimento dias
        from public.cob_cobrancas c join public.cob_cartoes k on k.id = c.cartao_id
        join janelas j on (v_hoje - c.vencimento) between j.de and j.ate
       where c.aberta and k.situacao = 'auto' and not k.arquivado
         and not exists (select 1 from public.cob_notificacoes n where n.cartao_id = c.cartao_id and n.tipo = j.tipo and c.id_interno = any (n.cobrancas)))
    select cartao_id, tipo, array_agg(id_interno order by id_interno) ids, max(dias) dias from cand group by cartao_id, tipo
  loop
    select id into v_id from public.cob_notificacoes where cartao_id = r.cartao_id and tipo = r.tipo and situacao = 'pendente' limit 1;
    select * into rd from public.cob_render(r.cartao_id, r.tipo);
    if v_id is null then
      insert into public.cob_notificacoes (cartao_id, tipo, cobrancas, dias, para, para_nome, assunto, corpo, pendencia)
      values (r.cartao_id, r.tipo, r.ids, r.dias, rd.para, rd.para_nome, rd.assunto, rd.corpo, rd.pendencia);
      v_novas := v_novas + 1;
    else
      update public.cob_notificacoes n set cobrancas = (select array_agg(distinct x) from unnest(n.cobrancas || r.ids) x), dias = greatest(n.dias, r.dias),
             para = case when n.editada then n.para else rd.para end, para_nome = rd.para_nome,
             assunto = case when n.editada then n.assunto else rd.assunto end, corpo = case when n.editada then n.corpo else rd.corpo end,
             pendencia = case when n.editada then n.pendencia else rd.pendencia end, atualizado_em = now()
       where n.id = v_id;
      v_atual := v_atual + 1;
    end if;
  end loop;
  return jsonb_build_object('novas', v_novas, 'atualizadas', v_atual, 'descartadas_pagas', v_desc,
    'pendentes', (select count(*) from public.cob_notificacoes where situacao = 'pendente'));
end;
$$;
revoke execute on function public.cob_gerar_notificacoes() from public, anon, authenticated;

-- Tipos aceitos na fila (garantia_acionada entrou em 10/12/2026)
alter table public.cob_notificacoes drop constraint if exists cob_notificacoes_tipo_check;
alter table public.cob_notificacoes add constraint cob_notificacoes_tipo_check
  check (tipo in ('amigavel', 'locador_8', 'notificacao_15', 'locador_15', 'desocupacao_20', 'garantia_acionada'));

-- Garantia acionada → e-mail ao locador na fila (a Cobrança confere e envia). Dispara quando a situação da garantia passa
-- para "Acionada, aguardando" ou quando a providência "Acionar a garantia" é marcada no cartão. Uma vez por cobrança:
-- se as cobranças em aberto já tiveram esse aviso, não repete.
create or replace function public.cob_cartoes_aviso_garantia()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_ids text[]; rd record;
begin
  if not ((new.garantia_status = 'acionada' and old.garantia_status is distinct from 'acionada')
          or (coalesce(new.acoes, '{}') ? 'acionar' and not coalesce(old.acoes, '{}') ? 'acionar')) then return new; end if;
  if new.arquivado or new.situacao <> 'auto' then return new; end if;
  -- caução, aluguel antecipado e sem garantia não se acionam
  if upper(coalesce(new.garantia, '')) in ('CAUÇÃO', 'GARANTIA CAUÇÃO', 'ALUGUEL ANTECIPADO', 'SEM GARANTIA', 'FIADOR') then return new; end if;
  select array_agg(id_interno order by id_interno) into v_ids from public.cob_cobrancas where cartao_id = new.id and aberta;
  if v_ids is null then return new; end if;
  if exists (select 1 from public.cob_notificacoes where cartao_id = new.id and tipo = 'garantia_acionada' and cobrancas && v_ids) then return new; end if;
  select * into rd from public.cob_render(new.id, 'garantia_acionada');
  insert into public.cob_notificacoes (cartao_id, tipo, cobrancas, dias, para, para_nome, assunto, corpo, pendencia)
  values (new.id, 'garantia_acionada', v_ids,
          (select public.cob_hoje() - min(vencimento) from public.cob_cobrancas where cartao_id = new.id and aberta),
          rd.para, rd.para_nome, rd.assunto, rd.corpo, rd.pendencia);
  insert into public.cob_historico (cartao_id, tipo, texto, autor)
  values (new.id, 'sistema', 'Garantia acionada: o e-mail de aviso ao locador foi para a fila de Notificações (envio pela Cobrança).', auth.jwt() ->> 'email');
  return new;
end;
$$;
drop trigger if exists cob_cartoes_aviso_garantia on public.cob_cartoes;
create trigger cob_cartoes_aviso_garantia after update of garantia_status, acoes on public.cob_cartoes
  for each row execute function public.cob_cartoes_aviso_garantia();

-- Ações da Cobrança na fila (pela página)
create or replace function public.cob_notif_salvar(p_id uuid, p_para text, p_assunto text, p_corpo text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  update public.cob_notificacoes set para = public.cob_emails(p_para), assunto = left(p_assunto, 300), corpo = left(p_corpo, 30000),
         editada = true, pendencia = case when cardinality(public.cob_emails(p_para)) = 0 then 'Sem e-mail: informe o e-mail para enviar.' end, atualizado_em = now()
   where id = p_id and situacao = 'pendente';
end; $$;
create or replace function public.cob_notif_descartar(p_id uuid, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare v_k uuid; v_t text;
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  update public.cob_notificacoes set situacao = 'descartada', erro = left(coalesce(nullif(p_motivo, ''), 'Descartada pela Cobrança'), 300),
         descartada_por = auth.jwt() ->> 'email', atualizado_em = now()
   where id = p_id and situacao = 'pendente' returning cartao_id, tipo into v_k, v_t;
  if v_k is not null then
    insert into public.cob_historico (cartao_id, tipo, texto, autor)
    values (v_k, 'acao', 'Notificação por e-mail descartada (' || v_t || ')' || coalesce(': ' || nullif(p_motivo, ''), ''), auth.jwt() ->> 'email');
  end if;
end; $$;
create or replace function public.cob_notif_refazer(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare n public.cob_notificacoes; rd record;
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  select * into n from public.cob_notificacoes where id = p_id and situacao = 'pendente';
  if n.id is null then return; end if;
  select * into rd from public.cob_render(n.cartao_id, n.tipo);
  update public.cob_notificacoes set para = rd.para, para_nome = rd.para_nome, assunto = rd.assunto, corpo = rd.corpo, pendencia = rd.pendencia,
         editada = false, atualizado_em = now() where id = p_id;
end; $$;
revoke execute on function public.cob_notif_salvar(uuid, text, text, text), public.cob_notif_descartar(uuid, text), public.cob_notif_refazer(uuid) from public, anon;
grant execute on function public.cob_notif_salvar(uuid, text, text, text), public.cob_notif_descartar(uuid, text), public.cob_notif_refazer(uuid) to authenticated;

-- Sincronização diária com o Superlógica (automacoes/cobranca/sincronizar.ps1). p: {"ate": "AAAA-MM-DD",
-- "cobrancas": [{id_interno, numero, codigo, cliente, email, vencimento, valor, label, observacao, link, itens, acordo,
-- cancelada, liquidada}], "contatos": {"<código do cliente>": {locatario: {...}, contratos: [...]}}}.
-- A lista vem da API, completa (sem o limite de 50 da tela): cobranças do período que sumiram recebem baixa.
create or replace function public.cob_sincronizar(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_itens jsonb; v_abertas int; v_res jsonb; v_ger jsonb; v_prop int; v_cont int;
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  select count(*) into v_abertas from public.cob_cobrancas where aberta;
  -- trava de segurança: lista muito menor que a do quadro = leitura incompleta; não dá baixa em nada
  if jsonb_array_length(p -> 'cobrancas') < v_abertas * 0.6 then
    raise exception 'Leitura do Superlógica veio com % cobranças, e o quadro tem % em aberto: parece incompleta. Nada foi gravado.', jsonb_array_length(p -> 'cobrancas'), v_abertas;
  end if;

  -- extra do proprietário fica fora (e sai do quadro, se tiver entrado pelo PDF)
  update public.cob_cobrancas c set aberta = false, ignorada_em = now(),
         ignorada_motivo = 'Extra do proprietário (EXTRA_PROP no Superlógica): não é dívida do locatário'
   from jsonb_array_elements(p -> 'cobrancas') x
   where c.id_interno = x ->> 'id_interno' and x ->> 'label' = 'EXTRA_PROP' and c.ignorada_em is null;
  get diagnostics v_prop = row_count;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id_interno', x ->> 'id_interno', 'numero', x ->> 'numero', 'codigo', x ->> 'codigo', 'cliente', public.cob_nome_bonito(x ->> 'cliente'),
           'vencimento', x ->> 'vencimento', 'valor', (x ->> 'valor')::numeric,
           'referencia', coalesce(c.referencia,
              -- cobrança nova: a referência que o cartão já usa para o mesmo imóvel (ex.: AP0595/2); senão, o imóvel do contrato
              (select r from public.cob_cartoes kk, unnest(kk.referencias) r, lateral (
                 select ct ->> 'imovel' imo from jsonb_array_elements(coalesce(p -> 'contatos' -> (x ->> 'codigo') -> 'contratos', '[]')) ct
                  order by (ct ->> 'ativo')::boolean desc nulls last, ct ->> 'inicio' desc nulls last limit 1) cc
                where kk.chave = 'cli:' || (x ->> 'codigo') and public.cob_ref_base(r) = upper(cc.imo) limit 1),
              (select ct ->> 'imovel' from jsonb_array_elements(coalesce(p -> 'contatos' -> (x ->> 'codigo') -> 'contratos', '[]')) ct
                order by (ct ->> 'ativo')::boolean desc nulls last, ct ->> 'inicio' desc nulls last limit 1), 'CLIENTE ' || (x ->> 'codigo')),
           'tipo', coalesce(c.tipo, case when (x ->> 'itens') ilike '%rescis%' then 'Cobrança de rescisão' end),
           'parcela', c.parcela, 'observacao', coalesce(nullif(x ->> 'observacao', ''), c.observacao))), '[]')
    into v_itens
    from jsonb_array_elements(p -> 'cobrancas') x
    left join public.cob_cobrancas c on c.id_interno = x ->> 'id_interno'
   where coalesce(x ->> 'label', '') <> 'EXTRA_PROP' and coalesce(x ->> 'acordo', '') = '' and coalesce(x ->> 'cancelada', '') = '' and coalesce(x ->> 'liquidada', '') = '';

  v_res := public.cob_importar('Superlógica (tarefa diária)', date '2026-01-01', (p ->> 'ate')::date, v_itens);

  update public.cob_cobrancas c set label = nullif(x ->> 'label', ''), link = nullif(x ->> 'link', ''), itens = x -> 'itens'
    from jsonb_array_elements(p -> 'cobrancas') x where c.id_interno = x ->> 'id_interno';

  update public.cob_cartoes k set contatos = jsonb_set(x.value, '{emails_cobranca}',
           coalesce((select jsonb_agg(distinct jsonb_build_object('email', y ->> 'email')) from jsonb_array_elements(p -> 'cobrancas') y
                      where y ->> 'codigo' = x.key and coalesce(y ->> 'email', '') <> ''), '[]')),
         sincronizado_em = now()
    from jsonb_each(coalesce(p -> 'contatos', '{}')) x where k.chave = 'cli:' || x.key;
  get diagnostics v_cont = row_count;
  -- cliente sem contrato achado: guarda ao menos o e-mail da cobrança
  update public.cob_cartoes k set contatos = k.contatos || jsonb_build_object('emails_cobranca',
           (select jsonb_agg(distinct jsonb_build_object('email', y ->> 'email')) from jsonb_array_elements(p -> 'cobrancas') y where 'cli:' || (y ->> 'codigo') = k.chave and coalesce(y ->> 'email', '') <> '')),
         sincronizado_em = now()
   where not (p -> 'contatos' ? substr(k.chave, 5)) and k.chave like 'cli:%'
     and exists (select 1 from jsonb_array_elements(p -> 'cobrancas') y where 'cli:' || (y ->> 'codigo') = k.chave and coalesce(y ->> 'email', '') <> '');

  v_ger := public.cob_gerar_notificacoes();
  return v_res || jsonb_build_object('extra_proprietario_tiradas', v_prop, 'contatos_atualizados', v_cont, 'notificacoes', v_ger);
end;
$$;
revoke execute on function public.cob_sincronizar(jsonb) from public, anon, authenticated;
