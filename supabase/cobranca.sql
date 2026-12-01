-- Quadro da Cobrança (página cobranca.html), pedido da gerência em 10/11/2026 e retomado em 01/12/2026.
-- A Cobrança envia o PDF "Cobranças com Vencimento em <mês>" do Superlógica (status Pendentes). A página lê o PDF no
-- navegador e manda as cobranças para cob_importar, que cria um cartão por CLIENTE (código do cliente no Superlógica; pedido
-- da gerência em 01/12/2026: quem deve mais de um mês, ou tem mais de um contrato, fica num cartão só, com todas as
-- referências), guarda cada cobrança pelo id interno e dá baixa nas cobranças do mesmo período que saíram da lista.
-- A etapa do cartão sai dos dias de atraso, pela arte "Processo de cobrança" (não pelo POP):
--   Amigável 1º–4º dia · Administrativa 5º–14º · 15º dia notificação extrajudicial e negativação (todos) ·
--   Garantia 15º–31º · Jurídica extrajudicial a partir do 20º · Judicial (sem pagamento, garantia, acordo ou saída).
-- Mecob: todo dia 25, casos com mais de 30 dias de atraso e saldo não coberto pela garantia. A página monta a lista e a
-- Cobrança confirma; o envio é feito por ela no portal da Mecob (cob_mecob guarda o que foi confirmado).
-- Acesso: gestores, acesso geral e quem tem o departamento Cobrança (pode_departamento('cobranca')).
-- Rodar uma vez em: Supabase > portal-interno > SQL Editor. Depende de departamentos.sql, acesso_geral.sql, quadro.sql,
-- locacao.sql e saidas.sql.

create or replace function public.pode_cobranca()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.pode_departamento('cobranca');
$$;

grant execute on function public.pode_cobranca() to anon, authenticated;

-- Um cartão por cliente em cobrança. chave = 'cli:<código do cliente>' (sem código: 'ref:<referência>').
create table if not exists public.cob_cartoes (
  id uuid primary key default gen_random_uuid(),
  chave text not null unique check (char_length(chave) between 1 and 100),
  referencias text[] not null default '{}',  -- contratos do Superlógica (ex.: AP0593/1, AP0923_ARIMOB/1)
  refs_base text[] not null default '{}',    -- só os imóveis (AP0593), para achar o contrato e o cartão de saída
  cliente text not null default '',
  cliente_codigo text,
  situacao text not null default 'auto' check (situacao in ('auto', 'acordo', 'juridico')),
  garantia text,                             -- nome da garantia (lista "garantias"); vazio = a confirmar
  garantia_origem text,                      -- 'contrato' (quadro/locação), 'saidas' (etiqueta) ou 'manual'
  garantia_status text check (garantia_status in ('sem_garantia', 'a_acionar', 'acionada', 'aprovada', 'paga', 'paga_parcial', 'negada')),
  garantia_valor numeric(12,2),              -- valor aprovado/pago pela garantia
  promessa_em date,                          -- nova data combinada com o locatário
  acoes jsonb not null default '{}',         -- providências feitas: {"notificacao": {"em": "...", "por": "..."}}
  mecob_em date,                             -- enviado à Mecob (confirmado na lista do dia 25)
  arquivado boolean not null default false,
  arquivado_em timestamptz,
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  atualizado_por text default (auth.jwt() ->> 'email')
);

create index if not exists cob_cartoes_refs_base_idx on public.cob_cartoes using gin (refs_base);
create index if not exists cob_cartoes_arquivado_idx on public.cob_cartoes (arquivado);

create table if not exists public.cob_importacoes (
  id uuid primary key default gen_random_uuid(),
  criado_em timestamptz not null default now(),
  criado_por text default (auth.jwt() ->> 'email'),
  arquivo text,
  periodo_ini date,
  periodo_fim date,
  qtd integer not null default 0,
  total numeric(14,2) not null default 0,
  novas integer not null default 0,
  baixadas integer not null default 0,
  cartoes_novos integer not null default 0
);

-- Cada cobrança do sistema, pelo id interno do Superlógica.
create table if not exists public.cob_cobrancas (
  id_interno text primary key,
  cartao_id uuid not null references public.cob_cartoes (id) on delete cascade,
  referencia text not null,                  -- contrato da cobrança
  numero text,
  vencimento date not null,
  valor numeric(12,2) not null,
  tipo text,                                 -- "Cobrança de rescisão", "Split agendado"...
  parcela text,                              -- "Parcela 1 de 9"
  observacao text,
  aberta boolean not null default true,
  importacao_id uuid references public.cob_importacoes (id) on delete set null,
  vista_em timestamptz not null default now(),
  baixada_em timestamptz
);

