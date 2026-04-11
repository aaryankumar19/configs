#!/usr/bin/env bash
# install.sh — lives at the root of ~/configs
# Run from inside the repo: cd ~/configs && bash install.sh
set -uo pipefail
# NOTE: 'e' intentionally omitted — failures are handled per-step

# ═════════════════════════════════════════════════════════════
#  UBUNTU GUARD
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

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Colors ────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log()     { echo -e "${GREEN}[+]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
err()     { echo -e "${RED}[-]${NC} $*"; }
section() { echo -e "\n${BLUE}==>${NC} ${CYAN}$*${NC}\n"; }

SKIPPED=()

add_to_zshrc() {
  local line="$1"
  if ! grep -qF "$line" "$HOME/.zshrc" 2>/dev/null; then
    echo "$line" >> "$HOME/.zshrc"
    log "Added to ~/.zshrc: $line"
  else
    warn "Already in ~/.zshrc: $line"
  fi
}

apt_update_if_stale() {
  if [ ! -f /var/lib/apt/periodic/update-success-stamp ] || \
     [ -n "$(find /var/lib/apt/periodic/update-success-stamp -mmin +60 2>/dev/null)" ]; then
    log "Running apt-get update..."
    sudo apt-get update -qq || warn "apt-get update failed – continuing anyway."
  else
    warn "apt cache is fresh – skipping update."
  fi
}

apt_install_if_missing() {
  local pkg="$1"
  local bin="${2:-$1}"
  if command -v "$bin" &>/dev/null; then
    warn "$bin already installed – skipping."
  else
    if sudo apt-get install -y "$pkg"; then
      log "$pkg installed."
    else
      err "$pkg failed to install via apt – skipping."
      SKIPPED+=("$pkg (apt)")
    fi
  fi
}

# safe_copy: backs up destination if it exists, then copies src → dest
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
    cp -a "$dest" "$backup"
    rm -f "$dest"
  fi

  cp "$src" "$dest"
  log "Copied: $src → $dest"
}

