-- Runs Monday through Thursday, except the dates in days_off.
create table minyan.days_off (day date primary key, label text not null);
alter table minyan.days_off enable row level security;
insert into minyan.days_off (day, label) values
  ('2027-04-22', 'Pesach'),
  ('2027-04-28', 'Pesach'),
  ('2027-04-29', 'Pesach'),
  ('2027-05-31', 'Memorial Day'),
  ('2027-07-05', 'Independence Day'),
  ('2027-09-06', 'Labor Day'),
  ('2027-10-11', 'Yom Kippur'),
  ('2027-11-25', 'Thanksgiving'),
  ('2028-04-11', 'Pesach'),
  ('2028-04-12', 'Pesach'),
  ('2028-04-17', 'Pesach'),
  ('2028-04-18', 'Pesach'),
  ('2028-05-29', 'Memorial Day'),
  ('2028-05-31', 'Shavuos'),
  ('2028-06-01', 'Shavuos'),
  ('2028-07-04', 'Independence Day'),
  ('2028-09-04', 'Labor Day'),
  ('2028-09-21', 'Rosh Hashanah'),
  ('2028-10-05', 'Sukkos'),
  ('2028-10-12', 'Shemini Atzeres'),
  ('2028-11-23', 'Thanksgiving'),
  ('2028-12-25', 'Christmas Day'),
  ('2029-01-01', 'New Year''s Day'),
  ('2029-05-21', 'Shavuos'),
  ('2029-05-28', 'Memorial Day'),
  ('2029-07-04', 'Independence Day'),
  ('2029-09-03', 'Labor Day'),
  ('2029-09-10', 'Rosh Hashanah'),
  ('2029-09-11', 'Rosh Hashanah'),
  ('2029-09-19', 'Yom Kippur'),
  ('2029-09-24', 'Sukkos'),
  ('2029-09-25', 'Sukkos'),
  ('2029-10-01', 'Shemini Atzeres'),
  ('2029-10-02', 'Simchas Torah'),
  ('2029-11-22', 'Thanksgiving'),
  ('2029-12-25', 'Christmas Day'),
  ('2030-01-01', 'New Year''s Day'),
  ('2030-04-18', 'Pesach'),
  ('2030-04-24', 'Pesach'),
  ('2030-04-25', 'Pesach'),
  ('2030-05-27', 'Memorial Day'),
  ('2030-07-04', 'Independence Day'),
  ('2030-09-02', 'Labor Day'),
  ('2030-10-07', 'Yom Kippur'),
  ('2030-11-28', 'Thanksgiving'),
  ('2030-12-25', 'Christmas Day'),
  ('2031-01-01', 'New Year''s Day'),
  ('2031-04-08', 'Pesach'),
  ('2031-04-09', 'Pesach'),
  ('2031-04-14', 'Pesach'),
  ('2031-04-15', 'Pesach'),
  ('2031-05-26', 'Memorial Day'),
  ('2031-05-28', 'Shavuos'),
  ('2031-05-29', 'Shavuos'),
  ('2031-09-01', 'Labor Day'),
  ('2031-09-18', 'Rosh Hashanah'),
  ('2031-10-02', 'Sukkos'),
  ('2031-10-09', 'Shemini Atzeres'),
  ('2031-11-27', 'Thanksgiving'),
  ('2031-12-25', 'Christmas Day')
;

create function minyan.runs(p_day date) returns boolean
language sql stable set search_path = '' as $$
  select extract(isodow from p_day) between 1 and 4
     and not exists (select 1 from minyan.days_off where day = p_day)
$$;
revoke all on function minyan.runs(date) from public;

create or replace function minyan.state(p_device uuid, p_now timestamptz) returns jsonb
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
    'runs',minyan.runs(t::date),
    'holiday',(select label from minyan.days_off where day = t::date),
    'next_day',(select min(t::date + i) from generate_series(1, 60) i where minyan.runs(t::date + i)),
    'people',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'party',party,'mine',device = p_device) order by created_at),'[]'::jsonb)
              from minyan.responses where day = t::date));
end $$;

create or replace function minyan.join_day(p_device uuid, p_name text, p_party int, p_claim boolean, p_now timestamptz) returns jsonb
language plpgsql set search_path = '' as $$
declare
  d date := (p_now at time zone 'America/Chicago')::date;
  n text := btrim(regexp_replace(coalesce(p_name,''), '\s+', ' ', 'g'));
begin
  if p_device is null or char_length(n) not between 1 and 40 or p_party is null or p_party not between 1 and 9 then
    raise exception 'invalid response';
  end if;
  perform minyan.prepare(p_now);
  if not minyan.runs(d) or exists (select 1 from minyan.decisions where day = d and not was_on) then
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