create index if not exists cob_cobrancas_cartao_idx on public.cob_cobrancas (cartao_id);
create index if not exists cob_cobrancas_venc_idx on public.cob_cobrancas (vencimento) where aberta;

create table if not exists public.cob_historico (
  id bigint generated always as identity primary key,
  cartao_id uuid not null references public.cob_cartoes (id) on delete cascade,
  tipo text not null default 'comentario' check (tipo in ('comentario', 'acao', 'sistema')),
  texto text not null check (char_length(texto) between 1 and 10000),
  autor text default (auth.jwt() ->> 'email'),
  criado_em timestamptz not null default now()
);

create index if not exists cob_historico_cartao_idx on public.cob_historico (cartao_id, criado_em desc);

-- Cobrança tirada do quadro (01/12/2026: as marcadas no Superlógica como extra do PROPRIETÁRIO, EXTRA_PROP, não são dívida
-- do locatário). Fica fechada e a importação não a reabre.
alter table public.cob_cobrancas add column if not exists ignorada_em timestamptz, add column if not exists ignorada_motivo text;

-- Histórico importado do Trello "COBRANÇA 2026" (01/12/2026): id da ação no Trello, para sincronizar de novo sem duplicar.
alter table public.cob_historico add column if not exists trello_id text unique;
alter table public.cob_cartoes add column if not exists trello_urls text[] not null default '{}';

-- Lista da Mecob confirmada em cada mês.
create table if not exists public.cob_mecob (
  mes date primary key,                      -- primeiro dia do mês
  confirmado_em timestamptz not null default now(),
  confirmado_por text default (auth.jwt() ->> 'email'),
  itens jsonb not null default '[]',         -- [{"cartao_id","referencia","cliente","dias","saldo"}]
  total numeric(14,2) not null default 0
);

alter table public.cob_cartoes enable row level security;
alter table public.cob_importacoes enable row level security;
alter table public.cob_cobrancas enable row level security;
alter table public.cob_historico enable row level security;
alter table public.cob_mecob enable row level security;

drop policy if exists cob_cartoes_ler on public.cob_cartoes;
create policy cob_cartoes_ler on public.cob_cartoes for select to authenticated using ((select public.pode_cobranca()));
drop policy if exists cob_cartoes_alterar on public.cob_cartoes;
create policy cob_cartoes_alterar on public.cob_cartoes for update to authenticated
  using ((select public.pode_cobranca())) with check ((select public.pode_cobranca()));

drop policy if exists cob_importacoes_ler on public.cob_importacoes;
create policy cob_importacoes_ler on public.cob_importacoes for select to authenticated using ((select public.pode_cobranca()));

drop policy if exists cob_cobrancas_ler on public.cob_cobrancas;
create policy cob_cobrancas_ler on public.cob_cobrancas for select to authenticated using ((select public.pode_cobranca()));

drop policy if exists cob_historico_ler on public.cob_historico;
create policy cob_historico_ler on public.cob_historico for select to authenticated using ((select public.pode_cobranca()));
drop policy if exists cob_historico_gravar on public.cob_historico;
create policy cob_historico_gravar on public.cob_historico for insert to authenticated
  with check ((select public.pode_cobranca()) and tipo in ('comentario', 'acao') and autor = (auth.jwt() ->> 'email'));
drop policy if exists cob_historico_apagar on public.cob_historico;
create policy cob_historico_apagar on public.cob_historico for delete to authenticated
  using ((select public.pode_cobranca()) and tipo = 'comentario' and autor = (auth.jwt() ->> 'email'));

drop policy if exists cob_mecob_ler on public.cob_mecob;
create policy cob_mecob_ler on public.cob_mecob for select to authenticated using ((select public.pode_cobranca()));

-- A página só altera o que a Cobrança decide; cliente e contratos vêm do arquivo do sistema. O Supabase dá todos os direitos
-- nas tabelas novas a anon e authenticated: tira tudo e concede só o necessário.
revoke all on public.cob_cartoes, public.cob_importacoes, public.cob_cobrancas, public.cob_historico, public.cob_mecob from anon, authenticated;
grant select on public.cob_cartoes to authenticated;
grant update (situacao, garantia, garantia_origem, garantia_status, garantia_valor, promessa_em, acoes, arquivado) on public.cob_cartoes to authenticated;
grant select on public.cob_importacoes, public.cob_cobrancas, public.cob_mecob to authenticated;
grant select, insert, delete on public.cob_historico to authenticated;
revoke all on public.cob_cartoes, public.cob_importacoes, public.cob_cobrancas, public.cob_historico, public.cob_mecob from anon;

