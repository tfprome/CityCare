# syntax=docker/dockerfile:1
# Both stages use the same Alpine release so the copied node binary matches musl/libstdc++.
ARG ALPINE_VERSION=3.25

# ---- Stage 1: install production dependencies only ----
FROM node:22-alpine${ALPINE_VERSION} AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --no-audit --no-fund

# ---- Test stages (CI only, ci/scripts/test.sh): lint + unit tests with the dev dependencies ----
# Nothing below depends on them, so a normal `docker build` skips them and the runtime image never
# holds dev dependencies or tests. The results (exit codes, lint output, JUnit XML) are exported with
#   docker build --target test-report --output type=local,dest=reports/test/<service> .
# The RUN never fails on purpose: test.sh reads the exit codes, so the report is exported either way.
FROM node:22-alpine${ALPINE_VERSION} AS test
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --no-audit --no-fund
COPY . .
RUN mkdir -p reports \
 && { npm run --silent lint > reports/lint.txt 2>&1; echo $? > reports/lint-exit; cat reports/lint.txt; } \
 && { npm test; echo $? > reports/test-exit; }

FROM scratch AS test-report
COPY --from=test /app/reports /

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
EXPOSE 4003
# tini as PID 1 forwards SIGTERM to node, so pods stop quickly on rollouts.
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "src/index.js"]
