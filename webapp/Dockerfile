# Production image for the webapp: a static Vite build served by nginx.
# Build context is webapp/:   docker build -t billskills-webapp webapp
#
# No Supabase values are baked in. The container reads SUPABASE_URL and
# SUPABASE_ANON_KEY at start-up (docker/prod/40-runtime-config.sh), so the
# image CI tested is the same image that gets deployed.
FROM node:22-bookworm-slim AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
RUN npm run build

# Unprivileged nginx: runs as uid 101, listens on 8080.
FROM nginxinc/nginx-unprivileged:stable-alpine
COPY docker/prod/nginx.conf /etc/nginx/conf.d/default.conf
COPY docker/prod/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY --chmod=0755 docker/prod/40-runtime-config.sh /docker-entrypoint.d/40-runtime-config.sh
COPY --from=build /app/dist /usr/share/nginx/html
# index.html becomes a template: the start-up script renders it into
# /tmp/www with the runtime config filled in, and nginx serves that copy.
# Nothing else under the web root is written at runtime, so the root
# filesystem can be mounted read-only (give /tmp a writable volume).
USER root
RUN mkdir -p /opt/billskills \
 && mv /usr/share/nginx/html/index.html /opt/billskills/index.html.tpl \
 && rm -f /usr/share/nginx/html/50x.html
USER 101
EXPOSE 8080
