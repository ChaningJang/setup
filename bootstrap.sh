#!/bin/bash
# =============================================================================
# Irrational Labs HQ - Bootstrap Script
# =============================================================================
# One-command setup for new team members on macOS.
#
# Usage (from any terminal):
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ChaningJang/setup/main/bootstrap.sh)"
#   (test flight: .../setup/test-flight/bootstrap.sh)
#
# This script is idempotent — safe to re-run to fix problems.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------
# TEST FLIGHT: this branch fetches its own files (repos.json) from test-flight,
# so the one-line command needs no extra settings:
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ChaningJang/setup/test-flight/bootstrap.sh)"
# When merging into main (planned for November), change the default below back
# to main. IL_SETUP_REF still overrides it for testing another branch.
SETUP_RAW_BASE="https://raw.githubusercontent.com/ChaningJang/setup/${IL_SETUP_REF:-test-flight}"

# Homebrew 7 asks "Do you want to proceed with the installation? [y/n]" before
# every install by default (found on a fresh Mac, 2026-09-28). Setup installs a
# fixed list, so answer for the person.
export HOMEBREW_NO_ASK=1
export HOMEBREW_NO_ENV_HINTS=1

# IL's bb plugin catalog and the IL Setup plugin in it (private repos; the
# GitHub sign-in above grants access). Installing through the catalog links the
# plugin to it, so updates show on bb's Plugins page and IL Setup's "bb
# plugins" section works straight away.
BB_MARKETPLACE_SOURCE="git:https://github.com/IrrationalLabs-team/bb-marketplace@main"
BB_PLUGIN_ENTRY="il@il-plugins"
BB_DEFAULT_PLUGINS="il-projects@il-plugins project-files@il-plugins"
BB_APP="/Applications/bb.app"
BB_CLI="$BB_APP/Contents/Resources/app.asar.unpacked/node_modules/bb-app/host-daemon/dist/bb"
LFS_MIN_SIZE=1000

# ---- Security minimums -------------------------------------------------------
# Re-running setup upgrades anything Homebrew manages that is below these.
# For the next advisory, edit this block and nothing else.
#   Node: 21 Oct 2026 security release (CVE-2026-111497 Brotli RCE + 9 more).
#         One fixed version per supported line; any older line is end-of-life.
#   pip, certifi: eMudhra CA compromise (Oct 2026). Homebrew's Python (pulled
#         in by yt-dlp) bundles pip; certifi is its own formula.
SECURITY_MIN_NODE="22.23.4 24.22.1 26.12.1"
SECURITY_MIN_PIP="26.2.2"
SECURITY_MIN_CERTIFI="2026.10.19"

# Minimal fallback manifest if repos.json can't be fetched (offline / local run).
EMBEDDED_REPOS_JSON='{"repos":[{"key":"hq","name":"Irrational Labs HQ","slug":"IrrationalLabs-team/irrational_labs_hq","dir":"irrational_labs_hq","setup":"hq","default":true,"description":"Main workspace"}]}'

# GUI mode: IL Setup.app runs this script with IL_SETUP_GUI=1. It reads
# "::il:: ..." marker lines from stdout to drive its checklist, answers
# questions through IL_SETUP_ANSWER_FIFO instead of /dev/tty (the app has no
# terminal), and supplies the Mac password through SUDO_ASKPASS (with DISPLAY
# set, so plain `sudo` uses it too). Unset, nothing changes.
IL_GUI="${IL_SETUP_GUI:-}"
IL_CUR_STEP=""         # checklist step now running (GUI mode)
IL_STEP_WARNED=false   # a warning was printed during that step
IL_STEP_SKIPPED=false  # the person chose "Skip for now" (shown amber, listed at the end)

# Runtime state
FLAG_REPOS=""          # comma-separated repo keys, or empty
FLAG_BASE_ONLY=false
REPOS_JSON=""          # loaded manifest (string)
SELECTED_KEYS=()       # repo keys chosen to clone
WARNINGS=()            # non-fatal issues, reprinted at the end

# ---- Receipt state (what this run changed; written to disk by write_receipt) -
IL_FORMULAE_INSTALLED=()   # brew formulae we installed this run
IL_CASKS_INSTALLED=()      # brew casks (everyday apps) we installed this run
IL_PATH_PROFILES=()        # shell profiles we added the il-setup PATH block to
IL_GWS_ENV_PROFILES=()     # shell profiles we added the il-setup:gws env block to
IL_REPOS_CLONED=()         # "path|created_dir" entries
IL_BREW_INSTALLED=false
IL_BUN_INSTALLED=false
IL_CLAUDE_INSTALLED=false
IL_GWS_INSTALLED=false
IL_BB_INSTALLED=false
SUDO_KEEPALIVE_PID=""
IL_SETTINGS_TOUCHED=false  # we wrote IL keys into ~/.claude/settings.json
IL_PRIOR_GIT_NAME=""
IL_PRIOR_GIT_EMAIL=""
IL_GH_AUTHED_BEFORE=""

# Colors (none in GUI mode: the app shows the raw log as plain text)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'
if [[ "$IL_GUI" == 1 ]]; then RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; NC=''; fi

# -----------------------------------------------------------------------------
# Helper Functions
# -----------------------------------------------------------------------------

print_step()    { echo -e "\n${BLUE}${BOLD}▶ $1${NC}"; }
print_success() { echo -e "${GREEN}✓ $1${NC}"; }
print_warning() { echo -e "${YELLOW}⚠ $1${NC}"; IL_STEP_WARNED=true; gui_mark warn "$1"; }
print_error()   { echo -e "${RED}✗ $1${NC}"; IL_STEP_WARNED=true; gui_mark warn "$1"; }
print_info()    { echo -e "  $1"; }

# One machine-readable line for IL Setup.app; a no-op outside GUI mode.
gui_mark() { if [[ "$IL_GUI" == 1 ]]; then echo "::il:: $*"; fi; return 0; }

# il_step <id> <function>...  runs the functions as one checklist step. A
# failure exits through il_on_exit, which marks the step failed.
il_step() {
    local id="$1" fn; shift
    IL_CUR_STEP="$id"; IL_STEP_WARNED=false; IL_STEP_SKIPPED=false
    gui_mark step "$id" start
    for fn in "$@"; do "$fn"; done
    if [[ "$IL_STEP_SKIPPED" == true ]]; then gui_mark step "$id" skip
    elif [[ "$IL_STEP_WARNED" == true ]]; then gui_mark step "$id" warn
    else gui_mark step "$id" ok; fi
    IL_CUR_STEP=""
}

# IL Setup.app's "Skip for now" on a step that runs a command (GitHub, Google):
# the app writes the step id into IL_SETUP_SKIP_FILE and stops the command.
gui_skip_requested() {
    [[ "$IL_GUI" == 1 && -n "${IL_SETUP_SKIP_FILE:-}" && -f "$IL_SETUP_SKIP_FILE" ]] \
        && grep -qx "$1" "$IL_SETUP_SKIP_FILE" 2>/dev/null
}

step_skipped() {
    IL_STEP_SKIPPED=true
    print_info "Skipped for now. Finish it later in IL Setup (bb sidebar)."
}

il_on_exit() {
    local rc=$?
    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; fi
    stop_bb_prefetch
    if [[ -n "$IL_BB_PREFETCH_DIR" ]]; then rm -rf "$IL_BB_PREFETCH_DIR"; fi
    if [[ $rc -ne 0 && -n "$IL_CUR_STEP" ]]; then gui_mark step "$IL_CUR_STEP" fail; fi
    gui_mark exit "$rc"
}

print_usage() {
    cat <<USAGE
Irrational Labs setup

Usage:
  bootstrap.sh [--repos key1,key2] [--base-only]

Options:
  --repos LIST   Comma-separated repo keys to clone (skips the menu).
                 e.g. --repos hq,marketing
  --base-only    Install base tools only; clone nothing.
  -h, --help     Show this help.

With no options, an interactive menu asks which repos to clone.
USAGE
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repos)      FLAG_REPOS="${2:-}"; shift 2 ;;
            --repos=*)    FLAG_REPOS="${1#*=}"; shift ;;
            --base-only)  FLAG_BASE_ONLY=true; shift ;;
            -h|--help)    print_usage; exit 0 ;;
            *)            print_warning "Unknown option: $1"; shift ;;
        esac
    done
}

command_exists() { command -v "$1" &>/dev/null; }

# -----------------------------------------------------------------------------
# Setup Steps
# -----------------------------------------------------------------------------

check_macos() {
    if [[ "$(uname -s)" != "Darwin" ]]; then
        print_error "This script currently only supports macOS."
        exit 1
    fi
}

# Ask for the Mac password once, up front, with instructions people can follow.
# Everything later that needs admin rights (Apple's developer tools, Homebrew)
# reuses it, so the password is the only prompt in the install phase.
ensure_sudo() {
    print_step "Your Mac password"
    if [[ "$IL_GUI" == 1 && -n "${SUDO_ASKPASS:-}" ]]; then
        # The app asked for the password in its own window and answers sudo's
        # askpass requests with it, here and in every later sudo (Homebrew's
        # installer included), since there's no terminal to type into.
        if ! sudo -A -v; then
            print_error "That password didn't work. Click Try again in IL Setup."
            exit 1
        fi
    elif ! sudo -n true 2>/dev/null; then
        echo ""
        echo -e "  ${BOLD}Type the password you use to log in to this Mac, then press Return.${NC}"
        echo "  Nothing appears on screen while you type. That's normal: keep typing."
        echo ""
        if ! sudo -v; then
            print_error "That password didn't work. Run the setup command again and retry."
            exit 1
        fi
    fi
    print_success "Got it"
    # Keep it fresh for the rest of the run so nothing asks again.
    ( while true; do sudo -n true 2>/dev/null; sleep 50; kill -0 "$$" 2>/dev/null || exit 0; done ) &
    SUDO_KEEPALIVE_PID=$!
}

