-- ============================================================================
-- 60_paper_exams.sql -- Sheetwise bubble-sheet paper exams for International
-- Trade. Port of the Macroeconomics ma_17 (itself a port of Intro Micro
-- im_71/77/78/80), re-keyed to the it_* schema:
--
--   * A "paper exam" here is an it_offline_exams row (name + midterm/final
--     bucket) -- the thing the gradebook already averages. Sheetwise writes
--     each student's percent straight into it_offline_scores, so the
--     gradebook, analytics and the student's grade card need no change.
--   * Questions come from any existing it_exams row (its item list or its
--     random recipe). That exam does not have to be published.
--   * Staff test = it_can_grade(course) (owner, admin, or a TA with grade /
--     edit rights).
--   * it_paper_keys(): answer keys for the bank items on a paper exam, for
--     course graders only. The keys table itself stays service-role-only.
--
-- Additive only and idempotent: creates new it_paper_* tables, functions and
-- two storage policies on the shared private bucket paper-scans. No existing
-- it_* table, policy or function is altered.
-- Rollback: drop the it_paper_* tables/functions and the it_sw_scans_* policies.
-- ============================================================================

create or replace function public.it_try_uuid(p text) returns uuid
language plpgsql immutable as $$
begin return p::uuid; exception when others then return null; end $$;

-- staff test used by every paper policy (SECURITY DEFINER: no RLS recursion).
-- Takes text because storage paths hand it a folder name.
create or replace function public.it_paper_is_staff(p_course text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.it_try_uuid(p_course) is not null
                  and public.it_can_grade(public.it_try_uuid(p_course)), false)
$$;

-- 1) sheets ------------------------------------------------------------------
create table if not exists public.it_paper_sheet (
  id             uuid primary key default gen_random_uuid(),
  code           text not null unique,
  exam_id        uuid not null references public.it_offline_exams(id) on delete cascade,
  course_id      uuid not null,
  student_id     text,
  student_label  text,
  items          jsonb not null,
  page_count     int  not null default 1,
  layout_version text,
  status         text not null default 'printed' check (status in ('printed','scanned','graded','void')),
  answers        jsonb, per_item jsonb, score numeric, max_score numeric,
  graded_at      timestamptz, graded_by text,
  created_by     text default (auth.uid())::text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  review jsonb, scan_paths text[], released_at timestamptz
);
create index if not exists it_paper_sheet_exam_idx on public.it_paper_sheet(exam_id);
create unique index if not exists it_paper_sheet_one_live on public.it_paper_sheet(exam_id, student_id)
  where student_id is not null and status <> 'void';

create or replace function public.it_paper_sheet_touch() returns trigger
language plpgsql as $$ begin new.updated_at := now(); return new; end $$;
drop trigger if exists it_paper_sheet_touch on public.it_paper_sheet;
create trigger it_paper_sheet_touch before update on public.it_paper_sheet
  for each row execute function public.it_paper_sheet_touch();

-- 2) release settings, audit log, regrade requests, per-exam settings ---------
create table if not exists public.it_paper_release (
  exam_id        uuid primary key references public.it_offline_exams(id) on delete cascade,
  course_id      uuid not null,
  mode           text not null default 'answers' check (mode in ('score','answers','missed','questions')),
  opens_at timestamptz, closes_at timestamptz, regrade_until timestamptz,
  watermark      boolean not null default true,
  exposed_items  jsonb, released_at timestamptz, released_by text,
  updated_at     timestamptz not null default now()
);

create table if not exists public.it_paper_change (
  id          bigserial primary key,
  sheet_id    uuid not null references public.it_paper_sheet(id) on delete cascade,
  exam_id     uuid not null,
  course_id   uuid not null,
  q           text not null,
  old_value   text, new_value text, old_score numeric, new_score numeric, note text,
  source      text not null default 'edit' check (source in ('edit','regrade')),
  changed_by  text default (auth.uid())::text,
  changed_at  timestamptz not null default now()
);
create index if not exists it_paper_change_sheet_idx on public.it_paper_change(sheet_id);

create table if not exists public.it_paper_regrade (
  id           uuid primary key default gen_random_uuid(),
  sheet_id     uuid not null references public.it_paper_sheet(id) on delete cascade,
  exam_id      uuid not null,
  course_id    uuid not null,
  student_id   text not null,
  q            text not null,
  reason       text not null check (char_length(reason) between 5 and 1000),
  status       text not null default 'open' check (status in ('open','accepted','declined','withdrawn')),
  reply text, resolved_by text, resolved_at timestamptz,
  created_at   timestamptz not null default now()
);
create index if not exists it_paper_regrade_exam_idx on public.it_paper_regrade(exam_id, status);

create table if not exists public.it_paper_setting (
  exam_id        uuid primary key references public.it_offline_exams(id) on delete cascade,
  course_id      uuid not null,
  student_print  boolean not null default true,
  updated_by     text default (auth.uid())::text,
  updated_at     timestamptz not null default now()
);

alter table public.it_paper_sheet   enable row level security;
alter table public.it_paper_release enable row level security;
alter table public.it_paper_change  enable row level security;
alter table public.it_paper_regrade enable row level security;
alter table public.it_paper_setting enable row level security;
drop policy if exists it_paper_sheet_staff   on public.it_paper_sheet;
create policy it_paper_sheet_staff   on public.it_paper_sheet   for all to authenticated
  using (public.it_paper_is_staff(course_id::text)) with check (public.it_paper_is_staff(course_id::text));
drop policy if exists it_paper_release_staff on public.it_paper_release;
create policy it_paper_release_staff on public.it_paper_release for all to authenticated
  using (public.it_paper_is_staff(course_id::text)) with check (public.it_paper_is_staff(course_id::text));
drop policy if exists it_paper_change_staff  on public.it_paper_change;
create policy it_paper_change_staff  on public.it_paper_change  for all to authenticated
  using (public.it_paper_is_staff(course_id::text)) with check (public.it_paper_is_staff(course_id::text));
drop policy if exists it_paper_regrade_staff on public.it_paper_regrade;
create policy it_paper_regrade_staff on public.it_paper_regrade for all to authenticated
  using (public.it_paper_is_staff(course_id::text)) with check (public.it_paper_is_staff(course_id::text));
drop policy if exists it_paper_regrade_own on public.it_paper_regrade;
create policy it_paper_regrade_own on public.it_paper_regrade for select to authenticated
  using (student_id = (auth.uid())::text);
drop policy if exists it_paper_setting_staff on public.it_paper_setting;
create policy it_paper_setting_staff on public.it_paper_setting for all to authenticated
  using (public.it_paper_is_staff(course_id::text)) with check (public.it_paper_is_staff(course_id::text));

grant select, insert, update, delete on public.it_paper_sheet, public.it_paper_release to authenticated;
grant select, insert on public.it_paper_change to authenticated;
grant usage, select on sequence public.it_paper_change_id_seq to authenticated;
grant select, insert, update on public.it_paper_regrade to authenticated;
grant select, insert, update on public.it_paper_setting to authenticated;

-- 3) answer keys for graders --------------------------------------------------
create or replace function public.it_paper_keys(p_course uuid, p_items bigint[])
returns table (item_id bigint, correct_option int, answer_expr text, params_spec jsonb, tolerance numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.it_can_grade(p_course) then raise exception 'not permitted'; end if;
  return query
    select k.item_id, k.correct_option::int, k.answer_expr::text, k.params_spec::jsonb,
           nullif(k.tolerance::text, '')::numeric
      from public.it_assessment_item_keys k
     where k.item_id = any(p_items);
end $$;

-- 4) student RPCs (students never read the sheet table) -----------------------
create or replace function public.it_paper_release_open(p_exam text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.it_paper_release r
                  where r.exam_id::text = p_exam and r.released_at is not null
                    and (r.opens_at is null or r.opens_at <= now())
                    and (r.closes_at is null or r.closes_at > now()));
$$;

create or replace function public.it_paper_student_scan_ok(p_sheet text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.it_paper_sheet s
                  where s.id::text = p_sheet and s.student_id = (auth.uid())::text
                    and s.status = 'graded' and public.it_paper_release_open(s.exam_id::text));
$$;

create or replace function public.it_paper_my_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'sheet_id', s.id, 'exam_id', s.exam_id, 'exam_title', e.name, 'course_title', c.title,
      'score', s.score, 'max_score', s.max_score, 'mode', r.mode,
      'opens_at', r.opens_at, 'closes_at', r.closes_at, 'regrade_until', r.regrade_until,
      'is_open', public.it_paper_release_open(s.exam_id::text),
      'can_regrade', public.it_paper_release_open(s.exam_id::text) and r.mode <> 'score'
                      and r.regrade_until is not null and r.regrade_until > now(),
      'open_requests', (select count(*) from public.it_paper_regrade g where g.sheet_id = s.id and g.status = 'open')
    ) order by e.created_at), '[]'::jsonb)
  from public.it_paper_sheet s
  join public.it_paper_release r on r.exam_id = s.exam_id
  join public.it_offline_exams e on e.id = s.exam_id
  left join public.it_courses c on c.id = s.course_id
  where s.student_id = (auth.uid())::text and s.status = 'graded'
    and r.released_at is not null and (r.opens_at is null or r.opens_at <= now());
$$;

create or replace function public.it_paper_my_review(p_sheet uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s public.it_paper_sheet%rowtype;
  r public.it_paper_release%rowtype;
  v_items jsonb;
  v_title text;
begin
  select * into s from public.it_paper_sheet where id = p_sheet;
  if not found or s.student_id is distinct from (auth.uid())::text or s.status <> 'graded' then
    raise exception 'Not your exam';
  end if;
  select * into r from public.it_paper_release where exam_id = s.exam_id;
  if not found or r.released_at is null or not public.it_paper_release_open(s.exam_id::text) then
    raise exception 'Review is not open for this exam';
  end if;
  select name into v_title from public.it_offline_exams where id = s.exam_id;
  if r.mode = 'score' then
    v_items := null;
  elsif r.mode = 'answers' then
    select coalesce(jsonb_agg(e - 'prompt' - 'options' - 'figure' order by (e->>'q')::int), '[]'::jsonb) into v_items
      from jsonb_array_elements(coalesce(s.review->'items', '[]'::jsonb)) e;
  elsif r.mode = 'missed' then
    select coalesce(jsonb_agg(e order by (e->>'q')::int), '[]'::jsonb) into v_items
      from jsonb_array_elements(coalesce(s.review->'items', '[]'::jsonb)) e
     where coalesce((e->>'earned')::numeric, 0) < coalesce((e->>'points')::numeric, 0);
  else
    v_items := coalesce(s.review->'items', '[]'::jsonb);
  end if;
  return jsonb_build_object(
    'sheet_id', s.id, 'code', s.code, 'exam_title', v_title, 'score', s.score, 'max_score', s.max_score,
    'mode', r.mode, 'closes_at', r.closes_at, 'regrade_until', r.regrade_until, 'watermark', r.watermark,
    'can_regrade', r.mode <> 'score' and r.regrade_until is not null and r.regrade_until > now(),
    'email', coalesce(auth.jwt()->>'email', ''),
    'layout', s.review->'layout', 'versions', s.review->'versions', 'version', s.review->'version',
    'scan_paths', to_jsonb(s.scan_paths), 'items', v_items,
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'q', g.q, 'reason', g.reason, 'status', g.status,
                   'reply', g.reply, 'created_at', g.created_at, 'resolved_at', g.resolved_at) order by g.created_at), '[]'::jsonb)
                 from public.it_paper_regrade g where g.sheet_id = s.id));
end $$;

