-- multiuser-24: one atomic duplicate check + merge for every receipt load.
--
-- Why this exists
-- ---------------
-- Until now each ingestion path (process-sms-inbox, scan-gmail, the webapp's
-- Add Receipt) carried its own copy of the duplicate rule and did
-- "SELECT for a match, then INSERT" as two separate HTTP calls. That left
-- real holes, all of which produced two receipts for one charge:
--
--   1. A race. Both cron jobs fire on the same */15 tick. A bank SMS and the
--      email for the same charge are parsed side by side, each looks for a
--      match before the other has inserted, and both insert.
--   2. A merge erased the keys the next check needed. An email merged into an
--      unreviewed SMS row overwrote card_bank/card_last4 with the email's
--      NULLs and replaced the merchant, so the same alert from a second phone
--      no longer matched on merchant OR card.
--   3. The card rule needed the exact same stored day. One source storing the
--      local day and the other the UTC day (any purchase between midnight and
--      08:00 SGT) put them a day apart.
--   4. Totals were compared only after conversion. The same USD 20.00 charge
--      converted on two different days differs by more than a cent.
--   5. Merchant text had to be a substring. "NTUC FP-XTRA" vs "FairPrice
--      Xtra" shared nothing by that test.
--   6. Reversal SMS had no duplicate check at all.
--   7. Add Receipt only looked at SMS/email rows, so the same paper receipt
--      scanned twice (or by two people) was never caught.
--
-- What this does
-- --------------
-- ingest_receipt() takes the same JSON body the callers used to POST to
-- /receipts and, under a per-household advisory lock, finds a duplicate and
-- either merges, skips or inserts, in one transaction. Two loads of the same
-- charge can no longer interleave. find_receipt_duplicate() is the read-only
-- half, for the webapp's "Looks like a duplicate" prompt.
--
-- SECURITY INVOKER throughout: called by the webapp it sees exactly the rows
-- RLS shows that user; called by an edge function (service_role) it is scoped
-- by the household_id/user_id in the payload. Never across households.
--
-- Safe to re-run. Adds functions only: no table, column or data changes.
-- Run this BEFORE deploying the edge functions / webapp that call it (they
-- fall back to a plain insert if it is missing, which is the old unguarded
-- behaviour).
--
-- Tests: supabase-edge/tests/run-dedupe-tests.sh

begin;

-- Return types changed after the first release (signals / why columns), and
-- CREATE OR REPLACE can't change a return type.
drop function if exists public.receipt_duplicate_report(uuid);
drop function if exists public.receipt_duplicate_candidates(jsonb, uuid);

-- sms < gmail < manual = photo. A match is merged only into a strictly
-- thinner row; an equal-or-richer row already is the best copy.
create or replace function public.receipt_source_rank(p_source text)
returns integer language sql immutable as $$
  select case lower(coalesce(p_source, 'manual'))
    when 'sms' then 0 when 'gmail' then 1 else 2 end
$$;

-- 'photo' and 'manual' are the same kind of source (a person filled the form).
create or replace function public.receipt_source_kind(p_source text)
returns text language sql immutable as $$
  select case lower(coalesce(p_source, 'manual'))
    when 'sms' then 'sms' when 'gmail' then 'gmail' else 'manual' end
$$;

create or replace function public.receipt_safe_numeric(p text)
returns numeric language sql immutable as $$
  select case when p ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' then btrim(p)::numeric end
$$;

create or replace function public.receipt_merchant_tokens(p_merchant text)
returns text[] language sql immutable as $$
  select coalesce(array_agg(tok), '{}')
  from unnest(regexp_split_to_array(
         btrim(regexp_replace(lower(coalesce(p_merchant, '')), '[^[:alnum:]]+', ' ', 'g')),
         '\s+')) as u(tok)
  where tok <> ''
$$;

