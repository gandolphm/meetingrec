#!/usr/bin/env bash
#
# install.sh — set up meetingrec on a Mac in one go.
#
#   curl -fsSL https://raw.githubusercontent.com/gandolphm/meetingrec/main/.engine/install.sh | bash
#   .engine/install.sh                # or run it from a clone
#   .engine/install.sh --update             # what `meetingrec update` runs after pulling
#
# Does the steps in .engine/docs/manual-install.md, then walks you through a
# test recording from the menu-bar button and checks it.
#
# Safe to re-run: every step checks whether it's already done and skips it, so
# if anything fails, fix it and run the same command again.
#
# Environment:
#   MEETINGREC_DIR    where to clone the repo when piped from curl, instead of asking
#                     (default ~/meetingrec)
#   NO_HAMMERSPOON=1  skip the menu-bar button (use the meetingrec command from Terminal)
#   AUDIOTEE_FROM_SOURCE=1  build audiotee yourself instead of downloading it
#   USE_HOMEBREW=1    use Homebrew's ffmpeg, whisper.cpp and Hammerspoon instead of
#                     meetingrec's pinned downloads. Remembered in config.sh, so
#                     updates keep doing it; USE_HOMEBREW=0 switches back.
#
set -uo pipefail

REPO_URL="https://github.com/gandolphm/meetingrec.git"
AUDIOTEE_URL="https://github.com/makeusabrew/audiotee.git"
# Prebuilt audiotee, ffmpeg and whisper-cli, made by .github/workflows/build-*.yml.
RELEASES="https://github.com/gandolphm/meetingrec/releases/download"
# Everything the installer downloads or builds lives in one folder, so
# `meetingrec uninstall` can remove it in one go and the home folder stays tidy.
DATA_DIR="$HOME/.local/share/meetingrec"
# ffmpeg, whisper-cli and audiotee go here, off the PATH, so someone who uses a
# fuller ffmpeg from Homebrew for other work keeps getting that one.
# meetingrec's own scripts look here first.
TOOLS_DIR="$DATA_DIR/bin"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.en.bin"
MODEL_FILE="$DATA_DIR/models/ggml-small.en.bin"
# What this installer added that wasn't there before, one "<what> <detail>" per
# line, so uninstall removes those and never something you already had.
RECORD="$DATA_DIR/install-record"
# From Hugging Face's X-Linked-ETag for that file. A truncated or swapped
# download fails here instead of later, mid-transcription.
MODEL_SHA256="c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d"
# Used when USE_HOMEBREW is on, and as a fallback on a Mac that already has it.
BREW="/opt/homebrew/bin/brew"

# Captured at top level: inside main, BASH_SOURCE no longer says whether we
# were run from a file or piped from curl.
SCRIPT_PATH="${BASH_SOURCE[0]:-}"

# --update: re-check every step after `meetingrec update` pulled new code, minus
# the parts that only make sense once (the test recording, the welcome text).
# --from-menu: the menu bar started the update and reloads itself afterwards, so
# Hammerspoon must not be restarted underneath it.
UPDATE="" FROM_MENU=""
for arg in "$@"; do
  case "$arg" in
    --update)    UPDATE=1 ;;
    --from-menu) FROM_MENU=1 ;;
  esac
done
# NO_HAMMERSPOON isn't saved anywhere, so an update infers it: no app, no menu bar.
[ -n "$UPDATE" ] && [ ! -d /Applications/Hammerspoon.app ] && [ ! -d "$HOME/Applications/Hammerspoon.app" ] \
  && NO_HAMMERSPOON=1

if [ -t 1 ]; then
  B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' N=$'\033[0m'
else
  B="" G="" Y="" R="" N=""
fi

step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
note() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }
die()  {
  printf '\n  %s✗ %s%s\n' "$R" "$*" "$N" >&2
  if [ -n "$UPDATE" ]; then
    printf '\n  Fix the problem above, then run the update again.\n' >&2
  else
    printf '\n  Fix the problem above, then run the same install command again.\n' >&2
  fi
  printf '  Steps that already finished will be skipped.\n' >&2
  exit 1
}

# Whether either zsh startup file already mentions something. Missing files are
# skipped: grep given a missing file reports an error even when the other matches.
in_shell_startup() {
  # grep reads both itself: with cat | grep, a missing file failed the pipe
  # (pipefail) even when the other one had the line.
  grep -qF -- "$1" "$HOME/.zprofile" "$HOME/.zshrc" 2>/dev/null
}

# Note something in the install record (see RECORD), once.
record() {
  mkdir -p "$DATA_DIR"
  grep -qxF "$*" "$RECORD" 2>/dev/null || printf '%s\n' "$*" >> "$RECORD"
}

# Add a line to a shell startup file unless it's already there.
add_line() {
  local file="$1" line="$2"
  touch "$file"
  grep -qxF "$line" "$file" || printf '\n%s\n' "$line" >> "$file"
}

# ---------------------------------------------------------------------------

check_mac() {
  step "Checking this Mac"
  [ "$(uname -s)" = "Darwin" ] || die "meetingrec only runs on macOS."
  # sysctl, not uname -m: a Terminal running under Rosetta reports x86_64.
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ] || die "meetingrec needs a Mac with Apple silicon (M1 or later)."
  local v major minor
  v="$(sw_vers -productVersion)"
  major="${v%%.*}"; minor="$(printf '%s' "$v" | cut -d. -f2)"; minor="${minor:-0}"
  if [ "$major" -lt 14 ] || { [ "$major" -eq 14 ] && [ "$minor" -lt 2 ]; }; then
    die "macOS $v is too old. System-audio capture needs macOS 14.2 or later."
  fi
  ok "macOS $v on Apple silicon"
}

install_clt() {
  step "Xcode Command Line Tools (git, python3)"
  if xcode-select -p >/dev/null 2>&1; then
    ok "already installed"
    return
  fi
  xcode-select --install >/dev/null 2>&1
  note "A window opened asking to install the command line developer tools."
  note "Click Install and agree. It takes around 5 minutes; this script waits for it."
  # Apple's install window stays open until the tools are in, so if it's gone and
  # they still aren't, it was cancelled or failed: stop rather than wait forever.
  # 20 s of grace, for the window to appear and for the tools to register after
  # Done. Matched by its path: process names are cut to 16 characters. An hour at
  # most, for a download that stalls.
  local app="Install Command Line Developer Tools.app/" waited=0 gone=0
  until xcode-select -p >/dev/null 2>&1; do
    sleep 5
    waited=$((waited + 5))
    if pgrep -f "$app" >/dev/null 2>&1; then gone=0; else gone=$((gone + 5)); fi
    if [ "$gone" -ge 20 ] && ! xcode-select -p >/dev/null 2>&1; then
      die "The command line developer tools weren't installed: Apple's install window was closed before they finished."
    fi
    if [ "$waited" -ge 3600 ]; then
      die "Still no command line developer tools after an hour. Check your internet connection, or install them from https://developer.apple.com/download/all/ (search for Command Line Tools)."
    fi
  done
  ok "installed"
}

