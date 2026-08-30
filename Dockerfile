# syntax=docker/dockerfile:1
FROM node:20-alpine AS base

# Install pnpm — pinned to match the packageManager field in web/package.json
# so `pnpm install --frozen-lockfile` can parse the committed lock file.
RUN corepack enable && corepack prepare pnpm@10.12.4 --activate

# ── deps stage ──────────────────────────────────────────────────────────────
FROM base AS deps
WORKDIR /app
COPY web/package.json web/pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile

# ── builder stage ───────────────────────────────────────────────────────────
FROM base AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY web/ .

ARG NEXT_PUBLIC_SITE_URL
ENV NEXT_PUBLIC_SITE_URL=${NEXT_PUBLIC_SITE_URL}

# Dummy DATABASE_URL so page-data collection doesn't throw during build.
# The real value is injected at runtime via Container Apps secrets.
ENV DATABASE_URL=postgres://build:build@localhost:5432/build

ENV NEXT_TELEMETRY_DISABLED=1

# Server Actions get a fresh random encryption key per build by default. On
# this app's Single-revision Container App, a deploy fully swaps the server
# out — so any browser tab still open from the previous build then gets
# "Server Action ... was not found on the server" the moment it invokes one.
# Pinning a stable key here keeps action IDs (for unchanged actions) the same
# across builds. Passed as a BuildKit secret, not ARG/ENV, so the value never
# lands in an image layer or the registry build cache. Not marked `required`:
# falls back to Next.js's default random-per-build key (today's behavior)
# until the SERVER_ACTIONS_ENCRYPTION_KEY GitHub secret exists.
RUN --mount=type=secret,id=server_actions_encryption_key \
    NEXT_SERVER_ACTIONS_ENCRYPTION_KEY="$(cat /run/secrets/server_actions_encryption_key 2>/dev/null || true)" pnpm build

# ── runner stage ────────────────────────────────────────────────────────────
FROM node:20-alpine AS runner
WORKDIR /app

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1

RUN addgroup --system --gid 1001 nodejs && \
    adduser --system --uid 1001 nextjs

COPY --from=builder /app/public ./public

# next.config.ts output: 'standalone' produces a self-contained server
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static

USER nextjs

EXPOSE 3000
ENV PORT=3000
ENV HOSTNAME="0.0.0.0"

CMD ["node", "server.js"]
