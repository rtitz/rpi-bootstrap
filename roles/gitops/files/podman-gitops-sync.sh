#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE="/etc/podman-gitops.yml"
BASE_DIR="${BASE_DIR:-/mnt/storage/gitops}"
QUADLET_BASE="/etc/containers/systemd"

mkdir -p "$BASE_DIR" "$QUADLET_BASE"

# Helper to stop and remove all Quadlet units belonging to a stack
remove_stack_quadlets() {
    local stack_name="$1"
    local target_dir="$QUADLET_BASE/$stack_name"

    if [[ -d "$target_dir" ]]; then
        for unit in "$target_dir"/*.container "$target_dir"/*.pod "$target_dir"/*.kube; do
            [[ -e "$unit" ]] || continue
            local svc_name
            svc_name="$(basename "${unit%.*}").service"
            echo "[$stack_name] Stopping $svc_name..."
            systemctl stop "$svc_name" 2>/dev/null || true
        done
        rm -rf "$target_dir"
        systemctl daemon-reload
    fi
}

# Parse YAML into tab-separated fields (name, repo, branch, present, enabled)
while IFS=$'\t' read -r name repo branch present enabled; do
    [[ -z "$name" ]] && continue

    REPO_DIR="$BASE_DIR/$name"
    TARGET_QUADLET_DIR="$QUADLET_BASE/$name"
    cd /tmp

    # 1. Handle present=false: remove Quadlets and cloned repo
    if [[ "$present" != "true" ]]; then
        if [[ -d "$TARGET_QUADLET_DIR" || -d "$REPO_DIR" ]]; then
            echo "[$name] Stack marked present=false. Removing Quadlets and repository..."
            remove_stack_quadlets "$name"
            rm -rf "$REPO_DIR"
        fi
        continue
    fi

    # 2. Clone or update Git repository
    GIT_UPDATED=false
    if [[ ! -d "$REPO_DIR/.git" ]]; then
        echo "[$name] Cloning $repo ($branch)..."
        git clone -b "$branch" "$repo" "$REPO_DIR"
        GIT_UPDATED=true
    else
        chown -R root:root "$REPO_DIR"
        cd "$REPO_DIR"
        git fetch origin "$branch" --quiet
        LOCAL_HASH=$(git rev-parse HEAD)
        REMOTE_HASH=$(git rev-parse "origin/$branch")

        if [[ "$LOCAL_HASH" != "$REMOTE_HASH" ]]; then
            echo "[$name] Git update detected ($LOCAL_HASH -> $REMOTE_HASH). Pulling..."
            git reset --hard "origin/$branch"
            GIT_UPDATED=true
        fi
    fi

    # 3. Handle enabled=false: remove Quadlets so systemd stops the service, keep repo
    if [[ "$enabled" != "true" ]]; then
        if [[ -d "$TARGET_QUADLET_DIR" ]]; then
            echo "[$name] Stack marked enabled=false. Removing active Quadlets..."
            remove_stack_quadlets "$name"
        fi
        continue
    fi

    # 4. Build local image if repo contains a Containerfile/Dockerfile and (Git changed OR image is missing)
    if [[ -f "$REPO_DIR/Containerfile" ]]; then
        if [[ "$GIT_UPDATED" == "true" ]] || ! podman image exists "localhost/$name:latest"; then
            echo "[$name] Building local image from Containerfile..."
            podman build -t "localhost/$name:latest" -f "$REPO_DIR/Containerfile" "$REPO_DIR"
        fi
    elif [[ -f "$REPO_DIR/Dockerfile" ]]; then
        if [[ "$GIT_UPDATED" == "true" ]] || ! podman image exists "localhost/$name:latest"; then
            echo "[$name] Building local image from Dockerfile..."
            podman build -t "localhost/$name:latest" -f "$REPO_DIR/Dockerfile" "$REPO_DIR"
        fi
    fi

    # 5. Sync Quadlet unit files into /etc/containers/systemd/<name>/
    mkdir -p "$TARGET_QUADLET_DIR"
    shopt -s nullglob
    QUADLET_FILES=(
        "$REPO_DIR"/*.container
        "$REPO_DIR"/*.network
        "$REPO_DIR"/*.volume
        "$REPO_DIR"/*.pod
        "$REPO_DIR"/*.kube
    )
    shopt -u nullglob

    if [[ ${#QUADLET_FILES[@]} -eq 0 ]]; then
        echo "[$name] WARNING: No Quadlet files (*.container, *.pod, etc.) found in $REPO_DIR."
        continue
    fi

    # Compare file count and byte-for-byte contents before copying
    FILES_CHANGED=false
    if [[ $(ls -1A "$TARGET_QUADLET_DIR" | wc -l) -ne ${#QUADLET_FILES[@]} ]]; then
        FILES_CHANGED=true
    else
        for f in "${QUADLET_FILES[@]}"; do
            if ! cmp -s "$f" "$TARGET_QUADLET_DIR/$(basename "$f")"; then
                FILES_CHANGED=true
                break
            fi
        done
    fi

    if [[ "$FILES_CHANGED" == "true" ]]; then
        rm -f "$TARGET_QUADLET_DIR"/*
        cp "${QUADLET_FILES[@]}" "$TARGET_QUADLET_DIR/"
    fi

    # Reload systemd only if new/updated Quadlet files were copied or Git changed
    if [[ "$FILES_CHANGED" == "true" || "$GIT_UPDATED" == "true" ]]; then
        systemctl daemon-reload
    fi

    # Ensure host bind-mount directories defined in Volume= exist before starting
    for unit in "$TARGET_QUADLET_DIR"/*.container; do
        [[ -e "$unit" ]] || continue
        (grep -E '^Volume=/' "$unit" || true) | cut -d'=' -f2- | cut -d':' -f1 | while read -r host_path; do
            [[ -n "$host_path" ]] && mkdir -p "$host_path"
        done
    done

    # 6. Start or restart generated services
    for unit in "$TARGET_QUADLET_DIR"/*.container "$TARGET_QUADLET_DIR"/*.pod "$TARGET_QUADLET_DIR"/*.kube; do
        [[ -e "$unit" ]] || continue
        SVC_NAME="$(basename "${unit%.*}").service"

        if [[ "$GIT_UPDATED" == "true" ]]; then
            echo "[$name] Restarting $SVC_NAME to apply Git changes..."
            systemctl restart "$SVC_NAME"
        elif ! systemctl is-active --quiet "$SVC_NAME"; then
            echo "[$name] Starting $SVC_NAME..."
            systemctl start "$SVC_NAME"
        fi
    done

done < <(python3 -c '
import yaml, sys
with open(sys.argv[1]) as f:
    data = yaml.safe_load(f) or {}
for s in data.get("stacks", []):
    print("\t".join([
        str(s.get("name", "")),
        str(s.get("repo", "")),
        str(s.get("branch", "main")),
        str(s.get("present", True)).lower(),
        str(s.get("enabled", True)).lower(),
    ]))
' "$CONFIG_FILE")

# --- Rootful Image Prune (Every 24 hours / 1440 minutes) ---
TRACK_FILE="/tmp/podman_prune_rootful_timestamp"
if [[ ! -f "$TRACK_FILE" ]] || ! find "$TRACK_FILE" -mmin -1440 | grep -q .; then
    echo "[$(date)] Running scheduled rootful global image prune..."
    podman image prune -a -f
    touch "$TRACK_FILE"
fi
