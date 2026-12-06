#!/bin/bash
# The first install of Big Puffin on a Mac, or on Ubuntu 22.04 or later or Debian 12 or later, in one command. It is
# in Big Puffin's public marketplace, beside install.ps1 for Windows.
#
#   bash install.sh <marketplace> --owner [--folder <folder>]
#   bash install.sh <marketplace> --email <email> [bigpuffin setup's other options]
#
# <marketplace> is Big Puffin's public marketplace, as `claude plugin marketplace add` takes it: a GitHub
# owner/repo, a git or https address, or a folder. Big Puffin gives it with this script.
#
# It installs Homebrew, then each program the knowledge-base plugin uses that is missing, with Homebrew, and Node.js 26 with
# nodejs.org's installer. It prints one line for each: installed, already there, or failed with the command to run
# by hand. On Linux it reads /etc/os-release and stops on any other distribution or an older release, then installs
# the same programs with apt, Node.js 26 from nodejs.org's own Linux build, Claude Code's command-line tool with
# Anthropic's installer and Google Chrome from Google's apt repository, never with Homebrew. whisper.cpp has no apt
# package, so on Linux it is left to the person, with the line that says how. It then adds the marketplace, turns on
# Claude Code's automatic updates for it, installs the knowledge-base and assistant plugins from it, and runs
# the knowledge-base plugin's `bigpuffin.mjs setup` with the options given. bigpuffin setup makes the person's folder, ~/bigpuffin unless
# --folder names another, signs in as --email, and runs bigpuffin sync, which installs the business's own release of its
# plugins in place of the public copy.
#
# --owner is the business's owner's first run, before the business has a Supabase project. bigpuffin setup --owner --folder-only makes the folder,
# ~/bigpuffin-admin unless --folder names another,
# and names the assistant, assistant:assistant, as its agent, and neither signs in nor runs
# bigpuffin sync. It ends: "Start a new Code session on <folder>, and type: Set up Big Puffin".
#
# This script never asks for or keeps a password. bigpuffin setup's sign-in asks for the person's password at its own
# prompt. Homebrew and Node.js's installer ask for the Mac's own password, with sudo, only when they install. On Linux,
# apt and Node.js's install into /usr/local ask for the computer's own password, with sudo, only when they install.
# A folder already signed in keeps its password: --new-password is left out for it.
# Run it again to carry on from where it stopped: each step already done says so.
# Each program's own output goes to the log, a new file for each run, $TMPDIR/okb-install-log.XXXXXX, that only this
# user can read. Homebrew's and Node.js's installers are downloaded into a new folder that only this user can open,
# checked again just before they run, and removed when the script ends.
set -u

USAGE="Usage: bash install.sh <marketplace> --owner [--folder <folder>]
       bash install.sh <marketplace> --email <email> [--folder <folder>] [--url <project URL> --key <publishable key>] [--agent <plugin>:<agent>] [--new-password | --join]"
case "$(uname -s)" in
  Darwin) SYSTEM=macos ;;
  Linux) SYSTEM=linux ;;
  *) echo "install.sh is for macOS, Ubuntu and Debian. On Windows, run install.ps1."; exit 2 ;;
esac
MARKETPLACE="${1:-}"
case "$MARKETPLACE" in ""|-*) echo "$USAGE"; exit 2 ;; esac
shift

# bigpuffin setup's options, with the folder it sets up. --email, or --owner with no other option, is checked here, before
# any install.
args=() folder="" email="" owner=0
while [ $# -gt 0 ]; do
  case "$1" in
    --folder) folder="${2:-}"; shift 2 || { echo "$USAGE"; exit 2; } ;;
    --email) email="${2:-}"; args+=("$1" "$email"); shift 2 || { echo "$USAGE"; exit 2; } ;;
    --owner) owner=1; args+=("$1"); shift ;;
    *) args+=("$1"); shift ;;
  esac
