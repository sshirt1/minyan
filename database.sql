-- Daily minyan sign-up. Kept in its own schema, separate from the games tables.
create schema if not exists minyan;
revoke all on schema minyan from public;

create table minyan.responses (
  day date not null,
  device uuid not null,
  name text not null check (char_length(name) between 1 and 40),
  party int not null default 1 check (party between 1 and 9),
  created_at timestamptz not null default clock_timestamp(),
  primary key (day, device)
);
create unique index responses_day_name on minyan.responses (day, lower(name));
-- Remembers how things stood at the cutoff, written before the first change after it.
create table minyan.decisions (day date primary key, was_on boolean not null);
alter table minyan.responses enable row level security;
alter table minyan.decisions enable row level security;

create function minyan.state(p_device uuid, p_now timestamptz) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  t timestamp := p_now at time zone 'America/Chicago';
  v_closed boolean := t::time >= time '11:45';
  v_total int;
  v_on boolean;
begin
  select coalesce(sum(party),0) into v_total from minyan.responses where day = t::date;
  if v_closed then
    select was_on into v_on from minyan.decisions where day = t::date;
    v_on := coalesce(v_on, v_total >= 10);
  end if;
  return jsonb_build_object(
    'status','ok','day',t::date,'total',v_total,'late',t::time >= time '11:30','closed',v_closed,'was_on',v_on,
    'people',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'party',party,'mine',device = p_device) order by created_at),'[]'::jsonb)
              from minyan.responses where day = t::date));
end $$;

create function minyan.prepare(p_now timestamptz) returns void
language plpgsql set search_path = '' as $$
declare t timestamp := p_now at time zone 'America/Chicago';
begin
  perform pg_advisory_xact_lock(hashtext('minyan'));
  delete from minyan.responses where day < t::date;
  delete from minyan.decisions where day < t::date;
  if t::time >= time '11:45' then
    insert into minyan.decisions(day, was_on)
      select t::date, coalesce(sum(party),0) >= 10 from minyan.responses where day = t::date
    on conflict do nothing;
  end if;
end $$;

create function minyan.join_day(p_device uuid, p_name text, p_party int, p_claim boolean, p_now timestamptz) returns jsonb
language plpgsql set search_path = '' as $$
declare
  d date := (p_now at time zone 'America/Chicago')::date;
  n text := btrim(regexp_replace(coalesce(p_name,''), '\s+', ' ', 'g'));
begin
  if p_device is null or char_length(n) not between 1 and 40 or p_party is null or p_party not between 1 and 9 then
    raise exception 'invalid response';
  end if;
  perform minyan.prepare(p_now);
  if exists (select 1 from minyan.decisions where day = d and not was_on) then
    return minyan.state(p_device, p_now) || '{"status":"closed"}';
  end if;
  if exists (select 1 from minyan.responses where day = d and lower(name) = lower(n) and device <> p_device) then
    if not coalesce(p_claim, false) then
      return minyan.state(p_device, p_now) || '{"status":"name_taken"}';
    end if;
    delete from minyan.responses where day = d and device = p_device;
    update minyan.responses set device = p_device where day = d and lower(name) = lower(n);
  end if;
  if (select count(*) from minyan.responses where day = d) >= 150 then
    raise exception 'list is full';
  end if;
  insert into minyan.responses(day, device, name, party) values (d, p_device, n, p_party)
  on conflict (day, device) do update set name = excluded.name, party = excluded.party;
  return minyan.state(p_device, p_now);
end $$;

create function minyan.leave_day(p_device uuid, p_now timestamptz) returns jsonb
language plpgsql set search_path = '' as $$
begin
  perform minyan.prepare(p_now);
  delete from minyan.responses where day = (p_now at time zone 'America/Chicago')::date and device = p_device;
  return minyan.state(p_device, p_now);
end $$;

revoke all on all functions in schema minyan from public;

-- The only three things the website can call.
create function public.minyan_today(p_device uuid) returns jsonb
language sql stable security definer set search_path = '' as $$ select minyan.state(p_device, now()) $$;
create function public.minyan_join(p_device uuid, p_name text, p_party int, p_claim boolean default false) returns jsonb
language sql security definer set search_path = '' as $$ select minyan.join_day(p_device, p_name, p_party, p_claim, now()) $$;
create function public.minyan_leave(p_device uuid) returns jsonb
language sql security definer set search_path = '' as $$ select minyan.leave_day(p_device, now()) $$;
grant execute on function public.minyan_today(uuid), public.minyan_join(uuid,text,int,boolean), public.minyan_leave(uuid) to anon, authenticated;

-- Wipe the old day just after midnight Central (05:00 or 06:00 UTC, by season).
select cron.schedule('minyan-clear-old-days', '1 5,6 * * *',
  $$delete from minyan.responses where day < (now() at time zone 'America/Chicago')::date;
    delete from minyan.decisions where day < (now() at time zone 'America/Chicago')::date$$);
