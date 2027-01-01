#!/bin/sh
set -eu

REPO="zhang-hongshen/cedar-cli"
INSTALL_DIR="${CEDAR_CLI_INSTALL_DIR:-$HOME/.local/lib/cedar}"
BIN_DIR="${CEDAR_CLI_BIN_DIR:-$HOME/.local/bin}"
REQUESTED_VERSION="${CEDAR_CLI_VERSION:-}"
LEGACY_NAME="modelcraft"
LEGACY_DIR="$HOME/.local/lib/$LEGACY_NAME"

info() {
  printf '%s\n' "$*"
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"
}

# Only replace links owned by the current or previous installer.
is_cedar_link() {
  case "$(readlink "$1" 2>/dev/null || true)" in
    "$INSTALL_DIR/cedar"|"$INSTALL_DIR/$LEGACY_NAME"|"$LEGACY_DIR/cedar"|"$LEGACY_DIR/$LEGACY_NAME") return 0 ;;
    *) return 1 ;;
  esac
}

check_platform() {
  os="$(uname -s)"
  [ "$os" = "Darwin" ] || fail "Cedar CLI requires macOS (detected: $os)."

  arch="$(uname -m)"
  [ "$arch" = "arm64" ] || fail "Cedar CLI requires Apple silicon (arm64; detected: $arch)."

  if command -v sw_vers >/dev/null 2>&1; then
    macos_version="$(sw_vers -productVersion)"
    macos_major="${macos_version%%.*}"
    if [ -n "$macos_major" ] && [ "$macos_major" -lt 15 ] 2>/dev/null; then
      fail "Cedar CLI requires macOS 15 or later (detected: $macos_version)."
    fi
  fi
}

resolve_tag() {
  if [ -n "$REQUESTED_VERSION" ]; then
    printf '%s' "$REQUESTED_VERSION"
    return
  fi

  effective_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")" \
    || fail "Failed to resolve the latest release from GitHub."

  case "$effective_url" in
    */releases/tag/*)
      printf '%s' "${effective_url##*/}"
      ;;
    *)
      fail "Could not determine the latest release tag (got: $effective_url)."
      ;;
  esac
}

main() {
  check_platform
  need_cmd curl
  need_cmd tar

  tag="$(resolve_tag)"
  version="${tag#v}"
  archive="cedar_${version}_macos_arm64.tar.gz"
  url="https://github.com/${REPO}/releases/download/${tag}/${archive}"

  tmp_dir="$(mktemp -d)"
  stage_dir=""
  trap 'rm -rf "$tmp_dir" "${stage_dir:-}"' EXIT INT TERM

  info "Downloading Cedar CLI ${version}..."
  curl -fsSL --progress-bar "$url" -o "$tmp_dir/$archive" || fail "Failed to download $url"

  extract_dir="$tmp_dir/extract"
  mkdir -p "$extract_dir"
  tar -xzf "$tmp_dir/$archive" -C "$extract_dir"

  [ -f "$extract_dir/cedar" ] || fail "Archive did not contain expected 'cedar' binary."
  chmod +x "$extract_dir/cedar"

  mkdir -p "$(dirname "$INSTALL_DIR")" "$BIN_DIR"
  dest="$BIN_DIR/cedar"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    is_cedar_link "$dest" || fail "Another command already exists at $dest. Choose a different CEDAR_CLI_BIN_DIR."
  fi
  stage_dir="${INSTALL_DIR}.tmp.$$"
  rm -rf "$stage_dir"
  mv "$extract_dir" "$stage_dir"
  rm -rf "$INSTALL_DIR"
  mv "$stage_dir" "$INSTALL_DIR"

  if command -v xattr >/dev/null 2>&1; then
    xattr -dr com.apple.quarantine "$INSTALL_DIR" 2>/dev/null || true
  fi

  ln -sf "$INSTALL_DIR/cedar" "$dest"
  # Retire links from earlier installers without touching unrelated commands.
  for name in "$LEGACY_NAME" mc; do
    if is_cedar_link "$BIN_DIR/$name"; then
      unlink "$BIN_DIR/$name"
    fi
    if [ -L "$INSTALL_DIR/$name" ]; then
      unlink "$INSTALL_DIR/$name"
    fi
  done

  info ""
  info "Installed Cedar CLI ${version} to ${INSTALL_DIR}"
  info "Linked: ${BIN_DIR}/cedar"

  case ":${PATH:-}:" in
    *":${BIN_DIR}:"*)
      info "Run 'cedar' to start."
      ;;
    *)
      shell_rc="$HOME/.zshrc"
      case "${SHELL:-}" in
        */bash) shell_rc="$HOME/.bash_profile" ;;
      esac
      info ""
      info "Add ${BIN_DIR} to your PATH to run 'cedar' from anywhere:"
      info "  echo 'export PATH=\"${BIN_DIR}:\$PATH\"' >> ${shell_rc}"
      info "  source ${shell_rc}"
      ;;
  esac
}

main "$@"