done
if [ "$owner" = 1 ]; then
  if [ "${#args[@]}" != 1 ]; then echo "--owner takes only --folder: the business has no project to sign in to yet."; echo "$USAGE"; exit 2; fi
else
  case "$email" in ?*@?*) ;; *) echo "--email is needed: the work email your administrator gave you."; echo "The business's owner, before the business has a project, gives --owner instead."; echo "$USAGE"; exit 2 ;; esac
fi
# The owner's folder is ~/bigpuffin-admin, and every member of staff's is ~/bigpuffin.
case "$folder" in ""|-*) if [ "$owner" = 1 ]; then folder="$HOME/bigpuffin-admin"; else folder="$HOME/bigpuffin"; fi ;; esac
case "$folder" in "~/"*) folder="$HOME/${folder#\~/}" ;; esac

# The name of Big Puffin's marketplace in Claude Code, which each plugin's id ends with.
MARKETPLACE_NAME="bigpuffin"
PLUGINS="knowledge-base assistant"

# Each download, pinned, with its SHA-256. A test checks Node.js's line against the knowledge-base plugin's project.json.
HOMEBREW_URL="https://raw.githubusercontent.com/Homebrew/install/be041513824fd2666a0e93cf5c3b0ca3bb0eb4b6/install.sh"
HOMEBREW_SHA256="5f333bbe53bc490e51e7ccb1df8779b3dd6ee73a1a7379efda216edb08ccb148"
NODE_URL="https://nodejs.org/dist/v26.12.0/node-v26.12.0.pkg"
NODE_SHA256="4a52bdf4a236145267143ce2cc8c058def3485a5901af055572d5f15d026cf77"
# Node.js 26's own Linux builds, by the machine's architecture.
NODE_LINUX_URL="https://nodejs.org/dist/v26.12.0/node-v26.12.0-linux"
NODE_LINUX_X64_SHA256="fd47865ecd6391ebb431fc815e01b9135bf83ded5cf373247e9331e196b7aded"
NODE_LINUX_ARM64_SHA256="fd6cc729fa4448c2ac27c3fca5606019ced63c65a15c152c8df03e0cbce7f4c5"
# Anthropic's own installer for Claude Code's command-line tool. It alone is not pinned: it changes with each release
# of Claude Code, and it checks the SHA-256 of what it downloads itself.
CLAUDE_INSTALLER_URL="https://claude.ai/install.sh"
# Google's key for its apt repository, and its fingerprint, as https://www.google.com/linuxrepositories/ gives it. The
# key changes as Google adds signing subkeys, so its fingerprint is checked, not its SHA-256.
CHROME_KEY_URL="https://dl.google.com/linux/linux_signing_key.pub"
CHROME_KEY_FINGERPRINT="EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.bin"
MODEL_SHA256="60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe"

