#!/usr/bin/env bash
# install.sh — lives at the root of ~/configs
# Run from inside the repo: cd ~/configs && bash install.sh
set -euo pipefail

# ═════════════════════════════════════════════════════════════
#  UBUNTU GUARD  – bail early if not Ubuntu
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

echo -e "\e[32m[+]\e[0m Confirmed Ubuntu ${VERSION_ID:-} – proceeding."

# ── Resolve repo root ─────────────────────────────────────────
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
err()     { echo -e "${RED}[-]${NC} $*" >&2; }
section() { echo -e "\n${BLUE}==>${NC} ${CYAN}$*${NC}\n"; }

# ── Idempotent ~/.zshrc line adder ────────────────────────────
add_to_zshrc() {
  local line="$1"
  if ! grep -qF "$line" "$HOME/.zshrc" 2>/dev/null; then
    echo "$line" >> "$HOME/.zshrc"
    log "Added to ~/.zshrc: $line"
  else
    warn "Already in ~/.zshrc: $line"
  fi
}

# ── Safe apt-get update (skip if stamp < 60 min old) ─────────
apt_update_if_stale() {
  if [ ! -f /var/lib/apt/periodic/update-success-stamp ] || \
     [ -n "$(find /var/lib/apt/periodic/update-success-stamp -mmin +60 2>/dev/null)" ]; then
    log "Running apt-get update..."
    sudo apt-get update -qq
  else
    warn "apt cache is fresh – skipping update."
  fi
}

# ── Install apt packages only if missing ─────────────────────
apt_install_if_missing() {
  local pkg="$1"
  local bin="${2:-$1}"   # optional binary name to check; defaults to pkg name
  if command -v "$bin" &>/dev/null; then
    warn "$bin already installed – skipping."
  else
    sudo apt-get install -y "$pkg"
    log "$pkg installed."
  fi
}

# ── Safe symlink: backs up existing before linking ───────────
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
#  APT UPDATE (once, shared by all apt installs below)
# ═════════════════════════════════════════════════════════════
apt_update_if_stale

# ═════════════════════════════════════════════════════════════
#  INSTALL PHASE
# ═════════════════════════════════════════════════════════════

# ─── 1. ZSH ──────────────────────────────────────────────────
section "Installing zsh"
apt_install_if_missing zsh zsh

# ─── 2. OH-MY-ZSH ────────────────────────────────────────────
section "Installing Oh My Zsh"
if [ -d "$HOME/.oh-my-zsh" ]; then
  warn "Oh My Zsh already present – skipping."
else
  RUNZSH=no CHSH=no sh -c \
    "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"
  log "Oh My Zsh installed."
fi

# ─── 3. DEFAULT SHELL → ZSH ──────────────────────────────────
section "Setting default shell to zsh"
ZSH_PATH="$(which zsh)"
if [ "$SHELL" = "$ZSH_PATH" ]; then
  warn "Default shell is already zsh."
else
  chsh -s "$ZSH_PATH"
  log "Default shell changed to $ZSH_PATH (takes effect on next login)."
fi

# ─── 4. CARGO ────────────────────────────────────────────────
section "Checking for Cargo / Rust"
if ! command -v cargo &>/dev/null; then
  warn "cargo not found – installing via rustup..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path
  # shellcheck source=/dev/null
  source "$HOME/.cargo/env"
  log "Cargo installed: $(cargo --version)"
else
  # shellcheck source=/dev/null
  source "$HOME/.cargo/env" 2>/dev/null || true
  log "Cargo already present: $(cargo --version)"
fi

# ─── 5. CARGO TOOLS (parallel, idempotent) ───────────────────
section "Installing cargo tools in parallel (eza, zoxide, stylua, selene)"

declare -a PIDS=()
declare -a BINS=()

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

FAILED=0
for i in "${!PIDS[@]}"; do
  if wait "${PIDS[$i]}"; then
    log "${BINS[$i]} installed."
  else
    err "${BINS[$i]} install FAILED – see /tmp/cargo_${BINS[$i]}.log"
    FAILED=1
  fi
done
[ "$FAILED" -eq 0 ] || { err "One or more cargo installs failed."; exit 1; }

# ─── 6. STARSHIP ─────────────────────────────────────────────
section "Installing Starship prompt"
if command -v starship &>/dev/null; then
  warn "Starship already installed: $(starship --version)"
else
  curl -sS https://starship.rs/install.sh | sh -s -- --yes
  log "Starship installed: $(starship --version)"
fi

# ─── 7. NEOVIM ───────────────────────────────────────────────
section "Installing Neovim"
if [ -x /opt/nvim/bin/nvim ]; then
  warn "Neovim already at /opt/nvim: $(/opt/nvim/bin/nvim --version | head -1)"
