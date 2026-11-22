begin;
-- Regression exercise. Run in a transaction and roll it back.
do $verify$
declare
  users uuid[] := array[gen_random_uuid(),gen_random_uuid(),gen_random_uuid()];
  player uuid; rid uuid; invite_code text; stats jsonb; played bigint;
  public_room boolean; game_count integer:=0; i integer; round_key uuid;
  word_category text := (select category from public.es_words limit 1);
begin
  foreach player in array users loop
    insert into auth.users(id,email,raw_user_meta_data) values
      (player,player::text||'@example.invalid',jsonb_build_object('nickname','qa_'||left(player::text,12)));
  end loop;
  foreach public_room in array array[true,false] loop
    perform set_config('request.jwt.claim.sub',users[1]::text,true);
    rid:=public.es_create(public_room,3,1,array[word_category],'Misturado','both',false);
    select code into invite_code from public.es_rooms where id=rid;
    for i in 2..3 loop
      perform set_config('request.jwt.claim.sub',users[i]::text,true);
      perform public.es_join(rid,invite_code);
    end loop;
    foreach player in array users loop
      perform set_config('request.jwt.claim.sub',player::text,true);
      perform public.es_ready(rid,true);
    end loop;
    perform set_config('request.jwt.claim.sub',users[1]::text,true);
    perform public.es_start(rid);
    update public.es_rooms set phase_ends=now() where id=rid;
    perform public.es_begin_vote(rid);
    for i in 1..3 loop
      perform set_config('request.jwt.claim.sub',users[i]::text,true);
      perform public.es_vote(rid,array[users[(i%3)+1]]);
    end loop;
    if not public.es_finalize(rid) or not public.es_finalize(rid) then raise exception 'finalization failed'; end if;
    select id into strict round_key from public.es_rounds where room_id=rid and finished_at is not null;
    perform set_config('request.jwt.claim.sub',users[1]::text,true);
    perform public.es_next(rid);
    foreach player in array users loop
      perform set_config('request.jwt.claim.sub',player::text,true);
      perform public.es_leave(rid);
    end loop;
    perform public.es_leave(rid);
    if not exists(select 1 from public.es_rooms where id=rid and status='archived')
       or (select count(*) from public.es_results where round_id=round_key) <> 3
       or exists(select 1 from jsonb_array_elements(public.es_public_rooms()) z where z->>'id'=rid::text)
       then raise exception 'room closure did not preserve history or hide the room'; end if;
    begin
      delete from public.es_rooms where id=rid;
      raise exception 'rounds failed to protect room';
    exception when foreign_key_violation then null;
    end;
    game_count:=game_count+1;
    foreach player in array users loop
      perform set_config('request.jwt.claim.sub',player::text,true);
      stats:=public.es_v74_stats();
      if (stats->>'games')::int<>game_count or (stats->>'wins')::int+(stats->>'losses')::int<>game_count
          or (stats->>'public_games')::int<>1 or (stats->>'private_games')::int<>game_count-1
          or jsonb_array_length(stats->'recent')<>game_count then raise exception 'invalid personal count: %',stats; end if;
      select games into strict played from public.es_season_counts(
        date_trunc('quarter',now(),'UTC'), date_trunc('quarter',now(),'UTC')+interval '3 months'
      ) where user_id=player;
      if played<>1 then raise exception 'public ranking counted incorrectly'; end if;
    end loop;
  end loop;
  perform set_config('request.jwt.claim.sub',users[1]::text,true);
  -- Simulate a previously removed game whose lifetime counters survived.
  update public.es_profiles set online_wins=online_wins+1, common_wins=common_wins+1 where id=users[1];
  stats:=public.es_v74_stats();
  if (stats->>'games')::int<>3 or jsonb_array_length(stats->'recent')<>2 then
    raise exception 'lost details must neither lower the total nor create fictitious history';
  end if;
  rid:=public.es_create(true,3,1,array[word_category],'Misturado','both',false);
  perform public.es_leave(rid);
  if exists(select 1 from public.es_rooms where id=rid) then raise exception 'never-played lobby still exists'; end if;
end;
$verify$;
rollback;