# A pinned value from the repo's config.example.sh.
pin() {
  sed -n "s/^$1=\"\(.*\)\"/\1/p" "$REPO/.engine/config.example.sh"
}

# Download URL to DEST only if its SHA-256 matches, so a truncated or swapped
# file never replaces anything.
download_verified() {
  local url="$1" sha256="$2" dest="$3"
  curl -fsSL -o "$dest.part" "$url" || { rm -f "$dest.part"; return 1; }
  if [ "$(shasum -a 256 "$dest.part" | cut -d' ' -f1)" != "$sha256" ]; then
    rm -f "$dest.part"
    return 1
  fi
  mv "$dest.part" "$dest"
}

# install_tool NAME RELEASE-PATH SHA256 HOMEBREW-FORMULA
install_tool() {
  local name="$1" asset="$2" sha256="$3" formula="$4" dest="$TOOLS_DIR/$1"
  if [ -n "$sha256" ]; then
    if [ -x "$dest" ] && [ "$(shasum -a 256 "$dest" | cut -d' ' -f1)" = "$sha256" ]; then
      ok "$name already installed"
      return
    fi
    if download_verified "$RELEASES/$asset" "$sha256" "$dest" && chmod +x "$dest"; then
      ok "$name downloaded (verified)"
      return
    fi
    note "couldn't download a verified $name"
  fi
  # No prebuilt copy yet, or the download failed: Homebrew, if this Mac has it.
  if [ -x "$BREW" ]; then
    # A Homebrew ffmpeg already on this Mac may be older than 9.1, the version
    # that stopped losing microphone audio. Nobody chose it here (USE_HOMEBREW
    # is off), so say what it can cost and how to undo it.
    if [ "$name" = ffmpeg ] && [ -n "$sha256" ]; then
      note "using Homebrew's ffmpeg instead. If it's older than 9.1, then on a 44.1 or 48 kHz"
      note "microphone (a MacBook's own, AirPods on most calls) it can lose 7 to 11% of your"
      note "voice; stop tells you when it has. To update it: brew upgrade ffmpeg. Or run"
      note "this again when the download works: bash \"$REPO/.engine/install.sh\""
    fi
    brew_formula "$formula"
    return
  fi
  die "Couldn't download $name. Check your internet connection, then run this again."
}

# Whether to use Homebrew instead of the pinned downloads. USE_HOMEBREW given
# to this run is saved first, so later runs and updates keep the choice.
choose_tool_source() {
  local want=""
  case "${USE_HOMEBREW:-}" in
    1|on|yes|true)  want=on ;;
    0|off|no|false) want=off ;;
    "") ;;
    *) die "USE_HOMEBREW must be 1 (use Homebrew) or 0 (use meetingrec's downloads)." ;;
  esac
  # env -u: this script's own USE_HOMEBREW=1 would otherwise read as the saved value.
  if [ -n "$want" ]; then
    env -u USE_HOMEBREW "$REPO/.engine/bin/meetingrec" config set USE_HOMEBREW "$want" >/dev/null \
      || die "Couldn't save USE_HOMEBREW to your config."
  fi
  HOMEBREW_TOOLS="$(env -u USE_HOMEBREW "$REPO/.engine/bin/meetingrec" config get USE_HOMEBREW)"
}

# Homebrew itself, for USE_HOMEBREW. Its installer asks for a password, which a
# menu-bar update has no way to show.
need_brew() {
  if [ ! -x "$BREW" ]; then
    [ -t 0 ] || die "USE_HOMEBREW is on but Homebrew isn't installed. Run the install command in Terminal."
    note "Installing Homebrew. It will ask for your Mac password (typing shows nothing; that's normal)."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
      || die "Homebrew didn't install."
    [ -x "$BREW" ] || die "Homebrew finished but $BREW isn't there."
    ok "Homebrew installed"
  fi
  eval "$("$BREW" shellenv)"
  # What the Homebrew installer's "Next steps" ask you to do by hand, unless
  # it's done already (e.g. in .zshrc).
  in_shell_startup "brew shellenv" || add_line "$HOME/.zprofile" "eval \"\$($BREW shellenv)\""
}

brew_formula() {
  if "$BREW" list --formula "$1" >/dev/null 2>&1; then
    ok "using Homebrew's $1"
  else
    note "installing $1 with Homebrew (a few minutes)…"
    "$BREW" install --quiet "$1" || die "brew install $1 failed."
    record brew-formula "$1"
    ok "$1 installed with Homebrew"
  fi
}

install_tools() {
  step "ffmpeg and whisper.cpp"
  if [ "$HOMEBREW_TOOLS" = on ]; then
    note "USE_HOMEBREW is on: using Homebrew's versions"
    need_brew
    brew_formula ffmpeg
    brew_formula whisper-cpp
    # The scripts look in meetingrec's folder first, so its own copies would
    # still win. Remove just those two; nothing else of the user's.
    rm -f "$TOOLS_DIR/ffmpeg" "$TOOLS_DIR/whisper-cli"
    return
  fi
  mkdir -p "$TOOLS_DIR"
  install_tool ffmpeg "ffmpeg-$(pin FFMPEG_VERSION)-$(pin FFMPEG_BUILD)/ffmpeg" "$(pin FFMPEG_SHA256)" ffmpeg
  install_tool whisper-cli "whisper-cli-$(pin WHISPER_CPP_VERSION)/whisper-cli" \
    "$(pin WHISPER_CLI_SHA256)" whisper-cpp
}

# Hide Hammerspoon's own hammer icon; meetingrec's ○ is the only one it needs.
# Only right after installing Hammerspoon, before its first start: someone who
# had Hammerspoon already, or still has a config of their own, keeps the
# hammer. Updates find Hammerspoon installed and never get here, so a hammer
# turned back on stays on. Uninstall deletes the setting with the app.
hide_hammerspoon_icon() {
  local init="$HOME/.hammerspoon/init.lua"
  [ -f "$init" ] && ! grep -q '^-- MeetingRec menu bar' "$init" && return
  defaults write org.hammerspoon.Hammerspoon MJShowMenuIconKey -bool false
}

