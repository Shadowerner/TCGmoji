-- TCGmoji — BACKEND SERVEUR FINAL SÉCURISÉ
--
-- À exécuter dans Supabase > SQL Editor.
--
-- Cette version remplace l'ancien save_collection() vulnérable et ajoute
-- les RPC réellement utilisées par le HTML :
--   get_secure_player_state()
--   start_secure_booster()
--   store_secure_booster()
--   reveal_secure_booster(uuid, integer)
--
-- Le navigateur ne choisit JAMAIS les cartes obtenues.
-- Le serveur choisit uniquement des IDs 1..3953, stocke la session,
-- contrôle le next_index, la collection, opened et le Gold.
-- Le navigateur ne fait que traduire l'ID reçu en emoji Unicode.
--
-- Probabilités normales : 55 / 28 / 12 / 4 / 1
-- Probabilités Gold     : 20 / 25 / 30 / 18 / 7
-- Gold : tous les 25 boosters + Gold accordé par admin.
-- Stock : maximum 10. Cooldown : 12 h. Sabliers : 1 h chacun.

begin;

create extension if not exists pgcrypto;

-- ============================================================
-- 1) Base joueur
-- ============================================================

alter table public.player_data
  add column if not exists gold_stored integer not null default 0;

-- Stock maximum 10. Un nouveau joueur commence avec 10 boosters, puis +1 booster toutes les 12 h jusqu'au maximum de 10.
alter table public.player_data alter column stored set default 10;

-- Les contraintes doivent être remplacées AVANT la migration des anciennes lignes,
-- sinon une ancienne limite à 2 bloque la mise à 10.
alter table public.player_data drop constraint if exists player_data_stored_limit;
alter table public.player_data drop constraint if exists player_data_hours_nonnegative;
alter table public.player_data drop constraint if exists player_data_gold_nonnegative;
alter table public.player_data drop constraint if exists player_data_opened_nonnegative;

alter table public.player_data
  add constraint player_data_stored_limit check (stored between 0 and 10),
  add constraint player_data_hours_nonnegative check (hours >= 0),
  add constraint player_data_gold_nonnegative check (gold_stored >= 0),
  add constraint player_data_opened_nonnegative check (opened >= 0);

update public.player_data
set stored=case when coalesce(opened,0)=0 then 2 else greatest(0,least(10,coalesce(stored,0))) end,
    hours=greatest(0,coalesce(hours,0)),
    gold_stored=greatest(0,coalesce(gold_stored,0)),
    opened=greatest(0,coalesce(opened,0)),
    inv=coalesce(inv,'{}'::jsonb),
    next_at=case when coalesce(opened,0)=0 and coalesce(next_at,0)<=0 then floor(extract(epoch from clock_timestamp())*1000)::bigint+43200000 else next_at end,
    updated_at=now();

-- Les anciens clients ne doivent plus écrire directement.
revoke all on table public.player_data from anon, authenticated;

-- ============================================================
-- 2) Création automatique d'un nouveau joueur
-- ============================================================

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  desired text;
  base_name text;
  n integer := 2;
begin
  desired := coalesce(new.raw_user_meta_data->>'username', new.raw_user_meta_data->>'name', '');
  desired := regexp_replace(desired,'[^[:alnum:]_-]','','g');
  desired := left(desired,20);
  if length(desired) < 3 then
    desired := 'joueur_' || left(replace(new.id::text,'-',''),8);
  end if;
  base_name := desired;
  while exists(select 1 from public.profiles where lower(username)=lower(desired)) loop
    desired := left(base_name,greatest(3,20-length(n::text))) || n::text;
    n := n + 1;
  end loop;

  insert into public.profiles(id,username,role,banned)
  values(new.id,desired,'user',false)
  on conflict(id) do nothing;

  insert into public.player_data(user_id,stored,next_at)
  values(new.id,2,floor(extract(epoch from clock_timestamp())*1000)::bigint+43200000)
  on conflict(user_id) do nothing;

  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ============================================================
-- 3) Sessions de boosters : autorité serveur
-- ============================================================

create table if not exists public.booster_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  cards integer[] not null,
  rarities text[] not null,
  is_gold boolean not null default false,
  next_index integer not null default 0,
  created_at timestamptz not null default now(),
  constraint booster_sessions_cards_len check (array_length(cards,1)=5),
  constraint booster_sessions_rarities_len check (array_length(rarities,1)=5),
  constraint booster_sessions_next_index check (next_index between 0 and 5),
  constraint booster_sessions_card_ids check (
    cards[1] between 1 and 3953 and
    cards[2] between 1 and 3953 and
    cards[3] between 1 and 3953 and
    cards[4] between 1 and 3953 and
    cards[5] between 1 and 3953
  ),
  constraint booster_sessions_distinct_cards check (
    cards[1]<>cards[2] and cards[1]<>cards[3] and cards[1]<>cards[4] and cards[1]<>cards[5] and
    cards[2]<>cards[3] and cards[2]<>cards[4] and cards[2]<>cards[5] and
    cards[3]<>cards[4] and cards[3]<>cards[5] and
    cards[4]<>cards[5]
  )
);

