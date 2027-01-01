#!/bin/sh
set -eu

REPO="zhang-hongshen/modelcraft-cli"
INSTALL_DIR="${MODELCRAFT_INSTALL_DIR:-$HOME/.local/lib/modelcraft}"
BIN_DIR="${MODELCRAFT_BIN_DIR:-$HOME/.local/bin}"
REQUESTED_VERSION="${MODELCRAFT_VERSION:-}"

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
  if ! curl -fsSL --progress-bar "$url" -o "$tmp_dir/$archive"; then
    archive="modelcraft_${version}_macos_arm64.tar.gz"
    url="https://github.com/${REPO}/releases/download/${tag}/${archive}"
    curl -fsSL --progress-bar "$url" -o "$tmp_dir/$archive" || fail "Failed to download $url"
  fi

  extract_dir="$tmp_dir/extract"
  mkdir -p "$extract_dir"
  tar -xzf "$tmp_dir/$archive" -C "$extract_dir"

  if [ ! -f "$extract_dir/cedar" ] && [ -f "$extract_dir/modelcraft" ]; then
    mv "$extract_dir/modelcraft" "$extract_dir/cedar"
  fi
  [ -f "$extract_dir/cedar" ] || fail "Archive did not contain expected 'cedar' binary."
  chmod +x "$extract_dir/cedar"

  mkdir -p "$(dirname "$INSTALL_DIR")" "$BIN_DIR"
  for command in cedar modelcraft mc; do
    dest="$BIN_DIR/$command"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      case "$(readlink "$dest" 2>/dev/null || true)" in
        "$INSTALL_DIR/cedar"|"$INSTALL_DIR/modelcraft") ;;
        *) fail "Another command already exists at $dest. Choose a different MODELCRAFT_BIN_DIR." ;;
      esac
    fi
  done
  stage_dir="${INSTALL_DIR}.tmp.$$"
  rm -rf "$stage_dir"
  mv "$extract_dir" "$stage_dir"
  rm -rf "$INSTALL_DIR"
  mv "$stage_dir" "$INSTALL_DIR"

  if command -v xattr >/dev/null 2>&1; then
    xattr -dr com.apple.quarantine "$INSTALL_DIR" 2>/dev/null || true
  fi

  ln -sf "$INSTALL_DIR/cedar" "$BIN_DIR/cedar"
  ln -sf "$INSTALL_DIR/cedar" "$BIN_DIR/modelcraft"
  ln -sf "$INSTALL_DIR/cedar" "$BIN_DIR/mc"

  info ""
  info "Installed Cedar CLI ${version} to ${INSTALL_DIR}"
  info "Linked: ${BIN_DIR}/cedar, ${BIN_DIR}/modelcraft and ${BIN_DIR}/mc"

  case ":${PATH:-}:" in
    *":${BIN_DIR}:"*)
      info "Run 'cedar' or 'mc' to start."
      ;;
    *)
      shell_rc="$HOME/.zshrc"
      case "${SHELL:-}" in
        */bash) shell_rc="$HOME/.bash_profile" ;;
      esac
      info ""
      info "Add ${BIN_DIR} to your PATH to run 'mc' from anywhere:"
      info "  echo 'export PATH=\"${BIN_DIR}:\$PATH\"' >> ${shell_rc}"
      info "  source ${shell_rc}"
      ;;
  esac
}

main "$@"