install_hammerspoon_app() {
  [ -n "${NO_HAMMERSPOON:-}" ] && return
  step "Hammerspoon (menu-bar button)"
  local dir
  for dir in /Applications "$HOME/Applications"; do
    if [ -d "$dir/Hammerspoon.app" ]; then
      ok "already installed"
      return
    fi
  done
  if [ "$HOMEBREW_TOOLS" = on ]; then
    need_brew
    "$BREW" install --quiet --cask hammerspoon || die "brew install --cask hammerspoon failed."
    record hammerspoon-app brew
    hide_hammerspoon_icon
    ok "installed with Homebrew"
    return
  fi
  # The zip Hammerspoon's developers publish: signed and notarised by Apple, and
  # it updates itself. Applications needs an administrator; anyone else gets
  # ~/Applications, which works the same.
  local version sha256 tmp dest=/Applications
  version="$(pin HAMMERSPOON_VERSION)"; sha256="$(pin HAMMERSPOON_SHA256)"
  [ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
  tmp="$(mktemp -d)"
  download_verified "https://github.com/Hammerspoon/hammerspoon/releases/download/$version/Hammerspoon-$version.zip" \
    "$sha256" "$tmp/Hammerspoon.zip" \
    || { rm -rf "$tmp"; die "Couldn't download Hammerspoon. Check your internet connection, then run this again."; }
  ditto -x -k "$tmp/Hammerspoon.zip" "$dest" || { rm -rf "$tmp"; die "Couldn't unpack Hammerspoon into $dest."; }
  rm -rf "$tmp"
  record hammerspoon-app "$dest/Hammerspoon.app"
  hide_hammerspoon_icon
  ok "installed in $dest"
}

# A folder as typed at a prompt, as an absolute path: ~ expanded, a relative
# path taken from the home folder, no trailing slash.
expand_folder() {
  local f="${1%/}"
  # shellcheck disable=SC2088  # a typed, literal "~" is matched on purpose
  case "$f" in
    "~")    f="$HOME" ;;
    "~/"*)  f="$HOME/${f#"~/"}" ;;
    /*)     ;;
    *)      f="$HOME/$f" ;;
  esac
  printf '%s\n' "$f"
}

# Where to clone meetingrec when piped from curl. MEETINGREC_DIR answers ahead
# of time; with no keyboard to answer with, the default is used.
choose_repo_dir() {
  local default="$HOME/meetingrec" link reply
  # Re-running after a finished install: offer the folder it's already in.
  link="$(readlink "$HOME/.local/bin/meetingrec" 2>/dev/null)"
  # The link is <folder>/.engine/bin/meetingrec.
  [ -n "$link" ] && [ -f "$link" ] && default="$(dirname "$(dirname "$(dirname "$link")")")"
  REPO="${MEETINGREC_DIR:-$default}"
  [ -n "${MEETINGREC_DIR:-}" ] && return
  [ -t 0 ] || return
  read -r -p "  Where should meetingrec go? Press Enter for ${default/#$HOME/~}, or type a folder: " reply
  [ -n "$reply" ] || return
  reply="$(expand_folder "$reply")"
  # These would break the menu-bar config, which has the path written into it.
  case "$reply" in
    *[\"\|\\\$\`]*) die "Pick a folder whose path has none of these characters: \" | \\ \$ \`" ;;
  esac
  # A folder that already holds other things, like ~/Projects: go inside it.
  if [ -d "$reply" ] && [ ! -f "$reply/.engine/bin/meetingrec" ] && [ -n "$(ls -A "$reply")" ]; then
    reply="$reply/meetingrec"
  fi
  REPO="$reply"
}

get_repo() {
  step "meetingrec"
  local here=""
  [ -n "$SCRIPT_PATH" ] && [ -f "$SCRIPT_PATH" ] && here="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
  # This script lives in <folder>/.engine/.
  if [ -n "$here" ] && [ -f "$here/bin/meetingrec" ]; then
    REPO="$(dirname "$here")"
    ok "using this copy: $REPO"
  else
    choose_repo_dir
    if [ -f "$REPO/.engine/bin/meetingrec" ]; then
      # Not pulled: re-running the installer never changes the code under you.
      ok "already downloaded: $REPO"
    elif [ -e "$REPO" ] && [ -n "$(ls -A "$REPO" 2>/dev/null)" ]; then
      die "$REPO already exists and isn't meetingrec. Move it, or pick another folder."
    else
      git clone --quiet "$REPO_URL" "$REPO" || die "Couldn't download meetingrec from $REPO_URL."
      ok "downloaded to $REPO"
    fi
  fi
  chmod +x "$REPO"/.engine/bin/*
}

# Older installs put audiotee in ~/bin, its source in ~/src and the model in
# ~/.whisper-models. Move them into DATA_DIR instead of downloading them again,
# and drop those folders if that leaves them empty.
move_old_downloads() {
  local cfg="$HOME/.config/meetingrec/config.sh" moved=0
  carry_over() {
    { [ -e "$1" ] && [ ! -e "$2" ]; } || return 0
    [ "$moved" -eq 1 ] || step "Moving downloads into ${DATA_DIR/#$HOME/~}"
    moved=1
    mkdir -p "$(dirname "$2")" && mv "$1" "$2" || die "Couldn't move $1 to $2."
    ok "${1/#$HOME/~} → ${2/#$HOME/~}"
    rmdir "$(dirname "$1")" 2>/dev/null
    return 0
  }
  carry_over "$HOME/.whisper-models/ggml-small.en.bin" "$MODEL_FILE"
  carry_over "$HOME/bin/audiotee" "$TOOLS_DIR/audiotee"
  carry_over "$HOME/bin/audiotee.commit" "$TOOLS_DIR/audiotee.commit"
  carry_over "$HOME/src/audiotee" "$DATA_DIR/src/audiotee"
  # config.sh has the old default written into it.
  if grep -qxF 'AUDIOTEE_BIN="$HOME/bin/audiotee"' "$cfg" 2>/dev/null; then
    sed -i '' 's|^AUDIOTEE_BIN="\$HOME/bin/audiotee"$|AUDIOTEE_BIN="$HOME/.local/share/meetingrec/bin/audiotee"|' "$cfg" \
      || die "Couldn't update AUDIOTEE_BIN in $cfg."
  fi
  return 0
}

install_model() {
  step "Whisper model (small.en, 465 MB)"
  if [ -f "$MODEL_FILE" ]; then
    ok "already downloaded"
    return
  fi
  mkdir -p "$(dirname "$MODEL_FILE")"
  curl -fL --progress-bar -o "$MODEL_FILE.part" "$MODEL_URL" || die "Model download failed (check your internet connection)."
  if [ "$(shasum -a 256 "$MODEL_FILE.part" | cut -d' ' -f1)" != "$MODEL_SHA256" ]; then
    rm -f "$MODEL_FILE.part"
    die "The downloaded model is corrupt (checksum mismatch)."
  fi
  mv "$MODEL_FILE.part" "$MODEL_FILE"
  ok "downloaded and verified"
}

install_audiotee() {
  step "audiotee (system-audio capture)"
  # The pinned commit lives in config.example.sh, so the build and the
  # version recorded in session.json can't drift apart.
  local sha sha256 bin="$TOOLS_DIR/audiotee"
  sha="$(sed -n 's/^AUDIOTEE_SHA="\(.*\)"/\1/p' "$REPO/.engine/config.example.sh")"
  sha256="$(sed -n 's/^AUDIOTEE_SHA256="\(.*\)"/\1/p' "$REPO/.engine/config.example.sh")"
  [ -n "$sha" ] || die "Couldn't read AUDIOTEE_SHA from $REPO/.engine/config.example.sh."
  mkdir -p "$TOOLS_DIR"

  if [ -n "$sha256" ] && [ -z "${AUDIOTEE_FROM_SOURCE:-}" ]; then
    if [ -x "$bin" ] && [ "$(shasum -a 256 "$bin" | cut -d' ' -f1)" = "$sha256" ]; then
      ok "already installed at commit $sha"
    elif download_verified "$RELEASES/audiotee-$sha/audiotee" "$sha256" "$bin" && chmod +x "$bin"; then
      ok "downloaded commit $sha (verified) → $bin"
    else
      note "couldn't download a verified copy; building it here instead"
      build_audiotee "$sha" "$bin"
    fi
  else
    build_audiotee "$sha" "$bin"
  fi
  # bin/meetingrec reads this into session.json. Unlike the copy in config.sh,
  # it's rewritten whenever an update installs a different commit.
  printf '%s\n' "$sha" > "$bin.commit"
}

build_audiotee() {
  local sha="$1" bin="$2" src="$DATA_DIR/src/audiotee"
  if [ -x "$bin" ] && [ "$(git -C "$src" rev-parse --short=7 HEAD 2>/dev/null)" = "$sha" ]; then
    ok "already built at commit $sha"
    return
  fi
  mkdir -p "$(dirname "$src")"
  if [ ! -d "$src/.git" ]; then
    git clone --quiet "$AUDIOTEE_URL" "$src" || die "Couldn't download audiotee."
  fi
  git -C "$src" fetch --quiet origin || die "Couldn't update audiotee."
  git -C "$src" -c advice.detachedHead=false checkout --quiet "$sha" || die "Couldn't check out audiotee commit $sha."
  note "building (a minute or two)…"
  (cd "$src" && swift build -c release >"$src/build.log" 2>&1) \
    || die "audiotee didn't build. The compiler output is in $src/build.log."
  cp "$src/.build/release/audiotee" "$bin" || die "Couldn't copy audiotee to $bin."
  ok "built commit $sha → $bin"
}

install_config() {
  step "Recorder config"
  local cfg="$HOME/.config/meetingrec/config.sh"
  if [ -f "$cfg" ]; then
    ok "keeping your existing $cfg"
  else
    mkdir -p "$(dirname "$cfg")"
    cp "$REPO/.engine/config.example.sh" "$cfg"
    ok "created $cfg"
  fi
}

# Where personal notes go, saved as NOTES_VAULT: the same question the
# meeting-notes skill asks on its first run, which it then skips. Team notes
# are left to the team-notes skill, since many people never use them.
choose_notes_dir() {
  [ -n "$UPDATE" ] && return
  local mr="$REPO/.engine/bin/meetingrec" current reply out yn
  if current="$("$mr" config get NOTES_VAULT)"; then
    step "Your notes"
    ok "notes go in ${current/#$HOME/~}/meeting-notes"
    return
  fi
  # No keyboard: the skill asks on the first write-up instead.
  [ -t 0 ] || return
  step "Your notes"
  cat <<EOF
  Where should your meeting notes go?
    Press Enter for meetingrec's scribe folder (${current/#$HOME/~}).
    It's already an Obsidian vault with a notes table and a to-do dashboard.
    Or type the folder of an Obsidian vault you already use. Notes go in a
    meeting-notes folder inside it.

EOF
  while :; do
    read -r -p "  > " reply
    if [ -z "$reply" ]; then
      "$mr" config set NOTES_VAULT "" >/dev/null || die "Couldn't save NOTES_VAULT to your config."
      ok "notes go in ${current/#$HOME/~}/meeting-notes"
      return
    fi
    reply="$(expand_folder "$reply")"
    case "$reply" in
      *[\"\$\`\\]*) note "the folder name can't contain \", \$, \` or \\. Try another."; continue ;;
    esac
    # A folder inside a vault, often its own meeting-notes: notes would land a
    # level too deep, where the vault's notes table can't see them.
    local better
    if better="$("$mr" vault-root "$reply")"; then
      note "Notes go in a meeting-notes folder inside the folder you pick, so this would"
      note "put them in ${reply/#$HOME/~}/meeting-notes."
      read -r -p "  Use ${better/#$HOME/~} instead? [Y/n] " yn
      case "$yn" in [nN]*) ;; *) reply="$better" ;; esac
    fi
    if [ ! -d "$reply" ]; then
      read -r -p "  ${reply/#$HOME/~} doesn't exist. Create it? [Y/n] " yn
      case "$yn" in [nN]*) continue ;; esac
      mkdir -p "$reply" || { note "couldn't create ${reply/#$HOME/~}. Try another folder."; continue; }
    fi
    # config set checks the rest (characters, the team-notes folder) and says why.
    if out="$("$mr" config set NOTES_VAULT "$reply" 2>&1)"; then
      reply="$("$mr" config get NOTES_VAULT)"
      ok "notes go in ${reply/#$HOME/~}/meeting-notes"
      [ -d "$reply/.obsidian" ] || note "Open ${reply/#$HOME/~} in Obsidian once (Open folder as vault)."
      return
    fi
    out="${out#meetingrec: config: }"
    note "${out//TEAM_VAULT folder/team-notes folder}"
  done
}

# Settings and team profiles used to live inside the skills' folders. An
# update leaves them there (git ignores them), so carry them over to
# scribe/settings and teamnotes/settings. A file already at the new place wins,
# unless it's still the untouched template.
move_old_settings() {
  local pair old new f name moved=0
  for pair in \
      "scribe/.claude/skills/meeting-notes/reference:scribe/settings" \
      "teamnotes/.claude/skills/team-notes/reference:teamnotes/settings" \
      "teamnotes/.claude/skills/team-notes/profiles:teamnotes/settings/profiles"; do
    old="$REPO/${pair%%:*}" new="$REPO/${pair#*:}"
    [ -d "$old" ] || continue
    for f in "$old"/*; do
      [ -f "$f" ] || continue
      name="$(basename "$f")"
      case "$name" in *.example.md|shared.md|other.md) continue ;; esac
      if [ -e "$new/$name" ] && ! cmp -s "$new/$name" "$new/${name%.md}.example.md"; then
        [ "$moved" -eq 1 ] || step "Moving your settings"
        moved=1
        note "left ${f/#$HOME/~} where it is: ${new/#$HOME/~} already has a $name"
        continue
      fi
      [ "$moved" -eq 1 ] || step "Moving your settings"
      moved=1
      mkdir -p "$new" && mv -f "$f" "$new/$name" || die "Couldn't move $f to $new."
      ok "${f#$REPO/} → ${new#$REPO/}/$name"
    done
    rm -f "$old/.DS_Store"
    rmdir "$old" 2>/dev/null
  done
  return 0
}

install_personal_files() {
  step "Your settings and team profile"
  # Git ignores these, so they can't come down with the clone: each is copied
  # from its tracked template. The skills do the same on first run, so this
  # only saves a step. Existing copies are never touched.
  local tmpl copy made=0
  for tmpl in \
      "$REPO/scribe/settings/personal.example.md" \
      "$REPO/teamnotes/settings/personal.example.md" \
      "$REPO/teamnotes/settings/profiles/team.example.md"; do
    copy="${tmpl%.example.md}.md"
    [ -f "$copy" ] && continue
    cp "$tmpl" "$copy" || die "Couldn't create $copy."
    made=1
  done
  if [ "$made" -eq 1 ]; then
    ok "created. Your coding agent fills them in the first time you write up a meeting"
  else
    ok "keeping your existing files"
  fi

  # The to-do dashboard and the team's Action Items page and notes table, in the
  # default vaults. Git used to ship them; now they're yours, so the starters
  # come from the skills' assets/. Once per install: the update that stopped
  # shipping them took away unedited copies, and this puts them back. Later
  # runs leave a page you deleted deleted. Never copied over an existing file.
  if ! grep -qx 'starter-files' "$RECORD" 2>/dev/null; then
    local src dst
    while IFS='|' read -r src dst; do
      [ -e "$REPO/$dst" ] || cp "$REPO/$src" "$REPO/$dst" || die "Couldn't create $REPO/$dst."
    done <<'EOF'
scribe/.agents/skills/meeting-notes/assets/Tasks.md|scribe/Tasks.md
teamnotes/.agents/skills/team-notes/assets/Action Items.md|teamnotes/Action Items.md
teamnotes/.agents/skills/team-notes/assets/index.base|teamnotes/index.base
EOF
    record starter-files
  fi
}

# The coding agent that writes up notes, saved as NOTES_AGENT. On a first
# install, from the agents this Mac already has (Claude Code, Codex,
# Antigravity; the command or the app):
#   one     it's used, and the installer says so: no question;
#   several the user picks one of them; Claude Code is the default when it's
#           among them, otherwise the first found. No keyboard: the default;
#   none    install_claude offers to add Claude Code, the one it can install.
# An agent that's already here is never joined by an offer to install Claude
# Code. An update, or a NOTES_AGENT already saved, keeps the saved choice.
AGENT=claude AGENT_KIND=claude AGENT_NAME="Claude Code" AGENT_CMD="" AGENT_APP="" AGENTS_FOUND=0
# An open model downloaded for Ollama or LM Studio, said along with the agents
# on a first install. Only said: meetingrec doesn't write notes with one yet.
LOCAL_MODEL=""
say_local_model() {
  [ -n "$LOCAL_MODEL" ] || return 0
  echo "  Also found a local model: ${LOCAL_MODEL#*$'\t'} (${LOCAL_MODEL%%$'\t'*}). meetingrec doesn't"
  echo "  automatically write up notes with local models through the menu bar yet."
}

choose_agent() {
  local mr="$REPO/.engine/bin/meetingrec" saved cmd name path app i reply where n=0 default=1 chose=""
  local cmds=() names=() paths=() apps=() found=()
  # env -u: a NOTES_AGENT variable in this shell isn't the saved setting.
  saved="$(env -u NOTES_AGENT "$mr" config get NOTES_AGENT 2>/dev/null)"
  AGENT="${saved:-claude}"
  # Read with "|" between fields: with a tab, read would merge an empty field
  # into the next one (a tab is whitespace to it).
  while IFS='|' read -r cmd name path app; do
    cmds+=("$cmd") names+=("$name") paths+=("$path") apps+=("$app")
    [ -n "$path$app" ] && found+=("$((${#cmds[@]} - 1))")
  done < <("$mr" agents | tr '\t' '|')
  AGENTS_FOUND="${#found[@]}"
  [ -n "$UPDATE" ] || LOCAL_MODEL="$("$mr" local-model 2>/dev/null)"

  if [ -z "$UPDATE" ] && [ "$AGENTS_FOUND" -gt 0 ] \
      && ! grep -q '^NOTES_AGENT=' "$HOME/.config/meetingrec/config.sh" 2>/dev/null; then
    step "Coding agent"
    chose=1
    if [ "$AGENTS_FOUND" -eq 1 ]; then
      AGENT="${cmds[${found[0]}]}"
    else
      for i in "${found[@]}"; do
        n=$((n + 1))
        [ "${cmds[$i]}" = claude ] && default="$n"
      done
      if [ -t 0 ]; then
        echo "  This Mac has more than one coding agent. Which one should write up your notes?"
        echo "  You can change this later: ○ → Settings → Agent."
        n=0
        for i in "${found[@]}"; do
          n=$((n + 1))
          if [ -n "${paths[$i]}" ] && [ -n "${apps[$i]}" ]; then where="the ${cmds[$i]} command and the app"
          elif [ -n "${paths[$i]}" ]; then where="the ${cmds[$i]} command"
          else where="the app; scribe in Terminal needs the ${cmds[$i]} command too"; fi
          printf '    %d. %s (%s)\n' "$n" "${names[$i]}" "$where"
        done
        say_local_model
        # "1 or 2", "1, 2 or 3"
        local numbers="" k
        for ((k = 1; k < n; k++)); do numbers="$numbers${numbers:+, }$k"; done
        numbers="$numbers or $n"
        while :; do
          read -r -p "  Type $numbers, or press Enter for ${names[${found[$((default - 1))]}]}: " reply
          reply="${reply:-$default}"
          case "$reply" in ""|*[!0-9]*) reply=0 ;; esac
          [ "$reply" -ge 1 ] && [ "$reply" -le "$n" ] && break
          note "type a number from 1 to $n"
        done
      else
        reply="$default"
      fi
      AGENT="${cmds[${found[$((reply - 1))]}]}"
    fi
    "$mr" config set NOTES_AGENT "$AGENT" >/dev/null || die "Couldn't save NOTES_AGENT to your config."
  fi

  # The name, command and app, for what the rest of the installer says.
  AGENT_KIND="${AGENT%% *}" AGENT_KIND="${AGENT_KIND##*/}" AGENT_NAME="$AGENT"
  for i in "${!cmds[@]}"; do
    [ "${cmds[$i]}" = "$AGENT_KIND" ] || continue
    AGENT_NAME="${names[$i]}" AGENT_CMD="${paths[$i]}" AGENT_APP="${apps[$i]}"
  done
  # None at all on a first install: install_claude has the step.
  [ -z "$UPDATE" ] && [ "$AGENTS_FOUND" -eq 0 ] && [ "$AGENT_KIND" = claude ] && return
  [ -n "$chose" ] || step "Coding agent"
  if [ -n "$chose" ]; then
    if [ "$AGENTS_FOUND" -eq 1 ]; then
      ok "found $AGENT_NAME. meetingrec will use it to write up your notes."
      say_local_model
    elif [ -t 0 ]; then
      # The question already said how to change it, and the local model.
      ok "$AGENT_NAME will write up your notes."
    else
      ok "$AGENT_NAME will write up your notes. To change it: ○ → Settings → Agent."
      say_local_model
    fi
  elif [ -n "$AGENT_CMD$AGENT_APP" ] || command -v "${AGENT%% *}" >/dev/null 2>&1; then
    ok "notes are written by $AGENT_NAME"
  elif [ "$AGENT_KIND" = claude ]; then
    # Claude Code updates itself; an update shouldn't install it behind someone's back.
    note "notes are set to be written by Claude Code, which isn't on this Mac. To install it:"
    note "curl -fsSL https://claude.ai/install.sh | bash, or pick another: ○ → Settings → Agent."
  else
    note "notes are set to be written by $AGENT_NAME, which isn't on this Mac. Install it, or"
    note "pick another: ○ → Settings → Agent."
  fi
  # A saved choice on a first install (a re-run): the local model too.
  [ -n "$chose" ] || say_local_model

  # Codex's rule for transcription follows the agent (see meetingrec codex-rule):
  # said on a first install, and when an update or a move writes or removes it.
  local rule file
  rule="$("$mr" codex-rule 2>/dev/null)" || rule=""
  file="${rule#CODEX_RULE * }" file="${file/#$HOME/~}"
  case "$rule" in
    "CODEX_RULE written "*|"CODEX_RULE unchanged "*)
      if [ -n "$chose" ] || [ "${rule#CODEX_RULE written}" != "$rule" ]; then
        ok "Codex may run meetingrec's transcription outside its sandbox without asking,"
        echo "    so Whisper can use the GPU. It's a Codex rule, in $file."
      fi ;;
    "CODEX_RULE removed "*) ok "removed meetingrec's Codex rule ($file): Codex isn't the agent." ;;
  esac
}

