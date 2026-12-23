#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Prepare the host and the toolchain the pruned core needs.
#
# Three things have to be true before `gn gen` and `ninja` work:
#
#   1. the host has the libraries Chromium's BUILD.gn files probe with
#      pkg-config (libdrm, wayland, freetype, GTK, X11, ...),
#   2. `gn` is the revision the tree pins -- Debian's gn is far too old and
#      newer gn releases reject generated headers this tree ships,
#   3. the compilers exist: Chromium's Clang 24 package and the pinned Rust
#      toolchain, plus Node/TypeScript/mold for the code generators and linker.
#
# Run it after fetch_source.sh, because steps 2-3 install into the source tree.
# Running it before extraction is safe too: the tree-dependent steps are
# skipped with a note. The script is idempotent.
#
#   scripts/setup_env.sh [--dir <chromium-src>] [--skip-apt] [--skip-gn]
#                        [--skip-toolchain] [--skip-node] [--force]
#
# Environment:
#   CHRONION_GN_REVISION  override the pinned gn revision
#   CHRONION_TOOLS        where the gn install lives (default <src>/.chronion-tools)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
TOOLS="${CHRONION_TOOLS:-$SRC/.chronion-tools}"

# gn v2614: the revision pinned by the tree's DEPS. Newer releases (2676+)
# enforce generated-header checks this pruned tree does not satisfy, and the
# distro package is years behind.
GN_PACKAGE="gn/gn/linux-amd64"
GN_REVISION="${CHRONION_GN_REVISION:-git_revision:ed7fee04cb30b96ed40ef188acfad5417349e399}"

# GCS objects pinned by DEPS (node + its node_modules tarball).
NODE_URL="https://storage.googleapis.com/chromium-nodejs/744e6926ffdd4a4fb2080ae2b9ce4575490261e7"
NODE_SHA="bdea62a6857735d62165ec97242d79a693564c72d551890c4d009d2355abf14c"
NODE_MODULES_URL="https://storage.googleapis.com/chromium-nodejs/8b170cc9b6a9725b4082b7b2255ca797bc80ea5f"
NODE_MODULES_SHA="5b5e38c58094ee898b1eceb29df7d3a2a2e6b07add6a05b4c554eef0dfb56465"

# CIPD packages pinned by DEPS.
TSC_PACKAGE="chromium/third_party/typescript/linux-amd64"
TSC_VERSION="version:2@7.0.2"
MOLD_PACKAGE="chromium/buildtools/third_party/mold/mold"
MOLD_VERSION="w9QqZ-oP3GovA-zjOawYzb5yca-t47GbT-ejPa0BQmYC"

SKIP_APT=0
SKIP_GN=0
SKIP_TOOLCHAIN=0
SKIP_NODE=0
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; TOOLS="${CHRONION_TOOLS:-$SRC/.chronion-tools}"; shift 2 ;;
    --skip-apt) SKIP_APT=1; shift ;;
    --skip-gn) SKIP_GN=1; shift ;;
    --skip-toolchain) SKIP_TOOLCHAIN=1; shift ;;
    --skip-node) SKIP_NODE=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

as_root() {
  if [ "$(id -u)" = 0 ]; then
    "$@"
  elif sudo -n true 2>/dev/null; then
    sudo "$@"
  else
    die "root is required for: $* (run with sudo or as root)"
  fi
}

download() {
  local url="$1" out="$2" want="$3" attempt got
  local tmp="$out.part"
  for attempt in 1 2 3 4; do
    if curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 20 --max-time 900 \
         "$url" -o "$tmp"; then
      got="$(sha256sum "$tmp" | cut -d' ' -f1)"
      if [ "$got" = "$want" ]; then
        mv "$tmp" "$out"
        return 0
      fi
      warn "sha256 mismatch for $url (got $got)"
      rm -f "$tmp"
    else
      warn "download attempt $attempt failed: $url"
    fi
    sleep $((attempt * 3))
  done
  rm -f "$tmp"
  die "could not download $url"
}

cipd_install() {
  local package="$1" version="$2" root="$3"
  "$CIPD" install --root "$root" "$package" "$version"
}

# The pruned archive replaces CIPD/GCS binaries with placeholder directories
# that hold only a BUILD.gn. Anything that has to be an executable at that
# exact path needs the placeholder gone first.
clear_placeholder() {
  local path="$1"
  [ -d "$path" ] && [ ! -L "$path" ] || return 0
  if [ -z "$(find "$path" -mindepth 1 -not -name BUILD.gn -print -quit)" ]; then
    rm -rf "$path"
    info "removed  placeholder directory ${path#"$SRC"/}/"
  else
    warn "${path#"$SRC"/} is a non-empty directory; leaving it alone"
  fi
}

