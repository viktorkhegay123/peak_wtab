-- Штаб FLL: администратор сайта видит все команды (только просмотр). Администратор один.
-- Запускать после schema.sql. Файл можно запускать повторно.
--
-- 1. Ниже, в строке admin_email, впишите почту, с которой вы входите в Штаб.
-- 2. Вставьте весь файл в Supabase → SQL Editor и нажмите Run.
-- Если что-то не так, не сохранится ничего: всё выполняется одной операцией.

begin;

-- Права привязаны к аккаунту, а не к почте: чужой человек не получит их,
-- зарегистрировавшись с похожим адресом. Политик нет, поэтому с сайта список не прочитать и не изменить.
create table if not exists site_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table site_admins enable row level security;
revoke all on table site_admins from anon, authenticated;

do $$
declare
  admin_email constant text := 'ВПИШИТЕ_СВОЮ_ПОЧТУ';
  u uuid;
begin
  select id into u from auth.users
    where lower(email) = lower(btrim(admin_email)) and email_confirmed_at is not null;
  if u is null then
    raise exception 'Подтверждённого аккаунта с почтой «%» нет. Впишите в admin_email почту, с которой вы входите в Штаб.', admin_email;
  end if;
  delete from site_admins where user_id <> u;   -- администратор только один
  insert into site_admins (user_id) values (u) on conflict do nothing;
end $$;

create or replace function is_site_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from site_admins where user_id = auth.uid()) $$;

-- список команд с цифрами
create or replace function admin_teams() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_site_admin() then raise exception 'admin_only'; end if;
  return (
    select coalesce(jsonb_agg(x.j order by x.last_at desc), '[]'::jsonb) from (
      select greatest(t.created_at, max(k.updated_at)) as last_at,
        jsonb_build_object(
          'id', t.id, 'name', t.name, 'created_at', t.created_at,
          'last_at', greatest(t.created_at, max(k.updated_at)),
          'captain', min(k.data->>'name') filter (where k.coll = 'members' and k.data->>'role' = 'cap'),
          'members', count(*) filter (where k.coll = 'members'),
          'todo',    count(*) filter (where k.coll = 'tasks' and coalesce(s.data->>'status', 'todo') = 'todo'),
          'doing',   count(*) filter (where k.coll = 'tasks' and s.data->>'status' = 'doing'),
          'review',  count(*) filter (where k.coll = 'tasks' and s.data->>'status' = 'review'),
          'done',    count(*) filter (where k.coll = 'tasks' and s.data->>'status' = 'done'),
          'runs',    count(*) filter (where k.coll = 'runs'),
          'best',    max(case when k.coll = 'runs' and jsonb_typeof(k.data->'score') = 'number'
                              then (k.data->>'score')::numeric end),
          'cv',      count(*) filter (where k.coll = 'cv')
        ) as j
      from teams t
      left join kv k on k.team = t.id
      left join kv s on k.coll = 'tasks' and s.team = k.team and s.coll = 'tstatus' and s.id = k.id
      group by t.id
    ) x
  );
end $$;

-- одна команда: участники, задачи, последние 30 заездов.
-- Почты, видео и тексты Core Values сюда намеренно не попадают.
create or replace function admin_team(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_site_admin() then raise exception 'admin_only'; end if;
  return (
    select jsonb_build_object(
      'id', t.id, 'name', t.name,
      'members', (select coalesce(jsonb_agg(jsonb_build_object(
            'id', k.id, 'name', k.data->>'name', 'role', k.data->>'role')), '[]'::jsonb)
          from kv k where k.team = t.id and k.coll = 'members'),
      'tasks', (select coalesce(jsonb_agg(jsonb_build_object(
            'id', k.id, 'title', k.data->>'title', 'cat', k.data->>'cat', 'due', k.data->>'due',
            'by', k.data->>'by', 'createdAt', k.data->'createdAt',
            'status', coalesce(s.data->>'status', 'todo'), 'owner', s.data->>'owner', 'ownerId', s.data->>'ownerId',
            'ownerRole', s.data->>'ownerRole', 'checkedBy', s.data->>'checkedBy', 'checkedTs', s.data->'checkedTs')), '[]'::jsonb)
          from kv k left join kv s on s.team = k.team and s.coll = 'tstatus' and s.id = k.id
          where k.team = t.id and k.coll = 'tasks'),
      'runs', (select coalesce(jsonb_agg(r.j), '[]'::jsonb) from (
          select jsonb_build_object('ts', k.data->'ts', 'score', k.data->'score', 'note', k.data->>'note') as j
          from kv k where k.team = t.id and k.coll = 'runs'
            and jsonb_typeof(k.data->'ts') = 'number' and jsonb_typeof(k.data->'score') = 'number'
          order by (k.data->>'ts')::numeric desc limit 30) r)
    ) from teams t where t.id = p_team
  );
end $$;

revoke all on function is_site_admin() from public, anon;
revoke all on function admin_teams() from public, anon;
revoke all on function admin_team(uuid) from public, anon;
grant execute on function is_site_admin(), admin_teams(), admin_team(uuid) to authenticated;

-- Проверка: обычный аккаунт должен получить отказ, администратор — список.
-- Если это не так, выполнение остановится и изменения не сохранятся.
do $$
declare a uuid; refused int := 0; n int;
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', jsonb_build_object('sub', gen_random_uuid(), 'role', 'authenticated')::text, true);
  begin perform admin_teams(); exception when raise_exception then refused := refused + 1; end;
  begin perform admin_team(gen_random_uuid()); exception when raise_exception then refused := refused + 1; end;
  if refused <> 2 then raise exception 'Проверка не пройдена: обычный аккаунт видит чужие команды'; end if;

  if (select count(*) from site_admins) <> 1 then raise exception 'Проверка не пройдена: администратор должен быть один'; end if;
  select user_id into a from site_admins;
  perform set_config('request.jwt.claims', jsonb_build_object('sub', a, 'role', 'authenticated')::text, true);
  n := jsonb_array_length(admin_teams());
  if n <> (select count(*) from teams) then raise exception 'Проверка не пройдена: администратор видит не все команды'; end if;
  perform admin_team(id) from teams;
  perform set_config('request.jwt.claims', '', true);
end $$;

commit;

-- Покажется после запуска: кто администратор и сколько команд в базе.
select u.email as admin, (select count(*) from teams) as teams
from site_admins a join auth.users u on u.id = a.user_id;

-- Убрать администратора:
-- delete from site_admins where user_id = (select id from auth.users where email = 'почта');