# whisper.cpp's model: Homebrew's copy, which the knowledge-base plugin finds itself, or else this script's own copy.
OWN_MODEL="$HOME/.local/share/okb/whisper/ggml-base.bin"
TEMP_DIR="${TMPDIR:-/tmp}"; TEMP_DIR="${TEMP_DIR%/}"
export HOMEBREW_NO_ENV_HINTS=1
STAGE=""
cleanup() { [ -z "$STAGE" ] || rm -rf "$STAGE"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
LOG="$(umask 077 && mktemp "$TEMP_DIR/okb-install-log.XXXXXX")" || { echo "install.sh could not make its log in $TEMP_DIR."; exit 1; }
STAGE="$(umask 077 && mktemp -d "$TEMP_DIR/okb-install-stage.XXXXXX")" || { echo "install.sh could not make its download folder in $TEMP_DIR."; exit 1; }
chmod 700 "$STAGE"

failed=""
say() { echo "$1: $2"; }
sha256() { { shasum -a 256 "$1" 2>/dev/null || sha256sum "$1" 2>/dev/null; } | awk '{print $1}'; }

# A plain file, not a link, with the checksum.
verified() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(sha256 "$1")" = "$2" ]; }

# Downloads url, to be run, into a new folder inside the private download folder, under name, and prints its path.
# Nothing there before is used. Removes a download that fails its checksum.
stage() {
  local d; d="$(mktemp -d "$STAGE/download.XXXXXX")" || return 1
  if curl -fsSL --retry 3 -o "$d/$2" "$1" >>"$LOG" 2>&1 && verified "$d/$2" "$3"; then echo "$d/$2"; return 0; fi
  echo "$1 did not download, or does not match its checksum." >>"$LOG"
  rm -rf "$d"
  return 1
}

# Downloads url to file, unless file is already there with the checksum. Removes a file that fails it. Only for a file
# that is read, never run: whisper.cpp's model.
fetch() {
  [ -f "$2" ] && [ "$(sha256 "$2")" = "$3" ] && return 0
  mkdir -p "$(dirname "$2")"
  curl -fsSL --retry 3 -o "$2.part" "$1" >>"$LOG" 2>&1 || { rm -f "$2.part"; return 1; }
  if [ "$(sha256 "$2.part")" != "$3" ]; then
    echo "$1 does not match its checksum." >>"$LOG"
    rm -f "$2.part"
    return 1
  fi
  mv "$2.part" "$2"
}

# One step: label, the test that it is done, the install, and the command a person runs by hand.
program() {
  if "$2"; then say "$1" "already there"; return 0; fi
  if "$3" >>"$LOG" 2>&1 && hash -r && "$2"; then say "$1" "installed"; return 0; fi
  say "$1" "failed. Run it by hand: $4"
  failed="$failed|$1"
  return 1
}

# The Command Line Tools give /usr/bin/git and /usr/bin/python3. Without them, each opens a dialog instead.
tools() { xcode-select -p >/dev/null 2>&1; }
real() { local p; p="$(command -v "$1")" || return 1; [ "$p" != "/usr/bin/$1" ] || tools; }

# Apple's own install of the Command Line Tools: it opens Apple's dialog, then waits until the tools are in, up to an hour.
TOOLS_POLL="${TOOLS_POLL:-10}"
install_tools() {
  xcode-select --install || true
  local waited=0
  until tools; do
    sleep "$TOOLS_POLL"; waited=$((waited + TOOLS_POLL))
    [ "$waited" -ge 3600 ] && return 1
  done
  return 0
}

brew_path() {
  local b
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && { echo "$b"; return 0; }; done
  command -v brew
}
have_brew() { local b; b="$(brew_path)" || return 1; eval "$("$b" shellenv)"; }
install_brew() {
  sudo -v -p "Your Mac password, to install Homebrew: " || return 1
  local f; f="$(stage "$HOMEBREW_URL" install.sh "$HOMEBREW_SHA256")" || return 1
  verified "$f" "$HOMEBREW_SHA256" || { echo "Homebrew's installer changed after its check, and was not run."; return 1; }
  NONINTERACTIVE=1 /bin/bash "$f"
}

have_claude() { command -v claude >/dev/null; }
install_claude() { brew install --cask claude-code; }

node26() { local n; for n in "$(command -v node)" /usr/local/bin/node; do [ -x "$n" ] && [ "$("$n" -v 2>/dev/null | cut -d. -f1)" = "v26" ] && { echo "$n"; return 0; }; done; return 1; }
path_node26() { [ "$(node -v 2>/dev/null | cut -d. -f1)" = "v26" ]; }
# Node.js 26 is there when a v26 node is on the PATH or where nodejs.org's installer puts it. A version manager's own
# node may come first on the PATH, and bigpuffin setup runs with the v26 node found.
have_node() { node26 >/dev/null; }
install_node() {
  local f
  if ! node26 >/dev/null; then
    f="$(stage "$NODE_URL" node-v26.12.0.pkg "$NODE_SHA256")" || return 1
    sudo -v -p "Your Mac password, to install Node.js 26: " || return 1
    verified "$f" "$NODE_SHA256" || { echo "The Node.js installer changed after its check, and was not run."; return 1; }
    sudo installer -pkg "$f" -target / || return 1
  fi
  # Homebrew's own node, in front of nodejs.org's on the PATH, is set aside.
  hash -r
  if ! path_node26; then for f in $(brew list --formula 2>/dev/null | grep -E '^node(@[0-9]+)?$'); do brew unlink "$f"; done; fi
}

have_git() { real git && git --version >/dev/null 2>&1; }
install_git() { brew install git; }
have_python() { real python3 && python3 -c "import sys; sys.exit(sys.version_info[0] != 3)" 2>/dev/null; }
install_python() { brew install python; }
have_chrome() { [ -d "/Applications/Google Chrome.app" ] || [ -d "/Applications/Chromium.app" ] || [ -d "$HOME/Applications/Google Chrome.app" ]; }
install_chrome() { brew install --cask google-chrome; }
have_poppler() { command -v pdftoppm >/dev/null; }
install_poppler() { brew install poppler; }
have_tesseract() { command -v tesseract >/dev/null; }
install_tesseract() { brew install tesseract; }
have_ffmpeg() { command -v ffmpeg >/dev/null; }
install_ffmpeg() { brew install ffmpeg; }
have_magick() { command -v magick >/dev/null; }
install_magick() { brew install imagemagick; }
# Debian's and Ubuntu's ImageMagick 6 has convert and no magick, which the knowledge-base plugin also uses.
have_magick_linux() { command -v magick >/dev/null || command -v convert >/dev/null; }
have_whisper() { command -v whisper-cli >/dev/null; }
install_whisper() { brew install whisper-cpp; }
# The model the knowledge-base plugin uses: Homebrew's, where the plugin looks, or this script's own copy.
model() {
  local m
  for m in "$(brew --prefix 2>/dev/null)/share/whisper-cpp/ggml-base.bin" "$OWN_MODEL"; do
    [ -f "$m" ] && [ "$(sha256 "$m")" = "$MODEL_SHA256" ] && { echo "$m"; return 0; }
  done
  return 1
}
have_model() { model >/dev/null; }
install_model() { fetch "$MODEL_URL" "$OWN_MODEL" "$MODEL_SHA256"; }

# Linux: Ubuntu 22.04 or later, or Debian 12 or later, the releases Anthropic's Claude desktop app supports, on x64 or
# arm64. OS_RELEASE stands in for /etc/os-release in the tests.
OS_RELEASE="${OS_RELEASE:-/etc/os-release}"
LINUX_NEEDS="Big Puffin needs Ubuntu 22.04 or later, or Debian 12 or later"
os_field() { sed -n "s/^$1=//p" "$OS_RELEASE" 2>/dev/null | head -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }
# The first version, digits with at most one dot, is older than the second.
older() {
  local a1="${1%%.*}" b1="${2%%.*}" a2 b2
  a2="${1#"$a1"}"; a2="${a2#.}"; a2="${a2:-0}"
  b2="${2#"$b1"}"; b2="${b2#.}"; b2="${b2:-0}"
  [ "$a1" -lt "$b1" ] || { [ "$a1" -eq "$b1" ] && [ "$a2" -lt "$b2" ]; }
}
# A member of staff, who needs only Claude Code's command-line tool, may also use a distribution built on Ubuntu or
# Debian, which ID_LIKE names; its own release numbers are not checked. The owner, who sets up from the desktop app,
# may not.
linux_release() {
  local id version name oldest label
  id="$(os_field ID)"; version="$(os_field VERSION_ID)"; name="$(os_field PRETTY_NAME)"
  if [ "${owner:-0}" != 1 ] && [ -n "$id" ] && [ "$id" != ubuntu ] && [ "$id" != debian ]; then
    case " $(os_field ID_LIKE) " in *" ubuntu "* | *" debian "*) linux_machine; return 0 ;; esac
  fi
  case "$id" in
    ubuntu) oldest="22.04"; label="Ubuntu" ;;
    debian) oldest="12"; label="Debian" ;;
    "") echo "install.sh could not read this computer's Linux release from $OS_RELEASE. $LINUX_NEEDS. Check yours with cat /etc/os-release, then run this line again."; exit 1 ;;
    *) echo "This computer runs ${name:-$id}, and $LINUX_NEEDS, as Anthropic's Claude desktop app does. For another distribution, email support@bigpuffin.dev."; exit 1 ;;
  esac
  case "$version" in
    [0-9]* ) case "$version" in *[!0-9.]* | *.*.* ) version="" ;; esac ;;
    * ) version="" ;;
  esac
  if [ -z "$version" ]; then
    echo "install.sh could not read this computer's $label release from $OS_RELEASE. $LINUX_NEEDS. Check yours with cat /etc/os-release, then run this line again."; exit 1
  fi
  if older "$version" "$oldest"; then
    echo "This computer runs $label $version, and $LINUX_NEEDS. Upgrade $label, then run this line again."; exit 1
  fi
  linux_machine
}
linux_machine() {
  case "$(uname -m)" in
    x86_64 | aarch64 | arm64) ;;
    *) echo "This computer is $(uname -m), and Big Puffin needs an x64 or arm64 computer, as Anthropic's Claude desktop app does."; exit 1 ;;
  esac
}

