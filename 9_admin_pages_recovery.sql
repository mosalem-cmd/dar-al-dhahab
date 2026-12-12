-- ============================================================================
-- 9_admin_pages_recovery.sql  (دار الذهب)
-- تم تطبيقه على الإنتاج بتاريخ 2026-12-11 (3 مهاجرات) قبل حفظ هذا الملف.
-- 1) صلاحيات صفحات المشرفين  2) استعادة كلمة سر المشرف + تعيين المشرفين  3) _digits
-- ملخص من 3 أسطر:
--   ماذا يضيف: عمودان في accounts (admin_pages, must_change) وثلاثة في reset_requests
--              (kind, dev_hash, temp_pass) + دوال جديدة، ويعدّل دوال admin_* و change_password و reset_request.
--   الخطر: تغيير signature الدالة reset_request (صارت 3 وسائط) وإعادة كتابة دوال الاستعادة.
--   التراجع: القسم (ب) في آخر الملف.
-- ============================================================================

-- ############################ (أ) التنفيذ ####################################

-- ---------- 9.1 صلاحيات الصفحات ----------
alter table public.accounts add column if not exists admin_pages text[];          -- null = كل الصفحات
alter table public.accounts add column if not exists must_change boolean not null default false;

create or replace function public._admin_page_keys()
returns text[] language sql immutable set search_path to ''
as $$ select array['overview','accounts','payments','messages','codes','resets','audit'] $$;

create or replace function public._admin_p(p_token text, p_page text)
returns public.accounts language plpgsql security definer set search_path to ''
as $$
declare a public.accounts := public._admin(p_token);
begin
  if a.admin_pages is not null and (p_page = '*' or not (p_page = any(a.admin_pages))) then
    raise exception 'E_PAGE_FORBIDDEN';
  end if;
  return a;
end $$;
revoke execute on function public._admin_page_keys() from public, anon, authenticated;
revoke execute on function public._admin_p(text, text) from public, anon, authenticated;

create or replace function public._guard_accounts()
returns trigger language plpgsql security definer set search_path to ''
as $$
declare aid text := current_setting('dar.admin_id', true); caller public.accounts;
begin
  if coalesce(aid,'') = '' then return new; end if;
  if old.role = 'admin' and old.id <> aid::uuid then
    select * into caller from public.accounts where id = aid::uuid;
    if caller.id is null or caller.admin_pages is not null then raise exception 'E_FORBIDDEN'; end if;
  end if;
  return new;
end $$;
revoke execute on function public._guard_accounts() from public, anon, authenticated;
drop trigger if exists guard_accounts on public.accounts;
create trigger guard_accounts before update on public.accounts for each row execute function public._guard_accounts();

