#!/usr/bin/env bash
#
# vize-fmt-bridge installer (macOS / Linux)
#
#   * downloads the release asset for this machine's architecture
#   * installs the binary into ~/.local/bin (override with --prefix)
#   * locates the local `vize` binary (PATH / common install locations)
#   * locates Zed's settings.json and wires it up:
#       lsp.vue-language-server             -> `vize lsp`, replacing @vue/language-server
#       languages.Vue.js                    -> formatter = language_server
#       languages.TypeScript/TSX/JavaScript -> formatter = vize-fmt-bridge
#     Keys you already have are never replaced, only their paths are refreshed.
#     The file is backed up before writing and validated afterwards.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.sh | bash
#   ./install.sh --version v0.1.0 --dry-run
#   ./install.sh --from-file ./target/release/vize-fmt-bridge --no-config
#
set -eu

REPO="sekzerd/vize-fmt-bridge"
BIN="vize-fmt-bridge"

VERSION="latest"
PREFIX=""
VIZE_PATH=""
SETTINGS=""
FROM_FILE=""
TARGET=""
NO_CONFIG=0
DRY_RUN=0
REPLACE_ESLINT=0
FORCE=0
CHECK=0
RELEASE_JSON=""

info()  { printf '\033[36m[vize-bridge]\033[0m %s\n' "$*"; }
ok()    { printf '\033[32m[vize-bridge]\033[0m %s\n' "$*"; }
warn()  { printf '\033[33m[vize-bridge]\033[0m %s\n' "$*"; }
fail()  { printf '\033[31m[vize-bridge] error:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
vize-fmt-bridge installer (macOS / Linux)

Downloads the release asset for this platform, installs the binary, and wires it into Zed's
settings.json: vize replaces vue-language-server, and .ts/.tsx/.js formatting is routed through
this bridge to `vize fmt`.

Options:
  --version <tag>    release tag to install (default: latest)
  --prefix <dir>     install directory (default: ~/.local/bin)
  --vize <path>      vize executable to reference (default: auto-detect)
  --settings <path>  Zed settings.json to patch (default: per-platform location)
  --from-file <path> install a local build instead of downloading
  --target <triple>  force a target triple (e.g. aarch64-unknown-linux-musl)
  --no-config        install the binary only, leave Zed alone
  --dry-run          print the changes without writing anything
  --replace-eslint   also drop ESLint from the Vue.js language servers
  --update           upgrade if a newer release exists (default behaviour, kept for scripts)
  --force            reinstall even when the installed version already matches
  --check            print installed vs latest and exit (no download, no config changes)
  -h, --help         show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:?--version requires a value}"; shift 2 ;;
        --prefix) PREFIX="${2:?--prefix requires a value}"; shift 2 ;;
        --vize) VIZE_PATH="${2:?--vize requires a value}"; shift 2 ;;
        --settings) SETTINGS="${2:?--settings requires a value}"; shift 2 ;;
        --from-file) FROM_FILE="${2:?--from-file requires a value}"; shift 2 ;;
        --target) TARGET="${2:?--target requires a value}"; shift 2 ;;
        --no-config) NO_CONFIG=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --replace-eslint) REPLACE_ESLINT=1; shift ;;
        --update) shift ;;                # same as a normal run: only downloads when the tag differs
        --force) FORCE=1; shift ;;
        --check) CHECK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown argument: $1 (see --help)" ;;
    esac
done

need() { command -v "$1" >/dev/null 2>&1 || fail "missing dependency: $1"; }
need uname
need curl
need tar
need awk

# Native tools (awk, curl, tar, python3) cannot open MSYS /tmp paths; on macOS/Linux cygpath
# does not exist and the value is passed through unchanged.
to_host_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$1" 2>/dev/null || printf '%s' "$1"
    else
        printf '%s' "$1"
    fi
}


# ---------------- 1. platform ----------------
if [ -z "$TARGET" ]; then
    os=$(uname -s)
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) arch="x86_64" ;;
        arm64|aarch64) arch="aarch64" ;;
        *) fail "unsupported architecture: $arch" ;;
    esac
    case "$os" in
        Darwin) TARGET="${arch}-apple-darwin" ;;
        Linux)  TARGET="${arch}-unknown-linux-gnu" ;;
        MINGW*|MSYS*|CYGWIN*) fail "this is Windows; use install.ps1 instead" ;;
        *) fail "unsupported OS: $os" ;;
    esac