create index if not exists booster_sessions_user_idx
  on public.booster_sessions(user_id,created_at desc);

-- Une seule session ouverte par joueur.
create unique index if not exists booster_sessions_one_active
  on public.booster_sessions(user_id)
  where next_index < 5;

alter table public.booster_sessions enable row level security;
revoke all on table public.booster_sessions from anon, authenticated;

-- ============================================================
-- 4) Helpers serveur
-- ============================================================

create or replace function public._tcg_rarity(gold boolean)
returns text
language plpgsql
volatile
as $$
declare
  x integer := floor(random()*100)::integer;
begin
  if gold then
    return case
      when x < 20 then 'common'
      when x < 45 then 'uncommon'
      when x < 75 then 'rare'
      when x < 93 then 'epic'
      else 'legendary'
    end;
  end if;

  return case
    when x < 55 then 'common'
    when x < 83 then 'uncommon'
    when x < 95 then 'rare'
    when x < 99 then 'epic'
    else 'legendary'
  end;
end;
$$;

create or replace function public._tcg_rarity_beginner()
returns text
language plpgsql
volatile
as $$
declare x integer := floor(random()*100)::integer;
begin
  return case
    when x < 45 then 'common'
    when x < 75 then 'uncommon'
    when x < 90 then 'rare'
    when x < 97 then 'epic'
    else 'legendary'
  end;
end;
$$;

create or replace function public._tcg_rarity_label(r text)
returns text
language sql
immutable
as $$
  select case lower(coalesce(r,''))
    when 'common' then 'Commune'
    when 'uncommon' then 'Peu commune'
    when 'rare' then 'Rare'
    when 'epic' then 'Épique'
    when 'legendary' then 'Légendaire'
    else 'Commune'
  end;
$$;

-- Compte banni = aucune opération de jeu, même via l'API directe.
create or replace function public._tcg_user_allowed()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select auth.uid() is not null
     and not exists (select 1 from public.profiles where id=auth.uid() and coalesce(banned,false));
$$;

-- ============================================================
-- Connexion par pseudo
-- ============================================================
-- Le mot de passe reste vérifié par Supabase Auth. Cette fonction sert
-- uniquement à retrouver l'e-mail réel associé au pseudo avant signInWithPassword().
create or replace function public.username_login_email(p_username text)
returns jsonb
language plpgsql
security definer
set search_path = public, auth
stable
as $$
declare
  wanted text := lower(trim(coalesce(p_username,'')));
  mail text;
begin
  if wanted='' then
    return jsonb_build_object('ok',false,'message','Pseudo manquant.');
  end if;

  select u.email
    into mail
  from public.profiles p
  join auth.users u on u.id=p.id
  where lower(p.username)=wanted
  limit 1;

  if mail is null then
    return jsonb_build_object('ok',false,'message','Pseudo ou mot de passe incorrect.');
  end if;

  return jsonb_build_object('ok',true,'email',mail);
end;
$$;

revoke all on function public.username_login_email(text) from public;
grant execute on function public.username_login_email(text) to anon, authenticated;

-- ============================================================
-- 5) État serveur
-- ============================================================
-- Recharge automatique : +1 booster toutes les 12 h, stock maximum 10.
-- Si plusieurs périodes sont passées, plusieurs boosters sont rattrapés,
-- sans jamais dépasser le stock maximum.
create or replace function public._tcg_recharge_player(target_user uuid, now_ms bigint)
returns void
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  ticks bigint;
  new_stored integer;
  new_next bigint;
begin
  select * into p from public.player_data where user_id=target_user for update;
  if not found then return; end if;
  if coalesce(p.next_at,0)<=0 then
    if coalesce(p.opened,0)=0 and coalesce(p.stored,0)>=10 then
      update public.player_data
      set next_at=now_ms+43200000,updated_at=now()
      where user_id=target_user;
    end if;
    return;
  end if;
  if p.next_at>now_ms then return; end if;
  ticks:=floor((now_ms-p.next_at)/43200000)::bigint+1;
  new_stored:=least(10,coalesce(p.stored,0)+ticks::integer);
  new_next:=p.next_at+ticks*43200000;
  update public.player_data
  set stored=new_stored,next_at=new_next,updated_at=now()
  where user_id=target_user;
