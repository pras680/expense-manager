#!/bin/sh
# Runs before nginx starts (the image's /docker-entrypoint.d hook). Writes
# index.html with the two runtime-config <meta> tags filled in from the
# environment; src/lib/env.ts reads them. Fails the container start rather
# than serving an app with no backend configured.
set -eu
tpl="${BILLSKILLS_INDEX_TEMPLATE:-/opt/billskills/index.html.tpl}"
out="${BILLSKILLS_WEB_DIR:-/tmp/www}/index.html"

: "${SUPABASE_URL:?SUPABASE_URL is not set}"
: "${SUPABASE_ANON_KEY:?SUPABASE_ANON_KEY is not set}"

# Both values go into an HTML attribute through sed, so allow only the
# characters a URL or a Supabase key is made of.
for value in "$SUPABASE_URL" "$SUPABASE_ANON_KEY"; do
  case "$value" in
    *[!A-Za-z0-9._~:/@+=-]*)
      echo "runtime-config: SUPABASE_URL / SUPABASE_ANON_KEY contain an unsupported character" >&2
      exit 1 ;;
  esac
done

mkdir -p "$(dirname "$out")"
sed \
  -e "s|\(name=\"billskills-supabase-url\" content=\"\)[^\"]*\"|\1${SUPABASE_URL}\"|" \
  -e "s|\(name=\"billskills-supabase-anon-key\" content=\"\)[^\"]*\"|\1${SUPABASE_ANON_KEY}\"|" \
  "$tpl" > "$out"

grep -q "name=\"billskills-supabase-url\" content=\"${SUPABASE_URL}\"" "$out" \
  && grep -q "name=\"billskills-supabase-anon-key\" content=\"${SUPABASE_ANON_KEY}\"" "$out" \
  || { echo "runtime-config: the config <meta> tags were not found in $tpl" >&2; exit 1; }
echo "runtime-config: wrote $out for ${SUPABASE_URL}"