fi

if [ -z "$PREFIX" ]; then
    PREFIX="${XDG_BIN_HOME:-$HOME/.local/bin}"
fi
BIN_PATH="$PREFIX/$BIN"

info "target: $TARGET"
info "install dir: $PREFIX"

# ---------------- 2. resolve versions, then fetch the binary ----------------
VERSION_FILE="$PREFIX/VERSION"

api_url() {
    if [ "$VERSION" = "latest" ]; then
        echo "https://api.github.com/repos/$REPO/releases/latest"
    else
        echo "https://api.github.com/repos/$REPO/releases/tags/$VERSION"
    fi
}

# v0.1.0 and 0.1.0 compare equal
norm_ver() { printf '%s' "${1#v}"; }

# Parse the tag out of the release JSON (stdin); `latest` asks the API for it.
tag_from_json() {
    grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | head -n1 | sed 's/.*"\([^"]*\)"$/\1/'
}

installed_tag() {
    if [ -f "$VERSION_FILE" ]; then
        head -n1 "$VERSION_FILE"
    elif [ -x "$BIN_PATH" ]; then
        # </dev/null + timeout: an older build without --version falls back to reading stdin and
        # would hang forever in an interactive shell
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 "$BIN_PATH" --version </dev/null 2>/dev/null | awk '{print "v" $2}'
        else
            "$BIN_PATH" --version </dev/null 2>/dev/null | awk '{print "v" $2}'
        fi
    fi
}

