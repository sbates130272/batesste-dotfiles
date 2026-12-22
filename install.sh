#!/usr/bin/env bash
set -euo pipefail

DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

_DO_FORCE=0
_DO_ZSCALER=0
_CLAUDE_PROXY_URL=""
_DATESTAMP=""
_OLD_ROOT=""
_ZSCALER_CA_CERT="${ZSCALER_CA_CERT:-/usr/local/share/ca-certificates/amd-corp-cert-zscalar.crt}"
_BUILDKIT_IMAGE="${BUILDKIT_IMAGE:-local/buildkit-amd:latest}"
_ALPINE_IMAGE="${ALPINE_IMAGE:-local/alpine-amd:3.20}"
_BUILDX_BUILDER_NAME="${BUILDX_BUILDER_NAME:-amd-moby-buildkit}"
_BUILDX_NODES=("APCAN-CG6421S1P")
_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
_STATE_FILE="$_STATE_DIR/install-state"

# Top-level directories that are not stow packages. templates/ holds
# envsubst inputs consumed by expand_templates() and scripts/ is run from the
# repo; stowing either drops its contents straight into $HOME, which is how
# ~/aws-credentials and friends appeared.
_NON_PACKAGES=(templates scripts vendor certs)

log() { echo "[dotfiles] $*"; }

is_buildx_node() {
    local h; h="$(hostname)"
    local n; for n in "${_BUILDX_NODES[@]}"; do [[ "$h" == "$n" ]] && return 0; done
    return 1
}

is_package() {
    local candidate="$1" np
    for np in "${_NON_PACKAGES[@]}"; do
        [[ "$candidate" == "$np" ]] && return 1
    done
    return 0
}

check_secrets_unlocked() {
    local secrets_src="$DOTFILES_DIR/secrets/.secrets.env"

    # If secrets/ is not in the repo at all, nothing to check.
    [[ -d "$DOTFILES_DIR/secrets" ]] || return 0

    # git-crypt leaves encrypted files as binary blobs. grep -qI tests whether
    # the file contains only printable text; failure means it is still locked.
    if [[ ! -f "$secrets_src" ]] || ! grep -qI '' "$secrets_src" 2>/dev/null; then
        echo ""
        echo "[dotfiles] ERROR: secrets/.secrets.env is still encrypted (git-crypt is locked)."
        echo "           Run:   git-crypt unlock"
        echo "           Then re-run: ./install.sh"
        echo ""
        exit 1
    fi
}

check_deps() {
    local missing=()
    for dep in stow git git-crypt envsubst; do
        if ! command -v "$dep" &>/dev/null; then
            missing+=("$dep")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Missing dependencies: ${missing[*]}"
        echo "Install with: sudo apt install stow git git-crypt gettext-base"
        echo "Missing: ${missing[*]}"
        exit 1
    fi
}

