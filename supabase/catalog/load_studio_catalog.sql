-- Requires migration 015. Preview is the default; change false to true to apply.
-- The lock serializes name matching with CRM catalog writes during this transaction.
begin;
lock table public.services, public.membership_plans in share row exclusive mode;

with settings as (select false as apply_changes),
wanted_services(code,id,direction,name,description,kind,max_capacity,duration_minutes,schedule_color,admin_only) as (
  values
  ('fundamentals-plus', '0c958490-a41c-4cbe-9234-e7c447eeca2d'::uuid, 'pilates',
    $json${"ru":"Fundamentals +","en":"Fundamentals +","sr":"Fundamentals +"}$json$::jsonb,
    $json${"ru":"\u0413\u0440\u0443\u043f\u043f\u043e\u0432\u043e\u0435 \u0437\u0430\u043d\u044f\u0442\u0438\u0435 \u043f\u043e \u043f\u0438\u043b\u0430\u0442\u0435\u0441\u0443 \u0441 \u0430\u043a\u0446\u0435\u043d\u0442\u043e\u043c \u043d\u0430 \u0442\u0435\u0445\u043d\u0438\u043a\u0443 \u043e\u0441\u043d\u043e\u0432\u043d\u044b\u0445 \u0434\u0432\u0438\u0436\u0435\u043d\u0438\u0439.","en":"A group Pilates class focused on the technique behind foundational movements.","sr":"Grupni \u010das pilatesa sa fokusom na tehniku osnovnih pokreta."}$json$::jsonb,
    'group', 5, 50, '#DC2626', false),
  ('pilates-mama', '33cad21a-0cfd-4470-ab78-01a03bff7a2b'::uuid, 'pilates',
    $json${"ru":"Pilates Mama","en":"Pilates Mama","sr":"Pilates Mama"}$json$::jsonb,
    $json${"ru":"\u0413\u0440\u0443\u043f\u043f\u043e\u0432\u043e\u0435 \u0437\u0430\u043d\u044f\u0442\u0438\u0435 \u043f\u043e \u043f\u0438\u043b\u0430\u0442\u0435\u0441\u0443 \u0434\u043b\u044f \u043c\u0430\u043c. \u041f\u043e\u0434\u0440\u043e\u0431\u043d\u043e\u0441\u0442\u0438 \u043e \u0444\u043e\u0440\u043c\u0430\u0442\u0435 \u0443\u0442\u043e\u0447\u043d\u044f\u0439\u0442\u0435 \u0443 \u0441\u0442\u0443\u0434\u0438\u0438.","en":"A group Pilates class for mothers. Ask the studio for details about the class format.","sr":"Grupni \u010das pilatesa za mame. Za detalje o formatu \u010dasa obratite se studiju."}$json$::jsonb,
    'group', 5, 50, '#EC4899', false),
  ('sculpt', 'c92b6c65-a776-44cd-aaae-a128390acfd3'::uuid, 'pilates',
    $json${"ru":"Sculpt","en":"Sculpt","sr":"Sculpt"}$json$::jsonb,
    $json${"ru":"\u0413\u0440\u0443\u043f\u043f\u043e\u0432\u043e\u0435 \u0437\u0430\u043d\u044f\u0442\u0438\u0435 \u0441 \u0443\u043f\u0440\u0430\u0436\u043d\u0435\u043d\u0438\u044f\u043c\u0438 \u043d\u0430 \u0441\u0438\u043b\u0443 \u0438 \u043a\u043e\u043d\u0442\u0440\u043e\u043b\u044c \u0434\u0432\u0438\u0436\u0435\u043d\u0438\u0439.","en":"A group class with exercises that focus on strength and movement control.","sr":"Grupni \u010das sa ve\u017ebama za snagu i kontrolu pokreta."}$json$::jsonb,
    'group', 5, 50, '#EAB308', false),
  ('stretching', '98bb9b45-479c-4e3c-940f-abcb8a8eaec7'::uuid, 'pilates',
    $json${"ru":"Stretching","en":"Stretching","sr":"Stretching"}$json$::jsonb,
    $json${"ru":"\u0413\u0440\u0443\u043f\u043f\u043e\u0432\u043e\u0435 \u0437\u0430\u043d\u044f\u0442\u0438\u0435 \u0441 \u0443\u043f\u0440\u0430\u0436\u043d\u0435\u043d\u0438\u044f\u043c\u0438 \u043d\u0430 \u0440\u0430\u0441\u0442\u044f\u0436\u043a\u0443 \u0438 \u043f\u043e\u0434\u0432\u0438\u0436\u043d\u043e\u0441\u0442\u044c.","en":"A group class with exercises for stretching and mobility.","sr":"Grupni \u010das sa ve\u017ebama istezanja i pokretljivosti."}$json$::jsonb,
    'group', 5, 50, '#16A34A', false),
  ('private-pilates', 'f06a6b6e-4d88-445b-a3db-565b1665c52f'::uuid, 'pilates',
    $json${"ru":"\u0418\u043d\u0434\u0438\u0432\u0438\u0434\u0443\u0430\u043b\u044c\u043d\u044b\u0439 \u043f\u0438\u043b\u0430\u0442\u0435\u0441","en":"Private Pilates","sr":"Individualni pilates"}$json$::jsonb,
    $json${"ru":"\u0417\u0430\u043d\u044f\u0442\u0438\u0435 \u043f\u043e \u043f\u0438\u043b\u0430\u0442\u0435\u0441\u0443 \u043e\u0434\u0438\u043d \u043d\u0430 \u043e\u0434\u0438\u043d \u0441 \u0442\u0440\u0435\u043d\u0435\u0440\u043e\u043c. \u0417\u0430\u043f\u0438\u0441\u044c \u043f\u043e\u0434\u0442\u0432\u0435\u0440\u0436\u0434\u0430\u0435\u0442 \u0430\u0434\u043c\u0438\u043d\u0438\u0441\u0442\u0440\u0430\u0442\u043e\u0440.","en":"A one-to-one Pilates session with an instructor. The studio confirms your booking.","sr":"Individualni \u010das pilatesa sa instruktorom. Administrator potvr\u0111uje rezervaciju."}$json$::jsonb,
    'individual', 1, 50, null, false),
  ('pair-pilates', 'a9c830c5-4e61-436d-97e0-cd6378651515'::uuid, 'pilates',
    $json${"ru":"\u041f\u0430\u0440\u043d\u044b\u0439 \u043f\u0438\u043b\u0430\u0442\u0435\u0441","en":"Pilates for Two","sr":"Pilates za dvoje"}$json$::jsonb,
    $json${"ru":"\u0417\u0430\u043d\u044f\u0442\u0438\u0435 \u043f\u043e \u043f\u0438\u043b\u0430\u0442\u0435\u0441\u0443 \u0434\u043b\u044f \u0434\u0432\u043e\u0438\u0445. \u0412\u043b\u0430\u0434\u0435\u043b\u0435\u0446 \u043e\u0444\u043e\u0440\u043c\u043b\u044f\u0435\u0442 \u043e\u0434\u043d\u0443 \u0437\u0430\u043f\u0438\u0441\u044c \u043d\u0430 \u0432\u0441\u044e \u0442\u0440\u0435\u043d\u0438\u0440\u043e\u0432\u043a\u0443 \u0438 \u043c\u043e\u0436\u0435\u0442 \u043f\u0440\u0438\u0433\u043b\u0430\u0441\u0438\u0442\u044c \u0433\u043e\u0441\u0442\u044f.","en":"A Pilates session for two. The booking holder reserves the whole session and can bring a guest.","sr":"\u010cas pilatesa za dvoje. Nosilac rezervi\u0161e ceo termin i mo\u017ee da povede gosta."}$json$::jsonb,
    'pair', 2, 50, null, false),
  ('pressotherapy', 'fb2648bd-86bf-458c-8ea5-2a99b9a711fd'::uuid, 'beauty',
    $json${"ru":"\u041f\u0440\u0435\u0441\u0441\u043e\u0442\u0435\u0440\u0430\u043f\u0438\u044f","en":"Pressotherapy","sr":"Presoterapija"}$json$::jsonb,
    $json${"ru":"\u0418\u043d\u0434\u0438\u0432\u0438\u0434\u0443\u0430\u043b\u044c\u043d\u0430\u044f \u043f\u0440\u043e\u0446\u0435\u0434\u0443\u0440\u0430 \u0441 \u0438\u0441\u043f\u043e\u043b\u044c\u0437\u043e\u0432\u0430\u043d\u0438\u0435\u043c \u0430\u043f\u043f\u0430\u0440\u0430\u0442\u0430 \u043f\u0440\u0435\u0441\u0441\u043e\u0442\u0435\u0440\u0430\u043f\u0438\u0438. \u0417\u0430\u043f\u0438\u0441\u044c \u043e\u0444\u043e\u0440\u043c\u043b\u044f\u0435\u0442 \u0430\u0434\u043c\u0438\u043d\u0438\u0441\u0442\u0440\u0430\u0442\u043e\u0440.","en":"An individual session using pressotherapy equipment. The studio handles bookings.","sr":"Individualni tretman aparatom za presoterapiju. Termin zakazuje administrator."}$json$::jsonb,
    'procedure', 1, 45, null, true)
),
wanted_plans(code,id,name,price_rsd,total_sessions,validity_days,freeze_days) as (
  values
  ('group-4', '83fae893-724a-4d88-94b1-41fc7224ff1b'::uuid, U&'\0413\0440\0443\043f\043f\043e\0432\043e\0439 4', 8000, 4, 30, 10),
  ('group-8', 'bb001c56-27d9-492a-86cc-fbcb234ca351'::uuid, U&'\0413\0440\0443\043f\043f\043e\0432\043e\0439 8', 14000, 8, 31, 10),
  ('group-12', 'a602d17e-af11-45a5-97fc-b47d57a84b34'::uuid, U&'\0413\0440\0443\043f\043f\043e\0432\043e\0439 12', 18000, 12, 45, 10),
  ('private-4', 'df5d16dc-ee91-47eb-ae09-bbd142c5bedd'::uuid, U&'\0418\043d\0434\0438\0432\0438\0434\0443\0430\043b\044c\043d\044b\0439 4', 14000, 4, 31, 10),
  ('private-8', 'a2a96bb7-e8f6-46b5-8a34-8bd0aa77a074'::uuid, U&'\0418\043d\0434\0438\0432\0438\0434\0443\0430\043b\044c\043d\044b\0439 8', 26000, 8, 31, 10),
  ('pair-4', '87ffd59a-0262-4cbe-9892-c99d4b84047a'::uuid, U&'\041f\0430\0440\043d\044b\0439 4', 22000, 4, 31, 10)
),
service_candidates as (
  select w.*, array(
    select s.id from public.services s
    where s.id = w.id or exists (
      select 1 from jsonb_each_text(w.name) proposed
      cross join jsonb_each_text(s.name) saved
      where lower(regexp_replace(btrim(proposed.value), '[[:space:]]+', '', 'g'))
          = lower(regexp_replace(btrim(saved.value), '[[:space:]]+', '', 'g'))
    ) order by s.id
  ) as candidate_ids
  from wanted_services w
),
plan_candidates as (
  select w.*, array(
    select p.id from public.membership_plans p
    where p.id = w.id or lower(regexp_replace(btrim(p.name), '[[:space:]]+', ' ', 'g'))
      = lower(regexp_replace(btrim(w.name), '[[:space:]]+', ' ', 'g'))
    order by p.id
  ) as candidate_ids
  from wanted_plans w
),
review as (
  select 'service' as entity, w.code, w.id as proposed_id, w.candidate_ids,
    to_jsonb(w) - 'candidate_ids' || jsonb_build_object(
      'active', false, 'price_amount', null, 'currency', 'RSD', 'free_cancellation_hours', 6,
      'booking_policy', case when w.kind = 'group' then 'membership_auto' else 'manual' end) as incoming_terms,
    (select jsonb_agg(to_jsonb(s) order by s.id) from public.services s where s.id = any(w.candidate_ids)) as existing_matches
  from service_candidates w
  union all
  select 'plan', w.code, w.id, w.candidate_ids, to_jsonb(w) - 'candidate_ids' || jsonb_build_object('active', false),
    (select jsonb_agg(to_jsonb(p) order by p.id) from public.membership_plans p where p.id = any(w.candidate_ids))
  from plan_candidates w
),
decisions as (
  select r.*, case
    when cardinality(candidate_ids) > 1 or exists (
      select 1 from review other where other.entity = r.entity and other.code <> r.code
        and other.candidate_ids && r.candidate_ids
    ) then 'conflict'
    when cardinality(candidate_ids) = 1 then 'keep_existing'
    else 'create_draft'
  end as action
  from review r
),
preflight as (
  select x.apply_changes, not exists (select 1 from decisions where action = 'conflict') as ok
  from settings x
),
created_services as (
  insert into public.services(id,direction,name,description,kind,max_capacity,duration_minutes,schedule_color,
    admin_only,price_amount,currency,free_cancellation_hours,booking_policy,active)
  select w.id, w.direction, w.name, w.description, w.kind, w.max_capacity, w.duration_minutes, w.schedule_color,
    w.admin_only, null, 'RSD', 6, case when w.kind = 'group' then 'membership_auto' else 'manual' end, false
  from service_candidates w cross join preflight p
  where p.apply_changes and p.ok and cardinality(w.candidate_ids) = 0
  returning id
),
created_plans as (
  insert into public.membership_plans(id,name,price_rsd,total_sessions,validity_days,freeze_days,active)
  select w.id,w.name,w.price_rsd,w.total_sessions,w.validity_days,w.freeze_days,false
  from plan_candidates w cross join preflight p
  where p.apply_changes and p.ok and cardinality(w.candidate_ids) = 0
  returning id
)
select jsonb_build_object(
  'apply_requested', p.apply_changes, 'preflight_ok', p.ok, 'applied', p.apply_changes and p.ok,
  'services_created', (select count(*) from created_services),
  'plans_created', (select count(*) from created_plans),
  'decisions', (select jsonb_agg(to_jsonb(d) order by d.entity, d.code) from decisions d)
) as catalog_load_report
from preflight p;

commit;
