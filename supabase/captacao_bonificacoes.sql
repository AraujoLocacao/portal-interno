-- Bonificação da Captação (01/12/2026)
-- Pedido da gerência: quando a captadora faz 30 captações no mês (novas + pós, o "Total captado" do Relatório de captação),
-- ela adquire direito à bonificação e a Gestão Financeira / RH é avisada (departamento.html?d=financeiro-rh, aba
-- "Bonificação da Captação"). A conta é feita na tela, com as mesmas regras do relatório (captacao-relatorio.js).
-- Esta tabela só guarda o "Marcar como paga", que tira o aviso. Quem lê e grava: quem entra na Gestão Financeira / RH.

create table if not exists public.captacao_bonificacoes (
  mes text not null check (mes ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  quadro_id uuid not null references public.captacao_quadros(id) on delete cascade,
  total int not null check (total >= 0),
  paga_em timestamptz not null default now(),
  paga_por text not null default '',
  primary key (mes, quadro_id)
);

-- Quem marcou e quando vêm do login, não do que a tela manda.
create or replace function public.captacao_bonificacoes_autor()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.paga_em := now();
  new.paga_por := coalesce(auth.jwt() ->> 'email', '');
  return new;
end $$;

drop trigger if exists captacao_bonificacoes_autor on public.captacao_bonificacoes;
create trigger captacao_bonificacoes_autor before insert or update on public.captacao_bonificacoes
  for each row execute function public.captacao_bonificacoes_autor();

alter table public.captacao_bonificacoes enable row level security;
drop policy if exists "captacao_bonificacoes: rh" on public.captacao_bonificacoes;
create policy "captacao_bonificacoes: rh" on public.captacao_bonificacoes for all
  using (public.pode_departamento('financeiro-rh'))
  with check (public.pode_departamento('financeiro-rh'));

grant select, insert, delete on public.captacao_bonificacoes to authenticated;
