--
-- PostgreSQL database dump
--

\restrict AqPT5DuxLTLTAs7DOWSLbL5wJXreb9hywneoVoUcUFjdDg6znB9bewKCXQ3crg6

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.6

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--



--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: ask_find_line_items(text, date, date, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_find_line_items(p_search text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_limit integer DEFAULT 30) RETURNS TABLE(receipt_date date, merchant text, description text, amount numeric)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select v.receipt_date, v.merchant, li->>'description', public.ask_to_numeric(li->>'amount')
  from public.ask_receipts v
  cross join lateral jsonb_array_elements(v.line_items) as li
  where (p_from is null or v.receipt_date >= p_from)
    and (p_to   is null or v.receipt_date <= p_to)
    and jsonb_typeof(li) = 'object'
    and public.ask_matches_all_words(li->>'description', p_search)
  order by v.receipt_date desc nulls last
  limit least(greatest(coalesce(p_limit, 30), 1), 100)
$$;


--
-- Name: ask_find_receipts(text, date, date, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_find_receipts(p_search text DEFAULT NULL::text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_category text DEFAULT NULL::text, p_limit integer DEFAULT 20) RETURNS TABLE(receipt_date date, merchant text, amount numeric, category text, card_bank text, card_last4 text, comment text)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select v.receipt_date, v.merchant, v.amount, v.category, v.card_bank, v.card_last4, v.comment
  from public.ask_receipts v
  where (p_from is null or v.receipt_date >= p_from)
    and (p_to   is null or v.receipt_date <= p_to)
    and (p_category is null or lower(v.category) = lower(p_category))
    and (coalesce(trim(p_search), '') = '' or public.ask_matches_all_words(
           concat_ws(' ', v.merchant, v.comment, v.raw_text, v.line_items::text), p_search))
  order by v.receipt_date desc nulls last
  limit least(greatest(coalesce(p_limit, 20), 1), 50)
$$;


--
-- Name: ask_line_item_summary(text, date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_line_item_summary(p_search text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date) RETURNS TABLE(times_bought bigint, receipts_with_item bigint, total_spent numeric, first_date date, last_date date, other_receipts_mentioning bigint)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  with scoped as (
    select v.* from public.ask_receipts v
    where (p_from is null or v.receipt_date >= p_from)
      and (p_to   is null or v.receipt_date <= p_to)
  ), items as (
    select s.id, s.receipt_date, public.ask_to_numeric(li->>'amount') as amount
    from scoped s
    cross join lateral jsonb_array_elements(s.line_items) as li
    where jsonb_typeof(li) = 'object'
      and public.ask_matches_all_words(li->>'description', p_search)
  )
  select (select count(*) from items),
         (select count(distinct id) from items),
         (select round(sum(amount), 2) from items),
         (select min(receipt_date) from items),
         (select max(receipt_date) from items),
         (select count(*) from scoped s
           where public.ask_matches_all_words(s.raw_text, p_search)
             and s.id not in (select id from items))
$$;


--
-- Name: ask_matches_all_words(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_matches_all_words(p_text text, p_search text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    AS $$
  select coalesce(trim(p_search), '') <> ''
     and not exists (
       select 1 from regexp_split_to_table(lower(trim(p_search)), '\s+') as w
       where position(w in lower(coalesce(p_text, ''))) = 0)
$$;


--
-- Name: ask_receipt_local_date(anyelement); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_receipt_local_date(p_date anyelement) RETURNS date
    LANGUAGE sql STABLE
    AS $$
  select (p_date::text::timestamptz at time zone 'Asia/Singapore')::date
$$;


--
-- Name: ask_spending_by_category(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_spending_by_category(p_from date, p_to date) RETURNS TABLE(category text, total numeric, receipt_count bigint, uncounted_receipts bigint)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select coalesce(v.category, 'Uncategorised'), round(sum(v.amount), 2), count(*),
         count(*) filter (where v.amount is null)
  from public.ask_receipts v
  where v.receipt_date between p_from and p_to
    and coalesce(v.category, '') not in ('Local Transfer', 'Credit Card Bill Payment')
  group by 1
  order by 2 desc nulls last
$$;


--
-- Name: ask_spending_by_month(date, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_spending_by_month(p_from date, p_to date, p_category text DEFAULT NULL::text) RETURNS TABLE(month text, total numeric, receipt_count bigint, uncounted_receipts bigint)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select to_char(v.receipt_date, 'YYYY-MM'), round(sum(v.amount), 2), count(*),
         count(*) filter (where v.amount is null)
  from public.ask_receipts v
  where v.receipt_date between p_from and p_to
    and coalesce(v.category, '') not in ('Local Transfer', 'Credit Card Bill Payment')
    and (p_category is null or lower(v.category) = lower(p_category))
  group by 1
  order by 1
$$;


--
-- Name: ask_to_numeric(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_to_numeric(p_text text) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    AS $_$
  select case when trim(p_text) ~ '^[-+]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][-+]?[0-9]+)?$'
              then trim(p_text)::numeric end
$_$;


--
-- Name: ask_top_merchants(date, date, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ask_top_merchants(p_from date, p_to date, p_category text DEFAULT NULL::text, p_limit integer DEFAULT 10) RETURNS TABLE(merchant text, total numeric, receipt_count bigint, uncounted_receipts bigint)
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select max(v.merchant), round(sum(v.amount), 2), count(*),
         count(*) filter (where v.amount is null)
  from public.ask_receipts v
  where v.receipt_date between p_from and p_to
    and v.merchant is not null
    and coalesce(v.category, '') not in ('Local Transfer', 'Credit Card Bill Payment')
    and (p_category is null or lower(v.category) = lower(p_category))
  group by lower(trim(v.merchant))
  order by 2 desc nulls last
  limit least(greatest(coalesce(p_limit, 10), 1), 25)
$$;


--
-- Name: create_sms_ingest_token(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_sms_ingest_token(p_label text DEFAULT NULL::text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions'
    AS $$
declare raw_token text;
begin
  if auth.uid() is null then
    raise exception 'not authenticated';
  end if;
  raw_token := 'sms_' || encode(gen_random_bytes(24), 'hex');
  insert into public.sms_ingest_tokens (user_id, token_hash, label)
  values (auth.uid(), encode(digest(raw_token, 'sha256'), 'hex'), p_label);
  return raw_token;  -- shown once; only the hash is retained
end $$;


--
-- Name: current_household_ids(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_household_ids() RETURNS SETOF uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select household_id from public.household_members where user_id = auth.uid()
$$;


--
-- Name: delete_gmail_refresh_token(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_gmail_refresh_token(p_user_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'vault'
    AS $$
begin
  delete from vault.secrets where name = 'gmail_refresh_' || p_user_id::text;
end $$;


--
-- Name: get_gmail_refresh_token(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_gmail_refresh_token(p_user_id uuid) RETURNS text
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'vault'
    AS $$
  select decrypted_secret from vault.decrypted_secrets
  where name = 'gmail_refresh_' || p_user_id::text
$$;


--
-- Name: household_peer_ids(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.household_peer_ids() RETURNS SETOF uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select distinct m.user_id
  from public.household_members m
  where m.household_id in (
    select household_id from public.household_members where user_id = auth.uid()
  )
$$;


--
-- Name: is_household_owner(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_household_owner(hid uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from public.household_members
    where household_id = hid and user_id = auth.uid() and role = 'owner'
  )
$$;


--
-- Name: is_visible_receipt(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_visible_receipt(p_user_id uuid, p_household_id uuid, p_visibility text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select p_user_id = auth.uid()
      or (p_visibility = 'household'
          and p_household_id is not null
          and p_household_id in (select household_id
                                 from public.household_members
                                 where user_id = auth.uid()))
$$;


--
-- Name: learn_receipt_correction(uuid, text, text, text, text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.learn_receipt_correction(p_household_id uuid, p_merchant_keyword text, p_corrected_merchant text, p_corrected_category text, p_corrected_currency text, p_corrected_card_last4 text, p_corrected_card_bank text, p_note text) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if length(trim(coalesce(p_merchant_keyword, ''))) < 3 then
    return;
  end if;

  insert into public.receipt_correction_rules (
    household_id, merchant_keyword, corrected_merchant, corrected_category,
    corrected_currency, corrected_card_last4, corrected_card_bank, note
  )
  values (
    p_household_id, lower(trim(p_merchant_keyword)), p_corrected_merchant, p_corrected_category,
    p_corrected_currency, p_corrected_card_last4, p_corrected_card_bank, p_note
  )
  on conflict (household_id, merchant_keyword) do update set
    corrected_merchant = excluded.corrected_merchant,
    corrected_category = excluded.corrected_category,
    corrected_currency = excluded.corrected_currency,
    corrected_card_last4 = excluded.corrected_card_last4,
    corrected_card_bank = excluded.corrected_card_bank,
    note = excluded.note,
    learned_at = now(),
    use_count = 0;
end $$;


--
-- Name: match_correction_rules(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.match_correction_rules(p_household_id uuid, p_raw_text text) RETURNS jsonb
    LANGUAGE sql
    SET search_path TO 'public'
    AS $$
  with matched as (
    select id, merchant_keyword, corrected_merchant, corrected_category,
           corrected_currency, corrected_card_last4, corrected_card_bank, note
    from public.receipt_correction_rules
    where household_id = p_household_id
      and position(merchant_keyword in lower(coalesce(p_raw_text, ''))) > 0
    order by learned_at desc
    limit 12
  ),
  bumped as (
    update public.receipt_correction_rules r
    set use_count = r.use_count + 1
    from matched m
    where r.id = m.id
    returning r.id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'merchant_keyword', merchant_keyword,
    'corrected_merchant', corrected_merchant,
    'corrected_category', corrected_category,
    'corrected_currency', corrected_currency,
    'corrected_card_last4', corrected_card_last4,
    'corrected_card_bank', corrected_card_bank,
    'note', note
  )), '[]'::jsonb)
  from matched
$$;


--
-- Name: rename_household_category(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rename_household_category(p_id uuid, p_new_name text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions'
    AS $$
declare
  v_household_id uuid;
  v_old_name text;
  v_new_name text := trim(coalesce(p_new_name, ''));
begin
  if v_new_name = '' then
    raise exception 'Category name cannot be empty';
  end if;

  select household_id, name into v_household_id, v_old_name
  from public.household_categories
  where id = p_id;

  if v_household_id is null
     or v_household_id not in (select public.current_household_ids()) then
    raise exception 'Category not found';
  end if;

  if v_old_name = v_new_name then
    return;
  end if;

  if exists (
    select 1 from public.household_categories
    where household_id = v_household_id
      and id <> p_id
      and lower(name) = lower(v_new_name)
  ) then
    raise exception '"%" already exists', v_new_name;
  end if;

  update public.household_categories
  set name = v_new_name
  where id = p_id;

  update public.receipts
  set category = v_new_name
  where household_id = v_household_id
    and category = v_old_name;

  update public.receipt_correction_rules
  set corrected_category = v_new_name
  where household_id = v_household_id
    and corrected_category = v_old_name;
end;
$$;


--
-- Name: set_app_settings_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_app_settings_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


--
-- Name: set_gmail_refresh_token(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_gmail_refresh_token(p_user_id uuid, p_token text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'vault'
    AS $$
declare
  v_name text := 'gmail_refresh_' || p_user_id::text;
  v_id   uuid;
begin
  select id into v_id from vault.secrets where name = v_name;
  if v_id is null then
    perform vault.create_secret(p_token, v_name, 'Gmail refresh token');
  else
    perform vault.update_secret(v_id, p_token);
  end if;
end $$;


--
-- Name: set_payment_method_household(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_payment_method_household() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if new.household_id is null then
    select active_household_id into new.household_id
      from public.user_settings where user_id = auth.uid();

    if new.household_id is null then
      select household_id into new.household_id
        from public.household_members where user_id = auth.uid()
        order by joined_at limit 1;
    end if;
  end if;
  return new;
end $$;


--
-- Name: set_receipt_owner(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_receipt_owner() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if new.user_id is null then
    new.user_id := auth.uid();
  end if;

  if new.household_id is null and new.user_id is not null then
    select active_household_id into new.household_id
      from public.user_settings where user_id = new.user_id;

    if new.household_id is null then
      select household_id into new.household_id
        from public.household_members where user_id = new.user_id
        order by joined_at limit 1;
    end if;
  end if;

  return new;
end $$;


--
-- Name: set_sms_inbox_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_sms_inbox_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


--
-- Name: storage_owner_uuid(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.storage_owner_uuid(object_name text) RETURNS uuid
    LANGUAGE plpgsql IMMUTABLE
    AS $$
begin
  return (storage.foldername(object_name))[1]::uuid;
exception when others then
  return null;
end $$;


--
-- Name: touch_user_settings_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.touch_user_settings_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin
  new.updated_at = now();
  return new;
end $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: app_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_settings (
    key text NOT NULL,
    value jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: receipts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.receipts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    merchant text,
    date date,
    total numeric(12,2),
    currency text,
    category text,
    file_url text,
    raw_ocr_json jsonb DEFAULT '{}'::jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    card_last4 text,
    card_bank text,
    user_id uuid NOT NULL,
    household_id uuid,
    visibility text DEFAULT 'household'::text NOT NULL,
    source text DEFAULT 'manual'::text NOT NULL,
    reviewed_at timestamp with time zone,
    reviewed_by uuid,
    gmail_message_id text,
    reversal_of_receipt_id uuid,
    transfer_from_bank text,
    transfer_to_bank text,
    transfer_kind text,
    comment text,
    receipt_amount numeric,
    receipt_currency text,
    conversion_rate numeric,
    converted_total numeric,
    default_currency text,
    CONSTRAINT receipts_source_check CHECK ((source = ANY (ARRAY['manual'::text, 'photo'::text, 'sms'::text, 'gmail'::text]))),
    CONSTRAINT receipts_transfer_kind_check CHECK (((transfer_kind IS NULL) OR (transfer_kind = ANY (ARRAY['self'::text, 'external'::text])))),
    CONSTRAINT receipts_visibility_check CHECK ((visibility = ANY (ARRAY['private'::text, 'household'::text])))
);


--
-- Name: ask_receipts; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.ask_receipts WITH (security_invoker='true') AS
 WITH base AS (
         SELECT r.id,
            r.merchant,
            r.date,
            r.total,
            r.currency,
            r.category,
            r.file_url,
            r.raw_ocr_json,
            r.created_at,
            r.updated_at,
            r.card_last4,
            r.card_bank,
            r.user_id,
            r.household_id,
            r.visibility,
            r.source,
            r.reviewed_at,
            r.reviewed_by,
            r.gmail_message_id,
            r.reversal_of_receipt_id,
            r.transfer_from_bank,
            r.transfer_to_bank,
            r.transfer_kind,
            r.comment,
            r.receipt_amount,
            r.receipt_currency,
            r.conversion_rate,
            r.converted_total,
            r.default_currency,
            COALESCE(r.raw_ocr_json, '{}'::jsonb) AS j
           FROM public.receipts r
        )
 SELECT id,
    public.ask_receipt_local_date(date) AS receipt_date,
    merchant,
    COALESCE(NULLIF(category, ''::text), NULLIF((j ->> 'category'::text), ''::text)) AS category,
    COALESCE(converted_total, public.ask_to_numeric((j ->> 'converted_total'::text)),
        CASE
            WHEN (COALESCE(NULLIF(receipt_currency, ''::text), NULLIF((j ->> 'receipt_currency'::text), ''::text), NULLIF(currency, ''::text), NULLIF(default_currency, ''::text), NULLIF((j ->> 'default_currency'::text), ''::text), 'SGD'::text) = COALESCE(NULLIF(default_currency, ''::text), NULLIF((j ->> 'default_currency'::text), ''::text), 'SGD'::text)) THEN total
            ELSE NULL::numeric
        END) AS amount,
    COALESCE(NULLIF(card_bank, ''::text), NULLIF((j ->> 'card_bank'::text), ''::text)) AS card_bank,
    COALESCE(NULLIF(card_last4, ''::text), NULLIF((j ->> 'card_last4'::text), ''::text)) AS card_last4,
    comment,
    (j ->> 'raw_text'::text) AS raw_text,
        CASE
            WHEN (jsonb_typeof((j -> 'line_items'::text)) = 'array'::text) THEN (j -> 'line_items'::text)
            ELSE '[]'::jsonb
        END AS line_items
   FROM base b;


--
-- Name: gmail_connections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.gmail_connections (
    user_id uuid NOT NULL,
    email text NOT NULL,
    connected_at timestamp with time zone DEFAULT now() NOT NULL,
    last_scan_at timestamp with time zone,
    last_error text,
    revoked_at timestamp with time zone
);


--
-- Name: gmail_scan_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.gmail_scan_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    message_id text NOT NULL,
    subject text,
    sender text,
    email_date timestamp with time zone,
    reason text NOT NULL,
    scanned_at timestamp with time zone DEFAULT now() NOT NULL,
    retry_count integer DEFAULT 1 NOT NULL
);


--
-- Name: household_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.household_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    household_id uuid NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: household_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.household_members (
    household_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text DEFAULT 'member'::text NOT NULL,
    joined_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT household_members_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'member'::text])))
);


--
-- Name: households; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.households (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_by uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: llm_quota_status; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.llm_quota_status (
    provider text NOT NULL,
    model text,
    limit_requests integer,
    remaining_requests integer,
    requests_reset_at timestamp with time zone,
    limit_tokens integer,
    remaining_tokens integer,
    tokens_reset_at timestamp with time zone,
    rate_limited_until timestamp with time zone,
    last_status integer,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: payment_methods; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payment_methods (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    last_digits text NOT NULL,
    bank_name text NOT NULL,
    card_name text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    household_id uuid NOT NULL,
    CONSTRAINT payment_methods_last_digits_check CHECK ((last_digits ~ '^[0-9]{4}$'::text))
);


--
-- Name: receipt_correction_rules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.receipt_correction_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    household_id uuid NOT NULL,
    merchant_keyword text NOT NULL,
    corrected_merchant text,
    corrected_category text,
    corrected_currency text,
    corrected_card_last4 text,
    corrected_card_bank text,
    note text,
    learned_at timestamp with time zone DEFAULT now() NOT NULL,
    use_count integer DEFAULT 0 NOT NULL
);


--
-- Name: sms_inbox; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sms_inbox (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    body text NOT NULL,
    sender text,
    source text DEFAULT 'ios-shortcut'::text NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    body_hash text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    processed_at timestamp with time zone,
    error_message text,
    receipt_id uuid,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid,
    retry_count integer DEFAULT 0 NOT NULL,
    CONSTRAINT sms_inbox_body_check CHECK (((char_length(body) >= 1) AND (char_length(body) <= 8000))),
    CONSTRAINT sms_inbox_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'processed'::text, 'skipped'::text, 'failed'::text])))
);


--
-- Name: sms_ingest_tokens; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sms_ingest_tokens (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    token_hash text NOT NULL,
    label text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_used_at timestamp with time zone,
    revoked_at timestamp with time zone
);


--
-- Name: user_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_settings (
    user_id uuid NOT NULL,
    display_name text,
    default_currency text DEFAULT 'SGD'::text NOT NULL,
    active_household_id uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: app_settings app_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_settings
    ADD CONSTRAINT app_settings_pkey PRIMARY KEY (key);


--
-- Name: gmail_connections gmail_connections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_connections
    ADD CONSTRAINT gmail_connections_pkey PRIMARY KEY (user_id);


--
-- Name: gmail_scan_log gmail_scan_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_scan_log
    ADD CONSTRAINT gmail_scan_log_pkey PRIMARY KEY (id);


--
-- Name: household_categories household_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.household_categories
    ADD CONSTRAINT household_categories_pkey PRIMARY KEY (id);


--
-- Name: household_members household_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.household_members
    ADD CONSTRAINT household_members_pkey PRIMARY KEY (household_id, user_id);


--
-- Name: households households_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.households
    ADD CONSTRAINT households_pkey PRIMARY KEY (id);


--
-- Name: llm_quota_status llm_quota_status_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.llm_quota_status
    ADD CONSTRAINT llm_quota_status_pkey PRIMARY KEY (provider);


--
-- Name: payment_methods payment_methods_household_digits_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payment_methods
    ADD CONSTRAINT payment_methods_household_digits_key UNIQUE (household_id, last_digits);


--
-- Name: payment_methods payment_methods_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payment_methods
    ADD CONSTRAINT payment_methods_pkey PRIMARY KEY (id);


--
-- Name: receipt_correction_rules receipt_correction_rules_household_id_merchant_keyword_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipt_correction_rules
    ADD CONSTRAINT receipt_correction_rules_household_id_merchant_keyword_key UNIQUE (household_id, merchant_keyword);


--
-- Name: receipt_correction_rules receipt_correction_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipt_correction_rules
    ADD CONSTRAINT receipt_correction_rules_pkey PRIMARY KEY (id);


--
-- Name: receipts receipts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipts
    ADD CONSTRAINT receipts_pkey PRIMARY KEY (id);


--
-- Name: sms_inbox sms_inbox_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_inbox
    ADD CONSTRAINT sms_inbox_pkey PRIMARY KEY (id);


--
-- Name: sms_inbox sms_inbox_user_body_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_inbox
    ADD CONSTRAINT sms_inbox_user_body_hash_key UNIQUE (user_id, body_hash);


--
-- Name: sms_ingest_tokens sms_ingest_tokens_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_ingest_tokens
    ADD CONSTRAINT sms_ingest_tokens_pkey PRIMARY KEY (id);


--
-- Name: sms_ingest_tokens sms_ingest_tokens_token_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_ingest_tokens
    ADD CONSTRAINT sms_ingest_tokens_token_hash_key UNIQUE (token_hash);


--
-- Name: user_settings user_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_pkey PRIMARY KEY (user_id);


--
-- Name: gmail_scan_log_user_message_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX gmail_scan_log_user_message_idx ON public.gmail_scan_log USING btree (user_id, message_id);


--
-- Name: gmail_scan_log_user_scanned_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX gmail_scan_log_user_scanned_idx ON public.gmail_scan_log USING btree (user_id, scanned_at DESC);


--
-- Name: household_categories_household_name_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX household_categories_household_name_idx ON public.household_categories USING btree (household_id, lower(name));


--
-- Name: household_members_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX household_members_user_idx ON public.household_members USING btree (user_id);


--
-- Name: payment_methods_household_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX payment_methods_household_idx ON public.payment_methods USING btree (household_id);


--
-- Name: receipt_correction_rules_household_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipt_correction_rules_household_idx ON public.receipt_correction_rules USING btree (household_id);


--
-- Name: receipts_card_bank_last4_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipts_card_bank_last4_idx ON public.receipts USING btree (card_bank, card_last4);


--
-- Name: receipts_gmail_message_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX receipts_gmail_message_user_idx ON public.receipts USING btree (user_id, gmail_message_id) WHERE (gmail_message_id IS NOT NULL);


--
-- Name: receipts_household_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipts_household_idx ON public.receipts USING btree (household_id, date DESC);


--
-- Name: receipts_needs_review_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipts_needs_review_idx ON public.receipts USING btree (household_id, created_at DESC) WHERE (reviewed_at IS NULL);


--
-- Name: receipts_reversal_of_receipt_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipts_reversal_of_receipt_id_idx ON public.receipts USING btree (reversal_of_receipt_id) WHERE (reversal_of_receipt_id IS NOT NULL);


--
-- Name: receipts_user_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX receipts_user_id_idx ON public.receipts USING btree (user_id);


--
-- Name: sms_inbox_body_hash_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sms_inbox_body_hash_idx ON public.sms_inbox USING btree (body_hash);


--
-- Name: sms_inbox_status_received_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sms_inbox_status_received_at_idx ON public.sms_inbox USING btree (status, received_at);


--
-- Name: sms_inbox_user_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sms_inbox_user_status_idx ON public.sms_inbox USING btree (user_id, status, received_at);


--
-- Name: sms_ingest_tokens_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX sms_ingest_tokens_user_idx ON public.sms_ingest_tokens USING btree (user_id);


--
-- Name: app_settings app_settings_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_settings_set_updated_at BEFORE UPDATE ON public.app_settings FOR EACH ROW EXECUTE FUNCTION public.set_app_settings_updated_at();


--
-- Name: payment_methods payment_methods_set_household; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER payment_methods_set_household BEFORE INSERT ON public.payment_methods FOR EACH ROW EXECUTE FUNCTION public.set_payment_method_household();


--
-- Name: receipts receipts_set_owner; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER receipts_set_owner BEFORE INSERT ON public.receipts FOR EACH ROW EXECUTE FUNCTION public.set_receipt_owner();


--
-- Name: sms_inbox sms_inbox_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER sms_inbox_set_updated_at BEFORE UPDATE ON public.sms_inbox FOR EACH ROW EXECUTE FUNCTION public.set_sms_inbox_updated_at();


--
-- Name: user_settings user_settings_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER user_settings_set_updated_at BEFORE UPDATE ON public.user_settings FOR EACH ROW EXECUTE FUNCTION public.touch_user_settings_updated_at();


--
-- Name: gmail_connections gmail_connections_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_connections
    ADD CONSTRAINT gmail_connections_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: gmail_scan_log gmail_scan_log_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.gmail_scan_log
    ADD CONSTRAINT gmail_scan_log_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: household_categories household_categories_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.household_categories
    ADD CONSTRAINT household_categories_household_id_fkey FOREIGN KEY (household_id) REFERENCES public.households(id) ON DELETE CASCADE;


--
-- Name: household_members household_members_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.household_members
    ADD CONSTRAINT household_members_household_id_fkey FOREIGN KEY (household_id) REFERENCES public.households(id) ON DELETE CASCADE;


--
-- Name: household_members household_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.household_members
    ADD CONSTRAINT household_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: households households_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.households
    ADD CONSTRAINT households_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: payment_methods payment_methods_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payment_methods
    ADD CONSTRAINT payment_methods_household_id_fkey FOREIGN KEY (household_id) REFERENCES public.households(id) ON DELETE CASCADE;


--
-- Name: receipt_correction_rules receipt_correction_rules_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipt_correction_rules
    ADD CONSTRAINT receipt_correction_rules_household_id_fkey FOREIGN KEY (household_id) REFERENCES public.households(id) ON DELETE CASCADE;


--
-- Name: receipts receipts_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipts
    ADD CONSTRAINT receipts_household_id_fkey FOREIGN KEY (household_id) REFERENCES public.households(id) ON DELETE SET NULL;


--
-- Name: receipts receipts_reversal_of_receipt_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipts
    ADD CONSTRAINT receipts_reversal_of_receipt_id_fkey FOREIGN KEY (reversal_of_receipt_id) REFERENCES public.receipts(id) ON DELETE SET NULL;


--
-- Name: receipts receipts_reviewed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipts
    ADD CONSTRAINT receipts_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: receipts receipts_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.receipts
    ADD CONSTRAINT receipts_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: sms_inbox sms_inbox_receipt_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_inbox
    ADD CONSTRAINT sms_inbox_receipt_id_fkey FOREIGN KEY (receipt_id) REFERENCES public.receipts(id) ON DELETE SET NULL;


--
-- Name: sms_inbox sms_inbox_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_inbox
    ADD CONSTRAINT sms_inbox_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: sms_ingest_tokens sms_ingest_tokens_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sms_ingest_tokens
    ADD CONSTRAINT sms_ingest_tokens_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: user_settings user_settings_active_household_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_active_household_id_fkey FOREIGN KEY (active_household_id) REFERENCES public.households(id) ON DELETE SET NULL;


--
-- Name: user_settings user_settings_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_settings
    ADD CONSTRAINT user_settings_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: household_categories Members delete household categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members delete household categories" ON public.household_categories FOR DELETE TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipt_correction_rules Members delete household correction rules; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members delete household correction rules" ON public.receipt_correction_rules FOR DELETE TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: payment_methods Members delete household payment methods; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members delete household payment methods" ON public.payment_methods FOR DELETE TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipts Members delete own and household receipts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members delete own and household receipts" ON public.receipts FOR DELETE TO authenticated USING (public.is_visible_receipt(user_id, household_id, visibility));


--
-- Name: household_categories Members insert household categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members insert household categories" ON public.household_categories FOR INSERT TO authenticated WITH CHECK ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipt_correction_rules Members insert household correction rules; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members insert household correction rules" ON public.receipt_correction_rules FOR INSERT TO authenticated WITH CHECK ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: payment_methods Members insert household payment methods; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members insert household payment methods" ON public.payment_methods FOR INSERT TO authenticated WITH CHECK ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipts Members insert own receipts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members insert own receipts" ON public.receipts FOR INSERT TO authenticated WITH CHECK ((user_id = auth.uid()));


--
-- Name: household_categories Members read household categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read household categories" ON public.household_categories FOR SELECT TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipt_correction_rules Members read household correction rules; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read household correction rules" ON public.receipt_correction_rules FOR SELECT TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: payment_methods Members read household payment methods; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read household payment methods" ON public.payment_methods FOR SELECT TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: household_members Members read household roster; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read household roster" ON public.household_members FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR (household_id IN ( SELECT public.current_household_ids() AS current_household_ids))));


--
-- Name: receipts Members read own and household receipts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read own and household receipts" ON public.receipts FOR SELECT TO authenticated USING (public.is_visible_receipt(user_id, household_id, visibility));


--
-- Name: households Members read their households; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members read their households" ON public.households FOR SELECT TO authenticated USING ((id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipt_correction_rules Members update household correction rules; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members update household correction rules" ON public.receipt_correction_rules FOR UPDATE TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids))) WITH CHECK ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: payment_methods Members update household payment methods; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members update household payment methods" ON public.payment_methods FOR UPDATE TO authenticated USING ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids))) WITH CHECK ((household_id IN ( SELECT public.current_household_ids() AS current_household_ids)));


--
-- Name: receipts Members update own and household receipts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Members update own and household receipts" ON public.receipts FOR UPDATE TO authenticated USING (public.is_visible_receipt(user_id, household_id, visibility)) WITH CHECK (public.is_visible_receipt(user_id, household_id, visibility));


--
-- Name: household_members Owners add members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owners add members" ON public.household_members FOR INSERT TO authenticated WITH CHECK (public.is_household_owner(household_id));


--
-- Name: households Owners delete their household; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owners delete their household" ON public.households FOR DELETE TO authenticated USING (public.is_household_owner(id));


--
-- Name: household_members Owners remove members or self-leave; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owners remove members or self-leave" ON public.household_members FOR DELETE TO authenticated USING ((public.is_household_owner(household_id) OR (user_id = auth.uid())));


--
-- Name: household_members Owners update members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owners update members" ON public.household_members FOR UPDATE TO authenticated USING (public.is_household_owner(household_id)) WITH CHECK (public.is_household_owner(household_id));


--
-- Name: households Owners update their household; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owners update their household" ON public.households FOR UPDATE TO authenticated USING (public.is_household_owner(id)) WITH CHECK (public.is_household_owner(id));


--
-- Name: llm_quota_status Signed-in users read llm quota status; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Signed-in users read llm quota status" ON public.llm_quota_status FOR SELECT TO authenticated USING (true);


--
-- Name: households Users create households; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users create households" ON public.households FOR INSERT TO authenticated WITH CHECK ((created_by = auth.uid()));


--
-- Name: gmail_connections Users delete own gmail connection; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users delete own gmail connection" ON public.gmail_connections FOR DELETE TO authenticated USING ((user_id = auth.uid()));


--
-- Name: gmail_scan_log Users delete own gmail scan log; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users delete own gmail scan log" ON public.gmail_scan_log FOR DELETE TO authenticated USING ((user_id = auth.uid()));


--
-- Name: user_settings Users delete own settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users delete own settings" ON public.user_settings FOR DELETE TO authenticated USING ((user_id = auth.uid()));


--
-- Name: sms_inbox Users delete own sms inbox; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users delete own sms inbox" ON public.sms_inbox FOR DELETE TO authenticated USING ((user_id = auth.uid()));


--
-- Name: sms_ingest_tokens Users manage own sms tokens; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users manage own sms tokens" ON public.sms_ingest_tokens TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: user_settings Users read own and peer settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own and peer settings" ON public.user_settings FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR (user_id IN ( SELECT public.household_peer_ids() AS household_peer_ids))));


--
-- Name: gmail_connections Users read own gmail connection; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own gmail connection" ON public.gmail_connections FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: gmail_scan_log Users read own gmail scan log; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own gmail scan log" ON public.gmail_scan_log FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: sms_inbox Users read own sms inbox; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users read own sms inbox" ON public.sms_inbox FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: user_settings Users update own settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users update own settings" ON public.user_settings FOR UPDATE TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: sms_inbox Users update own sms inbox; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users update own sms inbox" ON public.sms_inbox FOR UPDATE TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: user_settings Users write own settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users write own settings" ON public.user_settings FOR INSERT TO authenticated WITH CHECK ((user_id = auth.uid()));


--
-- Name: app_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: gmail_connections; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.gmail_connections ENABLE ROW LEVEL SECURITY;

--
-- Name: gmail_scan_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.gmail_scan_log ENABLE ROW LEVEL SECURITY;

--
-- Name: household_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.household_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: household_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.household_members ENABLE ROW LEVEL SECURITY;

--
-- Name: households; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.households ENABLE ROW LEVEL SECURITY;

--
-- Name: llm_quota_status; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.llm_quota_status ENABLE ROW LEVEL SECURITY;

--
-- Name: payment_methods; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payment_methods ENABLE ROW LEVEL SECURITY;

--
-- Name: receipt_correction_rules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.receipt_correction_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: receipts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.receipts ENABLE ROW LEVEL SECURITY;

--
-- Name: sms_inbox; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sms_inbox ENABLE ROW LEVEL SECURITY;

--
-- Name: sms_ingest_tokens; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sms_ingest_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: user_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION ask_find_line_items(p_search text, p_from date, p_to date, p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_find_line_items(p_search text, p_from date, p_to date, p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_find_line_items(p_search text, p_from date, p_to date, p_limit integer) TO authenticated;
GRANT ALL ON FUNCTION public.ask_find_line_items(p_search text, p_from date, p_to date, p_limit integer) TO service_role;


--
-- Name: FUNCTION ask_find_receipts(p_search text, p_from date, p_to date, p_category text, p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_find_receipts(p_search text, p_from date, p_to date, p_category text, p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_find_receipts(p_search text, p_from date, p_to date, p_category text, p_limit integer) TO authenticated;
GRANT ALL ON FUNCTION public.ask_find_receipts(p_search text, p_from date, p_to date, p_category text, p_limit integer) TO service_role;


--
-- Name: FUNCTION ask_line_item_summary(p_search text, p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_line_item_summary(p_search text, p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_line_item_summary(p_search text, p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION public.ask_line_item_summary(p_search text, p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION ask_matches_all_words(p_text text, p_search text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.ask_matches_all_words(p_text text, p_search text) TO anon;
GRANT ALL ON FUNCTION public.ask_matches_all_words(p_text text, p_search text) TO authenticated;
GRANT ALL ON FUNCTION public.ask_matches_all_words(p_text text, p_search text) TO service_role;


--
-- Name: FUNCTION ask_receipt_local_date(p_date anyelement); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.ask_receipt_local_date(p_date anyelement) TO anon;
GRANT ALL ON FUNCTION public.ask_receipt_local_date(p_date anyelement) TO authenticated;
GRANT ALL ON FUNCTION public.ask_receipt_local_date(p_date anyelement) TO service_role;


--
-- Name: FUNCTION ask_spending_by_category(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_spending_by_category(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_spending_by_category(p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION public.ask_spending_by_category(p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION ask_spending_by_month(p_from date, p_to date, p_category text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_spending_by_month(p_from date, p_to date, p_category text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_spending_by_month(p_from date, p_to date, p_category text) TO authenticated;
GRANT ALL ON FUNCTION public.ask_spending_by_month(p_from date, p_to date, p_category text) TO service_role;


--
-- Name: FUNCTION ask_to_numeric(p_text text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.ask_to_numeric(p_text text) TO anon;
GRANT ALL ON FUNCTION public.ask_to_numeric(p_text text) TO authenticated;
GRANT ALL ON FUNCTION public.ask_to_numeric(p_text text) TO service_role;


--
-- Name: FUNCTION ask_top_merchants(p_from date, p_to date, p_category text, p_limit integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ask_top_merchants(p_from date, p_to date, p_category text, p_limit integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ask_top_merchants(p_from date, p_to date, p_category text, p_limit integer) TO authenticated;
GRANT ALL ON FUNCTION public.ask_top_merchants(p_from date, p_to date, p_category text, p_limit integer) TO service_role;


--
-- Name: FUNCTION create_sms_ingest_token(p_label text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_sms_ingest_token(p_label text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_sms_ingest_token(p_label text) TO authenticated;
GRANT ALL ON FUNCTION public.create_sms_ingest_token(p_label text) TO service_role;


--
-- Name: FUNCTION current_household_ids(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.current_household_ids() FROM PUBLIC;
GRANT ALL ON FUNCTION public.current_household_ids() TO authenticated;
GRANT ALL ON FUNCTION public.current_household_ids() TO service_role;


--
-- Name: FUNCTION delete_gmail_refresh_token(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_gmail_refresh_token(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_gmail_refresh_token(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION get_gmail_refresh_token(p_user_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_gmail_refresh_token(p_user_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_gmail_refresh_token(p_user_id uuid) TO service_role;


--
-- Name: FUNCTION household_peer_ids(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.household_peer_ids() FROM PUBLIC;
GRANT ALL ON FUNCTION public.household_peer_ids() TO authenticated;
GRANT ALL ON FUNCTION public.household_peer_ids() TO service_role;


--
-- Name: FUNCTION is_household_owner(hid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_household_owner(hid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_household_owner(hid uuid) TO authenticated;
GRANT ALL ON FUNCTION public.is_household_owner(hid uuid) TO service_role;


--
-- Name: FUNCTION is_visible_receipt(p_user_id uuid, p_household_id uuid, p_visibility text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_visible_receipt(p_user_id uuid, p_household_id uuid, p_visibility text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_visible_receipt(p_user_id uuid, p_household_id uuid, p_visibility text) TO authenticated;
GRANT ALL ON FUNCTION public.is_visible_receipt(p_user_id uuid, p_household_id uuid, p_visibility text) TO service_role;


--
-- Name: FUNCTION learn_receipt_correction(p_household_id uuid, p_merchant_keyword text, p_corrected_merchant text, p_corrected_category text, p_corrected_currency text, p_corrected_card_last4 text, p_corrected_card_bank text, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.learn_receipt_correction(p_household_id uuid, p_merchant_keyword text, p_corrected_merchant text, p_corrected_category text, p_corrected_currency text, p_corrected_card_last4 text, p_corrected_card_bank text, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.learn_receipt_correction(p_household_id uuid, p_merchant_keyword text, p_corrected_merchant text, p_corrected_category text, p_corrected_currency text, p_corrected_card_last4 text, p_corrected_card_bank text, p_note text) TO authenticated;
GRANT ALL ON FUNCTION public.learn_receipt_correction(p_household_id uuid, p_merchant_keyword text, p_corrected_merchant text, p_corrected_category text, p_corrected_currency text, p_corrected_card_last4 text, p_corrected_card_bank text, p_note text) TO service_role;


--
-- Name: FUNCTION match_correction_rules(p_household_id uuid, p_raw_text text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.match_correction_rules(p_household_id uuid, p_raw_text text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.match_correction_rules(p_household_id uuid, p_raw_text text) TO authenticated;
GRANT ALL ON FUNCTION public.match_correction_rules(p_household_id uuid, p_raw_text text) TO service_role;


--
-- Name: FUNCTION rename_household_category(p_id uuid, p_new_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rename_household_category(p_id uuid, p_new_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.rename_household_category(p_id uuid, p_new_name text) TO authenticated;
GRANT ALL ON FUNCTION public.rename_household_category(p_id uuid, p_new_name text) TO service_role;


--
-- Name: FUNCTION set_app_settings_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_app_settings_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_app_settings_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_app_settings_updated_at() TO service_role;


--
-- Name: FUNCTION set_gmail_refresh_token(p_user_id uuid, p_token text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_gmail_refresh_token(p_user_id uuid, p_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_gmail_refresh_token(p_user_id uuid, p_token text) TO service_role;


--
-- Name: FUNCTION set_payment_method_household(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_payment_method_household() TO anon;
GRANT ALL ON FUNCTION public.set_payment_method_household() TO authenticated;
GRANT ALL ON FUNCTION public.set_payment_method_household() TO service_role;


--
-- Name: FUNCTION set_receipt_owner(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_receipt_owner() TO anon;
GRANT ALL ON FUNCTION public.set_receipt_owner() TO authenticated;
GRANT ALL ON FUNCTION public.set_receipt_owner() TO service_role;


--
-- Name: FUNCTION set_sms_inbox_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_sms_inbox_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_sms_inbox_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_sms_inbox_updated_at() TO service_role;


--
-- Name: FUNCTION storage_owner_uuid(object_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.storage_owner_uuid(object_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.storage_owner_uuid(object_name text) TO authenticated;
GRANT ALL ON FUNCTION public.storage_owner_uuid(object_name text) TO service_role;


--
-- Name: FUNCTION touch_user_settings_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.touch_user_settings_updated_at() TO anon;
GRANT ALL ON FUNCTION public.touch_user_settings_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.touch_user_settings_updated_at() TO service_role;


--
-- Name: TABLE app_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_settings TO anon;
GRANT ALL ON TABLE public.app_settings TO authenticated;
GRANT ALL ON TABLE public.app_settings TO service_role;


--
-- Name: TABLE receipts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.receipts TO anon;
GRANT ALL ON TABLE public.receipts TO authenticated;
GRANT ALL ON TABLE public.receipts TO service_role;


--
-- Name: TABLE ask_receipts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.ask_receipts TO authenticated;
GRANT ALL ON TABLE public.ask_receipts TO service_role;


--
-- Name: TABLE gmail_connections; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.gmail_connections TO anon;
GRANT ALL ON TABLE public.gmail_connections TO authenticated;
GRANT ALL ON TABLE public.gmail_connections TO service_role;


--
-- Name: TABLE gmail_scan_log; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.gmail_scan_log TO anon;
GRANT ALL ON TABLE public.gmail_scan_log TO authenticated;
GRANT ALL ON TABLE public.gmail_scan_log TO service_role;


--
-- Name: TABLE household_categories; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.household_categories TO anon;
GRANT ALL ON TABLE public.household_categories TO authenticated;
GRANT ALL ON TABLE public.household_categories TO service_role;


--
-- Name: TABLE household_members; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.household_members TO anon;
GRANT ALL ON TABLE public.household_members TO authenticated;
GRANT ALL ON TABLE public.household_members TO service_role;


--
-- Name: TABLE households; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.households TO anon;
GRANT ALL ON TABLE public.households TO authenticated;
GRANT ALL ON TABLE public.households TO service_role;


--
-- Name: TABLE llm_quota_status; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.llm_quota_status TO authenticated;
GRANT ALL ON TABLE public.llm_quota_status TO service_role;


--
-- Name: TABLE payment_methods; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.payment_methods TO anon;
GRANT ALL ON TABLE public.payment_methods TO authenticated;
GRANT ALL ON TABLE public.payment_methods TO service_role;


--
-- Name: TABLE receipt_correction_rules; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.receipt_correction_rules TO anon;
GRANT ALL ON TABLE public.receipt_correction_rules TO authenticated;
GRANT ALL ON TABLE public.receipt_correction_rules TO service_role;


--
-- Name: TABLE sms_inbox; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.sms_inbox TO anon;
GRANT ALL ON TABLE public.sms_inbox TO authenticated;
GRANT ALL ON TABLE public.sms_inbox TO service_role;


--
-- Name: TABLE sms_ingest_tokens; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.sms_ingest_tokens TO anon;
GRANT ALL ON TABLE public.sms_ingest_tokens TO authenticated;
GRANT ALL ON TABLE public.sms_ingest_tokens TO service_role;


--
-- Name: TABLE user_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.user_settings TO anon;
GRANT ALL ON TABLE public.user_settings TO authenticated;
GRANT ALL ON TABLE public.user_settings TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

\unrestrict AqPT5DuxLTLTAs7DOWSLbL5wJXreb9hywneoVoUcUFjdDg6znB9bewKCXQ3crg6

