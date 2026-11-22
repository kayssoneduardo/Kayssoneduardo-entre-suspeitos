-- Keep completed match records when a room closes. Empty, never-played lobbies
-- can still be removed. The foreign key also protects all non-RPC cleanup paths.
alter table public.es_rooms drop constraint es_rooms_status_check,
  add constraint es_rooms_status_check check(status in ('lobby','discussion','voting','results','archived'));
alter table public.es_rounds drop constraint es_rounds_room_id_fkey,
  add constraint es_rounds_room_id_fkey foreign key(room_id) references public.es_rooms(id) on delete restrict;

CREATE OR REPLACE FUNCTION public.es_leave(p_room uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v uuid:=public.es_auth();r public.es_rooms%rowtype;newowner uuid;begin
 select * into r from public.es_rooms where id=p_room for update;
 update public.es_members set left_at=now(),ready=false where room_id=p_room and user_id=v;
 if r.status='lobby' then delete from public.es_members where room_id=p_room and user_id=v;end if;
 if r.owner_id=v then
 select user_id into newowner from public.es_members where room_id=p_room and left_at is null order by joined_at limit 1;
 if newowner is not null then update public.es_rooms set owner_id=newowner where id=p_room;
 elsif r.status='lobby' then
   if exists (select 1 from public.es_rounds where room_id=p_room) then
     update public.es_rooms set status='archived', phase_ends=null where id=p_room;
   else
     delete from public.es_rooms where id=p_room;
   end if;
 -- Sala em andamento: preserve a rodada e os dados da classificação até uma reconexão/encerramento.
 end if;
 end if;
end$function$;

CREATE OR REPLACE FUNCTION public.es_rejoin(p_room uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r public.es_rooms%rowtype;begin
 select * into r from public.es_rooms where id=p_room for update;
 if not found or not exists(select 1 from public.es_members where room_id=p_room and user_id=public.es_auth()) then raise exception 'Você não participou dessa sala';end if;
 if r.status in ('results','archived') or (r.status='voting' and now()>r.phase_ends) then raise exception 'Prazo de retorno encerrado';end if;
 update public.es_members set left_at=null,seen_at=now() where room_id=p_room and user_id=public.es_auth();
 return p_room;
end$function$;

CREATE OR REPLACE FUNCTION public.es_next(p_room uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin if not exists(select 1 from public.es_rooms where id=p_room and owner_id=public.es_auth() and status='results' for update) then raise exception 'Somente o anfitrião pode começar a próxima rodada';end if;
 delete from public.es_members where room_id=p_room and left_at is not null;
 update public.es_members set ready=false where room_id=p_room;
 update public.es_rooms set status='lobby',phase_ends=null where id=p_room;
end$function$;

create or replace function public.es_v74_stats()
returns jsonb language sql stable security definer set search_path='' as $stats$
with mine as (
  select res.*, rd.finished_at, rm.is_public,
    (select count(*) from unnest(v.targets) t where t=any(rd.impostor_ids)) as hits
  from public.es_results res
  join public.es_rounds rd on rd.id=res.round_id and rd.finished_at is not null
  join public.es_rooms rm on rm.id=rd.room_id
  left join public.es_votes v on v.round_id=rd.id and v.user_id=res.user_id
  where res.user_id=(select auth.uid())
), totals as (
  select coalesce(p.online_wins,0) + coalesce(p.private_wins,0) as wins,
    coalesce(p.online_losses,0) + coalesce(p.private_losses,0) as losses,
    coalesce(p.online_wins+p.online_losses,0) as public_games,
    coalesce(p.private_wins+p.private_losses,0) as private_games,
    coalesce(p.impostor_wins,0) as impostor_wins, coalesce(p.impostor_wins+p.impostor_losses,0) as impostor_games,
    coalesce(p.common_wins,0) as common_wins, coalesce(p.common_wins+p.common_losses,0) as common_games
  from (select auth.uid() as id) me left join public.es_profiles p on p.id=me.id
), votes as (
  select count(*) filter(where voted) as votes_cast,
    coalesce(sum(hits) filter(where not is_impostor),0) as correct_votes,
    coalesce(sum(votes_received),0) as votes_received from mine
), recent as (
  select round_id,finished_at,is_public,is_impostor,win,voted,votes_received,xp_earned,hits
  from mine order by finished_at desc, round_id desc limit 10
)
select to_jsonb(t) || to_jsonb(v) || jsonb_build_object(
  'games',t.wins+t.losses,
  'win_rate',coalesce(round(100.0*t.wins/nullif(t.wins+t.losses,0),1),0),
  'recent',coalesce((select jsonb_agg(to_jsonb(r) order by r.finished_at desc,r.round_id desc) from recent r),'[]'::jsonb)
) from totals t cross join votes v;
$stats$;

-- Only the inaugural quarter lost round detail. All affected accounts were created
-- within that quarter. Subtract later public games from their lifetime totals
-- so that recovering an old round never double-counts it.
create or replace function public.es_season_counts(p_start timestamptz, p_end timestamptz)
returns table(user_id uuid, games bigint, wins bigint, points bigint)
language sql stable security invoker set search_path='' as $counts$
with played as (
  select x.user_id, count(*) as games, count(*) filter (where x.win) as wins,
    count(*) filter (where x.voted) as ballots,
    coalesce(sum(x.ranking_delta) filter (where x.voted),0) as points
  from public.es_rounds r join public.es_rooms m on m.id=r.room_id and m.is_public
  join public.es_results x on x.round_id=r.id
  where r.finished_at >= p_start and r.finished_at < p_end
  group by x.user_id
), later as (
  select x.user_id, count(*) as games, count(*) filter (where x.win) as wins
  from public.es_rounds r join public.es_rooms m on m.id=r.room_id and m.is_public
  join public.es_results x on x.round_id=r.id
  where p_start=timestamptz '2026-10-01 00:00:00+00' and r.finished_at >= p_end
  group by x.user_id
), first_season as (
  select p.id, p.online_wins::bigint+p.online_losses-coalesce(l.games,0) as games,
    p.online_wins::bigint-coalesce(l.wins,0) as wins
  from public.es_profiles p left join later l on l.user_id=p.id
  where p_start=timestamptz '2026-10-01 00:00:00+00'
    and p.created_at >= p_start and p.created_at < p_end
    and p.online_wins+p.online_losses>0
)
select coalesce(x.user_id,f.id),coalesce(f.games,x.games),coalesce(f.wins,x.wins),coalesce(x.points,0)
from played x full join first_season f on f.id=x.user_id
-- A recorded win also proves the player voted, even where the room was deleted.
where coalesce(x.ballots,0)>0 or coalesce(f.wins,0)>0;
$counts$;
revoke all on function public.es_season_counts(timestamptz,timestamptz) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.es_v77_season_ranking()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  season_start timestamptz := date_trunc('quarter', now() at time zone 'UTC') at time zone 'UTC';
  season_end timestamptz := season_start + interval '3 months';
  leaders jsonb;
begin
 if (select auth.uid()) is null then raise exception 'Autenticação necessária'; end if;
 with scores as (
  select * from public.es_season_counts(season_start,season_end)
 ), placed as (
  select p.id,p.nickname,p.avatar_url,p.equipped_title,
   s.games,s.wins,s.points,
   dense_rank() over(order by s.points desc,s.wins desc)::integer as position
  from scores s join public.es_profiles p on p.id=s.user_id
 ), top50 as (
  select * from placed order by points desc,wins desc,nickname asc limit 50
 )
 select coalesce(jsonb_agg(jsonb_build_object(
  'id',id,'nickname',nickname,'avatar_url',avatar_url,
  'equipped_title',equipped_title,'games',games,'wins',wins,'points',points,
  'position',position) order by position,nickname),'[]'::jsonb)
 into leaders from top50;
 return jsonb_build_object('starts_at',season_start,'ends_at',season_end,
  'scoring','public_finished_voted_only','win_points',25,'loss_points',-25,
  'players',leaders);
end;
$function$;

CREATE OR REPLACE FUNCTION public.es_v77_season_history()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 uid uuid := (select auth.uid());
 current_quarter timestamptz := date_trunc('quarter', now() at time zone 'UTC') at time zone 'UTC';
 result jsonb;
begin
 if uid is null then raise exception 'Autenticação necessária'; end if;
 with periods as (
  select (current_quarter - (g.n * interval '3 months')) as starts_at,
   (current_quarter - ((g.n - 1) * interval '3 months')) as ends_at
  from generate_series(1,3) as g(n)
 ), scores as (
  select pr.starts_at,s.* from periods pr
  cross join lateral public.es_season_counts(pr.starts_at,pr.ends_at) s
 ), placed as (
  select s.*,dense_rank() over(partition by s.starts_at order by s.points desc,s.wins desc)::integer as position
  from scores s
 )
 select coalesce(jsonb_agg(
   jsonb_build_object(
    'starts_at',pr.starts_at,'ends_at',pr.ends_at,
    'champions',coalesce((
      select jsonb_agg(jsonb_build_object('position',z.position,'nickname',p.nickname,'id',p.id,'points',z.points)
       order by z.position,p.nickname)
      from placed z join public.es_profiles p on p.id=z.user_id
      where z.starts_at=pr.starts_at and z.position<=3
    ),'[]'::jsonb),
    'my_position',(select z.position from placed z where z.starts_at=pr.starts_at and z.user_id=uid),
    'my_points',(select z.points from placed z where z.starts_at=pr.starts_at and z.user_id=uid)
   ) order by pr.starts_at desc),'[]'::jsonb)
 into result from periods pr;
 return result;
end;
$function$;