do $do$
declare m record; d text; nd text;
begin
  for m in select * from (values
    ('admin_overview','overview'),
    ('admin_accounts','accounts'),('admin_account_detail','accounts'),('admin_reset_password','accounts'),
    ('admin_set_status','accounts'),('admin_set_sub','accounts'),
    ('admin_payments','payments'),('admin_add_payment','payments'),('admin_set_payment','payments'),
    ('admin_messages','messages'),('admin_help_stats','messages'),('admin_msg_claim','messages'),
    ('admin_msg_release','messages'),('admin_reply','messages'),
    ('admin_codes','codes'),('admin_gen_codes','codes'),('admin_revoke_code','codes'),
    ('admin_audit_list','audit')
  ) v(fn, page)
  loop
    select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = m.fn;
    if d is null then raise exception 'missing function %', m.fn; end if;
    nd := replace(d, 'public._admin(p_token)', format('public._admin_p(p_token, %L)', m.page));
    if nd = d then raise exception 'no change in %', m.fn; end if;
    execute nd;
  end loop;
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname='admin_accounts';
  nd := replace(d, '''role'',a.role,', '''role'',a.role,''admin_pages'',a.admin_pages,');
  if nd = d then raise exception 'admin_accounts patch failed'; end if;
  execute nd;
  select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname='_me_json';
  nd := replace(d, '''role'',a.role,', '''role'',a.role,''admin_pages'',a.admin_pages,''must_change'',a.must_change,');
  if nd = d then raise exception '_me_json patch failed'; end if;
  execute nd;
end $do$;

-- ---------- 9.2 استعادة المشرف + تعيين المشرفين ----------
alter table public.reset_requests add column if not exists kind text not null default 'mill';
alter table public.reset_requests drop constraint if exists reset_requests_kind_check;
alter table public.reset_requests add constraint reset_requests_kind_check check (kind in ('mill','admin'));
alter table public.reset_requests add column if not exists dev_hash text;
alter table public.reset_requests add column if not exists temp_pass text;
alter table public.reset_requests drop constraint if exists reset_requests_status_check;
alter table public.reset_requests add constraint reset_requests_status_check
  check (status in ('new','processing','ready','sent','done','rejected','expired'));

create or replace function public._reset_housekeeping()
returns void language plpgsql security definer set search_path to ''
as $$
begin
  update public.reset_requests set status = 'expired', new_hash = null, vcode = null, temp_pass = null
   where status in ('new','processing','ready','sent') and expires_at < now();
  update public.reset_requests set status = 'new', claimed_by = null, claimed_at = null
   where status = 'processing' and claimed_at < now() - interval '15 minutes';
  delete from public.reset_requests where created_at < now() - interval '90 days';
end $$;

drop function if exists public.reset_request(text, text);
create or replace function public.reset_request(p_phone text, p_new text default null, p_secret text default null)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ph text := public._digits(p_phone); a public.accounts; vc text; n int; k text;
begin
  perform public._reset_housekeeping();
  select * into a from public.accounts where phone = ph;
  if a.id is null or a.role not in ('mill','admin') then raise exception 'E_NO_ACCOUNT'; end if;
  k := case when a.role = 'admin' then 'admin' else 'mill' end;
  if k = 'mill' then
    if length(coalesce(p_new,'')) < 6 then raise exception 'E_WEAK_PASS'; end if;
  else
    if length(coalesce(p_secret,'')) < 16 then raise exception 'E_SECRET'; end if;
    if not exists (select 1 from public.accounts x
                    where x.role = 'admin' and x.status = 'active' and x.admin_pages is null and x.id <> a.id
                      and exists (select 1 from public.admin_phones ap where ap.phone = x.phone)) then
      raise exception 'E_NO_OTHER_ADMIN';
    end if;
  end if;
  if (select count(*) from public.reset_requests where created_at > now() - interval '1 hour') >= 30 then raise exception 'E_RATE'; end if;
  perform pg_advisory_xact_lock(hashtext('reset:' || a.id::text));
  if (select count(*) from public.reset_requests where account_id = a.id and created_at > now() - interval '1 hour') >= 3 then raise exception 'E_RATE'; end if;
  update public.reset_requests set status = 'expired', new_hash = null, vcode = null, temp_pass = null
   where account_id = a.id and status in ('new','processing','ready','sent');
  vc := lpad((floor(random() * 10000))::int::text, 4, '0');
  insert into public.reset_requests(account_id, kind, new_hash, vcode, dev_hash)
  values (a.id, k,
          case when k = 'mill' then extensions.crypt(p_new, extensions.gen_salt('bf', 10)) end,
          vc,
          case when k = 'admin' then encode(extensions.digest(p_secret, 'sha256'), 'hex') end);
  return jsonb_build_object('ok', true, 'code', vc, 'kind', k);
end $$;

create or replace function public.reset_fetch(p_phone text, p_secret text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ph text := public._digits(p_phone); r public.reset_requests; h text;
begin
  perform public._reset_housekeeping();
  if length(coalesce(p_secret,'')) < 16 then return jsonb_build_object('status', 'none'); end if;
  h := encode(extensions.digest(p_secret, 'sha256'), 'hex');
  select q.* into r from public.reset_requests q join public.accounts a on a.id = q.account_id
   where a.phone = ph and q.kind = 'admin' and q.dev_hash = h
   order by q.id desc limit 1;
  if r.id is null then return jsonb_build_object('status', 'none'); end if;
  if r.status = 'sent' and r.temp_pass is not null then
    return jsonb_build_object('status', 'sent', 'password', r.temp_pass);
  end if;
  if r.status in ('new','processing','ready') then return jsonb_build_object('status', 'pending'); end if;
  return jsonb_build_object('status', r.status);
end $$;

create or replace function public.admin_reset_list(p_token text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, 'resets');
begin
  perform public._reset_housekeeping();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', r.id, 'account_id', a.id, 'name', a.mill_name, 'phone', a.phone, 'status', r.status, 'kind', r.kind,
      'created_at', r.created_at, 'expires_at', r.expires_at,
      'claimed_by', c.mill_name, 'claimed_at', r.claimed_at, 'mine', r.claimed_by = ad.id,
      'n24', (select count(*) from public.reset_requests x where x.account_id = r.account_id and x.created_at > now() - interval '24 hours'))
      order by r.created_at desc)
    from public.reset_requests r
    join public.accounts a on a.id = r.account_id
    left join public.accounts c on c.id = r.claimed_by
    where r.status in ('new','processing','ready')
      and r.account_id <> ad.id
      and (r.kind = 'mill' or ad.admin_pages is null)), '[]'::jsonb);