# apt, which asks for the computer's own password once, and reads its lists once a run.
APT_READY=0
apt_install() {
  if [ "$APT_READY" = 0 ]; then
    sudo -v -p "Your computer's password, to install with apt: " || return 1
    sudo apt-get update || return 1
    APT_READY=1
  fi
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}
have_claude_linux() { command -v claude >/dev/null; }
install_claude_linux() {
  local d; d="$(mktemp -d "$STAGE/download.XXXXXX")" || return 1
  curl -fsSL --retry 3 -o "$d/install.sh" "$CLAUDE_INSTALLER_URL" || return 1
  bash "$d/install.sh"
}
install_node_linux() {
  local f sum arch
  if ! node26 >/dev/null; then
    case "$(uname -m)" in
      x86_64) arch=x64; sum="$NODE_LINUX_X64_SHA256" ;;
      *) arch=arm64; sum="$NODE_LINUX_ARM64_SHA256" ;;
    esac
    command -v xz >/dev/null || apt_install xz-utils || return 1
    f="$(stage "$NODE_LINUX_URL-$arch.tar.xz" "node-v26.12.0-linux-$arch.tar.xz" "$sum")" || return 1
    sudo -v -p "Your computer's password, to install Node.js 26: " || return 1
    verified "$f" "$sum" || { echo "The Node.js download changed after its check, and was not installed."; return 1; }
    # Unpacked in the private download folder, then its four folders copied into /usr/local, owned by root.
    tar -xJf "$f" -C "$(dirname "$f")" || return 1
    local unpacked; unpacked="$(dirname "$f")/node-v26.12.0-linux-$arch"
    sudo cp -R "$unpacked/bin" "$unpacked/include" "$unpacked/lib" "$unpacked/share" /usr/local/ || return 1
  fi
  hash -r
}
install_git_linux() { apt_install git; }
install_python_linux() { apt_install python3; }
install_poppler_linux() { apt_install poppler-utils; }
install_tesseract_linux() { apt_install tesseract-ocr; }
install_ffmpeg_linux() { apt_install ffmpeg; }
# Ubuntu 22.04 has no libheif-plugin-libde265, which reads iPhone photos on newer releases, so it is added where apt has it.
install_magick_linux() { apt_install imagemagick && { apt_install libheif-plugin-libde265 || true; }; }
have_git_linux() { command -v git >/dev/null && git --version >/dev/null 2>&1; }
have_python_linux() { command -v python3 >/dev/null && python3 -c "import sys; sys.exit(sys.version_info[0] != 3)" 2>/dev/null; }
have_chrome_linux() { command -v google-chrome >/dev/null || command -v google-chrome-stable >/dev/null; }
# Google's apt repository, signed by its key, so Chrome updates with the computer's other programs. Chrome's own package
# then keeps the repository's list.
# The primary keys' fingerprints in a key file, one a line.
key_fingerprints() { gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }'; }
install_chrome_linux() {
  local d; d="$(mktemp -d "$STAGE/download.XXXXXX")" || return 1
  curl -fsSL --retry 3 -o "$d/google.asc" "$CHROME_KEY_URL" || return 1
  command -v gpg >/dev/null || apt_install gnupg || return 1
  if [ "$(key_fingerprints "$d/google.asc")" != "$CHROME_KEY_FINGERPRINT" ]; then
    echo "Google's signing key is not the one Google publishes, and was not installed."; return 1
  fi
  sudo -v -p "Your computer's password, to install Google Chrome: " || return 1
  sudo install -D -m 644 "$d/google.asc" /etc/apt/keyrings/google-chrome.asc || return 1
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/google-chrome.asc] https://dl.google.com/linux/chrome/deb/ stable main" | sudo tee /etc/apt/sources.list.d/google-chrome.list >/dev/null || return 1
  APT_READY=0
  apt_install google-chrome-stable
}

