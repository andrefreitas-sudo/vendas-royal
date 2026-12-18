-- =====================================================================
-- Vendas Royal — várias lojas no mesmo sistema (Rio Preto + Presidente Prudente)
-- Rode este arquivo inteiro no SQL Editor do Supabase ANTES de publicar o
-- novo index.html. Ele só acrescenta coisas: a versão atual do app continua
-- funcionando enquanto isso.
-- =====================================================================

-- 1) Cadastro de lojas — cada uma aponta para a sua linha na tabela config
create table if not exists public.lojas(
  id text primary key,
  nome text not null,
  config_id int not null unique,
  ordem int not null default 0
);
insert into public.lojas(id, nome, config_id, ordem) values
  ('RP', 'Rio Preto', 1, 1),
  ('PP', 'Presidente Prudente', 2, 2)
on conflict (id) do nothing;
alter table public.lojas enable row level security;
drop policy if exists lojas_select on public.lojas;
create policy lojas_select on public.lojas for select to authenticated using (true);

-- 2) Configuração de Presidente Prudente = cópia exata da de Rio Preto
--    (a trava antiga só permitia a linha id = 1; agora vale uma linha por loja)
alter table public.config drop constraint if exists config_linha_unica;
alter table public.config drop constraint if exists config_linha_por_loja;
alter table public.config add constraint config_linha_por_loja check (id between 1 and 50);
insert into public.config(id, dados)
  select 2, dados from public.config where id = 1
on conflict (id) do nothing;

-- 3) Loja de cada usuário (todos os atuais ficam em Rio Preto)
alter table public.perfis add column if not exists loja text references public.lojas(id);
update public.perfis set loja = 'RP' where loja is null;
alter table public.perfis alter column loja set default 'RP';
alter table public.perfis alter column loja set not null;

-- 4) Loja de cada lançamento (todos os atuais ficam em Rio Preto)
alter table public.lancamentos add column if not exists loja text references public.lojas(id);
update public.lancamentos set loja = 'RP' where loja is null;
create index if not exists lancamentos_loja_mes on public.lancamentos(loja, mes);

-- loja de quem está logado
create or replace function public.minha_loja() returns text
language sql stable security definer set search_path = public as $f$
  select loja from public.perfis where id = auth.uid();
$f$;
revoke all on function public.minha_loja() from public, anon;
grant execute on function public.minha_loja() to authenticated;

-- lançamento novo sem loja (ex.: app antigo ainda aberto) herda a loja de quem lançou
create or replace function public.lanc_loja_padrao() returns trigger
language plpgsql security definer set search_path = public as $f$
begin
  if new.loja is null then new.loja := coalesce(public.minha_loja(), 'RP'); end if;
  return new;
end $f$;
drop trigger if exists lanc_loja_padrao on public.lancamentos;
create trigger lanc_loja_padrao before insert on public.lancamentos
  for each row execute function public.lanc_loja_padrao();
alter table public.lancamentos alter column loja set not null;

-- 5) Travas por loja. São políticas RESTRITIVAS: somam-se às regras que já
--    existem (vendedor só vê o que é dele etc.) sem substituí-las.
--    Admin enxerga todas as lojas; os demais só a própria.
drop policy if exists loja_lancamentos on public.lancamentos;
create policy loja_lancamentos on public.lancamentos as restrictive for all to authenticated
  using (public.sou_admin() or loja = public.minha_loja())
  with check (public.sou_admin() or loja = public.minha_loja());

drop policy if exists loja_perfis on public.perfis;
create policy loja_perfis on public.perfis as restrictive for all to authenticated
  using (public.sou_admin() or id = auth.uid() or loja = public.minha_loja())
  with check (public.sou_admin() or loja = public.minha_loja());

drop policy if exists loja_config on public.config;
create policy loja_config on public.config as restrictive for all to authenticated
  using (public.sou_admin() or id = (select config_id from public.lojas where id = public.minha_loja()))
  with check (public.sou_admin() or id = (select config_id from public.lojas where id = public.minha_loja()));

drop policy if exists loja_isc on public.isc_envios;
create policy loja_isc on public.isc_envios as restrictive for all to authenticated
  using (public.sou_admin() or exists (select 1 from public.lancamentos l
         where l.id = lancamento_id and l.loja = public.minha_loja()))
  with check (public.sou_admin() or exists (select 1 from public.lancamentos l
         where l.id = lancamento_id and l.loja = public.minha_loja()));