# Claude Code comes two ways, and either one writes up notes: the claude command,
# and the Code tab of the Claude app (which the menu bar opens first).
has_claude_cli() { command -v claude >/dev/null 2>&1 || [ -x "$HOME/.local/bin/claude" ]; }
claude_app() { ls -d /Applications/Claude.app "$HOME/Applications/Claude.app" 2>/dev/null | head -n 1; }

# How to get each agent, for when this Mac has none. Codex's from OpenAI's
# README; Antigravity's install script is only in third-party guides, so its page.
GET_AGENTS="Claude Code: the Claude app (https://claude.ai/download), or
  curl -fsSL https://claude.ai/install.sh | bash
Codex: the ChatGPT app, or npm install -g @openai/codex
Antigravity: https://antigravity.google/docs/getting-started"

install_claude() {
  # Only when Claude Code writes the notes: with another agent chosen, it isn't
  # needed, so it's neither checked nor offered.
  [ "$AGENT_KIND" = claude ] || return 0
  local app yn
  app="$(claude_app)"
  if [ -n "$app" ] && ! has_claude_cli; then
    # Under choose_agent's "Coding agent" step.
    note "the scribe and teamnotes commands need the claude command too. To add it: curl -fsSL https://claude.ai/install.sh | bash"
  elif [ -z "$UPDATE" ] && [ "$AGENTS_FOUND" -eq 0 ]; then
    # No agent at all: the one offer, Claude Code being the one this installer
    # can add.
    step "Coding agent"
    echo "  meetingrec writes up your notes with a coding agent: Claude Code, Codex,"
    echo "  Antigravity, etc. This Mac has none yet. This installer can add Claude Code."
    say_local_model
    read -r -p "  Install Claude Code now? [Y/n] " yn
    case "$yn" in
      [nN]*)
        note "skipped. Before your first write-up, install one of them:"
        printf '%s\n' "$GET_AGENTS" | sed 's/^/    /'
        note "For Codex or Antigravity, then pick it: ○ → Settings → Agent." ;;
      *)
        curl -fsSL https://claude.ai/install.sh | bash || die "Claude Code didn't install."
        # Only what this installer added is offered for removal by `meetingrec uninstall`.
        record claude-code
        ok "installed" ;;
    esac
  fi
  if [ -x "$HOME/.local/bin/claude" ] && ! in_shell_startup ".local/bin"; then
    add_line "$HOME/.zprofile" 'export PATH="$HOME/.local/bin:$PATH"'
  fi
}