# ---------------------------------------------------------------------------
# 1. Host libraries
# ---------------------------------------------------------------------------
if [ "$SKIP_APT" = 0 ]; then
  log "installing host packages"

  # Every library a BUILD.gn probes with pkg-config, plus the build tools.
  # Missing names are tolerated: Debian snapshots move packages around.
  PACKAGES=(
    pkgconf pkg-config ninja-build gperf git curl ca-certificates xz-utils unzip file
    python3 python3-dev
    # TLS / net
    libnss3-dev libnspr4-dev libcurl4-openssl-dev
    # graphics / windowing
    libdrm-dev libgl-dev libegl-dev libgbm-dev
    libglib2.0-dev libdbus-1-dev
    libx11-dev libxext-dev libxdamage-dev libxcomposite-dev libxrandr-dev
    libxcb1-dev
    libxtst-dev libxfixes-dev libxi-dev libxrender-dev libxkbcommon-dev
    libxkbcommon-x11-dev
    libcups2-dev libatk1.0-dev libatspi2.0-dev libpango1.0-dev libcairo2-dev
    libexpat1-dev libfontconfig1-dev libfreetype-dev libpixman-1-dev
    libgtk-3-dev libgtk-4-dev libwayland-dev
    # audio / video / codecs
    libasound2-dev libpulse-dev libpipewire-0.3-dev
    libva-dev libopus-dev libvpx-dev libaom-dev libdav1d-dev libflac-dev
    libopenh264-dev libavif-dev
    # misc libraries the media/ui build files look for
    libudev-dev libpci-dev libkrb5-dev liblcms2-dev libpng-dev
    libxml2-dev libxslt1-dev libjsoncpp-dev libre2-dev libbrotli-dev
    libwoff-dev libpcre2-dev libusb-1.0-0-dev libmtdev-dev libevdev-dev
    libinput-dev libgraphite2-dev libicu-dev libharfbuzz-dev
    libepoxy-dev libgraphene-1.0-dev libffi-dev libssl-dev
    # ANGLE's Vulkan XCB and Wayland display backends
    libxcb1-dev libx11-xcb-dev libxcb-shm0-dev libxkbcommon-dev
    libwayland-bin
  )

  as_root apt-get update -qq || warn "apt-get update failed; continuing"
  for pkg in "${PACKAGES[@]}"; do
    dpkg -s "$pkg" >/dev/null 2>&1 && continue
    as_root apt-get install -y --no-install-recommends "$pkg" >/dev/null 2>&1 \
      || warn "package unavailable, skipped: $pkg"
  done
  info "ninja: $(command -v ninja || echo MISSING)"

  # Debian's libdrm-dev ships no dri.pc, but //build/config/linux/dri reads
  # the dridriverdir variable from it.
  PC_DIR="$(pkg-config --variable pc_path pkg-config 2>/dev/null | cut -d: -f1)"
  PC_DIR="${PC_DIR:-/usr/lib/$(uname -m)-linux-gnu/pkgconfig}"
  if [ -f "$PC_DIR/dri.pc" ] && [ "$FORCE" = 0 ]; then
    info "present  $PC_DIR/dri.pc"
  else
    as_root mkdir -p "$PC_DIR"
    as_root tee "$PC_DIR/dri.pc" >/dev/null <<'EOF'
prefix=/usr
dridriverdir=/usr/lib/x86_64-linux-gnu/dri

Name: dri
Description: Direct Rendering Infrastructure driver directory
Version: 1.0
EOF
    info "wrote    $PC_DIR/dri.pc"
  fi
else
  log "skipping host packages (--skip-apt)"
fi

# ---------------------------------------------------------------------------
# 2. CIPD client + pinned gn
# ---------------------------------------------------------------------------
log "installing gn ($GN_REVISION)"
CIPD="$TOOLS/cipd"
GN_BIN="$TOOLS/gn/gn"

if [ ! -x "$CIPD" ]; then
  mkdir -p "$TOOLS"
  curl -fsSL --retry 3 \
    "https://chrome-infra-packages.appspot.com/client?platform=linux-amd64&version=latest" \
    -o "$CIPD"
  chmod +x "$CIPD"
  info "installed CIPD client"
fi