# safe_symlink: backs up destination if it exists, then symlinks src → dest
safe_symlink() {
  local src="$1"
  local dest="$2"
  mkdir -p "$(dirname "$dest")"
  if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$src" ]; then
    warn "Symlink already correct: $dest → $src"
    return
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
#  APT UPDATE (once upfront)
# ═════════════════════════════════════════════════════════════
apt_update_if_stale

# ─── 1. ZSH ──────────────────────────────────────────────────
section "Installing zsh"
apt_install_if_missing zsh zsh

# ─── 2. BUILD-ESSENTIAL (required by cargo to compile crates) ─
section "Installing build-essential (C linker for cargo)"
if dpkg -s build-essential &>/dev/null 2>&1; then
  warn "build-essential already installed – skipping."
else
  if sudo apt-get install -y build-essential; then
    log "build-essential installed."
  else
    err "build-essential install failed – cargo tool compilation may fail."
    SKIPPED+=("build-essential")
  fi
fi

# ─── 3. OH-MY-ZSH ────────────────────────────────────────────
section "Installing Oh My Zsh"
if [ -d "$HOME/.oh-my-zsh" ]; then
  warn "Oh My Zsh already present – skipping."
else
  if RUNZSH=no CHSH=no sh -c \
      "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"; then
    log "Oh My Zsh installed."
  else
    err "Oh My Zsh install failed – skipping."
    SKIPPED+=("oh-my-zsh")
  fi
fi

# ─── 4. DEFAULT SHELL → ZSH ──────────────────────────────────
section "Setting default shell to zsh"
if command -v zsh &>/dev/null; then
  ZSH_PATH="$(which zsh)"
  if [ "$SHELL" = "$ZSH_PATH" ]; then
    warn "Default shell is already zsh."
  else
    if chsh -s "$ZSH_PATH"; then
      log "Default shell changed to $ZSH_PATH (takes effect on next login)."
    else
      err "chsh failed – skipping shell switch."
      SKIPPED+=("chsh to zsh")
    fi
  fi
else
  err "zsh not found – skipping shell switch."
  SKIPPED+=("chsh to zsh")
fi

# ─── 5. CARGO ────────────────────────────────────────────────
section "Checking for Cargo / Rust"
CARGO_OK=false
if ! command -v cargo &>/dev/null; then
  warn "cargo not found – installing via rustup..."
  if curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path; then
    # shellcheck source=/dev/null
    source "$HOME/.cargo/env"
    log "Cargo installed: $(cargo --version)"
    CARGO_OK=true
  else
    err "rustup install failed – all cargo tools will be skipped."
    SKIPPED+=("cargo/rustup" "eza" "zoxide" "stylua" "selene")
  fi
else
  # shellcheck source=/dev/null
  source "$HOME/.cargo/env" 2>/dev/null || true
  log "Cargo already present: $(cargo --version)"
  CARGO_OK=true
fi

# ─── 6. CARGO TOOLS (parallel, idempotent) ───────────────────
section "Installing cargo tools in parallel (eza, zoxide, stylua, selene)"

declare -a PIDS=()
declare -a BINS=()

if [ "$CARGO_OK" = true ]; then
  for pair in "eza:eza" "zoxide:zoxide" "stylua:stylua" "selene:selene"; do
    bin="${pair%%:*}"
    crate="${pair##*:}"
    if command -v "$bin" &>/dev/null; then
      warn "$bin already installed – skipping."
    else
      log "Queuing $crate..."
      cargo install --locked "$crate" &>"/tmp/cargo_${bin}.log" &
      PIDS+=($!)
      BINS+=("$bin")
    fi
  done

  for i in "${!PIDS[@]}"; do
    if wait "${PIDS[$i]}"; then
      log "${BINS[$i]} installed."
    else
      err "${BINS[$i]} install failed – see /tmp/cargo_${BINS[$i]}.log"
      SKIPPED+=("${BINS[$i]} (cargo)")
    fi
  done
else
  warn "Skipping all cargo tools (cargo unavailable)."
fi

# ─── 7. STARSHIP ─────────────────────────────────────────────
section "Installing Starship prompt"
if command -v starship &>/dev/null; then
  warn "Starship already installed: $(starship --version)"
else
  if curl -sS https://starship.rs/install.sh | sh -s -- --yes; then
    log "Starship installed: $(starship --version)"
  else
    err "Starship install failed – skipping."
    SKIPPED+=("starship")
  fi
fi

# ─── 8. NEOVIM ───────────────────────────────────────────────
section "Installing Neovim"
if [ -x /opt/nvim/bin/nvim ]; then
  warn "Neovim already at /opt/nvim: $(/opt/nvim/bin/nvim --version | head -1)"
else
  NVIM_TAR="nvim-linux-x86_64.tar.gz"
  if curl -LO "https://github.com/neovim/neovim/releases/latest/download/${NVIM_TAR}"; then
    ls -lh "${NVIM_TAR}"
    tar xzf "${NVIM_TAR}"
    sudo rm -rf /opt/nvim
    sudo mv nvim-linux-x86_64 /opt/nvim
    rm -f "${NVIM_TAR}"
    log "Neovim installed: $(/opt/nvim/bin/nvim --version | head -1)"
  else
    err "Neovim download failed – skipping."
    SKIPPED+=("neovim")
  fi
fi

NVIM_PATH_LINE='export PATH="/opt/nvim/bin:$PATH"'
add_to_zshrc "${NVIM_PATH_LINE}"
export PATH="/opt/nvim/bin:$PATH"

# ─── 9. FASTFETCH (PPA → apt) ────────────────────────────────
section "Installing fastfetch"
if command -v fastfetch &>/dev/null; then
  warn "fastfetch already installed: $(fastfetch --version 2>/dev/null | head -1)"
else
  log "Adding fastfetch PPA (ppa:zhangsongcui3371/fastfetch)..."
  if sudo add-apt-repository -y ppa:zhangsongcui3371/fastfetch && \
     sudo apt-get update -qq && \
     sudo apt-get install -y fastfetch; then
    log "fastfetch installed: $(fastfetch --version | head -1)"
  else
    err "fastfetch install failed – skipping."
    SKIPPED+=("fastfetch")
  fi
fi

# ─── 10. YAZI ────────────────────────────────────────────────
section "Installing yazi"
apt_install_if_missing yazi yazi

# ─── 11. FZF ─────────────────────────────────────────────────
section "Installing fzf"
apt_install_if_missing fzf fzf

# ─── 12. RANGER ──────────────────────────────────────────────
section "Installing ranger"
apt_install_if_missing ranger ranger

# ─── ZSHRC HOOKS ─────────────────────────────────────────────
section "Appending shell init hooks to ~/.zshrc"
add_to_zshrc '. "$HOME/.cargo/env"'
add_to_zshrc 'eval "$(zoxide init zsh)"'
add_to_zshrc 'eval "$(starship init zsh)"'
add_to_zshrc '[ -f /usr/share/doc/fzf/examples/key-bindings.zsh ] && source /usr/share/doc/fzf/examples/key-bindings.zsh'
add_to_zshrc '[ -f /usr/share/doc/fzf/examples/completion.zsh ]   && source /usr/share/doc/fzf/examples/completion.zsh'

# ═════════════════════════════════════════════════════════════
#  CONFIG PHASE
# ═════════════════════════════════════════════════════════════
section "Config deployment"
echo -e "${CYAN}The following configs will be copied/symlinked into place:${NC}"
echo ""
echo "  .zshrc                   → ~/.zshrc          (copied)"
echo "  nvim/                    → ~/.config/nvim     (symlinked)"
echo "  starship/starship.toml   → ~/.config/starship.toml (symlinked)"
echo "  fastfetch/               → ~/.config/fastfetch (symlinked)"
echo "  kitty/                   → ~/.config/kitty    (symlinked)"
echo "  alacritty/               → ~/.config/alacritty (symlinked)"
echo ""
echo -e "${YELLOW}Existing files/dirs will be backed up automatically (*.bak.<timestamp>).${NC}"
echo ""
read -rp "Apply configs? [y/N] " REPLY
echo ""

if [[ "${REPLY,,}" =~ ^y(es)?$ ]]; then

  # ── .zshrc: copy directly (not symlinked) ────────────────
  if [ -f "${REPO_DIR}/.zshrc" ]; then
    safe_copy "${REPO_DIR}/.zshrc" "$HOME/.zshrc"
  else
    warn "No .zshrc found in repo root (${REPO_DIR}/.zshrc) – skipping."
    SKIPPED+=("config: .zshrc (not found in repo)")
  fi

  # ── ~/.config entries: symlinked ─────────────────────────
  for pair in \
    "${REPO_DIR}/nvim:$HOME/.config/nvim" \
    "${REPO_DIR}/starship/starship.toml:$HOME/.config/starship.toml" \
    "${REPO_DIR}/fastfetch:$HOME/.config/fastfetch" \
    "${REPO_DIR}/kitty:$HOME/.config/kitty" \
    "${REPO_DIR}/alacritty:$HOME/.config/alacritty"; do
    src="${pair%%:*}"
    dest="${pair##*:}"
    if ! safe_symlink "$src" "$dest"; then
      err "Failed to symlink $dest – skipping."
      SKIPPED+=("config: $(basename "$dest")")
    fi
  done

  echo ""
  echo -e "${CYAN}Config summary:${NC}"
  [ -f "$HOME/.zshrc" ]              && echo "  ~/.zshrc                 (copied)"
  [ -L "$HOME/.config/nvim" ]        && echo "  ~/.config/nvim           → $(readlink "$HOME/.config/nvim")"
  [ -L "$HOME/.config/starship.toml" ] && echo "  ~/.config/starship.toml  → $(readlink "$HOME/.config/starship.toml")"
  [ -L "$HOME/.config/fastfetch" ]   && echo "  ~/.config/fastfetch      → $(readlink "$HOME/.config/fastfetch")"
  [ -L "$HOME/.config/kitty" ]       && echo "  ~/.config/kitty          → $(readlink "$HOME/.config/kitty")"
  [ -L "$HOME/.config/alacritty" ]   && echo "  ~/.config/alacritty      → $(readlink "$HOME/.config/alacritty")"

else
  warn "Config deployment skipped. Re-run the script to apply configs later."
fi

# ═════════════════════════════════════════════════════════════
#  DONE
# ═════════════════════════════════════════════════════════════
echo ""
echo -e "${GREEN}✓ Setup complete on Ubuntu ${VERSION_ID}!${NC}"
echo -e "${YELLOW}Reload your shell:  source ~/.zshrc  (or open a new terminal / re-login for chsh)${NC}"
echo ""
echo -e "${CYAN}Tool versions:${NC}"
printf "  %-14s %s\n" "zsh"         "$(zsh --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "ohmyzsh"     "$([ -d ~/.oh-my-zsh ] && echo 'present' || echo 'missing')"
printf "  %-14s %s\n" "eza"         "$(eza --version 2>/dev/null | head -1 || echo 'not installed')"
printf "  %-14s %s\n" "zoxide"      "$(zoxide --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "starship"    "$(starship --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "nvim"        "$(/opt/nvim/bin/nvim --version 2>/dev/null | head -1 || echo 'not installed')"
printf "  %-14s %s\n" "stylua"      "$(stylua --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "selene"      "$(selene --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "fastfetch"   "$(fastfetch --version 2>/dev/null | head -1 || echo 'not installed')"
printf "  %-14s %s\n" "yazi"        "$(yazi --version 2>/dev/null | head -1 || echo 'not installed')"
printf "  %-14s %s\n" "fzf"         "$(fzf --version 2>/dev/null || echo 'not installed')"
printf "  %-14s %s\n" "ranger"      "$(ranger --version 2>/dev/null | head -1 || echo 'not installed')"

# ── Skipped steps summary ─────────────────────────────────────
if [ ${#SKIPPED[@]} -gt 0 ]; then
  echo ""
  echo -e "${YELLOW}⚠ The following steps were skipped due to errors:${NC}"
  for item in "${SKIPPED[@]}"; do
    echo -e "  ${RED}✗${NC} $item"
  done
  echo -e "${YELLOW}Re-run the script or install them manually.${NC}"
fi