backup_conflicts() {
    local pkg="$1"
    local pkg_dir="$DOTFILES_DIR/$pkg"

    while IFS= read -r -d '' src; do
        local rel="${src#"$pkg_dir/"}"
        local target="$HOME/$rel"

        # When stow folds a package subdirectory into a single symlink,
        # $HOME/<rel> resolves *through* it to the package file itself. That
        # file is not a symlink, so the -f test below would treat it as a
        # conflict and mv the repo's own file out to a .<stamp> backup.
        local resolved_target
        resolved_target="$(readlink -f "$target" 2>/dev/null || true)"
        if [[ -n "$resolved_target" && "$resolved_target" == "$DOTFILES_DIR"/* ]]; then
            continue
        fi

        if [[ -f "$target" && ! -L "$target" ]]; then
            log "Backing up $target -> ${target}.${_DATESTAMP}"
            mv "$target" "${target}.${_DATESTAMP}"
        elif [[ -L "$target" ]]; then
            local resolved
            resolved="$(readlink -f "$target" 2>/dev/null || true)"
            if [[ "$resolved" != "$(readlink -f "$src")" ]]; then
                log "Backing up $target -> ${target}.${_DATESTAMP}"
                mv "$target" "${target}.${_DATESTAMP}"
            fi
        fi
    done < <(find "$pkg_dir" -type f -print0)
}

# Resolve a symlink to the dotfiles checkout it points into, if it looks like a
# stow link for package file $rel. Prints that checkout's root, or returns 1.
# Uses realpath -m so it still works when the old checkout is already gone.
link_dotfiles_root() {
    local target="$1" pkg="$2" rel="$3"
    local raw abs suffix="/$pkg/$rel"

    raw="$(readlink "$target")" || return 1
    [[ "$raw" == /* ]] || raw="$(dirname "$target")/$raw"
    abs="$(realpath -m "$raw")"
    [[ "$abs" == *"$suffix" ]] || return 1
    printf '%s\n' "${abs%"$suffix"}"
}

# Emit "target<TAB>old_root" for every link in $HOME that a *different* checkout
# of this repo created. Directories are checked too: stow folds a package
# subdirectory into a single symlink when nothing else lives there, so the
# per-file scan alone would miss e.g. ~/.claude/hooks -> <old>/claude/.claude/hooks.
find_foreign_links() {
    local pkg="$1"
    local pkg_dir="$DOTFILES_DIR/$pkg"
    local src rel target root

    while IFS= read -r -d '' src; do
        rel="${src#"$pkg_dir/"}"
        target="$HOME/$rel"
        [[ -L "$target" ]] || continue
        root="$(link_dotfiles_root "$target" "$pkg" "$rel")" || continue
        [[ "$root" == "$DOTFILES_DIR" ]] && continue
        printf '%s\t%s\n' "$target" "$root"
    done < <(find "$pkg_dir" -mindepth 1 \( -type f -o -type d \) -print0 | sort -z)
}

# Moving or re-cloning the repo leaves the old checkout's symlinks in place,
# still shadowing the new one. Report them up front and refuse to continue
# unless --force, so an install can never end up split across two checkouts.
check_relocation() {
    local -a foreign=()
    local -A roots=()
    local pkg line target root

    for pkg in "$@"; do
        [[ -d "$DOTFILES_DIR/$pkg" ]] || continue
        while IFS= read -r line; do
            [[ -n "$line" ]] && foreign+=("$line")
        done < <(find_foreign_links "$pkg")
    done

    [[ ${#foreign[@]} -eq 0 ]] && return 0

    for line in "${foreign[@]}"; do
        roots["${line#*$'\t'}"]=1
    done
    for root in "${!roots[@]}"; do
        _OLD_ROOT="$root"
    done

    echo ""
    log "This repo has moved. ${#foreign[@]} link(s) still point at another checkout:"
    for root in "${!roots[@]}"; do
        echo "             old: $root"
    done
    echo "             new: $DOTFILES_DIR"
    echo ""
    for line in "${foreign[@]}"; do
        echo "               ${line%%$'\t'*}"
    done
    echo ""

    if [[ "$_DO_FORCE" -ne 1 ]]; then
        echo "[dotfiles] ERROR: refusing to take over links owned by another checkout."
        echo "           Leaving them would split this install across two repos."
        echo "           Re-run with --force to repoint them at $DOTFILES_DIR."
        echo ""
        exit 1
    fi

    log "--force given: repointing the above at $DOTFILES_DIR"
    for line in "${foreign[@]}"; do
        target="${line%%$'\t'*}"
        log "  removing $target"
        # Only the link is removed; the old checkout's content is left intact.
        rm -rf "$target"
    done
}

git_head()     { git -C "$1" rev-parse HEAD 2>/dev/null; }
git_describe() { git -C "$1" describe --tags --always --dirty 2>/dev/null || echo "unknown"; }
git_date()     { git -C "$1" log -1 --format=%cs 2>/dev/null || echo "unknown"; }

state_get() {
    [[ -f "$_STATE_FILE" ]] || return 1
    local v
    v="$(grep "^$1=" "$_STATE_FILE" 2>/dev/null | tail -1 | cut -d= -f2-)" || true
    [[ -n "$v" ]] && printf '%s\n' "$v"
}

# Shout if this checkout is behind whatever was installed last. Compares against
# the recorded install stamp, or against the old checkout when one was found
# still on disk during the relocation scan.
version_check() {
    local prev_sha prev_desc prev_date prev_src cur_sha behind

    prev_sha="$(state_get DOTFILES_INSTALLED_SHA || true)"
    prev_desc="$(state_get DOTFILES_INSTALLED_DESCRIBE || true)"
    prev_date="$(state_get DOTFILES_INSTALLED_DATE || true)"
    prev_src="$(state_get DOTFILES_INSTALLED_FROM || true)"

    if [[ -n "$_OLD_ROOT" && -d "$_OLD_ROOT/.git" ]]; then
        local old_sha
        old_sha="$(git_head "$_OLD_ROOT" || true)"
        if [[ -n "$old_sha" ]]; then
            prev_sha="$old_sha"
            prev_desc="$(git_describe "$_OLD_ROOT")"
            prev_date="$(git_date "$_OLD_ROOT")"
            prev_src="$_OLD_ROOT"
        fi
    fi

    [[ -n "$prev_sha" ]] || return 0
    cur_sha="$(git_head "$DOTFILES_DIR" || true)"
    [[ -n "$cur_sha" && "$cur_sha" != "$prev_sha" ]] || return 0

    # The previous commit has to be present here for the comparison to mean
    # anything; it will not be if that checkout was never fetched from.
    git -C "$DOTFILES_DIR" cat-file -e "${prev_sha}^{commit}" 2>/dev/null || return 0

    if git -C "$DOTFILES_DIR" merge-base --is-ancestor "$cur_sha" "$prev_sha" 2>/dev/null; then
        behind="$(git -C "$DOTFILES_DIR" rev-list --count "${cur_sha}..${prev_sha}" 2>/dev/null || echo "?")"
        echo ""
        echo "[dotfiles] ############################################################"
        echo "[dotfiles] #  WARNING: INSTALLING AN OLDER VERSION OF DOTFILES"
        echo "[dotfiles] ############################################################"
        echo "[dotfiles] #  installing : $(git_describe "$DOTFILES_DIR")  ($(git_date "$DOTFILES_DIR"))"
        echo "[dotfiles] #  previously : ${prev_desc:-$prev_sha}  (${prev_date:-unknown})"
        echo "[dotfiles] #  from       : ${prev_src:-unknown}"
        echo "[dotfiles] #"
        echo "[dotfiles] #  This checkout is $behind commit(s) BEHIND what is installed."
        echo "[dotfiles] #  Continuing will roll those changes back."
        echo "[dotfiles] ############################################################"
        echo ""
    elif ! git -C "$DOTFILES_DIR" merge-base --is-ancestor "$prev_sha" "$cur_sha" 2>/dev/null; then
        echo ""
        log "NOTE: this checkout has diverged from what was installed last"
        log "      installing : $(git_describe "$DOTFILES_DIR")"
        log "      previously : ${prev_desc:-$prev_sha} (${prev_src:-unknown})"
        echo ""
    fi
}

record_install() {
    local sha
    sha="$(git_head "$DOTFILES_DIR" || true)"
    [[ -n "$sha" ]] || return 0
    install -d "$_STATE_DIR"
    {
        echo "DOTFILES_INSTALLED_SHA=$sha"
        echo "DOTFILES_INSTALLED_DESCRIBE=$(git_describe "$DOTFILES_DIR")"
        echo "DOTFILES_INSTALLED_DATE=$(git_date "$DOTFILES_DIR")"
        echo "DOTFILES_INSTALLED_FROM=$DOTFILES_DIR"
    } > "$_STATE_FILE"
}

stow_package() {
    local pkg="$1"
    if ! is_package "$pkg"; then
        log "Refusing to stow $pkg (not a stow package; its contents belong in the repo)"
        return 0
    fi
    if [[ -d "$DOTFILES_DIR/$pkg" ]]; then
        [[ "$_DO_FORCE" -eq 1 ]] && backup_conflicts "$pkg"
        log "Stowing $pkg"
        # claude is unfolded: Windows-side tools (e.g. the Claude Code VS Code
        # extension's skill installer) mkdir() through ~/.claude/skills over
        # \\wsl.localhost\, which fails on a folded directory symlink because
        # Node doesn't follow the WSL IO_REPARSE_TAG_LX_SYMLINK reparse point
        # the way .NET/PowerShell does. Per-file symlinks sidestep that.
        local -a stow_opts=(--dir="$DOTFILES_DIR" --target="$HOME" --restow)
        [[ "$pkg" == "claude" ]] && stow_opts+=(--no-folding)
        stow "${stow_opts[@]}" "$pkg"
        if [[ "$pkg" == "claude" ]]; then generate_claude_settings_base; fi
    else
        log "Skipping $pkg (directory not found)"
    fi
}


usage() {
    echo "Usage: $0 [--claude-proxy [url]] [--zscaler] [--force] [packages...]"
    echo ""
    echo "Options:"
    echo "  --claude-proxy [url]"
    echo "                Route Claude API traffic through an HTTP proxy. Sets .proxy"
    echo "                in ~/.claude/settings.local.json and claudeCode.proxyUrl in"
    echo "                the VS Code extension. Only Claude traffic is proxied —"
    echo "                HTTP_PROXY/HTTPS_PROXY are never set."
    echo "                url defaults to http://127.0.0.1:8888 if omitted."
    echo "                Use http://<host>:8888 on LAN nodes that reach the AMD tinyproxy"
    echo "                directly (e.g. --claude-proxy http://10.0.0.107:8888)."
    echo "                Rerunning without --claude-proxy removes the proxy setting (idempotent)."
    echo "  --zscaler     Install the AMD ZScaler CA cert from certs/amd-corp-cert-zscalar.crt"
    echo "                to /usr/local/share/ca-certificates/ (requires sudo), run"
    echo "                update-ca-certificates, copy the enriched system bundle to"
    echo "                ~/.docker/certs/, and write VM_CA_CERT_FILE + AMD_CERT to"
    echo "                ~/.config/amd-corp-env.sh. Run once on any AMD corporate"
    echo "                node. Idempotent."
    echo "  --force       Back up conflicting files before stowing (backup extension: .YYYYMMDD_HHMMSS),"
    echo "                and take over symlinks left behind by another checkout of this repo."
    echo ""
    echo "If the repo has been moved or re-cloned, links from the old location are"
    echo "listed and the install aborts unless --force is given. The version actually"
    echo "being installed is compared against the last recorded install, and a"
    echo "downgrade is reported loudly before anything is changed."
    echo ""
    echo "Environment overrides:"
  echo "  BUILDX_BUILDER_NAME     Docker buildx builder name (default: amd-moby-buildkit).
                          Docker buildkit setup only runs on nodes in _BUILDX_NODES."
    echo ""
    echo "Available packages:"
    for d in "$DOTFILES_DIR"/*/; do
        is_package "$(basename "$d")" && echo "  $(basename "$d")"
    done
    echo ""
    echo "With no arguments, installs all packages without running bootstrap."
}

main() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    check_deps
    check_secrets_unlocked

    local args=()
    local pkg_name
    local argv=("$@")
    local i=0
    while [[ $i -lt ${#argv[@]} ]]; do
        local arg="${argv[$i]}"
        if [[ "$arg" == "--claude-proxy" ]]; then
            # Optional URL follows; if next token looks like a URL take it,
            # otherwise default to localhost tunnel.
            if [[ $((i + 1)) -lt ${#argv[@]} && "${argv[$((i + 1))]}" == http* ]]; then
                i=$((i + 1))
                _CLAUDE_PROXY_URL="${argv[$i]}"
            else
                _CLAUDE_PROXY_URL="http://127.0.0.1:8888"
            fi
        elif [[ "$arg" == "--zscaler" ]]; then
            _DO_ZSCALER=1
        elif [[ "$arg" == "--force" ]]; then
            _DO_FORCE=1
            _DATESTAMP="$(date +%Y%m%d_%H%M%S)"
        elif [[ "$arg" == --* ]]; then
            echo "ERROR: unknown option: $arg" >&2
            exit 1
        else
            args+=("$arg")
        fi
        i=$((i+1))
    done

    local packages=("${args[@]+"${args[@]}"}")
    local full_install=0

    if [[ ${#packages[@]} -eq 0 ]]; then
        full_install=1
        # Install all packages (skip hidden dirs, non-directories, non-packages)
        while IFS= read -r -d '' dir; do
            pkg_name="$(basename "$dir")"
            is_package "$pkg_name" && packages+=("$pkg_name")
        done < <(find "$DOTFILES_DIR" -maxdepth 1 -mindepth 1 -type d -not -name '.*' -print0 | sort -z)
    fi

    log "Installing dotfiles from $DOTFILES_DIR"

    init_submodules

    # Both run before anything is stowed, so a stale or downgraded install is
    # reported while the tree is still untouched.
    check_relocation "${packages[@]}"
    version_check

    for pkg in "${packages[@]}"; do
        stow_package "$pkg"
    done

    install_zscaler_cert
    if [[ "$full_install" -eq 1 ]]; then
        expand_templates
        build_alpine_image
        build_buildkit_image
        bootstrap_buildx_builder
        install_git_hooks
    fi
    record_install
    post_install_reminders
    log "Done."
}

expand_templates() {
    local secrets="$HOME/.secrets.env"
    local tmpl_dir="$DOTFILES_DIR/templates"

    if [[ ! -f "$secrets" ]]; then
        echo ""
        echo "[dotfiles] ERROR: $secrets not found."
        echo "           Run: git-crypt unlock"
        echo "           Then re-run: ./install.sh"
        exit 1
    fi

    # If the file is still encrypted (binary/locked), sourcing it would fail.
    if ! grep -qI '' "$secrets" 2>/dev/null; then
        echo ""
        echo "[dotfiles] ERROR: $secrets is still encrypted."
        echo "           Run: git-crypt unlock"
        echo "           Then re-run: ./install.sh"
        exit 1
    fi

    # Source secrets into a subshell so envsubst can see them, then write outputs.
    (
        # Use eval-based export to handle values with spaces (e.g. HTTP header strings)
        # that plain `set -a; . file` would misparse as commands.
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line//[[:space:]]/}" ]] && continue
            export "${line?}"
        done < "$secrets"

        local missing=()
        local required=(
            AWS_ACCESS_KEY_ID
            AWS_SECRET_ACCESS_KEY
            AWS_BATESSTE_PMEM_KEY_B64
            DOCKER_USERNAME
            DOCKER_PAT
            GH_TOKEN_STEBATES_AMDENG
            GH_TOKEN_SBATES130272
            HF_TOKEN
            OPENROUTER_API_KEY
            ANTHROPIC_API_KEY
            ANTHROPIC_CUSTOM_HEADERS
            ANSIBLE_GALAXY_TOKEN
            GRAFANA_HOMELAB_TOKEN
            LEMONADE_API_KEY
            LEMONADE_ADMIN_API_KEY
            AMD_EMAIL
            ATS_SECRET
        )
        for var in "${required[@]}"; do
            [[ -z "${!var:-}" ]] && missing+=("$var")
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "[dotfiles] ERROR: secrets file is missing required variables:" >&2
            for var in "${missing[@]}"; do
                echo "  - $var" >&2
            done
            echo "[dotfiles] Re-run after fixing ~/.secrets.env (check git-crypt unlock status)" >&2
            exit 1
        fi

        install -d "$HOME/.config/gh"
        envsubst < "$tmpl_dir/gh-hosts.yml" > "$HOME/.config/gh/hosts.yml"
        chmod 600 "$HOME/.config/gh/hosts.yml"
        log "Expanded gh/hosts.yml"

        # Write token registry (expiry tracking + optional extra PATs).
        # Uses a here-doc rather than envsubst so ${VAR:+...} conditionals are
        # preserved and empty optional vars produce no export line.
        {
            echo "# GitHub token registry — generated by install.sh — do not edit directly."
            echo "# Check expiry with gh-token-check. See bash/.bashrc."
            echo ""
            echo "# Classic PAT exported as GITHUB_TOKEN so gh(1) picks it up automatically."
            echo "export GITHUB_TOKEN='${GH_TOKEN_SBATES130272}'"
            echo "export GH_TOKEN_SBATES130272='${GH_TOKEN_SBATES130272}'"
            [[ -n "${GH_TOKEN_SBATES130272_EXPIRES:-}" ]] && \
                echo "export GH_TOKEN_SBATES130272_EXPIRES='${GH_TOKEN_SBATES130272_EXPIRES}'"
            echo ""
            echo "export GH_TOKEN_STEBATES_AMDENG='${GH_TOKEN_STEBATES_AMDENG}'"
            [[ -n "${GH_TOKEN_STEBATES_AMDENG_EXPIRES:-}" ]] && \
                echo "export GH_TOKEN_STEBATES_AMDENG_EXPIRES='${GH_TOKEN_STEBATES_AMDENG_EXPIRES}'"
            [[ -n "${GH_TOKEN_SBATES130272_ROCM:-}" ]] && {
                echo ""
                echo "export GH_TOKEN_SBATES130272_ROCM='${GH_TOKEN_SBATES130272_ROCM}'"
                [[ -n "${GH_TOKEN_SBATES130272_ROCM_EXPIRES:-}" ]] && \
                    echo "export GH_TOKEN_SBATES130272_ROCM_EXPIRES='${GH_TOKEN_SBATES130272_ROCM_EXPIRES}'"
            }
        } > "$HOME/.config/gh/tokens.env"
        chmod 600 "$HOME/.config/gh/tokens.env"
        log "Expanded gh/tokens.env"

        if is_buildx_node; then
            DOCKER_AUTH=$(printf '%s:%s' "$DOCKER_USERNAME" "$DOCKER_PAT" | base64 -w 0)
            export DOCKER_AUTH

            install -d "$HOME/.docker"
            envsubst < "$tmpl_dir/docker-config.json" > "$HOME/.docker/config.json"
            chmod 600 "$HOME/.docker/config.json"
            log "Expanded docker/config.json"

            install -d "$HOME/.docker/certs"
            local sys_bundle="/etc/ssl/certs/ca-certificates.crt"
            if [[ -f "$sys_bundle" ]]; then
                cp "$sys_bundle" "$HOME/.docker/certs/ca-certificates.crt"
                chmod 644 "$HOME/.docker/certs/ca-certificates.crt"
                log "Copied CA bundle to ~/.docker/certs/ca-certificates.crt"
            else
                echo "[dotfiles] WARNING: $sys_bundle not found; skipping Docker CA bundle copy." >&2
            fi

            envsubst < "$tmpl_dir/buildkitd.toml" > "$HOME/.docker/buildkitd.toml"
            chmod 600 "$HOME/.docker/buildkitd.toml"
            log "Generated ~/.docker/buildkitd.toml"
        else
            log "Skipping Docker buildkit config (not a buildx node)"
        fi

        install -d "$HOME/.aws"
        envsubst < "$tmpl_dir/aws-credentials" > "$HOME/.aws/credentials"
        chmod 600 "$HOME/.aws/credentials"
        log "Expanded aws/credentials"

        local pmem_name="batesste-20160101.pmem"
        printf '%s' "$AWS_BATESSTE_PMEM_KEY_B64" | base64 -d > "$HOME/.aws/$pmem_name"
        chmod 600 "$HOME/.aws/$pmem_name"
        log "Expanded aws/$pmem_name"

        install -d "$HOME/.cache/huggingface"
        printf '%s' "$HF_TOKEN" > "$HOME/.cache/huggingface/token"
        chmod 600 "$HOME/.cache/huggingface/token"
        log "Expanded huggingface/token"

        install -d "$HOME/.config"
        printf 'export HF_HOME=%s\nexport HF_TOKEN=%s\n' "$HOME/.cache/huggingface" "$HF_TOKEN" > "$HOME/.config/huggingface-env.sh"
        chmod 600 "$HOME/.config/huggingface-env.sh"
        log "Expanded huggingface-env.sh"

        install -d "$HOME/.ansible"
        printf '%s' "$ANSIBLE_GALAXY_TOKEN" > "$HOME/.ansible/galaxy_token"
        chmod 600 "$HOME/.ansible/galaxy_token"
        log "Expanded ansible/galaxy_token"

        if [[ -n "${PYPI_GLOBAL_TOKEN_SBATES_VALUE:-}" ]]; then
            printf '[distutils]\nindex-servers = pypi\n\n[pypi]\nusername = __token__\npassword = %s\n' \
                "$PYPI_GLOBAL_TOKEN_SBATES_VALUE" > "$HOME/.pypirc"
            chmod 600 "$HOME/.pypirc"
            log "Expanded .pypirc"
        fi

        install -d "$HOME/.config"
        printf 'export OPENROUTER_API_KEY=%s\n' "$OPENROUTER_API_KEY" > "$HOME/.config/openrouter-env.sh"
        chmod 600 "$HOME/.config/openrouter-env.sh"
        log "Expanded openrouter-env.sh"

        printf 'export GRAFANA_HOMELAB_TOKEN=%s\n' "$GRAFANA_HOMELAB_TOKEN" > "$HOME/.config/grafana-env.sh"
        chmod 600 "$HOME/.config/grafana-env.sh"
        log "Expanded grafana-env.sh"

        printf 'export LEMONADE_API_KEY=%s\nexport LEMONADE_ADMIN_API_KEY=%s\n' "$LEMONADE_API_KEY" "$LEMONADE_ADMIN_API_KEY" > "$HOME/.config/lemonade-env.sh"
        chmod 600 "$HOME/.config/lemonade-env.sh"
        log "Expanded lemonade-env.sh"

        printf 'export AMD_EMAIL=%s\nexport ATS_SECRET=%s\n' "$AMD_EMAIL" "$ATS_SECRET" > "$HOME/.config/conductor-env.sh"
        chmod 600 "$HOME/.config/conductor-env.sh"
        log "Expanded conductor-env.sh"

        # proxy-env.sh used to set HTTP_PROXY/HTTPS_PROXY globally in the shell,
        # routing all traffic through the localhost:8888 SSH tunnel. That broke
        # non-Claude tools (curl, apt, pip, etc.). Proxy is now scoped to Claude
        # only via settings.local.json and VSCode claudeCode.environmentVariables.
        # Remove any leftover file from a prior install.
        rm -f "$HOME/.config/proxy-env.sh"

        # CoCo dashboard publisher (ROCm/nixl). Exported under whichever name
        # pair the secrets file uses; never both.
        local coco_pfx=""
        if [[ -n "${COCO_WEB_URL:-}" || -n "${COCO_WEB_TOKEN:-}" ]]; then
            coco_pfx="COCO_WEB"
        elif [[ -n "${NIXL_COCO_WEB_URL:-}" || -n "${NIXL_COCO_WEB_TOKEN:-}" ]]; then
            coco_pfx="NIXL_COCO_WEB"
        fi
        if [[ -z "$coco_pfx" ]]; then
            echo "[dotfiles] ERROR: secrets file has no COCO_WEB_URL/COCO_WEB_TOKEN (or NIXL_ variants)" >&2
            exit 1
        fi
        local coco_url_var="${coco_pfx}_URL" coco_tok_var="${coco_pfx}_TOKEN"
        local coco_url="${!coco_url_var:-}" coco_tok="${!coco_tok_var:-}"
        if [[ -z "$coco_url" || -z "$coco_tok" ]]; then
            echo "[dotfiles] ERROR: $coco_url_var and $coco_tok_var must both be set" >&2
            exit 1
        fi
        if [[ ! "$coco_url" =~ ^https?://[^@/?#]+/?$ ]]; then
            echo "[dotfiles] ERROR: $coco_url_var must be http(s)://host[:port] with no user@ part or path" >&2
            exit 1
        fi
        if [[ "$coco_tok" == *[[:space:]]* ]]; then
            echo "[dotfiles] ERROR: $coco_tok_var must be a single line with no whitespace" >&2
            exit 1
        fi
        # The server's certificate is self-signed, so clients verify it against
        # this copy. Its fingerprint and provenance are in the PEM's header.
        install -m 644 "$DOTFILES_DIR/certs/coco-server.pem" "$HOME/.config/coco-server.pem"
        log "Installed coco-server.pem"
        # $HOME is written literally and expands when the file is sourced.
        # shellcheck disable=SC2016
        printf 'export %s=%q\nexport %s=%q\nexport %s="$HOME/.config/coco-server.pem"\n' \
            "$coco_url_var" "$coco_url" "$coco_tok_var" "$coco_tok" "${coco_pfx}_CA_FILE" \
            > "$HOME/.config/coco-env.sh"
        chmod 600 "$HOME/.config/coco-env.sh"
        log "Expanded coco-env.sh"

        generate_claude_settings
        generate_vscode_settings

        # Pre-approve the custom API key so the VS Code extension doesn't show
        # the onboarding wizard on first launch.
        local claude_json="$HOME/.claude.json"
        [[ -f "$claude_json" ]] || echo '{}' > "$claude_json"
        # The key is read from the environment, never passed as an argument,
        # so it does not show up in the process table.
        python3 - "$claude_json" <<'PYEOF'
import json, os, sys
path, key = sys.argv[1], os.environ["ANTHROPIC_API_KEY"]
with open(path) as f:
    d = json.load(f)
r = d.setdefault("customApiKeyResponses", {"approved": [], "rejected": []})
if key not in r["approved"]:
    r["approved"].append(key)
with open(path, "w") as f:
    json.dump(d, f, indent=2)
PYEOF
        log "Pre-approved API key in $claude_json"
    )
    install_amd_skills
    setup_llm_relay
}

# Create a socat relay on 127.0.0.1:443 that tunnels llm-api.amd.com traffic
# through an HTTP CONNECT proxy (tinyproxy), then add an /etc/hosts alias so
# the CLI and VS Code extension can reach the AMD gateway without HTTPS_PROXY.
#
# Only runs when:
#   - --claude-proxy was given (sets _CLAUDE_PROXY_URL)
#   - llm-api.amd.com does NOT resolve to a routable address directly
#     (i.e. this is not the WSL2 host that has ZScaler visibility)
setup_llm_relay() {
    [[ -z "$_CLAUDE_PROXY_URL" ]] && return 0
    command -v socat &>/dev/null || { log "socat not found — skipping LLM relay setup (install socat to enable)"; return 0; }

    # Check if llm-api.amd.com is directly reachable (skip /etc/hosts by using
    # the DNS name with a fresh lookup that ignores any existing /etc/hosts entry).
    local resolved
    resolved=$(getent hosts llm-api.amd.com 2>/dev/null | awk '{print $1}' | head -1) || true

    # If it resolves to 127.0.0.1 it's already using our own /etc/hosts alias —
    # treat that as "not natively reachable" so we still install/refresh the relay.
    if [[ -n "$resolved" && "$resolved" != "127.0.0.1" ]]; then
        log "llm-api.amd.com resolves to $resolved directly — skipping relay setup"
        return 0
    fi

    # Parse proxy host and port from _CLAUDE_PROXY_URL (http://host:port[/...]).
    local proxy_host proxy_port
    proxy_host=$(printf '%s' "$_CLAUDE_PROXY_URL" | sed -E 's|https?://([^:/]+).*|\1|')
    proxy_port=$(printf '%s' "$_CLAUDE_PROXY_URL" | sed -E 's|https?://[^:]+:([0-9]+).*|\1|')
    if [[ -z "$proxy_host" || -z "$proxy_port" || "$proxy_port" == "$_CLAUDE_PROXY_URL" ]]; then
        echo "[dotfiles] WARNING: cannot parse proxy host/port from $_CLAUDE_PROXY_URL — skipping relay" >&2
        return 0
    fi

    # /etc/hosts alias
    local hosts_entry="127.0.0.1 llm-api.amd.com"
    if ! grep -qF "$hosts_entry" /etc/hosts 2>/dev/null; then
        log "Adding '$hosts_entry' to /etc/hosts"
        printf '\n%s\n' "$hosts_entry" | sudo tee -a /etc/hosts > /dev/null
    else
        log "/etc/hosts already has entry for llm-api.amd.com"
    fi

    # systemd service
    local svc_file="/etc/systemd/system/llm-api-relay.service"
    local svc_content
    svc_content="[Unit]
Description=AMD LLM API relay via HTTP proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/socat TCP4-LISTEN:443,reuseaddr,fork,bind=127.0.0.1 PROXY:${proxy_host}:llm-api.amd.com:443,proxyport=${proxy_port}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target"

    local existing_content
    existing_content=$(cat "$svc_file" 2>/dev/null || true)
    if [[ "$existing_content" != "$svc_content" ]]; then
        log "Writing $svc_file"
        printf '%s\n' "$svc_content" | sudo tee "$svc_file" > /dev/null
        sudo systemctl daemon-reload
    else
        log "$svc_file is up to date"
    fi

    sudo systemctl enable --now llm-api-relay.service
    log "llm-api-relay.service enabled and running"
}

install_zscaler_cert() {
    [[ $_DO_ZSCALER -eq 0 ]] && return 0
    local cert_src="$DOTFILES_DIR/certs/amd-corp-cert-zscalar.crt"
    local cert_dst="/usr/local/share/ca-certificates/amd-corp-cert-zscalar.crt"
    local env_file="$HOME/.config/amd-corp-env.sh"
    if [[ ! -f "$cert_src" ]]; then
        echo "[dotfiles] ERROR: $cert_src not found" >&2
        exit 1
    fi
    log "Installing ZScaler CA cert to $cert_dst"
    sudo install -o root -g root -m 0644 "$cert_src" "$cert_dst"
    sudo update-ca-certificates
    log "Writing AMD corp env vars to $env_file"
    install -d "$(dirname "$env_file")"
    printf 'export VM_CA_CERT_FILE=%s\n' "$cert_dst" > "$env_file"
    # AMD_CERT: base64-encoded cert consumed by tapsetup/BuildKit Dockerfiles
    # as a --build-arg so apk can fetch packages through the ZScaler proxy.
    printf 'export AMD_CERT=%s\n' "$(base64 -w 0 < "$cert_dst")" >> "$env_file"
    # Copy the now-enriched system bundle to ~/.docker/certs/ so the Docker
    # daemon trusts ZScaler when pulling/pushing from registries.
    install -d "$HOME/.docker/certs"
    cp /etc/ssl/certs/ca-certificates.crt "$HOME/.docker/certs/ca-certificates.crt"
    chmod 644 "$HOME/.docker/certs/ca-certificates.crt"
    log "Copied CA bundle to ~/.docker/certs/ca-certificates.crt"
}

build_alpine_image() {
    if ! is_buildx_node; then return 0; fi
    if ! command -v docker &>/dev/null; then return 0; fi
    if [[ ! -f "$_ZSCALER_CA_CERT" ]]; then
        echo "[dotfiles] WARNING: $_ZSCALER_CA_CERT not found; skipping custom Alpine image." >&2
        return 0
    fi
    if docker image inspect "$_ALPINE_IMAGE" &>/dev/null; then
        log "Alpine image $_ALPINE_IMAGE already exists"
        return 0
    fi
    local tmpdir; tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf $tmpdir" RETURN
    cp "$_ZSCALER_CA_CERT" "$tmpdir/zscalar.crt"
    cat > "$tmpdir/Dockerfile" << 'EOF'
FROM alpine:3.20
COPY zscalar.crt /usr/local/share/ca-certificates/
RUN cat /usr/local/share/ca-certificates/zscalar.crt \
        >> /etc/ssl/certs/ca-certificates.crt
EOF
    if ! docker build --builder default -t "$_ALPINE_IMAGE" "$tmpdir" &>/dev/null; then
        echo "[dotfiles] WARNING: failed to build custom Alpine image $_ALPINE_IMAGE." >&2
        return 0
    fi
    log "Built custom Alpine image $_ALPINE_IMAGE"
}

build_buildkit_image() {
    if ! is_buildx_node; then return 0; fi
    if ! command -v docker &>/dev/null; then return 0; fi
    if [[ ! -f "$_ZSCALER_CA_CERT" ]]; then
        echo "[dotfiles] WARNING: $_ZSCALER_CA_CERT not found; skipping custom BuildKit image." >&2
        return 0
    fi
    if docker image inspect "$_BUILDKIT_IMAGE" &>/dev/null; then
        log "BuildKit image $_BUILDKIT_IMAGE already exists"
        return 0
    fi
    local tmpdir; tmpdir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf $tmpdir" RETURN
    cp "$_ZSCALER_CA_CERT" "$tmpdir/zscalar.crt"
    cat > "$tmpdir/Dockerfile" << 'EOF'
FROM moby/buildkit:buildx-stable-1
COPY zscalar.crt /usr/local/share/ca-certificates/
RUN cat /usr/local/share/ca-certificates/zscalar.crt \
        >> /etc/ssl/certs/ca-certificates.crt
EOF
    # Use the daemon's embedded builder (not the custom one) to avoid a
    # chicken-and-egg dependency on the very image we're building.
    if ! docker build --builder default -t "$_BUILDKIT_IMAGE" "$tmpdir" &>/dev/null; then
        echo "[dotfiles] WARNING: failed to build custom BuildKit image $_BUILDKIT_IMAGE." >&2
        return 0
    fi
    log "Built custom BuildKit image $_BUILDKIT_IMAGE"
}

bootstrap_buildx_builder() {
    if ! is_buildx_node; then
        log "Skipping buildx bootstrap (not a buildx node)"
        return 0
    fi

    local config="$HOME/.docker/buildkitd.toml"

    if ! command -v docker &>/dev/null; then
        echo "[dotfiles] WARNING: docker not found; skipping buildx bootstrap." >&2
        return 0
    fi
    if ! docker buildx version &>/dev/null; then
        echo "[dotfiles] WARNING: docker buildx not available; skipping buildx bootstrap." >&2
        return 0
    fi
    if [[ ! -f "$config" ]]; then
        echo "[dotfiles] WARNING: $config not found; skipping buildx bootstrap." >&2
        return 0
    fi

    # Recreate if the builder exists but lacks network=host (needed on ZScaler hosts
    # so the BuildKit daemon container can reach Docker Hub through the host network).
    local instance="$HOME/.docker/buildx/instances/$_BUILDX_BUILDER_NAME"
    if docker buildx inspect "$_BUILDX_BUILDER_NAME" &>/dev/null; then
        local needs_recreate=0
        python3 - "$instance" "$_BUILDKIT_IMAGE" << 'PYEOF' 2>/dev/null
import json, sys
d = json.load(open(sys.argv[1]))
opts = (d.get('Nodes') or [{}])[0].get('DriverOpts') or {}
if opts.get('network') != 'host': sys.exit(1)
if opts.get('image', '') != sys.argv[2]: sys.exit(1)
# Also catch the wrong section-name bug (workeroci vs worker.oci)
import base64
raw = (d.get('Nodes') or [{}])[0].get('Files', {}).get('buildkitd.toml', '')
cfg = base64.b64decode(raw).decode() if raw else ''
if '[[worker.oci.mounts]]' not in cfg: sys.exit(1)
PYEOF
        needs_recreate=$?
        if [[ "$needs_recreate" -ne 0 ]]; then
            log "Recreating buildx builder $_BUILDX_BUILDER_NAME (config mismatch)"
            docker buildx rm "$_BUILDX_BUILDER_NAME" &>/dev/null || true
        fi
    fi

    if ! docker buildx inspect "$_BUILDX_BUILDER_NAME" &>/dev/null; then
        if ! docker buildx create \
                --name "$_BUILDX_BUILDER_NAME" \
                --driver-opt network=host \
                --driver-opt "image=$_BUILDKIT_IMAGE" \
                --config "$config" \
                --buildkitd-flags '--allow-insecure-entitlement=network.host' \
                --use &>/dev/null; then
            echo "[dotfiles] WARNING: failed to create buildx builder $_BUILDX_BUILDER_NAME with $config." >&2
            return 0
        fi
        log "Created Docker buildx builder $_BUILDX_BUILDER_NAME"
    else
        if ! docker buildx use "$_BUILDX_BUILDER_NAME" &>/dev/null; then
            echo "[dotfiles] WARNING: failed to select buildx builder $_BUILDX_BUILDER_NAME." >&2
            return 0
        fi
        log "Using Docker buildx builder $_BUILDX_BUILDER_NAME"
    fi

    if ! docker buildx inspect --bootstrap &>/dev/null; then
        echo "[dotfiles] WARNING: failed to bootstrap buildx builder $_BUILDX_BUILDER_NAME." >&2
        return 0
    fi
    log "Bootstrapped Docker buildx builder $_BUILDX_BUILDER_NAME"
}

install_git_hooks() {
    local hooks_src="$DOTFILES_DIR/scripts/hooks"
    local hooks_dst="$DOTFILES_DIR/.git/hooks"
    [[ -d "$hooks_src" ]] || return 0
    for hook in "$hooks_src"/*; do
        local name
        name="$(basename "$hook")"
        if [[ -e "$hooks_dst/$name" ]]; then
            if [[ "${_DO_FORCE:-0}" -eq 1 ]]; then
                log "WARNING: overwriting existing git hook: $name (--force)"
                cp "$hook" "$hooks_dst/$name"
                chmod +x "$hooks_dst/$name"
            fi
        else
            cp "$hook" "$hooks_dst/$name"
            chmod +x "$hooks_dst/$name"
            log "Installed git hook: $name"
        fi
    done
}

init_submodules() {
    [[ -f "$DOTFILES_DIR/.gitmodules" ]] || return 0
    log "Initialising git submodules"
    git -C "$DOTFILES_DIR" submodule update --init --recursive
}

# Generate the portable (non-secret) portion of ~/.claude/settings.local.json
# from the template. Called every time the claude stow package is restowed so
# permissions and hooks are available without needing secrets to be present.
# Preserves any existing .env block written by generate_claude_settings().
generate_claude_settings_base() {
    local tmpl="$DOTFILES_DIR/templates/claude-settings-local.json"
    install -d "$HOME/.claude"

    local tmpl_json
    tmpl_json="$(cat "$tmpl")"

    # settings.local.json — template wins; existing .env block preserved (secrets live here).
    local out="$HOME/.claude/settings.local.json"
    local out_tmp
    out_tmp="$(dirname "$out")/.settings.local.json.tmp"
    local existing
    existing=$( [[ -f "$out" ]] && cat "$out" || echo '{}' )
    ( umask 077
      jq -n --argjson e "$existing" --argjson t "$tmpl_json" '$e * $t' > "$out_tmp"
      mv "$out_tmp" "$out" )
    chmod 600 "$out"
    log "Generated base $out"

    # settings.json — also apply portable config so permissions survive if
    # settings.local.json is ever bypassed. Credentials are never written here.
    local sj="$HOME/.claude/settings.json"
    local sj_tmp
    sj_tmp="$(dirname "$sj")/.settings.json.tmp"
    local sj_existing
    sj_existing=$( [[ -f "$sj" ]] && cat "$sj" || echo '{}' )
    jq -n --argjson e "$sj_existing" --argjson t "$tmpl_json" '$e * $t' > "$sj_tmp"
    mv "$sj_tmp" "$sj"
    log "Merged portable config into $sj"
}

# Generate ~/.claude/settings.local.json by merging three layers:
#   existing file (preserves keys from other tools) <- template (portable config wins)
# then inject the .env block: existing env + template env + secrets (secrets win).
# Called inside the expand_templates() subshell so secrets are already exported.
generate_claude_settings() {
    local tmpl="$DOTFILES_DIR/templates/claude-settings-local.json"
    local out="$HOME/.claude/settings.local.json"
    local out_tmp
    out_tmp="$(dirname "$out")/.settings.local.json.tmp"

    install -d "$HOME/.claude"

    local existing
    existing=$( [[ -f "$out" ]] && cat "$out" || echo '{}' )

    local env_add
    # jq reads the secrets from its environment ($ENV) so they stay out of argv.
    env_add=$(jq -n \
        --arg ca   "/etc/ssl/certs/ca-certificates.crt" \
        '{NODE_EXTRA_CA_CERTS:$ca,
          ANTHROPIC_CUSTOM_HEADERS:$ENV.ANTHROPIC_CUSTOM_HEADERS,
          ANTHROPIC_API_KEY:$ENV.ANTHROPIC_API_KEY}')

    ( umask 077
      # Merge template over existing, apply env_add, then set or clear proxy.
      # Also strip any stale *_PROXY env vars left by a previous install.
      jq -n \
          --argjson e "$existing" \
          --argjson t "$(cat "$tmpl")" \
          --argjson a "$env_add" \
          --arg pu  "$_CLAUDE_PROXY_URL" \
          '($e * $t) |
           .env = (($e.env // {}) * ($t.env // {}) * $a
                   | del(.HTTP_PROXY, .HTTPS_PROXY, .NO_PROXY)) |
           if $pu != "" then .proxy = $pu else del(.proxy) end' \
          > "$out_tmp"
      mv "$out_tmp" "$out" )
    chmod 600 "$out"
    log "Generated $out"
}

# Write ~/.vscode-server/data/Machine/settings.json so the VS Code extension
# picks up the AMD API gateway credentials and model names.
# Called inside the expand_templates() subshell so secrets are already exported.
generate_vscode_settings() {
    local vscode_settings="$HOME/.vscode-server/data/Machine/settings.json"
    install -d "$(dirname "$vscode_settings")"
    [[ -f "$vscode_settings" ]] || echo '{}' > "$vscode_settings"
    # Holds the API key and gateway headers.
    chmod 600 "$vscode_settings"

    # Take the model names from env.sh, not from whatever the calling shell
    # exported at login, which may predate the checked-out env.sh.
    unset ANTHROPIC_MODEL ANTHROPIC_DEFAULT_MODEL ANTHROPIC_DEFAULT_FABLE_MODEL \
        ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL
    # shellcheck source=claude/.config/claude/env.sh
    . "$DOTFILES_DIR/claude/.config/claude/env.sh"

    python3 - "$vscode_settings" "$_CLAUDE_PROXY_URL" <<'PYEOF'
import sys, json, os
path, proxy_url = sys.argv[1], sys.argv[2]
custom_headers, api_key = os.environ["ANTHROPIC_CUSTOM_HEADERS"], os.environ["ANTHROPIC_API_KEY"]
with open(path) as f:
    s = json.load(f)
# Strip any HTTP_PROXY/HTTPS_PROXY/NO_PROXY vars left by a previous install.
stale = {"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"}
# Model variables mirror env.sh exactly: one it no longer sets is removed.
model_vars = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL", "ANTHROPIC_DEFAULT_FABLE_MODEL",
              "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
              "ANTHROPIC_DEFAULT_HAIKU_MODEL"]
stale.update(model_vars)
env = [e for e in s.get("claudeCode.environmentVariables", [])
       if e.get("name") not in stale]
for entry in [
    {"name": "ANTHROPIC_CUSTOM_HEADERS",       "value": custom_headers},
    {"name": "ANTHROPIC_API_KEY",              "value": api_key},
    {"name": "NODE_EXTRA_CA_CERTS",            "value": "/etc/ssl/certs/ca-certificates.crt"},
    {"name": "ANTHROPIC_BASE_URL",             "value": os.environ["ANTHROPIC_BASE_URL"]},
] + [{"name": v, "value": os.environ[v]} for v in model_vars if os.environ.get(v)]:
    env = [e for e in env if e["name"] != entry["name"]]
    env.append(entry)
s["claudeCode.environmentVariables"] = env
# claudeCode.proxyUrl routes only Claude API traffic through the proxy;
# HTTP_PROXY/HTTPS_PROXY are intentionally not set.
if proxy_url:
    s["claudeCode.proxyUrl"] = proxy_url
else:
    s.pop("claudeCode.proxyUrl", None)
# Null out proxy vars in the VS Code terminal environment so they can't
# leak in from the SSH session even if .bashrc hasn't run yet.
term_env = s.get("terminal.integrated.env.linux", {})
for k in ("HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"):
    term_env.setdefault(k, None)
s["terminal.integrated.env.linux"] = term_env
s["claudeCode.allowDangerouslySkipPermissions"] = True
s["claudeCode.initialPermissionMode"] = "bypassPermissions"
s["telemetry.telemetryLevel"] = "off"
s["extensions.autoUpdate"] = False
s["extensions.autoCheckUpdates"] = False
s["git.autofetch"] = False
s["search.followSymlinks"] = False
with open(path, "w") as f:
    json.dump(s, f, indent=4)
    f.write("\n")
PYEOF
    log "Generated $vscode_settings"
}

install_amd_skills() {
    local skills_src="$DOTFILES_DIR/vendor/amd-skills/skills"
    [[ -d "$skills_src" ]] || {
        echo "WARNING: $skills_src not found — run: git submodule update --init" >&2
        return 0
    }
    local pkg_skills="claude/.claude/skills"
    install -d "$HOME/.claude/skills"
    for _skill_dir in "$skills_src"/*/; do
        [[ -d "$_skill_dir" ]] || continue
        _skill_name="$(basename "$_skill_dir")"
        if [[ -e "$DOTFILES_DIR/$pkg_skills/$_skill_name" ]]; then
            # A skill the claude package tracks is stowed, and wins. Outside a
            # git work tree there is no telling, so leave it alone too.
            if ! git -C "$DOTFILES_DIR" rev-parse --is-inside-work-tree &>/dev/null \
                || git -C "$DOTFILES_DIR" ls-files --error-unmatch -- "$pkg_skills/$_skill_name" &>/dev/null; then
                log "Skipping AMD skill $_skill_name (the claude package ships its own)"
                continue
            fi
            # Untracked: a copy this function wrote into the repo while
            # ~/.claude/skills was a folded symlink. Left in place, stow would
            # link it over the real files below and fail the next install.
            rm -rf "${DOTFILES_DIR:?}/$pkg_skills/$_skill_name"
            log "Removed stale copy $pkg_skills/$_skill_name"
        fi
        # Mirror, not merge: cp never deletes, so files dropped upstream would
        # linger. This also clears stow links left dangling by the removal
        # above, which cp refuses to write through.
        rm -rf "${HOME:?}/.claude/skills/$_skill_name"
        cp -r "${_skill_dir%/}" "$HOME/.claude/skills/$_skill_name"
        log "Installed AMD skill: $_skill_name"
    done
}

check_gpg_key() {
    # Derive the required fingerprint from the git-crypt key file name.
    local key_dir="$DOTFILES_DIR/.git-crypt/keys/default/0"
    local fingerprint
    fingerprint="$(ls "$key_dir" 2>/dev/null | sed 's/\.gpg$//')"
    if [[ -z "$fingerprint" ]]; then
        return  # can't determine key, skip check
    fi
    if ! gpg --list-secret-keys "$fingerprint" &>/dev/null 2>&1; then
        echo ""
        echo "[dotfiles] WARNING: GPG private key $fingerprint is not available."
        echo "           git-crypt unlock and GPG commit signing will not work until"
        echo "           this key is imported. Transfer it from another machine with:"
        echo "             gpg --export-secret-keys $fingerprint | gpg --import"
    fi

    # Also verify the configured signing key (which may be a subkey distinct
    # from the git-crypt primary). Strip the trailing '!' that forces exact
    # subkey selection before passing to gpg.
    local gitconfig="$DOTFILES_DIR/git/.gitconfig"
    local signing_key
    signing_key="$(grep -m1 '^\s*signingkey\s*=' "$gitconfig" 2>/dev/null \
        | sed 's/.*=\s*//; s/!$//')"
    if [[ -z "$signing_key" ]]; then
        return
    fi
    if ! gpg --list-secret-keys "$signing_key" &>/dev/null 2>&1; then
        echo ""
        echo "[dotfiles] WARNING: GPG signing key $signing_key is not available."
        echo "           Git commits will fail until this key is imported."
        echo "           If this is a subkey, export it from the machine that has it:"
        echo "             gpg --export-secret-subkeys $signing_key | gpg --import"
        echo "           Or revert to the primary key by setting signingkey in git/.gitconfig."
    fi
}

post_install_reminders() {
    local warned=0

    check_gpg_key

    # git-crypt: secrets are encrypted in this repo — unlock before stowing.
    if git -C "$DOTFILES_DIR" crypt status 2>/dev/null | grep -q "not encrypted"; then
        : # unlocked, nothing to warn about
    elif git -C "$DOTFILES_DIR" crypt status 2>/dev/null | grep -qv "not encrypted"; then
        echo ""
        echo "[dotfiles] ACTION REQUIRED: git-crypt secrets are still locked."
        echo "           Run: git-crypt unlock"
        echo "           (requires your GPG private key, then re-run install.sh)"
        warned=1
    fi

    if [[ "$warned" -eq 1 ]]; then echo ""; fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi
