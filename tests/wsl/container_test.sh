#!/bin/bash
# Runs in a fresh Ubuntu container from tests/wsl_test.sh. Quick mode exercises
# the shared Node planner and WSL-specific output without building Stow or sudo.
set -u

MODE=${1:-full}
case "$MODE" in
  quick|full) ;;
  *) printf 'unknown WSL test mode: %s\n' "$MODE" >&2; exit 2 ;;
esac

PASS=0
FAIL=0
run_case() {
  name=$1
  shift
  if "$@"; then
    PASS=$((PASS + 1))
    printf 'ok - %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf 'not ok - %s\n' "$name" >&2
  fi
}

contains() {
  case "$1" in
    *"$2"*) return 0 ;;
    *) printf 'expected output to contain: %s\n--- output ---\n%s\n' "$2" "$1" >&2; return 1 ;;
  esac
}

apt_installed() {
  test "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = 'installed'
}

apt-get -qq update >/dev/null || exit 1
if test "$MODE" = quick; then
  apt-get -qq install -y git jq nodejs >/dev/null 2>&1 || exit 1
else
  apt-get -qq install -y sudo ca-certificates curl git make perl >/dev/null 2>&1 || exit 1
  # Use Stow 2.4 for --dotfiles on directories (2.3.1 fails the installer's probe).
  curl -fsSL -o /tmp/stow.tar.gz https://ftp.gnu.org/gnu/stow/stow-2.4.1.tar.gz || exit 1
  mkdir -p /tmp/stow-src
  tar -xzf /tmp/stow.tar.gz -C /tmp/stow-src --strip-components=1 || exit 1
  (cd /tmp/stow-src && ./configure --prefix=/usr/local >/dev/null 2>&1 && make install >/dev/null 2>&1) || exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/kaisian-wsl-test.XXXXXX") || exit 1
chmod 755 "$WORK"
trap 'rm -rf -- "$WORK"' EXIT

make_fixture_repo() {
  FIXTURE_REPO="$WORK/dotfiles-fixture"
  mkdir -p "$FIXTURE_REPO/home/dot-config/zsh" \
    "$FIXTURE_REPO/prompt-default" "$FIXTURE_REPO/prompt-pure"
  printf '# shared zshrc\n' > "$FIXTURE_REPO/home/dot-zshrc"
  printf '# shared aliases\n' > "$FIXTURE_REPO/home/dot-config/zsh/aliases"
  for prompt in default pure; do
    printf '# %s prompt\n' "$prompt" > "$FIXTURE_REPO/prompt-$prompt/dot-prompt"
  done
  cat <<'JSON' > "$FIXTURE_REPO/.kaisian.json"
{
  "schema": 2,
  "groups": [
    { "name": "home", "description": { "en": "Home files", "zh-TW": "Home files" } },
    { "name": "prompt-default", "kind": "prompt", "description": { "en": "Default prompt", "zh-TW": "Default prompt" } },
    { "name": "prompt-pure", "kind": "prompt", "brew": ["gitstatus", "ghostty"], "description": { "en": "Pure prompt", "zh-TW": "Pure prompt" } }
  ],
  "profiles": { "default": ["home", "prompt-default"] },
  "fonts": [
    {
      "cask": "font-sauce-code-pro-nerd-font",
      "family": "SauceCodePro NFM",
      "nerd_font": "SourceCodePro",
      "description": { "en": "Source Code Pro Nerd Font", "zh-TW": "Source Code Pro Nerd Font" }
    }
  ],
  "brew": [
    { "name": "ripgrep", "description": { "en": "Search", "zh-TW": "Search" } },
    { "name": "ghostty", "cask": true, "tap": { "name": "mac/terminal", "trusted": true }, "description": { "en": "Terminal", "zh-TW": "Terminal" } },
    {
      "name": "gitstatus",
      "tap": { "name": "romkatv/gitstatus", "trusted": true },
      "description": { "en": "Git status daemon", "zh-TW": "Git status daemon" }
    }
  ],
  "features": [
    {
      "name": "wsl-safe",
      "brew": [
        { "name": "safe-formula" },
        { "name": "feature-cask", "cask": true }
      ],
      "description": { "en": "WSL-safe tools", "zh-TW": "WSL-safe tools" }
    },
    {
      "name": "karabiner-ime",
      "macos": true,
      "brew": [{ "name": "karabiner-elements", "cask": true }],
      "description": { "en": "macOS keyboard feature", "zh-TW": "macOS keyboard feature" }
    }
  ]
}
JSON
  (
    cd "$FIXTURE_REPO" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name 'WSL Fixture'
    git add .
    git commit -q -m 'WSL fixture'
    git branch -M wsl-fixture
  ) || return 1
  chmod -R a+rX "$FIXTURE_REPO"
  printf 'https://github.com/kaisian-tests/wsl-dotfiles=%s\n' "$FIXTURE_REPO" > "$WORK/git-map"
  chmod 644 "$WORK/git-map"
}

make_fixture_repo || exit 1

if test "$MODE" = quick; then
  quick_common_planner_case() {
    test -x /usr/bin/node && test -x /usr/bin/jq || return 1
    (
      export KAISIAN_TESTING=1
      export KAISIAN_MISE_EXEC=/repo/tests/fixtures/fake-mise
      . /repo/setup.sh

      test_home="$WORK/quick-home"
      mkdir -p "$test_home" "$WORK/plan-sandbox"
      HOME="$test_home"
      PHYSICAL_HOME="$test_home"
      CHECKOUT_DIR="$FIXTURE_REPO"
      SANDBOX="$WORK/plan-sandbox"
      STATE_ROOT="$WORK/state"
      LOCK_DIR=''
      BACKUP_ROOT=''
      PLATFORM='wsl'
      JQ_EXEC=/usr/bin/jq
      RUN_TIMESTAMP='20300101T000000Z'
      DRY_RUN=0
      STOW_ONLY=0
      SELECTED_FONT=''
      SELECTED_BREW='ripgrep'
      SELECTED_LANGS=''
      SELECTED_AGENTS=''
      SELECTED_FEATURES='wsl-safe'
      SELECTED_MULTILINE='true'
      SELECTED_SHOW_TIME='false'
      MISE_TOOLS=''
      LANGUAGE='en'
      XDG_CONFIG_HOME="$test_home/.config"
      SELECTION_MODE='prompt'
      SELECTION_VALUE='prompt-pure'

      plan_manifest "$FIXTURE_REPO/.kaisian.json" "$FIXTURE_REPO" || exit 1
      test "$(cat "$SANDBOX/selected.txt")" = "$(printf 'home\nprompt-pure')" || exit 1
      test "$(cat "$SANDBOX/fonts.tsv")" = "$(printf 'font-sauce-code-pro-nerd-font\tSauceCodePro NFM')" || exit 1

      out=$( ( SELECTED_BREW=ghostty SELECTED_FEATURES='' validate_custom_selections ) 2>&1)
      status=$?
      test "$status" -ne 0 && contains "$out" "cask 'ghostty' is macOS-only" || exit 1
      out=$( ( SELECTED_BREW='' SELECTED_FEATURES=karabiner-ime validate_custom_selections ) 2>&1)
      status=$?
      test "$status" -ne 0 && contains "$out" "Feature 'karabiner-ime' is macOS-only" || exit 1

      validate_custom_selections || exit 1
      generate_install_inputs || exit 1
      brewfile="$STATE_ROOT/$RUN_TIMESTAMP/Brewfile"
      test -f "$brewfile" || exit 1
      contains "$(cat "$brewfile")" 'tap "romkatv/gitstatus", trusted: true' || exit 1
      contains "$(cat "$brewfile")" 'brew "romkatv/gitstatus/gitstatus"' || exit 1
      contains "$(cat "$brewfile")" 'brew "safe-formula"' || exit 1
      case "$(cat "$brewfile")" in *'cask "'*|*'mac/terminal'*|*'feature-cask'*) exit 1 ;; esac

      write_prompt_preferences || exit 1
      test "$(cat "$test_home/.config/zsh/kaisian-prompt.zsh")" = \
        "$(printf 'KAISIAN_PROMPT_MULTILINE=true\nKAISIAN_PROMPT_SHOW_TIME=false')" || exit 1
      exit 0
    )
  }

  run_case 'WSL Node planner, feature/cask restrictions, trusted tap, and prompt preferences' quick_common_planner_case
  printf '%s passed; %s failed\n' "$PASS" "$FAIL"
  test "$FAIL" -eq 0
  exit $?
fi

useradd -m -s /bin/bash tai || exit 1
chown -R tai:tai "$FIXTURE_REPO"
echo 'tai ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tai
echo '5.15.167.4-microsoft-standard-WSL2' > /tmp/osrelease
chmod 644 /tmp/osrelease
touch "$WORK/agent-urls"
chown tai:tai "$WORK/agent-urls"

make_offline_agent_downloader() {
  cat <<'EOF' > "$WORK/agent-downloader"
#!/bin/bash
set -eu
case "$1" in
  https://chatgpt.com/codex/install.sh) agent=codex ;;
  https://claude.ai/install.sh) agent=claude ;;
  https://pi.dev/install.sh) agent=pi ;;
  https://omp.sh/install) agent=omp ;;
  *) exit 67 ;;
esac
printf '%s\n' "$1" >> "$KAISIAN_AGENT_URL_LOG"
printf 'mkdir -p "$HOME/.local/share/wsl-agent-fixtures"\nprintf "%%s\\n" "%s" >> "$HOME/.local/share/wsl-agent-fixtures/installed"\n' "$agent" > "$2"
EOF
  chmod 755 "$WORK/agent-downloader"
}

as_wsl_user() {
  wsl_home=${KAISIAN_WSL_TEST_HOME:-/home/tai}
  install -d -o tai -g tai "$wsl_home"
  sudo -u tai -H env \
    HOME="$wsl_home" \
    KAISIAN_TESTING=1 \
    KAISIAN_OSRELEASE_FILE=/tmp/osrelease \
    KAISIAN_BREW_EXEC=/repo/tests/fixtures/fake-brew \
    KAISIAN_BREW_LOG=/tmp/brew.log \
    KAISIAN_MISE_EXEC=/repo/tests/fixtures/fake-mise \
    KAISIAN_GIT_EXEC=/repo/tests/fixtures/fake-git \
    KAISIAN_FAKE_GIT_MAP="$WORK/git-map" \
    KAISIAN_AGENT_DOWNLOADER="$WORK/agent-downloader" \
    KAISIAN_AGENT_URL_LOG="$WORK/agent-urls" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    PATH=/usr/local/bin:/usr/bin:/bin \
    bash -c '. /repo/setup.sh; main "$@"' kaisian-wsl-test "$@"
}

non_wsl_linux_is_rejected() {
  out=$(sudo -u tai -H bash /repo/setup.sh --yes --dry-run 2>&1) && return 1
  contains "$out" 'requires macOS or WSL'
}

root_is_rejected() {
  out=$(env KAISIAN_OSRELEASE_FILE=/tmp/osrelease HOME=/root bash /repo/setup.sh --yes --dry-run 2>&1) && return 1
  contains "$out" 'not root'
}

font_flag_is_rejected() {
  out=$(as_wsl_user --yes --font font-sauce-code-pro-nerd-font 2>&1) && return 1
  contains "$out" 'setup.ps1 installs the font'
}

dry_run_on_fresh_ubuntu_installs_nothing() {
  out=$(as_wsl_user --yes --dry-run 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
  contains "$out" 'Would bootstrap: sudo apt-get install -y' || return 1
  contains "$out" 'nodejs jq zsh' || return 1
  contains "$out" 'Stopping the dry run here' || return 1
  ! apt_installed jq && ! apt_installed nodejs && ! apt_installed zsh
}

full_run_bootstraps_wsl_and_stows_dotfiles() {
  make_offline_agent_downloader
  : > "$WORK/agent-urls"
  out=$(as_wsl_user --yes \
    --repo kaisian-tests/wsl-dotfiles --ref wsl-fixture \
    --prompt prompt-pure --brew ripgrep --langs python --features wsl-safe \
    --agents codex,claude,pi,omp --multiline true --show-time false 2>&1) || {
      printf '%s\n' "$out" >&2
      return 1
    }
  for pkg in build-essential procps curl file git nodejs jq zsh; do
    apt_installed "$pkg" || { printf 'apt package %s missing\n' "$pkg" >&2; return 1; }
  done
  test -x /usr/bin/node || { echo '/usr/bin/node is missing' >&2; return 1; }
  test "$(getent passwd tai | cut -d: -f7)" = '/usr/bin/zsh' || { echo 'login shell is not zsh' >&2; return 1; }
  test -L /home/tai/.zshrc || { echo '~/.zshrc was not stowed' >&2; return 1; }
  test -L /home/tai/.config/zsh/aliases || { echo 'fixture zsh config was not stowed' >&2; return 1; }

  brewfile=$(cat /home/tai/.local/state/kaisian/*/Brewfile)
  contains "$brewfile" 'brew "ripgrep"' || return 1
  contains "$brewfile" 'tap "romkatv/gitstatus", trusted: true' || return 1
  contains "$brewfile" 'brew "romkatv/gitstatus/gitstatus"' || return 1
  contains "$brewfile" 'brew "safe-formula"' || return 1
  case "$brewfile" in *'cask "'*|*'feature-cask'*) printf 'WSL Brewfile contains casks:\n%s\n' "$brewfile" >&2; return 1 ;; esac
  test "$(cat /home/tai/.config/zsh/kaisian-prompt.zsh)" = \
    "$(printf 'KAISIAN_PROMPT_MULTILINE=true\nKAISIAN_PROMPT_SHOW_TIME=false')" || return 1

  test "$(cat /home/tai/.local/share/wsl-agent-fixtures/installed)" = \
    "$(printf 'codex\nclaude\npi\nomp')" || return 1
  test "$(wc -l < "$WORK/agent-urls" | tr -d ' ')" -eq 4 || return 1
  contains "$(cat /tmp/brew.log)" 'bundle --file='
}

macos_only_selections_are_rejected() {
  out=$(KAISIAN_WSL_TEST_HOME="$WORK/cask-home" as_wsl_user --yes \
    --repo kaisian-tests/wsl-dotfiles --ref wsl-fixture --brew ghostty 2>&1) && return 1
  contains "$out" "cask 'ghostty' is macOS-only" || return 1
  out=$(KAISIAN_WSL_TEST_HOME="$WORK/feature-home" as_wsl_user --yes \
    --repo kaisian-tests/wsl-dotfiles --ref wsl-fixture --features karabiner-ime 2>&1) && return 1
  contains "$out" "Feature 'karabiner-ime' is macOS-only"
}

rerun_skips_apt_and_chsh() {
  out=$(as_wsl_user --yes --repo kaisian-tests/wsl-dotfiles --ref wsl-fixture \
    --prompt prompt-pure --langs python 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
  case "$out" in
    *'Installing missing tools'*|*'Default login shell'*) printf 'rerun repeated bootstrap:\n%s\n' "$out" >&2; return 1 ;;
  esac
  return 0
}

run_case 'non-WSL Linux is rejected' non_wsl_linux_is_rejected
run_case 'root is rejected in WSL' root_is_rejected
run_case '--font is rejected in WSL' font_flag_is_rejected
run_case 'dry run on fresh Ubuntu previews Node, jq, and zsh without installing' dry_run_on_fresh_ubuntu_installs_nothing
run_case 'WSL e2e uses the local fixture repo/ref, stows files, and installs AI CLIs offline' full_run_bootstraps_wsl_and_stows_dotfiles
run_case 'macOS-only casks and features are rejected in WSL' macos_only_selections_are_rejected
run_case 'rerun skips apt install and chsh' rerun_skips_apt_and_chsh
printf '%s passed; %s failed\n' "$PASS" "$FAIL"
test "$FAIL" -eq 0