end;
$$;


create or replace function public.get_secure_player_state()
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  s public.booster_sessions;
  now_ms bigint := floor(extract(epoch from clock_timestamp())*1000)::bigint;
  r jsonb;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;

  select * into p
  from public.player_data
  where user_id=auth.uid()
  for update;

  if not found then
    insert into public.player_data(user_id)
    values(auth.uid())
    on conflict(user_id) do nothing;
    select * into p
    from public.player_data
    where user_id=auth.uid()
    for update;
  end if;

  perform public._tcg_recharge_player(auth.uid(),now_ms);
  select * into p from public.player_data where user_id=auth.uid() for update;

  r:=coalesce(p.reward,'{"day":0,"last":"","lock":0}'::jsonb);
  if coalesce((r->>'lock')::bigint,0)>0 and (r->>'lock')::bigint<=now_ms then
    r:='{"day":0,"last":"","lock":0}'::jsonb;
    update public.player_data
    set reward=r,updated_at=now()
    where user_id=auth.uid();
  end if;

  select * into s
  from public.booster_sessions
  where user_id=auth.uid() and next_index<5
  order by created_at desc
  limit 1;

  return jsonb_build_object(
    'ok',true,
    'server_now',now_ms,
    'next_at',coalesce(p.next_at,0),
    'stored',greatest(0,least(10,coalesce(p.stored,0))),
    'gold_stored',greatest(0,coalesce(p.gold_stored,0)),
    'hours',greatest(0,coalesce(p.hours,0)),
    'opened',greatest(0,coalesce(p.opened,0)),
    'inv',coalesce(p.inv,'{}'::jsonb),
    'reward',r,
    'active_session',case when s.id is null then null else jsonb_build_object(
      'id',s.id,
      'next_index',s.next_index,
      'is_gold',s.is_gold
    ) end
  );
end;
$$;

-- ============================================================
-- 6) Démarrage d'un booster
-- ============================================================