install_commands() {
  step "Commands: meetingrec, scribe, teamnotes"
  # ~/.local/bin is where Claude Code installs itself, so it's normally on PATH
  # already. Links rather than copies, so updates reach them.
  local dir="$HOME/.local/bin" name target old made=() kept=() already=()
  mkdir -p "$dir"
  for name in meetingrec scribe teamnotes; do
    target="$dir/$name"
    if [ -L "$target" ] && [ "$(readlink "$target")" = "$REPO/.engine/bin/$name" ]; then
      already+=("$name"); continue
    elif [ -L "$target" ]; then
      old="$(readlink "$target")"
      # Re-point a link to another meetingrec copy, or to one that's gone (moved
      # in Finder); leave anything else alone.
      if [ ! -f "$(dirname "$old")/meetingrec" ] \
          && { [ -e "$old" ] || [ "${old%/bin/$name}" = "$old" ]; }; then
        kept+=("$name"); continue
      fi
    elif [ -e "$target" ]; then
      kept+=("$name"); continue
    fi
    ln -sfn "$REPO/.engine/bin/$name" "$target" || die "Couldn't link $target."
    made+=("$name")
  done
  if ! in_shell_startup ".local/bin"; then
    add_line "$HOME/.zprofile" 'export PATH="$HOME/.local/bin:$PATH"'
    note "added ~/.local/bin to your PATH. Open a new Terminal window to use the commands."
  fi
  [ ${#made[@]} -gt 0 ] && ok "${made[*]} → $dir"
  [ ${#already[@]} -gt 0 ] && ok "already set up: ${already[*]}"
  [ ${#kept[@]} -gt 0 ] && note "left alone, because $dir already has something else with that name: ${kept[*]}"
  return 0
}

install_hammerspoon_config() {
  [ -n "${NO_HAMMERSPOON:-}" ] && return
  step "Menu-bar button config"
  local dir="$HOME/.hammerspoon" target
  mkdir -p "$dir"
  # Never overwrite someone's own Hammerspoon config: load ours from it instead.
  if [ ! -f "$dir/init.lua" ] || grep -q '^-- MeetingRec menu bar' "$dir/init.lua"; then
    target="$dir/init.lua"
  else
    target="$dir/meetingrec.lua"
    add_line "$dir/init.lua" 'require("meetingrec")'
    note "you already had a Hammerspoon config; added require(\"meetingrec\") to it"
  fi
  local new
  new="$(sed "s|^local REPO = .*|local REPO = \"$REPO\"|" "$REPO/.engine/hammerspoon/init.lua")"
  if [ -n "$UPDATE" ] && [ "$(cat "$target" 2>/dev/null)" = "$new" ]; then
    ok "already up to date: $target"
    return
  fi
  printf '%s\n' "$new" > "$target"
  ok "wrote $target"
  if [ -n "$FROM_MENU" ]; then
    ok "the menu bar reloads itself when the update finishes"
    return
  fi

  # Restart so the new config loads. killall rather than osascript: telling
  # another app to quit would trigger an Automation permission prompt.
  if pgrep -x Hammerspoon >/dev/null; then
    killall Hammerspoon 2>/dev/null
    sleep 1
  fi
  open -a Hammerspoon
  ok "started Hammerspoon. A ○ should appear in your menu bar"
  note "If Hammerspoon asks for Accessibility access, you can click Deny. It isn't needed."
}

# Hammerspoon's Info.plist has no NSAudioCaptureUsageDescription, so macOS
# never shows a System Audio Recording prompt for it: it silently denies, and
# the system track records silence. The only way in is turning it on by hand.
grant_system_audio() {
  step "System audio permission"
  local dir=/Applications
  [ -d "$dir/Hammerspoon.app" ] || dir="$HOME/Applications"
  cat <<EOF
  Hammerspoon can't ask for this permission itself, so macOS never shows a
  prompt for it. Turn it on by hand in System Settings:

    1. Under ${B}System Audio Recording Only${N}, click ${B}+${N}.
    2. Choose ${B}Hammerspoon${N} in ${dir/#$HOME/~} and click Open.
    3. Make sure its switch is on.

  If Hammerspoon is already listed there and on, there's nothing to do.

EOF
  # Opened only when asked: the window would otherwise cover these steps
  # before anyone has read them.
  local reply
  read -r -p "  Press Enter to open System Settings (or type s to skip): " reply
  if [ "$reply" = "s" ]; then
    note "skipped. The system-audio track will be silent until it's on."
    return
  fi
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" 2>/dev/null \
    || note "Open System Settings → Privacy & Security → Screen & System Audio Recording."
  read -r -p "  Press Enter when Hammerspoon is on (or type s to skip): " reply
  if [ "$reply" = "s" ]; then
    note "skipped. The system-audio track will be silent until it's on."
    return
  fi
  # The permission applies from Hammerspoon's next start.
  killall Hammerspoon 2>/dev/null
  sleep 1
  open -a Hammerspoon
  ok "restarted Hammerspoon so the permission takes effect"
}

test_recording() {
  [ -n "${NO_HAMMERSPOON:-}" ] && return
  # No keyboard to answer with (e.g. CI): skip rather than hang.
  [ -t 0 ] || return

  grant_system_audio

  step "Test recording (gives the menu-bar button its permissions)"
  # The test is whichever recording starts after this point, whatever its title.
  local since
  since="$(mktemp -t meetingrec-test)" || die "Couldn't create a temporary file."
  cat <<EOF
  macOS asks for microphone permission the first time Hammerspoon records.
  Do a short test now so the prompt doesn't appear during a real call:

    1. Click ○ in the menu bar → Start recording…
    2. Type ${B}test${N} as the title and click Start.
    3. Click ${B}Allow${N} on the Microphone prompt, and on the prompt to let
       Hammerspoon send notifications if one appears.
    4. Play a YouTube video and talk for about 15 seconds.
    5. Click the ● in the menu bar → Stop.

  Hammerspoon's notifications tell you a recording started or an update finished.
  To check they're on: System Settings → Notifications → Hammerspoon → Allow notifications.
  Warnings mid-call, like a track that isn't recording, come from Script Editor instead.
  macOS shows those without asking, so just leave them on.

EOF
  local reply
  while :; do
    read -r -p "  Press Enter when you've clicked Stop (or type s to skip): " reply
    if [ "$reply" = "s" ]; then
      rm -f "$since"
      note "skipped. To do it later, run this installer again."
      return
    fi
    # Checking (and deleting) a session that's still recording would lose it.
    case "$("$REPO/.engine/bin/meetingrec" status 2>/dev/null)" in
      recording*) note "It's still recording. Click the ● in the menu bar → Stop first." ;;
      *) break ;;
    esac
  done

  # Wherever recordings go now: a re-run after `meetingrec move` or a changed
  # recordings folder must look there, not in the default inbox.
  local inbox session
  inbox="$("$REPO/.engine/bin/meetingrec" config get OUTPUT_ROOT 2>/dev/null)"
  [ -n "$inbox" ] || inbox="$REPO/scribe/input"
  # The newest recording whose session.json (written at start) is newer than the
  # instructions, so a title other than "test" still counts. By time, not by
  # name: a second one in the same minute is named <minute>-<seconds>_<title>,
  # which sorts before <minute>_<title>.
  session="$(ls -1dt "$inbox"/*/ 2>/dev/null | while IFS= read -r d; do
    d="${d%/}"
    if [ "$d/session.json" -nt "$since" ]; then printf '%s\n' "$d"; break; fi
  done)"
  rm -f "$since"
  if [ -z "$session" ]; then
    note "No recording made since these instructions appeared, in $inbox."
    note "To do the test later, run this installer again."
    return
  fi

  # Tracks starting seconds apart is about timing, not permissions: both tracks
  # still recorded, and transcription lines them up. Shown, but not a failure.
  local warnings skew
  warnings="$(python3 -c 'import json,sys; [print(w) for w in json.load(open(sys.argv[1])).get("warnings", [])]' \
    "$session/session.json" 2>/dev/null)"
  skew="$(printf '%s\n' "$warnings" | grep -E '^tracks started .* apart' | sed 's/^t/T/')"
  warnings="$(printf '%s\n' "$warnings" | grep -vE '^tracks started .* apart')"
  if [ -n "$skew" ]; then
    note "${skew%% —*}. That's timing, not a permission problem: the second track"
    note "took a while to start, and transcription lines the two up. If it keeps"
    note "happening on real calls, connect headphones before you start recording."
  fi
  # A track that lost some of its audio along the way did record, so that isn't
  # a permission problem either.
  local lost
  lost="$(printf '%s\n' "$warnings" | grep -E '^(mic|system)\.wav lost ')"
  warnings="$(printf '%s\n' "$warnings" | grep -vE '^(mic|system)\.wav lost ')"
  if [ -n "$lost" ]; then
    printf '%s\n' "$lost" | while IFS= read -r line; do note "${line%%,*}."; done
    note "That's not a permission problem: both tracks recorded. The transcript"
    note "keeps its timing, but some words on that side may be missing."
  fi
  if [ -n "$warnings" ]; then
    printf '%s\n' "$warnings" | sed "s/^/  ${R}✗${N} /"
    cat <<EOF

  A permission is probably missing. Open System Settings → Privacy & Security:
    • Microphone → turn on Hammerspoon
    • Screen & System Audio Recording → under "System Audio Recording Only",
      add and turn on Hammerspoon
  Then quit Hammerspoon, reopen it, and run this installer again to repeat the test.
  The test recording was kept for reference: $session
  If you didn't play anything or talk during the test, that's expected: delete
  that folder and run this installer again to repeat the test.
EOF
    return
  fi
  # Deleted only when it's titled test, as the steps say: anything else might be
  # a real recording, and a deleted one can't be brought back.
  case "$session" in
    *_test)
      rm -rf "$session"
      ok "both tracks recorded audio. Test recording deleted" ;;
    *)
      ok "both tracks recorded audio"
      note "The recording wasn't titled test, so it was kept: $session"
      note "Delete that folder if you don't need it." ;;
  esac
}

finish() {
  local sign_in
  case "$AGENT_KIND" in
    claude)
      if has_claude_cli; then
        sign_in="Open a ${B}new${N} Terminal window, run ${B}claude${N} once, sign in, then type ${B}/exit${N}.
     The menu bar's \"Write up notes…\" works only after that first session ends."
      elif [ -n "$(claude_app)" ]; then
        sign_in="Open the ${B}Claude${N} app and sign in, if you haven't yet."
      else
        sign_in="Install a coding agent before your first write-up:
$(printf '%s\n' "$GET_AGENTS" | sed 's/^/       /')
     For Codex or Antigravity, then pick it: ○ → Settings → Agent."
      fi ;;
    codex)
      if [ -n "$AGENT_CMD" ]; then
        sign_in="Open a ${B}new${N} Terminal window, run ${B}codex${N} once and sign in, then quit it."
      else
        sign_in="Open the ${B}ChatGPT${N} app and sign in to Codex, if you haven't yet."
      fi ;;
    agy)
      sign_in="Sign in to Antigravity, if you haven't yet (run ${B}agy${N} once in a ${B}new${N} Terminal
     window, or open the app). For \"Write up notes…\" to open the Antigravity app,
     add ${B}${REPO/#$HOME/~}/scribe${N} (and ${B}teamnotes${N}) as projects in it; otherwise it opens
     in Terminal." ;;
    *)
      sign_in="Check that ${B}${AGENT%% *}${N} starts in a ${B}new${N} Terminal window, and sign in to it." ;;
  esac
  # With no agent installed yet, there's no name to give.
  local who="$AGENT_NAME"
  [ "$AGENT_KIND" = claude ] && ! has_claude_cli && [ -z "$(claude_app)" ] && who="your coding agent"
  cat <<EOF