if [ "$SKIP_GN" = 0 ]; then
  GN_VERSION=""
  if [ -x "$GN_BIN" ]; then
    GN_VERSION="$("$GN_BIN" --version 2>/dev/null | awk '{print $1}')"
  fi
  if [ "$GN_VERSION" = "2614" ] && [ "$FORCE" = 0 ]; then
    info "present  gn $GN_VERSION"
  else
    cipd_install "$GN_PACKAGE" "$GN_REVISION" "$TOOLS/gn"
    [ -x "$GN_BIN" ] || die "gn did not install to $GN_BIN"
    info "installed gn $("$GN_BIN" --version)"
  fi
fi

# ---------------------------------------------------------------------------
# 3. gperf (a CIPD placeholder in the pruned tree)
# ---------------------------------------------------------------------------
GPERF_BIN="$SRC/third_party/gperf/cipd/bin/gperf"
if [ -d "$SRC" ]; then
  log "installing gperf"
  clear_placeholder "$GPERF_BIN"
  mkdir -p "$(dirname "$GPERF_BIN")"
  if [ ! -x "$GPERF_BIN" ]; then
    cipd_install "gperf" "latest" "$SRC/third_party/gperf/cipd" \
      || warn "gperf CIPD install failed"
  fi
  if [ -x "$GPERF_BIN" ]; then
    chmod +x "$GPERF_BIN"
    info "installed gperf"
  elif command -v gperf >/dev/null 2>&1; then
    ln -sf "$(command -v gperf)" "$GPERF_BIN"
    info "linked host gperf"
  else
    warn "no gperf available; blink CSS codegen will fail"
  fi
fi

# V8's metagen looks for buildtools/<platform>/gn before falling back to PATH.
if [ -d "$SRC" ] && [ -x "$GN_BIN" ]; then
  mkdir -p "$SRC/buildtools/linux64"
  GN_LINK="$SRC/buildtools/linux64/gn"
  # metagen needs an executable at this exact path.
  clear_placeholder "$GN_LINK"
  if [ -L "$GN_LINK" ] && [ "$(readlink "$GN_LINK")" = "$GN_BIN" ]; then
    info "present  buildtools/linux64/gn -> $GN_BIN"
  elif [ -f "$GN_LINK" ] && [ "$FORCE" = 0 ]; then
    info "present  buildtools/linux64/gn"
  else
    rm -f "$GN_LINK"
    ln -s "$GN_BIN" "$GN_LINK"
    info "linked   buildtools/linux64/gn -> $GN_BIN"
  fi
fi

# ---------------------------------------------------------------------------
# 3. Compilers (need the source tree)
# ---------------------------------------------------------------------------
if [ "$SKIP_TOOLCHAIN" = 0 ]; then
  if [ ! -f "$SRC/DEPS" ]; then
    log "skipping clang/rust: no source tree at $SRC (run fetch_source.sh, then re-run)"
  else
    log "installing Chromium Clang"
    CLANG="$SRC/third_party/llvm-build/Release+Asserts/bin/clang"
    CLANG_STAMP="$SRC/third_party/llvm-build/Release+Asserts/cr_build_revision"
    if [ -x "$CLANG" ] && [ "$FORCE" = 0 ]; then
      info "present  $("$CLANG" --version | head -1)"
    else
      # The archive ships clang's stamp without the compiler, which makes the
      # updater believe it is already installed.
      if [ ! -x "$CLANG" ] && [ -e "$CLANG_STAMP" ]; then
        info "removing stale clang stamp (binary absent)"
        rm -f "$CLANG_STAMP"
      fi
      ( cd "$SRC" && python3 tools/clang/scripts/update.py )
      [ -x "$CLANG" ] || die "clang did not install to $CLANG"
      info "installed $("$CLANG" --version | head -1)"
    fi

    log "installing Chromium Rust toolchain"
    RUSTC="$SRC/third_party/rust-toolchain/bin/rustc"
    if [ -x "$RUSTC" ] && [ "$FORCE" = 0 ]; then
      info "present  $("$RUSTC" --version | head -1)"
    else
      # Same stale-stamp trap as clang: VERSION survives the prune.
      if [ ! -x "$RUSTC" ] && [ -e "$SRC/third_party/rust-toolchain/VERSION" ]; then
        info "removing stale rust stamp (binary absent)"
        rm -f "$SRC/third_party/rust-toolchain/VERSION"
      fi
      ( cd "$SRC" && python3 tools/rust/update_rust.py )
      [ -x "$RUSTC" ] || die "rustc did not install to $RUSTC"
      info "installed $("$RUSTC" --version | head -1)"
    fi
  fi
else
  log "skipping compilers (--skip-toolchain)"
fi