# look up one asset URL in the cached release JSON
asset_url() {
    printf '%s' "$RELEASE_JSON" \
        | grep -o "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"[^\"]*/$1\"" \
        | head -n1 | sed 's/.*"\(https[^"]*\)"$/\1/'
}

install_binary() {
    if [ -n "$FROM_FILE" ]; then
        [ -f "$FROM_FILE" ] || fail "not found: $FROM_FILE"
        info "using local file: $FROM_FILE"
        cp "$FROM_FILE" "$BIN_PATH"
    else
        json=$RELEASE_JSON
        # Assets carry the version since v0.2.1; older releases used "<bin>-<target>.<ext>".
        ASSET="${BIN}-${TAG}-${TARGET}.tar.gz"
        url=$(asset_url "$ASSET")
        if [ -z "$url" ]; then
            ASSET="${BIN}-${TARGET}.tar.gz"
            url=$(asset_url "$ASSET")
        fi
        [ -n "$url" ] || fail "release $TAG has neither ${BIN}-${TAG}-${TARGET}.tar.gz nor ${BIN}-${TARGET}.tar.gz (pass --target for another platform, or publish a build first)"

        tmpd=$(mktemp -d)
        # curl/tar are native binaries on MSYS and cannot open /tmp/... paths
        tmpd_host=$(to_host_path "$tmpd")
        trap 'rm -rf "$tmpd"' EXIT
        info "downloading $ASSET ($TAG)"
        curl -fsSL --connect-timeout 15 --max-time 600 -o "$tmpd_host/$ASSET" "$url" || fail "download failed: $url"

        sha_url=$(printf '%s' "$json" \
            | grep -o "\"browser_download_url\"[[:space:]]*:[[:space:]]*\"[^\"]*/${ASSET}.sha256\"" \
            | head -n1 | sed 's/.*"\(https[^"]*\)"$/\1/')
        if [ -n "$sha_url" ]; then
            curl -fsSL --connect-timeout 15 --max-time 60 -o "$tmpd_host/$ASSET.sha256" "$sha_url" || true
            if [ -s "$tmpd/$ASSET.sha256" ]; then
                expect=$(awk '{print $1}' "$tmpd/$ASSET.sha256" | head -n1)
                if command -v sha256sum >/dev/null 2>&1; then
                    actual=$(sha256sum "$tmpd/$ASSET" | awk '{print $1}')
                else
                    actual=$(shasum -a 256 "$tmpd/$ASSET" | awk '{print $1}')
                fi
                [ "$expect" = "$actual" ] || fail "sha256 mismatch (expected $expect, got $actual)"
                ok "sha256 verified"
            fi
        fi

        # GNU tar treats "C:/..." as host:path, so keep MSYS paths here (curl above needs the
        # native form). Both are identity mappings on macOS/Linux.
        tar -xzf "$tmpd/$ASSET" -C "$tmpd" || fail "failed to extract $ASSET"
        found=$(find "$tmpd" -type f -name "$BIN" | head -n1)
        [ -n "$found" ] || fail "archive does not contain $BIN"
        cp "$found" "$BIN_PATH"
    fi
    chmod +x "$BIN_PATH"
}

TAG=""
if [ -z "$FROM_FILE" ]; then
    # Fetch once into a global: `TAG=$(remote_tag)` would run in a subshell and lose RELEASE_JSON.
    RELEASE_JSON=$(curl -fsSL --connect-timeout 15 --max-time 60 \
        -H 'User-Agent: vize-fmt-bridge-installer' "$(api_url)") \
        || fail "could not fetch release info ($VERSION): network or proxy problem. If you need a proxy, export https_proxy=http://127.0.0.1:10808 (curl honours http_proxy/https_proxy), or publish a build first"
    if [ "$VERSION" = "latest" ]; then
        TAG=$(printf '%s' "$RELEASE_JSON" | tag_from_json)
        [ -n "$TAG" ] || fail "could not determine the latest release tag"
    else
        TAG="$VERSION"
    fi
fi
CUR=$(installed_tag || true)

if [ "$CHECK" = "1" ]; then
    printf 'installed : %s\n' "${CUR:-none}"
    printf 'latest    : %s\n' "${TAG:-unknown (local build)}"
    if [ -z "$TAG" ]; then
        exit 0
    fi
    if [ -n "$CUR" ] && [ "$(norm_ver "$CUR")" = "$(norm_ver "$TAG")" ]; then
        echo "status    : up to date"
    else
        echo "status    : update available"
    fi
    exit 0
fi

NEED_INSTALL=1
if [ -z "$FROM_FILE" ] && [ "$FORCE" = "0" ] && [ -n "$CUR" ] \
    && [ "$(norm_ver "$CUR")" = "$(norm_ver "$TAG")" ]; then
    NEED_INSTALL=0
    ok "already at $TAG, nothing to download"
fi

if [ "$DRY_RUN" = "1" ]; then
    if [ "$NEED_INSTALL" = "1" ]; then
        info "[dry-run] would install ${TAG:-local build} into $BIN_PATH"
    else
        info "[dry-run] $BIN_PATH is already at $TAG"
    fi
elif [ "$NEED_INSTALL" = "1" ]; then
    mkdir -p "$PREFIX"
    install_binary
    printf '%s\n' "${TAG:-local}" > "$VERSION_FILE"
    ok "installed $BIN_PATH (${TAG:-local build})"
fi

# ---------------- 3. locate vize ----------------
find_vize() {
    if [ -n "$VIZE_PATH" ]; then
        [ -x "$VIZE_PATH" ] || fail "--vize points at a non-executable file: $VIZE_PATH"
        printf '%s\n' "$VIZE_PATH"
        return
    fi
    if command -v vize >/dev/null 2>&1; then
        # Resolve symlinks to the real path (npm/bun shims are executable scripts, fine on POSIX).
        p=$(command -v vize)
        if command -v readlink >/dev/null 2>&1; then
            rp=$(readlink -f "$p" 2>/dev/null || true)
            [ -n "$rp" ] && p="$rp"
        fi
        printf '%s\n' "$p"
        return
    fi
    for c in \
        "$HOME/.local/bin/vize" \
        "$HOME/.bun/bin/vize" \
        "/opt/homebrew/bin/vize" \
        "/usr/local/bin/vize" \
        "$HOME/.vize/bin/vize"; do
        [ -x "$c" ] && { printf '%s\n' "$c"; return; }
    done
    fail "no vize binary found. Install the Vize CLI (https://vizejs.dev) or pass --vize."
}

VIZE=""
if [ "$NO_CONFIG" = "0" ]; then
    VIZE=$(find_vize) || exit 1
    ok "vize: $VIZE"
    # Keep the bridge pointed at the same vize Zed is configured to use; it reads this file when
    # neither --exe nor $VIZE_PATH is set (so it works without vize being on PATH).
    if [ "$DRY_RUN" = "1" ]; then
        info "[dry-run] would write $PREFIX/vize.path -> $VIZE"
    else
        mkdir -p "$PREFIX"
        printf '%s\n' "$VIZE" > "$PREFIX/vize.path"
        info "wrote $PREFIX/vize.path"
    fi
fi

# ---------------- 4. patch Zed's settings ----------------
# JSONC validation: use python3 or node when available, otherwise skip (a backup is still made).
jsonc_ok() {
    host=$(to_host_path "$1")
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$host" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding="utf-8").read()
s = re.sub(r'(?m)^\s*//.*$', '', text)
s = re.sub(r',(\s*[}\]])', r'\1', s)
try:
    json.loads(s)
except Exception as e:
    sys.stderr.write("JSON parse failed: %s\n" % e)
    sys.exit(1)
PY
    elif command -v node >/dev/null 2>&1; then
        node -e '
const fs=require("fs");
let t=fs.readFileSync(process.argv[1],"utf8");
t=t.replace(/^\s*\/\/.*$/gm,"").replace(/,(\s*[}\]])/g,"$1");
try{JSON.parse(t);}catch(e){console.error("JSON parse failed: "+e.message);process.exit(1);}
' "$host"
    else
        warn "neither python3 nor node found; skipping JSON validation (a backup was still made)"
    fi
}

