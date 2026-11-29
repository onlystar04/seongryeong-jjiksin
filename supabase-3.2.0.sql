begin;

create schema if not exists seongryeong_private;
revoke all on schema seongryeong_private from public, anon, authenticated;

create table seongryeong_private.players (
  user_id uuid primary key,
  nickname text not null,
  last_started timestamptz
);
create table seongryeong_private.attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  nickname text not null,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  used_drug boolean not null default false,
  excluded boolean,
  correct boolean[]
);
create table public.best_scores (
  user_id uuid primary key,
  nickname text not null,
  score integer not null check (score between 0 and 100),
  first_achieved_at timestamptz not null
);
create table public.hall_of_fame (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  nickname text not null,
  message text not null check (char_length(message) <= 60),
  achieved_at timestamptz not null
);
create index best_scores_rank on public.best_scores (score desc, first_achieved_at, user_id);
create index hall_of_fame_recent on public.hall_of_fame (achieved_at desc, id);
alter table public.best_scores enable row level security;
alter table public.hall_of_fame enable row level security;
revoke all on public.best_scores, public.hall_of_fame from public, anon, authenticated;
grant select on public.best_scores, public.hall_of_fame to anon, authenticated;
create policy board_read on public.best_scores for select to anon, authenticated using (true);
create policy hall_read on public.hall_of_fame for select to anon, authenticated using (true);

create function seongryeong_private.clean_public_text(p_value text, p_min integer, p_max integer)
returns text language plpgsql set search_path = '' as $$
declare
  cleaned text := btrim(coalesce(p_value, ''));
  flattened text := lower(regexp_replace(normalize(cleaned, NFKC), '[[:space:][:punct:]0-9]+', '', 'g'));
begin
  if char_length(cleaned) not between p_min and p_max
    or cleaned ~ '[[:cntrl:]]'
    or cleaned ~* '(https?://|www\.|[^[:space:]]+@[^[:space:]]+\.[[:alpha:]]{2,}|[0-9][0-9 ()+-]{6,}[0-9])'
    or flattened ~ '(시발|씨발|ㅅㅂ|병신|ㅂㅅ|개새|좆|존나|fuck|shit|bitch|섹스|sex|느금|니애미|애미)'
  then raise exception 'invalid public text'; end if;
  return cleaned;
end;
$$;

create function public.set_nickname(p_nickname text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'sign-in required'; end if;
  insert into seongryeong_private.players (user_id, nickname)
    values (auth.uid(), seongryeong_private.clean_public_text(p_nickname, 2, 12))
    on conflict (user_id) do update set nickname = excluded.nickname;
end;
$$;

create function public.start_attempt()
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  player_name text;
  attempt_id uuid;
begin
  update seongryeong_private.players set last_started = now()
    where user_id = auth.uid() and (last_started is null or last_started <= now() - interval '8 seconds')
    returning nickname into player_name;
  if not found then raise exception 'player unavailable or attempt started too recently'; end if;
  insert into seongryeong_private.attempts (user_id, nickname)
    values (auth.uid(), player_name) returning id into attempt_id;
  return attempt_id;
end;
$$;

create function public.mark_drug(p_attempt uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update seongryeong_private.attempts set used_drug = true
    where id = p_attempt and user_id = auth.uid() and finished_at is null;
  if not found then raise exception 'attempt unavailable'; end if;
end;
$$;

create function public.finish_attempt(p_attempt uuid, p_blank boolean, p_drug boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  attempt seongryeong_private.attempts%rowtype;
  tier double precision;
  chance double precision;
  graded boolean[];
  points integer;
  eligible boolean;
begin
  select * into attempt from seongryeong_private.attempts
    where id = p_attempt and user_id = auth.uid() for update;
  if not found then raise exception 'attempt unavailable'; end if;
  if attempt.finished_at is not null then
    return jsonb_build_object('correct', attempt.correct, 'eligible', not attempt.excluded);
  end if;
  if attempt.started_at > now() - interval '3 seconds' then raise exception 'attempt too short'; end if;
  if attempt.started_at < now() - interval '1 day' then raise exception 'attempt expired'; end if;

  eligible := not (coalesce(p_blank, true) or coalesce(p_drug, true) or attempt.used_drug);
  tier := random();
  chance := case when tier < 0.65 then 0.35 when tier < 0.92 then 0.65 else 0.90 end;
  select array_agg(case when coalesce(p_blank, true) then false
    when coalesce(p_drug, true) or attempt.used_drug then true else random() < chance end order by question)
    into graded from generate_series(1, 20) question;
  update seongryeong_private.attempts set finished_at = now(), correct = graded,
    excluded = not eligible where id = p_attempt;

  if eligible then
    select count(*) * 5 into points from unnest(graded) granted(correct) where correct;
    insert into public.best_scores values (attempt.user_id, attempt.nickname, points, now())
      on conflict (user_id) do update set nickname = excluded.nickname, score = excluded.score,
        first_achieved_at = excluded.first_achieved_at where best_scores.score < excluded.score;
  end if;
  return jsonb_build_object('correct', graded, 'eligible', eligible);
end;
$$;

create function public.set_hall_message(p_attempt uuid, p_message text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.hall_of_fame (id, user_id, nickname, message, achieved_at)
    select id, user_id, nickname, seongryeong_private.clean_public_text(p_message, 1, 60), finished_at
      from seongryeong_private.attempts
      where id = p_attempt and user_id = auth.uid() and excluded is false
        and correct = array_fill(true, array[20])
    on conflict (id) do update set message = excluded.message;
  if not found then raise exception 'perfect score required'; end if;
end;
$$;

revoke all on function public.set_nickname(text), public.start_attempt(),
  public.mark_drug(uuid), public.finish_attempt(uuid, boolean, boolean), public.set_hall_message(uuid, text) from public, anon, authenticated;
grant execute on function public.set_nickname(text), public.start_attempt(),
  public.mark_drug(uuid), public.finish_attempt(uuid, boolean, boolean), public.set_hall_message(uuid, text) to authenticated;

alter publication supabase_realtime add table public.best_scores, public.hall_of_fame;
commit;