# Big Puffin needs macOS 15 or later: Homebrew ships a ready-built Poppler only from macOS 15, and on an older Mac
# builds it from source, which takes hours and often fails. Nothing is installed on an older Mac, or on one whose
# version sw_vers does not give.
if [ "$SYSTEM" = macos ]; then
  OLDEST_MACOS="${OLDEST_MACOS:-15}"
  macos="$(sw_vers -productVersion 2>/dev/null)"
  case "${macos%%.*}" in
    '' | *[!0-9]*)
      echo "install.sh could not read this Mac's macOS version with sw_vers. Check that this Mac runs macOS $OLDEST_MACOS or later, in the Apple menu, About This Mac, then run this line again."
      exit 1 ;;
  esac
  if [ "${macos%%.*}" -lt "$OLDEST_MACOS" ]; then
    echo "Big Puffin needs macOS $OLDEST_MACOS or later, and this Mac has macOS $macos. Update macOS in System Settings, General, Software Update, then run this line again."
    exit 1
  fi
  if ! tools; then
    echo "Your Mac will now ask to install Apple's command line developer tools. Click Install, then Agree. This waits until they are installed, which can take 5 to 15 minutes."
  fi
  if ! program "Apple's command line developer tools" tools install_tools "xcode-select --install"; then
    echo "Git and Python come with Apple's command line developer tools. Install them, then run this again. The log is $LOG."
    exit 1
  fi
  if ! program "Homebrew" have_brew install_brew '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'; then
    echo "Each other program is installed with Homebrew. Install it, then run this again. The log is $LOG."
    exit 1
  fi
  program "Claude Code's command-line tool" have_claude install_claude "brew install --cask claude-code"
  program "Node.js 26" have_node install_node "cd \"\$(mktemp -d)\" && curl -fsSLO $NODE_URL && sudo installer -pkg node-v26.12.0.pkg -target /"
  program "Git" have_git install_git "brew install git"
  program "Python 3" have_python install_python "brew install python"
  program "Google Chrome" have_chrome install_chrome "brew install --cask google-chrome"
  program "Poppler" have_poppler install_poppler "brew install poppler"
  program "Tesseract" have_tesseract install_tesseract "brew install tesseract"
  program "FFmpeg" have_ffmpeg install_ffmpeg "brew install ffmpeg"
  program "ImageMagick" have_magick install_magick "brew install imagemagick"
  program "whisper.cpp" have_whisper install_whisper "brew install whisper-cpp"
  program "whisper.cpp's model" have_model install_model "mkdir -p \"$(dirname "$OWN_MODEL")\" && curl -fL -o \"$OWN_MODEL\" $MODEL_URL"
