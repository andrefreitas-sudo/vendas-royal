create extension if not exists pg_cron;
create extension if not exists pg_net;
-- ===== Qualidade / ISC — Vendas Royal =====
create table if not exists public.isc_envios(
  lancamento_id text not null references public.lancamentos(id) on delete cascade,
  etapa smallint not null check (etapa between 1 and 3),
  enviado_em timestamptz not null default now(),
  enviado_por text,
  primary key (lancamento_id, etapa)
);
alter table public.isc_envios enable row level security;
drop policy if exists isc_select on public.isc_envios;
drop policy if exists isc_insert on public.isc_envios;
drop policy if exists isc_delete on public.isc_envios;
create policy isc_select on public.isc_envios for select to authenticated using (true);
create policy isc_insert on public.isc_envios for insert to authenticated
  with check (sou_gestor() or exists (select 1 from public.lancamentos l where l.id = lancamento_id and l.vendedor = meu_nome()));
create policy isc_delete on public.isc_envios for delete to authenticated using (sou_gestor());

-- registro dos e-mails já disparados (1 por destinatário por dia)
create table if not exists public.isc_alertas(
  dia date not null,
  destinatario text not null,
  urgente boolean not null default false,
  itens int not null default 0,
  request_id bigint,
  criado_em timestamptz not null default now(),
  primary key (dia, destinatario)
);
alter table public.isc_alertas enable row level security;

create or replace function public.isc_data(t text) returns date
language plpgsql immutable as $f$
begin
  if t is null or t !~ '^\d{4}-\d{2}-\d{2}$' then return null; end if;
  return t::date;
exception when others then return null;
end $f$;

create or replace function public.isc_pascoa(ano int) returns date
language plpgsql immutable as $f$
declare a int := ano % 19; b int := ano / 100; c int := ano % 100;
  d int := b / 4; e int := b % 4; f int := (b + 8) / 25; g int := (b - f + 1) / 3;
  h int := (19*a + b - d - g + 15) % 30; i int := c / 4; k int := c % 4;
  l int := (32 + 2*e + 2*i - h - k) % 7; m int := (a + 11*h + 22*l) / 451;
begin
  return make_date(ano, (h + l - 7*m + 114) / 31, ((h + l - 7*m + 114) % 31) + 1);
end $f$;

-- dia útil = segunda a sábado, fora feriados nacionais e os extras cadastrados no Admin
create or replace function public.isc_dia_util(d date) returns boolean
language sql stable set search_path = public as $f$
  select extract(dow from d) <> 0
     and to_char(d,'MM-DD') not in ('01-01','04-21','05-01','09-07','10-12','11-02','11-15','11-20','12-25')
     and d <> public.isc_pascoa(extract(year from d)::int) - 2
     and not exists (
       select 1 from public.config c,
              jsonb_array_elements_text(case when jsonb_typeof(c.dados->'iscFeriados')='array' then c.dados->'iscFeriados' else '[]'::jsonb end) f(v)
       where c.id = 1 and f.v = to_char(d,'YYYY-MM-DD'));
$f$;

-- etapa 1 = 3º dia útil · etapa 2 = 7º dia útil · etapa 3 = 14º dia corrido
create or replace function public.isc_prazo(nf date, etapa int) returns date
language plpgsql stable set search_path = public as $f$
declare d date := nf; n int := 0; alvo int;
begin
  if etapa = 3 then return nf + 14; end if;
  alvo := case etapa when 1 then 3 else 7 end;
  while n < alvo loop
    d := d + 1;
    if public.isc_dia_util(d) then n := n + 1; end if;
  end loop;
  return d;
end $f$;

create or replace function public.isc_esc(t text) returns text
language sql immutable as $f$
  select replace(replace(replace(coalesce(t,''),'&','&amp;'),'<','&lt;'),'>','&gt;');
$f$;

-- Rotina diária: avisa no dia do prazo e sinaliza urgência nos atrasos
create or replace function public.isc_enviar_alertas() returns text
language plpgsql security definer set search_path = public as $f$
declare
  v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  v_key text; v_rem text; v_desde date;
  r record; v_linhas text; v_itens int; v_atraso int; v_assunto text; v_html text; v_req bigint;
  v_enviados int := 0;