-- Quem altera e quando: o cartão guarda a última alteração.
create or replace function public.cob_cartoes_tocar()
returns trigger
language plpgsql
as $$
begin
  new.atualizado_em := now();
  new.atualizado_por := coalesce(auth.jwt() ->> 'email', new.atualizado_por);
  if new.arquivado and not old.arquivado then new.arquivado_em := now(); end if;
  if not new.arquivado then new.arquivado_em := null; end if;
  return new;
end;
$$;

drop trigger if exists cob_cartoes_tocar on public.cob_cartoes;
create trigger cob_cartoes_tocar before update on public.cob_cartoes for each row execute function public.cob_cartoes_tocar();

-- Imóvel da referência do Superlógica: AP0923_ARIMOB/1 → AP0923; L3814/2/1 → L3814; CA0312-/1 → CA0312.
create or replace function public.cob_ref_base(p_ref text)
returns text
language sql
immutable
as $$
  select upper(coalesce(substring(p_ref from '^\s*([A-Za-z]{0,3}\d{3,5})'), split_part(p_ref, '/', 1)));
$$;

-- Sem acento e em maiúsculas, para comparar nomes.
create or replace function public.cob_sem_acento(p text)
returns text
language sql
immutable
as $$
  select upper(translate(coalesce(p, ''), 'ÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇáàâãäéèêëíìîïóòôõöúùûüç', 'AAAAAEEEEIIIIOOOOOUUUUCaaaaaeeeeiiiiooooouuuuc'));
$$;

-- Valor em reais no texto do histórico ("R$ 3.560,49"), sem depender do idioma do banco.
create or replace function public.cob_brl(p numeric)
returns text
language sql
immutable
as $$
  select 'R$ ' || translate(to_char(coalesce(p, 0), 'FM999,999,990.00'), ',.', '.,');
$$;

-- Garantia do contrato: primeiro a do Quadro de contratos (locação), depois a etiqueta de garantia do cartão de saída do
-- mesmo imóvel, só quando o cartão de saída cita o primeiro nome do cliente (senão pode ser de um inquilino anterior).
drop function if exists public.cob_garantia_do_contrato(text);
create or replace function public.cob_garantia_do_contrato(p_ref_base text, p_cliente text, out garantia text, out origem text)
language sql
stable
security definer
set search_path = public
as $$
  select g, o from (
    select upper(l.garantia) g, 'contrato' o, 1 ord, q.criado_em dt
      from public.quadro_cartoes q join public.locacoes l on l.id = q.locacao_id
     where upper(q.referencia) = p_ref_base and not q.modelo and coalesce(l.garantia, '') <> ''
    union all
    select upper(e.nome), 'saidas', 2, s.criado_em
      from public.saidas_cartoes s join public.saidas_etiquetas e on e.id = any (s.etiquetas) and e.grupo = 'Garantia'
     where public.cob_ref_base(s.referencia) = p_ref_base
       and length(split_part(trim(coalesce(p_cliente, '')), ' ', 1)) >= 3
       and position(public.cob_sem_acento(split_part(trim(p_cliente), ' ', 1)) in public.cob_sem_acento(coalesce(s.locatario, '') || ' ' || s.titulo)) > 0
  ) x order by ord, dt desc limit 1;
$$;

revoke execute on function public.cob_garantia_do_contrato(text, text) from public, anon, authenticated;