# Install Apple's command line developer tools without Apple's popup. The
# popup failed on a fresh macOS 26.6 Mac on 2026-09-28 with a false "not enough
# disk space" error while the command-line install of the same tools worked;
# macOS was offering both the 26.6 and 27.0 tools at the time.
ensure_xcode_cli() {
    print_step "Checking Apple's command line developer tools..."

    if xcode-select -p &>/dev/null; then
        print_success "Developer tools already installed"
        return 0
    fi

    print_info "Installing them now. This takes 5-15 minutes; there's nothing to click."
    local marker="/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress"
    touch "$marker"
    local labels label os_major
    os_major="$(sw_vers -productVersion | cut -d. -f1)"
    labels="$(softwareupdate -l 2>/dev/null | sed -n 's/^\* Label: \(Command Line Tools.*\)$/\1/p' || true)"
    # Prefer the tools made for this macOS; the newest label can be for the next one.
    label="$(printf '%s\n' "$labels" | grep "Xcode ${os_major}\." | sort -V | tail -1 || true)"
    [[ -z "$label" ]] && label="$(printf '%s\n' "$labels" | sort -V | tail -1 || true)"
    if [[ -n "$label" ]]; then
        print_info "Installing: $label"
        sudo softwareupdate -i "$label" 2>&1 | grep -v "^$" | sed 's/^/    /' || true
    fi
    rm -f "$marker"

    if xcode-select -p &>/dev/null; then
        print_success "Developer tools installed"
        return 0
    fi

    # Fallback: Apple's own installer window.
    print_warning "Couldn't install them automatically. Opening Apple's installer instead."
    gui_mark expect devtools-popup
    print_info "Click Install in the window that appears, then wait. This window carries on by itself."
    xcode-select --install 2>/dev/null || true
    until xcode-select -p &>/dev/null; do
        sleep 5
    done
    print_success "Developer tools installed"
}

