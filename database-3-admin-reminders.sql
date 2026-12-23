-- 1. Legal holidays stay on unless an organizer skips them. Labels remain as hints.
alter table minyan.days_off add column off boolean not null default true;
alter table minyan.days_off alter column label drop not null;
update minyan.days_off set off = false
  where label in ('New Year''s Day','Memorial Day','Independence Day','Labor Day','Thanksgiving','Christmas Day');
insert into minyan.days_off (day, label, off)
select d::date, h, false
from generate_series(timestamp '2026-12-24', timestamp '2031-12-31', interval '1 day') d,
lateral (select extract(month from d)::int m, extract(day from d)::int n, extract(isodow from d)::int w) x,
lateral (select case
  when m=1 and w=1 and n between 15 and 21 then 'MLK Day'
  when m=2 and w=1 and n between 15 and 21 then 'Presidents'' Day'
  when m=6 and (n=19 or (n=20 and w=1)) then 'Juneteenth'
  when m=10 and w=1 and n between 8 and 14 then 'Columbus Day'
  when m=11 and (n=11 or (n=12 and w=1)) then 'Veterans Day'
  when m=12 and n=24 then 'Christmas Eve'
  when m=12 and n=31 then 'New Year''s Eve' end h) y
where h is not null and w between 1 and 4
on conflict (day) do nothing;

create or replace function minyan.runs(p_day date) returns boolean
language sql stable set search_path = '' as $$
  select extract(isodow from p_day) between 1 and 4
     and not exists (select 1 from minyan.days_off where day = p_day and off)
$$;

-- 2. Organizer page, protected by a passcode the organizer chooses on the first visit.
create table minyan.admin (id int primary key default 1 check (id = 1), code_hash text not null,
  fails int not null default 0, locked_until timestamptz);
alter table minyan.admin enable row level security;

