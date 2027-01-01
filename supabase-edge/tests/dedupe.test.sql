-- Duplicate check + merge test suite for multiuser-24-receipt-dedupe.sql.
--
-- Runs entirely inside one transaction that is rolled back at the end, with
-- its own throwaway users and households: it leaves nothing behind and never
-- reads or changes existing receipts. Still: local/CI databases only.
-- Run via supabase-edge/tests/run-dedupe-tests.sh.
--
-- Edge-function calls are simulated by switching to service_role with an
-- explicit household_id/user_id in the payload (exactly what
-- process-sms-inbox and scan-gmail send); webapp calls by switching to
-- `authenticated` with a JWT subject, so RLS is really in force.

\set ON_ERROR_STOP on
\pset pager off
begin;

create schema dedupe_test;
grant usage on schema dedupe_test to authenticated, service_role;

create table dedupe_test.results (seq serial primary key, name text, ok boolean, detail text);
create table dedupe_test.ids (k text primary key, id uuid not null default gen_random_uuid());
insert into dedupe_test.ids (k) values ('a'), ('b'), ('c'), ('d'), ('h1'), ('h2');

create function dedupe_test.id(p_k text) returns uuid language sql stable security definer as $$
  select id from dedupe_test.ids where k = p_k
$$;

-- a, b share household h1; c is alone in h2; d has no household at all.
insert into auth.users (id, email)
select id, 'dedupe-test-' || k || '@example.invalid' from dedupe_test.ids where k in ('a', 'b', 'c', 'd');
insert into public.households (id, name, created_by) values
  (dedupe_test.id('h1'), 'dedupe test 1', dedupe_test.id('a')),
  (dedupe_test.id('h2'), 'dedupe test 2', dedupe_test.id('c'));
insert into public.household_members (household_id, user_id, role) values
  (dedupe_test.id('h1'), dedupe_test.id('a'), 'owner'),
  (dedupe_test.id('h1'), dedupe_test.id('b'), 'member'),
  (dedupe_test.id('h2'), dedupe_test.id('c'), 'owner');
insert into public.user_settings (user_id, default_currency, active_household_id) values
  (dedupe_test.id('a'), 'SGD', dedupe_test.id('h1')),
  (dedupe_test.id('b'), 'SGD', dedupe_test.id('h1')),
  (dedupe_test.id('c'), 'SGD', dedupe_test.id('h2')),
  (dedupe_test.id('d'), 'SGD', null);

create function dedupe_test.ok(p_name text, p_ok boolean, p_detail text default null)
returns void language sql security definer as $$
  insert into dedupe_test.results (name, ok, detail) values (p_name, coalesce(p_ok, false), p_detail)
$$;
create function dedupe_test.eq(p_name text, p_got text, p_want text)
returns void language sql as $$
  select dedupe_test.ok(p_name, p_got is not distinct from p_want,
                        case when p_got is distinct from p_want
                             then 'got ' || coalesce(p_got, 'NULL') || ', want ' || coalesce(p_want, 'NULL') end)
$$;