else
  linux_release
  # Anthropic's installer puts claude in ~/.local/bin.
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
  if ! command -v curl >/dev/null; then
    echo "install.sh downloads with curl. Install it with sudo apt install curl, then run this line again."
    exit 1
  fi
  echo "Each program missing is installed with apt, which asks for your computer's password."
  program "Claude Code's command-line tool" have_claude_linux install_claude_linux "curl -fsSL $CLAUDE_INSTALLER_URL | bash"
  program "Node.js 26" have_node install_node_linux "cd \"\$(mktemp -d)\" && curl -fsSLO $NODE_LINUX_URL-x64.tar.xz && sudo tar -xJf node-v26.12.0-linux-x64.tar.xz -C /usr/local --strip-components=1, with arm64 in place of x64 on an arm64 computer"
  program "Git" have_git_linux install_git_linux "sudo apt install git"
  program "Python 3" have_python_linux install_python_linux "sudo apt install python3"
  program "Google Chrome" have_chrome_linux install_chrome_linux "Google Chrome's .deb from https://www.google.com/chrome, then sudo apt install with its path"
  program "Poppler" have_poppler install_poppler_linux "sudo apt install poppler-utils"
  program "Tesseract" have_tesseract install_tesseract_linux "sudo apt install tesseract-ocr"
  program "FFmpeg" have_ffmpeg install_ffmpeg_linux "sudo apt install ffmpeg"
  program "ImageMagick" have_magick_linux install_magick_linux "sudo apt install imagemagick libheif-plugin-libde265"
  if have_whisper; then say "whisper.cpp" "already there"; else say "whisper.cpp" "not installed, as it has no apt package. To read recordings, build it from https://github.com/ggml-org/whisper.cpp and set its whisper-cli as whisper_cli in the knowledge-base plugin's settings"; fi
  program "whisper.cpp's model" have_model install_model "mkdir -p \"$(dirname "$OWN_MODEL")\" && curl -fL -o \"$OWN_MODEL\" $MODEL_URL"
