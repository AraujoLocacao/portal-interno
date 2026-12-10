-- Recebimento da leitura diária do Superlógica (tarefa agendada "cobranca-diaria", no navegador do app do Claude).
-- A página do ERP (apps.superlogica.net) manda o JSON montado por automacoes/cobranca/coletar.js para cob_receber_coleta,
-- protegida por uma chave: só o hash fica no banco (imp.cob_chaves); a chave fica no computador da gerência
-- (automacoes/cobranca/chave.txt, fora do site). A leitura fica guardada em imp.cob_coletas (schema fora da API, 7 dias)
-- e o automacoes/cobranca/sincronizar.ps1 -DoBanco a aplica com cob_sincronizar. Ninguém lê imp.* pela API.
-- Rodar depois de supabase/cobranca_notificacoes.sql. A chave é gravada pelo script, não por este arquivo.

create schema if not exists imp;
revoke all on schema imp from anon, authenticated;
create table if not exists imp.cob_chaves (nome text primary key, hash text not null, criado_em timestamptz not null default now());
create table if not exists imp.cob_coletas (id bigint generated always as identity primary key, recebida_em timestamptz not null default now(),
  cobrancas integer, dados jsonb not null);
revoke all on all tables in schema imp from anon, authenticated;

create or replace function public.cob_receber_coleta(p_chave text, p_dados jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare v_id bigint;
begin
  if coalesce(p_chave, '') = '' or encode(extensions.digest(p_chave, 'sha256'), 'hex') is distinct from (select hash from imp.cob_chaves where nome = 'coleta') then
    raise exception 'Chave inválida';
  end if;
  if jsonb_typeof(p_dados -> 'cobrancas') <> 'array' or jsonb_typeof(p_dados -> 'contatos') <> 'object' or coalesce(p_dados ->> 'ate', '') = '' then
    raise exception 'Leitura em formato inesperado';
  end if;
  delete from imp.cob_coletas where recebida_em < now() - interval '7 days';
  insert into imp.cob_coletas (cobrancas, dados) values (jsonb_array_length(p_dados -> 'cobrancas'), p_dados) returning id into v_id;
  return jsonb_build_object('recebida', v_id, 'cobrancas', jsonb_array_length(p_dados -> 'cobrancas'));
end;
$$;
revoke execute on function public.cob_receber_coleta(text, jsonb) from public, authenticated;
grant execute on function public.cob_receber_coleta(text, jsonb) to anon;