create or replace function public.start_secure_booster()
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  s public.booster_sessions;
  cards integer[];
  rarities text[];
  owned_ids integer[] := '{}';
  now_ms bigint := floor(extract(epoch from clock_timestamp())*1000)::bigint;
  is_gold_booster boolean;
  use_gold boolean := false;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;

  -- Verrou du joueur avant toute décision : empêche deux démarrages concurrents.
  select * into p
  from public.player_data
  where user_id=auth.uid()
  for update;

  if not found then
    insert into public.player_data(user_id)
    values(auth.uid())
    on conflict(user_id) do nothing;
    select * into p from public.player_data where user_id=auth.uid() for update;
  end if;

  perform public._tcg_recharge_player(auth.uid(),now_ms);
  select * into p from public.player_data where user_id=auth.uid() for update;

  -- Si le joueur avait fermé la page au milieu d'un booster,
  -- on reprend exactement la session serveur existante.
  select * into s
  from public.booster_sessions
  where user_id=auth.uid() and next_index<5
  order by created_at desc
  limit 1;

  if found then
    return jsonb_build_object(
      'ok',true,
      'server_now',now_ms,
      'session_id',s.id,
      'next_index',s.next_index,
      'is_gold',s.is_gold,
      'next_at',coalesce(p.next_at,0),
      'stored',coalesce(p.stored,0),
      'gold_stored',coalesce(p.gold_stored,0),
      'hours',coalesce(p.hours,0),
      'resumed',true
    );
  end if;

  if coalesce(p.gold_stored,0)>0 then
    use_gold:=true;
  elsif coalesce(p.stored,0)>0 then
    use_gold:=false;
  elsif coalesce(p.next_at,0)>now_ms then
    return jsonb_build_object(
      'ok',false,'server_now',now_ms,'next_at',p.next_at,
      'stored',p.stored,'gold_stored',coalesce(p.gold_stored,0),
      'hours',p.hours,'message','Le prochain booster n’est pas encore disponible.'
    );
  end if;

  -- Inventaire serveur -> IDs réellement possédés.
  select coalesce(array_agg(distinct split_part(k,'|',1)::integer),'{}'::integer[])
  into owned_ids
  from jsonb_object_keys(coalesce(p.inv,'{}'::jsonb)) k
  where split_part(k,'|',1) ~ '^[0-9]+$'
    and coalesce((p.inv->>k)::integer,0)>0;

  -- Le 25e, 50e, 75e... booster est Gold.
  is_gold_booster := ((coalesce(p.opened,0)+1) % 25 = 0) or use_gold;

  if is_gold_booster then
    select array_agg(x.id order by random())
    into cards
    from (
      select g.id
      from generate_series(1,3953) as g(id)
      where not (g.id = any(owned_ids))
      order by random()
      limit 5
    ) x;
  elsif coalesce(p.opened,0)<3 then
    -- Tout début : 3 cartes inédites garanties + 2 cartes aléatoires distinctes.
    with new3 as (
      select g.id from generate_series(1,3953) g(id)
      where not (g.id = any(owned_ids)) order by random() limit 3
    ), rand2 as (
      select g.id from generate_series(1,3953) g(id)
      where g.id not in (select id from new3)
      order by random() limit 2
    ), picks as (
      select id from new3 union all select id from rand2
    )
    select array_agg(id order by random()) into cards from picks;
  elsif coalesce(p.opened,0)<5 then
    -- Débutant : 2 cartes inédites garanties + 3 cartes aléatoires distinctes.
    with new2 as (
      select g.id from generate_series(1,3953) g(id)
      where not (g.id = any(owned_ids)) order by random() limit 2
    ), rand3 as (
      select g.id from generate_series(1,3953) g(id)
      where g.id not in (select id from new2)
      order by random() limit 3
    ), picks as (
      select id from new2 union all select id from rand3
    )
    select array_agg(id order by random()) into cards from picks;
  else
    select array_agg(x.id order by random())
    into cards
    from (
      select g.id
      from generate_series(1,3953) as g(id)
      order by random()
      limit 5
    ) x;
  end if;

  if cards is null or array_length(cards,1)<>5 then
    return jsonb_build_object('ok',false,'message','Impossible de préparer ce booster.');
  end if;

  if is_gold_booster then
    rarities:=array[
      public._tcg_rarity(true),public._tcg_rarity(true),public._tcg_rarity(true),
      public._tcg_rarity(true),public._tcg_rarity(true)
    ];
  elsif coalesce(p.opened,0)<5 then
    rarities:=array[
      public._tcg_rarity_beginner(),public._tcg_rarity_beginner(),public._tcg_rarity_beginner(),
      public._tcg_rarity_beginner(),public._tcg_rarity_beginner()
    ];
  else
    rarities:=array[
      public._tcg_rarity(false),public._tcg_rarity(false),public._tcg_rarity(false),
      public._tcg_rarity(false),public._tcg_rarity(false)
    ];
  end if;

  if use_gold then
    update public.player_data
    set gold_stored=gold_stored-1,updated_at=now()
    where user_id=auth.uid();
  elsif p.stored>0 then
    update public.player_data
    set stored=stored-1,updated_at=now()
    where user_id=auth.uid();
  else
    update public.player_data
    set next_at=now_ms+43200000,updated_at=now()
    where user_id=auth.uid();
  end if;

  insert into public.booster_sessions(user_id,cards,rarities,is_gold,next_index)
  values(auth.uid(),cards,rarities,is_gold_booster,0)
  returning * into s;

  select * into p from public.player_data where user_id=auth.uid();

  return jsonb_build_object(
    'ok',true,
    'server_now',now_ms,
    'session_id',s.id,
    'next_index',0,
    'is_gold',s.is_gold,
    'next_at',p.next_at,
    'stored',p.stored,
    'gold_stored',coalesce(p.gold_stored,0),
    'hours',p.hours,
    'resumed',false
  );
end;
$$;

-- ============================================================
-- 7) Stocker le booster prêt
-- ============================================================

create or replace function public.store_secure_booster()
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  now_ms bigint := floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;

  select * into p from public.player_data where user_id=auth.uid() for update;
  if not found then
    return jsonb_build_object('ok',false,'message','Données joueur introuvables.');
  end if;

  perform public._tcg_recharge_player(auth.uid(),now_ms);
  select * into p from public.player_data where user_id=auth.uid() for update;

  if exists(select 1 from public.booster_sessions where user_id=auth.uid() and next_index<5) then
    return jsonb_build_object('ok',false,'message','Termine d’abord le booster en cours.');
  end if;

  if coalesce(p.stored,0)>=10 then
    return jsonb_build_object('ok',false,'server_now',now_ms,'next_at',p.next_at,
      'stored',p.stored,'message','Le stock est plein (10/10).');
  end if;

  if coalesce(p.next_at,0)>now_ms then
    return jsonb_build_object('ok',false,'server_now',now_ms,'next_at',p.next_at,
      'stored',p.stored,'message','Le booster n’est pas encore prêt.');
  end if;

  update public.player_data
  set stored=least(10,stored+1),next_at=now_ms+43200000,updated_at=now()
  where user_id=auth.uid()
  returning * into p;

  return jsonb_build_object(
    'ok',true,'server_now',now_ms,'next_at',p.next_at,
    'stored',p.stored,'gold_stored',coalesce(p.gold_stored,0),'hours',p.hours
  );