-- Importação do PDF. p_itens: [{"id_interno","numero","referencia","codigo","cliente","vencimento":"2026-11-05",
-- "valor","tipo","parcela","observacao"}]. Com o período (p_ini/p_fim) do título do PDF, as cobranças abertas desse
-- período que não vieram na lista recebem baixa (pagas ou baixadas no sistema). Sem período, nada recebe baixa.
create or replace function public.cob_importar(p_arquivo text, p_ini date, p_fim date, p_itens jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_imp uuid; v_it jsonb; v_cartao uuid; v_novo boolean; v_existe record; v_g record; v_chave text; v_ref text; v_base text;
  v_criados uuid[] := '{}';
  v_novas int := 0; v_baixadas int := 0; v_cart_novos int := 0; v_reabertas int := 0; v_total numeric := 0;
  v_email text := auth.jwt() ->> 'email'; r record;
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'Lista inválida'; end if;

  insert into public.cob_importacoes (arquivo, periodo_ini, periodo_fim, qtd)
  values (left(p_arquivo, 300), p_ini, p_fim, jsonb_array_length(p_itens)) returning id into v_imp;

  for v_it in select * from jsonb_array_elements(p_itens) loop
    if coalesce(v_it ->> 'id_interno', '') = '' or coalesce(v_it ->> 'referencia', '') = '' then continue; end if;
    v_total := v_total + coalesce((v_it ->> 'valor')::numeric, 0);

    -- Cobrança tirada do quadro (ex.: extra do proprietário): continua fora, mesmo vindo de novo no arquivo.
    if exists (select 1 from public.cob_cobrancas where id_interno = v_it ->> 'id_interno' and ignorada_em is not null) then
      update public.cob_cobrancas set vista_em = now() where id_interno = v_it ->> 'id_interno';
      continue;
    end if;
    v_ref := v_it ->> 'referencia'; v_base := public.cob_ref_base(v_ref);
    v_chave := case when coalesce(v_it ->> 'codigo', '') <> '' then 'cli:' || (v_it ->> 'codigo') else 'ref:' || v_ref end;
    select id into v_cartao from public.cob_cartoes where chave = v_chave;
    v_novo := v_cartao is null;
    if v_novo then
      select * into v_g from public.cob_garantia_do_contrato(v_base, v_it ->> 'cliente');
      insert into public.cob_cartoes (chave, referencias, refs_base, cliente, cliente_codigo, garantia, garantia_origem, atualizado_por)
      values (v_chave, array[v_ref], array[v_base], coalesce(v_it ->> 'cliente', ''), nullif(v_it ->> 'codigo', ''), v_g.garantia, v_g.origem, v_email)
      returning id into v_cartao;
      v_cart_novos := v_cart_novos + 1; v_criados := v_criados || v_cartao;
      insert into public.cob_historico (cartao_id, tipo, texto, autor)
      values (v_cartao, 'sistema', 'Cartão criado pela importação do arquivo do sistema' ||
              coalesce(' (' || nullif(p_arquivo, '') || ')', '') ||
              case when v_g.garantia is not null then '. Garantia encontrada: ' || v_g.garantia ||
                   case v_g.origem when 'contrato' then ' (quadro de contratos)' else ' (etiqueta do cartão de saída)' end else '' end || '.', v_email);
    else
      update public.cob_cartoes set arquivado = false,
             cliente = coalesce(nullif(v_it ->> 'cliente', ''), cliente),
             referencias = case when v_ref = any (referencias) then referencias else referencias || v_ref end,
             refs_base = case when v_base = any (refs_base) then refs_base else refs_base || v_base end
       where id = v_cartao and (arquivado or cliente = '' or not v_ref = any (referencias));
      if found and not (v_cartao = any (v_criados)) and exists (select 1 from public.cob_cartoes where id = v_cartao and v_ref = any (referencias))
         and not exists (select 1 from public.cob_cobrancas where cartao_id = v_cartao and referencia = v_ref) then
        insert into public.cob_historico (cartao_id, tipo, texto, autor)
        values (v_cartao, 'sistema', format('Outro contrato do mesmo cliente entrou no cartão: %s.', v_ref), v_email);
      end if;
    end if;

    select aberta into v_existe from public.cob_cobrancas where id_interno = v_it ->> 'id_interno';
    if not found then
      v_novas := v_novas + 1;
      if not (v_cartao = any (v_criados)) then
        insert into public.cob_historico (cartao_id, tipo, texto, autor)
        values (v_cartao, 'sistema', format('Nova cobrança em aberto: vencimento %s, %s.', to_char((v_it ->> 'vencimento')::date, 'DD/MM/YYYY'),
                public.cob_brl((v_it ->> 'valor')::numeric)), v_email);
      end if;
    elsif not v_existe.aberta then
      v_reabertas := v_reabertas + 1;
      insert into public.cob_historico (cartao_id, tipo, texto, autor)
      values (v_cartao, 'sistema', format('A cobrança de %s voltou a aparecer em aberto no sistema.', to_char((v_it ->> 'vencimento')::date, 'DD/MM/YYYY')), v_email);
    end if;

    insert into public.cob_cobrancas (id_interno, cartao_id, referencia, numero, vencimento, valor, tipo, parcela, observacao, aberta, importacao_id, vista_em, baixada_em)
    values (v_it ->> 'id_interno', v_cartao, v_ref, v_it ->> 'numero', (v_it ->> 'vencimento')::date, (v_it ->> 'valor')::numeric,
            nullif(v_it ->> 'tipo', ''), nullif(v_it ->> 'parcela', ''), nullif(v_it ->> 'observacao', ''), true, v_imp, now(), null)
    on conflict (id_interno) do update set cartao_id = excluded.cartao_id, referencia = excluded.referencia, numero = excluded.numero, vencimento = excluded.vencimento,
      valor = excluded.valor, tipo = excluded.tipo, parcela = excluded.parcela, observacao = excluded.observacao,
      aberta = true, vista_em = now(), baixada_em = null;
  end loop;

  if p_ini is not null and p_fim is not null then
    for r in
      update public.cob_cobrancas c set aberta = false, baixada_em = now()
       where c.aberta and c.vencimento between p_ini and p_fim
         and not exists (select 1 from jsonb_array_elements(p_itens) i where i ->> 'id_interno' = c.id_interno)
      returning c.cartao_id, c.vencimento, c.valor
    loop
      v_baixadas := v_baixadas + 1;
      insert into public.cob_historico (cartao_id, tipo, texto, autor)
      values (r.cartao_id, 'sistema', format('A cobrança de %s (%s) saiu da lista do sistema: paga ou baixada.', to_char(r.vencimento, 'DD/MM/YYYY'),
              public.cob_brl(r.valor)), v_email);
    end loop;
  end if;

  update public.cob_importacoes set total = v_total, novas = v_novas, baixadas = v_baixadas, cartoes_novos = v_cart_novos where id = v_imp;
  return jsonb_build_object('importacao', v_imp, 'qtd', jsonb_array_length(p_itens), 'total', v_total, 'novas', v_novas,
                            'reabertas', v_reabertas, 'baixadas', v_baixadas, 'cartoes_novos', v_cart_novos);
end;
$$;

revoke execute on function public.cob_importar(text, date, date, jsonb) from public, anon;
grant execute on function public.cob_importar(text, date, date, jsonb) to authenticated;

-- Confirmação da lista da Mecob do mês (feita pela Cobrança a partir do dia 25). Marca os cartões e registra no histórico.
create or replace function public.cob_mecob_confirmar(p_mes date, p_itens jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare v_it jsonb; v_mes date := date_trunc('month', p_mes)::date; v_email text := auth.jwt() ->> 'email';
begin
  if not public.pode_cobranca() then raise exception 'Sem acesso à Cobrança'; end if;
  if exists (select 1 from public.cob_mecob where mes = v_mes) then raise exception 'A lista deste mês já foi confirmada'; end if;
  insert into public.cob_mecob (mes, itens, total, confirmado_por)
  values (v_mes, p_itens, coalesce((select sum((i ->> 'saldo')::numeric) from jsonb_array_elements(p_itens) i), 0), v_email);
  for v_it in select * from jsonb_array_elements(p_itens) loop
    update public.cob_cartoes set mecob_em = current_date where id = (v_it ->> 'cartao_id')::uuid;
    insert into public.cob_historico (cartao_id, tipo, texto, autor)
    values ((v_it ->> 'cartao_id')::uuid, 'sistema', format('Incluído na lista da Mecob de %s (saldo %s).', to_char(v_mes, 'MM/YYYY'),
            public.cob_brl((v_it ->> 'saldo')::numeric)), v_email);
  end loop;
end;
$$;

revoke execute on function public.cob_mecob_confirmar(date, jsonb) from public, anon;
grant execute on function public.cob_mecob_confirmar(date, jsonb) to authenticated;

-- Ligações do cartão: cartões do quadro Saídas e distratos e contratos do Quadro de contratos com o mesmo imóvel.
-- A Cobrança não lê o Quadro de contratos direto; esta função mostra só o resumo.
create or replace function public.cob_ligacoes(p_cartao uuid)
returns table (origem text, id uuid, titulo text, coluna text, arquivado boolean, garantia text, criado_em timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select 'saidas', s.id, s.titulo, c.nome, s.arquivado, null::text, s.criado_em
    from public.cob_cartoes k
    join public.saidas_cartoes s on public.cob_ref_base(s.referencia) = any (k.refs_base)
    join public.saidas_colunas c on c.id = s.coluna_id
   where k.id = p_cartao and public.pode_cobranca()
  union all
  select 'contrato', q.id, q.titulo, c.nome, false, l.garantia, q.criado_em
    from public.cob_cartoes k
    join public.quadro_cartoes q on upper(q.referencia) = any (k.refs_base) and not q.modelo
    join public.quadro_colunas c on c.id = q.coluna_id
    left join public.locacoes l on l.id = q.locacao_id
   where k.id = p_cartao and public.pode_cobranca()
   order by 1 desc, 7 desc;
$$;

revoke execute on function public.cob_ligacoes(uuid) from public, anon;
grant execute on function public.cob_ligacoes(uuid) to authenticated;