-- How alike two merchant names are:
--   3  same name, or one contains the other ("Novowatt" in "NOVOWATT EV
--      CHARGING SINGAPORE SGP"; "McDonald's" vs "MCDONALDS")
--   1  they only share one distinctive word ("NTUC FP-XTRA" / "FairPrice Xtra")
--   0  nothing in common
-- Level 1 is deliberately weaker: callers only accept it between two
-- different kinds of source, never SMS-vs-SMS or email-vs-email.
create or replace function public.receipt_merchant_score(p_a text, p_b text)
returns integer language plpgsql immutable as $$
declare
  ta text[] := public.receipt_merchant_tokens(p_a);
  tb text[] := public.receipt_merchant_tokens(p_b);
  ka text := array_to_string(ta, ' ');
  kb text := array_to_string(tb, ' ');
  ca text := array_to_string(ta, '');
  cb text := array_to_string(tb, '');
begin
  if ka = '' or kb = '' then return 0; end if;
  if ka = kb or ca = cb then return 3; end if;
  -- whole-word containment, any length ("BP" in "BP SINGAPORE")
  if position(' ' || ka || ' ' in ' ' || kb || ' ') > 0
     or position(' ' || kb || ' ' in ' ' || ka || ' ') > 0 then
    return 3;
  end if;
  -- run-together containment, but not for tiny fragments
  if (length(ca) >= 4 and position(ca in cb) > 0)
     or (length(cb) >= 4 and position(cb in ca) > 0) then
    return 3;
  end if;
  if exists (
    select 1 from unnest(ta) t
    where length(t) >= 4
      and t !~ '^[0-9]+$'
      and t = any(tb)
      and t <> all(array[
        'singapore','malaysia','india','pte','ltd','limited','private','company',
        'store','shop','mart','market','restaurant','cafe','coffee','food','foods',
        'online','payment','payments','service','services','international','group',
        'holdings','trading','enterprise','enterprises','bank','card','credit','debit',
        'visa','mastercard','amex','transfer','paynow','paylah','unknown','email',
        'subject','from','gmail','receipt','invoice','bill','confirmation','statement',
        'alert','notification','order','your','with','http','https'])
  ) then
    return 1;
  end if;
  return 0;
end $$;

-- True when a receipt's merchant isn't a real merchant name: blank, "unknown",
-- or just the bank (a bank's own alert email often names itself, e.g.
-- merchant "UOB" for a charge the SMS calls "TRANSIT"). Only then is the card
-- allowed to stand in for the merchant: two real, different merchant names
-- on the same card for the same amount are two purchases (e.g. two
-- restaurants on one card), not one.
create or replace function public.receipt_merchant_is_bank(
  p_merchant text, p_bank_a text default null, p_bank_b text default null
)
returns boolean language sql immutable as $$
  select array_length(public.receipt_merchant_tokens(p_merchant), 1) is null
      or array_to_string(public.receipt_merchant_tokens(p_merchant), ' ')
           in ('unknown', 'unknown bank', 'unknown merchant', 'na', 'n a', 'none')
      or (nullif(btrim(coalesce(p_bank_a, '')), '') is not null
          and public.receipt_merchant_score(p_merchant, p_bank_a) = 3)
      or (nullif(btrim(coalesce(p_bank_b, '')), '') is not null
          and public.receipt_merchant_score(p_merchant, p_bank_b) = 3)
      or array_to_string(public.receipt_merchant_tokens(p_merchant), ' ') ~
           ('^(uob|united overseas bank|dbs|dbs bank|posb|ocbc|ocbc bank|citi|citibank|hsbc|'
            || 'standard chartered|scb|maybank|amex|american express|trust|trust bank|gxs|'
            || 'boc|bank of china|icbc|cimb|rhb|hlb|hong leong bank|revolut|wise|youtrip|'
            || 'grabpay|paylah|paynow)( (bank|ltd|limited|singapore|sg|card|credit card|alert|alerts))*$')
$$;

-- Every existing receipt that could be the same charge as p_receipt (a JSON
-- object keyed by receipts column names, i.e. the insert body).
--
--   strength 'strong'  safe to act on unattended
--            'weak'    same amount, same day or the day either side, but
--                      nothing else ties them together. Only ever used to
--                      ask a person (Add Receipt), never to merge silently.
--
-- The rule, in one place:
--   * same sign (a refund never matches a charge), and
--   * same amount: totals within 0.01, OR the original-currency amounts
--     within 0.01, OR (two different currencies) totals within 4%, and
--   * the date within one day, and
--   * something identifying: the merchant, the card's last 4 digits, or the
--     very same message text.
-- Two messages of the same kind (two SMS, or a row that already absorbed an
-- SMS) must be on the same day, because the day-either-side allowance exists
-- for cross-source clock/timezone skew (a source with no date of its own
-- falls back to its UTC arrival time), not for the same alert twice.
create or replace function public.receipt_duplicate_candidates(
  p_receipt jsonb,
  p_exclude_id uuid default null
)
returns table (
  id uuid,
  strength text,
  score integer,
  day_gap integer,
  same_or_richer boolean,
  reviewed boolean,
  merchant text,
  receipt_date text,
  source text,
  signals text
)
language plpgsql stable
set search_path = public
as $$
declare
  v_new public.receipts%rowtype;
  v_raw jsonb;
  v_day date;
  v_household uuid;
  v_user uuid;
  v_kind text;
  v_rank integer;
  v_amount numeric;
  v_currency text;
  v_last4 text;
  v_text text;
begin
  v_new := jsonb_populate_record(null::public.receipts, p_receipt);
  v_day := v_new.date::date;
  if v_day is null or v_new.total is null then
    return;
  end if;
  v_raw := coalesce(v_new.raw_ocr_json::jsonb, '{}'::jsonb);
  v_household := v_new.household_id;
  v_user := v_new.user_id;
  v_kind := public.receipt_source_kind(v_new.source);
  v_rank := public.receipt_source_rank(v_new.source);
  v_amount := abs(coalesce(public.receipt_safe_numeric(v_raw->>'receipt_amount'),
                           public.receipt_safe_numeric(p_receipt->>'receipt_amount')));
  v_currency := upper(nullif(btrim(coalesce(v_raw->>'receipt_currency', p_receipt->>'receipt_currency', '')), ''));
  v_last4 := nullif(btrim(coalesce(v_new.card_last4, '')), '');
  v_text := nullif(btrim(regexp_replace(lower(coalesce(v_raw->>'raw_text', '')), '\s+', ' ', 'g')), '');
  -- too short to identify a message ("lunch")
  if length(v_text) < 20 then v_text := null; end if;

  return query
  with pool as (
    select r.id, r.merchant, r.date, r.total, r.source, r.reviewed_at, r.created_at,
           r.card_last4, r.card_bank, coalesce(r.raw_ocr_json::jsonb, '{}'::jsonb) as raw, to_jsonb(r) as doc
    from public.receipts r
    where (p_exclude_id is null or r.id <> p_exclude_id)
      -- Explicit scope when the caller names an owner (edge functions run as
      -- service_role, which bypasses RLS). The webapp sends neither, and RLS
      -- already limits it to the caller's own + household rows.
      and case
            when v_household is not null then r.household_id = v_household
            when v_user is not null then r.user_id = v_user
            else true
          end
      and r.date >= (v_day - 1) and r.date < (v_day + 2)
      and r.total is not null
      and sign(r.total) = sign(v_new.total)
  ),
  facts as (
    select p.*,
           abs(p.date::date - v_day) as gap,
           abs(coalesce(public.receipt_safe_numeric(p.raw->>'receipt_amount'),
                        public.receipt_safe_numeric(p.doc->>'receipt_amount'))) as amount,
           upper(nullif(btrim(coalesce(p.raw->>'receipt_currency', p.doc->>'receipt_currency', '')), '')) as cur,
           public.receipt_merchant_score(p.merchant, v_new.merchant) as mscore,
           -- same card, AND one side's "merchant" is really the bank or
           -- blank — the card never overrides two real, different names
           (v_last4 is not null and nullif(btrim(coalesce(p.card_last4, '')), '') = v_last4
             and (public.receipt_merchant_is_bank(p.merchant, p.card_bank, v_new.card_bank)
                  or public.receipt_merchant_is_bank(v_new.merchant, p.card_bank, v_new.card_bank))) as card_ok,
           -- every kind of source this row already holds
           (public.receipt_source_kind(p.source) = v_kind
             or exists (select 1 from jsonb_array_elements(
                          case when jsonb_typeof(p.raw->'merged_from') = 'array'
                               then p.raw->'merged_from' else '[]'::jsonb end) m
                        where public.receipt_source_kind(m->>'source') = v_kind)) as same_kind,
           (v_text is not null and (
              btrim(regexp_replace(lower(coalesce(p.raw->>'raw_text', '')), '\s+', ' ', 'g')) = v_text
              or exists (select 1 from jsonb_array_elements(
                           case when jsonb_typeof(p.raw->'merged_from') = 'array'
                                then p.raw->'merged_from' else '[]'::jsonb end) m
                         where btrim(regexp_replace(lower(coalesce(m->>'raw_text', '')), '\s+', ' ', 'g')) = v_text))) as text_same
    from pool p
  ),
  judged as (
    select f.*,
           (abs(f.total - v_new.total) <= 0.01
             or (f.amount is not null and v_amount is not null and f.cur is not null
                 and f.cur = v_currency and abs(f.amount - v_amount) <= 0.01)) as amount_exact,
           (f.cur is not null and v_currency is not null and f.cur <> v_currency
             and abs(f.total - v_new.total) <= 0.04 * greatest(abs(f.total), abs(v_new.total))) as amount_fx
    from facts f
  ),
  verdict as (
    select j.*,
           case
             -- the very same message (the same alert on two phones). Same day
             -- only: a bank text with no date in it reads identically
             -- tomorrow for tomorrow's identical charge.
             when j.text_same and j.gap = 0 then 'strong'
             when j.amount_exact and j.same_kind and v_kind = 'sms'
                  and j.gap = 0 and (j.mscore = 3 or j.card_ok) then 'strong'
             when j.amount_exact and j.same_kind and v_kind <> 'sms'
                  and ((j.mscore = 3) or (j.gap = 0 and j.card_ok)) then 'strong'
             when j.amount_exact and not j.same_kind
                  and (j.mscore >= 1 or j.card_ok) then 'strong'
             -- different currencies on the two sides: allow FX drift, but
             -- only with a solid identifier
             when j.amount_fx and not j.same_kind
                  and (j.mscore = 3 or j.card_ok) then 'strong'
             when j.amount_exact then 'weak'
           end as verdict_strength
    from judged j
  )
  select v.id,
         v.verdict_strength,
         (case when v.text_same then 4 else 0 end
           + v.mscore + case when v.card_ok then 2 else 0 end)::integer,
         v.gap::integer,
         public.receipt_source_rank(v.source) >= v_rank,
         v.reviewed_at is not null,
         v.merchant,
         v.date::text,
         v.source,
         concat_ws(', ',
           case when v.text_same then 'same message text' end,
           case v.mscore when 3 then 'same merchant' when 1 then 'shared word in merchant' end,
           case when v.card_ok then 'same card ' || v_last4 || ' (other side names the bank)' end,
           case when v.amount_exact then 'same amount'
                when v.amount_fx then 'amount within 4% (different currencies)' end,
           case v.gap when 0 then 'same day' else v.gap || ' day apart' end)
  from verdict v
  where v.verdict_strength is not null
  -- Best fit first: strong before weak, the nearest day, then "already have
  -- an equal-or-better copy" before "a thinner copy to complete", then a row
  -- still waiting for review, then the most identifiers in common.
  order by (v.verdict_strength = 'strong') desc,
           v.gap,
           (public.receipt_source_rank(v.source) >= v_rank) desc,
           (v.reviewed_at is not null),
           (case when v.text_same then 4 else 0 end
             + v.mscore + case when v.card_ok then 2 else 0 end) desc,
           v.created_at;
end $$;

-- Read-only: the best duplicate candidate for a receipt about to be saved,
-- or NULL. For the webapp's confirmation prompt.
create or replace function public.find_receipt_duplicate(p_receipt jsonb)
returns jsonb
language sql stable
set search_path = public
as $$
  select jsonb_build_object(
           'id', c.id, 'strength', c.strength, 'merchant', c.merchant,
           'date', c.receipt_date, 'source', c.source,
           'reviewed', c.reviewed, 'same_or_richer', c.same_or_richer)
  from public.receipt_duplicate_candidates(p_receipt) c
  limit 1
$$;

-- Folds p_receipt into the existing row p_existing_id.
--   * existing row not reviewed and the incoming source is richer: the
--     incoming read of the charge wins (as if it had arrived first), except
--     that card details the incoming side lacks are kept.
--   * otherwise (reviewed, or incoming no richer): the confirmed fields are
--     left alone; only raw content is attached.
-- Either way the other side's text is kept in raw_ocr_json.merged_from, so a
-- merge never loses information and the next arrival can still be matched.
-- Idempotent per p_ref (the Gmail message id).
create or replace function public.merge_receipt_payload(
  p_existing_id uuid,
  p_receipt jsonb,
  p_ref text default null
)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  v_old public.receipts%rowtype;
  v_new public.receipts%rowtype;
  v_old_raw jsonb;
  v_new_raw jsonb;
  v_history jsonb;
  v_entry jsonb;
  v_comment text;
  v_label text;
  v_wins boolean;
  v_patch jsonb;
  v_set text;
  v_rows integer;
begin
  select * into v_old from public.receipts where id = p_existing_id for update;
  if not found then
    raise exception 'Receipt % is not visible to the caller, so nothing can be merged into it', p_existing_id
      using errcode = '42501';
  end if;

  v_new := jsonb_populate_record(null::public.receipts, p_receipt);
  v_old_raw := coalesce(v_old.raw_ocr_json::jsonb, '{}'::jsonb);
  v_new_raw := coalesce(v_new.raw_ocr_json::jsonb, '{}'::jsonb);
  v_history := case when jsonb_typeof(v_old_raw->'merged_from') = 'array'
                    then v_old_raw->'merged_from' else '[]'::jsonb end;

  -- Same message handed over twice (scan-gmail re-lists its lookback window).
  if p_ref is not null and exists (
       select 1 from jsonb_array_elements(v_history) m
       where m->>'ref' = p_ref or m->>'merged_ref' = p_ref) then
    return true;
  end if;

  v_label := case public.receipt_source_kind(v_new.source)
               when 'gmail' then 'email' when 'sms' then 'SMS'
               else case when v_new.source = 'photo' then 'photo' else 'manual entry' end end;
  v_comment := case
    when nullif(btrim(coalesce(v_new.comment, '')), '') is null then v_old.comment
    when position(v_new.comment in coalesce(v_old.comment, '')) > 0 then v_old.comment
    when nullif(btrim(coalesce(v_old.comment, '')), '') is null then v_new.comment
    else v_old.comment || E'\n\n[Also seen via ' || v_label || '] ' || v_new.comment
  end;

  v_wins := v_old.reviewed_at is null
            and public.receipt_source_rank(v_new.source) > public.receipt_source_rank(v_old.source);

  if v_wins then
    -- The entry records what was replaced, so the receipt still shows both
    -- sources and the replaced text stays searchable/matchable.
    v_entry := jsonb_strip_nulls(jsonb_build_object(
      'source', v_old.source,
      'ref', v_old.gmail_message_id,
      'merged_at', now(),
      'raw_text', left(v_old_raw->>'raw_text', 4000),
      'merged_by', v_new.source,
      'merged_ref', p_ref));
    v_patch := (p_receipt - 'id' - 'user_id' - 'household_id' - 'created_at')
      || jsonb_build_object(
           'comment', v_comment,
           'file_url', coalesce(v_new.file_url, v_old.file_url),
           'gmail_message_id', coalesce(v_new.gmail_message_id, v_old.gmail_message_id),
           -- An email usually has no card on it; the SMS it replaces does.
           'card_last4', coalesce(nullif(btrim(coalesce(v_new.card_last4, '')), ''), v_old.card_last4),
           'card_bank', case when nullif(btrim(coalesce(v_new.card_last4, '')), '') is not null
                             then coalesce(nullif(btrim(coalesce(v_new.card_bank, '')), ''), v_old.card_bank)
                             else v_old.card_bank end,
           'updated_at', now(),
           -- An unattended import that is a day off from the row it completes
           -- keeps that row's date. Otherwise a merge could drag yesterday's
           -- receipt onto today, where it would then swallow today's own
           -- alert for an identical charge. A person's save (reviewed) is
           -- trusted on the date like everything else.
           'date', case when v_new.reviewed_at is null and v_old.date is not null
                        then to_jsonb(v_old.date) else p_receipt->'date' end,
           'raw_ocr_json', (v_new_raw
              || case when nullif(v_new_raw->>'card_last4', '') is null
                      then jsonb_build_object(
                             'card_last4', coalesce(v_old.card_last4, ''),
                             'card_bank', coalesce(v_old.card_bank, ''),
                             'extracted_digits', coalesce(v_old.card_last4, ''))
                      else '{}'::jsonb end
              || jsonb_build_object('merged_from', v_history || v_entry)));
  else
    v_entry := jsonb_strip_nulls(jsonb_build_object(
      'source', v_new.source,
      'ref', p_ref,
      'merged_at', now(),
      'raw_text', left(v_new_raw->>'raw_text', 4000),
      'line_items', case when jsonb_typeof(v_new_raw->'line_items') = 'array'
                              and jsonb_array_length(v_new_raw->'line_items') > 0
                         then v_new_raw->'line_items' end));
    v_patch := jsonb_build_object(
      'comment', v_comment,
      'file_url', coalesce(v_old.file_url, v_new.file_url),
      'gmail_message_id', coalesce(v_old.gmail_message_id, v_new.gmail_message_id),
      'updated_at', now(),
      'raw_ocr_json', v_old_raw || jsonb_build_object('merged_from', v_history || v_entry));
  end if;

  -- Only columns this database actually has (receipt_amount & co. are not on
  -- every environment), never the ownership columns.
  select string_agg(format('%1$I = x.%1$I', a.attname), ', ')
    into v_set
  from pg_attribute a
  where a.attrelid = 'public.receipts'::regclass
    and a.attnum > 0 and not a.attisdropped
    and v_patch ? a.attname
    and a.attname not in ('id', 'user_id', 'household_id', 'created_at');

  begin
    execute format(
      'update public.receipts r set %s from jsonb_populate_record(null::public.receipts, $1) x where r.id = $2',
      v_set) using v_patch, p_existing_id;
  exception when unique_violation then
    -- (user_id, gmail_message_id) is unique: this owner already has a
    -- receipt for that email. Keep everything else, drop only that stamp.
    v_patch := v_patch - 'gmail_message_id';
    select string_agg(format('%1$I = x.%1$I', a.attname), ', ')
      into v_set
    from pg_attribute a
    where a.attrelid = 'public.receipts'::regclass
      and a.attnum > 0 and not a.attisdropped
      and v_patch ? a.attname
      and a.attname not in ('id', 'user_id', 'household_id', 'created_at');
    execute format(
      'update public.receipts r set %s from jsonb_populate_record(null::public.receipts, $1) x where r.id = $2',
      v_set) using v_patch, p_existing_id;
  end;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'Receipt % could not be updated by the caller', p_existing_id
      using errcode = '42501';
  end if;
  return true;
end $$;

-- The single entry point for saving a new receipt.
--
-- p_receipt  the insert body (receipts column names).
-- p_options  mode        'auto' (default): act on a strong match by itself.
--                        'merge': fold into options.merge_into, no questions.
--                        'separate': the person said it is NOT a duplicate.
--            merge_into  receipt id, for mode 'merge'.
--            ref         idempotency key; defaults to gmail_message_id.
--            never_skip  true for a person's own save: an equal-or-richer
--                        match is inserted rather than dropped.
--
-- Returns { action: 'inserted' | 'merged' | 'skipped', receipt_id, reason,
--           match: { id, merchant, date, source, strength } }.
create or replace function public.ingest_receipt(
  p_receipt jsonb,
  p_options jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_new public.receipts%rowtype;
  v_mode text := coalesce(p_options->>'mode', 'auto');
  v_ref text;
  v_owner uuid;
  v_household uuid;
  v_lock_key text;
  v_existing uuid;
  v_match record;
  v_body jsonb;
  v_cols text;
  v_id uuid;
begin
  if p_receipt is null or jsonb_typeof(p_receipt) <> 'object' then
    raise exception 'ingest_receipt: p_receipt must be a JSON object';
  end if;
  if v_mode not in ('auto', 'merge', 'separate') then
    raise exception 'ingest_receipt: unknown mode %', v_mode;
  end if;

  v_new := jsonb_populate_record(null::public.receipts, p_receipt);
  v_ref := coalesce(nullif(p_options->>'ref', ''), v_new.gmail_message_id);

  -- Serialize every load for one household (the scope duplicates are judged
  -- in). The owner is resolved the way the receipts_set_owner trigger does.
  v_owner := coalesce(v_new.user_id, auth.uid());
  v_household := v_new.household_id;
  if v_household is null and v_owner is not null then
    select active_household_id into v_household
      from public.user_settings where user_id = v_owner;
    if v_household is null then
      select household_id into v_household
        from public.household_members where user_id = v_owner
        order by joined_at limit 1;
    end if;
  end if;
  v_lock_key := 'receipt-ingest:' || coalesce(v_household::text, v_owner::text, 'none');
  perform pg_advisory_xact_lock(hashtextextended(v_lock_key, 0));

  -- This exact email already became (or was folded into) a receipt.
  if v_ref is not null then
    select r.id into v_existing
    from public.receipts r
    where case
            when v_new.household_id is not null then r.household_id = v_new.household_id
            when v_new.user_id is not null then r.user_id = v_new.user_id
            else true
          end
      and (r.gmail_message_id = v_ref
           or exists (select 1 from jsonb_array_elements(
                        case when jsonb_typeof(r.raw_ocr_json::jsonb->'merged_from') = 'array'
                             then r.raw_ocr_json::jsonb->'merged_from' else '[]'::jsonb end) m
                      where m->>'ref' = v_ref or m->>'merged_ref' = v_ref))
    limit 1;
    if v_existing is not null then
      return jsonb_build_object('action', 'skipped', 'reason', 'already_imported',
                                'receipt_id', v_existing);
    end if;
  end if;

  if v_mode = 'merge' then
    v_existing := nullif(p_options->>'merge_into', '')::uuid;
    if v_existing is null then
      raise exception 'ingest_receipt: mode merge needs options.merge_into';
    end if;
    perform public.merge_receipt_payload(v_existing, p_receipt, v_ref);
    return jsonb_build_object('action', 'merged', 'reason', 'confirmed', 'receipt_id', v_existing);
  end if;

  if v_mode = 'auto' then
    -- Candidates come best fit first, so the first strong one decides.
    select c.* into v_match
    from public.receipt_duplicate_candidates(p_receipt) c
    where c.strength = 'strong'
    limit 1;
    if found and not v_match.same_or_richer then
      -- A thinner copy exists: complete it instead of adding a second row.
      perform public.merge_receipt_payload(v_match.id, p_receipt, v_ref);
      return jsonb_build_object(
        'action', 'merged', 'reason', 'duplicate', 'receipt_id', v_match.id,
        'match', jsonb_build_object('id', v_match.id, 'merchant', v_match.merchant,
                                    'date', v_match.receipt_date, 'source', v_match.source,
                                    'strength', v_match.strength));
    elsif found and not coalesce((p_options->>'never_skip')::boolean, false) then
      -- Already represented by an equal-or-richer receipt: nothing to add.
      return jsonb_build_object(
        'action', 'skipped', 'reason', 'duplicate', 'receipt_id', v_match.id,
        'match', jsonb_build_object('id', v_match.id, 'merchant', v_match.merchant,
                                    'date', v_match.receipt_date, 'source', v_match.source,
                                    'strength', v_match.strength));
    end if;
  end if;

  -- Insert. Top-level NULLs are dropped so column defaults and the
  -- receipts_set_owner trigger apply, and only real columns are named.
  select coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb) into v_body
  from jsonb_each(p_receipt) e
  where jsonb_typeof(e.value) <> 'null';

  select string_agg(quote_ident(a.attname), ', ') into v_cols
  from pg_attribute a
  where a.attrelid = 'public.receipts'::regclass
    and a.attnum > 0 and not a.attisdropped
    and v_body ? a.attname
    and a.attname not in ('id', 'created_at', 'updated_at');
  if v_cols is null then
    raise exception 'ingest_receipt: nothing to insert';
  end if;

  execute format(
    'insert into public.receipts (%1$s) select %1$s from jsonb_populate_record(null::public.receipts, $1) returning id',
    v_cols) using v_body into v_id;

  return jsonb_build_object('action', 'inserted', 'receipt_id', v_id,
                            'reason', case when v_mode = 'separate' then 'kept_separate' else 'new' end);
end $$;

-- Read-only audit: pairs of receipts already in the table that the rule
-- above would treat as one charge. Nothing is changed. Run as the database
-- owner in the SQL editor:
--   select * from public.receipt_duplicate_report();
create or replace function public.receipt_duplicate_report(p_household_id uuid default null)
returns table (
  household_id uuid,
  later_id uuid, later_source text, later_merchant text, later_date text, later_total numeric,
  earlier_id uuid, earlier_source text, earlier_merchant text, earlier_date text,
  strength text, why text
)
language sql stable
set search_path = public
as $$
  select r.household_id,
         r.id, r.source, r.merchant, r.date::text, r.total,
         c.id, c.source, c.merchant, c.receipt_date,
         c.strength, c.signals
  from public.receipts r
  cross join lateral public.receipt_duplicate_candidates(to_jsonb(r), r.id) c
  join public.receipts e on e.id = c.id
  where c.strength = 'strong'
    and (e.created_at, e.id) < (r.created_at, r.id)
    and (p_household_id is null or r.household_id = p_household_id)
  order by r.date desc, r.created_at desc
$$;

-- Supabase's default privileges hand every new public function to anon and
-- authenticated, so "from public" alone is not enough.
revoke all on function public.receipt_duplicate_candidates(jsonb, uuid) from public, anon;
revoke all on function public.find_receipt_duplicate(jsonb) from public, anon;
revoke all on function public.merge_receipt_payload(uuid, jsonb, text) from public, anon;
revoke all on function public.ingest_receipt(jsonb, jsonb) from public, anon;
revoke all on function public.receipt_duplicate_report(uuid) from public, anon, authenticated;

grant execute on function public.receipt_duplicate_candidates(jsonb, uuid) to authenticated, service_role;
grant execute on function public.find_receipt_duplicate(jsonb) to authenticated, service_role;
grant execute on function public.merge_receipt_payload(uuid, jsonb, text) to authenticated, service_role;
grant execute on function public.ingest_receipt(jsonb, jsonb) to authenticated, service_role;
grant execute on function public.receipt_duplicate_report(uuid) to service_role;

commit;

-- PostgREST caches the schema; make the new RPCs callable straight away.
notify pgrst, 'reload schema';