-- 6) Qualidade/ISC: feriados extras e data de início lidos da config de CADA loja
drop function if exists public.isc_prazo(date, int);
drop function if exists public.isc_dia_util(date);

create or replace function public.isc_dia_util(d date, p_cfg int default 1) returns boolean
language sql stable set search_path = public as $f$
  select extract(dow from d) <> 0
     and to_char(d,'MM-DD') not in ('01-01','04-21','05-01','09-07','10-12','11-02','11-15','11-20','12-25')
     and d <> public.isc_pascoa(extract(year from d)::int) - 2
     and not exists (
       select 1 from public.config c,
              jsonb_array_elements_text(case when jsonb_typeof(c.dados->'iscFeriados')='array' then c.dados->'iscFeriados' else '[]'::jsonb end) f(v)
       where c.id = p_cfg and f.v = to_char(d,'YYYY-MM-DD'));
$f$;

create or replace function public.isc_prazo(nf date, etapa int, p_cfg int default 1) returns date
language plpgsql stable set search_path = public as $f$
declare d date := nf; n int := 0; alvo int;
begin
  if etapa = 3 then return nf + 14; end if;
  alvo := case etapa when 1 then 3 else 7 end;
  while n < alvo loop
    d := d + 1;
    if public.isc_dia_util(d, p_cfg) then n := n + 1; end if;
  end loop;
  return d;
end $f$;

-- Rotina diária de alertas: vendedor recebe só as vendas dele na loja dele,
-- supervisor só as da sua loja, admin recebe todas (com a loja indicada).
create or replace function public.isc_enviar_alertas() returns text
language plpgsql security definer set search_path = public as $f$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_key text; v_rem text;
  r record; v_linhas text; v_itens int; v_atraso int; v_assunto text; v_html text; v_req bigint;
  v_enviados int := 0;