create function public.minyan_admin(p_code text default null, p_action text default 'list', p_day date default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  a minyan.admin;
  today date := (now() at time zone 'America/Chicago')::date;
begin
  perform pg_advisory_xact_lock(hashtext('minyan-admin'));
  select * into a from minyan.admin where id = 1;
  if a.id is null then
    if p_action is distinct from 'setup' then return '{"status":"setup"}'; end if;
    if char_length(coalesce(p_code,'')) not between 6 and 60 then return '{"status":"short"}'; end if;
    insert into minyan.admin (code_hash) values (extensions.crypt(p_code, extensions.gen_salt('bf', 8)));
  else
    if p_code is null then return '{"status":"login"}'; end if;
    if a.locked_until > now() then return '{"status":"locked"}'; end if;
    if extensions.crypt(left(p_code, 60), a.code_hash) <> a.code_hash then
      update minyan.admin set fails = case when fails >= 7 then 0 else fails + 1 end,
        locked_until = case when fails >= 7 then now() + interval '15 minutes' end where id = 1;
      return '{"status":"wrong"}';
    end if;
    update minyan.admin set fails = 0, locked_until = null where id = 1;
    if p_action in ('skip','open') then
      if p_day is null or p_day < today or p_day > today + 400 or extract(isodow from p_day) > 4 then
        raise exception 'invalid day';
      end if;
      insert into minyan.days_off (day, off) values (p_day, p_action = 'skip')
        on conflict (day) do update set off = excluded.off;
      delete from minyan.days_off where label is null and not off;
    end if;
  end if;
  return jsonb_build_object('status','ok','today',today,'days',(
    select jsonb_agg(jsonb_build_object('day',g.d,'off',coalesce(o.off,false),'label',o.label) order by g.d)
    from (select today + i as d from generate_series(0, 181) i) g
    left join minyan.days_off o on o.day = g.d
    where extract(isodow from g.d) between 1 and 4));
end $$;

-- 3. Daily reminders, sent as phone notifications.
create table minyan.reminders (
  endpoint text primary key check (char_length(endpoint) < 1000 and endpoint ~
    '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|[a-z0-9.-]+\.push\.apple\.com|[a-z0-9.-]+\.notify\.windows\.com)/'),
  p256dh text not null check (char_length(p256dh) < 200),
  auth text not null check (char_length(auth) < 100),
  device uuid not null,
  at time not null check (at between time '06:00' and time '11:30'),
  welcomed boolean not null default false,
  last_sent date);
create table minyan.push_key (id int primary key check (id = 1), public_key text not null, private_jwk jsonb not null);
alter table minyan.reminders enable row level security;
alter table minyan.push_key enable row level security;

create function public.minyan_remind(p_device uuid, p_endpoint text, p_p256dh text, p_auth text, p_at time) returns void
language plpgsql security definer set search_path = '' as $$
declare t timestamp := now() at time zone 'America/Chicago';
begin
  if (select count(*) from minyan.reminders) >= 500 then raise exception 'full'; end if;
  insert into minyan.reminders (endpoint, p256dh, auth, device, at, last_sent)
  values (p_endpoint, p_p256dh, p_auth, p_device, p_at, case when p_at <= t::time then t::date end)
  on conflict (endpoint) do update set p256dh = excluded.p256dh, auth = excluded.auth, device = excluded.device,
    at = excluded.at, last_sent = coalesce(excluded.last_sent, nullif(minyan.reminders.last_sent, t::date));
end $$;
create function public.minyan_reminder(p_endpoint text) returns text
language sql stable security definer set search_path = '' as $$
  select to_char(at, 'HH24:MI') from minyan.reminders where endpoint = p_endpoint $$;
create function public.minyan_unremind(p_endpoint text) returns void
language sql security definer set search_path = '' as $$ delete from minyan.reminders where endpoint = p_endpoint $$;

-- Hands out reminders that are due, once each. Skips days off and people already signed up.
create function minyan.claim(p_now timestamptz, p_endpoint text) returns jsonb
language plpgsql set search_path = '' as $$
declare t timestamp := p_now at time zone 'America/Chicago'; v jsonb;
begin
  if p_endpoint is not null then
    with c as (update minyan.reminders set welcomed = true where endpoint = p_endpoint and not welcomed returning endpoint, p256dh, auth)
    select jsonb_agg(to_jsonb(c)) into v from c;
  elsif minyan.runs(t::date) then
    with c as (update minyan.reminders r set last_sent = t::date
      where r.at <= t::time and r.at > t::time - interval '30 minutes' and r.last_sent is distinct from t::date
        and not exists (select 1 from minyan.responses s where s.day = t::date and s.device = r.device)
      returning endpoint, p256dh, auth)
    select jsonb_agg(to_jsonb(c)) into v from c;
  end if;
  return jsonb_build_object('subs', coalesce(v, '[]'),
    'total', (select coalesce(sum(party),0) from minyan.responses where day = t::date),
    'key', (select jsonb_build_object('publicKey', public_key, 'privateJwk', private_jwk) from minyan.push_key where id = 1));
end $$;
create function public.minyan_push_claim(p_endpoint text default null) returns jsonb
language sql security definer set search_path = '' as $$ select minyan.claim(now(), p_endpoint) $$;
create function public.minyan_push_setkey(p_public text, p_private jsonb) returns void
language sql security definer set search_path = '' as $$
  insert into minyan.push_key values (1, p_public, p_private) on conflict do nothing $$;

revoke all on all functions in schema minyan from public;
grant execute on function public.minyan_admin(text,text,date), public.minyan_remind(uuid,text,text,text,time),
  public.minyan_reminder(text), public.minyan_unremind(text) to anon, authenticated;
-- These two are only for the sending function.
revoke all on function public.minyan_push_claim(text), public.minyan_push_setkey(text,jsonb) from public, anon, authenticated;
grant execute on function public.minyan_push_claim(text), public.minyan_push_setkey(text,jsonb) to service_role;

select cron.schedule('minyan-reminders', '*/5 11-17 * * 1-4', $$
  select net.http_post(url := 'https://nktcagxllusndvldkdxn.supabase.co/functions/v1/minyan-push',
    headers := '{"Content-Type": "application/json"}'::jsonb, body := '{"action": "due"}'::jsonb)
  where exists (select 1 from minyan.reminders)$$);
