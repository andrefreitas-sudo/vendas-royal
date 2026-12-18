-- =====================================================================
-- Vendas Royal — Fechamento do mês
-- Ao fechar um mês, o app grava aqui a "foto" dos parâmetros (config),
-- da equipe e do resultado da apuração. A partir daí o banco recusa
-- qualquer inclusão, alteração ou exclusão de lançamentos daquele mês.
-- Supervisor e admin fecham; só o admin reabre.
-- =====================================================================

create table if not exists public.fechamentos(
  loja text not null references public.lojas(id),
  mes text not null check (mes ~ '^\d{4}-\d{2}$'),
  cfg jsonb not null,
  usuarios jsonb not null,
  resultado jsonb not null,
  fechado_em timestamptz not null default now(),
  fechado_por text,
  primary key (loja, mes)
);
alter table public.fechamentos enable row level security;

drop policy if exists fech_select on public.fechamentos;
drop policy if exists fech_insert on public.fechamentos;
drop policy if exists fech_delete on public.fechamentos;
create policy fech_select on public.fechamentos for select to authenticated
  using (public.sou_admin() or loja = public.minha_loja());
create policy fech_insert on public.fechamentos for insert to authenticated
  with check (public.sou_admin() or (public.sou_gestor() and loja = public.minha_loja()));
create policy fech_delete on public.fechamentos for delete to authenticated
  using (public.sou_admin());
-- sem política de UPDATE: uma foto gravada não pode ser editada, só apagada pelo admin (reabrir)

-- trava dos lançamentos de mês fechado
create or replace function public.lanc_mes_fechado() returns trigger
language plpgsql security definer set search_path = public as $f$
begin
  if tg_op in ('UPDATE','DELETE') and exists (
       select 1 from public.fechamentos f where f.loja = old.loja and f.mes = old.mes) then
    -- troca de nome do vendedor (Usuários > renomear) continua permitida
    if tg_op = 'UPDATE'
       and (to_jsonb(new) - 'vendedor' - 'updated_at') = (to_jsonb(old) - 'vendedor' - 'updated_at') then
      return new;
    end if;
    raise exception 'O mês % está fechado. Peça ao administrador para reabrir.', old.mes;
  end if;
  if tg_op in ('INSERT','UPDATE') and exists (
       select 1 from public.fechamentos f where f.loja = new.loja and f.mes = new.mes) then
    raise exception 'O mês % está fechado. Peça ao administrador para reabrir.', new.mes;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $f$;
drop trigger if exists lanc_mes_fechado on public.lancamentos;
create trigger lanc_mes_fechado before insert or update or delete on public.lancamentos
  for each row execute function public.lanc_mes_fechado();

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='fechamentos') then
    alter publication supabase_realtime add table public.fechamentos;
  end if;
end $$;

select 'fechamentos pronto' as status, count(*) as meses_fechados from public.fechamentos;