begin
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  select nullif(trim(dados->>'iscRemetente'),'') into v_rem from public.config where id = 1;
  if v_key is null or v_key = '' then return 'sem chave do Brevo (Vault: brevo_api_key)'; end if;
  if v_rem is null then return 'sem e-mail remetente (Admin > Qualidade/ISC)'; end if;

  for r in
    select p.nome, p.email, p.loja, p.role, (p.role in ('supervisor','admin')) as gestor
    from public.perfis p
    where p.ativo is not false and coalesce(p.email,'') like '%@%'
      and not exists (select 1 from public.isc_alertas a where a.dia = v_hoje and a.destinatario = lower(p.email))
  loop
    select count(*), count(*) filter (where q.prazo < v_hoje),
           string_agg(
             '<tr><td style="padding:8px;border-bottom:1px solid #e2e7ec"><b>'||public.isc_esc(q.cliente)||'</b><br><span style="color:#8b939c;font-size:12px">'
             ||public.isc_esc(q.vendedor)||' · '||public.isc_esc(q.loja_nome)||' · NF '||to_char(q.nf,'DD/MM/YYYY')||'</span></td>'
             ||'<td style="padding:8px;border-bottom:1px solid #e2e7ec">'||q.etapa||'ª mensagem<br><span style="color:#8b939c;font-size:12px">prazo '||to_char(q.prazo,'DD/MM')||'</span></td>'
             ||'<td style="padding:8px;border-bottom:1px solid #e2e7ec;font-weight:bold;color:'
             ||case when q.prazo < v_hoje then '#d9534f">ATRASADA há '||(v_hoje - q.prazo)||' dia(s)' else '#f57c00">ENVIAR HOJE' end||'</td></tr>',
             '' order by q.prazo, q.cliente)
      into v_itens, v_atraso, v_linhas
    from (
      select l.vendedor, l.cliente, lj.nome as loja_nome, public.isc_data(l.dados->>'dataNF') as nf, e.n as etapa,
             public.isc_prazo(public.isc_data(l.dados->>'dataNF'), e.n, lj.config_id) as prazo
      from public.lancamentos l
      join public.lojas lj on lj.id = l.loja
      join public.config c on c.id = lj.config_id
      cross join generate_series(1,3) as e(n)
      where l.tipo = 'venda' and l.status <> 'rejeitado'
        and coalesce(l.dados->>'telefone','') <> ''
        and public.isc_data(l.dados->>'dataNF') is not null
        and public.isc_data(l.dados->>'dataNF') >= coalesce(public.isc_data(c.dados->>'iscDesde'), date '2026-11-01')
        and public.isc_data(l.dados->>'dataNF') >= v_hoje - 75
        and ( r.role = 'admin'
           or (r.gestor and l.loja = r.loja)
           or (l.vendedor = r.nome and l.loja = r.loja) )
        and not exists (select 1 from public.isc_envios x where x.lancamento_id = l.id and x.etapa = e.n)
    ) q
    where q.prazo <= v_hoje;

    if coalesce(v_itens,0) = 0 then continue; end if;

    v_assunto := case when v_atraso > 0
      then '🚨 URGENTE — Qualidade/ISC: '||v_atraso||' mensagem(ns) em ATRASO'
        ||case when v_itens > v_atraso then ' + '||(v_itens - v_atraso)||' para hoje' else '' end
      else 'Qualidade/ISC — '||v_itens||' mensagem(ns) para enviar hoje' end;

    v_html := '<div style="font-family:Arial,Helvetica,sans-serif;max-width:640px;margin:auto;color:#333b43">'
      ||'<div style="background:'||case when v_atraso > 0 then '#d9534f' else '#123a7a' end||';color:#fff;padding:16px 18px;border-radius:10px 10px 0 0">'
      ||'<div style="font-size:18px;font-weight:bold">'||case when v_atraso > 0 then '🚨 Contatos de pós-venda em atraso' else '⭐ Contatos de pós-venda de hoje' end||'</div>'
      ||'<div style="font-size:13px;opacity:.9">Vendas Royal · Qualidade / ISC · '||to_char(v_hoje,'DD/MM/YYYY')||'</div></div>'
      ||'<div style="border:1px solid #e2e7ec;border-top:none;padding:16px 18px;border-radius:0 0 10px 10px">'
      ||'<p>Olá, '||public.isc_esc(r.nome)||'!</p>'
      ||'<p>'||case when v_atraso > 0
           then 'Há <b>'||v_atraso||' mensagem(ns) em atraso</b>. Entre no sistema e faça o envio o quanto antes — o contato no prazo impacta diretamente a pesquisa de satisfação.'
           else 'Hoje é o dia de enviar a(s) mensagem(ns) abaixo. Entre no sistema e toque no botão laranja de cada cliente.' end||'</p>'
      ||'<table style="width:100%;border-collapse:collapse;font-size:14px">'
      ||'<tr style="background:#f5f7f9;text-align:left"><th style="padding:8px">Cliente</th><th style="padding:8px">Contato</th><th style="padding:8px">Situação</th></tr>'
      ||v_linhas||'</table>'
      ||'<p style="text-align:center;margin:22px 0 6px"><a href="https://andrefreitas-sudo.github.io/vendas-royal/" style="background:#f57c00;color:#fff;text-decoration:none;font-weight:bold;padding:12px 26px;border-radius:24px;display:inline-block">Abrir Qualidade / ISC</a></p>'
      ||'<p style="color:#8b939c;font-size:12px;text-align:center">Mensagem automática do sistema Vendas Royal.</p></div></div>';

    select net.http_post(
      url := 'https://api.brevo.com/v3/smtp/email',
      body := jsonb_build_object(
        'sender', jsonb_build_object('name','Vendas Royal · Qualidade/ISC','email',v_rem),
        'to', jsonb_build_array(jsonb_build_object('email', r.email, 'name', r.nome)),
        'subject', v_assunto, 'htmlContent', v_html),
      headers := jsonb_build_object('api-key', v_key, 'Content-Type','application/json', 'accept','application/json')
    ) into v_req;

    insert into public.isc_alertas(dia, destinatario, urgente, itens, request_id)
      values (v_hoje, lower(r.email), v_atraso > 0, v_itens, v_req)
      on conflict do nothing;
    v_enviados := v_enviados + 1;
  end loop;
  return v_enviados||' e-mail(s) enviado(s)';
end $f$;
revoke all on function public.isc_enviar_alertas() from public, anon, authenticated;

-- 7) Tempo real também para a tabela de lojas
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='lojas') then
    alter publication supabase_realtime add table public.lojas;
  end if;
end $$;

-- Conferência rápida (deve listar as duas lojas e quantos usuários/lançamentos cada uma tem)
select lj.id, lj.nome, lj.config_id,
       (select count(*) from public.perfis p where p.loja = lj.id) as usuarios,
       (select count(*) from public.lancamentos l where l.loja = lj.id) as lancamentos
from public.lojas lj order by lj.ordem;