end;
$$;

-- ============================================================
-- 8) Révélation d'une carte : serveur maître
-- ============================================================

create or replace function public.reveal_secure_booster(p_session uuid,p_index integer)
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  s public.booster_sessions;
  p public.player_data;
  card_id integer;
  rar text;
  now_ms bigint := floor(extract(epoch from clock_timestamp())*1000)::bigint;
  inv2 jsonb;
  inv_key text;
  current_count integer;
  is_new boolean;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;

  if p_session is null or p_index is null or p_index<0 or p_index>4 then
    return jsonb_build_object('ok',false,'message','Session ou index invalide.');
  end if;

  select * into s
  from public.booster_sessions
  where id=p_session and user_id=auth.uid()
  for update;

  if not found then
    return jsonb_build_object('ok',false,'message','Session de booster invalide.');
  end if;

  if p_index>s.next_index then
    return jsonb_build_object('ok',false,'message','Cette carte n’est pas encore disponible.');
  end if;

  card_id:=s.cards[p_index+1];
  rar:=s.rarities[p_index+1];
  inv_key:=card_id::text || '|' || rar;

  select * into p from public.player_data where user_id=auth.uid() for update;
  if not found then
    return jsonb_build_object('ok',false,'message','Données joueur introuvables.');
  end if;

  current_count:=coalesce((p.inv->>inv_key)::integer,0);
  is_new:=not exists (
    select 1
    from jsonb_object_keys(coalesce(p.inv,'{}'::jsonb)) k
    where split_part(k,'|',1)=card_id::text
      and coalesce((p.inv->>k)::integer,0)>0
  );

  -- Révélation déjà effectuée : on ne crédite rien une deuxième fois.
  if p_index < s.next_index then
    return jsonb_build_object(
      'ok',true,
      'server_now',now_ms,
      'card',jsonb_build_object(
        'num',card_id,
        'r',public._tcg_rarity_label(rar),
        'cls',rar,
        'isNew',is_new
      ),
      'next_index',s.next_index,
      'opened',p.opened,
      'inv',coalesce(p.inv,'{}'::jsonb)
    );
  end if;

  -- p_index doit être exactement la prochaine carte.
  if p_index<>s.next_index then
    return jsonb_build_object('ok',false,'message','Progression de session invalide.');
  end if;

  inv2:=jsonb_set(
    coalesce(p.inv,'{}'::jsonb),
    array[inv_key],
    to_jsonb(current_count+1),
    true
  );

  update public.player_data
  set inv=inv2,
      opened=case when p_index=4 then opened+1 else opened end,
      updated_at=now()
  where user_id=auth.uid()
  returning * into p;

  if p_index=4 then
    update public.booster_sessions
    set next_index=5
    where id=s.id;
  else
    update public.booster_sessions
    set next_index=next_index+1
    where id=s.id;
  end if;

  return jsonb_build_object(
    'ok',true,
    'server_now',now_ms,
    'card',jsonb_build_object(
      'num',card_id,
      'r',public._tcg_rarity_label(rar),
      'cls',rar,
      'isNew',is_new
    ),
    'next_index',case when p_index=4 then 5 else p_index+1 end,
    'opened',p.opened,
    'inv',coalesce(p.inv,'{}'::jsonb)
  );
end;
$$;

-- ============================================================
-- 9) Sabliers
-- ============================================================

create or replace function public.use_hourglasses(amount integer)
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  now_ms bigint := floor(extract(epoch from clock_timestamp())*1000)::bigint;
  use_count integer;
  remaining bigint;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;
  if amount is null or amount<1 or amount>24 then
    return jsonb_build_object('ok',false,'server_now',now_ms,'message','Maximum : 24 sabliers à la fois.');
  end if;

  select * into p from public.player_data where user_id=auth.uid() for update;
  if not found then
    return jsonb_build_object('ok',false,'server_now',now_ms,'message','Données joueur introuvables.');
  end if;
  if p.hours<amount then
    return jsonb_build_object('ok',false,'server_now',now_ms,'message','Pas assez de sabliers.');
  end if;
  if coalesce(p.next_at,0)<=now_ms then
    return jsonb_build_object('ok',false,'server_now',now_ms,'message','Le booster est déjà prêt.');
  end if;

  remaining:=p.next_at-now_ms;
  use_count:=least(amount,ceil(remaining/3600000.0)::integer);

  update public.player_data
  set next_at=greatest(now_ms,next_at-use_count*3600000),
      hours=hours-use_count,
      updated_at=now()
  where user_id=auth.uid()
  returning * into p;

  return jsonb_build_object('ok',true,'server_now',now_ms,'next_at',p.next_at,
    'stored',p.stored,'hours',p.hours,'used',use_count,'gold_stored',p.gold_stored);