# ---------------------------------------------------------------------------
# 3b. Host Python for gn's exec_script
# ---------------------------------------------------------------------------
# The pruned archive leaves third_party/cpython3/host/bin/python3 as a dangling
# symlink (the interpreter it pointed at was pruned). gn runs it directly from
# build/toolchain/concurrent_links.gni, so point it at the host python3.
if [ -f "$SRC/DEPS" ]; then
  CPYTHON3="$SRC/third_party/cpython3/host/bin/python3"
  if [ -x "$CPYTHON3" ]; then
    info "present  third_party/cpython3/host/bin/python3"
  else
    mkdir -p "$(dirname "$CPYTHON3")"
    rm -f "$CPYTHON3"
    ln -s "$(command -v python3)" "$CPYTHON3"
    info "linked   third_party/cpython3/host/bin/python3 -> $(command -v python3)"
  fi
fi

# ---------------------------------------------------------------------------
# 4. Node, node_modules, TypeScript, mold
# ---------------------------------------------------------------------------
if [ "$SKIP_NODE" = 0 ] && [ -f "$SRC/DEPS" ]; then
  log "installing Node, TypeScript and mold"

  NODE_BIN="$SRC/third_party/node/linux/node-linux-x64/bin/node"
  if [ -f "$NODE_BIN" ] && [ -x "$NODE_BIN" ] && [ "$FORCE" = 0 ]; then
    info "present  node $("$NODE_BIN" --version)"
  else
    TMP_NODE="$(mktemp -d)"
    download "$NODE_URL" "$TMP_NODE/node.tar.gz" "$NODE_SHA"
    mkdir -p "$SRC/third_party/node/linux"
    python3 "$REPO_ROOT/scripts/extract_archive.py" \
      "$TMP_NODE/node.tar.gz" "$SRC/third_party/node/linux"
    rm -rf "$TMP_NODE"
    [ -x "$NODE_BIN" ] || die "node did not install to $NODE_BIN"
    info "installed node $("$NODE_BIN" --version)"
  fi

  NODE_MODULES="$SRC/third_party/node/node_modules"
  if [ -d "$NODE_MODULES" ] && [ -n "$(ls -A "$NODE_MODULES" 2>/dev/null)" ] \
     && [ "$FORCE" = 0 ]; then
    info "present  third_party/node/node_modules"
  else
    TMP_NM="$(mktemp -d)"
    download "$NODE_MODULES_URL" "$TMP_NM/node_modules.tar.gz" "$NODE_MODULES_SHA"
    mkdir -p "$NODE_MODULES"
    python3 "$REPO_ROOT/scripts/extract_archive.py" \
      "$TMP_NM/node_modules.tar.gz" "$NODE_MODULES"
    rm -rf "$TMP_NM"
    info "installed third_party/node/node_modules"
  fi

  TSC_ROOT="$SRC/third_party/typescript/linux-amd64/src"
  clear_placeholder "$TSC_ROOT"
  if [ -f "$TSC_ROOT/package.json" ] && [ "$FORCE" = 0 ]; then
    info "present  third_party/typescript/linux-amd64/src"
  else
    cipd_install "$TSC_PACKAGE" "$TSC_VERSION" "$TSC_ROOT"
    [ -f "$TSC_ROOT/package.json" ] || die "TypeScript did not install to $TSC_ROOT"
    info "installed TypeScript $TSC_VERSION"
  fi

  MOLD_ROOT="$SRC/buildtools/third_party/mold/cipd"
  clear_placeholder "$MOLD_ROOT/mold"
  if [ -f "$MOLD_ROOT/mold" ] && [ -x "$MOLD_ROOT/mold" ] && [ "$FORCE" = 0 ]; then
    info "present  mold"
  else
    cipd_install "$MOLD_PACKAGE" "$MOLD_VERSION" "$MOLD_ROOT"
    if [ ! -f "$MOLD_ROOT/mold" ] || [ ! -x "$MOLD_ROOT/mold" ]; then
      die "mold did not install to $MOLD_ROOT"
    fi
    info "installed mold"
  fi
else
  log "skipping Node/TypeScript/mold (no tree or --skip-node)"
fi

# Host tool executables may lose their mode in a pruned archive.  Restore it
# for build tools and CIPD-installed binaries before any GN/Ninja codegen runs.
if [ -f "$SRC/DEPS" ]; then
  find "$SRC/buildtools" "$SRC/third_party" -type f \
    \( -path '*/cipd/bin/*' -o -name 'clang-format' -o -name 'clang-format-diff.py' \
       -o -name 'cc_bindings_from_rs' -o -name 'rustfmt' \) \
    -exec chmod u+x {} + 2>/dev/null || true
fi

log "done"
info "gn:  $GN_BIN"
info "next: scripts/restore_deps.sh && scripts/apply_patches.sh"