else
  NVIM_TAR="nvim-linux-x86_64.tar.gz"
  curl -LO "https://github.com/neovim/neovim/releases/latest/download/${NVIM_TAR}"
  ls -lh "${NVIM_TAR}"
  tar xzf "${NVIM_TAR}"
  sudo rm -rf /opt/nvim
  sudo mv nvim-linux-x86_64 /opt/nvim
  rm -f "${NVIM_TAR}"
  log "Neovim installed: $(/opt/nvim/bin/nvim --version | head -1)"
fi

NVIM_PATH_LINE='export PATH="/opt/nvim/bin:$PATH"'
add_to_zshrc "${NVIM_PATH_LINE}"
export PATH="/opt/nvim/bin:$PATH"

# ─── 8. FASTFETCH ────────────────────────────────────────────
section "Installing fastfetch"
apt_install_if_missing fastfetch fastfetch

# ─── 9. YAZI ─────────────────────────────────────────────────
section "Installing yazi"
apt_install_if_missing yazi yazi

# ─── 10. FZF ─────────────────────────────────────────────────
section "Installing fzf"
apt_install_if_missing fzf fzf

# ─── 11. RANGER ──────────────────────────────────────────────
section "Installing ranger"
apt_install_if_missing ranger ranger

# ─── ZSHRC HOOKS ─────────────────────────────────────────────
section "Appending shell init hooks to ~/.zshrc"
add_to_zshrc '. "$HOME/.cargo/env"'
add_to_zshrc 'eval "$(zoxide init zsh)"'
add_to_zshrc 'eval "$(starship init zsh)"'
# fzf shell integration (key bindings + completion)
add_to_zshrc '[ -f /usr/share/doc/fzf/examples/key-bindings.zsh ] && source /usr/share/doc/fzf/examples/key-bindings.zsh'
add_to_zshrc '[ -f /usr/share/doc/fzf/examples/completion.zsh ]   && source /usr/share/doc/fzf/examples/completion.zsh'

# ═════════════════════════════════════════════════════════════
#  CONFIG PHASE  – prompt user before symlinking
# ═════════════════════════════════════════════════════════════
section "Config deployment"
echo -e "${CYAN}The following configs will be symlinked from this repo into ~/.config:${NC}"
echo ""
echo "  nvim/                    → ~/.config/nvim"
echo "  starship/starship.toml   → ~/.config/starship.toml"
echo "  fastfetch/               → ~/.config/fastfetch"
echo "  kitty/                   → ~/.config/kitty"
echo "  alacritty/               → ~/.config/alacritty"
echo ""
echo -e "${YELLOW}Existing files/dirs will be backed up automatically (*.bak.<timestamp>).${NC}"
echo ""
read -rp "Apply configs? [y/N] " REPLY
echo ""

if [[ "${REPLY,,}" =~ ^y(es)?$ ]]; then

  safe_symlink "${REPO_DIR}/nvim"                      "$HOME/.config/nvim"
  safe_symlink "${REPO_DIR}/starship/starship.toml"    "$HOME/.config/starship.toml"
  safe_symlink "${REPO_DIR}/fastfetch"                 "$HOME/.config/fastfetch"
  safe_symlink "${REPO_DIR}/kitty"                     "$HOME/.config/kitty"
  safe_symlink "${REPO_DIR}/alacritty"                 "$HOME/.config/alacritty"

  log "All configs symlinked."
  echo ""
  echo -e "${CYAN}Symlink summary:${NC}"
  for dest in \
    "$HOME/.config/nvim" \
    "$HOME/.config/starship.toml" \
    "$HOME/.config/fastfetch" \
    "$HOME/.config/kitty" \
    "$HOME/.config/alacritty"; do
    [ -L "$dest" ] && echo "  $dest → $(readlink "$dest")"
  done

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
printf "  %-12s %s\n" "zsh"       "$(zsh --version 2>/dev/null)"
printf "  %-12s %s\n" "ohmyzsh"   "$([ -d ~/.oh-my-zsh ] && echo 'present' || echo 'missing')"
printf "  %-12s %s\n" "eza"       "$(eza --version 2>/dev/null | head -1 || echo 'restart shell')"
printf "  %-12s %s\n" "zoxide"    "$(zoxide --version 2>/dev/null || echo 'restart shell')"
printf "  %-12s %s\n" "starship"  "$(starship --version 2>/dev/null || echo 'restart shell')"
printf "  %-12s %s\n" "nvim"      "$(/opt/nvim/bin/nvim --version 2>/dev/null | head -1)"
printf "  %-12s %s\n" "stylua"    "$(stylua --version 2>/dev/null || echo 'restart shell')"
printf "  %-12s %s\n" "selene"    "$(selene --version 2>/dev/null || echo 'restart shell')"
printf "  %-12s %s\n" "fastfetch" "$(fastfetch --version 2>/dev/null | head -1 || echo 'not available')"
printf "  %-12s %s\n" "yazi"      "$(yazi --version 2>/dev/null | head -1 || echo 'not available')"
printf "  %-12s %s\n" "fzf"       "$(fzf --version 2>/dev/null || echo 'not available')"
printf "  %-12s %s\n" "ranger"    "$(ranger --version 2>/dev/null | head -1 || echo 'not available')"