fi

case "$failed" in *"|Claude Code's command-line tool"*|*"|Node.js 26"*|*"|Git"*)
  echo "The first install needs Claude Code's command-line tool, Node.js 26 and Git. Install each that failed, then run this again. The log is $LOG."
  exit 1 ;;
esac
[ -z "$failed" ] || echo "Install each program that failed with its command, later. The log is $LOG."
NODE="$(node26)"

# The marketplace's folder on this computer, from Claude Code's list of marketplaces, or nothing.
marketplace_folder() {
  claude plugin marketplace list --json 2>>"$LOG" | "$NODE" -e '
    let t = ""; process.stdin.on("data", c => t += c).on("end", () => {
      try { const m = JSON.parse(t).find(m => m.name === process.argv[1]); if (m?.installLocation) console.log(m.installLocation); } catch {}
    });' "$MARKETPLACE_NAME"
}
have_marketplace() { [ -n "$(marketplace_folder)" ]; }
add_marketplace() { claude plugin marketplace add "$MARKETPLACE"; }
if ! program "Big Puffin's marketplace" have_marketplace add_marketplace "claude plugin marketplace add $MARKETPLACE"; then
  echo "The plugins come from Big Puffin's marketplace. Check its address with Big Puffin, then run this again. The log is $LOG."
  exit 1
fi

