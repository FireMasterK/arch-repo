#!/bin/sh
# Chromium bundles fontconfig 2.17; Arch's caches are from 2.18+.
# Skip the version check so the app does not warn on every launch.
export FONTCONFIG_NO_CHECK_CACHE_VERSION=1

# Opt out of the desktop app's telemetry. This one switch disables, per the
# bundle: product analytics ("sand" client), Braze, Sentry error/crash
# reporting (GLe = isPackaged && !telemetryDisabled), the "dune-reliability"
# session/outbox/trace pipeline, process metrics and feedback submission.
# Statsig gate *exposures* are not gated by this (eventLoggingDisabled is only
# wired to isolated deployments). To drop those too, blackhole the Statsig hosts
# in /etc/hosts: statsigapi.net events.statsigapi.net api.statsigcdn.com
# featureassets.org prodregistryv2.org
export SAND_DISABLE_TELEMETRY=1

exec "/opt/Grok Bot/grok-bot" "$@"
