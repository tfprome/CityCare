# syntax=docker/dockerfile:1
# Both stages use the same Alpine release so the copied node binary matches musl/libstdc++.
ARG ALPINE_VERSION=3.25

# ---- Stage 1: install production dependencies only ----
FROM node:22-alpine${ALPINE_VERSION} AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --no-audit --no-fund

# ---- Stage 2: runtime = plain Alpine + node binary (no npm / yarn / corepack) ----
FROM alpine:${ALPINE_VERSION}
RUN apk upgrade --no-cache \
 && apk add --no-cache libstdc++ tini \
 && addgroup -S -g 10001 app \
 && adduser -S -u 10001 -G app -H app
COPY --from=deps /usr/local/bin/node /usr/local/bin/node

WORKDIR /app
ENV NODE_ENV=production
COPY --from=deps --chown=10001:10001 /app/node_modules ./node_modules
COPY --chown=10001:10001 package.json ./
COPY --chown=10001:10001 src ./src

# Numeric non-root user so Kubernetes can enforce runAsNonRoot.
USER 10001
EXPOSE 8000
# tini as PID 1 forwards SIGTERM to node, so pods stop quickly on rollouts.
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "src/index.js"]
