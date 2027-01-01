# Bill Skills — implementation reference

This file documents the logic and rules this application was actually built
with — the decisions that aren't visible from reading any single file. It is
a reference for working on the codebase, not a tutorial. When a rule here and
the code disagree, the code is right and this file is stale — fix whichever
is wrong.

## What this is

A family expense tracker. Receipts get into the system three ways — a photo
or PDF taken in the web app, a forwarded bank SMS, or a forwarded/received
email — and land in one shared `receipts` table, scoped to a household so
several people can see and edit each other's spending.

Two clients exist:

- **`webapp/`** — React + Vite + TypeScript + Tailwind v4 PWA. This is the
  actively developed, primary client. Mobile-first: designed and tested
  against an iPhone viewport first, desktop second.
- **`ExpenseManager/`** — the maintained iOS SwiftUI app (`ios-app/` is a
  legacy snapshot, not kept in sync — don't start new work from it). **Do not
  modify the iOS app unless explicitly asked.** It shares the same Supabase
  backend and several pieces of business logic were *ported from* it
  (currency conversion, SMS transaction-cue parsing, expense categories) —
  when those need to change on the backend, check whether the iOS
  implementation was the source of truth and whether it should change too,
  but don't edit Swift files unprompted.

Backend is entirely Supabase: Postgres + Auth + Storage + Edge Functions
(Deno) + pg_cron + pg_net + Vault + pgcrypto. There is no other server.

## Repo layout

```
webapp/src/pages/         route-level screens
webapp/src/components/    shared UI (ReceiptForm, NavBar, cards, tiles)
webapp/src/hooks/         useAuth, useReceipts, useSettings — React context providers
webapp/src/lib/           supabaseClient (all REST/RPC calls), auth, currency,
                           categories, pdfUtils, imageUtils, smsShortcut
supabase/functions/       Edge Function source — the ONLY place the CLI deploys from
supabase-edge/            SQL migrations (multiuser-0N-*.sql, run in order),
                           runbooks, one-off scripts. No Edge Function source here.
ExpenseManager/           maintained iOS app (Xcode project)
ios-app/                  legacy iOS snapshot — do not build on this
```

## Data model

Core tables (all in `public`, all RLS-enabled):

- **`households`** — `id`, `name`, `created_by`.
- **`household_members`** — links a user to a household; has an owner flag
  (`is_household_owner()` checks this).
- **`user_settings`** — one row per user: `active_household_id`,
  `default_currency`, etc. `active_household_id` is what
  `set_receipt_owner()` reads to stamp new receipts, falling back to the
  first row in `household_members` (by `joined_at`) if unset.
- **`receipts`** — the shared table everything ingests into. Key columns:
  `merchant`, `date`, `total` (reporting total in the owner's
  `default_currency`), `receipt_amount`/`receipt_currency`/`conversion_rate`/
  `converted_total` (original-currency figures — **not present on every
  deployed environment**; `insertReceipt` retries without them on a missing-
  column error, so never assume they exist), `category`, `card_bank`/
  `card_last4`, `user_id`, `household_id`, `visibility`
  (`'private'`/`'household'`), `source` (`'manual'`/`'photo'`/`'sms'`/
  `'gmail'`), `reviewed_at` (null = needs review), `gmail_message_id`
  (unique per `user_id`, not globally — see Duplicate detection),
  `reversal_of_receipt_id`, `transfer_from_bank`/`transfer_to_bank`/
  `transfer_kind` (only meaningful when `category = 'Local Transfer'`),
  `comment` (free text, auto-filled from the parser's `derivation_note`,
  editable — see Receipt comments and learned corrections).
- **`sms_inbox`** — raw landing zone for `receive-sms`. `body_hash` unique
  per `(user_id, body_hash)` (not globally — a shared card alerting two
  phones must produce two rows). Status machine:
  `pending → processing → processed|skipped|failed`.
- **`sms_ingest_tokens`** — per-user bearer tokens for the iOS Shortcut
  automation. `create_sms_ingest_token()` returns the raw token once; only
  its SHA-256 hash is stored.
- **`gmail_connections`** — one row per user with a connected Gmail account:
  `email`, `last_scan_at`, `last_error`. The actual OAuth refresh token lives
  in **Supabase Vault**, never in a client-readable table.
- **`gmail_scan_log`** — records *only* emails scan-gmail found and rejected
  (with a reason) or that hit a hard error, never successful imports —
  deliberately, so it stays a short "what went wrong" list rather than a
  full activity log. Has `retry_count` for the retry-budget pattern (below).
- **`payment_methods`** — household-scoped card registry (`last_digits`,
  `bank_name`, `card_name`), used to resolve `card_bank` when an SMS/email
  only gives the last 4 digits.
- **`receipt_correction_rules`** — household-scoped, one row per merchant
  keyword: learned corrections (`corrected_merchant`/`corrected_category`/
  `corrected_currency`/`corrected_card_last4`/`corrected_card_bank`) plus a
  freeform `note`, `use_count`. See Receipt comments and learned corrections.
- **`household_categories`** — household-scoped custom categories, additions
  only (never the fixed built-ins). `(household_id, lower(name))` unique.
  See Categories.

### Ownership

`receipts_set_owner` (a trigger, `set_receipt_owner()`) stamps `user_id` from
`auth.uid()` and `household_id` from `user_settings.active_household_id` on
insert, if either is null. **Client code never sets these directly.**

### RLS shape

Visibility for `receipts` (and mirrored for other household-scoped tables)
goes through `is_visible_receipt(user_id, household_id, visibility)`:
visible if you own the row, OR it's `visibility = 'household'` and you're a
member of that household. Insert policy requires `user_id = auth.uid()`.
There is no cross-household visibility anywhere in the schema — a household
is a hard privacy boundary, not just a grouping label.

## Auth & registration

Real Supabase Auth (password grant), not a client-side gate — this was an
explicit decision after the app moved from a private tool to a
publicly-reachable URL. Sessions are the standard `/auth/v1/token` access +
refresh token pair, stored in `localStorage` (webapp) mirroring the iOS app's
Keychain-backed store almost exactly (`webapp/src/lib/auth.ts` documents the
parallel).

Registration is gated: `register-user` (deployed with `--no-verify-jwt`,
since callers aren't signed in yet) requires a shared invite code
(`SIGNUP_INVITE_CODE`), checked with a timing-safe comparison. It creates the
auth user, their household, and their `user_settings` row atomically — a bare
`/auth/v1/signup` would leave a user with no household and nothing visible,
since every RLS policy and the ownership trigger depend on those existing.
**Supabase's own public signup must stay disabled in the dashboard**
(Authentication → Providers → "Allow new users to sign up" off), or this
gate is decorative.

`manage-household` (JWT-gated, caller must be an owner) adds/removes
members. Removing a member unlinks them but never deletes their auth account
or receipts — `receipts.user_id` cascades on user deletion, so deleting the
account would silently destroy their spending history.

## Receipt ingestion — three pipelines

All three converge on the same `receipts` table and the same shape.

### 1. Manual / photo / PDF (`AddReceiptPage.tsx`)

- File picker accepts `image/*,application/pdf` — the `application/pdf` in
  `accept` is what makes iOS Safari offer "Browse" (Files/iCloud) instead of
  just Camera/Photo Library.
- A PDF is rendered client-side to an image (`pdfUtils.ts`, `pdfjs-dist`,
  first page only — receipts are effectively always one page) before
  anything else happens; from that point a PDF and a photo are handled
  identically.
- `pdfUtils` is **dynamically imported** (`await import('../lib/pdfUtils')`)
  so pdf.js (~250KB gzipped) only downloads for someone who actually picks a
  PDF — and is excluded from the PWA precache
  (`workbox.globIgnores: ['**/pdfUtils-*.js']` in `vite.config.ts`), or the
  service worker would silently fetch it for every visitor on install.
- The image is compressed client-side, uploaded to Storage, and sent to
  `parse-receipt` as base64 for vision parsing — in parallel with the
  upload.
- `AddReceiptPage`'s `handleSubmit` calls `findDuplicateForMerge`
  (`supabaseClient.ts` → the `find_receipt_duplicate` RPC) before saving —
  the same database rule the two unattended pipelines below use. Unlike
  those two, a match here doesn't merge silently: the user is shown which
  existing receipt it matches and picks **"Merge into it"**
  (`mergeIntoReceipt`) or **"Keep as a separate receipt"**
  (`saveNewReceipt(input, 'separate')`) — a photo/PDF is richer than an
  SMS/Gmail candidate but not infallible, and a wrong silent merge is harder
  to notice than a wrong new row. The prompt has three wordings: an SMS/email
  import of the same charge ("Looks like a duplicate"), an earlier
  photo/manual entry — the same paper scanned twice ("Already saved?"), and
  a `weak` match where only amount and day agree ("Same purchase?"). With no
  match the save goes through `saveNewReceipt(input)` → `ingest_receipt`,
  which re-checks inside the write itself. See Duplicate detection and
  merging for the full rule.

### 2. SMS (iOS Shortcut → `receive-sms` → `sms_inbox` → `process-sms-inbox` cron)

- Each household member has their **own** SMS ingest token
  (`sms_ingest_tokens`) — required, not optional, because a bank SMS carries
  no other per-user signal; the token *is* the identity.
- `receive-sms` accepts `{ body, sender?, source?, received_at?,
  idempotency_key?, metadata? }`, resolves the owner from
  `x-sms-ingest-secret`, and inserts into `sms_inbox` with a `body_hash`
  (SHA-256 of the idempotency key or a composite of source/sender/date/body).
  `MAX_BODY_CHARS = 8_000`.
- iOS Shortcuts setup: the in-app instructions lead with **manually building
  the Shortcut** (Get Contents of URL → POST → JSON body with `body` bound to
  the *Shortcut Input variable*, not literal text), not the downloadable
  `.shortcut` file — current iOS versions increasingly reject unsigned
  `.shortcut` files outright ("Unsigned Shortcuts is Not Supported") with no
  rescue toggle. The download button is kept as an optional, clearly
  caveated fallback behind a `<details>` disclosure.
- `process-sms-inbox` runs every 15 minutes (`cron.schedule`,
  `'*/15 * * * *'`), batch size 5 (small deliberately — pg_net abandons the
  connection on timeout, and a bigger batch never finishes in time; a
  backlog just drains over more ticks).
- Parsing logic ported from the iOS app's `InvoiceParser`: `TRANSACTION_CUES`
  gate whether a message is even a transaction, `NON_EXPENSE_CUES` reject
  OTPs/balance-enquiry noise, `REVERSAL_CUES` route to reversal handling.
  `parse-receipt` itself is also asked to signal direction — `total` comes
  back negative for a refund/reversal/chargeback, positive otherwise — and
  `processRow` cross-checks `total < 0` against the keyword gate, so a
  reversal worded in a way `REVERSAL_CUES` doesn't recognize still routes
  correctly instead of being booked as a fresh (double-counted) charge. A
  dedicated `is_reversal` boolean field was tried first and dropped: the
  model reliably encoded direction as the sign of `total` even when told
  explicitly not to, so the prompt now asks for exactly that instead of
  fighting it.
- **Each reversal SMS is recorded as its own standalone negative receipt —
  deliberately not matched against a specific prior charge.** That matching
  (same owner/amount/recent-date, optionally card+exact-date) existed once
  and was removed: a household can have more than one charge of the same
  amount in a short window, the "original" charge may never have made it
  into `receipts` at all (a parse outage, a duplicate-guard skip, aged past
  a lookback window), and a wrong match silently offsets the wrong receipt
  instead of the right one. `reversal_of_receipt_id` is always left `null`
  on the SMS path now — a reversal is a complete fact on its own (money was
  credited back, this amount, this date), so total spend nets out correctly
  without needing to identify which earlier row it's supposed to cancel.
- `sms_inbox` itself accepts and queues messages unattended — no gate before
  a row is picked up for processing (`isnt ios directly inserting sms text
  as it is` was an explicit decision). The **resulting receipt**, though,
  still lands with `reviewed_at = null`, same as Gmail — it was parsed by an
  LLM with nobody looking, so it surfaces in the "needs review" queue until a
  human confirms merchant/amount/date. Don't conflate the two: unattended
  *ingestion* into `sms_inbox`, but not unattended *trust* of the parse.

### 3. Gmail (`gmail-connect` OAuth → `scan-gmail` cron / "Scan now" button)

- OAuth is per-user (`gmail.readonly` scope only); the refresh token is
  stored in Supabase Vault, never in a plain table, because RLS is row-level
  and a token column would be readable by whoever can read that row.
- **The connected mailbox is whatever account completed OAuth — not
  necessarily the user's primary inbox.** If OAuth was done against a
  secondary/agent address, bank alerts landing in the primary inbox need to
  be manually forwarded to the connected address before scan-gmail can ever
  see them. This is an operational fact, not a bug — check
  `gmail_connections.email` before assuming an email "should" have been
  picked up.
- Runs twice a day (`'7 7,19 * * *'`), not every 15 minutes — email is less
  time-sensitive than SMS, and this project has hit rate/quota limits with
  three different LLM providers already. The You → Gmail import
  "Scan now" button runs the same function immediately for just the caller.
- **Refund emails are kept as negative receipts**, same as reversal SMS:
  `parse-receipt` returns a negative total for a refund/reversal, and a
  subject line saying refund/reversed/chargeback forces the sign if the
  parser missed it (subject only — receipt bodies routinely mention a
  "refund policy"). Not linked to the original charge, and the duplicate
  check only compares a refund with other refunds, so a purchase and its
  refund are always two rows. Before this, any email with a total ≤ 0 was
  dropped as "no merchant or amount", and `refund`/`refunded`/`reversed`
  weren't in `QUERY_TERMS`, so refunds that only came by email were lost.
- Search query (`QUERY_TERMS`) is a short list of common single words
  (`receipt`, `payment`, `confirmed`, `paynow`, ...), OR'd together, minus
  `-category:promotions -category:social -category:forums`. **Deliberately
  not a long list of exact quoted phrases** — Gmail treats a quoted
  multi-word term as an exact phrase, so a long phrase list kept losing to
  real subject-line wording (a Lazada "your order is confirmed!" matched
  none of ~30 phrases). Real qualification — "is this actually a receipt" —
  is left entirely to the LLM in `parse-receipt`, gated only by a cheap
  local check (`looksLikeReceipt`: does any money-shaped number appear
  anywhere).
- `extractText()` prefers the message's **plain-text MIME part** over the
  HTML part when both exist (multipart/alternative means "pick one
  representation, not both" — concatenating both used to silently double
  every email's size). Falls back to HTML-stripped text only if no plain
  part exists. Any URL 60+ characters long is collapsed to `[link]` —
  marketing-template receipts (Lazada especially) route every nav/footer
  link through a tracking redirect long enough to dominate the character
  budget on its own (one real example: 121,721 raw characters, 16,862 of it
  still in the plaintext part, almost entirely tracking URLs).
- `MAX_RAW_TEXT_CHARS = 18_000` truncates the extracted text before it's
  sent to `parse-receipt`. `reference_date` is set to the email's own
  `internalDate`, not "now" — bank alerts often omit the year, and without a
  real anchor the model has guessed a stale year from training data before.
- Retry budget: `MAX_PARSE_ATTEMPTS = 3` per message (via
  `gmail_scan_log.retry_count`, checked by `hasExhaustedRetries` before even
  re-fetching). **A 429 from the LLM provider does not count against this
  budget** — it's logged distinctly and retried like a fresh message next
  tick, because a rate limit says nothing about whether the email is a real
  receipt. Once a message is retry-exhausted it's silently skipped forever
  on every future scan (no new log row) — if a code fix might now let it
  succeed, its `gmail_scan_log` row has to be deleted to get it
  reconsidered — the Retry button on You → Gmail import → Log
  (`retryGmailScanLogEntry`) does exactly that — and only helps if the message is still inside the current
  `since` window (`last_scan_at - 1 day`, or `DEFAULT_LOOKBACK_DAYS = 7` if
  never scanned) — messages that have aged out need to be re-forwarded, not
  just unblocked.
- Imported receipts always land with `reviewed_at = null` (needs review) —
  unlike SMS, nobody has verified the LLM's reading of an email yet.

## Receipt parsing (`parse-receipt`)

- Groq-hosted `qwen/qwen3.6-27b` via an OpenAI-compatible chat completions
  API (`LLM_MODEL` is configurable, `LLM_API_URL` is hardcoded to Groq's
  endpoint; the account has churned through Anthropic → Moonshot → Gemini →
  Groq already). **Any replacement model needs both image input and JSON
  mode** — the webapp's camera path and the raw-text backfill script both
  depend on vision; a text-only model breaks them without an obvious error.
- **Optional fallback providers**: a failed primary call (network error,
  non-2xx, or a 2xx response that isn't usable JSON) is retried against
  each configured fallback in order until one succeeds. Two sources: the
  legacy single `FALLBACK_LLM_API_URL` (full `…/chat/completions` URL) +
  `FALLBACK_LLM_API_KEY` + `FALLBACK_LLM_MODEL`, then the **same numbered
  list ask-spending uses** — `CHAT_LLM_API_KEY_FB<n>` +
  `CHAT_LLM_API_URL_FB<n>` (base `…/v1`; `/chat/completions` is appended) +
  `CHAT_LLM_MODEL_FB<n>`, n = 1..9 — so one set of secrets covers chat and
  receipt parsing. A partial set is skipped. Set
  `CHAT_LLM_NO_VISION_FB<n>=true` for a text-only model so photo parses
  skip it (it still serves SMS/Gmail text). If every provider fails and any
  of them was rate limited, the function still returns 429 (the webapp's
  cooldown screen). Added after a real multi-day outage where Groq silently
  deprecated the pinned model and every ingestion path (SMS, Gmail,
  photo/manual) failed identically — see `loadFallbackProviders` in
  `parse-receipt/index.ts`. A second key on the same Groq account is **not**
  a fallback: Groq limits are per organization, so its keys share one
  budget. `reasoning_effort` (a qwen/Groq-specific field) is only sent to
  the primary. Only the primary's quota is recorded for the Add Receipt
  meters.
- `max_tokens: 4000` — empirically the ceiling for this account; `8000`
  causes Groq to reject the request outright with 413. Don't raise this
  without a live regression test against real content first (this exact
  regression shipped once and was caught before a second deploy).
- Accepts either `raw_text` or `image_base64` (`image_mime_type` must be one
  of `image/jpeg`, `image/png`, `image/webp`; `MAX_IMAGE_BASE64_CHARS =
  8_000_000` ≈ 6MB decoded — the client compresses before upload).
- `REQUIRE_AUTH` is off by default in code, and while it's off **this
  function is an open, unmetered proxy to a paid LLM** — the anon key ships
  in both client bundles. Every caller now sends a real JWT (webapp via
  `authorizedFetch`, iOS via `applySupabaseHeaders`, which has no anon-key
  fallback, and the crons via the service role), so it should be set to
  `true` on every deployed environment
  (`supabase secrets set REQUIRE_AUTH=true`).
- Errors carry `upstream_status` and a `truncated` flag distinctly, so a
  caller can tell "the provider rejected this as too large" (413) apart from
  "the provider's own response got cut off mid-JSON by its token budget"
  apart from "couldn't reach the provider at all" — each has a different
  fix and used to be one indistinguishable bucket.
- **Quota visibility.** Groq has no "remaining quota" endpoint; the only
  source is the `x-ratelimit-*` headers (and `retry-after` on a 429) on each
  chat-completions response. After every upstream call — from any caller,
  including both crons — `parse-receipt` upserts them into
  `llm_quota_status` (`multiuser-20-llm-quota-status.sql`, one row per
  provider, readable by any signed-in user, written only via the service
  role) using `EdgeRuntime.waitUntil`, so it adds no latency. It writes only
  headers actually present (PostgREST merge-duplicates updates just the
  payload's columns), so a response missing some doesn't blank the rest. A
  429 response also carries `retry_after_seconds`. The Add Receipt screen
  reads this table (`useParserStatus`/`ParserStatusCard`) to show requests
  left today, tokens left this minute, and a cooldown countdown; the
  snapshot is only as fresh as the last parse, so a window whose reset time
  has passed is displayed as refilled. The quota is deployment-wide — the SMS
  and Gmail crons draw on the same key.
- Also returns `derivation_note` — one short sentence explaining how it
  arrived at the values (which line it read a field from, or what it
  inferred something from and why). Comes from the same call, no extra
  request. This is what pre-fills a receipt's comment box; see below.

## Receipt comments and learned corrections

Every receipt has a free-text `comment` column, pre-filled from
`parse-receipt`'s `derivation_note` at creation time (webapp, SMS, and Gmail
alike) and freely editable afterward — a place for "why does this say what
it says" that survives independently of the structured fields.

Editing a receipt also **teaches the parser**, household-wide, via
`receipt_correction_rules` (`multiuser-14-receipt-comment-and-learning.sql`)
and two functions:

- **`learn_receipt_correction(...)`** — called by the webapp
  (`webapp/src/lib/supabaseClient.ts`'s `learnReceiptCorrection`, fired from
  `ReceiptForm`'s submit handler) whenever a save changes merchant/category/
  currency/card away from what the form started with, **or** the comment box
  is non-empty — whichever triggers it, both the corrected fields and the
  comment text are written. Upserts on `(household_id, merchant_keyword)` —
  latest correction always wins. The keyword is the normalized merchant name
  (stop-words like "receipt"/"payment"/"card" stripped — mirrors
  `normalizedMerchantKey` in `ReceiptStore.swift` so a keyword learned on one
  client still matches on another), falling back to the first short line of
  raw text when there's no merchant yet.
- **`match_correction_rules(household_id, raw_text)`** — called by
  `process-sms-inbox` and `scan-gmail` (`fetchCorrectionHints`, right before
  their `parse-receipt` call) to fetch up to 12 rules whose keyword appears
  in the incoming message, passed straight through as `learning_hints`.
  Bumps each matched rule's `use_count` as a side effect, which is why it's
  declared **not** `stable` — a stable SQL function can't contain a write;
  this was caught by a live test that failed with "SELECT is not allowed in
  a non-volatile function," not by inspection.

This **centralizes and activates** a mechanism that predates it: iOS has had
its own `learning_hints`/`ReceiptCorrectionRule` system for a while
(`ExpenseManager/ExpenseManager/Views/ReceiptStore.swift`), and
`parse-receipt` has accepted and injected `learning_hints` into its prompt
since it was ported — but iOS stores its rules in local `UserDefaults`,
per-device, and nothing else ever populated the hints. The webapp and both
cron pipelines now share one household-scoped table instead. iOS's local
rules are untouched and still work exactly as before; the two systems don't
currently sync with each other.

Scope, matching the duplicate-check precedent: household-scoped (`current_household_ids()`), never cross-household — a rule one member learns benefits every member's future imports.

## Duplicate detection and merging

**One implementation, in the database** (`supabase-edge/multiuser-24-receipt-dedupe.sql`).
All three ingestion paths — `process-sms-inbox`, `scan-gmail`, and
`AddReceiptPage` (via `findDuplicateForMerge`/`saveNewReceipt`/
`mergeIntoReceipt` in `supabaseClient.ts`) — build the receipt's insert body
and hand it to the same RPCs; none of them carries its own copy of the rule
any more:

- **`ingest_receipt(p_receipt, p_options)`** — the only way a new receipt is
  saved. Takes a per-household advisory lock, looks for a duplicate, then
  merges, skips or inserts, all in one transaction. Returns
  `{ action: 'inserted'|'merged'|'skipped', receipt_id, reason, match }`.
- **`find_receipt_duplicate(p_receipt)`** — the read-only half, for Add
  Receipt's confirmation prompt.
- `receipt_duplicate_candidates` (the rule; its `signals` column says which
  parts matched), `merge_receipt_payload` (the merge),
  `receipt_merchant_score`, `receipt_merchant_is_bank`, and
  `receipt_duplicate_report()` (a read-only audit of pairs already in the
  table, with a `why` column — SQL editor only).

They replaced three hand-kept copies doing "SELECT for a match, then INSERT"
as separate HTTP calls. That design let real duplicates through; each of
these was a hole, and each has a test:

- **The cron race.** `process-sms-inbox` and `scan-gmail` both run on the
  same `*/15` tick. An SMS and the email for the same charge were parsed side
  by side; each looked before the other had inserted; both inserted. The
  advisory lock is the fix — do not move the check back out of the
  transaction that does the write.
- **A merge erased the next check's keys.** An email merged into an
  unreviewed SMS row overwrote `card_last4`/`card_bank` with the email's
  NULLs and replaced the merchant, so the second phone's copy of the alert
  matched on neither. A merge now keeps card details the incoming side lacks
  and keeps the replaced text in `merged_from`.
- **Card rule needed the identical stored day.** `receipts.date` is a `date`.
  One source storing the local day and the other the UTC day (any purchase
  between 00:00 and 08:00 SGT) are a day apart.
- **Totals compared only after conversion.** The same USD 20.00 converted on
  two days differs by more than a cent.
- **Merchant had to be a substring** ("NTUC FP-XTRA" vs "FairPrice Xtra").
- **Reversal SMS had no check at all**; **Add Receipt ignored existing
  photo/manual rows** (the same paper scanned twice).

Scope is always **per-household** (per-user only if the owner has no
household) — **never across households.** The functions are
`SECURITY INVOKER`: an edge function (service_role, bypasses RLS) is scoped by
the `household_id`/`user_id` it puts in the payload; the webapp sends neither
and RLS limits it to the caller's own + household rows, so a housemate's
private receipt is never matched or revealed.

### The rule

An existing receipt is the same charge as the incoming one when, in scope:

1. **Same sign** — a refund never matches a charge, and
2. **Same amount** — `total` within 0.01, **or** the original-currency
   amounts (`raw_ocr_json.receipt_amount`/`receipt_currency`) within 0.01,
   **or**, when the two sides are in *different* currencies, totals within 4%
   (an SMS in USD vs an email showing what the bank billed in SGD), and
3. **Date within one day**, and
4. **Something identifying**:
   - the **same message text on the same day** (the same alert on two
     phones) — enough on its own, whatever the parser made of it; or
   - **merchant**: same name or one contains the other, ignoring case,
     punctuation and spacing (`receipt_merchant_score` = 3); or
   - **card**: same `card_last4`, **and** one side's merchant isn't a real
     merchant name — blank, "unknown", or just the bank
     (`receipt_merchant_is_bank`: matches either row's `card_bank` or a known
     bank name). Two real, different names on one card for one amount are
     two purchases: "TIPSY COW Singapore SGP" vs "PESHWAIS PTE LTD" was a
     real false positive before this condition existed; or
   - between two *different kinds* of source only: one shared distinctive
     word in the merchant (score 1). The FX allowance in (2) needs merchant
     score 3 or the card.

"Kind of source" is sms / gmail / manual-or-photo, and a receipt counts as
holding every kind it has absorbed (`source` plus `merged_from[].source`).
When the incoming kind is one the receipt **already holds**, the rule is
stricter, because the one-day allowance exists for cross-source clock skew,
not for the same alert twice:

- SMS vs a receipt that already holds an SMS: **same day**, and merchant
  score 3 or card. This is what keeps a daily identical charge (the same
  bus fare, the same lunch) from being swallowed by yesterday's.
- email vs email: merchant score 3 within one day, or card on the same day.

Known limits, both unchanged from before: two *different* SMS for the same
merchant, amount and day are treated as one charge (two identical coffees
on one card on one day → the second is skipped); and two emails from the
same merchant for the same amount on consecutive days are treated as one
(order confirmation + next-day invoice is the case that rule is for).

A match that satisfies 1–3 but has **nothing identifying** is `weak`. Weak
matches are only ever shown to a person (Add Receipt); nothing unattended
acts on them.

Candidates are ordered best-fit first: strong before weak, nearest day,
an equal-or-richer receipt before a thinner one, unreviewed before reviewed,
most identifiers in common.

### What happens on a match

Each source has a richness rank — `sms` (0) < `gmail` (1) < `manual`/`photo`
(2). `ingest_receipt` in its default `auto` mode takes the best **strong**
candidate:

- it is **thinner** than the incoming receipt → **merge** into it;
- it is **equal or richer** → **skip** (the charge is already represented;
  `never_skip` turns this into an insert, for a person's own save).

So: `process-sms-inbox` never merges (nothing is thinner than an SMS) — a
match is a skip, recorded on the `sms_inbox` row as `Likely duplicate of
"<merchant>"`. `scan-gmail` merges into an SMS-created receipt and skips
against another email/photo/manual one (logged to `gmail_scan_log` as before;
a merge is a success and is not logged). `AddReceiptPage` asks first — see
"Manual / photo / PDF" above — then calls mode `merge` or `separate`.

`merge_receipt_payload` branches on the existing row:

- **Not reviewed and the incoming source is richer**: the incoming read wins
  outright — structured fields, `source`, and `raw_ocr_json` — exactly as if
  it had arrived first, **except** card details it doesn't have, which are
  kept, and — for an unattended import — the **date**, which stays the
  existing row's (an email a day off must not drag yesterday's receipt onto
  today, where it would swallow today's own SMS for an identical charge).
  `reviewed_at` comes from the payload (the webapp sets it: that save is the
  review, and its date wins too; an email leaves it null).
- **Otherwise** (reviewed, or the incoming source is no richer): the existing
  row's fields are left completely untouched. Only raw content is attached —
  a `file_url` if there was none, the comment appended as
  `[Also seen via …]`.

Either way one entry is appended to `raw_ocr_json.merged_from` carrying the
text of the side that did *not* become the receipt's own `raw_text`
(`{ source, ref, merged_at, raw_text, line_items?, merged_by?, merged_ref? }`),
so a merge never loses information and later arrivals can still be matched
against it. `ref`/`merged_ref` is the Gmail message id and is the idempotency
guard: `scan-gmail` re-lists its lookback window every run, and a message id
already on a row or in a `merged_from` entry anywhere in the household makes
the call a no-op (`reason: 'already_imported'`). Ownership columns
(`user_id`, `household_id`) are never changed by a merge.

### Failure handling

Still fail-open, but the line moved. If the RPC *answers with an error* (in
practice: `multiuser-24` hasn't been run on that database), each caller
falls back to the plain insert it used before — no duplicate check, nothing
dropped. If the call *fails on the network* in an edge function, it is left
to fail and retry: the transaction may have committed, and the retry's
duplicate check recognises the message. `findDuplicateForMerge` returning an
error reads as "no duplicate".

### Tests

`supabase-edge/tests/run-dedupe-tests.sh` — local/CI databases only. Applies
the migration, runs `dedupe.test.sql` (every rule above, inside one
rolled-back transaction, with RLS really in force for the webapp cases), then
a real two-connection race: an SMS and its email loaded simultaneously must
end as one receipt. Works against the local Supabase container, or any
throwaway Postgres via `DEDUPE_TEST_DATABASE_URL` (+ `DEDUPE_TEST_BOOTSTRAP=1`
to load `supabase-shim.sql` and the schema baseline first — this is what CI
does). **Change the rule → add the case there first.**

Currency is otherwise not compared — `total` is always the *converted* total
in the owner's `default_currency`.

## Currency conversion

Ported from and mirrored across three places (iOS
`CurrencyConversionService.swift`, `webapp/src/lib/currency.ts`,
`process-sms-inbox`/`scan-gmail`'s inline copies) — keep all in sync if this
logic changes. Same-currency is a no-op (rate 1). Otherwise: live rate from
`api.frankfurter.app` for the transaction date, clamped to "today" if the
date is in the future; on any failure, a small hardcoded `FALLBACK_RATES_TO_SGD`
table (relative to SGD) computes an approximate cross-rate. Always rounds to
2dp.

## Categories

`EXPENSE_CATEGORIES` (`webapp/src/lib/categories.ts`, ported from the iOS
`Invoice.swift`) is the fixed base list — 18 entries, shared by every
household, never edited by this feature. `'Travel'` (flights, hotels, car
rentals, trip bookings) and `'Commute'` (rideshare/taxi, public transit,
parking/ERP — including a ride to the airport) are deliberately separate;
`multiuser-17-commute-category.sql` split existing Travel receipts by
merchant keyword when Commute was introduced. The same split lives in
`parse-receipt`'s prompt and in iOS's keyword classifier (Commute checked
before Travel, since first match wins) — keep all three in sync. Two of them — `'Local Transfer'`
and `'Credit Card Bill Payment'` — are excluded from every spend total/
average/chart via `isExpenseCategory()`, because they represent money moving
between accounts, not money spent; they're still kept as receipts for
record-keeping, and `'Local Transfer'` gets its own detail fields
(`transfer_from_bank`/`transfer_to_bank`/`transfer_kind`).

Households can additionally **add their own categories** (Settings →
Categories → `CategoriesSetupPage.tsx`), stored in `household_categories`
(household-scoped, add/rename/delete; the two special categories above are
never rows in this table, so there's nothing to protect). A rename goes
through the `rename_household_category` RPC
(`multiuser-18-rename-household-category.sql`), not a plain update: since
`receipts.category` is text rather than a foreign key, the household's
receipts (other members' private ones included) and its correction rules
have to be moved to the new name in the same call, which ordinary RLS
wouldn't allow. Clashes with a built-in name are rejected client-side, same
as on add. `receipts.category` has no DB check
constraint — it's plain `text`, and Insights/`CategoryIcon` already derive
categories from whatever's on each receipt rather than a fixed list — so a
custom category works everywhere a built-in one does with zero extra
plumbing on the read side.

The one place custom categories need active support is classification:
`parse-receipt`'s system prompt normally hardcodes the enum *and* a
hand-written one-sentence rule per built-in category. `process-sms-inbox`
and `scan-gmail` fetch the caller's household's custom categories
(`fetchHouseholdCategories`, same best-effort shape as `fetchCorrectionHints`)
and pass them as `household_categories` in the request; `parse-receipt`
appends them to the legal-values enum plus one generic instruction to prefer
them "when it fits more precisely," since no hand-written rule is possible
for a name someone just typed. No field sent → prompt is byte-for-byte
unchanged, so this can't regress any caller that doesn't send it (iOS, and
`AddReceiptPage`'s own manual/photo parse calls, currently don't — a human
reviews the form right there either way, same as for every built-in
category, so only the two *unattended* paths were wired up). Classification
accuracy into a custom category is expected to be weaker than into a
built-in one for that reason; the existing correction-learning hints
(`receipt_correction_rules`) reinforce it per-merchant once corrected once.

## Storage

The `receipt-documents` bucket was originally public-read with no
credentials — any receipt image URL (carrying merchant, amounts, card
last-4, name, phone number) was openly reachable, and the anon key alone
could upload/delete arbitrary objects. `storage-lockdown-receipt-documents.sql`
closes this: uploads require a signed-in session, and stored public URLs no
longer resolve — any future feature that *displays* a stored receipt image
must fetch a signed URL, not the historical public path.

## Retry / error-handling conventions

Two independent retry-budget systems share the same shape (`retry_count`
column + a fixed max), deliberately: `sms_inbox` rows and
`gmail_scan_log` rows. In both: a genuine failure counts against the budget
and eventually gives up silently; a 429 (provider rate limit) never counts,
because it's a statement about timing, not about whether the content is
valid. A duplicate check that errors never blocks a legitimate insert — the
caller falls back to a plain insert, on the reasoning that a missed
duplicate is recoverable, a dropped real receipt is not (details under
Duplicate detection and merging → Failure handling).

## Webapp UI: themes, navigation, drill-down

The webapp was restyled end to end (branch `redesign/webapp-makeover`). The
rules below are what keep new screens consistent with it.

- **Colours are theme tokens, never literals.** `webapp/src/index.css` defines
  a semantic set — `bg`, `card`, `card-2`, `line`, `ink`, `muted`, `accent`,
  `on-accent` — as CSS custom properties, exposed as Tailwind utilities
  (`bg-card`, `text-muted`, `bg-accent text-on-accent`, ...). Each theme is one
  `[data-theme="..."]` block redefining them. A screen that hardcodes a hex or
  uses `text-white` on an accent fill breaks in at least one theme (Midnight's
  accent is a bright lime that white can't be read on — that's what
  `on-accent` is for).
- **Six themes, picked on the You page**: Midnight (default), Ember, Ocean,
  Orchid (dark), Paper, Sorbet (light). The list lives in
  `webapp/src/lib/theme.ts` (`THEMES`); the choice is stored per device in
  `localStorage` (`billskills.theme`), not in `user_settings`, and an inline
  script in `index.html` applies it before first paint. Adding a theme means
  three places: a block in `index.css`, an entry in `THEMES`, and the regex in
  that inline script.
- **`dark:` follows the theme, not the OS** (`@custom-variant dark` keyed on
  `html[data-scheme]`). It's only still used for the semantic warning/error
  colours (amber/red/emerald); everything else uses tokens. Tailwind's
  `neutral-*` ramp is remapped per scheme onto the tokens as a safety net, so
  a stray `bg-neutral-900` still lands on a theme surface.
- **Category colours and icons** come from `lib/categoryStyle.ts`: a fixed
  colour index + icon per built-in category, a name hash for household-added
  ones, drawn from the 12-colour `--cat-N` palette (two sets, one per scheme).
  Icons are the stroke set in `components/Icon.tsx` — no emoji as glyphs.
- **Five tabs**: Home `/`, Insights `/reports`, Add `/add` (centre button),
  Receipts `/receipts`, You `/settings`. The route paths kept their
  pre-redesign names; only the labels changed.
- **Every figure drills down.** Insights is month -> category -> merchant ->
  receipt: `/reports?m=2026-11` (or `m=all`) -> `/reports/category/:category?month=`
  (`All` = every spending category, i.e. top merchants) ->
  `/reports/merchant/:merchant?month=&category=` -> `/receipts/:id` (read-only;
  Edit is one tap further at `/receipts/:id/edit`). All four levels filter the
  same receipt list through `lib/insights.ts`, so a total always equals the
  sum of the level below it — put new grouping maths there, not in a page.
- **A drill-down list's view and sort live in the URL** (`?view=date&sort=oldest`
  on the category page, `?sort=` on the merchant page), not in component
  state: opening a receipt unmounts the page, and state would reset to "By
  merchant" on the way back. The sort options and the sorting itself are in
  `lib/insights.ts` (`MERCHANT_SORTS`/`DAY_SORTS`/`RECEIPT_SORTS`).
- **Breadcrumb trail** (`lib/trail.ts`): each link down a level passes the
  trail so far in router state, and `PageHeader` renders it as chips. When the
  trail came from state every chip is a real history entry, so a chip *pops*
  (`navigate(-n)`) rather than pushing; on a deep link it falls back to a
  derived trail and replaces. Sideways moves on a drill-down page (changing
  month) must `replace` and carry the state along, or the chip counts go wrong.
- **Money** goes through `lib/format.ts`'s `formatMoney`: whole units for
  totals, `{ cents: true }` for a single receipt, bare symbol unless the
  currency itself is the point (`{ code: true }`).
- **"Talk to me" has one entry point per screen**, all with the accessible
  name "Talk to me — ask about your spending": the Ask bar on Home
  (`AskBar.tsx`), the floating Ask button on Insights and Receipts
  (`TalkToMe.tsx`), nothing elsewhere.
- **The app name is a logotype** (`components/Wordmark.tsx`): "bill" plus
  "Skills" in a tilted accent block, with `aria-label="Bill Skills"`.

## PWA / build conventions

- `vite-plugin-pwa` with `generateSW`, `registerType: 'autoUpdate'`.
- `navigateFallbackDenylist` excludes `/rest/` and `/functions/` — API/edge
  responses must never be served from the app-shell cache; receipt data has
  to always be fetched fresh.
- Any dependency that's meaningfully sized and only needed by one code path
  (pdf.js is the current example) should be dynamically `import()`ed **and**
  added to `workbox.globIgnores`, or Workbox precaches it for every install
  regardless of whether that visitor ever uses the feature.

## Deployment

```bash
supabase functions deploy <name> --project-ref <ref>
```

`register-user` is the one exception (`--no-verify-jwt` — its callers aren't
signed in yet). SQL migrations live in `supabase-edge/multiuser-0N-*.sql`
and are meant to be applied **in numeric order**; one-off fix scripts
(`multiuser-13-sms-token-pgcrypto-fix.sql` and similar) are safe to re-run.
Edge Function source lives *only* in `supabase/functions/` — a second copy
under `supabase-edge/` existed once, drifted from the real one, and was
deleted; don't recreate that split.

### Webapp image and CI (moving off Vercel)

Hosting is moving from Vercel to a Contabo VPS running k3s; see
`deploy/README.md` for current status (Vercel serves production until the
cutover there). Two rules that follow from it:

- **Supabase config is runtime, not build time, in the container image.**
  `webapp/Dockerfile` bakes in no `VITE_*` values; at start-up
  `docker/prod/40-runtime-config.sh` fills two `<meta name="billskills-...">`
  tags in `index.html` from `SUPABASE_URL`/`SUPABASE_ANON_KEY`, and
  `src/lib/env.ts` reads those first, falling back to `import.meta.env`
  (vite dev, Vercel). Don't read `import.meta.env.VITE_SUPABASE_*` anywhere
  else, or that code path breaks in the image only.
- **CI (`.github/workflows/webapp-ci.yml`) is the test gate**: it runs the
  Playwright suite against the built image with a local Supabase loaded from
  `supabase-edge/local-test/schema-baseline.sql`. A schema migration applied
  to live needs that baseline refreshed in the same PR, or CI tests against
  the old structure.

Current secrets per function:

| Function | Secrets |
|---|---|
| `parse-receipt` | `LLM_API_KEY`, optional `LLM_MODEL`, optional `REQUIRE_AUTH`, optional `FALLBACK_LLM_API_URL`/`FALLBACK_LLM_API_KEY`/`FALLBACK_LLM_MODEL`, optional `CHAT_LLM_API_KEY_FB<n>`/`CHAT_LLM_API_URL_FB<n>`/`CHAT_LLM_MODEL_FB<n>`/`CHAT_LLM_NO_VISION_FB<n>` (shared with ask-spending) |
| `receive-sms` | per-user tokens (`sms_ingest_tokens`); `SMS_INGEST_SECRET`/`LEGACY_SMS_USER_ID` only as a migration-window fallback |
| `process-sms-inbox` | none beyond the injected service role |
| `scan-gmail` | Gmail OAuth secrets, reads Vault for refresh tokens |
| `gmail-connect` | `GMAIL_CLIENT_ID`, `GMAIL_CLIENT_SECRET`, `GMAIL_REDIRECT_URIS` |
| `manage-household` | none beyond the injected service role |
| `register-user` | `SIGNUP_INVITE_CODE` |

## Known gotchas (already hit, don't re-discover)

- **pgcrypto schema location**: modern Supabase projects install extensions
  into an `extensions` schema, not `public`. A `SECURITY DEFINER` function
  declared with `set search_path = public` silently can't see
  `gen_random_bytes()`/`digest()` even with the extension enabled — declare
  `set search_path = public, extensions`.
  (`multiuser-13-sms-token-pgcrypto-fix.sql`.)
- **Groq `max_tokens`**: keep at 4000; 8000 gets the whole request rejected
  with 413, not just truncated.
- **A Postgres SQL function that writes (even just an `update` for a
  side-effect counter) cannot be `stable`** — declaring one that way fails
  at call time with "SELECT is not allowed in a non-volatile function"
  (`match_correction_rules`, caught by a live test, not by inspection).
  Leave it as the default (volatile) if it writes anything at all.
- **iOS `.shortcut` file installs are no longer reliable** — recent iOS
  outright refuses unsigned Shortcut files with no fallback toggle on some
  versions. Lead users to the manual-build instructions.
- **`extractText` in `scan-gmail`**: never revert to concatenating both
  plain and HTML MIME parts — it silently doubles the payload sent to the
  LLM and was the direct cause of permanent import failures on
  heavily-templated marketing/receipt emails.
- **Optional receipt columns** (`receipt_amount`, `receipt_currency`,
  `conversion_rate`, `converted_total`, `default_currency`) weren't created
  by any numbered migration until `multiuser-19-optional-receipt-columns.sql`
  — an environment that hasn't run it may still lack them. `insertReceipt`
  keeps retrying without them on a missing-column error; don't assume they
  exist when reading receipts either.
- **Never assume a forwarded/connected mailbox is the user's primary
  inbox** — check `gmail_connections.email` before diagnosing a "missing"
  email as a code bug.
- **A Groq-hosted model can be deprecated/renamed with no warning**, and
  because every ingestion path shares one `parse-receipt` call, this takes
  down SMS, Gmail, and photo/manual imports simultaneously — it shows up as
  `parse-receipt` returning `upstream_status: 404` (not 429/5xx). Check the
  function's logs for the exact Groq error body, confirm the model still
  exists, and update `LLM_MODEL` — or configure a fallback (`CHAT_LLM_*_FB<n>` or
  `FALLBACK_LLM_*`) so a repeat of this fails over
  automatically instead of going down completely. Stuck `sms_inbox` rows
  from an outage like this recover via You → SMS → View processing
  log's "Retry all," not by re-forwarding anything.

## Ad-hoc analysis (`notebooks/`)

A gitignored Jupyter setup for querying the live database directly, outside
the deployed app — see `notebooks/README.md` for setup and when to reach for
it (investigating a reported issue, prototyping a `parse-receipt` change
against real samples, sanity-checking a fix over real data before shipping
it). Read-only by convention: the one time this project inserted receipts
directly by hand instead of through the normal pipeline, it bypassed the
duplicate check and created duplicates that had to be cleaned up again.

## Working conventions for this repo

- Never touch the iOS app (`ExpenseManager/`, `ios-app/`) unless explicitly
  asked, even when porting logic in the other direction (web → iOS is not
  assumed just because iOS → web has happened repeatedly).
- Never request, print, or hardcode the Supabase `service_role` key or any
  LLM provider key. The anon/publishable key is not sensitive (it already
  ships inside the iOS binary and the web bundle) and is fine to use
  directly.
- Prefer fixing root causes in the Edge Functions/schema over client-side
  workarounds — most of this app's bugs so far have been backend logic
  issues (schema gaps, dedup scope, retry accounting), not UI issues.
- When changing shared logic that's mirrored in multiple places (currency
  conversion, category lists), check whether the other copies need the same
  fix — there is no shared module between the Edge Functions, so drift is
  the default failure mode, not the exception. Duplicate detection is the
  one piece that was moved out of that trap: it lives only in the database
  (`multiuser-24-receipt-dedupe.sql`) — change it there, with a test, never
  by re-adding a check to a caller.

## Agent skills

### Issue tracker

Issues live in GitHub Issues on pras680/expense-manager (via the `gh` CLI). See `docs/agents/issue-tracker.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