-- Who is calling.
create function dedupe_test.as_admin() returns void language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);
end $$;
create function dedupe_test.as_service() returns void language plpgsql as $$
begin
  perform set_config('role', 'service_role', true);
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
end $$;
create function dedupe_test.as_user(p_k text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', dedupe_test.id(p_k), 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

-- All test receipts, seen past RLS.
create function dedupe_test.n() returns integer language sql security definer as $$
  select count(*)::integer from public.receipts
  where user_id in (select id from dedupe_test.ids)
$$;
create function dedupe_test.row_of(p_id uuid) returns public.receipts language sql security definer as $$
  select * from public.receipts where id = p_id
$$;
create function dedupe_test.reset() returns void language plpgsql as $$
begin
  perform dedupe_test.as_admin();
  delete from public.receipts where user_id in (select id from dedupe_test.ids);
end $$;

-- A receipt insert body, shaped like the ones the three pipelines build.
-- p_extra: top-level overrides (card_last4, gmail_message_id, reviewed_at...)
-- plus raw_text / receipt_amount / receipt_currency / line_items, which go
-- inside raw_ocr_json.
create function dedupe_test.receipt(
  p_source text, p_merchant text, p_date text, p_total numeric, p_extra jsonb default '{}'::jsonb
) returns jsonb language sql stable as $$
  select jsonb_build_object(
           'merchant', p_merchant, 'date', p_date, 'total', p_total, 'currency', 'SGD',
           'file_url', null, 'category', 'Miscellaneous', 'card_last4', null, 'card_bank', null,
           'visibility', 'household', 'source', p_source, 'comment', null,
           'raw_ocr_json', jsonb_build_object(
             'raw_text', coalesce(p_extra->>'raw_text', ''),
             'receipt_amount', coalesce(p_extra->>'receipt_amount', p_total::text),
             'receipt_currency', coalesce(p_extra->>'receipt_currency', 'SGD'),
             'default_currency', 'SGD',
             'card_last4', coalesce(p_extra->>'card_last4', ''),
             'card_bank', coalesce(p_extra->>'card_bank', ''),
             'line_items', coalesce(p_extra->'line_items', '[]'::jsonb)))
         || (p_extra - 'raw_text' - 'receipt_amount' - 'receipt_currency' - 'line_items')
$$;
-- The same, as an edge function sends it: explicit owner.
create function dedupe_test.edge(
  p_user text, p_source text, p_merchant text, p_date text, p_total numeric, p_extra jsonb default '{}'::jsonb
) returns jsonb language sql stable as $$
  select dedupe_test.receipt(p_source, p_merchant, p_date, p_total,
           p_extra || jsonb_build_object(
             'user_id', dedupe_test.id(p_user),
             'household_id', (select household_id from public.household_members
                              where user_id = dedupe_test.id(p_user) limit 1)))
$$;

-- ===========================================================================
-- 1. Merchant name comparison
-- ===========================================================================
do $$ begin
  perform dedupe_test.eq('merchant: same name, different case/punctuation', public.receipt_merchant_score('McDonald''s', 'MCDONALDS')::text, '3');
  perform dedupe_test.eq('merchant: one contains the other', public.receipt_merchant_score('Novowatt', 'NOVOWATT EV CHARGING SINGAPORE SGP')::text, '3');
  perform dedupe_test.eq('merchant: short whole word contained', public.receipt_merchant_score('BP', 'BP SINGAPORE')::text, '3');
  perform dedupe_test.eq('merchant: run-together containment', public.receipt_merchant_score('GRAB*A-7XYZ', 'Grab')::text, '3');
  perform dedupe_test.eq('merchant: shared distinctive word only', public.receipt_merchant_score('NTUC FP-XTRA', 'FairPrice Xtra')::text, '1');
  perform dedupe_test.eq('merchant: nothing in common', public.receipt_merchant_score('Starbucks', 'Shell')::text, '0');
  perform dedupe_test.eq('merchant: only generic words in common', public.receipt_merchant_score('ABC Trading Pte Ltd Singapore', 'XYZ Singapore Pte Ltd')::text, '0');
  perform dedupe_test.eq('merchant: tiny fragment is not containment', public.receipt_merchant_score('ab', 'grab')::text, '0');
  perform dedupe_test.eq('merchant: empty never matches', public.receipt_merchant_score('', 'Shell')::text, '0');
  perform dedupe_test.eq('merchant: null never matches', public.receipt_merchant_score(null, null)::text, '0');
  perform dedupe_test.eq('bank-ish: bank name', public.receipt_merchant_is_bank('UOB')::text, 'true');
  perform dedupe_test.eq('bank-ish: bank name with suffix', public.receipt_merchant_is_bank('DBS Bank Ltd')::text, 'true');
  perform dedupe_test.eq('bank-ish: matches the row''s card_bank', public.receipt_merchant_is_bank('United Overseas Bank', 'United Overseas Bank')::text, 'true');
  perform dedupe_test.eq('bank-ish: blank', public.receipt_merchant_is_bank('')::text, 'true');
  perform dedupe_test.eq('bank-ish: a real merchant is not', public.receipt_merchant_is_bank('TIPSY COW Singapore SGP', 'UOB')::text, 'false');
  perform dedupe_test.eq('bank-ish: merchant merely starting with a bank word is not', public.receipt_merchant_is_bank('Trust Pharmacy')::text, 'false');
end $$;

-- ===========================================================================
-- 2. SMS pipeline (service_role)
-- ===========================================================================
do $$ declare r jsonb; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOUFU PTE LTD', '2026-09-27T04:55:00.000Z', 7.50,
         '{"raw_text":"UOB: SGD 7.50 at KOUFU PTE LTD on 27 Sep 12:55 card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('sms: first alert is inserted', r->>'action', 'inserted');
  x := dedupe_test.row_of((r->>'receipt_id')::uuid);
  perform dedupe_test.eq('sms: stored with the explicit owner', x.user_id::text, dedupe_test.id('a')::text);
  perform dedupe_test.eq('sms: stored in the household', x.household_id::text, dedupe_test.id('h1')::text);
  perform dedupe_test.eq('sms: stored date', x.date::date::text, '2026-09-27');
  perform dedupe_test.eq('sms: stays unreviewed', (x.reviewed_at is null)::text, 'true');

  -- the same alert reaches the other household phone
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'KOUFU PTE LTD', '2026-09-27T04:55:00.000Z', 7.50,
         '{"raw_text":"UOB: SGD 7.50 at KOUFU PTE LTD on 27 Sep 12:55 card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('sms: same alert on a second phone is skipped', r->>'action', 'skipped');
  perform dedupe_test.eq('sms: ...and reported as a duplicate', r->>'reason', 'duplicate');

  -- same text, but this time the parser read the bank as the merchant, no
  -- card, and a slightly different amount
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'UOB', '2026-09-27T09:10:00.000Z', 7.05,
         '{"raw_text":"UOB:  SGD 7.50 at Koufu Pte Ltd on 27 Sep 12:55 card 1234"}'));
  perform dedupe_test.eq('sms: identical text still matches when the parse differs', r->>'action', 'skipped');
  perform dedupe_test.eq('sms: one receipt after three deliveries', dedupe_test.n()::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('sms block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- A daily identical charge must not be eaten by yesterday's.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-27T00:15:00.000Z', 1.09,
         '{"raw_text":"DBS: SGD 1.09 BUS/MRT 27 Sep 08:15 card 1234","card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T00:10:00.000Z', 1.09,
         '{"raw_text":"DBS: SGD 1.09 BUS/MRT 28 Sep 08:10 card 1234","card_last4":"1234"}'));
  perform dedupe_test.eq('sms: same fare on consecutive days is two receipts', r->>'action', 'inserted');
  perform dedupe_test.eq('sms: both days kept', dedupe_test.n()::text, '2');

  -- A bank text with no date in it is word-for-word the same every day.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOPITIAM', '2026-09-27T00:15:00.000Z', 4.20,
         '{"raw_text":"You spent SGD 4.20 at KOPITIAM with card ending 1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOPITIAM', '2026-09-28T00:15:00.000Z', 4.20,
         '{"raw_text":"You spent SGD 4.20 at KOPITIAM with card ending 1234"}'));
  perform dedupe_test.eq('sms: identical undated text on the next day is a new receipt', r->>'action', 'inserted');

  -- Known limit, unchanged: two different alerts, same merchant + amount + day.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T10:10:00.000Z', 1.09,
         '{"raw_text":"DBS: SGD 1.09 BUS/MRT 28 Sep 18:10 card 1234","card_last4":"1234"}'));
  perform dedupe_test.eq('sms: same merchant+amount twice in one day is treated as one', r->>'action', 'skipped');

  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T10:10:00.000Z', 1.11, '{}'));
  perform dedupe_test.eq('sms: 2 cents apart is a different charge', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T10:10:00.000Z', 1.10, '{}'));
  perform dedupe_test.eq('sms: 1 cent apart is the same charge', r->>'action', 'skipped');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('sms daily block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 3. SMS + email for one charge
-- ===========================================================================
do $$ declare r jsonb; sms_id uuid; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NOVOWATT EV CHARGING SINGAPORE SGP', '2026-09-27T04:55:00.000Z', 23.40,
         '{"raw_text":"UOB: SGD 23.40 at NOVOWATT EV CHARGING SINGAPORE SGP 27 Sep card 1234","card_last4":"1234","card_bank":"UOB","comment":"Read from SMS"}'));
  sms_id := (r->>'receipt_id')::uuid;

  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40,
         '{"raw_text":"Email Subject: Your Novowatt receipt ... Total SGD 23.40","gmail_message_id":"msg-1","category":"Transport","comment":"Read from email"}'));
  perform dedupe_test.eq('sms+email: email is merged, not added', r->>'action', 'merged');
  perform dedupe_test.eq('sms+email: merged into the SMS row', r->>'receipt_id', sms_id::text);
  perform dedupe_test.eq('sms+email: still one receipt', dedupe_test.n()::text, '1');
  x := dedupe_test.row_of(sms_id);
  perform dedupe_test.eq('sms+email: unreviewed row takes the email merchant', x.merchant, 'Novowatt');
  perform dedupe_test.eq('sms+email: ...and category', x.category, 'Transport');
  perform dedupe_test.eq('sms+email: ...and source', x.source, 'gmail');
  perform dedupe_test.eq('sms+email: message id stamped', x.gmail_message_id, 'msg-1');
  perform dedupe_test.eq('sms+email: card digits from the SMS survive', x.card_last4, '1234');
  perform dedupe_test.eq('sms+email: card bank from the SMS survives', x.card_bank, 'UOB');
  perform dedupe_test.eq('sms+email: card digits kept in raw json too', x.raw_ocr_json::jsonb->>'card_last4', '1234');
  perform dedupe_test.eq('sms+email: raw text is now the email', left(x.raw_ocr_json::jsonb->>'raw_text', 14), 'Email Subject:');
  perform dedupe_test.eq('sms+email: SMS recorded as a merged source', x.raw_ocr_json::jsonb->'merged_from'->0->>'source', 'sms');
  perform dedupe_test.eq('sms+email: SMS text kept', left(x.raw_ocr_json::jsonb->'merged_from'->0->>'raw_text', 4), 'UOB:');
  perform dedupe_test.eq('sms+email: comments combined', (x.comment like 'Read from SMS%[Also seen via email] Read from email')::text, 'true');
  perform dedupe_test.eq('sms+email: still unreviewed', (x.reviewed_at is null)::text, 'true');
  perform dedupe_test.eq('sms+email: owner unchanged', x.user_id::text, dedupe_test.id('a')::text);

  -- scan-gmail re-lists the same message on its next run
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40,
         '{"raw_text":"Email Subject: Your Novowatt receipt ... Total SGD 23.40","gmail_message_id":"msg-1","comment":"Read from email"}'));
  perform dedupe_test.eq('sms+email: same email again is a no-op', r->>'reason', 'already_imported');
  x := dedupe_test.row_of(sms_id);
  perform dedupe_test.eq('sms+email: no double-append', jsonb_array_length(x.raw_ocr_json::jsonb->'merged_from')::text, '1');

  -- The hole: after the merge the row says "Novowatt"; the second phone's
  -- copy of the original alert must still be recognised.
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'NOVOWATT EV CHARGING SINGAPORE SGP', '2026-09-27T04:55:00.000Z', 23.40,
         '{"raw_text":"UOB: SGD 23.40 at NOVOWATT EV CHARGING SINGAPORE SGP 27 Sep card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('sms+email: second phone after the merge is skipped', r->>'action', 'skipped');
  perform dedupe_test.eq('sms+email: one receipt at the end', dedupe_test.n()::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('sms+email block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; sms_id uuid; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Merchant text shares nothing (SMS names the shop, the bank email names
  -- the bank) and the email carries no card: after merging, only the kept
  -- card digits can tie a later SMS copy to it.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'TRANSIT', '2026-09-27T04:55:00.000Z', 2.10,
         '{"raw_text":"UOB: SGD 2.10 TRANSIT 27 Sep card 1234","card_last4":"1234","card_bank":"UOB"}'));
  sms_id := (r->>'receipt_id')::uuid;
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-27T05:00:00.000Z', 2.10,
         '{"raw_text":"Email From: UOB ... card ending 1234 SGD 2.10","gmail_message_id":"msg-2","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('card: bank email merges into SMS on card alone', r->>'action', 'merged');
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'TRANSIT', '2026-09-27T04:55:00.000Z', 2.10,
         '{"raw_text":"(fwd) UOB: SGD 2.10 TRANSIT 27 Sep card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('card: reworded SMS copy still skipped via card', r->>'action', 'skipped');
  perform dedupe_test.eq('card: one receipt', dedupe_test.n()::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('card block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Email first, SMS second: the richer row stays exactly as it is.
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40,
         '{"raw_text":"Email Subject: Novowatt receipt","gmail_message_id":"msg-3"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NOVOWATT EV CHARGING', '2026-09-27T04:55:00.000Z', 23.40,
         '{"raw_text":"UOB: SGD 23.40 NOVOWATT EV CHARGING","card_last4":"1234"}'));
  perform dedupe_test.eq('email then sms: SMS is skipped', r->>'action', 'skipped');
  x := dedupe_test.row_of((r->>'receipt_id')::uuid);
  perform dedupe_test.eq('email then sms: email row untouched', x.merchant || '|' || x.source, 'Novowatt|gmail');
  perform dedupe_test.eq('email then sms: one receipt', dedupe_test.n()::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('email-then-sms block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Timezone skew: a 07:30 SGT purchase. The SMS is stored as the 28th, the
  -- email (parsed with its +08:00 offset) as the 27th. Different merchant
  -- text, same card.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'TRANSIT', '2026-09-28T07:30:00.000Z', 2.10,
         '{"raw_text":"UOB: SGD 2.10 TRANSIT 28 Sep 07:30 card 1234","card_last4":"1234","card_bank":"UOB"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-27T23:30:00.000Z', 2.10,
         '{"raw_text":"Email From: UOB card ending 1234","gmail_message_id":"msg-4","card_last4":"1234","card_bank":"United Overseas Bank"}'));
  perform dedupe_test.eq('skew: card match a calendar day apart is merged', r->>'action', 'merged');
  perform dedupe_test.eq('skew: one receipt', dedupe_test.n()::text, '1');
  perform dedupe_test.eq('skew: the receipt keeps its own date',
    (dedupe_test.row_of((r->>'receipt_id')::uuid)).date::date::text, '2026-09-28');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'TRANSIT', '2026-09-28T07:30:00.000Z', 2.10, '{"card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-26T07:30:00.000Z', 2.10, '{"gmail_message_id":"msg-5","card_last4":"1234"}'));
  perform dedupe_test.eq('skew: two days apart is a different charge', r->>'action', 'inserted');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('skew block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Daily fare, both an SMS and a bank email every day. Day 1's merged row
  -- must not swallow day 2's SMS just because card + amount match.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-27T00:15:00.000Z', 1.09,
         '{"raw_text":"UOB: SGD 1.09 BUS/MRT 27 Sep 08:15 card 1234","card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-27T00:16:00.000Z', 1.09,
         '{"raw_text":"UOB alert 27 Sep card 1234","gmail_message_id":"day1","card_last4":"1234"}'));
  perform dedupe_test.eq('daily: day 1 email merges into day 1 SMS', r->>'action', 'merged');
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T00:12:00.000Z', 1.09,
         '{"raw_text":"UOB: SGD 1.09 BUS/MRT 28 Sep 08:12 card 1234","card_last4":"1234"}'));
  perform dedupe_test.eq('daily: day 2 SMS is its own receipt', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-28T00:13:00.000Z', 1.09,
         '{"raw_text":"UOB alert 28 Sep card 1234","gmail_message_id":"day2","card_last4":"1234"}'));
  perform dedupe_test.eq('daily: day 2 email merges', r->>'action', 'merged');
  perform dedupe_test.eq('daily: ...into the day 2 receipt',
    (dedupe_test.row_of((r->>'receipt_id')::uuid)).date::date::text, '2026-09-28');
  perform dedupe_test.eq('daily: two receipts for two days', dedupe_test.n()::text, '2');

  -- Worst case for a daily charge: day 1 has only its SMS, and on day 2 the
  -- email is processed BEFORE that day's SMS, so the email's only candidate
  -- is yesterday's row. Whatever it does, day 2's SMS must still count.
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-27T00:15:00.000Z', 1.09,
         '{"raw_text":"UOB: SGD 1.09 BUS/MRT 27 Sep 08:15 card 1234","card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-09-28T00:13:00.000Z', 1.09,
         '{"raw_text":"UOB alert 28 Sep card 1234","gmail_message_id":"day2-first","card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'BUS/MRT', '2026-09-28T00:12:00.000Z', 1.09,
         '{"raw_text":"UOB: SGD 1.09 BUS/MRT 28 Sep 08:12 card 1234","card_last4":"1234"}'));
  perform dedupe_test.eq('daily: day 2 SMS survives an email that arrived first', r->>'action', 'inserted');
  perform dedupe_test.eq('daily: still one receipt per day', dedupe_test.n()::text, '2');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('daily block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; n integer; w text; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Reported false positive: two real restaurants, same card, same amount,
  -- a day apart, SMS and email. The card must not link two real names.
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'PESHWAIS PTE LTD', '2026-11-14T12:00:00.000Z', 48.00,
         '{"raw_text":"Email Subject: Your bill at Peshwais total SGD 48.00 card 1234","gmail_message_id":"pesh-1","card_last4":"1234","card_bank":"UOB"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'TIPSY COW Singapore SGP', '2026-11-15T13:00:00.000Z', 48.00,
         '{"raw_text":"UOB: SGD 48.00 at TIPSY COW Singapore SGP 15 Nov card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('two merchants: same card+amount, a day apart, SMS vs email: separate', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'PESHWAIS PTE LTD', '2026-11-15T09:00:00.000Z', 48.00,
         '{"raw_text":"UOB: SGD 48.00 at PESHWAIS PTE LTD 15 Nov card 1234","card_last4":"1234","card_bank":"UOB"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOPITIAM', '2026-11-15T10:00:00.000Z', 48.00,
         '{"raw_text":"UOB: SGD 48.00 at KOPITIAM 15 Nov card 1234","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('two merchants: same card+amount, same day, two SMS: separate', r->>'action', 'inserted');
  perform dedupe_test.as_admin();
  insert into public.receipts (merchant, date, total, source, user_id, household_id, card_last4, card_bank, raw_ocr_json)
  values ('TIPSY COW Singapore SGP', '2026-11-16', 61.30, 'sms', dedupe_test.id('a'), dedupe_test.id('h1'), '1234', 'UOB', '{"raw_text":"sms tipsy"}'),
         ('PESHWAIS PTE LTD', '2026-11-16', 61.30, 'gmail', dedupe_test.id('a'), dedupe_test.id('h1'), '1234', 'UOB', '{"raw_text":"email peshwais"}');
  select count(*) into n from public.receipt_duplicate_report(dedupe_test.id('h1')) where later_total = 61.30;
  perform dedupe_test.eq('two merchants: not in the duplicate report', n::text, '0');
  perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'UOB', '2026-11-16T05:00:00.000Z', 61.30,
         '{"raw_text":"UOB alert card 1234 SGD 61.30","gmail_message_id":"uob-x","card_last4":"1234","card_bank":"UOB"}'));
  perform dedupe_test.eq('bank-named email still matches on the card', r->>'action', 'skipped');
  select c.signals into w from public.receipt_duplicate_candidates(
    dedupe_test.edge('a', 'gmail', 'UOB', '2026-11-16T05:00:00.000Z', 61.30, '{"card_last4":"1234","card_bank":"UOB"}')) c limit 1;
  perform dedupe_test.eq('signals explain the match', w, 'same card 1234 (other side names the bank), same amount, same day');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('two-merchants block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 4. Amounts: foreign currency
-- ===========================================================================
do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Same USD 20.00, converted at two different daily rates.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'OPENAI', '2026-09-27T04:55:00.000Z', 26.80,
         '{"receipt_amount":"20","receipt_currency":"USD","raw_text":"USD 20.00 at OPENAI card 1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'OpenAI', '2026-09-28T01:00:00.000Z', 26.95,
         '{"receipt_amount":"20.00","receipt_currency":"USD","gmail_message_id":"fx-1"}'));
  perform dedupe_test.eq('fx: same original amount, different converted totals', r->>'action', 'merged');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- SMS in USD, email shows what the bank billed in SGD.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'OPENAI', '2026-09-27T04:55:00.000Z', 26.80,
         '{"receipt_amount":"20","receipt_currency":"USD"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'OpenAI', '2026-09-27T05:00:00.000Z', 27.41,
         '{"receipt_amount":"27.41","receipt_currency":"SGD","gmail_message_id":"fx-2"}'));
  perform dedupe_test.eq('fx: USD vs billed SGD within 4% is one charge', r->>'action', 'merged');
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'OpenAI', '2026-09-27T05:00:00.000Z', 29.00,
         '{"receipt_amount":"29.00","receipt_currency":"SGD","gmail_message_id":"fx-3"}'));
  perform dedupe_test.eq('fx: 8% apart is a different charge', r->>'action', 'inserted');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'OPENAI', '2026-09-27T04:55:00.000Z', 26.80,
         '{"receipt_amount":"20","receipt_currency":"USD"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Lazada', '2026-09-27T05:00:00.000Z', 27.00,
         '{"receipt_amount":"27.00","receipt_currency":"SGD","gmail_message_id":"fx-4"}'));
  perform dedupe_test.eq('fx: near amount but unrelated merchant is not merged', r->>'action', 'inserted');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- Same currency on both sides: no FX allowance at all.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'FAIRPRICE', '2026-09-27T04:55:00.000Z', 26.80, '{}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'FairPrice', '2026-09-27T05:00:00.000Z', 26.95, '{"gmail_message_id":"fx-5"}'));
  perform dedupe_test.eq('fx: same-currency near miss is two receipts', r->>'action', 'inserted');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('fx block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 5. Merchant wording across sources
-- ===========================================================================
do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NTUC FP-XTRA', '2026-09-27T04:55:00.000Z', 84.15, '{"raw_text":"DBS: SGD 84.15 NTUC FP-XTRA 27 Sep"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'FairPrice Xtra', '2026-09-27T05:00:00.000Z', 84.15, '{"gmail_message_id":"m-1"}'));
  perform dedupe_test.eq('wording: shared word across SMS and email merges', r->>'action', 'merged');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- ...but between two SMS a shared word is not enough (two outlets).
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'STARBUCKS CHANGI', '2026-09-27T04:55:00.000Z', 8.90, '{"raw_text":"SGD 8.90 STARBUCKS CHANGI 27 Sep 12:55"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'STARBUCKS TAMPINES', '2026-09-27T09:55:00.000Z', 8.90, '{"raw_text":"SGD 8.90 STARBUCKS TAMPINES 27 Sep 17:55"}'));
  perform dedupe_test.eq('wording: two outlets by SMS stay separate', r->>'action', 'inserted');

  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'SHELL', '2026-09-27T04:55:00.000Z', 50.00, '{}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Lazada', '2026-09-27T05:00:00.000Z', 50.00, '{"gmail_message_id":"m-2"}'));
  perform dedupe_test.eq('wording: same amount+day, unrelated merchants, no card: separate', r->>'action', 'inserted');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('wording block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 6. Scope: never across households
-- ===========================================================================
do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOUFU', '2026-09-27T04:55:00.000Z', 7.50, '{"raw_text":"UOB: SGD 7.50 at KOUFU 27 Sep card 1234","card_last4":"1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('c', 'sms', 'KOUFU', '2026-09-27T04:55:00.000Z', 7.50, '{"raw_text":"UOB: SGD 7.50 at KOUFU 27 Sep card 1234","card_last4":"1234"}'));
  perform dedupe_test.eq('scope: identical charge in another household is inserted', r->>'action', 'inserted');
  -- no household at all: scoped to the user
  r := public.ingest_receipt(dedupe_test.edge('d', 'sms', 'KOUFU', '2026-09-27T04:55:00.000Z', 7.50, '{"raw_text":"UOB: SGD 7.50 at KOUFU 27 Sep card 1234"}'));
  perform dedupe_test.eq('scope: user without a household is inserted', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('d', 'sms', 'KOUFU', '2026-09-27T04:55:00.000Z', 7.50, '{"raw_text":"UOB: SGD 7.50 at KOUFU 27 Sep card 1234"}'));
  perform dedupe_test.eq('scope: ...and deduplicated against their own rows', r->>'action', 'skipped');
  perform dedupe_test.eq('scope: three receipts, one per scope', dedupe_test.n()::text, '3');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('scope block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 7. Refunds
-- ===========================================================================
do $$ declare r jsonb; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'LAZADA', '2026-09-27T04:55:00.000Z', 30.00, '{"raw_text":"UOB: SGD 30.00 at LAZADA 27 Sep card 1234"}'));
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'LAZADA', '2026-09-27T08:00:00.000Z', -30.00, '{"raw_text":"UOB: refund of SGD 30.00 from LAZADA 27 Sep card 1234"}') - 'comment');
  perform dedupe_test.eq('refund: never matched against the charge', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'LAZADA', '2026-09-27T08:00:00.000Z', -30.00, '{"raw_text":"UOB: refund of SGD 30.00 from LAZADA 27 Sep card 1234"}'));
  perform dedupe_test.eq('refund: same refund alert on a second phone is skipped', r->>'action', 'skipped');
  perform dedupe_test.eq('refund: charge + one refund', dedupe_test.n()::text, '2');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('refund block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 8. A reviewed receipt is never overwritten
-- ===========================================================================
do $$ declare r jsonb; sms_id uuid; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'Novowatt (checked)', '2026-09-27T04:55:00.000Z', 23.40,
         '{"raw_text":"UOB: SGD 23.40 NOVOWATT","reviewed_at":"2026-09-27T06:00:00Z","category":"EV Charging","comment":"mine"}'));
  sms_id := (r->>'receipt_id')::uuid;
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40,
         '{"raw_text":"Email Subject: Novowatt receipt","gmail_message_id":"rev-1","category":"Transport","comment":"from email","line_items":[{"description":"12 kWh","amount":23.4}]}'));
  perform dedupe_test.eq('reviewed: email is merged', r->>'action', 'merged');
  x := dedupe_test.row_of(sms_id);
  perform dedupe_test.eq('reviewed: merchant untouched', x.merchant, 'Novowatt (checked)');
  perform dedupe_test.eq('reviewed: category untouched', x.category, 'EV Charging');
  perform dedupe_test.eq('reviewed: source untouched', x.source, 'sms');
  perform dedupe_test.eq('reviewed: still reviewed', (x.reviewed_at is not null)::text, 'true');
  perform dedupe_test.eq('reviewed: own raw text untouched', x.raw_ocr_json::jsonb->>'raw_text', 'UOB: SGD 23.40 NOVOWATT');
  perform dedupe_test.eq('reviewed: email recorded as merged source', x.raw_ocr_json::jsonb->'merged_from'->0->>'source', 'gmail');
  perform dedupe_test.eq('reviewed: email text attached', x.raw_ocr_json::jsonb->'merged_from'->0->>'raw_text', 'Email Subject: Novowatt receipt');
  perform dedupe_test.eq('reviewed: email line items attached', x.raw_ocr_json::jsonb->'merged_from'->0->'line_items'->0->>'description', '12 kWh');
  perform dedupe_test.eq('reviewed: comment appended', x.comment, E'mine\n\n[Also seen via email] from email');
  perform dedupe_test.eq('reviewed: message id stamped for idempotency', x.gmail_message_id, 'rev-1');

  r := public.ingest_receipt(dedupe_test.edge('b', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40,
         '{"raw_text":"Email Subject: Novowatt receipt","gmail_message_id":"rev-1","comment":"from email"}'));
  perform dedupe_test.eq('reviewed: same email via a housemate scan is a no-op', r->>'reason', 'already_imported');
  perform dedupe_test.eq('reviewed: one receipt', dedupe_test.n()::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('reviewed block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; sms_id uuid; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  -- A photo and an SMS of the same charge both already exist (kept separate
  -- by choice). The email is already covered by the photo: skip, and leave
  -- the SMS row alone.
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NOVOWATT', '2026-09-27T04:55:00.000Z', 23.40, '{}'));
  sms_id := (r->>'receipt_id')::uuid;
  r := public.ingest_receipt(dedupe_test.edge('a', 'photo', 'Novowatt', '2026-09-27T00:00:00.000Z', 23.40, '{"reviewed_at":"2026-09-27T06:00:00Z"}'), '{"mode":"separate"}');
  perform dedupe_test.eq('separate: explicit keep-separate inserts despite a match', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'Novowatt', '2026-09-27T05:02:00.000Z', 23.40, '{"gmail_message_id":"sep-1"}'));
  perform dedupe_test.eq('richer exists: email is skipped', r->>'action', 'skipped');
  perform dedupe_test.eq('richer exists: SMS row not merged into', (dedupe_test.row_of(sms_id)).source, 'sms');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('richer-exists block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 9. Odd payloads
-- ===========================================================================
do $$ declare r jsonb; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NO DATE', null, 5.00, '{}'));
  perform dedupe_test.eq('payload: no date still saves', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'NO DATE', null, 5.00, '{}'));
  perform dedupe_test.eq('payload: undated receipts are never matched', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'EXTRA', '2026-09-27T04:55:00.000Z', 5.00,
         '{"not_a_column":"x","receipt_amount":"5.00"}') || '{"visibility":null}'::jsonb);
  perform dedupe_test.eq('payload: unknown keys are ignored', r->>'action', 'inserted');
  x := dedupe_test.row_of((r->>'receipt_id')::uuid);
  perform dedupe_test.eq('payload: a null falls back to the column default', x.visibility, 'household');
  perform dedupe_test.eq('payload: line item nulls inside raw json survive',
    (public.ingest_receipt(dedupe_test.edge('a', 'photo', 'ITEMS', '2026-09-20T00:00:00.000Z', 9.00,
       '{"line_items":[{"description":"x","amount":null}]}'))->>'action'), 'inserted');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('payload block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 10. Webapp (authenticated, RLS on)
-- ===========================================================================
do $$ declare r jsonb; f jsonb; sms_id uuid; x public.receipts; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('b', 'sms', 'KOUFU PTE LTD', '2026-09-27T04:55:00.000Z', 7.50,
         '{"raw_text":"UOB: SGD 7.50 at KOUFU PTE LTD","card_last4":"1234","card_bank":"UOB"}'));
  sms_id := (r->>'receipt_id')::uuid;

  perform dedupe_test.as_user('a');
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Koufu', '2026-09-27T00:00:00.000Z', 7.50, '{}'));
  perform dedupe_test.eq('webapp: finds the housemate''s SMS receipt', f->>'id', sms_id::text);
  perform dedupe_test.eq('webapp: as a strong match', f->>'strength', 'strong');
  perform dedupe_test.eq('webapp: that is thinner than a photo', f->>'same_or_richer', 'false');

  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Food court lunch', '2026-09-28T00:00:00.000Z', 7.50, '{}'));
  perform dedupe_test.eq('webapp: same amount, unrelated name, next day is a weak match', f->>'strength', 'weak');
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Food court lunch', '2026-09-30T00:00:00.000Z', 7.50, '{}'));
  perform dedupe_test.eq('webapp: three days away is no match', (f is null)::text, 'true');

  -- plain save with only a weak match around: never merged silently
  r := public.ingest_receipt(dedupe_test.receipt('manual', 'Food court lunch', '2026-09-28T00:00:00.000Z', 7.50,
         '{"reviewed_at":"2026-09-28T03:00:00Z"}'), '{"never_skip":true}');
  perform dedupe_test.eq('webapp: weak match alone does not merge', r->>'action', 'inserted');
  x := dedupe_test.row_of((r->>'receipt_id')::uuid);
  perform dedupe_test.eq('webapp: owner stamped by the trigger', x.user_id::text, dedupe_test.id('a')::text);
  perform dedupe_test.eq('webapp: household stamped by the trigger', x.household_id::text, dedupe_test.id('h1')::text);

  -- "Merge into it"
  r := public.ingest_receipt(dedupe_test.receipt('photo', 'Koufu', '2026-09-26T00:00:00.000Z', 7.50,
         '{"reviewed_at":"2026-09-27T09:00:00Z","file_url":"a/receipt.jpg","category":"Dining","raw_text":"KOUFU  kopi 1.50  rice 6.00  TOTAL 7.50","comment":"lunch"}'),
       jsonb_build_object('mode', 'merge', 'merge_into', sms_id));
  perform dedupe_test.eq('webapp merge: merged', r->>'action', 'merged');
  x := dedupe_test.row_of(sms_id);
  perform dedupe_test.eq('webapp merge: photo fields win on an unreviewed row', x.merchant || '|' || x.category || '|' || x.source, 'Koufu|Dining|photo');
  perform dedupe_test.eq('webapp merge: now reviewed', (x.reviewed_at is not null)::text, 'true');
  perform dedupe_test.eq('webapp merge: the date the person confirmed wins', x.date::date::text, '2026-09-26');
  perform dedupe_test.eq('webapp merge: image attached', x.file_url, 'a/receipt.jpg');
  perform dedupe_test.eq('webapp merge: card from the SMS kept', x.card_last4 || '|' || x.card_bank, '1234|UOB');
  perform dedupe_test.eq('webapp merge: raw text is the photo OCR', left(x.raw_ocr_json::jsonb->>'raw_text', 5), 'KOUFU');
  perform dedupe_test.eq('webapp merge: SMS recorded as merged source', x.raw_ocr_json::jsonb->'merged_from'->0->>'source', 'sms');
  perform dedupe_test.eq('webapp merge: row still belongs to the housemate', x.user_id::text, dedupe_test.id('b')::text);

  -- The same paper receipt scanned again (the old check ignored photo rows).
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'KOUFU', '2026-09-26T00:00:00.000Z', 7.50, '{}'));
  perform dedupe_test.eq('webapp: a second scan of the same receipt is caught', f->>'id', sms_id::text);
  perform dedupe_test.eq('webapp: ...and flagged as already-have-it', f->>'same_or_richer', 'true');
  -- merging into a reviewed row only attaches raw content
  r := public.ingest_receipt(dedupe_test.receipt('photo', 'KOUFU (rescan)', '2026-09-27T00:00:00.000Z', 7.50,
         '{"reviewed_at":"2026-09-27T10:00:00Z","file_url":"a/second.jpg","raw_text":"second scan of the koufu receipt"}'),
       jsonb_build_object('mode', 'merge', 'merge_into', sms_id));
  x := dedupe_test.row_of(sms_id);
  perform dedupe_test.eq('webapp rescan: merchant untouched', x.merchant, 'Koufu');
  perform dedupe_test.eq('webapp rescan: first image kept', x.file_url, 'a/receipt.jpg');
  perform dedupe_test.eq('webapp rescan: second scan recorded', jsonb_array_length(x.raw_ocr_json::jsonb->'merged_from')::text, '2');
  -- a person's save is never dropped, even against an equal match
  r := public.ingest_receipt(dedupe_test.receipt('photo', 'KOUFU', '2026-09-27T00:00:00.000Z', 7.50,
         '{"reviewed_at":"2026-09-27T10:00:00Z"}'), '{"never_skip":true}');
  perform dedupe_test.eq('webapp: never_skip inserts rather than dropping', r->>'action', 'inserted');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('webapp block crashed', false, sqlerrm); end $$;