# Claude Code updates a third-party marketplace's plugins in the background only with autoUpdate on the marketplace's
# extraKnownMarketplaces entry in its settings.json, in CLAUDE_CONFIG_DIR or ~/.claude. AUTO_UPDATE_JS sets it, with
# the source the marketplace was added from, and keeps every other setting. It prints on, already or unreadable, and
# leaves a settings.json that is not a readable JSON object as it is. install.ps1, the steps page and setup run the
# same script, which holds no quote character, so it passes unchanged through bash and Windows PowerShell.
AUTO_UPDATE_JS='const fs=require(`fs`),p=require(`path`),d=process.env.CLAUDE_CONFIG_DIR||p.join(require(`os`).homedir(),`.claude`),f=p.join(d,`settings.json`),r=x=>fs.existsSync(x)?JSON.parse(fs.readFileSync(x,`utf8`)):{};let s,k;try{s=r(f)}catch{}if(!s||typeof s!==`object`||Array.isArray(s)){console.log(`unreadable`);process.exit(1)}try{k=r(p.join(d,`plugins`,`known_marketplaces.json`)).bigpuffin}catch{}const m=s.extraKnownMarketplaces??={};if(m.bigpuffin?.autoUpdate===true){console.log(`already`);process.exit(0)}m.bigpuffin={source:k?.source??{source:`github`,repo:`Big-Puffin-Tech/bigpuffin-marketplace`},...m.bigpuffin,autoUpdate:true};fs.mkdirSync(d,{recursive:true});fs.writeFileSync(f,JSON.stringify(s,null,2)+`\n`);console.log(`on`)'
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
auto_update() { "$NODE" -e "$AUTO_UPDATE_JS"; }
case "$(auto_update 2>>"$LOG")" in
  on) say "Automatic updates for Big Puffin's plugins" "turned on" ;;
  already) say "Automatic updates for Big Puffin's plugins" "already on" ;;
  unreadable) say "Automatic updates for Big Puffin's plugins" "not turned on, as $CLAUDE_DIR/settings.json is not readable JSON, so it is left as it is. Fix it, then run this again" ;;
  *) say "Automatic updates for Big Puffin's plugins" "not turned on. The log is $LOG" ;;
esac

# Each plugin installed from the marketplace. Where the knowledge-base plugin cannot find whisper.cpp's model itself, its settings
# name this script's copy.
installed() {
  claude plugin list --json 2>>"$LOG" | "$NODE" -e '
    let t = ""; process.stdin.on("data", c => t += c).on("end", () => {
      try { process.exit(JSON.parse(t).some(p => p.id === process.argv[1]) ? 0 : 1); } catch { process.exit(1); }
    });' "$1@$MARKETPLACE_NAME"
}
config=()
if have_whisper && [ "$(model)" = "$OWN_MODEL" ]; then
  config=(--config "whisper_cli=$(command -v whisper-cli)" --config "whisper_model=$OWN_MODEL")
  claude plugin install "knowledge-base@$MARKETPLACE_NAME" "${config[@]}" >>"$LOG" 2>&1
fi
for plugin in $PLUGINS; do
  eval "have_$plugin() { installed $plugin; }; install_$plugin() { claude plugin install $plugin@$MARKETPLACE_NAME; }"
  program "The $plugin plugin" "have_$plugin" "install_$plugin" "claude plugin install $plugin@$MARKETPLACE_NAME"
done
case "$failed" in *"|The "*" plugin"*)
  echo "Install each plugin that failed with its command, then run this again. The log is $LOG."
  exit 1 ;;
esac

OKB="$(marketplace_folder)/plugins/knowledge-base/cli/bigpuffin.mjs"
if [ ! -f "$OKB" ]; then
  echo "Big Puffin's marketplace holds no bigpuffin.mjs at $OKB. Check its address with Big Puffin. The log is $LOG."
  exit 1
fi

# A folder already signed in keeps its password.
setup=()
for a in ${args[@]+"${args[@]}"}; do
  if [ "$a" = "--new-password" ] && [ -f "$folder/.okb-actor.json" ]; then
    echo "$folder is already signed in, so your password stays as it is."
  else
    setup+=("$a")
  fi
done
# The owner's folder alone: the assistant gives the owner bigpuffin setup --owner, which sets Big Puffin up, once the
# owner has a Supabase account.
if [ "$owner" = 1 ]; then setup+=("--folder-only"); fi
echo "Setting up your folder with bigpuffin setup."
# exec ends this shell without its exit trap, so the download folder goes first.
cleanup; STAGE=""; trap - EXIT
exec "$NODE" "$OKB" setup --folder "$folder" ${setup[@]+"${setup[@]}"}