end $$;

create or replace function public.admin_reset_claim(p_token text, p_id bigint)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, 'resets'); r public.reset_requests; who text; k text;
begin
  perform public._reset_housekeeping();
  select kind into k from public.reset_requests where id = p_id;
  if k = 'admin' and ad.admin_pages is not null then raise exception 'E_FORBIDDEN'; end if;
  update public.reset_requests set status = 'processing', claimed_by = ad.id, claimed_at = now()
   where id = p_id and status = 'new' and expires_at > now() and account_id <> ad.id returning * into r;
  if r.id is null then
    select c.mill_name into who from public.reset_requests x left join public.accounts c on c.id = x.claimed_by where x.id = p_id and x.status = 'processing';
    return jsonb_build_object('claimed', false, 'by', who);
  end if;
  return jsonb_build_object('claimed', true);
end $$;

create or replace function public.admin_reset_info(p_token text, p_id bigint)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, 'resets'); r public.reset_requests; a public.accounts; s public.acct_stats;
begin
  perform public._reset_housekeeping();
  select * into r from public.reset_requests where id = p_id and status in ('processing','ready') and claimed_by = ad.id;
  if r.id is null then raise exception 'E_NOT_CLAIMED'; end if;
  select * into a from public.accounts where id = r.account_id;
  select * into s from public.acct_stats where account_id = a.id;
  return jsonb_build_object('name', a.mill_name, 'phone', a.phone, 'phone2', a.phone2, 'created_at', a.created_at,
    'last_login', a.last_login, 'paid_until', a.paid_until, 'status', a.status, 'kind', r.kind, 'request_status', r.status,
    'invoices', coalesce(s.invoices, 0), 'customers', coalesce(s.customers, 0));
end $$;

create or replace function public.admin_reset_approve(p_token text, p_id bigint, p_vcode text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, 'resets'); r public.reset_requests;
        alpha constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; tp text := ''; b bytea;
begin
  perform public._reset_housekeeping();
  select * into r from public.reset_requests where id = p_id and status = 'processing' and claimed_by = ad.id for update;
  if r.id is null then raise exception 'E_NOT_CLAIMED'; end if;
  if r.vcode is distinct from trim(coalesce(p_vcode,'')) then
    update public.reset_requests
       set attempts = attempts + 1,
           status = case when attempts + 1 >= 3 then 'rejected' else status end,
           new_hash = case when attempts + 1 >= 3 then null else new_hash end,
           handled_at = case when attempts + 1 >= 3 then now() else handled_at end
     where id = r.id;
    return jsonb_build_object('error', 'E_VCODE');
  end if;
  if r.kind = 'admin' then
    if ad.admin_pages is not null or r.dev_hash is null then raise exception 'E_FORBIDDEN'; end if;
    b := extensions.gen_random_bytes(10);
    for i in 0..9 loop tp := tp || substr(alpha, (get_byte(b, i) % 32) + 1, 1); end loop;
    update public.reset_requests
       set temp_pass = tp, status = 'ready', vcode = null, expires_at = now() + interval '24 hours'
     where id = r.id;
    perform public._audit('reset_approve', r.account_id, jsonb_build_object('request_id', r.id, 'kind', 'admin'));
    return jsonb_build_object('ok', true, 'kind', 'admin', 'next', 'send');
  end if;
  if r.new_hash is null then raise exception 'E_REQUEST'; end if;
  update public.accounts set pass_hash = r.new_hash, failed_count = 0, locked_until = null where id = r.account_id and role = 'mill';
  if not found then raise exception 'E_REQUEST'; end if;
  delete from public.sessions where account_id = r.account_id;
  update public.reset_requests set status = 'done', new_hash = null, vcode = null, handled_at = now() where id = r.id;
  update public.reset_requests set status = 'expired', new_hash = null, vcode = null
   where account_id = r.account_id and status in ('new','processing') and id <> r.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_reset_send(p_token text, p_id bigint)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, '*'); r public.reset_requests;