do $$ declare r jsonb; f jsonb; sms_id uuid; priv_id uuid; failed boolean := false; begin
  perform dedupe_test.reset(); perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'KOUFU', '2026-09-27T04:55:00.000Z', 7.50, '{}'));
  sms_id := (r->>'receipt_id')::uuid;

  -- another household cannot see, match or merge into it
  perform dedupe_test.as_user('c');
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Koufu', '2026-09-27T00:00:00.000Z', 7.50, '{}'));
  perform dedupe_test.eq('rls: other household finds nothing', (f is null)::text, 'true');
  r := public.ingest_receipt(dedupe_test.receipt('photo', 'Koufu', '2026-09-27T00:00:00.000Z', 7.50, '{}'), '{"never_skip":true}');
  perform dedupe_test.eq('rls: other household saves its own receipt', r->>'action', 'inserted');
  perform dedupe_test.eq('rls: ...into its own household',
    (dedupe_test.row_of((r->>'receipt_id')::uuid)).household_id::text, dedupe_test.id('h2')::text);
  begin
    r := public.ingest_receipt(dedupe_test.receipt('photo', 'Koufu', '2026-09-27T00:00:00.000Z', 7.50, '{}'),
           jsonb_build_object('mode', 'merge', 'merge_into', sms_id));
  exception when insufficient_privilege then failed := true; end;
  perform dedupe_test.eq('rls: merging into another household''s receipt is refused', failed::text, 'true');
  perform dedupe_test.eq('rls: ...and that receipt is unchanged', (dedupe_test.row_of(sms_id)).source, 'sms');

  -- a housemate's private receipt is invisible to the check
  perform dedupe_test.as_user('a');
  r := public.ingest_receipt(dedupe_test.receipt('manual', 'Secret gift', '2026-09-20T00:00:00.000Z', 99.00,
         '{"visibility":"private","reviewed_at":"2026-09-20T03:00:00Z"}'), '{"never_skip":true}');
  priv_id := (r->>'receipt_id')::uuid;
  perform dedupe_test.as_user('b');
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Secret gift', '2026-09-20T00:00:00.000Z', 99.00, '{}'));
  perform dedupe_test.eq('rls: a housemate''s private receipt is not revealed', (f is null)::text, 'true');
  perform dedupe_test.as_user('a');
  f := public.find_receipt_duplicate(dedupe_test.receipt('photo', 'Secret gift', '2026-09-20T00:00:00.000Z', 99.00, '{}'));
  perform dedupe_test.eq('rls: its owner still sees it', f->>'id', priv_id::text);

  failed := false;
  begin
    perform * from public.receipt_duplicate_report();
  exception when insufficient_privilege then failed := true; end;
  perform dedupe_test.eq('rls: the audit report is not callable from the app', failed::text, 'true');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('rls block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 11. Audit report over existing rows
-- ===========================================================================
do $$ declare n integer; begin
  perform dedupe_test.reset();
  -- two rows put in directly, bypassing the check (how old duplicates exist)
  insert into public.receipts (merchant, date, total, source, user_id, household_id, card_last4, raw_ocr_json)
  values ('TRANSIT', '2026-09-27', 2.10, 'sms', dedupe_test.id('a'), dedupe_test.id('h1'), '1234', '{"raw_text":"sms body transit 2.10 card 1234"}'),
         ('UOB', '2026-09-27', 2.10, 'gmail', dedupe_test.id('a'), dedupe_test.id('h1'), '1234', '{"raw_text":"email body"}'),
         ('Unrelated', '2026-09-27', 9.99, 'sms', dedupe_test.id('a'), dedupe_test.id('h1'), null, '{}');
  select count(*) into n from public.receipt_duplicate_report(dedupe_test.id('h1'));
  perform dedupe_test.eq('report: lists the existing duplicate pair once', n::text, '1');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('report block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- 12. An environment without the optional receipt_* columns
-- ===========================================================================
do $$ declare r jsonb; begin
  perform dedupe_test.reset();
  alter table public.receipts drop column if exists receipt_amount cascade;
  alter table public.receipts drop column if exists receipt_currency cascade;
  alter table public.receipts drop column if exists conversion_rate cascade;
  alter table public.receipts drop column if exists converted_total cascade;
  alter table public.receipts drop column if exists default_currency cascade;
  perform dedupe_test.as_service();
  r := public.ingest_receipt(dedupe_test.edge('a', 'sms', 'OPENAI', '2026-09-27T04:55:00.000Z', 26.80,
         '{"receipt_amount":"20","receipt_currency":"USD"}') || '{"receipt_amount":20,"receipt_currency":"USD","conversion_rate":1.34,"converted_total":26.8,"default_currency":"SGD"}'::jsonb);
  perform dedupe_test.eq('legacy schema: insert works without optional columns', r->>'action', 'inserted');
  r := public.ingest_receipt(dedupe_test.edge('a', 'gmail', 'OpenAI', '2026-09-27T05:00:00.000Z', 26.95,
         '{"receipt_amount":"20","receipt_currency":"USD","gmail_message_id":"leg-1"}') || '{"receipt_amount":20,"converted_total":26.95}'::jsonb);
  perform dedupe_test.eq('legacy schema: merge works without optional columns', r->>'action', 'merged');
exception when others then perform dedupe_test.as_admin(); perform dedupe_test.ok('legacy schema block crashed', false, sqlerrm); end $$;

-- ===========================================================================
-- Result
-- ===========================================================================
select dedupe_test.as_admin();
select case when ok then 'PASS' else 'FAIL' end as result, name, coalesce(detail, '') as detail
from dedupe_test.results order by ok desc, seq;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from dedupe_test.results;

do $$ declare bad integer; begin
  select count(*) into bad from dedupe_test.results where not ok;
  if bad > 0 then raise exception '% duplicate-check test(s) FAILED', bad; end if;
end $$;

rollback;
