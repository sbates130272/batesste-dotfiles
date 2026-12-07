# shellcheck shell=sh
# Claude Code gateway + telemetry environment.
#
# Sourced, never executed, so there is no shebang; .profile may be read by a
# POSIX sh, so keep this file to plain exports.
#
# Reaches login shells via .profile and interactive shells via .bashrc. The VS
# Code extension (which launches without a login shell) gets these vars via
# claudeCode.environmentVariables, written to ~/.vscode-server/data/Machine/
# settings.json by install.sh's generate_vscode_settings().
#
# These live here rather than in ~/.claude/settings.json because third-party
# installers (.pixel-agents) rewrite settings.json from scratch, replacing the
# stow symlink and dropping its env block. Keeping the gateway config in the
# environment means a clobbered settings.json costs hooks, not connectivity.
#
# Sourced from both .profile and .bashrc so non-interactive shells
# (ssh host cmd) get it too.

export ANTHROPIC_BASE_URL="https://llm-api.amd.com/Anthropic"

# Model selection. install.sh's generate_vscode_settings() sources this file,
# so these are the only copy of the model names.
#
# Pin each alias to a canonical Anthropic ID rather than the gateway's display
# name ("Claude-Opus-5.5"): the gateway accepts both, but Claude Code only
# enables effort levels, adaptive thinking and the 1M window for IDs it
# recognises. Check what the gateway serves with GET $ANTHROPIC_BASE_URL/v1/models.
#
# ANTHROPIC_MODEL is deliberately not set: it outranks the "model" setting, so
# a /model choice would be discarded at every launch. ANTHROPIC_DEFAULT_MODEL
# only supplies the default when nothing has been chosen.
export ANTHROPIC_DEFAULT_MODEL="opus"
export ANTHROPIC_DEFAULT_FABLE_MODEL="claude-fable-5-2"
export ANTHROPIC_DEFAULT_OPUS_MODEL="claude-opus-5-5"
export ANTHROPIC_DEFAULT_SONNET_MODEL="claude-sonnet-5-5"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="claude-haiku-5-5"

export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1"
export CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS="1"
export ENABLE_TOOL_SEARCH="true"

export CLAUDE_CODE_ENABLE_TELEMETRY="1"
export CLAUDE_CODE_ENHANCED_TELEMETRY_BETA="1"
export OTEL_EXPORTER_OTLP_ENDPOINT="https://collector.slug.amd.com"
export OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf"
export OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE="cumulative"
export OTEL_METRICS_EXPORTER="otlp"
export OTEL_TRACES_EXPORTER="otlp"
export OTEL_LOGS_EXPORTER="otlp"

# Keep prompt and tool payloads out of telemetry.
export OTEL_LOG_USER_PROMPTS="0"
export OTEL_LOG_TOOL_CONTENT="0"
export OTEL_LOG_TOOL_DETAILS="0"
export OTEL_LOG_RAW_API_BODIES="0"