ensure_homebrew() {
    print_step "Checking Homebrew..."

    # Check the install location too: a shell that hasn't loaded Homebrew's
    # PATH yet would otherwise reinstall it and append to ~/.zshrc again.
    if [[ -x /opt/homebrew/bin/brew ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    fi
    if command_exists brew; then
        print_success "Homebrew already installed"
    else
        print_info "Installing Homebrew (a few minutes)..."
        # NONINTERACTIVE: no "Press RETURN" prompt; it reuses the password from ensure_sudo.
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

        # Add brew to PATH for Apple Silicon
        if [[ -f "/opt/homebrew/bin/brew" ]]; then
            eval "$(/opt/homebrew/bin/brew shellenv)"
            SHELL_PROFILE=""
            if [[ -f "$HOME/.zshrc" ]]; then
                SHELL_PROFILE="$HOME/.zshrc"
            elif [[ -f "$HOME/.bash_profile" ]]; then
                SHELL_PROFILE="$HOME/.bash_profile"
            fi

            if [[ -n "$SHELL_PROFILE" ]]; then
                local brew_init='eval "$(/opt/homebrew/bin/brew shellenv)"'
                if ! grep -q "$brew_init" "$SHELL_PROFILE" 2>/dev/null; then
                    echo "$brew_init" >> "$SHELL_PROFILE"
                fi
            fi
        fi
        print_success "Homebrew installed"
        IL_BREW_INSTALLED=true
    fi

    # Ensure brew is in PATH for this session
    if [[ -f "/opt/homebrew/bin/brew" ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    fi
}

# version_lt A B: true if dotted version A is lower than B (e.g. 24.9.0 < 24.22.1).
version_lt() {
    local IFS=. i x y
    # shellcheck disable=SC2206  # intentional split on IFS=.
    local -a a=(${1%%_*}) b=(${2%%_*})
    for i in 0 1 2 3; do
        x="${a[$i]:-0}"; x="${x//[^0-9]/}"; x=$((10#${x:-0}))
        y="${b[$i]:-0}"; y="${y//[^0-9]/}"; y=$((10#${y:-0}))
        [[ $x -lt $y ]] && return 0
        [[ $x -gt $y ]] && return 1
    done
    return 1
}

# node_is_insecure <version>: true if that Node line is end-of-life or below its fix.
node_is_insecure() {
    local major="${1%%.*}" min newest=0
    for min in $SECURITY_MIN_NODE; do
        [[ "${min%%.*}" == "$major" ]] && { version_lt "$1" "$min"; return; }
        [[ ${min%%.*} -gt $newest ]] && newest=${min%%.*}
    done
    [[ $major -lt $newest ]]
}

# Runs on every invocation, so re-running setup brings an existing Mac up to
# the minimums above. Only upgrades formulae Homebrew already has; installs nothing.
ensure_security_minimums() {
    print_step "Checking security updates..."
    local prefix to_upgrade=() v f py brew_node=""
    prefix="$(brew --prefix)"

    if brew list node &>/dev/null; then
        brew_node="$prefix/opt/node/bin/node"
        v="$("$brew_node" --version 2>/dev/null || true)"; v="${v#v}"
        if [[ -n "$v" ]] && node_is_insecure "$v"; then to_upgrade+=("node"); fi
    fi
    # Node from somewhere else (nvm, the nodejs.org installer): not ours to change.
    if command_exists node && ! [[ -n "$brew_node" && "$(command -v node)" -ef "$brew_node" ]]; then
        v="$(node --version 2>/dev/null || true)"; v="${v#v}"
        if [[ -n "$v" ]] && node_is_insecure "$v"; then
            print_warning "Your Node $v ($(command -v node)) is missing security fixes and wasn't installed by Homebrew, so setup left it alone. Update it the way you installed it, to ${SECURITY_MIN_NODE// / or } or newer."
            WARNINGS+=("Node $v at $(command -v node) needs a security update (${SECURITY_MIN_NODE// / or } or newer)")
        fi
    fi

    if brew list certifi &>/dev/null; then
        v="$(brew list --versions certifi | awk '{print $NF}')"
        if version_lt "$v" "$SECURITY_MIN_CERTIFI"; then to_upgrade+=("certifi"); fi
    fi
    for f in $(brew list --formula -1 2>/dev/null | grep '^python@3\.' || true); do
        py="$prefix/opt/$f/bin/python${f#python@}"
        v="$("$py" -m pip --version 2>/dev/null | awk '{print $2}' || true)"
        if [[ -n "$v" ]] && version_lt "$v" "$SECURITY_MIN_PIP"; then to_upgrade+=("$f"); fi
    done

    if [[ ${#to_upgrade[@]} -eq 0 ]]; then
        print_success "Security updates: up to date"
        return 0
    fi
    print_info "Updating: ${to_upgrade[*]}"
    if HOMEBREW_NO_ASK=1 brew upgrade "${to_upgrade[@]}"; then
        hash -r 2>/dev/null || true
        print_success "Security updates installed"
    else
        print_warning "Some security updates failed"
        WARNINGS+=("Security updates failed: run  brew upgrade ${to_upgrade[*]}")
        return 0
    fi
    # bb's background services start workers with the Node they were launched
    # with (an old Homebrew Cellar path), so new bb sessions fail until bb restarts.
    if [[ " ${to_upgrade[*]} " == *" node "* && -d "$BB_APP" ]]; then
        print_warning "Quit and reopen bb so it picks up the new Node."
        WARNINGS+=("Quit and reopen bb so it picks up the new Node.")
    fi
}

ensure_early_tools() {
    print_step "Installing core tools (git, git-lfs, gh, jq, node, bun)..."

    if ! command_exists git;     then print_info "Installing git...";     brew install git     && record_formula_installed git;     fi
    print_success "git $(git --version | cut -d' ' -f3)"

    if ! command_exists git-lfs; then print_info "Installing git-lfs..."; brew install git-lfs && record_formula_installed git-lfs; fi
    git lfs install >/dev/null 2>&1
    print_success "git-lfs ready"

    if ! command_exists gh;      then print_info "Installing GitHub CLI..."; brew install gh   && record_formula_installed gh;      fi
    print_success "gh $(gh --version | head -1 | cut -d' ' -f3)"

    if ! command_exists jq;      then print_info "Installing jq...";      brew install jq      && record_formula_installed jq;      fi
    print_success "jq ready"

    # Node gives us npm, which we need to install global CLI tools like the
    # gws (Google Workspace) CLI in ensure_gws_cli. The Homebrew
    # node formula bundles npm, so this single install covers both.
    if ! command_exists npm;     then print_info "Installing Node (provides npm)..."; brew install node && record_formula_installed node; fi
    print_success "node $(node --version) / npm $(npm --version)"

    # Same for Bun, which lives in ~/.bun/bin.
    if [[ -x "$HOME/.bun/bin/bun" ]] && ! command_exists bun; then
        export PATH="$HOME/.bun/bin:$PATH"
    fi
    if command_exists bun; then
        print_success "bun $(bun --version)"
    else
        print_info "Installing Bun..."
        curl -fsSL https://bun.sh/install | bash
        export BUN_INSTALL="$HOME/.bun"
        export PATH="$BUN_INSTALL/bin:$PATH"
        if command_exists bun; then
            print_success "bun $(bun --version)"
            IL_BUN_INSTALLED=true
        else
            print_error "Bun installation failed"
            exit 1
        fi
    fi
}

ensure_github_auth() {
    print_step "Checking GitHub authentication..."

    if gh auth status &>/dev/null; then
        local gh_user
        gh_user=$(gh auth status 2>&1 | grep -o "Logged in to github.com account [^ ]*" | cut -d" " -f6 || echo "unknown")
        print_success "Already authenticated with GitHub as $gh_user"
    else
        # The old wording ("Opening browser...") hid that gh waits for Return
        # first; people waited, the code expired, and setup stopped (2026-09-28).
        # In GUI mode gh has no terminal, so it prints the code and URL without
        # waiting; the app shows the code large and opens the browser.
        if [[ "$IL_GUI" != 1 ]]; then
        echo ""
        echo -e "  ${BOLD}Sign in to GitHub:${NC}"
        echo "   1. A code like ABCD-1234 appears below. Copy it. It's here in Terminal, not in your email."
        echo "   2. Press Return. GitHub opens in your browser."
        echo "   3. Paste the code and click Authorize. This window carries on by itself."
        echo "   If no browser opens, go to github.com/login/device and paste the code there."
        echo ""
        fi

        local attempt attempts=3
        [[ "$IL_GUI" == 1 ]] && attempts=6   # the app's Retry stops gh to get a new code
        for attempt in $(seq 1 $attempts); do
            if gh auth login --web --git-protocol https --hostname github.com; then
                break
            fi
            if gui_skip_requested github; then
                step_skipped
                return 0
            fi
            if [[ $attempt -lt $attempts && "$IL_GUI" == 1 ]]; then
                print_info "GitHub sign-in didn't finish. Getting a new code..."
            elif [[ $attempt -lt 3 ]]; then
                print_warning "GitHub sign-in didn't finish. Codes expire after 15 minutes."
                printf "  Press Return to get a new code: " > /dev/tty
                read -r _ < /dev/tty || true
            fi
        done
        gh auth setup-git 2>/dev/null || true

        if gh auth status &>/dev/null; then
            print_success "GitHub authentication successful"
        elif [[ "$IL_GUI" == 1 ]]; then
            print_warning "GitHub sign-in didn't finish. Repos and IL's plugins need it: run IL Setup again."
            WARNINGS+=("GitHub sign-in not finished: open IL Setup again to retry")
        else
            print_error "GitHub authentication failed"
            print_info "Please try running: gh auth login"
            exit 1
        fi
    fi
}

ensure_git_identity() {
    print_step "Setting up Git commit identity..."

    local current_name current_email
    current_name=$(git config --global user.name 2>/dev/null || echo "")
    current_email=$(git config --global user.email 2>/dev/null || echo "")

    # Skip if already set to something sensible.
    # The "*.local" pattern is the OS default (user@hostname.local) — replace it.
    if [[ -n "$current_name" && -n "$current_email" && "$current_email" != *.local ]]; then
        print_success "Git identity already set ($current_name <$current_email>)"
        return 0
    fi

    if [[ "$current_email" == *.local ]]; then
        print_info "Existing email '$current_email' is an OS default — replacing with your GitHub identity"
    fi

    # Pull name and email from the authenticated GitHub account.
    local gh_name gh_email gh_login gh_id
    gh_name=$(gh api user --jq '.name // empty' 2>/dev/null || echo "")
    gh_email=$(gh api user --jq '.email // empty' 2>/dev/null || echo "")
    gh_login=$(gh api user --jq '.login // empty' 2>/dev/null || echo "")
    gh_id=$(gh api user --jq '.id // empty' 2>/dev/null || echo "")

    [[ -z "$gh_name" ]] && gh_name="$gh_login"

    # If the user keeps their email private, GitHub returns null.
    # Fall back to the privacy-preserving noreply address.
    if [[ -z "$gh_email" && -n "$gh_id" && -n "$gh_login" ]]; then
        gh_email="${gh_id}+${gh_login}@users.noreply.github.com"
        print_info "Your GitHub email is private — using $gh_email"
    fi

    if [[ -z "$gh_name" || -z "$gh_email" ]]; then
        print_warning "Could not determine Git identity from GitHub — skipping"
        print_info "Set manually: git config --global user.email \"you@example.com\""
        return 0
    fi

    git config --global user.name "$gh_name"
    git config --global user.email "$gh_email"
    print_success "Git identity set to $gh_name <$gh_email>"
}

install_shell_helpers() {
    print_step "Installing shell helpers..."
    local helpers=("ripgrep" "fd" "bat" "fzf" "git-delta")
    local to_install=() tool cmd
    for tool in "${helpers[@]}"; do
        cmd="$tool"
        case "$tool" in
            ripgrep)   cmd="rg" ;;
            git-delta) cmd="delta" ;;
        esac
        command_exists "$cmd" || to_install+=("$tool")
    done
    if [[ ${#to_install[@]} -eq 0 ]]; then
        print_success "Shell helpers already installed"
    else
        print_info "Installing: ${to_install[*]}"
        if brew install "${to_install[@]}"; then
            for _f in "${to_install[@]}"; do record_formula_installed "$_f"; done
            print_success "Shell helpers installed"
        else
            print_warning "Some shell helpers failed — continuing"
        fi
    fi
}

install_hq_extras() {
    print_step "Installing HQ media/doc tools..."
    local tools=(
        "marp-cli" "ghostscript" "ffmpeg" "exiftool" "yt-dlp" "pandoc"
        "imagemagick" "yq" "miller" "sd" "gawk" "coreutils" "parallel"
        "trash" "eza"
    )
    local to_install=() tool cmd
    for tool in "${tools[@]}"; do
        cmd="$tool"
        case "$tool" in
            "marp-cli")    cmd="marp" ;;
            "ghostscript") cmd="gs" ;;
            "imagemagick") cmd="magick" ;;
            "coreutils")   cmd="gtimeout" ;;
            "miller")      cmd="mlr" ;;
        esac
        command_exists "$cmd" || to_install+=("$tool")
    done
    if [[ ${#to_install[@]} -eq 0 ]]; then
        print_success "HQ tools already installed"
    else
        print_info "Installing: ${to_install[*]}"
        if brew install "${to_install[@]}"; then
            for _f in "${to_install[@]}"; do record_formula_installed "$_f"; done
            print_success "HQ tools installed"
        else
            print_warning "Some HQ tools failed — continuing"
        fi
    fi
}

repair_lfs_if_needed() {
    local dir="$1"
    local needs_repair=false
    local test_file="$dir/templates/powerpoint/irrational_labs_powerpoint_template_3.pptx"
    if [[ -f "$test_file" ]]; then
        local size
        size=$(stat -f%z "$test_file" 2>/dev/null || echo "0")
        [[ "$size" -lt "$LFS_MIN_SIZE" ]] && needs_repair=true
    else
        needs_repair=true
    fi
    if [[ "$needs_repair" == true ]]; then
        print_info "Downloading LFS files (this may take a few minutes)..."
        cd "$dir"
        git lfs install --local
        git lfs pull
        print_success "LFS files downloaded"
    else
        print_success "LFS files verified"
    fi
}

install_precommit_hook() {
    local dir="$1"
    cd "$dir"
    mkdir -p .git/hooks
    local hook_file=".git/hooks/pre-commit"
    cat > "$hook_file" << 'HOOK'
#!/bin/sh
PROJECT_ROOT=$(git rev-parse --show-toplevel)
if ! bun run "$PROJECT_ROOT/scripts/validate_filenames.ts" --staged --quiet; then
    printf "\n"
    printf "Commit rejected: One or more filenames contain Windows-incompatible characters.\n"
    printf "Please rename the files to remove invalid characters before committing.\n"
    printf "\n"
    exit 1
fi
exit 0
HOOK
    chmod +x "$hook_file"
    print_success "Pre-commit hook installed"
}

load_hq_secrets() {
    local dir="$1"
    cd "$dir"
    if [[ -f ".env" ]]; then
        print_info ".env already exists (run scripts/load_infisical_env.ts --force to refresh)"
    else
        print_info "Fetching secrets from Infisical..."
        if bun run scripts/load_infisical_env.ts; then
            print_success "Secrets loaded to .env"
        else
            WARNINGS+=("HQ: could not load Infisical secrets — ask an admin for access")
            print_warning "Could not load secrets — continuing"
        fi
    fi
}

setup_hq() {
    local dir="$1"
    print_step "Running HQ setup..."
    install_hq_extras
    repair_lfs_if_needed "$dir"
    cd "$dir"
    print_info "Running bun install..."
    bun install || WARNINGS+=("HQ: bun install failed")
    install_precommit_hook "$dir"
    load_hq_secrets "$dir"
    print_success "HQ setup complete"
}

setup_generic() {
    local dir="$1"
    local base
    base=$(basename "$dir")
    print_step "Running generic setup for $base..."
    cd "$dir"
    if [[ -f package.json ]]; then
        print_info "Found package.json — running bun install"
        bun install || WARNINGS+=("$base: bun install failed")
    fi
    if [[ -f .gitattributes ]] && grep -q "filter=lfs" .gitattributes 2>/dev/null; then
        print_info "Repo uses Git LFS — pulling LFS files"
        git lfs install --local >/dev/null 2>&1 || true
        git lfs pull || WARNINGS+=("$base: git lfs pull failed")
    fi
    if [[ ! -f .env ]]; then
        local example=""
        [[ -f .env.example ]] && example=".env.example"
        [[ -z "$example" && -f .env.sample ]] && example=".env.sample"
        if [[ -n "$example" ]]; then
            cp "$example" .env
            print_info "Created .env from $example — fill in secrets before use"
            WARNINGS+=("$base: created .env from $example — needs your secrets")
        fi
    fi
    print_success "$base ready — check its README for any extra setup"
}

clone_and_setup_repo() {
    local key="$1"
    local slug dir setup target
    slug=$(repo_field "$key" slug)
    dir=$(repo_field "$key" dir)
    setup=$(repo_field "$key" setup)
    target="$HOME/$dir"

    if [[ -z "$slug" ]]; then
        print_warning "Unknown repo key '$key' — skipping"
        return 0
    fi

    print_step "Setting up $slug..."

    if [[ -d "$target/.git" ]]; then
        print_info "Already cloned at $target — pulling latest"
        ( cd "$target" && git pull --ff-only ) || true
    else
        local parent created_dir=false
        parent="$(dirname "$target")"
        [[ -d "$parent" ]] || created_dir=true
        mkdir -p "$parent"
        if ! gh repo clone "$slug" "$target"; then
            WARNINGS+=("Could not clone $slug — check your GitHub access")
            print_error "Failed to clone $slug (continuing)"
            return 0
        fi
        record_repo_cloned "$target" "$created_dir"
        print_success "Cloned $slug"
    fi

    case "$setup" in
        hq)      setup_hq "$target" ;;
        generic) setup_generic "$target" ;;
        *)       setup_generic "$target" ;;
    esac
}

ensure_claude_code() {
    print_step "Checking Claude Code..."

    # Ensure ~/.local/bin is on PATH for this session
    export PATH="$HOME/.local/bin:$PATH"

    if command_exists claude; then
        print_success "Claude Code already installed"
    else
        print_info "Installing Claude Code..."
        curl -fsSL https://claude.ai/install.sh | bash

        # Re-add in case the installer overwrote PATH
        export PATH="$HOME/.local/bin:$PATH"

        if command_exists claude; then
            print_success "Claude Code installed"
            IL_CLAUDE_INSTALLED=true
        else
            print_error "Claude Code installation failed"
            print_info "Please try manually: curl -fsSL https://claude.ai/install.sh | bash"
            WARNINGS+=("Claude Code install failed — try manually: curl -fsSL https://claude.ai/install.sh | bash")
        fi
    fi

    # Persist ~/.local/bin in shell profile(s) so future terminals find claude.
    # Pick profiles based on $SHELL (not just what files exist) — otherwise a
    # bash user with a stock ~/.zshrc gets the PATH line written to a file
    # their shell never sources.
    local profiles=()
    case "${SHELL:-}" in
        */zsh)
            profiles=("$HOME/.zshrc")
            ;;
        */bash)
            profiles=("$HOME/.bash_profile" "$HOME/.bashrc")
            ;;
        *)
            # Unknown shell — cover the common macOS cases.
            profiles=("$HOME/.zshrc" "$HOME/.bash_profile")
            ;;
    esac

    local path_line='export PATH="$HOME/.local/bin:$PATH"'
    local wrote_any=false
    for shell_profile in "${profiles[@]}"; do
        if ! grep -qF '.local/bin' "$shell_profile" 2>/dev/null; then
            write_il_path_block "$shell_profile" "$path_line"
            print_success "Added ~/.local/bin to PATH in $(basename "$shell_profile")"
            wrote_any=true
        fi
    done

    if [[ "$wrote_any" == false ]]; then
        print_info "PATH already includes ~/.local/bin in your shell profile"
    fi

    # Final sanity check — fail loudly if claude still isn't resolvable, or is
    # there but doesn't run (a green tick has to mean a working Claude Code).
    hash -r 2>/dev/null || true
    if ! command_exists claude; then
        print_error "claude installed but not found on PATH"
        print_info "Open a new terminal, or run: source ${profiles[0]}"
        WARNINGS+=("Claude Code installed but not yet on PATH — open a new terminal to use it")
    elif ! claude --version </dev/null >/dev/null 2>&1; then
        print_error "Claude Code is at $(command -v claude) but doesn't run"
        print_info "Reinstall it: curl -fsSL https://claude.ai/install.sh | bash"
        WARNINGS+=("Claude Code doesn't run: reinstall with  curl -fsSL https://claude.ai/install.sh | bash")
    else
        print_success "Claude Code $(claude --version </dev/null 2>/dev/null | head -1) (command line, used by bb)"
    fi
}

# -----------------------------------------------------------------------------
# gws (Google Workspace) — the whole stack, installed here rather than assumed
# -----------------------------------------------------------------------------
# A working gws needs THREE things, and a teammate is broken if any one of them
# is missing:
#
#   1. the `gws` npm CLI                    -> ensure_gws_cli
#   2. the IL `gws` Claude Code plugin      -> ensure_il_claude_plugins
#      (supplies /gws:setup, the gws skill, and the destructive-op guard hook)
#   3. GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file  -> ensure_gws_keyring_env
#
# Between 2026-07-30 and now, (2) was left to the claude.ai org's "Installed by
# default" push and (3) was never installed at all. The org push did not reach
# teammates' machines, so people ended up with the bare CLI, no /gws:setup, and
# — for anyone who authed anyway — a keyring backend that silently eats their
# credentials. All three are installed explicitly here now. Do not "simplify"
# this back down to the npm install.

ensure_gws_keyring_env() {
    print_step "Installing the gws keyring guard..."

    # CRITICAL, non-negotiable. gws's default keyring backend (macOS Keychain)
    # silently DELETES ~/.config/gws/credentials.enc — a single invocation
    # without this var set can wipe an already-working login, and the failure
    # looks like "gws randomly stopped working" days later. The var must be set
    # for EVERY gws invocation, not just interactive ones, so this writes to:
    #
    #   ~/.zshenv   — read by ALL zsh invocations, including non-interactive
    #                 ones (cron, launchd, scripts). ~/.zshrc is NOT enough:
    #                 it is interactive-only, and cron jobs calling gws are
    #                 exactly the case that re-triggers the wipe.
    #   ~/.bash_profile + ~/.bashrc — same coverage for bash users.
    #   ~/.claude/settings.json "env" — covers Claude Code's own Bash calls
    #                 regardless of which shell/profile the user ends up in.
    local export_line='export GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file'
    local profiles=("$HOME/.zshenv" "$HOME/.bash_profile" "$HOME/.bashrc")
    local shell_profile wrote_any=false

    for shell_profile in "${profiles[@]}"; do
        # Create the file if absent — .zshenv in particular often doesn't exist
        # yet, and it is the one that matters most.
        [[ -f "$shell_profile" ]] || : > "$shell_profile"
        if grep -qF 'GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND' "$shell_profile" 2>/dev/null; then
            continue
        fi
        write_il_marker_block "$shell_profile" "gws" "$export_line" && wrote_any=true
        IL_GWS_ENV_PROFILES+=("$shell_profile")
    done

    if [[ "$wrote_any" == true ]]; then
        print_success "GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file added to your shell profiles"
    else
        print_info "Keyring guard already present in your shell profiles"
    fi

    # Belt and braces: also set it for Claude Code sessions directly, so the
    # guard holds even if the user's login shell never sources those profiles.
    local settings="$HOME/.claude/settings.json"
    mkdir -p "$HOME/.claude"
    [[ -f "$settings" ]] || echo '{}' > "$settings"
    if command_exists jq; then
        local tmp; tmp="$(mktemp)"
        if jq '.env["GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND"] = "file"' "$settings" > "$tmp" 2>/dev/null; then
            mv "$tmp" "$settings"
            IL_SETTINGS_TOUCHED=true
            print_success "Keyring guard set for Claude Code sessions too"
        else
            rm -f "$tmp"
            print_warning "Couldn't set the keyring guard in settings.json (left untouched)"
        fi
    fi

    # Make it true for the rest of THIS run as well — ensure_gws_cli and any
    # later gws call in this process must not run on the keychain backend.
    export GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file
}

ensure_il_claude_plugins() {
    print_step "Registering the Irrational Labs Claude Code plugins..."

    local claude_dir="$HOME/.claude"
    local settings="$claude_dir/settings.json"

    mkdir -p "$claude_dir"
    [[ -f "$settings" ]] || echo '{}' > "$settings"

    if ! command_exists jq; then
        print_warning "jq not available — skipping plugin registration"
        WARNINGS+=("IL plugins not registered (jq missing) — re-run this script once jq is installed")
        return 0
    fi

    # Registered explicitly rather than left to the claude.ai org's
    # "Installed by default" push. The org push is a nice-to-have that has not
    # proven reliable on fresh machines; this line is what actually guarantees
    # a teammate gets /gws:setup and the gws skill from the one setup command.
    # Registering it twice is harmless — Claude Code dedupes by marketplace name.
    #
    # Marketplace registration is always (re)set. Per-plugin enabled flags use
    # |= with a null-check so defaults are only set the FIRST time: if someone
    # has explicitly disabled a plugin, re-running leaves that decision intact.
    local tmp; tmp="$(mktemp)"
    if jq '
      .extraKnownMarketplaces["irrational-labs-plugins"] = {
        "source": {
          "source": "github",
          "repo": "IrrationalLabs-team/knowledge-work-plugins"
        }
      }
      | .enabledPlugins["gws@irrational-labs-plugins"]          |= (if . == null then true else . end)
      | .enabledPlugins["il-slides@irrational-labs-plugins"]    |= (if . == null then true else . end)
      | .enabledPlugins["key-behavior@irrational-labs-plugins"] |= (if . == null then true else . end)
    ' "$settings" > "$tmp" 2>/dev/null; then
        mv "$tmp" "$settings"
        IL_SETTINGS_TOUCHED=true
        print_success "IL plugin marketplace registered"
        print_info "Default-on: gws, il-slides, key-behavior"
        print_info "Available on demand: pipedrive, figma-port, my-chief-of-staff, il-qol"
        print_info "  install with: /plugin install <name>@irrational-labs-plugins"
    else
        rm -f "$tmp"
        print_warning "Couldn't write plugin registration to settings.json"
        WARNINGS+=("IL plugins not registered — settings.json may be malformed")
    fi
}

ensure_gws_cli() {
    print_step "Setting up the gws (Google Workspace) CLI..."

    # The npm CLI the gws plugin drives. (npm is guaranteed by
    # ensure_early_tools, which runs earlier in main.)
    if command_exists gws; then
        print_success "gws CLI $(gws --version 2>/dev/null | head -1 | cut -d' ' -f2)"
    elif command_exists npm; then
        print_info "Installing gws (Google Workspace) CLI..."
        if npm install -g @googleworkspace/cli >/dev/null 2>&1; then
            hash -r 2>/dev/null || true
            print_success "gws CLI installed"
            IL_GWS_INSTALLED=true
        else
            print_warning "gws CLI install failed"
            WARNINGS+=("gws CLI not installed — run: npm install -g @googleworkspace/cli")
        fi
    else
        print_warning "npm not available — skipping gws CLI install"
        WARNINGS+=("gws CLI not installed (npm missing) — run: npm install -g @googleworkspace/cli")
    fi
    print_info "Next: restart Claude Code, then run /gws:setup and sign in with @irrationallabs.com"
}

# -----------------------------------------------------------------------------
# Everyday apps: Claude, Slack, Zoom, Figma, Loom, Granola
# -----------------------------------------------------------------------------
# Installed with Homebrew casks; people sign in to them later on their own, so
# nothing here launches them. An app already in /Applications (or
# ~/Applications), however it got there, counts as done: never reinstall over
# someone's copy. Failures warn and move on.
# "claude" is the Claude desktop app (Claude Code's own step installs only the
# command-line tool bb uses). Figma and Loom: Abigail's first run, 2026-11-22.
# Wispr Flow was dropped 2026-11-30 (Chaning): IL uses Granola Voice Typing for
# dictation (https://docs.granola.ai/help-center/voice-typing/intro), so setup
# only points at it.
IL_APPS=("claude|Claude" "slack|Slack" "zoom|zoom.us" "figma|Figma" "loom|Loom" "granola|Granola")

app_display_name() { case "$1" in zoom.us) echo "Zoom" ;; *) echo "$1" ;; esac; }

# Download the chosen casks side by side with Homebrew's own concurrent
# downloader (one `brew fetch`, so no two brew processes race on its cache),
# then `brew install` each from the cache. Best effort: a download that fails
# here is retried by the install that follows. Older Homebrew ignores the
# variable and downloads one after another, as before.
fetch_casks_in_parallel() {
    local entry casks=() names=()
    for entry in "$@"; do casks+=("${entry%%|*}"); names+=("$(app_display_name "${entry#*|}")"); done
    local list; list="$(printf '%s, ' "${names[@]}")"
    print_info "Downloading ${list%, } at the same time..."
    HOMEBREW_DOWNLOAD_CONCURRENCY=auto brew fetch --cask "${casks[@]}" </dev/null || true
    print_info "Downloads finished; installing"
}

ensure_everyday_apps() {
    print_step "Installing everyday apps (Claude, Slack, Zoom, Figma, Loom, Granola)..."
    if ! command_exists brew; then
        print_warning "Homebrew isn't available, so the apps were skipped"
        return 0
    fi
    local entry cask app name chosen="${IL_SETUP_APPS:-all}"
    # GUI mode: the app shows them as checkboxes (installed ones greyed) and
    # answers with the casks to install, or "none".
    if [[ "$IL_GUI" == 1 ]]; then
        local list_json="[]" installed
        for entry in "${IL_APPS[@]}"; do
            cask="${entry%%|*}"; app="${entry#*|}"; name="$(app_display_name "$app")"
            installed=false
            [[ -d "/Applications/$app.app" || -d "$HOME/Applications/$app.app" ]] && installed=true
            list_json="$(echo "$list_json" | jq -c --arg c "$cask" --arg n "$name" --argjson i "$installed" \
                '. + [{cask: $c, name: $n, installed: $i}]')"
        done
        gui_mark ask apps "$list_json"
        read -r chosen < "${IL_SETUP_ANSWER_FIFO:-/dev/null}" || chosen=""
        [[ -z "$chosen" ]] && chosen="none"
    fi
    # Sort into done / skipped / to install, then download every app at once
    # (Abigail's run: four apps one after another was the longest wait).
    local to_install=()
    for entry in "${IL_APPS[@]}"; do
        cask="${entry%%|*}"; app="${entry#*|}"; name="$(app_display_name "$app")"
        if [[ -d "/Applications/$app.app" || -d "$HOME/Applications/$app.app" ]]; then
            print_success "$name already installed"
            gui_mark app "$cask" ok "$name"
            continue
        fi
        # IL_SETUP_APPS (or the app's answer): "all", "none", or casks like "slack,zoom".
        if [[ "$chosen" != "all" && ",$chosen," != *",$cask,"* ]]; then
            print_info "$name skipped (your choice)"
            gui_mark app "$cask" skip "$name"
            continue
        fi
        gui_mark app "$cask" start "$name"
        to_install+=("$entry")
    done
    print_info "For dictation, turn on Granola Voice Typing: in Granola, open Settings → Voice typing and turn it on. Then hold fn (🌐), speak, and let go."
    [[ ${#to_install[@]} -eq 0 ]] && return 0
    fetch_casks_in_parallel "${to_install[@]}"
    for entry in "${to_install[@]}"; do
        cask="${entry%%|*}"; app="${entry#*|}"; name="$(app_display_name "$app")"
        print_info "Installing $name..."
        if brew install --cask "$cask" </dev/null && [[ -d "/Applications/$app.app" || -d "$HOME/Applications/$app.app" ]]; then
            record_cask_installed "$cask"
            print_success "$name installed"
            gui_mark app "$cask" ok "$name"
        else
            print_warning "Couldn't install $name. Get it from its website, or run IL Setup again later."
            WARNINGS+=("$name not installed: download it from its website, or run IL Setup again")
            gui_mark app "$cask" fail "$name"
        fi
    done
}

# -----------------------------------------------------------------------------
# Sign-ins (GUI mode only)
# -----------------------------------------------------------------------------
# IL Setup.app signs people in to Claude and Google here, before bb opens, so
# its "You're set up" is true and bb's first-run screen shows Claude Code as
# ready. Each opens the browser; the app shows a note beside it and comes back
# to the front when the step ends. The Terminal path leaves both to IL Setup in
# bb, which has its own sign-in buttons.

claude_signed_in() {
    command_exists claude && claude auth status --json 2>/dev/null | jq -e '.loggedIn == true' >/dev/null 2>&1
}

ensure_claude_signin() {
    print_step "Signing in to Claude..."
    export PATH="$HOME/.local/bin:$PATH"
    if ! command_exists claude; then
        print_warning "Claude Code isn't installed, so there's nothing to sign in to yet"
        return 0
    fi
    if claude_signed_in; then
        print_success "Already signed in to Claude"
        return 0
    fi
    # The app runs `claude auth login` itself, on a terminal it owns: the
    # browser hands back through localhost, and if someone lands on Claude's
    # "paste this code" page the app types the code in. (Run from here, with no
    # stdin, the code page was a dead end: Chaning's run, 2026-10-17.)
    print_info "Your browser opens Claude's sign-in page. Sign in with your IL account and approve."
    gui_mark ask claude-login
    local reply=""
    read -r reply < "${IL_SETUP_ANSWER_FIFO:-/dev/null}" || reply=""
    if claude_signed_in; then
        print_success "Signed in to Claude"
    elif [[ "$reply" == "skip" ]]; then
        step_skipped
    else
        print_warning "Claude sign-in didn't finish. Finish it in IL Setup in bb."
        WARNINGS+=("Claude sign-in not finished: use IL Setup in bb, or run IL Setup again")
    fi
}

# Slack, Figma and Granola as Claude connectors (spec:
# ~/Assistant/docs/2026-10-17-il-setup-connectors.md). IL Setup.app checks
# `claude mcp list`, offers Connect / Sign in per connector, and answers
# "done" or "later" through the answer FIFO. Skippable: bb doesn't need them,
# and IL Setup in bb keeps asking (its Finish-setup list).
ensure_connectors() {
    print_step "Connecting Slack, Figma and Granola..."
    if ! claude_signed_in; then
        print_warning "Sign in to Claude first; IL Setup in bb offers these connectors again"
        return 0
    fi
    gui_mark ask connectors
    local reply=""
    read -r reply < "${IL_SETUP_ANSWER_FIFO:-/dev/null}" || reply=""
    if [[ "$reply" == "done" ]]; then
        print_success "Slack, Figma and Granola connected"
    else
        step_skipped
    fi
}

google_signed_in() {
    command_exists gws && gws auth status 2>/dev/null \
        | jq -e '(.encrypted_credentials_exists or .plain_credentials_exists) and ((.scope_count // 0) > 0)' >/dev/null 2>&1
}

# The IL OAuth client and the narrow scope list live in the IL gws Claude Code
# plugin (IrrationalLabs-team/knowledge-work-plugins, gws/scripts). That plugin
# isn't downloaded until Claude Code first runs, so fetch its two files with gh
# (signed in by now; the repo is private to IL) and run the same script /gws:setup runs.
ensure_google_signin() {
    print_step "Signing in to Google..."
    export GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file
    if ! command_exists gws; then
        print_warning "The gws CLI isn't installed, so Google sign-in waits for IL Setup in bb"
        return 0
    fi
    if google_signed_in; then
        print_success "Already signed in to Google"
        return 0
    fi
    local tmp repo="IrrationalLabs-team/knowledge-work-plugins"
    tmp="$(mktemp -d)"
    if ! gh api "repos/$repo/contents/gws/scripts/auth-setup.sh" -H "Accept: application/vnd.github.raw" > "$tmp/auth-setup.sh" 2>/dev/null \
       || ! gh api "repos/$repo/contents/gws/scripts/client_secret.json" -H "Accept: application/vnd.github.raw" > "$tmp/client_secret.json" 2>/dev/null; then
        rm -rf "$tmp"
        print_warning "Couldn't fetch IL's Google sign-in files. Finish it in IL Setup in bb."
        WARNINGS+=("Google sign-in not finished: use IL Setup in bb")
        return 0
    fi
    print_info "Your browser opens Google's sign-in page. Use your @irrationallabs.com account and click Allow."
    gui_mark expect browser google
    local attempt
    for attempt in 1 2 3; do
        bash "$tmp/auth-setup.sh" </dev/null || true
        google_signed_in && break
        if gui_skip_requested google-signin; then
            rm -rf "$tmp"
            step_skipped
            return 0
        fi
        [[ "$IL_GUI" == 1 ]] || break   # only the app's Retry starts it again
    done
    rm -rf "$tmp"
    if google_signed_in; then
        print_success "Signed in to Google"
    else
        print_warning "Google sign-in didn't finish. Finish it in IL Setup in bb."
        WARNINGS+=("Google sign-in not finished: use IL Setup in bb, or run IL Setup again")
    fi
}

# -----------------------------------------------------------------------------
# bb, plus the IL Setup plugin inside it
# -----------------------------------------------------------------------------
# Official bb from its GitHub releases (checksum-verified), then the IL plugin
# installed through bb's own CLI, so bb's auto-updates keep working and the
# plugin keeps its own update channel.
# bb (~190 MB) is installed last, but nothing stops it downloading early:
# start_bb_prefetch runs right after the core tools, so the download overlaps
# the GitHub, Claude and Google sign-ins (Abigail's run, 2026-11-22: about two
# minutes of waiting on the bb step). ensure_bb still checks the SHA-512 from
# the same manifest, and falls back to downloading itself if this didn't finish.
IL_BB_PREFETCH_DIR=""
IL_BB_PREFETCH_PID=""
start_bb_prefetch() {
    [[ "$(uname -m)" == "arm64" && ! -d "$BB_APP" ]] || return 0
    IL_BB_PREFETCH_DIR="$(mktemp -d)" || return 0
    (
        trap - EXIT
        set +e
        base="https://github.com/get-bb/bb/releases/latest/download"
        curl -fsSL -o "$IL_BB_PREFETCH_DIR/latest-mac.yml" "$base/latest-mac.yml" || exit 1
        zip="$(awk '/^path:/{print $2}' "$IL_BB_PREFETCH_DIR/latest-mac.yml")"
        [[ -n "$zip" && "$zip" != */* ]] || exit 1
        curl -fsSL -o "$IL_BB_PREFETCH_DIR/$zip.part" "$base/$zip" || exit 1
        mv "$IL_BB_PREFETCH_DIR/$zip.part" "$IL_BB_PREFETCH_DIR/$zip" && touch "$IL_BB_PREFETCH_DIR/done"
    ) </dev/null >/dev/null 2>&1 &
    IL_BB_PREFETCH_PID=$!
}

# finish_bb_prefetch [dir]: wait for the background download; with a dir, move
# the manifest and zip into it and succeed if they're there. Always cleans up.
finish_bb_prefetch() {
    local into="${1:-}" ok=1 zip
    [[ -n "$IL_BB_PREFETCH_DIR" ]] || return 1
    if [[ -n "$IL_BB_PREFETCH_PID" ]]; then
        if [[ -n "$into" ]] && kill -0 "$IL_BB_PREFETCH_PID" 2>/dev/null; then
            print_info "Finishing bb's download (it started in the background earlier)..."
        fi
        if [[ -z "$into" ]]; then stop_bb_prefetch; fi
        wait "$IL_BB_PREFETCH_PID" 2>/dev/null || true
        IL_BB_PREFETCH_PID=""
    fi
    if [[ -n "$into" && -f "$IL_BB_PREFETCH_DIR/done" ]]; then
        zip="$(awk '/^path:/{print $2}' "$IL_BB_PREFETCH_DIR/latest-mac.yml" 2>/dev/null || true)"
        if [[ -n "$zip" && -f "$IL_BB_PREFETCH_DIR/$zip" ]] \
           && mv "$IL_BB_PREFETCH_DIR/latest-mac.yml" "$IL_BB_PREFETCH_DIR/$zip" "$into/"; then
            ok=0
        fi
    fi
    rm -rf "$IL_BB_PREFETCH_DIR"; IL_BB_PREFETCH_DIR=""
    return $ok
}

stop_bb_prefetch() {
    [[ -n "$IL_BB_PREFETCH_PID" ]] || return 0
    pkill -P "$IL_BB_PREFETCH_PID" 2>/dev/null || true
    kill "$IL_BB_PREFETCH_PID" 2>/dev/null || true
}

ensure_bb() {
    print_step "Setting up bb..."

    if [[ "$(uname -m)" != "arm64" ]]; then
        print_warning "bb's Mac app needs an Apple Silicon Mac; skipping"
        WARNINGS+=("bb not installed: this Mac isn't Apple Silicon")
        return 0
    fi

    if [[ -d "$BB_APP" ]]; then
        print_success "bb already installed"
        finish_bb_prefetch || true
    else
        local base="https://github.com/get-bb/bb/releases/latest/download"
        local manifest="" zip="" want got tmp
        tmp="$(mktemp -d)"
        # Use the copy start_bb_prefetch downloaded during the sign-ins, if it finished.
        if finish_bb_prefetch "$tmp"; then
            manifest="$(cat "$tmp/latest-mac.yml")"
            zip="$(printf '%s\n' "$manifest" | awk '/^path:/{print $2}')"
            print_success "bb was downloaded in the background"
        else
            if ! manifest="$(curl -fsSL "$base/latest-mac.yml")"; then
                rm -rf "$tmp"
                print_warning "Couldn't reach bb's download page; skipping bb"
                WARNINGS+=("bb not installed: download failed. Re-run this command to retry.")
                return 0
            fi
            zip="$(printf '%s\n' "$manifest" | awk '/^path:/{print $2}')"
            print_info "Downloading bb (about 190 MB)..."
            if ! curl -fL --progress-bar -o "$tmp/$zip" "$base/$zip"; then
                rm -rf "$tmp"
                print_warning "bb download failed; skipping"
                WARNINGS+=("bb not installed: download failed. Re-run this command to retry.")
                return 0
            fi
        fi
        want="$(printf '%s\n' "$manifest" | awk '/^sha512:/{print $2}')"
        got="$(shasum -a 512 "$tmp/$zip" | awk '{print $1}' | xxd -r -p | base64)"
        if [[ -z "$want" || "$got" != "$want" ]]; then
            rm -rf "$tmp"
            print_error "The bb download didn't match its published checksum; not installing it"
            WARNINGS+=("bb not installed: checksum mismatch. Re-run this command; if it repeats, tell Chaning.")
            return 0
        fi
        ditto -x -k "$tmp/$zip" "$tmp/app"
        mv "$tmp/app/bb.app" /Applications/ 2>/dev/null || sudo mv "$tmp/app/bb.app" /Applications/
        rm -rf "$tmp"
        IL_BB_INSTALLED=true
        print_success "bb installed"
    fi

    # Make `bb` a command in Terminal. The CLI ships inside the app and isn't
    # on PATH, but the IL Setup skill tells people and agents to run `bb il …`.
    # ~/.local/bin is already on PATH (Claude Code's installer uses it).
    mkdir -p "$HOME/.local/bin"
    if [[ ! -e "$HOME/.local/bin/bb" ]]; then
        ln -s "$BB_CLI" "$HOME/.local/bin/bb" && print_success "bb command available in new Terminal windows"
    fi

    print_info "Opening bb and waiting for it to start..."
    open "$BB_APP"
    # Wait for bb's server, not just the app: `bb status` succeeds before the
    # server is listening, and a plugin install then fails with "Cannot connect
    # to BB server" (seen on a fresh Mac, 2026-09-28). `plugin list` needs it.
    local i
    for i in $(seq 1 90); do
        "$BB_CLI" plugin list >/dev/null 2>&1 && break
        sleep 2
    done
    if ! "$BB_CLI" plugin list >/dev/null 2>&1; then
        print_warning "bb didn't finish starting, so the IL Setup plugin wasn't added"
        WARNINGS+=("IL Setup not added to bb: open bb, then re-run this command")
        return 0
    fi

    if "$BB_CLI" plugin list 2>/dev/null | grep -q '^il@'; then
        print_success "IL Setup plugin already in bb"
    else
        print_info "Adding IL's plugin catalog and the IL Setup plugin to bb..."
        if ! "$BB_CLI" marketplace list 2>/dev/null | grep -q 'il-plugins'; then
            "$BB_CLI" marketplace add "$BB_MARKETPLACE_SOURCE" >/tmp/il-bb-plugin-install.log 2>&1 || true
        fi
        if "$BB_CLI" plugin install "$BB_PLUGIN_ENTRY" --yes >>/tmp/il-bb-plugin-install.log 2>&1; then
            print_success "IL Setup added to bb (left sidebar)"
        else
            print_warning "Couldn't add the IL Setup plugin (details: /tmp/il-bb-plugin-install.log)"
            WARNINGS+=("IL Setup not added to bb: re-run this command, or send Chaning /tmp/il-bb-plugin-install.log")
        fi
    fi

    # IL's default bb plugins are installed, not left as toggles to find
    # (Chaning, 2026-10-16). Assistant, Pocket and Talk to BB stay opt-in.
    local entry
    for entry in $BB_DEFAULT_PLUGINS; do
        if ! "$BB_CLI" plugin list 2>/dev/null | grep -q "^${entry%@*}@"; then
            print_info "Adding ${entry%@*} to bb..."
            if "$BB_CLI" plugin install "$entry" --yes >>/tmp/il-bb-plugin-install.log 2>&1; then
                print_success "Added ${entry%@*} to bb"
            else
                print_warning "Couldn't add ${entry%@*} to bb; IL Setup in bb offers it again"
            fi
        fi
    done

    # Every repo cloned above becomes a bb project, so bb opens on IL's work.
    add_repos_to_bb

    # IL Setup goes first in bb's navigation and is never tucked into "More",
    # so people find it (Chaning's VM run, 2026-10-16: a bare briefcase icon).
    pin_il_setup_in_bb
}

pin_il_setup_in_bb() {
    local panel="il/setup" order visible
    order="$("$BB_CLI" settings ui get sidebar.pluginPanelOrder --json 2>/dev/null | jq -c '.value // []' 2>/dev/null || echo '[]')"
    order="$(echo "${order:-[]}" | jq -c --arg p "$panel" '[$p] + map(select(. != $p))' 2>/dev/null || echo "[\"$panel\"]")"
    "$BB_CLI" settings ui set sidebar.pluginPanelOrder "$order" >/dev/null 2>&1 || true
    visible="$("$BB_CLI" settings ui get sidebar.visiblePluginPanels --json 2>/dev/null | jq -c '.value' 2>/dev/null || echo null)"
    if [[ -n "$visible" && "$visible" != "null" ]]; then
        visible="$(echo "$visible" | jq -c --arg p "$panel" 'if index($p) then . else . + [$p] end')"
        "$BB_CLI" settings ui set sidebar.visiblePluginPanels "$visible" >/dev/null 2>&1 || true
    fi
    print_success "IL Setup pinned first in bb's sidebar"
}

add_repos_to_bb() {
    local key dir name target existing
    existing="$("$BB_CLI" project list --json 2>/dev/null | jq -r '.[]?.sources[]?.path' 2>/dev/null || true)"
    for key in "${SELECTED_KEYS[@]:-}"; do
        [[ -z "$key" ]] && continue
        dir="$(repo_field "$key" dir)"; name="$(repo_field "$key" name)"
        target="$HOME/$dir"
        [[ -d "$target/.git" ]] || continue
        if printf '%s\n' "$existing" | grep -qxF "$target"; then
            print_info "$name is already a bb project"
        elif "$BB_CLI" project create --name "$name" --root "$target" >/dev/null 2>&1; then
            print_success "$name added to bb"
        else
            print_warning "Couldn't add $name to bb; add it from IL Setup in bb"
        fi
    done
}

load_manifest() {
    print_step "Loading repo list..."
    local fetched=""
    fetched=$(curl -fsSL "$SETUP_RAW_BASE/repos.json" 2>/dev/null || echo "")
    if [[ -n "$fetched" ]] && echo "$fetched" | jq empty >/dev/null 2>&1; then
        REPOS_JSON="$fetched"
        print_success "Repo list loaded"
    else
        REPOS_JSON="$EMBEDDED_REPOS_JSON"
        print_warning "Couldn't fetch repo list — using built-in default (HQ only)"
    fi
}

# repo_field <key> <field>  -> prints the field value (empty if not found)
repo_field() {
    echo "$REPOS_JSON" | jq -r --arg k "$1" --arg f "$2" \
        '.repos[] | select(.key==$k) | .[$f] // empty'
}

all_repo_keys() {
    echo "$REPOS_JSON" | jq -r '.repos[].key'
}

select_repos() {
    SELECTED_KEYS=()

    if [[ "$FLAG_BASE_ONLY" == true ]]; then
        print_info "Base-only mode — no repositories will be cloned"
        return 0
    fi

    # Non-interactive: keys passed via --repos
    if [[ -n "$FLAG_REPOS" ]]; then
        local IFS=','
        local k
        for k in $FLAG_REPOS; do
            k=$(echo "$k" | tr -d '[:space:]')
            [[ -z "$k" ]] && continue
            if [[ -n "$(repo_field "$k" key)" ]]; then
                SELECTED_KEYS+=("$k")
            else
                print_warning "Unknown repo key '$k' — skipping"
            fi
        done
        return 0
    fi

    # Interactive: build the access-filtered list
    print_step "Checking which repos you can access..."
    local keys=() names=() descs=() sizes=()
    local key slug
    while IFS= read -r key; do
        [[ -z "$key" ]] && continue
        slug=$(repo_field "$key" slug)
        if gh repo view "$slug" >/dev/null 2>&1; then
            keys+=("$key")
            names+=("$(repo_field "$key" name)")
            descs+=("$(repo_field "$key" description)")
            sizes+=("$(repo_field "$key" size)")
        fi
    done <<EOF
$(all_repo_keys)
EOF

    # Fallback: if access couldn't be verified for anything, show the full list.
    if [[ ${#keys[@]} -eq 0 ]]; then
        print_warning "Couldn't verify repo access — showing the full list"
        while IFS= read -r key; do
            [[ -z "$key" ]] && continue
            keys+=("$key")
            names+=("$(repo_field "$key" name)")
            descs+=("$(repo_field "$key" description)")
            sizes+=("$(repo_field "$key" size)")
        done <<EOF
$(all_repo_keys)
EOF
    fi

    # GUI mode: hand the list to the app and read its answer (comma-separated
    # keys, or "none") from stdin.
    if [[ "$IL_GUI" == 1 ]]; then
        local list_json="[]" i
        for i in "${!keys[@]}"; do
            list_json="$(echo "$list_json" | jq -c --arg k "${keys[$i]}" --arg n "${names[$i]}" \
                --arg d "${descs[$i]}" --arg s "${sizes[$i]:-}" --arg slug "$(repo_field "${keys[$i]}" slug)" \
                --argjson first "$([[ $i -eq 0 ]] && echo true || echo false)" \
                '. + [{key: $k, name: $n, description: $d, size: $s, slug: $slug, default: $first}]')"
        done
        gui_mark ask repos "$list_json"
        # The answer comes through a FIFO, not stdin: the app runs this script
        # with stdin closed so no installer can block on a hidden question.
        local reply=""
        read -r reply < "${IL_SETUP_ANSWER_FIFO:-/dev/null}" || reply=""
        if [[ -z "$reply" || "$reply" == "none" ]]; then
            step_skipped
            return 0
        fi
        FLAG_REPOS="$reply"
        local IFS=','
        local k name
        for k in $FLAG_REPOS; do
            if [[ "$k" == gh:* ]]; then
                # Any IL repo the person can see, from the app's "Show more"
                # (gh repo list IrrationalLabs-team): set up like a generic repo.
                name="${k#gh:}"
                [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
                REPOS_JSON="$(echo "$REPOS_JSON" | jq -c --arg k "$k" --arg n "$name" \
                    '.repos += [{key: $k, name: $n, slug: ("IrrationalLabs-team/" + $n), dir: $n, setup: "generic"}]')"
                SELECTED_KEYS+=("$k")
            elif [[ -n "$(repo_field "$k" key)" ]]; then
                SELECTED_KEYS+=("$k")
            fi
        done
        return 0
    fi

    # Render the menu to the terminal (stdin is the piped script, so use /dev/tty).
    {
        echo ""
        echo "Which repositories do you want to clone?"
        local i num
        for i in "${!keys[@]}"; do
            num=$((i + 1))
            if [[ -n "${sizes[$i]:-}" ]]; then
                printf "  %d) %s — %s (%s download)\n" "$num" "${names[$i]}" "${descs[$i]}" "${sizes[$i]}"
            else
                printf "  %d) %s — %s\n" "$num" "${names[$i]}" "${descs[$i]}"
            fi
        done
        echo "  0) None (base tools only)"
        echo ""
        printf "Enter numbers separated by spaces or commas (default: 1): "
    } > /dev/tty

    local answer=""
    read -r answer < /dev/tty || answer=""
    [[ -z "$answer" ]] && answer="1"
    answer="${answer//,/ }"

    local tok idx
    for tok in $answer; do
        if [[ "$tok" == "0" ]]; then
            SELECTED_KEYS=()
            return 0
        fi
        if [[ "$tok" =~ ^[0-9]+$ ]]; then
            idx=$((tok - 1))
            if [[ $idx -ge 0 && $idx -lt ${#keys[@]} ]]; then
                SELECTED_KEYS+=("${keys[$idx]}")
            else
                print_warning "Ignoring out-of-range choice: $tok"
            fi
        fi
    done
}


verify_setup() {
    print_step "Verifying setup..."
    local all_good=true cmd
    local critical=("git" "git-lfs" "gh" "bun" "jq" "node" "npm" "brew")
    for cmd in "${critical[@]}"; do
        if command_exists "$cmd"; then
            print_success "$cmd"
        else
            print_error "$cmd not found"
            all_good=false
        fi
    done
    if command_exists claude; then
        print_success "claude"
    else
        print_warning "claude not in PATH (may need terminal restart)"
    fi
    [[ "$all_good" == true ]] && return 0 || return 1
}

print_completion() {
    echo ""
    echo -e "${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "${GREEN}${BOLD}  Setup Complete!${NC}"
    echo -e "${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"

    if [[ ${#WARNINGS[@]} -gt 0 ]]; then
        echo ""
        echo -e "${YELLOW}${BOLD}Heads up — a few things need attention:${NC}"
        local w
        for w in "${WARNINGS[@]}"; do
            echo -e "  ${YELLOW}•${NC} $w"
        done
    fi

    echo ""
    echo -e "${BOLD}Next steps:${NC}"
    if [[ -d "$BB_APP" ]]; then
        echo "  1. Go to bb (it's open). Click IL Setup in the left sidebar."
        echo "  2. Finish the sign-ins there: Claude, then Google."
    else
        echo "  1. Use the NEW Terminal window that just opened. Type:  claude"
    fi
    echo ""
    if [[ "$IL_GUI" == 1 ]]; then
        gui_mark finished
        return 0
    fi
    # This window can't see the tools it just installed (a shell only reads its
    # settings when it starts), so hand people a fresh one instead of an error.
    open -a Terminal "$HOME" 2>/dev/null || true
    echo -e "  A new Terminal window just opened. ${BOLD}Use that one${NC}; this one doesn't know about the new tools yet."
    echo ""
    echo -e "${BOLD}If you run into issues:${NC}"
    echo "  • Re-run this script to repair problems"
    echo "  • Ask Chaning or Kristen for help"
    echo ""
}

il_receipt_path() {
    echo "${IL_SETUP_RECEIPT:-$HOME/.config/il-setup/receipt.json}"
}

record_formula_installed() { IL_FORMULAE_INSTALLED+=("$1"); }
record_cask_installed()    { IL_CASKS_INSTALLED+=("$1"); }
record_path_profile()      { IL_PATH_PROFILES+=("$1"); }
record_repo_cloned()       { IL_REPOS_CLONED+=("$1|$2"); }   # path, created_dir(true/false)

# Read state we are about to overwrite. Prefer values already saved in the
# receipt (so re-runs keep the ORIGINAL pre-setup state), else read live.
capture_prior_state() {
    local path; path="$(il_receipt_path)"
    if command_exists jq && [[ -f "$path" ]] && [[ "$(jq -r 'has("git_identity_prior")' "$path" 2>/dev/null)" == "true" ]]; then
        IL_PRIOR_GIT_NAME="$(jq -r '.git_identity_prior.name // ""' "$path")"
        IL_PRIOR_GIT_EMAIL="$(jq -r '.git_identity_prior.email // ""' "$path")"
    else
        IL_PRIOR_GIT_NAME="$(git config --global user.name 2>/dev/null || echo "")"
        IL_PRIOR_GIT_EMAIL="$(git config --global user.email 2>/dev/null || echo "")"
    fi
    if command_exists jq && [[ -f "$path" ]] && [[ "$(jq -r 'has("gh_was_authenticated_before")' "$path" 2>/dev/null)" == "true" ]]; then
        IL_GH_AUTHED_BEFORE="$(jq -r '.gh_was_authenticated_before' "$path")"
    elif gh auth status >/dev/null 2>&1; then
        IL_GH_AUTHED_BEFORE="true"
    else
        IL_GH_AUTHED_BEFORE="false"
    fi
}

# Serialize in-memory receipt state to disk. Merges with any existing receipt so
# re-runs accumulate; prior-state fields are written only if not already present.
write_receipt() {
    command_exists jq || { print_warning "jq unavailable — skipping setup receipt"; return 0; }
    local path; path="$(il_receipt_path)"
    mkdir -p "$(dirname "$path")"
    [[ -f "$path" ]] || echo '{}' > "$path"

    local formulae_json casks_json profiles_json repos_json gwsenv_json
    formulae_json="$(printf '%s\n' "${IL_FORMULAE_INSTALLED[@]:-}" | jq -R 'select(length>0)' | jq -s .)"
    casks_json="$(printf '%s\n' "${IL_CASKS_INSTALLED[@]:-}"   | jq -R 'select(length>0)' | jq -s .)"
    profiles_json="$(printf '%s\n' "${IL_PATH_PROFILES[@]:-}"   | jq -R 'select(length>0)' | jq -s .)"
    gwsenv_json="$(printf '%s\n' "${IL_GWS_ENV_PROFILES[@]:-}"  | jq -R 'select(length>0)' | jq -s .)"
    repos_json="$(printf '%s\n' "${IL_REPOS_CLONED[@]:-}" \
        | jq -R 'select(length>0) | split("|") | {path: .[0], created_dir: (.[1]=="true")}' | jq -s .)"

    local tmp; tmp="$(mktemp)"
    jq \
        --argjson formulae "$formulae_json" \
        --argjson casks "$casks_json" \
        --argjson profiles "$profiles_json" \
        --argjson gwsenv "$gwsenv_json" \
        --argjson repos "$repos_json" \
        --arg settings "$IL_SETTINGS_TOUCHED" \
        --arg brew "$IL_BREW_INSTALLED" \
        --arg bun "$IL_BUN_INSTALLED" \
        --arg claude "$IL_CLAUDE_INSTALLED" \
        --arg gws "$IL_GWS_INSTALLED" \
        --arg bbapp "$IL_BB_INSTALLED" \
        --arg gname "$IL_PRIOR_GIT_NAME" \
        --arg gemail "$IL_PRIOR_GIT_EMAIL" \
        --arg ghbefore "$IL_GH_AUTHED_BEFORE" \
        '
        .schema_version = 1
        | .formulae_installed_by_us = (((.formulae_installed_by_us // []) + $formulae) | unique)
        | .casks_installed_by_us = (((.casks_installed_by_us // []) + $casks) | unique)
        | .path_edits = (((.path_edits // []) + $profiles) | unique)
        | .gws_env_edits = (((.gws_env_edits // []) + $gwsenv) | unique)
        | .repos_cloned = (((.repos_cloned // []) + $repos) | unique_by(.path))
        | .brew_installed_by_us       = ((.brew_installed_by_us // false)       or ($brew == "true"))
        | .bun_installed_by_us        = ((.bun_installed_by_us // false)        or ($bun == "true"))
        | .claude_code_installed_by_us= ((.claude_code_installed_by_us // false) or ($claude == "true"))
        | .gws_cli_installed_by_us    = ((.gws_cli_installed_by_us // false)    or ($gws == "true"))
        | .bb_app_installed_by_us     = ((.bb_app_installed_by_us // false)     or ($bbapp == "true"))
        | (if (has("git_identity_prior")) then . else .git_identity_prior = {name: $gname, email: $gemail} end)
        | (if (has("gh_was_authenticated_before")) then . else .gh_was_authenticated_before = ($ghbefore == "true") end)
        ' "$path" > "$tmp" && mv "$tmp" "$path"
}

# Append a marker-delimited block to a profile, once. The marker is keyed so a
# profile can carry several independent il-setup blocks (PATH, gws env, ...)
# without one suppressing the others. Key "" keeps the original unkeyed marker
# so machines bootstrapped before this change still uninstall cleanly.
#   write_il_marker_block <profile> <key> <line>
write_il_marker_block() {
    local profile="$1" key="$2" line="$3"
    local open close
    if [[ -n "$key" ]]; then
        open="# >>> il-setup:$key >>>"; close="# <<< il-setup:$key <<<"
    else
        open="# >>> il-setup >>>";      close="# <<< il-setup <<<"
    fi
    if grep -qF "$open" "$profile" 2>/dev/null; then
        return 1
    fi
    {
        echo ""
        echo "$open"
        echo "$line"
        echo "$close"
    } >> "$profile"
    return 0
}

# Append a marker-delimited PATH block to a profile, once, and record it so the
# uninstaller can remove exactly this block.
write_il_path_block() {
    local profile="$1" line="$2"
    if grep -qF '# >>> il-setup >>>' "$profile" 2>/dev/null; then
        return 0
    fi
    {
        echo ""
        echo "# >>> il-setup >>>"
        echo "$line"
        echo "# <<< il-setup <<<"
    } >> "$profile"
    record_path_profile "$profile"
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

clone_selected_repos() {
    if [[ ${#SELECTED_KEYS[@]} -gt 0 ]]; then          # guard: bash 3.2 + set -u
        local k
        set +e
        for k in "${SELECTED_KEYS[@]}"; do
            clone_and_setup_repo "$k"
        done
        set -e
    else
        print_info "No repositories selected — base tools only"
    fi
}

main() {
    parse_args "$@"

    echo ""
    echo -e "${BOLD}Irrational Labs — Setup${NC}"
    echo -e "This will install your dev tools, then ask which repos to clone."
    echo ""

    check_macos
    trap il_on_exit EXIT
    il_step password ensure_sudo            # the one password prompt, with instructions
    il_step devtools ensure_xcode_cli
    il_step homebrew ensure_homebrew ensure_security_minimums   # every run: upgrade Homebrew's node/python/certifi if below the minimums
    il_step tools    ensure_early_tools     # step 3: git, git-lfs, gh, jq, bun
    start_bb_prefetch                       # bb downloads during the sign-ins below, not at the end
    capture_prior_state                     # record pre-setup git identity + gh auth state
    il_step github   ensure_github_auth     # step 4
    il_step identity ensure_git_identity
    il_step claude   ensure_claude_code     # step 5: Claude available before anything that can fail
    # The keyring guard MUST precede any gws call (see ensure_gws_keyring_env).
    il_step gws      ensure_gws_keyring_env ensure_gws_cli
    il_step plugins  ensure_il_claude_plugins
    il_step repos    load_manifest select_repos install_shell_helpers clone_selected_repos   # steps 6-7
    if [[ "$IL_GUI" == 1 ]]; then
        il_step claude-signin ensure_claude_signin
        il_step connectors    ensure_connectors
        il_step google-signin ensure_google_signin
    fi
    il_step apps     ensure_everyday_apps
    il_step bb       ensure_bb

    echo ""
    write_receipt               # persist what this run changed (for the uninstaller)
    IL_CUR_STEP=verify; IL_STEP_WARNED=false; gui_mark step verify start
    if verify_setup; then gui_mark step verify ok; else print_warning "Setup completed with some issues"; gui_mark step verify warn; fi
    IL_CUR_STEP=""
    print_completion
}

# Run main unless this file is being sourced (e.g. by tests).
(return 0 2>/dev/null) || main "$@"