end;
$$;

-- ============================================================
-- 10) Récompense quotidienne
-- ============================================================

create or replace function public.claim_reward()
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  now_ms bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
  r jsonb;
  today date:=(clock_timestamp() at time zone 'UTC')::date;
  last_day date;
  new_day integer;
  new_lock bigint;
  reward_amount integer;
  new_reward jsonb;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok',false,'message','Connexion requise.');
  end if;
  if not public._tcg_user_allowed() then
    return jsonb_build_object('ok',false,'message','Compte banni.');
  end if;

  select * into p from public.player_data where user_id=auth.uid() for update;
  if not found then
    insert into public.player_data(user_id) values(auth.uid()) returning * into p;
  end if;

  r:=coalesce(p.reward,'{"day":0,"last":"","lock":0}'::jsonb);
  if coalesce((r->>'lock')::bigint,0)>0 then
    if (r->>'lock')::bigint>now_ms then
      return jsonb_build_object('ok',false,'server_now',now_ms,'reward',r,'hours',p.hours,'message','Le cycle de récompenses est en pause.');
    end if;
    r:='{"day":0,"last":"","lock":0}'::jsonb;
  end if;

  if coalesce(r->>'last','')=today::text then
    return jsonb_build_object('ok',false,'server_now',now_ms,'reward',r,'hours',p.hours,'message','La récompense du jour a déjà été récupérée.');
  end if;

  new_day:=coalesce((r->>'day')::integer,0);
  if coalesce(r->>'last','')='' then
    new_day:=1;
  else
    last_day:=(r->>'last')::date;
    if today=last_day+1 then new_day:=least(new_day+1,7); else new_day:=1; end if;
  end if;

  new_lock:=case when new_day>=7 then now_ms+3*86400000 else 0 end;
  reward_amount:=case new_day when 1 then 1 when 2 then 2 when 3 then 3 when 4 then 4 when 5 then 5 when 6 then 6 when 7 then 8 else 1 end;
  new_reward:=jsonb_build_object('day',new_day,'last',today::text,'lock',new_lock,'amount',reward_amount);

  update public.player_data
  set reward=new_reward,hours=hours+reward_amount,updated_at=now()
  where user_id=auth.uid()
  returning * into p;

  return jsonb_build_object('ok',true,'server_now',now_ms,'reward',new_reward,'hours',p.hours,'amount',reward_amount);
end;
$$;

-- ============================================================
-- 11) Admin
-- ============================================================

create or replace function public.admin_grant_items(target_user uuid,item text,amount integer)
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
  new_value integer;
  actual_added integer;
begin
  if not public.is_admin() then
    return jsonb_build_object('ok',false,'message','Accès administrateur requis.');
  end if;
  if amount is null or amount<1 or amount>1000 then
    return jsonb_build_object('ok',false,'message','Quantité invalide.');
  end if;
  if item not in ('stored','hours','gold') then
    return jsonb_build_object('ok',false,'message','Élément invalide.');
  end if;

  insert into public.player_data(user_id)
  values(target_user)
  on conflict(user_id) do nothing;

  select * into p from public.player_data where user_id=target_user for update;

  if item='stored' then
    new_value:=least(10,coalesce(p.stored,0)+amount);
    actual_added:=new_value-coalesce(p.stored,0);
    update public.player_data set stored=new_value,updated_at=now() where user_id=target_user;
  elsif item='gold' then
    new_value:=coalesce(p.gold_stored,0)+amount;
    actual_added:=amount;
    update public.player_data set gold_stored=new_value,updated_at=now() where user_id=target_user;
  else
    new_value:=coalesce(p.hours,0)+amount;
    actual_added:=amount;
    update public.player_data set hours=new_value,updated_at=now() where user_id=target_user;
  end if;

  return jsonb_build_object('ok',true,'item',item,'requested',amount,'added',actual_added,'value',new_value);
end;
$$;

create or replace function public.admin_get_players()
returns jsonb
language plpgsql
security definer
set search_path = public
stable
as $$
declare result jsonb;
begin
  if auth.uid() is null then return jsonb_build_object('ok',false,'message','Connexion requise.'); end if;
  if not public.is_admin() then return jsonb_build_object('ok',false,'message','Accès administrateur requis.'); end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',p.id,'username',p.username,'role',p.role,'banned',coalesce(p.banned,false),'created_at',p.created_at,
    'player_data',jsonb_build_object('stored',coalesce(d.stored,0),'gold_stored',coalesce(d.gold_stored,0),'hours',coalesce(d.hours,0),'opened',coalesce(d.opened,0))
  ) order by p.created_at asc),'[]'::jsonb) into result
  from public.profiles p left join public.player_data d on d.user_id=p.id;
  return jsonb_build_object('ok',true,'players',result);