${G}${B}Done.${N} meetingrec is installed in ${B}$REPO${N}

What's left (see the README for details):
  1. $sign_in
  2. Set up Obsidian ("Set up Obsidian" in the README).

The first time you write up a meeting, $who asks your name, where your notes
should go (meetingrec's folder, or an Obsidian vault you already use) and, for
team notes, your team's roster. It saves the answers for next time.

To write notes after a meeting: click ○ in the menu bar → Write up notes…
(or type  scribe  in Terminal; team notes:  teamnotes).
EOF
}

finish_update() {
  printf '\n%s%sUpdate finished.%s Your recordings, notes, names and settings were not changed.\n' "$G" "$B" "$N"
}

main() {
  check_mac
  install_clt
  get_repo
  install_config
  choose_notes_dir
  choose_tool_source
  move_old_downloads
  move_old_settings
  install_model
  install_tools
  install_audiotee
  install_hammerspoon_app
  install_personal_files
  choose_agent
  install_claude
  install_commands
  install_hammerspoon_config
  if [ -n "$UPDATE" ]; then
    finish_update
  else
    test_recording
    finish
  fi
}

# Everything is in functions so a partly downloaded script does nothing.
# Under `curl | bash` stdin is the script itself, so prompts read the keyboard.
if [ -t 0 ] || ! (: </dev/tty) 2>/dev/null; then
  main "$@"
else
  main "$@" </dev/tty
fi