begin
  perform public._reset_housekeeping();
  select * into r from public.reset_requests
   where id = p_id and kind = 'admin' and status = 'ready' and claimed_by = ad.id and temp_pass is not null for update;
  if r.id is null then raise exception 'E_NOT_READY'; end if;
  update public.accounts
     set pass_hash = extensions.crypt(r.temp_pass, extensions.gen_salt('bf', 10)),
         must_change = true, failed_count = 0, locked_until = null
   where id = r.account_id and role = 'admin';
  if not found then raise exception 'E_REQUEST'; end if;
  delete from public.sessions where account_id = r.account_id;
  update public.reset_requests set status = 'sent', handled_at = now() where id = r.id;
  update public.reset_requests set status = 'expired', new_hash = null, vcode = null, temp_pass = null
   where account_id = r.account_id and status in ('new','processing','ready') and id <> r.id;
  perform public._audit('reset_send', r.account_id, jsonb_build_object('request_id', r.id));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_reset_reject(p_token text, p_id bigint)
returns void language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, 'resets');
begin
  update public.reset_requests set status = 'rejected', new_hash = null, vcode = null, temp_pass = null, handled_at = now()
   where id = p_id and status in ('processing','ready') and claimed_by = ad.id;
  if not found then raise exception 'E_NOT_CLAIMED'; end if;
end $$;

create or replace function public.change_password(p_token text, p_old text, p_new text)
returns void language plpgsql security definer set search_path to ''
as $$
declare a public.accounts := public._acct(p_token);
begin
  if a.pass_hash <> extensions.crypt(coalesce(p_old,''), a.pass_hash) then raise exception 'E_BAD_LOGIN'; end if;
  if length(coalesce(p_new,'')) < 6 then raise exception 'E_WEAK_PASS'; end if;
  if p_new = p_old then raise exception 'E_SAME_PASS'; end if;
  update public.accounts set pass_hash = extensions.crypt(p_new, extensions.gen_salt('bf',10)), must_change = false where id = a.id;
  update public.reset_requests set status = 'done', temp_pass = null, dev_hash = null, handled_at = now()
   where account_id = a.id and kind = 'admin' and status = 'sent';
  delete from public.sessions where account_id = a.id and token <> p_token;
end $$;

create or replace function public.admin_pages_catalog(p_token text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, '*');
begin
  return jsonb_build_array(
    jsonb_build_object('key','overview','label','نظرة عامة'),
    jsonb_build_object('key','accounts','label','الحسابات'),
    jsonb_build_object('key','payments','label','المدفوعات'),
    jsonb_build_object('key','messages','label','الرسائل والشكاوى'),
    jsonb_build_object('key','codes','label','أكواد الموافقة'),
    jsonb_build_object('key','resets','label','طلبات الاستعادة'),
    jsonb_build_object('key','audit','label','سجل التدقيق'));
end $$;

