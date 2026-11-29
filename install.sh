#!/usr/bin/env bash
# install.sh — Ubuntu 24.04 LTS (Server & Desktop) dotfiles & tool installer
# Usage: cd ~/configs && bash install.sh [OPTIONS]
set -uo pipefail
# NOTE: 'e' intentionally omitted — failures are handled per-step

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Defaults / CLI flags ──────────────────────────────────────
AUTO_YES=false
SERVER_MODE=false
SKIP_CONFIGS=false
NO_RUST=false
FROM_SOURCE=false

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Ubuntu 24.04 LTS (Noble) setup script for server and workstation environments.

Options:
  -y, --yes           Non-interactive mode; automatically apply dotfiles
      --server        Server mode; skip GUI terminal configs (kitty, alacritty)
      --skip-configs  Install packages/tools only; do not deploy dotfiles
      --no-rust       Skip installing Rust/Cargo via rustup (use prebuilt binaries only)
      --from-source   Compile eza, yazi, stylua, selene via cargo instead of prebuilt binaries
  -h, --help          Show this help message and exit
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes)          AUTO_YES=true ;;
    --server)          SERVER_MODE=true ;;
    --skip-configs)    SKIP_CONFIGS=true ;;
    --no-rust)         NO_RUST=true ;;
    --from-source)     FROM_SOURCE=true ;;
    -h|--help)         usage; exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# ── Colors (disabled automatically when stdout is not a TTY) ──
if [ -t 1 ]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  BLUE='\033[0;34m'
  CYAN='\033[0;36m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' CYAN='' NC=''
fi

log()     { echo -e "${GREEN}[+]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
err()     { echo -e "${RED}[-]${NC} $*" >&2; }
section() { echo -e "\n${BLUE}==>${NC} ${CYAN}$*${NC}\n"; }

SKIPPED=()

# ═════════════════════════════════════════════════════════════
#  OS & ARCHITECTURE GUARDS
# ═════════════════════════════════════════════════════════════
if [ ! -f /etc/os-release ]; then
  echo "ERROR: Cannot detect OS – /etc/os-release not found." >&2
  exit 1
fi
# shellcheck source=/dev/null
source /etc/os-release
if [[ "${ID,,}" != "ubuntu" ]]; then
  echo "ERROR: This script only supports Ubuntu." >&2
  echo "       Detected OS: ${PRETTY_NAME:-$ID}" >&2
  exit 1
fi

if [[ "${VERSION_ID:-}" != "24.04" ]]; then
  warn "Tested for Ubuntu 24.04 LTS (detected: ${PRETTY_NAME:-Ubuntu ${VERSION_ID:-unknown}}). Continuing..."
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64)
    ARCH_TRIPLE="x86_64"
    DEB_ARCH="amd64"
    NVIM_ARCH="x86_64"
    ;;
  aarch64|arm64)
    ARCH_TRIPLE="aarch64"
    DEB_ARCH="aarch64"
    NVIM_ARCH="arm64"
    ;;
  *)
    echo "ERROR: Unsupported architecture: $ARCH (supported: x86_64, aarch64)." >&2
    exit 1
    ;;
esac

# ── Root / Sudo handling ──────────────────────────────────────
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
else
  if ! command -v sudo &>/dev/null; then
    echo "ERROR: 'sudo' is required when running as a non-root user." >&2
    exit 1
  fi
  log "Checking sudo privileges..."
  if ! sudo -v; then
    echo "ERROR: sudo authentication failed." >&2
    exit 1
  fi
  SUDO="sudo"
fi

run_sudo() {
  if [ -n "$SUDO" ]; then
    sudo "$@"
  else
    "$@"
  fi
}

# ── Temp directory & PATH ─────────────────────────────────────
TMP_DIR="$(mktemp -d)"
chmod 0755 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$HOME/.local/bin"
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/nvim/bin:/usr/local/bin:$PATH"

