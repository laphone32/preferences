#!/usr/bin/env bash

# File: agent/common.sh

export PREFERENCES_AGENT="$PREFERENCES_DIR/agent"
export PREFERENCES_AGENT_CLI_DIR="$PREFERENCES_AGENT/cli"
export PREFERENCES_AGENT_MCP_DIR="$PREFERENCES_AGENT/mcp"
export PREFERENCES_AGENT_SKILLS="$PREFERENCES_AGENT/skills"

sourceShare bash utils.sh 2>/dev/null || source "$PREFERENCES_DIR/bash/share/bash/utils.sh" 2>/dev/null || true

export PREFERENCES_WORKSPACE_AGENT="$(command -v workspace &>/dev/null && workspace agent || echo "${PREFERENCES_WORKSPACE:-$PREFERENCES_DIR/.workspace}/agent")"
export PREFERENCES_AGENT_RUN_DIR="$PREFERENCES_WORKSPACE_AGENT/mcp"

# CLI specific settings
export PREFERENCES_AGY_SBX_KIT="docker.io/olegselajev241/agy-sbx-kit:latest"
export PREFERENCES_AGY_SBX_MIXIN="$PREFERENCES_AGENT_CLI_DIR/agy/sbx-mixin"

export PREFERENCES_AGENT_CONV_DIR="$PREFERENCES_WORKSPACE_AGENT/sbx/conversation"
# Per-sandbox artifact dirs, mounted into each sandbox at the same absolute path
export PREFERENCES_AGENT_ARTIFACT_DIR="$PREFERENCES_WORKSPACE_AGENT/sbx/artifact"
# Copies of sandbox-only files fetched when a link is opened (see bin/xdg-open-file)
export PREFERENCES_AGENT_FETCH_DIR="$PREFERENCES_WORKSPACE_AGENT/sbx/fetch"
# Cached sandbox mount table (name, status, host, guest), refreshed whenever sbx is reachable
export PREFERENCES_AGENT_MOUNT_CACHE="$PREFERENCES_WORKSPACE_AGENT/sbx/mounts.tsv"
export PREFERENCES_AGENT_SBX_SHARE="$PREFERENCES_AGENT/share/sbx"

function get_agent_guest_conversation_dir() {
    local agent_name="$1"
    case "$agent_name" in
        agy)
            echo "/home/agent/.gemini/antigravity-cli/brain"
            ;;
        claude)
            echo "/home/agent/.claude/projects"
            ;;
        codex)
            echo "/home/agent/.codex/sessions"
            ;;
        *)
            echo "/home/agent/.${agent_name}/conversations"
            ;;
    esac
}

function get_agent_host_conversation_dir() {
    local sandbox_name="$1"
    echo "$PREFERENCES_AGENT_CONV_DIR/$sandbox_name"
}

function get_agent_host_artifact_dir() {
    local sandbox_name="$1"
    echo "$PREFERENCES_AGENT_ARTIFACT_DIR/$sandbox_name"
}

# Global (always-loaded) instruction file of each agent inside the sandbox
function get_agent_guest_instruction_file() {
    local agent_name="$1"
    case "$agent_name" in
        agy)
            echo "/home/agent/.gemini/antigravity-cli/AGENTS.md"
            ;;
        claude)
            echo "/home/agent/.claude/CLAUDE.md"
            ;;
        codex)
            echo "/home/agent/.codex/AGENTS.md"
            ;;
        *)
            echo ""
            ;;
    esac
}

# Print the sbx mount table as TSV lines: name<TAB>status<TAB>host<TAB>guest
# Refreshes $PREFERENCES_AGENT_MOUNT_CACHE when sbx is reachable, otherwise prints the cache.
function get_agent_sbx_mount_table() {
    local json=""
    if command -v sbx &>/dev/null; then
        json="$(sbx ls --format json </dev/null 2>/dev/null || true)"
    fi
    local table=""
    if [ -n "$json" ]; then
        table="$(printf '%s' "$json" | python3 -I "$PREFERENCES_AGENT_SBX_SHARE/mount-table.py" 2>/dev/null || true)"
    fi
    if [ -n "$table" ]; then
        mkdir -p "$(dirname "$PREFERENCES_AGENT_MOUNT_CACHE")"
        printf '%s\n' "$table" > "$PREFERENCES_AGENT_MOUNT_CACHE.$$" && mv -f "$PREFERENCES_AGENT_MOUNT_CACHE.$$" "$PREFERENCES_AGENT_MOUNT_CACHE"
        printf '%s\n' "$table"
    elif [ -f "$PREFERENCES_AGENT_MOUNT_CACHE" ]; then
        # sbx unreachable: mounts are still valid, but nothing is running
        awk -F'\t' 'BEGIN{OFS="\t"} {$2="stopped"; print}' "$PREFERENCES_AGENT_MOUNT_CACHE"
    fi
}