end;
$$;

create or replace function public.admin_set_role(target_user uuid,new_role text)
returns jsonb language plpgsql security definer set search_path=public volatile as $$
declare r text:=lower(trim(coalesce(new_role,'')));
begin
  if auth.uid() is null or not public.is_admin() then return jsonb_build_object('ok',false,'message','Accès administrateur requis.'); end if;
  if target_user is null or r not in ('user','admin') then return jsonb_build_object('ok',false,'message','Paramètres invalides.'); end if;
  if target_user=auth.uid() and r<>'admin' then return jsonb_build_object('ok',false,'message','Impossible de retirer ton propre accès admin.'); end if;
  update public.profiles set role=r where id=target_user;
  if not found then return jsonb_build_object('ok',false,'message','Utilisateur introuvable.'); end if;
  return jsonb_build_object('ok',true,'role',r);
end;
$$;

create or replace function public.admin_set_banned(target_user uuid,is_banned boolean)
returns jsonb language plpgsql security definer set search_path=public volatile as $$
begin
  if auth.uid() is null or not public.is_admin() then return jsonb_build_object('ok',false,'message','Accès administrateur requis.'); end if;
  if target_user is null or target_user=auth.uid() then return jsonb_build_object('ok',false,'message','Utilisateur invalide.'); end if;
  update public.profiles set banned=coalesce(is_banned,false) where id=target_user;
  if not found then return jsonb_build_object('ok',false,'message','Utilisateur introuvable.'); end if;
  return jsonb_build_object('ok',true,'banned',coalesce(is_banned,false));
end;
$$;

create or replace function public.admin_reset_progress(target_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  p public.player_data;
begin
  if auth.uid() is null or not public.is_admin() then
    return jsonb_build_object('ok',false,'message','Accès administrateur requis.');
  end if;
  if target_user is null then
    return jsonb_build_object('ok',false,'message','Utilisateur invalide.');
  end if;

  select * into p
  from public.player_data
  where user_id=target_user
  for update;

  if not found then
    return jsonb_build_object('ok',false,'message','Données joueur introuvables.');
  end if;

  delete from public.booster_sessions
  where user_id=target_user;

  update public.player_data
  set inv='{}'::jsonb,
      opened=0,
      stored=2,
      gold_stored=0,
      hours=0,
      next_at=floor(extract(epoch from clock_timestamp())*1000)::bigint+43200000,
      reward=jsonb_build_object('day',0,'last','','lock',0),
      updated_at=now()
  where user_id=target_user;

  return jsonb_build_object('ok',true,'message','Progression réinitialisée.');
end;
$$;

-- ============================================================
-- 12) Suppression définitive d'un compte utilisateur (admin)
-- ============================================================

create or replace function public.admin_delete_user(target_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, auth
volatile
as $$
begin
  if auth.uid() is null or not public.is_admin() then
    return jsonb_build_object('ok',false,'message','Accès administrateur requis.');
  end if;
  if target_user is null or target_user=auth.uid() then
    return jsonb_build_object('ok',false,'message','Impossible de supprimer ce compte.');
  end if;

  -- Suppression explicite des données applicatives avant le compte Auth.
  delete from public.booster_sessions where user_id=target_user;
  delete from public.player_data where user_id=target_user;
  delete from public.profiles where id=target_user;

  -- Le compte Auth est supprimé côté serveur, jamais depuis le navigateur.
  delete from auth.users where id=target_user;

  return jsonb_build_object('ok',true,'message','Compte supprimé.');
exception when others then
  return jsonb_build_object('ok',false,'message','Suppression impossible : '||sqlerrm);
end;
$$;

revoke all on function public.admin_delete_user(uuid) from public;
grant execute on function public.admin_delete_user(uuid) to authenticated;

-- ============================================================
-- 12) Suppression définitive de l'ancienne API vulnérable
-- ============================================================

drop function if exists public.save_collection(jsonb,integer);
drop function if exists public.get_booster_state();
drop function if exists public.start_booster();
drop function if exists public.store_booster();

-- ============================================================
-- 13) Permissions
-- ============================================================

revoke all on function public._tcg_user_allowed() from public;
revoke all on function public.get_secure_player_state() from public;
revoke all on function public.start_secure_booster() from public;
revoke all on function public.store_secure_booster() from public;
revoke all on function public.reveal_secure_booster(uuid,integer) from public;
revoke all on function public.use_hourglasses(integer) from public;
revoke all on function public.claim_reward() from public;
revoke all on function public.admin_grant_items(uuid,text,integer) from public;
revoke all on function public.admin_get_players() from public;
revoke all on function public.admin_set_role(uuid,text) from public;
revoke all on function public.admin_set_banned(uuid,boolean) from public;
revoke all on function public.admin_reset_progress(uuid) from public;

