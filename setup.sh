#!/usr/bin/env bash
# ============================================================================
# swarmclaw — One-Command Bootstrap
# ============================================================================
#
# Usage:
#   curl -sSL https://raw.githubusercontent.com/<org>/swarmclaw/main/setup.sh | bash
#   — or —
#   ./setup.sh
#
# This script:
#   1. Checks for Elixir/Erlang (installs via asdf/mise if missing)
#   2. Copies .env.template → .env (preserving existing)
#   3. Installs hex + rebar + deps
#   4. Creates the SQLite database and runs migrations
#   5. Prints a ready-to-run command
#
set -euo pipefail

BOLD="\033[1m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
RED="\033[0;31m"
RESET="\033[0m"

info()  { printf "${GREEN}▸${RESET} %s\n" "$1"; }
warn()  { printf "${YELLOW}▸${RESET} %s\n" "$1"; }
fail()  { printf "${RED}✗${RESET} %s\n" "$1"; exit 1; }

# ---- 1. Prerequisites Check ------------------------------------------------

check_elixir() {
  if command -v elixir &>/dev/null; then
    local ver
    ver=$(elixir --version 2>/dev/null | head -1)
    info "Elixir found: $ver"
    return 0
  fi
  return 1
}

check_erlang() {
  if command -v erl &>/dev/null; then
    info "Erlang/OTP found"
    return 0
  fi
  return 1
}

install_with_mise() {
  if command -v mise &>/dev/null; then
    info "Installing Elixir + Erlang via mise..."
    mise install erlang@latest elixir@latest
    mise use --global erlang@latest elixir@latest
    return 0
  fi
  return 1
}

install_with_asdf() {
  if command -v asdf &>/dev/null; then
    info "Installing Elixir + Erlang via asdf..."
    asdf plugin add erlang 2>/dev/null || true
    asdf plugin add elixir 2>/dev/null || true
    asdf install erlang latest
    asdf install elixir latest
    asdf global erlang latest
    asdf global elixir latest
    return 0
  fi
  return 1
}

if ! check_elixir || ! check_erlang; then
  warn "Elixir/Erlang not found. Attempting auto-install..."
  if ! install_with_mise && ! install_with_asdf; then
    fail "Could not auto-install Elixir/Erlang. Install manually:
  macOS:  brew install elixir
  Ubuntu: sudo apt install elixir erlang-dev
  Any:    https://elixir-lang.org/install.html"
  fi
  check_elixir || fail "Elixir still not found after installation"
  check_erlang || fail "Erlang still not found after installation"
fi

# ---- 2. Environment File ---------------------------------------------------

cd "$(dirname "$0")"

if [ ! -f .env ]; then
  if [ -f .env.template ]; then
    cp .env.template .env
    info "Created .env from template — edit it with your API keys"
  else
    warn "No .env.template found, skipping .env creation"
  fi
else
  info ".env already exists — keeping it"
fi

# Source .env if it exists (makes vars available to mix)
if [ -f .env ]; then
  set -a
  # shellcheck source=/dev/null
  source .env
  set +a
fi

# ---- 3. Elixir Dependencies ------------------------------------------------

info "Installing Hex + Rebar (if needed)..."
mix local.hex --force --if-missing
mix local.rebar --force --if-missing

info "Fetching dependencies..."
mix deps.get

info "Compiling..."
mix compile

# ---- 4. Database Setup -----------------------------------------------------

info "Setting up database..."
mkdir -p data
mix ecto.create --quiet 2>/dev/null || true
mix ecto.migrate --quiet

# ---- 5. Done ---------------------------------------------------------------

printf "\n${BOLD}${GREEN}✓ swarmclaw is ready!${RESET}\n\n"
printf "  Edit ${BOLD}.env${RESET} with your API keys, then start:\n\n"
printf "    ${BOLD}source .env && iex -S mix${RESET}\n\n"
printf "  Or in production:\n\n"
printf "    ${BOLD}source .env && MIX_ENV=prod mix run --no-halt${RESET}\n\n"
printf "  Gateway will listen on ${BOLD}http://localhost:\${PORT:-4000}${RESET}\n\n"