create or replace function public.admin_set_admin(p_token text, p_id uuid, p_pages text[] default null)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, '*'); t public.accounts; pages text[];
begin
  select * into t from public.accounts where id = p_id for update;
  if t.id is null then raise exception 'E_NOT_FOUND'; end if;
  if t.id = ad.id then raise exception 'E_SELF'; end if;
  if t.status <> 'active' then raise exception 'E_SUSPENDED'; end if;
  if p_pages is not null then
    select coalesce(array_agg(distinct x), '{}') into pages from unnest(p_pages) x;
    if cardinality(pages) = 0 or exists (select 1 from unnest(pages) x where x <> all (public._admin_page_keys())) then
      raise exception 'E_PAGES';
    end if;
  end if;
  update public.accounts set role = 'admin', admin_pages = pages where id = t.id;
  insert into public.admin_phones(phone) values (t.phone) on conflict do nothing;
  delete from public.sessions where account_id = t.id;
  perform public._audit('admin_appoint', t.id, jsonb_build_object('pages', coalesce(to_jsonb(pages), '"all"'::jsonb)));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_revoke_admin(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare ad public.accounts := public._admin_p(p_token, '*'); t public.accounts;
begin
  select * into t from public.accounts where id = p_id for update;
  if t.id is null or t.role <> 'admin' then raise exception 'E_NOT_FOUND'; end if;
  if t.id = ad.id then raise exception 'E_SELF'; end if;
  update public.accounts set role = 'mill', admin_pages = null where id = t.id;
  delete from public.admin_phones where phone = t.phone;
  delete from public.sessions where account_id = t.id;
  perform public._audit('admin_revoke', t.id, '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- 9.3 _digits: حذف مفتاح الدولة 222 ----------
create or replace function public._digits(p text)
returns text language sql immutable set search_path to ''
as $$
  select case
           when length(d) = 13 and left(d, 5) = '00222' then right(d, 8)
           when length(d) = 11 and left(d, 3) = '222'   then right(d, 8)
           else d
         end
  from (select regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g') as d) s
$$;

-- ############################ (ب) التراجع ####################################
-- نفّذ الأقسام بالترتيب 9.3 ثم 9.2 ثم 9.1. (انسخ كل قسم وشغّله على حدة.)

-- ---------- تراجع 9.3 ----------
-- create or replace function public._digits(p text) returns text language sql immutable set search_path to ''
-- as $$ select regexp_replace(coalesce(p,''),'[^0-9]','','g') $$;

-- ---------- تراجع 9.2 ----------
-- (1) أنهِ الطلبات الجديدة وأزل الدوال المضافة:
-- update public.reset_requests set status='expired', temp_pass=null where status in ('ready','sent');
-- delete from public.reset_requests where kind = 'admin';
-- drop function if exists public.reset_fetch(text, text);
-- drop function if exists public.admin_reset_send(text, bigint);
-- drop function if exists public.admin_pages_catalog(text);
-- drop function if exists public.admin_set_admin(text, uuid, text[]);
-- drop function if exists public.admin_revoke_admin(text, uuid);
-- drop function if exists public.reset_request(text, text, text);
-- (2) أعد الدوال الأصلية بإعادة تشغيل ملفات المستودع بالترتيب:
--     7a_reset_request.sql ثم 7b_reset_admin.sql ثم 7c_claims.sql
--     (تُعيد reset_request بوسيطين و admin_reset_* و _reset_housekeeping). راجع أن 8_audit.sql لا يتأثر.
-- (3) أعد change_password بدون الإضافات:
-- create or replace function public.change_password(p_token text, p_old text, p_new text)
-- returns void language plpgsql security definer set search_path to '' as $$
-- declare a public.accounts := public._acct(p_token);
-- begin
--   if a.pass_hash <> extensions.crypt(coalesce(p_old,''), a.pass_hash) then raise exception 'E_BAD_LOGIN'; end if;
--   if length(coalesce(p_new,'')) < 6 then raise exception 'E_WEAK_PASS'; end if;
--   update public.accounts set pass_hash = extensions.crypt(p_new, extensions.gen_salt('bf',10)) where id = a.id;
--   delete from public.sessions where account_id = a.id and token <> p_token;
-- end $$;
-- (4) أعد قيد الحالة وأزل الأعمدة:
-- alter table public.reset_requests drop constraint if exists reset_requests_status_check;
-- alter table public.reset_requests add constraint reset_requests_status_check
--   check (status in ('new','processing','done','rejected','expired'));
-- alter table public.reset_requests drop constraint if exists reset_requests_kind_check;
-- alter table public.reset_requests drop column if exists kind, drop column if exists dev_hash, drop column if exists temp_pass;

-- ---------- تراجع 9.1 ----------
-- قبل التراجع: ألغِ إشراف أي حساب عُيّن مشرفًا (admin_revoke_admin) وتأكد أن المشرفين الأصليين فقط بقوا.
-- drop trigger if exists guard_accounts on public.accounts;
-- drop function if exists public._guard_accounts();
-- do $do$
-- declare m text; d text; nd text;
-- begin
--   foreach m in array array['admin_overview','admin_accounts','admin_account_detail','admin_reset_password','admin_set_status',
--     'admin_set_sub','admin_payments','admin_add_payment','admin_set_payment','admin_messages','admin_help_stats',
--     'admin_msg_claim','admin_msg_release','admin_reply','admin_codes','admin_gen_codes','admin_revoke_code','admin_audit_list']
--   loop
--     select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname=m;
--     nd := regexp_replace(d, 'public\._admin_p\(p_token, ''[a-z*]+''\)', 'public._admin(p_token)', 'g');
--     if m = 'admin_accounts' then nd := replace(nd, '''role'',a.role,''admin_pages'',a.admin_pages,', '''role'',a.role,'); end if;
--     execute nd;
--   end loop;
--   select pg_get_functiondef(p.oid) into d from pg_proc p where p.pronamespace='public'::regnamespace and p.proname='_me_json';
--   execute replace(d, '''role'',a.role,''admin_pages'',a.admin_pages,''must_change'',a.must_change,', '''role'',a.role,');
-- end $do$;
-- drop function if exists public._admin_p(text, text);
-- drop function if exists public._admin_page_keys();
-- alter table public.accounts drop column if exists admin_pages, drop column if exists must_change;