# ═════════════════════════════════════════════════════════════
#  HELPERS
# ═════════════════════════════════════════════════════════════
fetch() {
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 "$@"
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive run_sudo apt-get install -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" "$@"
}

apt_update_if_stale() {
  local lists_fresh
  lists_fresh="$(find /var/lib/apt/lists -maxdepth 1 -type f -mmin -60 2>/dev/null | head -n 1)"
  if [ -z "$lists_fresh" ]; then
    log "Updating apt package index..."
    if ! DEBIAN_FRONTEND=noninteractive run_sudo apt-get update -qq; then
      warn "apt-get update failed – continuing anyway."
    fi
  else
    warn "apt cache is fresh – skipping update."
  fi
}

ensure_universe_repo() {
  if ! apt-cache show fzf &>/dev/null; then
    log "Enabling Ubuntu 'universe' repository..."
    if command -v add-apt-repository &>/dev/null; then
      DEBIAN_FRONTEND=noninteractive run_sudo add-apt-repository -y universe && \
        DEBIAN_FRONTEND=noninteractive run_sudo apt-get update -qq
    elif [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
      # Ubuntu 24.04 DEB822 format fallback
      if ! grep -qE '^Components:.*\buniverse\b' /etc/apt/sources.list.d/ubuntu.sources; then
        run_sudo sed -i -E 's/^(Components:.*)$/\1 universe/' /etc/apt/sources.list.d/ubuntu.sources
        DEBIAN_FRONTEND=noninteractive run_sudo apt-get update -qq
      fi
    fi
  fi
}

apt_install_if_missing() {
  local pkg="$1"
  local bin="${2:-$1}"
  if [ -n "$bin" ] && command -v "$bin" &>/dev/null; then
    warn "$bin already installed – skipping."
    return 0
  fi
  if [ -z "$bin" ] && dpkg -s "$pkg" &>/dev/null 2>&1; then
    warn "$pkg already installed – skipping."
    return 0
  fi

  if apt_install "$pkg"; then
    log "$pkg installed."
  else
    err "$pkg failed to install via apt – skipping."
    SKIPPED+=("$pkg (apt)")
    return 1
  fi
}

github_latest_asset_url() {
  local repo="$1"
  local pattern="$2"
  local api_url="https://api.github.com/repos/${repo}/releases/latest"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 30 "$api_url" 2>/dev/null \
    | grep -oE '"browser_download_url":[[:space:]]*"[^"]+"' \
    | sed -E 's/^"browser_download_url":[[:space:]]*"([^"]+)"$/\1/' \
    | grep -E "$pattern" \
    | head -n 1
}

install_bin_to_usr_local() {
  local src="$1"
  local name="${2:-$(basename "$1")}"
  chmod +x "$src"
  run_sudo install -m 0755 "$src" "/usr/local/bin/${name}"
}

add_to_zshrc() {
  local line="$1"
  touch "$HOME/.zshrc"
  if ! grep -qF "$line" "$HOME/.zshrc" 2>/dev/null; then
    echo "$line" >> "$HOME/.zshrc"
    log "Added to ~/.zshrc: $line"
  else
    warn "Already in ~/.zshrc: $line"
  fi
}

safe_copy() {
  local src="$1"
  local dest="$2"
  mkdir -p "$(dirname "$dest")"

  if [ ! -f "$src" ]; then
    err "Source file not found: $src – skipping."
    return 1
  fi

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    local backup="${dest}.bak.$(date +%Y%m%d_%H%M%S)"
    warn "Backing up $dest → $backup"
    mv "$dest" "$backup"
  fi

  cp "$src" "$dest"
  log "Copied: $src → $dest"
}

safe_symlink() {
  local src="$1"
  local dest="$2"
  mkdir -p "$(dirname "$dest")"

  if [ ! -e "$src" ]; then
    err "Source not found: $src – skipping."
    return 1
  fi

  if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$src" ]; then
    warn "Symlink already correct: $dest → $src"
    return 0
  fi

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    local backup="${dest}.bak.$(date +%Y%m%d_%H%M%S)"
    warn "Backing up $dest → $backup"
    mv "$dest" "$backup"
  fi

  ln -s "$src" "$dest"
  log "Linked: $dest → $src"
}

# ═════════════════════════════════════════════════════════════
#  1. APT BASE PACKAGES
# ═════════════════════════════════════════════════════════════
section "Preparing Ubuntu 24.04 LTS packages (${ARCH})"
apt_update_if_stale
ensure_universe_repo

# Core prerequisites needed by the installer, Zinit, and AstroNvim
BASE_PKGS=(
  ca-certificates curl git unzip xz-utils tar gzip
  zsh build-essential tmux fzf ranger tree ripgrep fd-find bat zoxide
)

MISSING_PKGS=()
for pkg in "${BASE_PKGS[@]}"; do
  if ! dpkg -s "$pkg" &>/dev/null 2>&1; then
    MISSING_PKGS+=("$pkg")
  fi
done

if [ ${#MISSING_PKGS[@]} -eq 0 ]; then
  warn "All base apt packages already installed – skipping."
else
  log "Installing apt packages: ${MISSING_PKGS[*]}"
  if ! apt_install "${MISSING_PKGS[@]}"; then
    warn "Batch apt install hit an error; retrying individually..."
    for pkg in "${MISSING_PKGS[@]}"; do
      apt_install_if_missing "$pkg" ""
    done
  fi
fi

# Ubuntu 24.04 names bat -> batcat and fd-find -> fdfind
if command -v batcat &>/dev/null && ! command -v bat &>/dev/null; then
  ln -sf "$(command -v batcat)" "$HOME/.local/bin/bat"
  log "Linked ~/.local/bin/bat → $(command -v batcat)"
fi
if command -v fdfind &>/dev/null && ! command -v fd &>/dev/null; then
  ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
  log "Linked ~/.local/bin/fd → $(command -v fdfind)"
fi

# ═════════════════════════════════════════════════════════════
#  2. ZINIT & DEFAULT SHELL → ZSH
# ═════════════════════════════════════════════════════════════
section "Setting up Zinit & default shell (zsh)"
ZINIT_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}/zinit/zinit.git"
if [ -d "$ZINIT_HOME" ]; then
  warn "Zinit already present – skipping."
else
  mkdir -p "$(dirname "$ZINIT_HOME")"
  if git clone --depth=1 https://github.com/zdharma-continuum/zinit.git "$ZINIT_HOME"; then
    log "Zinit installed at $ZINIT_HOME."
  else
    err "Zinit clone failed – skipping (will retry automatically on first zsh start)."
    SKIPPED+=("zinit")
  fi
fi

if command -v zsh &>/dev/null; then
  ZSH_PATH="$(command -v zsh)"
  CURRENT_USER="${USER:-$(id -un)}"
  LOGIN_SHELL="$(getent passwd "$CURRENT_USER" | cut -d: -f7 || echo "${SHELL:-}")"

  if [ "$LOGIN_SHELL" = "$ZSH_PATH" ]; then
    warn "Default shell for $CURRENT_USER is already $ZSH_PATH."
  else
    if ! grep -qxF "$ZSH_PATH" /etc/shells 2>/dev/null; then
      echo "$ZSH_PATH" | run_sudo tee -a /etc/shells >/dev/null
    fi
    if run_sudo chsh -s "$ZSH_PATH" "$CURRENT_USER"; then
      log "Default shell changed to $ZSH_PATH for $CURRENT_USER (takes effect on next login)."
    else
      err "chsh failed – skipping shell switch."
      SKIPPED+=("chsh to zsh")
    fi
  fi
else
  err "zsh not found – skipping shell switch."
  SKIPPED+=("chsh to zsh")
fi

# ═════════════════════════════════════════════════════════════
#  3. RUST / CARGO (optional or fallback for source builds)
# ═════════════════════════════════════════════════════════════
CARGO_OK=false
if [ "$NO_RUST" = true ] && [ "$FROM_SOURCE" = false ]; then
  section "Skipping Rust / Cargo (--no-rust)"
else
  section "Checking for Cargo / Rust"
  if [ -f "$HOME/.cargo/env" ]; then
    # shellcheck source=/dev/null
    source "$HOME/.cargo/env"
  fi
  if command -v cargo &>/dev/null; then
    log "Cargo already present: $(cargo --version)"
    CARGO_OK=true
  else
    warn "cargo not found – installing via rustup..."
    if fetch https://sh.rustup.rs | sh -s -- -y --no-modify-path; then
      # shellcheck source=/dev/null
      source "$HOME/.cargo/env"
      log "Cargo installed: $(cargo --version)"
      CARGO_OK=true
    else
      err "rustup install failed – cargo fallback unavailable."
      SKIPPED+=("cargo/rustup")
    fi
  fi
fi

cargo_install_fallback() {
  local bin="$1"
  local crate="${2:-$1}"
  if [ "$CARGO_OK" != true ]; then
    return 1
  fi
  log "Compiling $crate via cargo (this may take a few minutes)..."
  if cargo install --locked "$crate" &>"$TMP_DIR/cargo_${bin}.log"; then
    log "$bin installed via cargo."
    return 0
  else
    err "$crate cargo build failed – see $TMP_DIR/cargo_${bin}.log"
    return 1
  fi
}

# ═════════════════════════════════════════════════════════════
#  4. NEOVIM
# ═════════════════════════════════════════════════════════════
section "Installing Neovim (${NVIM_ARCH})"
if [ -x /opt/nvim/bin/nvim ]; then
  warn "Neovim already at /opt/nvim: $(/opt/nvim/bin/nvim --version | head -n 1)"
else
  NVIM_TAR="nvim-linux-${NVIM_ARCH}.tar.gz"
  NVIM_URL="https://github.com/neovim/neovim/releases/latest/download/${NVIM_TAR}"
  if fetch "$NVIM_URL" -o "$TMP_DIR/${NVIM_TAR}"; then
    mkdir -p "$TMP_DIR/nvim_extract"
    if tar -xzf "$TMP_DIR/${NVIM_TAR}" -C "$TMP_DIR/nvim_extract"; then
      NVIM_DIR="$(find "$TMP_DIR/nvim_extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
      if [ -n "$NVIM_DIR" ] && [ -x "$NVIM_DIR/bin/nvim" ]; then
        run_sudo rm -rf /opt/nvim
        run_sudo mv "$NVIM_DIR" /opt/nvim
        run_sudo ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim
        log "Neovim installed: $(/opt/nvim/bin/nvim --version | head -n 1)"
      else
        err "Neovim archive layout unexpected – skipping."
        SKIPPED+=("neovim")
      fi
    else
      err "Neovim tarball extraction failed – skipping."
      SKIPPED+=("neovim")
    fi
  else
    err "Neovim download failed ($NVIM_URL) – skipping."
    SKIPPED+=("neovim")
  fi
fi

# ═════════════════════════════════════════════════════════════
#  5. STARSHIP
# ═════════════════════════════════════════════════════════════
section "Installing Starship prompt"
if command -v starship &>/dev/null; then
  warn "Starship already installed: $(starship --version | head -n 1)"
else
  if fetch https://starship.rs/install.sh -o "$TMP_DIR/starship_install.sh" && \
     sh "$TMP_DIR/starship_install.sh" --yes; then
    log "Starship installed: $(starship --version | head -n 1)"
  else
    err "Starship install failed – skipping."
    SKIPPED+=("starship")
  fi
fi

# ═════════════════════════════════════════════════════════════
#  6. FASTFETCH (.deb release → PPA fallback)
# ═════════════════════════════════════════════════════════════
section "Installing fastfetch"
if command -v fastfetch &>/dev/null; then
  warn "fastfetch already installed: $(fastfetch --version 2>/dev/null | head -n 1)"
else
  FF_URL="$(github_latest_asset_url "fastfetch-cli/fastfetch" "fastfetch-linux-${DEB_ARCH}\.deb$")"
  if [ -n "$FF_URL" ] && fetch "$FF_URL" -o "$TMP_DIR/fastfetch.deb" && \
     chmod 0644 "$TMP_DIR/fastfetch.deb" && \
     apt_install "$TMP_DIR/fastfetch.deb"; then
    log "fastfetch installed: $(fastfetch --version | head -n 1)"
  else
    warn "GitHub .deb install failed – trying PPA fallback..."
    if ! command -v add-apt-repository &>/dev/null; then
      apt_install software-properties-common || true
    fi
    if command -v add-apt-repository &>/dev/null && \
       DEBIAN_FRONTEND=noninteractive run_sudo add-apt-repository -y ppa:zhangsongcui3371/fastfetch && \
       DEBIAN_FRONTEND=noninteractive run_sudo apt-get update -qq && \
       apt_install fastfetch; then
      log "fastfetch installed via PPA: $(fastfetch --version | head -n 1)"
    else
      err "fastfetch install failed – skipping."
      SKIPPED+=("fastfetch")
    fi
  fi
fi

# ═════════════════════════════════════════════════════════════
#  7. ZOXIDE (apt already attempted; fallback to official script)
# ═════════════════════════════════════════════════════════════
section "Checking zoxide"
if command -v zoxide &>/dev/null; then
  warn "zoxide already installed: $(zoxide --version)"
else
  log "Installing zoxide via official install script..."
  if fetch https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh -o "$TMP_DIR/zoxide_install.sh" && \
     sh "$TMP_DIR/zoxide_install.sh"; then
    log "zoxide installed: $(zoxide --version)"
  elif cargo_install_fallback zoxide zoxide; then
    :
  else
    err "zoxide install failed – skipping."
    SKIPPED+=("zoxide")
  fi
fi

# ═════════════════════════════════════════════════════════════
#  8. YAZI (prebuilt release → cargo fallback)
# ═════════════════════════════════════════════════════════════
section "Installing yazi"
if command -v yazi &>/dev/null; then
  warn "yazi already installed: $(yazi --version | head -n 1)"
else
  INSTALLED_YAZI=false
  if [ "$FROM_SOURCE" = false ]; then
    YAZI_URL="$(github_latest_asset_url "sxyazi/yazi" "yazi-${ARCH_TRIPLE}-unknown-linux-gnu\.zip$")"
    [ -z "$YAZI_URL" ] && YAZI_URL="$(github_latest_asset_url "sxyazi/yazi" "yazi-${ARCH_TRIPLE}-unknown-linux-musl\.zip$")"
    if [ -n "$YAZI_URL" ] && fetch "$YAZI_URL" -o "$TMP_DIR/yazi.zip"; then
      mkdir -p "$TMP_DIR/yazi_extract"
      if unzip -qo "$TMP_DIR/yazi.zip" -d "$TMP_DIR/yazi_extract"; then
        YAZI_BIN="$(find "$TMP_DIR/yazi_extract" -type f -name yazi | head -n 1)"
        YA_BIN="$(find "$TMP_DIR/yazi_extract" -type f -name ya | head -n 1)"
        if [ -n "$YAZI_BIN" ]; then
          install_bin_to_usr_local "$YAZI_BIN" yazi
          [ -n "$YA_BIN" ] && install_bin_to_usr_local "$YA_BIN" ya
          log "yazi installed: $(yazi --version | head -n 1)"
          INSTALLED_YAZI=true
        fi
      fi
    fi
  fi

  if [ "$INSTALLED_YAZI" = false ]; then
    if [ "$CARGO_OK" = true ]; then
      log "Installing yazi via cargo (yazi-fm, yazi-cli)..."
      if cargo install --locked yazi-fm yazi-cli &>"$TMP_DIR/cargo_yazi.log"; then
        log "yazi installed via cargo."
      else
        err "yazi install failed – see $TMP_DIR/cargo_yazi.log"
        SKIPPED+=("yazi")
      fi
    else
      err "yazi install failed (prebuilt unavailable and cargo disabled)."
      SKIPPED+=("yazi")
    fi
  fi
fi

# ═════════════════════════════════════════════════════════════
#  9. EZA, STYLUA, SELENE (prebuilt releases → cargo fallback)
# ═════════════════════════════════════════════════════════════
section "Installing eza, stylua, selene"

# ── eza ──
if command -v eza &>/dev/null; then
  warn "eza already installed: $(eza --version | head -n 1)"
else
  INSTALLED_EZA=false
  if [ "$FROM_SOURCE" = false ]; then
    EZA_URL="$(github_latest_asset_url "eza-community/eza" "eza_${ARCH_TRIPLE}-unknown-linux-gnu\.tar\.gz$")"
    [ -z "$EZA_URL" ] && EZA_URL="$(github_latest_asset_url "eza-community/eza" "eza_${ARCH_TRIPLE}-unknown-linux-musl\.tar\.gz$")"
    if [ -n "$EZA_URL" ] && fetch "$EZA_URL" -o "$TMP_DIR/eza.tar.gz"; then
      mkdir -p "$TMP_DIR/eza_extract"
      if tar -xzf "$TMP_DIR/eza.tar.gz" -C "$TMP_DIR/eza_extract"; then
        EZA_BIN="$(find "$TMP_DIR/eza_extract" -type f -name eza | head -n 1)"
        if [ -n "$EZA_BIN" ]; then
          install_bin_to_usr_local "$EZA_BIN" eza
          log "eza installed: $(eza --version | head -n 1)"
          INSTALLED_EZA=true
        fi
      fi
    fi
  fi
  if [ "$INSTALLED_EZA" = false ] && ! cargo_install_fallback eza eza; then
    err "eza install failed – skipping."
    SKIPPED+=("eza")
  fi
fi

# ── stylua ──
if command -v stylua &>/dev/null; then
  warn "stylua already installed: $(stylua --version)"
else
  INSTALLED_STYLUA=false
  if [ "$FROM_SOURCE" = false ]; then
    STYLUA_URL="$(github_latest_asset_url "JohnnyMorganz/StyLua" "stylua-linux-${ARCH_TRIPLE}\.zip$")"
    if [ -n "$STYLUA_URL" ] && fetch "$STYLUA_URL" -o "$TMP_DIR/stylua.zip"; then
      mkdir -p "$TMP_DIR/stylua_extract"
      if unzip -qo "$TMP_DIR/stylua.zip" -d "$TMP_DIR/stylua_extract"; then
        STYLUA_BIN="$(find "$TMP_DIR/stylua_extract" -type f -name stylua | head -n 1)"
        if [ -n "$STYLUA_BIN" ]; then
          install_bin_to_usr_local "$STYLUA_BIN" stylua
          log "stylua installed: $(stylua --version)"
          INSTALLED_STYLUA=true
        fi
      fi
    fi
  fi
  if [ "$INSTALLED_STYLUA" = false ] && ! cargo_install_fallback stylua stylua; then
    err "stylua install failed – skipping."
    SKIPPED+=("stylua")
  fi
fi

# ── selene ──
if command -v selene &>/dev/null; then
  warn "selene already installed: $(selene --version)"
else
  INSTALLED_SELENE=false
  if [ "$FROM_SOURCE" = false ]; then
    if [ "$ARCH_TRIPLE" = "x86_64" ]; then
      SELENE_PATTERN="selene-.*-linux(-x86_64)?\.zip$"
    else
      SELENE_PATTERN="selene-.*-linux-${ARCH_TRIPLE}\.zip$"
    fi
    SELENE_URL="$(github_latest_asset_url "Kampfkarren/selene" "$SELENE_PATTERN")"
    if [ -n "$SELENE_URL" ] && fetch "$SELENE_URL" -o "$TMP_DIR/selene.zip"; then
      mkdir -p "$TMP_DIR/selene_extract"
      if unzip -qo "$TMP_DIR/selene.zip" -d "$TMP_DIR/selene_extract"; then
        SELENE_BIN="$(find "$TMP_DIR/selene_extract" -type f -name selene | head -n 1)"
        if [ -n "$SELENE_BIN" ]; then
          install_bin_to_usr_local "$SELENE_BIN" selene
          log "selene installed: $(selene --version)"
          INSTALLED_SELENE=true
        fi
      fi
    fi
  fi
  if [ "$INSTALLED_SELENE" = false ] && ! cargo_install_fallback selene selene; then
    err "selene install failed – skipping."
    SKIPPED+=("selene")
  fi
fi

# ── Ubuntu 24.04 fzf integration helper (~/.fzf.zsh is sourced by repo .zshrc) ──
if [ ! -f "$HOME/.fzf.zsh" ] && [ -d /usr/share/doc/fzf/examples ]; then
  cat > "$HOME/.fzf.zsh" <<'EOF'
# Generated by configs/install.sh for Ubuntu fzf apt package
[ -f /usr/share/doc/fzf/examples/key-bindings.zsh ] && source /usr/share/doc/fzf/examples/key-bindings.zsh
[ -f /usr/share/doc/fzf/examples/completion.zsh ]   && source /usr/share/doc/fzf/examples/completion.zsh
EOF
  log "Created ~/.fzf.zsh for Ubuntu fzf keybindings & completion."
fi

# ═════════════════════════════════════════════════════════════
#  10. CONFIG DEPLOYMENT
# ═════════════════════════════════════════════════════════════
section "Config deployment"

APPLY_CONFIGS=false
if [ "$SKIP_CONFIGS" = true ]; then
  warn "Config deployment skipped (--skip-configs)."
elif [ "$AUTO_YES" = true ]; then
  APPLY_CONFIGS=true
elif [ ! -t 0 ]; then
  warn "Non-interactive stdin detected without -y/--yes – skipping config deployment."
  warn "Re-run with 'bash install.sh -y' (or '--server -y') to apply configs automatically."
else
  echo -e "${CYAN}The following configs will be copied/symlinked into place:${NC}"
  echo ""
  echo "  .zshrc              → ~/.zshrc                (copied)"
  echo "  nvim/               → ~/.config/nvim          (symlinked)"
  echo "  starship/           → ~/.config/starship      (symlinked)"
  echo "  fastfetch/          → ~/.config/fastfetch     (symlinked)"
  if [ "$SERVER_MODE" = false ]; then
    echo "  kitty/              → ~/.config/kitty         (symlinked)"
    echo "  alacritty/          → ~/.config/alacritty     (symlinked)"
  else
    echo "  (skipping kitty & alacritty in --server mode)"
  fi
  echo ""
  echo -e "${YELLOW}Existing files/dirs will be backed up automatically (*.bak.<timestamp>).${NC}"
  echo ""
  read -rp "Apply configs? [y/N] " REPLY
  echo ""
  if [[ "${REPLY,,}" =~ ^y(es)?$ ]]; then
    APPLY_CONFIGS=true
  fi
fi

ZSHRC_DEPLOYED=false
if [ "$APPLY_CONFIGS" = true ]; then
  if [ -f "${REPO_DIR}/.zshrc" ]; then
    if safe_copy "${REPO_DIR}/.zshrc" "$HOME/.zshrc"; then
      ZSHRC_DEPLOYED=true
    fi
  else
    warn "No .zshrc found in repo root (${REPO_DIR}/.zshrc) – skipping."
    SKIPPED+=("config: .zshrc (not found in repo)")
  fi

  SYMLINK_PAIRS=(
    "${REPO_DIR}/nvim|$HOME/.config/nvim"
    "${REPO_DIR}/starship|$HOME/.config/starship"
    "${REPO_DIR}/fastfetch|$HOME/.config/fastfetch"
  )
  if [ "$SERVER_MODE" = false ]; then
    SYMLINK_PAIRS+=(
      "${REPO_DIR}/kitty|$HOME/.config/kitty"
      "${REPO_DIR}/alacritty|$HOME/.config/alacritty"
    )
  fi

  for pair in "${SYMLINK_PAIRS[@]}"; do
    src="${pair%%|*}"
    dest="${pair##*|}"
    if ! safe_symlink "$src" "$dest"; then
      err "Failed to symlink $dest – skipping."
      SKIPPED+=("config: $(basename "$dest")")
    fi
  done

  echo ""
  echo -e "${CYAN}Config summary:${NC}"
  [ -f "$HOME/.zshrc" ]               && echo "  ~/.zshrc                 (copied)"
  [ -L "$HOME/.config/nvim" ]         && echo "  ~/.config/nvim           → $(readlink "$HOME/.config/nvim")"
  [ -L "$HOME/.config/starship" ]     && echo "  ~/.config/starship       → $(readlink "$HOME/.config/starship")"
  [ -L "$HOME/.config/fastfetch" ]    && echo "  ~/.config/fastfetch      → $(readlink "$HOME/.config/fastfetch")"
  [ -L "$HOME/.config/kitty" ]        && echo "  ~/.config/kitty          → $(readlink "$HOME/.config/kitty")"
  [ -L "$HOME/.config/alacritty" ]    && echo "  ~/.config/alacritty      → $(readlink "$HOME/.config/alacritty")"
else
  if [ "$SKIP_CONFIGS" = false ]; then
    warn "Config deployment skipped. Re-run with -y to apply configs later."
  fi
  # Only append minimal hooks if the user kept their existing ~/.zshrc
  if [ "$ZSHRC_DEPLOYED" = false ]; then
    section "Appending fallback shell hooks to existing ~/.zshrc"
    add_to_zshrc 'export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/nvim/bin:$PATH"'
    [ -f "$HOME/.cargo/env" ] && add_to_zshrc '. "$HOME/.cargo/env"'
    add_to_zshrc 'command -v zoxide >/dev/null && eval "$(zoxide init zsh)"'
    add_to_zshrc 'command -v starship >/dev/null && eval "$(starship init zsh)"'
    add_to_zshrc '[ -f ~/.fzf.zsh ] && source ~/.fzf.zsh'
  fi
fi

# ═════════════════════════════════════════════════════════════
#  DONE
# ═════════════════════════════════════════════════════════════
echo ""
echo -e "${GREEN}✓ Setup complete on Ubuntu ${VERSION_ID:-unknown} (${ARCH})!${NC}"
echo -e "${YELLOW}Start zsh now:  exec zsh  (or re-login for default shell change)${NC}"
echo ""
echo -e "${CYAN}Tool versions:${NC}"
printf "  %-14s %s\n" "zsh"         "$(zsh --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "zinit"       "$([ -d "$ZINIT_HOME" ] && echo 'present' || echo 'missing')"
printf "  %-14s %s\n" "eza"         "$(eza --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "zoxide"      "$(zoxide --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "starship"    "$(starship --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "nvim"        "$(nvim --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "stylua"      "$(stylua --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "selene"      "$(selene --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "fastfetch"   "$(fastfetch --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "yazi"        "$(yazi --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "fzf"         "$(fzf --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "ranger"      "$(ranger --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "ripgrep"     "$(rg --version 2>/dev/null | head -n 1 || echo 'not installed')"
printf "  %-14s %s\n" "fd"          "$(fd --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "bat"         "$(bat --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "tmux"        "$(tmux -V 2>/dev/null || echo 'not installed')"

if [ ${#SKIPPED[@]} -gt 0 ]; then
  echo ""
  echo -e "${YELLOW}⚠ The following steps were skipped due to errors:${NC}"
  for item in "${SKIPPED[@]}"; do
    echo -e "  ${RED}✗${NC} $item"
  done
  echo -e "${YELLOW}Re-run the script or install them manually.${NC}"
fi
