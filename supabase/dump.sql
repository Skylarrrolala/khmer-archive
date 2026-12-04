-- Archive dump made 2026-12-04 16:21 UTC
-- Your schemas, tables, functions, policies, triggers, grants and rows, plus storage bucket settings and policies.
-- No user accounts, no keys, no photo files. Email columns are replaced with placeholders.
begin;
set local check_function_bodies = off;
set local search_path = public, extensions;

create extension if not exists pgcrypto with schema extensions;
create extension if not exists "uuid-ossp" with schema extensions;

create type public.entry_status as enum ('pending', 'published', 'returned');

CREATE OR REPLACE FUNCTION public.is_reviewer()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (select 1 from public.reviewers where user_id = auth.uid())
$function$
;

CREATE OR REPLACE FUNCTION public.review_entry(entry_id uuid, decision text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.is_reviewer() then
    return false;
  end if;

  if decision is null or decision not in ('published', 'returned') then
    return false;
  end if;

  update public.entries
  set status = decision::public.entry_status
  where id = entry_id
    and status = 'pending'
    and contributor_id is distinct from auth.uid();

  return found;
end
$function$
;

CREATE OR REPLACE FUNCTION public.photo_in_use(object_name text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.entries
    where split_part(photo_url, '/storage/v1/object/public/entry-photos/', 2) = object_name
  )
$function$
;

CREATE OR REPLACE FUNCTION public.limits_lock(user_id uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select pg_advisory_xact_lock(hashtextextended('khmer-archive:limits:' || user_id::text, 0))
$function$
;

CREATE OR REPLACE FUNCTION public.pending_entry_count(user_id uuid)
 RETURNS bigint
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select count(*) from public.entries e
  where e.contributor_id = pending_entry_count.user_id and e.status = 'pending'
$function$
;

CREATE OR REPLACE FUNCTION public.unused_photo_count(user_id uuid)
 RETURNS bigint
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select count(*) from storage.objects o
  where o.bucket_id = 'entry-photos'
    and (storage.foldername(o.name))[1] = unused_photo_count.user_id::text
    and not exists (
      select 1 from public.entries e
      where split_part(e.photo_url, '/storage/v1/object/public/entry-photos/', 2) = o.name
    )
$function$
;

CREATE OR REPLACE FUNCTION public.check_entry_limit()
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    return true;
  end if;

  perform public.limits_lock(uid);

  if public.pending_entry_count(uid) >= 5 then
    raise exception 'pending entry limit reached' using errcode = 'KA001';
  end if;

  return true;
end
$function$
;

CREATE OR REPLACE FUNCTION public.claim_photo_upload(for_new_entry boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;

  perform public.limits_lock(uid);

  if for_new_entry and public.pending_entry_count(uid) >= 5 then
    raise exception 'pending entry limit reached' using errcode = 'KA001';
  end if;

  if (select count(*) from public.photo_upload_claims c
      where c.user_id = uid and c.claimed_at > now() - interval '24 hours') >= 20 then
    raise exception 'daily upload limit reached' using errcode = 'KA002';
  end if;

  if public.unused_photo_count(uid) >= 10 then
    raise exception 'unused photo limit reached' using errcode = 'KA003';
  end if;

  insert into public.photo_upload_claims (user_id) values (uid);
end
$function$
;

CREATE OR REPLACE FUNCTION public.photo_upload_allowed()
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select auth.uid() is not null
    and public.unused_photo_count(auth.uid()) < 10
    and (select count(*) from storage.objects o
         where o.bucket_id = 'entry-photos'
           and (storage.foldername(o.name))[1] = auth.uid()::text
           and o.created_at > now() - interval '24 hours') < 20
$function$
;

CREATE OR REPLACE FUNCTION public.record_status_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into public.review_history (entry_id, contributor_id, old_status, new_status, changed_by)
    values (
      new.id,
      new.contributor_id,
      case when tg_op = 'UPDATE' then old.status end,
      new.status,
      auth.uid()
    );
  end if;
  return null;
end
$function$
;

create table public.entries (
  id uuid default gen_random_uuid() not null,
  name_khmer text not null,
  name_english text not null,
  told_by text not null,
  context text not null,
  description text not null,
  photo_url text,
  status entry_status default 'pending'::entry_status not null,
  contributor_id uuid,
  created_at timestamp with time zone default now() not null,
  constraint entries_pkey PRIMARY KEY (id)
);

create table public.reviewers (
  user_id uuid not null,
  created_at timestamp with time zone default now() not null,
  constraint reviewers_pkey PRIMARY KEY (user_id)
);

create table public.photo_upload_claims (
  user_id uuid not null,
  claimed_at timestamp with time zone default now() not null
);

create table public.review_history (
  id bigint generated always as identity not null,
  entry_id uuid not null,
  contributor_id uuid,
  old_status entry_status,
  new_status entry_status not null,
  changed_by uuid,
  changed_at timestamp with time zone default now() not null,
  constraint review_history_pkey PRIMARY KEY (id)
);

CREATE INDEX entries_status_created_at_idx ON public.entries USING btree (status, created_at DESC);
CREATE INDEX entries_contributor_id_idx ON public.entries USING btree (contributor_id);
CREATE INDEX photo_upload_claims_user_time_idx ON public.photo_upload_claims USING btree (user_id, claimed_at);
CREATE INDEX review_history_entry_idx ON public.review_history USING btree (entry_id, changed_at);

insert into public.entries (id, name_khmer, name_english, told_by, context, description, photo_url, status, contributor_id, created_at) overriding system value select id, name_khmer, name_english, told_by, context, description, photo_url, status, contributor_id, created_at from json_populate_recordset(null::public.entries, E'[{"id":"0164e482-97a6-405b-bdc1-28635971b617","name_khmer":"នំអន្សមចេក","name_english":"Num Ansorm Chek — banana sticky rice cake","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Festival (Pchum Ben, Khmer New Year) / Religious ceremony","description":"A steamed cake of glutinous rice, sweet baby banana and rich coconut milk wrapped tightly in banana leaves. It is one of the most culturally significant items in Cambodian culinary heritage, woven into major ancestral and religious observances.\\n\\nThe outer layer of glutinous rice is soft, chewy and rich from coconut cream, balanced by the fragrant sweetness of ripe chek nam wa (baby bananas) at the core, which turn a deep reddish-purple during the long steaming.\\n\\nINGREDIENTS\\nGlutinous rice, ripe baby bananas (chek nam wa), fresh coconut milk, sugar, salt, fresh banana leaves, split bamboo string or raffia.\\n\\nPREPARATION\\nGlutinous rice is soaked, washed and seasoned with coconut milk, salt and sugar. Bananas are peeled and placed in the centre of rice laid flat on wilted banana leaves. The leaf is rolled tightly into a dense cylinder, tucked at both ends and bound firmly with bamboo string. The logs are boiled continuously for six to eight hours.\\n\\nREGION\\nNationwide — Battambang, Siem Reap and the rural agrarian heartlands.\\n\\nNOTE\\nThe cylindrical shape is a traditional symbol of unity, strength and agricultural abundance, offered to monks and ancestors.","photo_url":"/entries/num-ansom-chek.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:56:06.03886+00:00"}, 
 {"id":"cd99961d-c893-4f65-ad10-4d86ad245983","name_khmer":"នំគម","name_english":"Num Korm — palm sugar and coconut filled rice dumpling","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Special occasion / Weddings / Religious ceremony","description":"A delicate, pyramid-shaped steamed dumpling of glutinous rice flour dough enclosing a sweet, aromatic filling of fresh grated coconut cooked with dark palm sugar.\\n\\nThe outer rice flour skin is soft and pliable against the rich, chewy interior. Toasted sesame seeds in the filling lend a warm, nutty aroma that defines traditional Khmer confectionery technique.\\n\\nINGREDIENTS\\nGlutinous rice flour, water, Kampong Speu palm sugar (skor tnot), freshly grated coconut, toasted white sesame seeds, banana leaves cut into triangles, coconut oil or lard for brushing.\\n\\nPREPARATION\\nGlutinous rice flour is kneaded with water into a smooth dough. The filling is cooked down by caramelising palm sugar with fresh coconut and sesame seeds. Portioned dough balls are flattened, stuffed, wrapped into precise pyramidal parcels using oiled banana leaves, and steamed for 20 to 25 minutes.\\n\\nREGION\\nKandal, Kampong Cham, and nationwide.\\n\\nNOTE\\nThe pyramid structure echoes the sacred stupas and architectural geometries found across ancient Khmer stone temples.","photo_url":"/entries/num-korm.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:55:06.03886+00:00"}, 
 {"id":"c730fdea-fc93-44a2-ba82-4bf926ba61de","name_khmer":"នំអន្សមជ្រូក","name_english":"Num Ansorm Chrouk — savoury pork and mung bean sticky rice cake","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Festival (Pchum Ben, Khmer New Year) / Special occasion","description":"The savoury counterpart to Num Ansorm Chek: glutinous rice layered with seasoned split yellow mung beans and a central strip of black-pepper-marinated pork belly, steamed in banana leaf cylinders.\\n\\nFat from the pork belly melts into the mung beans and rice during the long boil, giving a rich, savoury dumpling with a pungency from crushed Kampot black pepper.\\n\\nINGREDIENTS\\nGlutinous rice, split yellow mung beans (soaked and hulled), pork belly in thick strips, black pepper, garlic, sea salt, fresh banana leaves, bamboo string.\\n\\nPREPARATION\\nRice is seasoned and layered over banana leaves, followed by steamed mung beans and pork belly strips marinated in pepper and salt. Wrapped into heavy cylindrical logs, bound tightly, and boiled for six to eight hours. Leftovers are sliced into thick wheels and pan-fried until golden and crisp.\\n\\nREGION\\nKampong Speu, Battambang, and nationwide.\\n\\nNOTE\\nIllustrates the historic technique of preserving high-value meat cuts within a fat and rice medium for extended festival celebrations.","photo_url":"/entries/num-ansom-chrouk.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:54:06.03886+00:00"}, 
 {"id":"31d7fcb7-5d07-4cff-aeee-e40444e2653b","name_khmer":"នំផ្លែអាយ","name_english":"Num Plae Ai — palm sugar sticky rice balls with fresh coconut","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Daily life / Special occasion / Snack","description":"Small, bouncy glutinous rice dumplings stuffed with a solid cube of hard palm sugar, boiled until cooked, then rolled in freshly shaved coconut.\\n\\nThe texture is springy and soft. Biting into a warm dumpling bursts the melted palm sugar inside, against the cool, savoury grated coconut outside.\\n\\nINGREDIENTS\\nGlutinous rice flour, warm water, hard palm sugar cubes, freshly grated coconut, a pinch of sea salt.\\n\\nPREPARATION\\nThe dough is divided into small balls, hollowed with a thumb, stuffed with a palm sugar cube and sealed tightly. The balls are dropped into boiling water; once they float they are moved straight into cold water, then rolled in grated coconut mixed with sea salt.\\n\\nREGION\\nTakeo, Phnom Penh, and nationwide.\\n\\nNOTE\\nFolklore names this one num samlap pdei, the husband-killing cake — a warning never to eat one in a single warm bite, in case the hot liquid palm sugar squirts out. A street snack beloved for its short ingredient list and its play on temperature and texture.","photo_url":"/entries/num-plae-ai.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:53:06.03886+00:00"}, 
 {"id":"19242196-86ef-44df-bb46-b16c7e6431e4","name_khmer":"នំកង","name_english":"Num Kong — crispy fried rice-flour donuts with palm sugar glaze","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Daily life / Afternoon tea / Market snack","description":"Traditional fried donuts made from rice flour and glutinous rice flour, shaped into rings, deep-fried until golden and coated with caramelised palm sugar and toasted sesame seeds.\\n\\nA crunchy golden shell over a tender, chewy interior. The dark palm sugar glaze adds a deep caramel flavour lifted by the nutty aroma of white sesame.\\n\\nINGREDIENTS\\nRice flour, glutinous rice flour, warm water, palm sugar syrup, white sesame seeds, oil for deep frying.\\n\\nPREPARATION\\nThe flours are mixed with warm water into a pliable dough, rolled into small ropes and looped into rings. They are fried until puffed and crisp. Palm sugar is caramelised separately into a thick glaze, drizzled over the donuts and finished with toasted sesame seeds.\\n\\nREGION\\nSiem Reap, Kampong Chhnang, and market towns.\\n\\nNOTE\\nReflects everyday Cambodian market culture and a deep-frying tradition built on rice rather than wheat. Sold in the late afternoon by street vendors, wrapped in fresh lotus leaf.","photo_url":"/entries/num-korng.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:52:06.03886+00:00"}, 
 {"id":"10793f27-f7b5-4db0-937d-7438c573634a","name_khmer":"នំកោ","name_english":"Num Kor — steamed palm sugar cake topped with coconut","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Special occasion / Seasonal harvest / Daily life","description":"A light, airy steamed cake of rice flour, fragrant palm fruit pulp (tnot) and palm sugar, a vibrant orange-yellow crowned with fresh salted shredded coconut.\\n\\nSpongy, soft and moist, with a sweet, floral aroma that comes straight from mature palmyra palm fruit and unrefined palm sugar.\\n\\nINGREDIENTS\\nRice flour, mature toddy palm fruit pulp (tnot), unrefined palm sugar, coconut cream, a fermented rice starter or yeast, freshly shredded coconut, a pinch of salt.\\n\\nPREPARATION\\nRice flour is mixed with extracted palm fruit pulp, palm sugar and coconut cream, then left to ferment slightly for airiness. The batter is poured into small leaf cups or metal ramekins, steamed over high heat until risen and spongy, and sprinkled with salted grated coconut.\\n\\nREGION\\nKampong Speu and Takeo — the palm sugar producing heartlands.\\n\\nNOTE\\nShows the culinary use of Borassus flabellifer, the palmyra palm and Cambodia''s national tree, drawing on both the fruit pulp and the tree sap. Made in the dry season, when fresh toddy palm syrup comes in from the fields.","photo_url":"/entries/num-akor.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:51:06.03886+00:00"}, 
 {"id":"0edd4f19-cf3e-417d-a2c7-4aba6e9fd6b9","name_khmer":"នំបត់","name_english":"Num Bot — folded mung bean glutinous rice dumpling","told_by":"[SOURCE PENDING — researched, not yet confirmed with family]","context":"Special occasion / Religious ceremony offerings","description":"A folded dumpling of sweet mung bean paste enclosed in glutinous rice dough, wrapped into neat, flat rectangular banana leaf packets rather than rolled or tied.\\n\\nThe texture is delicate and smooth: a rich, sweet mung bean interior infused with coconut inside soft rice dough.\\n\\nINGREDIENTS\\nGlutinous rice flour, hulled split yellow mung beans, coconut cream, white sugar, salt, softened banana leaves.\\n\\nPREPARATION\\nMung beans are steamed, mashed and cooked down with coconut cream and sugar until thick. Small balls of bean paste are enveloped in glutinous rice dough, placed onto flat banana leaf sheets, folded into neat flat rectangles — bot means to fold — and steamed until glossy.\\n\\nREGION\\nBattambang and Prey Veng.\\n\\nNOTE\\nRare today. Where Num Korm remains widely available, Num Bot with its flat fold geometry has largely gone from urban markets and survives in select rural communities. It demonstrates a specialised banana-leaf wrapping art that depends on folding rather than string-tying.","photo_url":"/entries/num-bot.jpg","status":"published","contributor_id":null,"created_at":"2026-09-06T13:50:06.03886+00:00"}, 
 {"id":"7a6a74d7-4c12-4857-a1a7-ccda1d39c165","name_khmer":"នំក្រូច","name_english":"Num Kroch","told_by":"Family","context":"Everyday snack","description":"a traditional Cambodian fried sesame ball dessert that are sweet and heart warming","photo_url":"https://welzetyikwoggygaushf.supabase.co/storage/v1/object/public/entry-photos/61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2/b5834c0d-8f2b-4aa7-bece-7449401bce9c.jpg","status":"published","contributor_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","created_at":"2026-10-19T03:53:13.698887+00:00"}, 
 {"id":"523d83df-9185-4223-8425-159415d6becf","name_khmer":"នំកង","name_english":"Nom Kong","told_by":"Son","context":"Everyday Snack","description":"test test","photo_url":null,"status":"returned","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","created_at":"2026-09-25T06:59:14.47031+00:00"}]');

insert into public.reviewers (user_id, created_at) overriding system value select user_id, created_at from json_populate_recordset(null::public.reviewers, '[{"user_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","created_at":"2026-10-22T03:49:39.936799+00:00"}]');

insert into public.photo_upload_claims (user_id, claimed_at) overriding system value select user_id, claimed_at from json_populate_recordset(null::public.photo_upload_claims, '[{"user_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","claimed_at":"2026-11-10T17:13:38.590297+00:00"}, 
 {"user_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","claimed_at":"2026-11-10T17:51:28.176992+00:00"}, 
 {"user_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","claimed_at":"2026-11-22T13:35:35.594092+00:00"}, 
 {"user_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","claimed_at":"2026-11-22T13:37:38.696084+00:00"}, 
 {"user_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","claimed_at":"2026-11-22T13:46:02.306478+00:00"}]');

insert into public.review_history (id, entry_id, contributor_id, old_status, new_status, changed_by, changed_at) overriding system value select id, entry_id, contributor_id, old_status, new_status, changed_by, changed_at from json_populate_recordset(null::public.review_history, '[{"id":1,"entry_id":"64eb978e-04a8-4506-9160-7010d857fe26","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":null,"new_status":"pending","changed_by":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","changed_at":"2026-11-10T17:13:40.129818+00:00"}, 
 {"id":2,"entry_id":"861dcdcc-5de0-4e63-a604-1c907cc17bb3","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":"pending","new_status":"returned","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-10T17:36:33.543802+00:00"}, 
 {"id":3,"entry_id":"523d83df-9185-4223-8425-159415d6becf","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":"pending","new_status":"returned","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-10T17:36:37.783538+00:00"}, 
 {"id":4,"entry_id":"64eb978e-04a8-4506-9160-7010d857fe26","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":"pending","new_status":"returned","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-10T17:36:40.976581+00:00"}, 
 {"id":5,"entry_id":"64eb978e-04a8-4506-9160-7010d857fe26","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":"returned","new_status":"pending","changed_by":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","changed_at":"2026-11-10T17:41:54.559726+00:00"}, 
 {"id":6,"entry_id":"64eb978e-04a8-4506-9160-7010d857fe26","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":"pending","new_status":"published","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-10T17:45:34.869303+00:00"}, 
 {"id":7,"entry_id":"0fd5c99d-0ab5-429d-bedc-548ad72e9af7","contributor_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","old_status":null,"new_status":"pending","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-10T17:51:29.623875+00:00"}, 
 {"id":8,"entry_id":"50962928-e48f-4576-8e6f-1262ff25134b","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":null,"new_status":"pending","changed_by":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","changed_at":"2026-11-22T13:35:38.405345+00:00"}, 
 {"id":9,"entry_id":"6dc0a74c-1bec-4cb5-ad17-51a9a47178bf","contributor_id":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","old_status":null,"new_status":"pending","changed_by":"61fe1754-18f6-46ff-b3ef-6b7dd1ac79a2","changed_at":"2026-11-22T13:37:39.740485+00:00"}, 
 {"id":10,"entry_id":"43cd792b-b577-4ce0-942c-edfc38fdbda9","contributor_id":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","old_status":null,"new_status":"pending","changed_by":"8e3e6d79-628c-4b26-b08e-96315b5a5d07","changed_at":"2026-11-22T13:46:03.394361+00:00"}]');

select setval('public.review_history_id_seq', 10, true);

alter table public.entries add constraint entries_name_khmer_visible CHECK ((name_khmer ~ '[^[:space:]\u00a0\u1680\u180e\u2000-\u200d\u2028\u2029\u202f\u205f\u2060\u3000\ufeff]'::text)) NOT VALID;
alter table public.entries add constraint entries_name_english_visible CHECK ((name_english ~ '[^[:space:]\u00a0\u1680\u180e\u2000-\u200d\u2028\u2029\u202f\u205f\u2060\u3000\ufeff]'::text)) NOT VALID;
alter table public.entries add constraint entries_told_by_visible CHECK ((told_by ~ '[^[:space:]\u00a0\u1680\u180e\u2000-\u200d\u2028\u2029\u202f\u205f\u2060\u3000\ufeff]'::text)) NOT VALID;
alter table public.entries add constraint entries_context_visible CHECK ((context ~ '[^[:space:]\u00a0\u1680\u180e\u2000-\u200d\u2028\u2029\u202f\u205f\u2060\u3000\ufeff]'::text)) NOT VALID;
alter table public.entries add constraint entries_description_visible CHECK ((description ~ '[^[:space:]\u00a0\u1680\u180e\u2000-\u200d\u2028\u2029\u202f\u205f\u2060\u3000\ufeff]'::text)) NOT VALID;
alter table public.entries add constraint entries_name_khmer_length CHECK ((char_length(name_khmer) <= 120)) NOT VALID;
alter table public.entries add constraint entries_name_english_length CHECK ((char_length(name_english) <= 150)) NOT VALID;
alter table public.entries add constraint entries_told_by_length CHECK ((char_length(told_by) <= 120)) NOT VALID;
alter table public.entries add constraint entries_context_length CHECK ((char_length(context) <= 300)) NOT VALID;
alter table public.entries add constraint entries_description_length CHECK ((char_length(description) <= 8000)) NOT VALID;
alter table public.entries add constraint entries_published_has_photo CHECK (((status <> 'published'::entry_status) OR (photo_url IS NOT NULL))) NOT VALID;
alter table public.entries add constraint entries_photo_url_location CHECK (((photo_url IS NULL) OR ((contributor_id IS NULL) AND (photo_url ~ '^/entries/[a-z0-9-]+\.(jpg|jpeg|png|webp)$'::text)) OR ((contributor_id IS NOT NULL) AND (photo_url ~ (('^https?://[^/]+/storage/v1/object/public/entry-photos/'::text || (contributor_id)::text) || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(jpg|png|webp)$'::text))))) NOT VALID;
alter table public.entries add constraint entries_contributor_id_fkey FOREIGN KEY (contributor_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.reviewers add constraint reviewers_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.photo_upload_claims add constraint photo_upload_claims_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;

alter table public.entries enable row level security;
alter table public.reviewers enable row level security;
alter table public.photo_upload_claims enable row level security;
alter table public.review_history enable row level security;

drop policy if exists "contributors can create their own pending entries" on public.entries;
create policy "contributors can create their own pending entries" on public.entries as PERMISSIVE for INSERT to authenticated
  with check (((auth.uid() = contributor_id) AND (status = 'pending'::entry_status) AND (photo_url IS NOT NULL) AND check_entry_limit()));

drop policy if exists "contributors can delete their own entries" on public.entries;
create policy "contributors can delete their own entries" on public.entries as PERMISSIVE for DELETE to authenticated
  using ((auth.uid() = contributor_id));

drop policy if exists "contributors can read their own entries" on public.entries;
create policy "contributors can read their own entries" on public.entries as PERMISSIVE for SELECT to authenticated
  using ((auth.uid() = contributor_id));

drop policy if exists "contributors can update their own entries" on public.entries;
create policy "contributors can update their own entries" on public.entries as PERMISSIVE for UPDATE to authenticated
  using ((auth.uid() = contributor_id))
  with check (((auth.uid() = contributor_id) AND (photo_url IS NOT NULL) AND (status = 'pending'::entry_status)));

drop policy if exists "published entries are readable by everyone" on public.entries;
create policy "published entries are readable by everyone" on public.entries as PERMISSIVE for SELECT to anon, authenticated
  using ((status = 'published'::entry_status));

drop policy if exists "reviewers can read every entry" on public.entries;
create policy "reviewers can read every entry" on public.entries as PERMISSIVE for SELECT to authenticated
  using (( SELECT is_reviewer() AS is_reviewer));

drop policy if exists "contributors can delete photos in their own folder" on storage.objects;
create policy "contributors can delete photos in their own folder" on storage.objects as PERMISSIVE for DELETE to authenticated
  using (((bucket_id = 'entry-photos'::text) AND ((storage.foldername(name))[1] = (auth.uid())::text) AND (NOT photo_in_use(name))));

drop policy if exists "contributors can read photos in their own folder" on storage.objects;
create policy "contributors can read photos in their own folder" on storage.objects as PERMISSIVE for SELECT to authenticated
  using (((bucket_id = 'entry-photos'::text) AND ((storage.foldername(name))[1] = (auth.uid())::text)));

drop policy if exists "contributors can upload photos to their own folder" on storage.objects;
create policy "contributors can upload photos to their own folder" on storage.objects as PERMISSIVE for INSERT to authenticated
  with check (((bucket_id = 'entry-photos'::text) AND ((storage.foldername(name))[1] = (auth.uid())::text) AND (NOT photo_in_use(name)) AND photo_upload_allowed()));

CREATE TRIGGER entries_record_status_change AFTER INSERT OR UPDATE OF status ON public.entries FOR EACH ROW EXECUTE FUNCTION record_status_change();

revoke all on table public.entries from anon, authenticated;
grant select on table public.entries to anon;
grant delete, select on table public.entries to authenticated;
revoke all on table public.reviewers from anon, authenticated;
revoke all on table public.photo_upload_claims from anon, authenticated;
revoke all on table public.review_history from anon, authenticated;

revoke all on function is_reviewer() from public, anon, authenticated;
grant execute on function is_reviewer() to authenticated;
revoke all on function review_entry(uuid,text) from public, anon, authenticated;
grant execute on function review_entry(uuid,text) to authenticated;
revoke all on function photo_in_use(text) from public, anon, authenticated;
grant execute on function photo_in_use(text) to authenticated;
revoke all on function limits_lock(uuid) from public, anon, authenticated;
revoke all on function pending_entry_count(uuid) from public, anon, authenticated;
revoke all on function unused_photo_count(uuid) from public, anon, authenticated;
revoke all on function check_entry_limit() from public, anon, authenticated;
grant execute on function check_entry_limit() to authenticated;
revoke all on function claim_photo_upload(boolean) from public, anon, authenticated;
grant execute on function claim_photo_upload(boolean) to authenticated;
revoke all on function photo_upload_allowed() from public, anon, authenticated;
grant execute on function photo_upload_allowed() to authenticated;
revoke all on function record_status_change() from public, anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('entry-photos', 'entry-photos', 't', '4194304', '{image/jpeg,image/png,image/webp}') on conflict (id) do nothing;

commit;