# Insert the lines of a block file under the top-level "key":
#   * if a `"key": {` line already exists, insert right after it
#   * otherwise insert before the root object's last `}` (handles a single-line `{}` too)
insert_block() {
    key="$1"; block="$2"
    # Pass values through the environment: awk's -v expands backslashes and would eat Windows paths.
    KEY="$key" BLK="$(to_host_path "$block")" awk '
        BEGIN {
            key = ENVIRON["KEY"]; blk = ENVIRON["BLK"]
            n = 0
            while ((getline l < blk) > 0) { n++; B[n] = l }
            keyre = "^[ \t]*\"" key "\"[ \t]*:[ \t]*\\{[ \t]*$"
            keyline = 0
        }
        { L[++m] = $0 }
        END {
            for (i = 1; i <= m; i++) { if (L[i] ~ keyre) { keyline = i; break } }

            if (keyline) {                        # container exists: insert after its opening line
                match(L[keyline], /^[ \t]*/)
                base = substr(L[keyline], 1, RLENGTH) "  "
                for (i = 1; i <= m; i++) {
                    print L[i]
                    if (i == keyline) for (j = 1; j <= n; j++) print base B[j]
                }
                exit 0
            }

            last = 0                              # create a new top-level key
            for (i = m; i >= 1; i--) { if (L[i] ~ /[^ \t]/) { last = i; break } }
            if (last == 0) exit 4

            if (L[last] ~ /^[ \t]*\}[ \t]*$/) {    # multi-line: closing brace on its own line
                prev = 0
                for (i = last - 1; i >= 1; i--) { if (L[i] ~ /[^ \t]/) { prev = i; break } }
                for (i = 1; i < last; i++) {
                    if (i == prev && L[i] !~ /,[ \t]*$/ && L[i] !~ /\{[ \t]*$/) print L[i] ","
                    else print L[i]
                }
                print "  \"" key "\": {"
                for (j = 1; j <= n; j++) print "    " B[j]
                print "  }"
                print L[last]
            } else if (L[last] ~ /\}[ \t]*$/) {     # single line: {...}
                for (i = 1; i < last; i++) print L[i]
                head = L[last]
                sub(/\}[ \t]*$/, "", head)
                if (head !~ /,[ \t]*$/ && head !~ /\{[ \t]*$/) head = head ","
                print head
                print "  \"" key "\": {"
                for (j = 1; j <= n; j++) print "    " B[j]
                print "  }"
                print "}"
            } else {
                exit 5
            }
        }
    '
}

# Refresh paths that are already configured (so moving the install dir is fixed by re-running).
sync_paths() {
    BRIDGE="$1" VIZE="$2" awk '
        BEGIN { bridge = ENVIRON["BRIDGE"]; vize = ENVIRON["VIZE"] }
        {
            line = $0
            # No backreferences: gsub handling of \1 differs between awks, so rewrite the whole key.
            gsub(/"command"[ \t]*:[ \t]*"[^"]*vize-fmt-bridge[^"]*"/, "\"command\": \"" bridge "\"", line)
            if (in_vue) {
                probe++
                if (probe < 40 && line ~ /"path"[ \t]*:/) {
                    gsub(/"path"[ \t]*:[ \t]*"[^"]*"/, "\"path\": \"" vize "\"", line)
                    in_vue = 0
                }
            }
            if (line ~ /"vue-language-server"/) { in_vue = 1; probe = 0 }
            print line
        }
    '
}

