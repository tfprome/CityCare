# syntax=docker/dockerfile:1
ARG PYTHON_IMAGE=python:3.12-alpine

# ---- Stage 1: build a self-contained virtualenv ----
FROM ${PYTHON_IMAGE} AS build
RUN python -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH
COPY requirements.txt .
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install -r requirements.txt \
 && pip uninstall -y pip setuptools wheel || true

# ---- Test stages (CI only, ci/scripts/test.sh): ruff + pytest with the dev requirements ----
# Nothing below depends on them, so a normal `docker build` skips them and the runtime image never
# holds pytest, ruff or the tests. The results (exit codes, lint output, JUnit XML) are exported with
#   docker build --target test-report --output type=local,dest=reports/test/notification-service .
# The RUN never fails on purpose: test.sh reads the exit codes, so the report is exported either way.
FROM ${PYTHON_IMAGE} AS test
WORKDIR /app
COPY requirements.txt requirements-dev.txt ./
RUN --mount=type=cache,target=/root/.cache/pip \
    pip install -r requirements-dev.txt
COPY . .
RUN mkdir -p reports \
 && { ruff check --output-format=full . > reports/lint.txt 2>&1; echo $? > reports/lint-exit; cat reports/lint.txt; } \
 && { pytest --junitxml=reports/junit.xml; echo $? > reports/test-exit; }

FROM scratch AS test-report
COPY --from=test /app/reports /

# ---- Stage 2: runtime = Python + the venv only (no pip, no build files) ----
FROM ${PYTHON_IMAGE}
# The base image ships its own pip; nothing needs it at runtime, so remove it (smaller attack surface).
# apk upgrade picks up Alpine security fixes released after the base image was built.
RUN apk upgrade --no-cache \
 && { python -m pip uninstall -y pip setuptools wheel 2>/dev/null; true; } \
 && rm -rf /usr/local/bin/pip* \
 && addgroup -S -g 10001 app \
 && adduser -S -u 10001 -G app -H app
ENV PATH=/opt/venv/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1
COPY --from=build /opt/venv /opt/venv

WORKDIR /app
COPY --chown=10001:10001 app ./app

# Numeric non-root user so Kubernetes can enforce runAsNonRoot.
USER 10001
EXPOSE 5000
# uvicorn handles SIGTERM itself, so no init process is needed: it stops taking requests,
# waits for the ones in flight (at most 8 s, under Docker's 10 s stop timeout), then runs the
# lifespan shutdown that stops the workers and closes RabbitMQ and MongoDB.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "5000", "--timeout-graceful-shutdown", "8"]