create or replace function public.it_paper_request_regrade(p_sheet uuid, p_q text, p_reason text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  s public.it_paper_sheet%rowtype;
  r public.it_paper_release%rowtype;
  v_id uuid;
begin
  select * into s from public.it_paper_sheet where id = p_sheet;
  if not found or s.student_id is distinct from (auth.uid())::text or s.status <> 'graded' then raise exception 'Not your exam'; end if;
  select * into r from public.it_paper_release where exam_id = s.exam_id;
  if not found or r.released_at is null or r.mode = 'score' or not public.it_paper_release_open(s.exam_id::text)
     or r.regrade_until is null or r.regrade_until <= now() then
    raise exception 'Regrade requests are closed for this exam';
  end if;
  if p_q is null or not exists (select 1 from jsonb_array_elements(coalesce(s.review->'items','[]'::jsonb)) e where e->>'q' = p_q) then
    raise exception 'Unknown question';
  end if;
  if char_length(coalesce(trim(p_reason), '')) < 5 then raise exception 'Please explain the problem (at least a few words)'; end if;
  if exists (select 1 from public.it_paper_regrade where sheet_id = s.id and q = p_q and status = 'open') then
    raise exception 'You already have an open request for this question';
  end if;
  if (select count(*) from public.it_paper_regrade where sheet_id = s.id and status <> 'withdrawn') >= 10 then
    raise exception 'Request limit reached for this exam (10)';
  end if;
  insert into public.it_paper_regrade(sheet_id, exam_id, course_id, student_id, q, reason)
    values (s.id, s.exam_id, s.course_id, s.student_id, p_q, left(trim(p_reason), 1000)) returning id into v_id;
  return jsonb_build_object('id', v_id, 'status', 'open');
end $$;

create or replace function public.it_paper_withdraw_regrade(p_id uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  update public.it_paper_regrade set status = 'withdrawn', resolved_at = now()
   where id = p_id and student_id = (auth.uid())::text and status = 'open';
  if not found then raise exception 'Nothing to withdraw'; end if;
  return jsonb_build_object('id', p_id, 'status', 'withdrawn');
end $$;

-- layout a student needs to print their own blank sheet: no item ids,
-- generator ids, seeds, points or answers
create or replace function public.it_paper_strip_layout(p_items jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select case
    when jsonb_typeof(p_items) = 'object' and p_items->>'mode' = 'versions' then
      jsonb_build_object(
        'mode', 'versions',
        'labels', coalesce(p_items->'labels', '[]'::jsonb),
        'versions', coalesce((
          select jsonb_agg(
                   coalesce((select jsonb_agg(jsonb_build_object('q', it->'q', 'kind', it->'kind', 'nopts', it->'nopts') order by o)
                               from jsonb_array_elements(vs) with ordinality t(it, o)), '[]'::jsonb)
                 order by vo)
            from jsonb_array_elements(p_items->'versions') with ordinality u(vs, vo)), '[]'::jsonb))
    when jsonb_typeof(p_items) = 'array' then
      coalesce((select jsonb_agg(jsonb_build_object('q', it->'q', 'kind', it->'kind', 'nopts', it->'nopts') order by o)
                  from jsonb_array_elements(p_items) with ordinality t(it, o)), '[]'::jsonb)
    else '[]'::jsonb
  end
$$;

create or replace function public.it_paper_my_sheets() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'sheet_id', s.id, 'exam_id', s.exam_id, 'exam_title', e.name, 'course_title', c.title,
      'code', s.code, 'student_label', s.student_label, 'page_count', s.page_count,
      'issued_at', s.created_at, 'items', public.it_paper_strip_layout(s.items)
    ) order by s.created_at desc), '[]'::jsonb)
  from public.it_paper_sheet s
  join public.it_offline_exams e on e.id = s.exam_id
  left join public.it_courses c on c.id = s.course_id
  left join public.it_paper_setting st on st.exam_id = s.exam_id
  where s.student_id = (auth.uid())::text
    and s.status = 'printed'
    and coalesce(st.student_print, true);
$$;

revoke all on function public.it_paper_keys(uuid, bigint[]) from public;
revoke all on function public.it_paper_my_list() from public;
revoke all on function public.it_paper_my_review(uuid) from public;
revoke all on function public.it_paper_request_regrade(uuid, text, text) from public;
revoke all on function public.it_paper_withdraw_regrade(uuid) from public;
revoke all on function public.it_paper_my_sheets() from public;
grant execute on function public.it_paper_is_staff(text), public.it_paper_release_open(text),
  public.it_paper_student_scan_ok(text), public.it_paper_my_list(), public.it_paper_my_review(uuid),
  public.it_paper_request_regrade(uuid, text, text), public.it_paper_withdraw_regrade(uuid),
  public.it_paper_my_sheets(), public.it_paper_strip_layout(jsonb), public.it_paper_keys(uuid, bigint[]) to authenticated;

-- 5) storage: scans in the shared private bucket ------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('paper-scans', 'paper-scans', false, 5242880, array['image/jpeg','image/png'])
on conflict (id) do nothing;

drop policy if exists it_sw_scans_staff on storage.objects;
create policy it_sw_scans_staff on storage.objects for all to authenticated
  using (bucket_id = 'paper-scans' and public.it_paper_is_staff((storage.foldername(name))[1]))
  with check (bucket_id = 'paper-scans' and public.it_paper_is_staff((storage.foldername(name))[1]));
drop policy if exists it_sw_scans_student on storage.objects;
create policy it_sw_scans_student on storage.objects for select to authenticated
  using (bucket_id = 'paper-scans' and public.it_paper_student_scan_ok((storage.foldername(name))[3]));

notify pgrst, 'reload schema';