begin
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  select nullif(trim(dados->>'iscRemetente'),''), coalesce(public.isc_data(dados->>'iscDesde'), date '2026-11-01')
    into v_rem, v_desde from public.config where id = 1;
  if v_key is null or v_key = '' then return 'sem chave do Brevo (Vault: brevo_api_key)'; end if;
  if v_rem is null then return 'sem e-mail remetente (Admin > Qualidade/ISC)'; end if;

  for r in
    select p.nome, p.email, (p.role in ('supervisor','admin')) as gestor
    from public.perfis p
    where p.ativo is not false and coalesce(p.email,'') like '%@%'
      and not exists (select 1 from public.isc_alertas a where a.dia = v_hoje and a.destinatario = lower(p.email))
  loop
    select count(*), count(*) filter (where q.prazo < v_hoje),
           string_agg(
             '<tr><td style="padding:8px;border-bottom:1px solid #e2e7ec"><b>'||public.isc_esc(q.cliente)||'</b><br><span style="color:#8b939c;font-size:12px">'
             ||public.isc_esc(q.vendedor)||' · NF '||to_char(q.nf,'DD/MM/YYYY')||'</span></td>'
             ||'<td style="padding:8px;border-bottom:1px solid #e2e7ec">'||q.etapa||'ª mensagem<br><span style="color:#8b939c;font-size:12px">prazo '||to_char(q.prazo,'DD/MM')||'</span></td>'
             ||'<td style="padding:8px;border-bottom:1px solid #e2e7ec;font-weight:bold;color:'
             ||case when q.prazo < v_hoje then '#d9534f">ATRASADA há '||(v_hoje - q.prazo)||' dia(s)' else '#f57c00">ENVIAR HOJE' end||'</td></tr>',
             '' order by q.prazo, q.cliente)
      into v_itens, v_atraso, v_linhas
    from (
      select l.vendedor, l.cliente, public.isc_data(l.dados->>'dataNF') as nf, e.n as etapa,
             public.isc_prazo(public.isc_data(l.dados->>'dataNF'), e.n) as prazo
      from public.lancamentos l cross join generate_series(1,3) as e(n)
      where l.tipo = 'venda' and l.status <> 'rejeitado'
        and coalesce(l.dados->>'telefone','') <> ''
        and public.isc_data(l.dados->>'dataNF') is not null
        and public.isc_data(l.dados->>'dataNF') >= v_desde
        and public.isc_data(l.dados->>'dataNF') >= v_hoje - 75
        and (r.gestor or l.vendedor = r.nome)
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

-- Botão "enviar e-mail de teste" do Admin
create or replace function public.isc_teste_email() returns text
language plpgsql security definer set search_path = public as $f$
declare v_key text; v_rem text; v_email text; v_req bigint;
begin
  if not sou_admin() then return 'Somente o administrador'; end if;
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  select nullif(trim(dados->>'iscRemetente'),'') into v_rem from public.config where id = 1;
  select email into v_email from public.perfis where id = auth.uid();
  if v_key is null or v_key = '' then return 'Falta a chave do Brevo no Supabase (Vault, nome brevo_api_key)'; end if;
  if v_rem is null then return 'Falta salvar o e-mail remetente'; end if;
  if coalesce(v_email,'') not like '%@%' then return 'Seu usuário está sem e-mail'; end if;
  select net.http_post(
    url := 'https://api.brevo.com/v3/smtp/email',
    body := jsonb_build_object(
      'sender', jsonb_build_object('name','Vendas Royal · Qualidade/ISC','email',v_rem),
      'to', jsonb_build_array(jsonb_build_object('email', v_email)),
      'subject', 'Teste — alertas Qualidade/ISC',
      'htmlContent', '<p>Tudo certo! Os alertas do módulo Qualidade/ISC do Vendas Royal estão configurados.</p>'),
    headers := jsonb_build_object('api-key', v_key, 'Content-Type','application/json', 'accept','application/json')
  ) into v_req;
  return 'Teste enviado para '||v_email||' — confira a caixa de entrada (e o spam)';
end $f$;
revoke all on function public.isc_teste_email() from public, anon;
grant execute on function public.isc_teste_email() to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='isc_envios') then
    alter publication supabase_realtime add table public.isc_envios;
  end if;
end $$;
-- todos os dias às 08:00 (horário de Brasília = 11:00 UTC)
select cron.schedule('isc-alertas-diario', '0 11 * * *', $c$select public.isc_enviar_alertas()$c$);