configure_zed() {
    s="$1"
    original=$(cat "$s")

    bridge=$BIN_PATH
    vize=$VIZE
    text=$(printf '%s\n' "$original" | sync_paths "$bridge" "$vize")

    tmpblk=$(mktemp)
    trap 'rm -f "$tmpblk"' EXIT

    # 4b. lsp.vue-language-server
    if ! printf '%s' "$text" | grep -q '"vue-language-server"'; then
        {
            echo '"vue-language-server": {'
            echo '  // Vize LSP replaces @vue/language-server'
            printf '  "binary": { "path": "%s", "arguments": ["lsp"] },\n' "$vize"
            echo '  "initialization_options": { "editor": true, "ecosystem": true, "lint": true, "typecheck": true },'
            echo '},'
        } > "$tmpblk"

        if new=$(printf '%s\n' "$text" | insert_block lsp "$tmpblk"); then
            text=$new
        else
            warn 'unexpected settings.json structure; skipped the LSP block'
        fi
    fi

    # 4c. languages.*
    {
        if ! printf '%s' "$text" | grep -q '"Vue\.js"[[:space:]]*:'; then
            echo '"Vue.js": {'
            [ "$REPLACE_ESLINT" = "1" ] && echo '  "language_servers": ["vue-language-server", "!eslint", "..."],'
            echo '  "formatter": "language_server",'
            echo '},'
        fi
        for lang in TypeScript TSX JavaScript; do
            if printf '%s' "$text" | grep -q "\"$lang\"[[:space:]]*:[[:space:]]*{"; then
                continue
            fi
            echo "\"$lang\": {"
            echo '  "formatter": {'
            echo '    "external": {'
            printf '      "command": "%s",\n' "$bridge"
            echo '      "arguments": ["--path", "{buffer_path}"],'
            echo '    }'
            echo '  }'
            echo '},'
        done
    } > "$tmpblk"

    if [ -s "$tmpblk" ]; then
        if new=$(printf '%s\n' "$text" | insert_block languages "$tmpblk"); then
            text=$new
        else
            warn 'unexpected settings.json structure; skipped the language block'
        fi
    fi

    if [ "$text" = "$original" ]; then
        info "Zed settings are already up to date"
        return
    fi

    newfile=$(mktemp)
    printf '%s\n' "$text" > "$newfile"
    if ! jsonc_ok "$newfile"; then
        echo "----- generated content (validation failed) -----" >&2
        cat "$newfile" >&2
        echo "----- end -----" >&2
        rm -f "$newfile"
        fail "generated settings are not valid JSON(C); nothing was written"
    fi

    if [ "$DRY_RUN" = "1" ]; then
        info "[dry-run] would write $s"
        echo "----- preview start -----"
        cat "$newfile"
        echo "----- preview end -----"
        rm -f "$newfile"
        return
    fi

    backup="$s.bak-vize-$(date +%Y%m%d-%H%M%S)"
    cp "$s" "$backup"
    mv "$newfile" "$s"
    ok "updated $s"
    info "backup: $backup"
}

if [ "$NO_CONFIG" = "0" ]; then
    if [ -z "$SETTINGS" ]; then
        case "$(uname -s)" in
            Darwin) SETTINGS="$HOME/Library/Application Support/Zed/settings.json" ;;
            *) SETTINGS="${XDG_CONFIG_HOME:-$HOME/.config}/zed/settings.json" ;;
        esac
    fi

    if [ ! -f "$SETTINGS" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            info "[dry-run] $SETTINGS does not exist yet; it would be created"
        else
            warn "$SETTINGS not found; creating it"
            mkdir -p "$(dirname "$SETTINGS")"
            printf '{\n}\n' > "$SETTINGS"
        fi
    fi

    configure_zed "$SETTINGS"
fi

# ---------------- 5. wrap up ----------------
echo
ok "done"
printf '  binary    : %s\n' "$BIN_PATH"
printf '  version   : %s\n' "$(installed_tag 2>/dev/null || echo unknown)"
if [ "$NO_CONFIG" = "0" ]; then
    printf '  zed conf  : %s\n' "$SETTINGS"
    printf '  vize      : %s\n' "$VIZE"
fi
cat <<'EOF'
  next      : restart Zed once so the language server and formatter settings take effect
  PATH      : add ~/.local/bin to PATH if it is not there yet (Zed uses absolute paths anyway)
  uninstall : delete the binary and remove the lsp.vue-language-server / languages.* entries
EOF