grant execute on function public.get_secure_player_state() to authenticated;
grant execute on function public.start_secure_booster() to authenticated;
grant execute on function public.store_secure_booster() to authenticated;
grant execute on function public.reveal_secure_booster(uuid,integer) to authenticated;
grant execute on function public.use_hourglasses(integer) to authenticated;
grant execute on function public.claim_reward() to authenticated;
grant execute on function public.admin_grant_items(uuid,text,integer) to authenticated;
grant execute on function public.admin_get_players() to authenticated;
grant execute on function public.admin_set_role(uuid,text) to authenticated;
grant execute on function public.admin_set_banned(uuid,boolean) to authenticated;
grant execute on function public.admin_reset_progress(uuid) to authenticated;

-- Le joueur peut seulement lire son propre profil.
revoke insert,update,delete on table public.profiles from anon,authenticated;
grant select on table public.profiles to authenticated;
alter table public.profiles enable row level security;
drop policy if exists profiles_self_select on public.profiles;
create policy profiles_self_select on public.profiles
for select to authenticated
using ((select auth.uid())=id);

drop policy if exists profiles_self_insert on public.profiles;
drop policy if exists profiles_self_update on public.profiles;
drop policy if exists profiles_admin_update on public.profiles;

notify pgrst,'reload schema';
commit;

-- ============================================================
-- IMPORTANT : le HTML doit être la version fournie avec ce SQL.
-- Il conserve la liste Unicode 17.0 à 3953 entrées côté affichage,
-- mais le serveur n'accepte jamais un emoji, un inventaire ou opened
-- envoyé par le navigateur. Il ne stocke que des IDs de cartes 1..3953.
-- ============================================================

begin;

-- ============================================================
-- 14) Bannissement IP + numéro BAN
-- ============================================================
-- L'IP est hachée côté serveur Vercel avec IP_HASH_SECRET.
-- Le navigateur ne transmet jamais une IP comme donnée d'autorité.

create sequence if not exists public.tcg_ban_number_seq;

alter table public.profiles add column if not exists ban_number bigint;

create table if not exists public.player_ips (
  user_id uuid primary key references auth.users(id) on delete cascade,
  ip_hash text not null,
  last_seen_at timestamptz not null default now()
);

create index if not exists player_ips_hash_idx on public.player_ips(ip_hash);

create table if not exists public.banned_ips (
  ip_hash text not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  ban_number bigint not null unique default nextval('public.tcg_ban_number_seq'),
  created_at timestamptz not null default now(),
  primary key(ip_hash,user_id)
);

create index if not exists banned_ips_hash_idx on public.banned_ips(ip_hash);
create index if not exists banned_ips_user_idx on public.banned_ips(user_id);

alter table public.player_ips enable row level security;
alter table public.banned_ips enable row level security;
revoke all on table public.player_ips from anon, authenticated;
revoke all on table public.banned_ips from anon, authenticated;

-- Admin : bannissement du compte + de sa dernière IP connue.
-- Chaque bannissement reçoit un numéro unique BAN-N.
create or replace function public.admin_set_banned(target_user uuid,is_banned boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
volatile
as $$
declare
  ip text;
  ban_no bigint;
begin
  if auth.uid() is null or not public.is_admin() then
    return jsonb_build_object('ok',false,'message','Accès administrateur requis.');
  end if;
  if target_user is null or target_user=auth.uid() then
    return jsonb_build_object('ok',false,'message','Utilisateur invalide.');
  end if;

  if coalesce(is_banned,false) then
    ban_no:=nextval('public.tcg_ban_number_seq');
    update public.profiles set banned=true,ban_number=ban_no where id=target_user;
    if not found then
      return jsonb_build_object('ok',false,'message','Utilisateur introuvable.');
    end if;

    select ip_hash into ip from public.player_ips where user_id=target_user;

    delete from public.banned_ips where user_id=target_user;
    if ip is not null then
      insert into public.banned_ips(ip_hash,user_id,ban_number)
      values(ip,target_user,ban_no);
    end if;

    return jsonb_build_object(
      'ok',true,
      'banned',true,
      'ban_number',ban_no
    );
  end if;

  update public.profiles set banned=false,ban_number=null where id=target_user;
  if not found then
    return jsonb_build_object('ok',false,'message','Utilisateur introuvable.');
  end if;

  delete from public.banned_ips where user_id=target_user;

  return jsonb_build_object('ok',true,'banned',false);
end;
$$;

commit;
