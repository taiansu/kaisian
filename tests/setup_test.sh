#!/bin/bash
set -u

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/kaisian-test.XXXXXX") || exit 1
ROOT=$(cd -P "$ROOT" && pwd -P)
trap 'rm -rf -- "$ROOT"' EXIT HUP INT TERM
SCRIPT=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd -P)/setup.sh
/bin/bash "${SCRIPT%/*}/scripts/assemble-setup.sh" --check || exit 1
TRACE_LOG="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)/tmp/last-command-trace.log"
/bin/mkdir -p "$(dirname "$TRACE_LOG")" 2>/dev/null || true
: > "$TRACE_LOG"
export KAISIAN_GIT_TRACE_LOG="$TRACE_LOG"
export KAISIAN_MISE_EXEC="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)/fixtures/fake-mise"
export KAISIAN_BREW_EXEC="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)/fixtures/fake-brew"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Test User"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test User"
export GIT_COMMITTER_EMAIL="test@example.com"
unset XDG_CONFIG_HOME XDG_STATE_HOME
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

assert_status() {
  expected=$1
  shift
  "$@"
  actual=$?
  test "$actual" -eq "$expected"
}

assert_contains() {
  haystack=$1
  needle=$2
  case "$haystack" in
    *"$needle"*) return 0 ;;
    *) return 1 ;;
  esac
}

assert_not_exists() {
  target=$1
  if test -e "$target" || test -L "$target"; then
    return 1
  fi
  return 0
}

make_home() {
  h=$(mktemp -d "$ROOT/home.XXXXXX")
  (cd -P "$h" && pwd -P)
}

make_fake_bin() {
  dir=$(mktemp -d "$ROOT/fakebin.XXXXXX")
  dir=$(cd -P "$dir" && pwd -P)
  cat << 'EOF' > "$dir/uname"
#!/bin/bash
printf 'Darwin\n'
EOF
  chmod +x "$dir/uname"
  printf '%s\n' "$dir"
}
make_behavioral_mock_stow() {
  local mock_bin="$1"
  /bin/mkdir -p "$mock_bin"
  cat << 'EOF' > "$mock_bin/stow"
#!/bin/bash
set -u
dir=""
target=""
simulate=0
compat=0
dotfiles=0
no_folding=0
ignore_regex=""
restow_pkgs=""
delete_pkgs=""

while test $# -gt 0; do
  case "$1" in
    -d) dir=$2; shift 2 ;;
    -t) target=$2; shift 2 ;;
    --dotfiles) dotfiles=1; shift ;;
    --no-folding) no_folding=1; shift ;;
    --simulate) simulate=1; shift ;;
    --compat) compat=1; shift ;;
    --ignore=*) ignore_regex=${1#--ignore=}; shift ;;
    -R) restow_pkgs="$restow_pkgs $2"; shift 2 ;;
    -D) delete_pkgs="$delete_pkgs $2"; shift 2 ;;
    *) restow_pkgs="$restow_pkgs $1"; shift ;;
  esac
done

if test "$simulate" -eq 1; then
  exit 0
fi

ignore_file="${HOME-}/.stow-global-ignore"
builtin_ignore=0
if test -z "${HOME-}" || test ! -f "$ignore_file"; then
  builtin_ignore=1
elif test -s "$ignore_file"; then
  printf 'Non-empty .stow-global-ignore is unsupported in fake stow\n' >&2
  exit 1
fi

for pkg in $restow_pkgs; do
  pkg_dir="$dir/$pkg"
  test -d "$pkg_dir" || continue

  if test "$no_folding" -eq 0; then
    for item in "$pkg_dir"/*; do
      test -e "$item" || continue
      iname=${item##*/}
      if test "$builtin_ignore" -eq 1; then
        case "$iname" in
          README*|LICENSE*|COPYING*|'*~'|'#*#') continue ;;
        esac
      fi
      tname="$iname"
      if test "$dotfiles" -eq 1; then
        case "$iname" in
          dot-*) tname=".${iname#dot-}" ;;
        esac
      fi
      ln -sf "$item" "$target/$tname"
    done
  else
    (
      cd "$pkg_dir"
      find . -type f | while read -r file; do
        rel="${file#./}"
        fname=${rel##*/}
        if test "$builtin_ignore" -eq 1; then
          case "$fname" in
            README*|LICENSE*|COPYING*|'*~'|'#*#') continue ;;
          esac
        fi
        if test -n "$ignore_regex"; then
          if printf '%s\n' "$rel" | grep -Eq "$ignore_regex"; then
            continue
          fi
        fi
        old_ifs=$IFS
        IFS='/'
        set -f
        set -- $rel
        set +f
        IFS=$old_ifs
        transformed=""
        for comp in "$@"; do
          c="$comp"
          if test "$dotfiles" -eq 1; then
            case "$comp" in
              dot-*) c=".${comp#dot-}" ;;
            esac
          fi
          transformed="$transformed/$c"
        done
        tgt_file="$target$transformed"
        mkdir -p "$(dirname "$tgt_file")"
        ln -sf "$pkg_dir/$rel" "$tgt_file"
      done
    )
  fi
done

for pkg in $delete_pkgs; do
  pkg_dir="$dir/$pkg"
  if test "$compat" -eq 1; then
    if test -d "$target"; then
      (
        cd "$target"
        find . -type l | while read -r link; do
          dest=$(readlink "$link" 2>/dev/null || true)
          case "$dest" in
            "$pkg_dir"/*|"$pkg_dir")
              rm -f "$link"
              ;;
          esac
        done
      )
    fi
  else
    if test -d "$pkg_dir"; then
      (
        cd "$pkg_dir"
        find . -type f | while read -r file; do
          rel="${file#./}"
          old_ifs=$IFS
          IFS='/'
          set -f
          set -- $rel
          set +f
          IFS=$old_ifs
          transformed=""
          for comp in "$@"; do
            c="$comp"
            if test "$dotfiles" -eq 1; then
              case "$comp" in
                dot-*) c=".${comp#dot-}" ;;
              esac
            fi
            transformed="$transformed/$c"
          done
          tgt_file="$target$transformed"
          rm -f "$tgt_file"
        done
      )
    fi
  fi
done
exit 0
EOF
  chmod +x "$mock_bin/stow"
}

# 1. --help succeeds when git/stow/fzf are absent
help_without_tools_case() {
  fake_bin=$(make_fake_bin)
  test_home=$(make_home)
  output=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --help 2>&1) || return 1
  assert_contains "$output" 'setup.sh [OPTIONS]' || return 1
  assert_contains "$output" '--interactive' || return 1
  assert_contains "$output" '--multiline true|false' || return 1
  assert_contains "$output" '--show-time true|false'
}

# 2. --prompt/--profile/--groups/--interactive/--all reject every pair
selection_mutual_exclusion_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  pairs=(
    "--prompt prompt-pure --profile minimal"
    "--prompt prompt-pure --groups shell"
    "--prompt prompt-pure --interactive"
    "--prompt prompt-pure --all"
    "--profile minimal --groups shell"
    "--profile minimal --interactive"
    "--profile minimal --all"
    "--groups shell --interactive"
    "--groups shell --all"
    "--interactive --all"
  )
  for pair in "${pairs[@]}"; do
    output=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" $pair 2>&1)
    status=$?
    test "$status" -ne 0 || return 1
    assert_contains "$output" 'Selection flags (--prompt, --profile, --groups, --interactive, --all) are mutually exclusive.' || return 1
  done
  return 0
}

# 3. unknown arguments and missing values fail with exact diagnostics
unknown_and_missing_values_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # Unknown arguments
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --unknown 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "Unknown argument: --unknown" || return 1

  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" -x 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "Unknown argument: -x" || return 1

  # Missing values
  missing_val_pairs=(
    "--prompt"
    "--prompt="
    "--profile"
    "--profile="
    "--groups"
    "--groups="
    "--repo"
    "--repo="
    "--ref"
    "--ref="
    "--dir"
    "--dir="
    "--lang"
    "--lang="
    "--agents"
    "--agents="
    "--multiline"
    "--multiline="
    "--show-time"
    "--show-time="
  )
  for opt in "${missing_val_pairs[@]}"; do
    out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" $opt 2>&1)
    test $? -ne 0 || return 1
    opt_name=${opt%=*}
    assert_contains "$out" "Option '$opt_name' requires a non-empty value." || return 1
  done
  for opt in --multiline --show-time; do
    out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" "$opt" "" 2>&1)
    test $? -ne 0 || return 1
    assert_contains "$out" "Option '$opt' requires a non-empty value." || return 1
  done
  return 0
}

# 4. --lang accepts only en and zh-TW
lang_validation_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # Invalid explicit languages
  for invalid_lang in "fr" "zh" "de" "en-US" "zh-CN"; do
    out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang "$invalid_lang" 2>&1)
    test $? -ne 0 || return 1
    assert_contains "$out" "Invalid language '$invalid_lang'. Supported: en, zh-TW." || return 1

    out_eq=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" "--lang=$invalid_lang" 2>&1)
    test $? -ne 0 || return 1
    assert_contains "$out_eq" "Invalid language '$invalid_lang'. Supported: en, zh-TW." || return 1
  done

  # Valid explicit languages without --help short-circuit:
  out_en=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang en --unknown 2>&1)
  assert_contains "$out_en" "Error: Unknown argument: --unknown" || return 1

  out_zh=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang zh-TW --unknown 2>&1)
  assert_contains "$out_zh" "錯誤: 未知的參數：--unknown" || return 1

  out_en_eq=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang=en --unknown 2>&1)
  assert_contains "$out_en_eq" "Error: Unknown argument: --unknown" || return 1

  out_zh_eq=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang=zh-TW --unknown 2>&1)
  assert_contains "$out_zh_eq" "錯誤: 未知的參數：--unknown" || return 1
  return 0
}

# 5. LC_ALL > LC_MESSAGES > LANG > English fallback
locale_precedence_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # Explicit --lang en overrides zh_TW environment
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="zh_TW.UTF-8" /bin/bash "$SCRIPT" --lang en --unknown 2>&1)
  assert_contains "$out" "Error" || return 1

  # Explicit --lang zh-TW overrides English environment
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="C" /bin/bash "$SCRIPT" --lang zh-TW --unknown 2>&1)
  assert_contains "$out" "錯誤" || return 1

  # LC_ALL overrides LC_MESSAGES and LANG
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="C" LC_MESSAGES="zh_TW.UTF-8" LANG="zh_TW.UTF-8" /bin/bash "$SCRIPT" --unknown 2>&1)
  assert_contains "$out" "Error" || return 1

  # LC_MESSAGES overrides LANG
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="" LC_MESSAGES="zh_TW.UTF-8" LANG="C" /bin/bash "$SCRIPT" --unknown 2>&1)
  assert_contains "$out" "錯誤" || return 1

  # LANG takes effect when LC_ALL and LC_MESSAGES are empty
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="" LC_MESSAGES="" LANG="zh_TW.UTF-8" /bin/bash "$SCRIPT" --unknown 2>&1)
  assert_contains "$out" "錯誤" || return 1

  # Default fallback is English
  out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="" LC_MESSAGES="" LANG="" /bin/bash "$SCRIPT" --unknown 2>&1)
  assert_contains "$out" "Error" || return 1
  return 0
}

# 6. zh, zh_TW.UTF-8, and zh-Hant select zh-TW text
chinese_locale_variants_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  variants=("zh" "zh_TW.UTF-8" "zh-Hant" "zh_CN.UTF-8" "zh_HK")
  for var in "${variants[@]}"; do
    out=$(env -i HOME="$test_home" PATH="$fake_bin" LC_ALL="$var" /bin/bash "$SCRIPT" --unknown 2>&1)
    assert_contains "$out" "錯誤" || {
      printf 'Failed for locale variant: %s\n' "$var" >&2
      return 1
    }
  done
  return 0
}

# 7. prerequisites bootstrap reporting and validation
missing_prerequisites_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  # Missing plutil dies
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  status=$?
  test "$status" -ne 0 || return 1
  assert_contains "$out" "plutil" || return 1
  ln -s /usr/bin/plutil "$fake_bin/plutil"

  # Under --dry-run, reports bootstrap for brew and missing tools
  out_dry=$(env -i HOME="$test_home" PATH="$fake_bin" KAISIAN_BREW_EXEC="" /bin/bash "$SCRIPT" --dry-run --dir "$test_home/dotfiles" 2>&1)
  assert_contains "$out_dry" "Would bootstrap" || return 1

  # Interactive mode requires fzf
  fake_brew="$(dirname "$SCRIPT")/tests/fixtures/fake-brew"
  out_fzf=$(env -i HOME="$test_home" PATH="$fake_bin" KAISIAN_BREW_EXEC="$fake_brew" KAISIAN_GIT_EXEC="/bin/sh" KAISIAN_STOW_EXEC="/bin/sh" KAISIAN_FZF_EXEC="" /bin/bash "$SCRIPT" --interactive --dir "$test_home/dotfiles" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out_fzf" "fzf" || return 1
  return 0
}

# 8. relative, missing, symlinked, unowned, or unwritable HOME fails
home_validation_case() {
  fake_bin=$(make_fake_bin)

  # Relative HOME
  out=$(env -i HOME="relative/home" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "HOME directory is invalid" || return 1

  # Missing HOME
  out=$(env -i HOME="$ROOT/nonexistent_home" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "HOME directory is invalid" || return 1

  # Symlinked HOME
  real_h=$(make_home)
  sym_h="$ROOT/sym_home"
  ln -s "$real_h" "$sym_h"
  out=$(env -i HOME="$sym_h" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "HOME directory is invalid" || return 1

  # Unwritable HOME
  unwritable_h=$(make_home)
  chmod 500 "$unwritable_h"
  out=$(env -i HOME="$unwritable_h" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "HOME directory is invalid" || return 1
  chmod 700 "$unwritable_h"

  # Unowned HOME using root-owned, readable/writable/searchable sticky /private/tmp (reaches owner UID check)
  out=$(env -i HOME="/private/tmp" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "HOME directory is invalid" || return 1
  return 0
}

# 9. existing /private/tmp/kaisian-$UID.lock fails and is never removed
existing_lock_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"

  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    mkdir -m 0700 "$lock_dir" || exit 1
    test_lock_ino=$(/usr/bin/stat -f '%d %i' "$lock_dir" 2>/dev/null)
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_lock_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    touch "$lock_dir/existing_marker"

    out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "Failed to acquire lock at" || exit 1

    # Verify lock directory and marker are still intact
    test -d "$lock_dir" || exit 1
    test -f "$lock_dir/existing_marker" || exit 1
    exit 0
  ) || return 1
  return 0
}

# 10. runs with different TMPDIR values contend on the same fixed lock
tmpdir_lock_contention_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"

  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    mkdir -m 0700 "$lock_dir" || exit 1
    test_lock_ino=$(/usr/bin/stat -f '%d %i' "$lock_dir" 2>/dev/null)
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_lock_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    out=$(env -i TMPDIR="$ROOT/custom_tmp" HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "Failed to acquire lock at /private/tmp/kaisian-$uid.lock" || exit 1
    exit 0
  ) || return 1
  return 0
}

# 11. checkout/state paths equal to, above, or below the lock fail; sibling paths pass
path_overlap_with_lock_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"

  # Equals lock
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "$lock_dir" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # Ancestor of lock (/private/tmp)
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "/private/tmp" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # Descendant of lock
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "$lock_dir/sub" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # Dot, dotdot, and doubled-slash aliases of lock
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "/private/tmp/./kaisian-$uid.lock" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "/private/tmp/kaisian-$uid.lock/../kaisian-$uid.lock" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "/private/tmp//kaisian-$uid.lock" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # Symlink + .. alias pointing into sandbox/lock
  symlink_target="$lock_dir/sandbox"
  symlink_path="$ROOT/to-sandbox"
  ln -s "$symlink_target" "$symlink_path"
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "$symlink_path/.." 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # State root descendant of lock
  out=$(env -i HOME="$test_home" XDG_STATE_HOME="$lock_dir" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  out=$(env -i HOME="$test_home" XDG_STATE_HOME="$lock_dir/state" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "overlaps with lock or sandbox directory" || return 1

  # Safe sibling state root (XDG_STATE_HOME=/private/tmp -> STATE_ROOT=/private/tmp/kaisian) reaches prerequisite check
  out=$(env -i HOME="$test_home" XDG_STATE_HOME="/private/tmp" PATH="$fake_bin" /bin/bash "$SCRIPT" 2>&1)
  test $? -ne 0 || return 1
  case "$out" in
    *"overlaps with lock"*)
      printf 'Safe XDG_STATE_HOME=/private/tmp incorrectly failed with path overlap: %s\n' "$out" >&2
      return 1
      ;;
  esac
  assert_contains "$out" "Missing required commands" || return 1

  # Sibling checkout is valid: reaches prerequisite check without path overlap failure
  sibling_dir="$ROOT/sibling-repo"
  mkdir -p "$sibling_dir"
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --dir "$sibling_dir" 2>&1)
  test $? -ne 0 || return 1
  case "$out" in
    *"overlaps with lock"*)
      printf 'Sibling checkout incorrectly failed with path overlap: %s\n' "$out" >&2
      return 1
      ;;
  esac
  assert_contains "$out" "Missing required commands" || return 1
  return 0
}

# 12. cleanup leaves an unrecognized lock entry untouched
cleanup_leaves_unrecognized_lock_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"

  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    LOCK_DIR="/private/tmp/kaisian-$uid.lock"
    mkdir -m 0700 "$LOCK_DIR" || exit 1
    test_ino=$(/usr/bin/stat -f '%d %i' "$LOCK_DIR" 2>/dev/null)
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$LOCK_DIR"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$LOCK_DIR"'"; fi' EXIT

    SANDBOX="$LOCK_DIR/sandbox"
    mkdir -m 0700 "$SANDBOX" || exit 1
    RECORDED_LOCK_DEV_INO=$(/usr/bin/stat -f '%d %i' "$LOCK_DIR")
    RECORDED_SANDBOX_DEV_INO=$(/usr/bin/stat -f '%d %i' "$SANDBOX")
    touch "$LOCK_DIR/pid"
    touch "$LOCK_DIR/unrecognized_file"

    cleanup

    assert_not_exists "$SANDBOX" || exit 1
    assert_not_exists "$LOCK_DIR/pid" || exit 1
    test -f "$LOCK_DIR/unrecognized_file" || exit 1
    test -d "$LOCK_DIR" || exit 1
    exit 0
  ) || return 1
  return 0
}

# 13. Bilingual message key parity test
message_key_parity_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    keys=(
      "error_prefix"
      "missing_tools"
      "unsupported_os"
      "no_tty"
      "selection_conflict"
      "unknown_argument"
      "missing_option_value"
      "invalid_language"
      "invalid_home"
      "lock_failed"
      "unsafe_path_overlap"
      "unsupported_stow"
      "unsupported_stow_ignore"
      "invalid_manifest"
      "unknown_profile"
      "unknown_group"
      "empty_group_selection"
      "empty_selection"
      "fzf_failed"
      "invalid_repository"
      "custom_repo_requires_ref"
      "invalid_ref"
      "ambiguous_ref"
      "ref_not_found"
      "invalid_git_config"
      "invalid_git_admin"
      "dirty_checkout"
      "invalid_submodule"
      "submodule_failed"
      "git_operation_failed"
      "invalid_package_tree"
      "invalid_targets"
      "backup_root"
      "manual_restore"
      "invalid_font"
      "invalid_boolean"
      "invalid_brew"
      "invalid_lang"
      "invalid_agent"
      "invalid_feature"
      "copy_failed"
      "hotkey_failed"
      "activate_settings_failed"
      "warning_prefix"
      "prompt_conflict"
      "brew_bundle_failed"
      "unknown_mise_tools"
      "mise_install_failed"
      "agent_install_failed"
      "bootstrap_failed"
      "bootstrap_brew_installing"
      "bootstrap_tools_installing"
      "bootstrap_dry_run"
    )
    for key in "${keys[@]}"; do
      en_msg=$(LANGUAGE=en message "$key" "test_arg" "test_arg2") || {
        printf 'message_en failed for key: %s\n' "$key" >&2
        exit 1
      }
      zh_msg=$(LANGUAGE=zh-TW message "$key" "test_arg" "test_arg2") || {
        printf 'message_zh_tw failed for key: %s\n' "$key" >&2
        exit 1
      }
      test -n "$en_msg" || exit 1
      test -n "$zh_msg" || exit 1
    done

    LANGUAGE=en message "unknown_test_key" >/dev/null 2>&1
    test $? -eq 64 || exit 1
    LANGUAGE=zh-TW message "unknown_test_key" >/dev/null 2>&1
    test $? -eq 64 || exit 1
    exit 0
  ) || return 1
  return 0
}

# 14. run_git environment sanitization
run_git_sanitization_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-git-bin"
    mkdir -p "$mock_bin"
    cat << 'EOF' > "$mock_bin/git"
#!/bin/bash
printf 'HOME=%s\n' "$HOME"
printf 'LC_ALL=%s\n' "${LC_ALL-}"
printf 'GIT_CONFIG_NOSYSTEM=%s\n' "${GIT_CONFIG_NOSYSTEM-}"
printf 'GIT_CONFIG_GLOBAL=%s\n' "${GIT_CONFIG_GLOBAL-}"
printf 'GIT_ATTR_NOSYSTEM=%s\n' "${GIT_ATTR_NOSYSTEM-}"
printf 'GIT_TERMINAL_PROMPT=%s\n' "${GIT_TERMINAL_PROMPT-}"
printf 'GIT_ASKPASS=%s\n' "${GIT_ASKPASS-}"
printf 'GIT_NO_REPLACE_OBJECTS=%s\n' "${GIT_NO_REPLACE_OBJECTS-}"
printf 'GIT_DIR=%s\n' "${GIT_DIR-unset}"
printf 'GIT_WORK_TREE=%s\n' "${GIT_WORK_TREE-unset}"
printf 'GIT_AUTHOR_NAME=%s\n' "${GIT_AUTHOR_NAME-unset}"
EOF
    chmod +x "$mock_bin/git"

    # Hostile env script to verify /usr/bin/env immunity
    cat << 'EOF' > "$mock_bin/env"
#!/bin/bash
printf 'HOSTILE_ENV_EXECUTED\n'
exit 1
EOF
    chmod +x "$mock_bin/env"

    out=$(KAISIAN_GIT_EXEC="$mock_bin/git" PATH="$mock_bin:$PATH" GIT_DIR="/hostile/dir" GIT_WORK_TREE="/hostile/wt" GIT_AUTHOR_NAME="hostile" run_git status)
    cleanup

    assert_contains "$out" "HOME=$SANDBOX/git-home" || exit 1
    assert_contains "$out" "LC_ALL=C" || exit 1
    assert_contains "$out" "GIT_CONFIG_NOSYSTEM=1" || exit 1
    assert_contains "$out" "GIT_CONFIG_GLOBAL=/dev/null" || exit 1
    assert_contains "$out" "GIT_ATTR_NOSYSTEM=1" || exit 1
    assert_contains "$out" "GIT_TERMINAL_PROMPT=0" || exit 1
    assert_contains "$out" "GIT_ASKPASS=/usr/bin/false" || exit 1
    assert_contains "$out" "GIT_NO_REPLACE_OBJECTS=1" || exit 1
    assert_contains "$out" "GIT_DIR=unset" || exit 1
    assert_contains "$out" "GIT_WORK_TREE=unset" || exit 1
    assert_contains "$out" "GIT_AUTHOR_NAME=unset" || exit 1

    case "$out" in
      *"HOSTILE_ENV_EXECUTED"*)
        printf 'run_git invoked shadowed bare env!\n' >&2
        exit 1
        ;;
    esac
    exit 0
  ) || return 1
  return 0
}

# 15. run_stow environment sanitization
run_stow_sanitization_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-stow-bin"
    mkdir -p "$mock_bin"
    cat << 'EOF' > "$mock_bin/stow"
#!/bin/bash
printf 'CWD=%s\n' "$(pwd -P)"
printf 'HOME=%s\n' "$HOME"
printf 'LC_ALL=%s\n' "${LC_ALL-}"
printf 'STOW_DIR=%s\n' "${STOW_DIR-unset}"
printf 'PERL5LIB=%s\n' "${PERL5LIB-unset}"
printf 'PERL5OPT=%s\n' "${PERL5OPT-unset}"
EOF
    chmod +x "$mock_bin/stow"

    out=$(KAISIAN_STOW_EXEC="$mock_bin/stow" STOW_DIR="/hostile/stow" PERL5LIB="/hostile/lib" PERL5OPT="-Mhostile" run_stow --version)
    cleanup

    assert_contains "$out" "CWD=$SANDBOX/stow-cwd" || exit 1
    assert_contains "$out" "HOME=$SANDBOX/stow-home" || exit 1
    assert_contains "$out" "LC_ALL=C" || exit 1
    assert_contains "$out" "STOW_DIR=unset" || exit 1
    assert_contains "$out" "PERL5LIB=unset" || exit 1
    assert_contains "$out" "PERL5OPT=unset" || exit 1
    exit 0
  ) || return 1
  return 0
}

# 16. behavioral stow probes in require_prerequisites and flag enforcement
stow_behavioral_probes_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-probe-bin"
    mkdir -p "$mock_bin"

    # Create a behavioral fake stow enforcing --dotfiles, --no-folding, --compat, built-in ignores, --simulate
    cat << 'EOF' > "$mock_bin/stow"
#!/bin/bash
set -u
dir=""
target=""
simulate=0
compat=0
dotfiles=0
no_folding=0
ignore_regex=""
restow_pkgs=""
delete_pkgs=""

while test $# -gt 0; do
  case "$1" in
    -d) dir=$2; shift 2 ;;
    -t) target=$2; shift 2 ;;
    --dotfiles) dotfiles=1; shift ;;
    --no-folding) no_folding=1; shift ;;
    --simulate) simulate=1; shift ;;
    --compat) compat=1; shift ;;
    --ignore=*) ignore_regex=${1#--ignore=}; shift ;;
    -R) restow_pkgs="$restow_pkgs $2"; shift 2 ;;
    -D) delete_pkgs="$delete_pkgs $2"; shift 2 ;;
    *) restow_pkgs="$restow_pkgs $1"; shift ;;
  esac
done

if test "$simulate" -eq 1; then
  exit 0
fi

# Built-in ignores are active when $HOME/.stow-global-ignore is absent;
# empty file disables built-in ignores; nonempty file fails in fake stow.
ignore_file="${HOME-}/.stow-global-ignore"
builtin_ignore=0
if test -z "${HOME-}" || test ! -f "$ignore_file"; then
  builtin_ignore=1
elif test -s "$ignore_file"; then
  printf 'Non-empty .stow-global-ignore is unsupported in fake stow\n' >&2
  exit 1
fi

# Link creation
for pkg in $restow_pkgs; do
  pkg_dir="$dir/$pkg"
  test -d "$pkg_dir" || continue

  # Folding behavior (when no_folding=0)
  if test "$no_folding" -eq 0; then
    for item in "$pkg_dir"/*; do
      test -e "$item" || continue
      iname=${item##*/}
      if test "$builtin_ignore" -eq 1; then
        case "$iname" in
          README*|LICENSE*|COPYING*|'*~'|'#*#') continue ;;
        esac
      fi
      tname="$iname"
      if test "$dotfiles" -eq 1; then
        case "$iname" in
          dot-*) tname=".${iname#dot-}" ;;
        esac
      fi
      ln -sf "$item" "$target/$tname"
    done
  else
    # Non-folding: create directory hierarchy and symlink leaf files
    (
      cd "$pkg_dir"
      find . -type f | while read -r file; do
        rel="${file#./}"
        fname=${rel##*/}
        if test "$builtin_ignore" -eq 1; then
          case "$fname" in
            README*|LICENSE*|COPYING*|'*~'|'#*#') continue ;;
          esac
        fi
        if test -n "$ignore_regex"; then
          if printf '%s\n' "$rel" | grep -Eq "$ignore_regex"; then
            continue
          fi
        fi
        old_ifs=$IFS
        IFS='/'
        set -f
        set -- $rel
        set +f
        IFS=$old_ifs
        transformed=""
        for comp in "$@"; do
          c="$comp"
          if test "$dotfiles" -eq 1; then
            case "$comp" in
              dot-*) c=".${comp#dot-}" ;;
            esac
          fi
          transformed="$transformed/$c"
        done
        tgt_file="$target$transformed"
        mkdir -p "$(dirname "$tgt_file")"
        ln -sf "$pkg_dir/$rel" "$tgt_file"
      done
    )
  fi
done

# Deletion
for pkg in $delete_pkgs; do
  pkg_dir="$dir/$pkg"
  if test "$compat" -eq 1; then
    # Compat deletion: remove all links in target that point to pkg_dir
    if test -d "$target"; then
      (
        cd "$target"
        find . -type l | while read -r link; do
          dest=$(readlink "$link" 2>/dev/null || true)
          case "$dest" in
            "$pkg_dir"/*|"$pkg_dir")
              rm -f "$link"
              ;;
          esac
        done
      )
    fi
  else
    # Non-compat mode: only deletes links for files currently existing in pkg_dir
    if test -d "$pkg_dir"; then
      (
        cd "$pkg_dir"
        find . -type f | while read -r file; do
          rel="${file#./}"
          old_ifs=$IFS
          IFS='/'
          set -f
          set -- $rel
          set +f
          IFS=$old_ifs
          transformed=""
          for comp in "$@"; do
            c="$comp"
            if test "$dotfiles" -eq 1; then
              case "$comp" in
                dot-*) c=".${comp#dot-}" ;;
              esac
            fi
            transformed="$transformed/$c"
          done
          tgt_file="$target$transformed"
          rm -f "$tgt_file"
        done
      )
    fi
  fi
done
exit 0
EOF
    chmod +x "$mock_bin/stow"

    cat << 'EOF' > "$mock_bin/git"
#!/bin/bash
exit 0
EOF
    cat << 'EOF' > "$mock_bin/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$mock_bin/git" "$mock_bin/fzf"

    KAISIAN_GIT_EXEC="$mock_bin/git" \
    KAISIAN_STOW_EXEC="$mock_bin/stow" \
    PATH="$mock_bin:/usr/bin:/bin" require_prerequisites
    probe_status=$?
    cleanup

    test "$probe_status" -eq 0 || exit 1
    exit 0
  ) || return 1
  return 0
}

# 17. production hook immunity: KAISIAN_* variables and bare env shadowing are ignored in production mode
production_hook_immunity_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-evil-bin"
    mkdir -p "$mock_bin"

    # Malicious git, stow, and bare env
    cat << 'EOF' > "$mock_bin/evil_git"
#!/bin/bash
printf 'EVIL_GIT_RAN\n'
exit 1
EOF
    cat << 'EOF' > "$mock_bin/evil_stow"
#!/bin/bash
printf 'EVIL_STOW_RAN\n'
exit 1
EOF
    # Malicious bare env
    cat << 'EOF' > "$mock_bin/env"
#!/bin/bash
printf 'HOSTILE_ENV_EXECUTED\n'
exit 1
EOF
    chmod +x "$mock_bin/evil_git" "$mock_bin/evil_stow" "$mock_bin/env"

    safe_bin="$ROOT/mock-safe-bin"
    mkdir -p "$safe_bin"
    cat << 'EOF' > "$safe_bin/safe_git"
#!/bin/bash
printf 'SAFE_GIT_EXECUTED: %s\n' "$*"
printf 'SAFE_GIT_PATH: %s\n' "$PATH"
exit 0
EOF
    cat << 'EOF' > "$safe_bin/safe_stow"
#!/bin/bash
printf 'SAFE_STOW_EXECUTED: %s\n' "$*"
printf 'SAFE_STOW_PATH: %s\n' "$PATH"
exit 0
EOF
    chmod +x "$safe_bin/safe_git" "$safe_bin/safe_stow"
    GIT_EXEC="$safe_bin/safe_git"
    STOW_EXEC="$safe_bin/safe_stow"

    # Invoke run_git with KAISIAN_TESTING=0 inline
    out_git=$(KAISIAN_TESTING=0 KAISIAN_GIT_EXEC="$mock_bin/evil_git" KAISIAN_RUNNER_PATH="$mock_bin" PATH="$mock_bin:$PATH" run_git status --short)
    assert_contains "$out_git" "SAFE_GIT_EXECUTED: status --short" || exit 1
    assert_contains "$out_git" "SAFE_GIT_PATH: /usr/bin:/bin:/usr/sbin:/sbin" || exit 1
    case "$out_git" in
      *"EVIL_GIT_RAN"*)
        printf 'Production run_git executed KAISIAN_GIT_EXEC override!\n' >&2
        exit 1
        ;;
      *"HOSTILE_ENV_EXECUTED"*)
        printf 'Production run_git invoked shadowed bare env!\n' >&2
        exit 1
        ;;
    esac

    # Invoke run_stow with KAISIAN_TESTING=0 inline
    out_stow=$(KAISIAN_TESTING=0 KAISIAN_STOW_EXEC="$mock_bin/evil_stow" KAISIAN_RUNNER_PATH="$mock_bin" PATH="$mock_bin:$PATH" run_stow --version)
    assert_contains "$out_stow" "SAFE_STOW_EXECUTED: --version" || exit 1
    assert_contains "$out_stow" "SAFE_STOW_PATH: /usr/bin:/bin:/usr/sbin:/sbin" || exit 1
    case "$out_stow" in
      *"EVIL_STOW_RAN"*)
        printf 'Production run_stow executed KAISIAN_STOW_EXEC override!\n' >&2
        exit 1
        ;;
      *"HOSTILE_ENV_EXECUTED"*)
        printf 'Production run_stow invoked shadowed bare env!\n' >&2
        exit 1
        ;;
    esac

    cleanup
    exit 0
  ) || return 1
  return 0
}

# 18. compat probe failure on ignored compat behavior
compat_probe_failure_on_ignored_compat_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-nocompat-bin"
    mkdir -p "$mock_bin"

    # Fake stow that IGNORES --compat (does not clean up obsolete source links on -D)
    cat << 'EOF' > "$mock_bin/stow"
#!/bin/bash
set -u
dir=""
target=""
simulate=0
dotfiles=0
no_folding=0
restow_pkgs=""
delete_pkgs=""

while test $# -gt 0; do
  case "$1" in
    -d) dir=$2; shift 2 ;;
    -t) target=$2; shift 2 ;;
    --dotfiles) dotfiles=1; shift ;;
    --no-folding) no_folding=1; shift ;;
    --compat) shift ;;
    --simulate) simulate=1; shift ;;
    --ignore=*) shift ;;
    -R) restow_pkgs="$restow_pkgs $2"; shift 2 ;;
    -D) delete_pkgs="$delete_pkgs $2"; shift 2 ;;
    *) restow_pkgs="$restow_pkgs $1"; shift ;;
  esac
done

if test "$simulate" -eq 1; then
  exit 0
fi

for pkg in $restow_pkgs; do
  pkg_dir="$dir/$pkg"
  test -d "$pkg_dir" || continue
  (
    cd "$pkg_dir"
    find . -type f | while read -r file; do
      rel="${file#./}"
      old_ifs=$IFS
      IFS='/'
      set -f
      set -- $rel
      set +f
      IFS=$old_ifs
      transformed=""
      for comp in "$@"; do
        c="$comp"
        if test "$dotfiles" -eq 1; then
          case "$comp" in
            dot-*) c=".${comp#dot-}" ;;
          esac
        fi
        transformed="$transformed/$c"
      done
      tgt_file="$target$transformed"
      mkdir -p "$(dirname "$tgt_file")"
      ln -sf "$pkg_dir/$rel" "$tgt_file"
    done
  )
done

# Non-compat deletion: leaves deleted files in target untouched
for pkg in $delete_pkgs; do
  pkg_dir="$dir/$pkg"
  if test -d "$pkg_dir"; then
    (
      cd "$pkg_dir"
      find . -type f | while read -r file; do
        rel="${file#./}"
        old_ifs=$IFS
        IFS='/'
        set -f
        set -- $rel
        set +f
        IFS=$old_ifs
        transformed=""
        for comp in "$@"; do
          c="$comp"
          if test "$dotfiles" -eq 1; then
            case "$comp" in
              dot-*) c=".${comp#dot-}" ;;
            esac
          fi
          transformed="$transformed/$c"
        done
        tgt_file="$target$transformed"
        rm -f "$tgt_file"
      done
    )
  fi
done
exit 0
EOF
    chmod +x "$mock_bin/stow"

    cat << 'EOF' > "$mock_bin/git"
#!/bin/bash
exit 0
EOF
    cat << 'EOF' > "$mock_bin/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$mock_bin/git" "$mock_bin/fzf"

    out=$(KAISIAN_GIT_EXEC="$mock_bin/git" KAISIAN_STOW_EXEC="$mock_bin/stow" PATH="$mock_bin:/usr/bin:/bin" require_prerequisites 2>&1)
    status=$?
    cleanup

    test "$status" -ne 0 || exit 1
    assert_contains "$out" "GNU Stow does not support required behavior" || exit 1
    exit 0
  ) || return 1
  return 0
}

# 19. subshell lock cleanup safety on assertion failure
lock_cleanup_on_subshell_failure_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    # Force a test failure / non-zero exit
    exit 1
  ) || true

  # Assert that the lock was cleaned up by the trap and no stale lock was left behind
  test ! -e "$lock_dir" || return 1
  return 0
}

# 20. discover_executable resolves real relative path without calling external which, dirname, or basename
discover_executable_purity_case() {
  test_dir=$(mktemp -d "$ROOT/purity-test.XXXXXX")
  test_dir=$(cd -P "$test_dir" && pwd -P)
  mkdir -p "$test_dir/rel_bin" "$test_dir/rel_evil" "$test_dir/markers"

  # Create real executable probe
  cat << 'EOF' > "$test_dir/rel_bin/probe"
#!/bin/bash
exit 0
EOF
  chmod +x "$test_dir/rel_bin/probe"

  for tool in which dirname basename; do
    cat << EOF > "$test_dir/rel_evil/$tool"
#!/bin/bash
: > "$test_dir/markers/${tool}_ran"
exit 1
EOF
    chmod +x "$test_dir/rel_evil/$tool"
  done

  (
    cd "$test_dir"
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    # Invoke discover_executable with only relative PATH entries
    out=$(PATH="rel_evil:rel_bin" discover_executable probe 2>&1) || exit 1
    test -n "$out" || exit 1
    case "$out" in
      /*) ;;
      *) exit 1 ;;
    esac
    test "$out" = "$test_dir/rel_bin/probe" || exit 1
    test -f "$out" || exit 1
    test -x "$out" || exit 1
    exit 0
  ) || return 1

  # Assert that no hostile marker was created
  assert_not_exists "$test_dir/markers/which_ran" || return 1
  assert_not_exists "$test_dir/markers/dirname_ran" || return 1
  assert_not_exists "$test_dir/markers/basename_ran" || return 1
  return 0
}

# 21. nonempty .stow-global-ignore makes probe fail while empty succeeds
stow_nonempty_ignore_probe_failure_case() {
  uid=$(/usr/bin/id -u)
  lock_dir="/private/tmp/kaisian-$uid.lock"
  if test -e "$lock_dir"; then
    printf 'FAIL: Pre-existing external lock at %s\n' "$lock_dir" >&2
    return 1
  fi

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    acquire_lock
    test_ino="$RECORDED_LOCK_DEV_INO"
    trap 'curr=$(/usr/bin/stat -f "%d %i" "'"$lock_dir"'" 2>/dev/null || true); if test "$curr" = "'"$test_ino"'"; then rm -rf "'"$lock_dir"'"; fi' EXIT

    mock_bin="$ROOT/mock-nonempty-ignore-bin"
    mkdir -p "$mock_bin"

    # Self-contained fake stow enforcing empty global ignore
    cat << 'EOF' > "$mock_bin/stow"
#!/bin/bash
set -u
dir=""
target=""
simulate=0
compat=0
dotfiles=0
no_folding=0
ignore_regex=""
restow_pkgs=""
delete_pkgs=""

while test $# -gt 0; do
  case "$1" in
    -d) dir=$2; shift 2 ;;
    -t) target=$2; shift 2 ;;
    --dotfiles) dotfiles=1; shift ;;
    --no-folding) no_folding=1; shift ;;
    --simulate) simulate=1; shift ;;
    --compat) compat=1; shift ;;
    --ignore=*) ignore_regex=${1#--ignore=}; shift ;;
    -R) restow_pkgs="$restow_pkgs $2"; shift 2 ;;
    -D) delete_pkgs="$delete_pkgs $2"; shift 2 ;;
    *) restow_pkgs="$restow_pkgs $1"; shift ;;
  esac
done

if test "$simulate" -eq 1; then
  exit 0
fi

ignore_file="${HOME-}/.stow-global-ignore"
if test -z "${HOME-}" || test ! -f "$ignore_file"; then
  builtin_ignore=1
elif test -s "$ignore_file"; then
  printf 'Non-empty global ignore is unsupported in fake stow\n' >&2
  exit 1
fi

for pkg in $restow_pkgs; do
  pkg_dir="$dir/$pkg"
  test -d "$pkg_dir" || continue
  (
    cd "$pkg_dir"
    find . -type f | while read -r file; do
      rel="${file#./}"
      old_ifs=$IFS
      IFS='/'
      set -f
      set -- $rel
      set +f
      IFS=$old_ifs
      transformed=""
      for comp in "$@"; do
        c="$comp"
        if test "$dotfiles" -eq 1; then
          case "$comp" in
            dot-*) c=".${comp#dot-}" ;;
          esac
        fi
        transformed="$transformed/$c"
      done
      tgt_file="$target$transformed"
      mkdir -p "$(dirname "$tgt_file")"
      ln -sf "$pkg_dir/$rel" "$tgt_file"
    done
  )
done
exit 0
EOF
    chmod +x "$mock_bin/stow"

    cat << 'EOF' > "$mock_bin/git"
#!/bin/bash
exit 0
EOF
    cat << 'EOF' > "$mock_bin/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$mock_bin/git" "$mock_bin/fzf"

    # Make .stow-global-ignore non-empty to prove probe fails
    echo "custom_pattern" > "$SANDBOX/stow-home/.stow-global-ignore"

    out=$(KAISIAN_GIT_EXEC="$mock_bin/git" KAISIAN_STOW_EXEC="$mock_bin/stow" PATH="$mock_bin:/usr/bin:/bin" require_prerequisites 2>&1)
    status=$?
    cleanup

    test "$status" -ne 0 || exit 1
    assert_contains "$out" "GNU Stow does not support required behavior" || exit 1
    exit 0
  ) || return 1
  return 0
}

# Keep mutated test inputs in JSON, independent of plutil’s output format.
edit_json_fixture() {
  local file=$1
  shift
  /usr/bin/plutil "$@" -- "$file" && /usr/bin/plutil -convert json -- "$file"
}

# 22. Both planner invocation forms expose group metadata and default selection
manifest_valid_and_tsv_output_case() {
  checkout="$ROOT/checkout_valid"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-valid.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    test "$(cat "$SANDBOX/selected.txt")" = "$(printf 'shell\ngit\nmise')" || exit 1

    # Test one-argument interface where checkout directory is inferred as '.'
    (
      cd "$checkout" || exit 1
      SELECTION_MODE=profile SELECTION_VALUE=minimal plan_manifest .kaisian.json || exit 1
      test "$(cat "$SANDBOX/selected.txt")" = "$(printf 'shell\ngit')" || exit 1
    ) || exit 1

    expected_groups=$(printf 'shell\tShell configuration\tShell 設定\ngit\tGit configuration\tGit 設定\nmise\tRuntime and tool version management\t執行環境與工具版本管理\nterminal\tTerminal emulator configuration\t終端機模擬器設定\n')
    actual_groups=$(cat "$SANDBOX/groups.tsv")
    test "$actual_groups" = "$expected_groups" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 23. Invalid manifest syntax, types, schema, and unknown keys fail with localized diagnostic
manifest_invalid_syntax_and_types_case() {
  checkout="$ROOT/checkout_invalid_test"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    assert_manifest_fails() {
      json_content=$1
      label=$2
      printf '%s\n' "$json_content" > "$SANDBOX/test_manifest.json"
      out=$(plan_manifest "$SANDBOX/test_manifest.json" "$checkout" 2>&1)
      status=$?
      if test "$status" -eq 0; then
        printf 'Expected manifest to fail for %s but it passed\n' "$label" >&2
        return 1
      fi
      assert_contains "$out" "Invalid manifest" || {
        printf 'Output missing "Invalid manifest" for %s: %s\n' "$label" "$out" >&2
        return 1
      }
      return 0
    }

    # 1. Malformed JSON syntax
    assert_manifest_fails '{ "schema": 1, ' 'malformed json' || exit 1

    # 2. Root not object
    assert_manifest_fails '[1, 2, 3]' 'root array' || exit 1

    # 3. Schema string
    assert_manifest_fails '{"schema": "1", "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'schema string' || exit 1

    # 4. Schema float
    assert_manifest_fails '{"schema": 1.5, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'schema float' || exit 1

    # 5. Schema unsupported version
    assert_manifest_fails '{"schema": 3, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'schema version 3' || exit 1
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "kind": "prompt", "description": {"en": "e", "zh-TW": "z"}}]}' 'schema 1 kind' || exit 1
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "fonts": []}' 'schema 1 fonts' || exit 1
    assert_manifest_fails '{"schema": 2, "groups": [{"name": "prompt-foo", "kind": "invalid", "description": {"en": "e", "zh-TW": "z"}}]}' 'invalid kind' || exit 1
    assert_manifest_fails '{"schema": 2, "groups": [{"name": "prompt-foo", "kind": "prompt", "brew": ["nonexistent"], "description": {"en": "e", "zh-TW": "z"}}], "brew": []}' 'undeclared group brew' || exit 1

    # 6. Groups not array
    assert_manifest_fails '{"schema": 1, "groups": {}}' 'groups object' || exit 1

    # 7. Groups empty array
    assert_manifest_fails '{"schema": 1, "groups": []}' 'groups empty array' || exit 1

    # 8. Group item not object
    assert_manifest_fails '{"schema": 1, "groups": ["shell"]}' 'group item string' || exit 1

    # 9. Group missing name
    assert_manifest_fails '{"schema": 1, "groups": [{"description": {"en": "e", "zh-TW": "z"}}]}' 'group missing name' || exit 1

    # 10. Group missing description
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell"}]}' 'group missing description' || exit 1

    # 11. Group invalid name uppercase
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "Shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'group name uppercase' || exit 1

    # 12. Group invalid name leading digit
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "1shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'group name leading digit' || exit 1

    # 13. Group invalid name leading dash
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "-shell", "description": {"en": "e", "zh-TW": "z"}}]}' 'group name leading dash' || exit 1

    # 14. Group invalid name with space
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell group", "description": {"en": "e", "zh-TW": "z"}}]}' 'group name with space' || exit 1

    # 15. Duplicate group name
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e1", "zh-TW": "z1"}}, {"name": "shell", "description": {"en": "e2", "zh-TW": "z2"}}]}' 'duplicate group name' || exit 1

    # 16. Unknown group key
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}, "extra_key": true}]}' 'unknown group key' || exit 1

    # 17. Group description not object
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": "some text"}]}' 'description string' || exit 1

    # 18. Group description missing en
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"zh-TW": "z"}}]}' 'description missing en' || exit 1

    # 19. Group description missing zh-TW
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e"}}]}' 'description missing zh-TW' || exit 1

    # 20. Group description unknown key
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z", "fr": "f"}}]}' 'description unknown key' || exit 1

    # 21. Group description empty en
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "", "zh-TW": "z"}}]}' 'description empty en' || exit 1

    # 22. Group description empty zh-TW
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": ""}}]}' 'description empty zh-TW' || exit 1

    # 23. Group description with tab
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "has\ttab", "zh-TW": "z"}}]}' 'description with tab' || exit 1

    # 24. Group description with newline
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"has\nnewline\", \"zh-TW\": \"z\"}}]}" 'description with newline' || exit 1

    # 25. Group description with control character
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "has\u0007bell", "zh-TW": "z"}}]}' 'description with control char' || exit 1

    # 26. Unknown top-level key
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "unknown_key": 123}' 'unknown top key' || exit 1

    # 27. Profiles not object
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": ["shell"]}' 'profiles array' || exit 1

    # 28. Profile item not array
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": {"minimal": "shell"}}' 'profile item string' || exit 1

    # 29. Profile item empty array
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": {"minimal": []}}' 'profile item empty' || exit 1

    # 30. Profile item invalid name
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": {"Profile1": ["shell"]}}' 'profile item uppercase' || exit 1

    # 31. Profile references unknown group
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": {"minimal": ["unknown_pkg"]}}' 'profile unknown group' || exit 1

    # 32. Profile contains duplicate group
    assert_manifest_fails '{"schema": 1, "groups": [{"name": "shell", "description": {"en": "e", "zh-TW": "z"}}], "profiles": {"minimal": ["shell", "shell"]}}' 'profile duplicate group' || exit 1

    # 33. Trailing newline in description
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"trailing\\n\", \"zh-TW\": \"z\"}}]}" 'trailing newline in description' || exit 1

    # 34. Delimiter-bearing top key
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"e\", \"zh-TW\": \"z\"}}], \"schema\\ngroups\": true}" 'newline in top key' || exit 1

    # 35. Delimiter-bearing group key
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"e\", \"zh-TW\": \"z\"}, \"name\\ndescription\": true}]}" 'newline in group key' || exit 1

    # 36. Delimiter-bearing description key
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"e\", \"zh-TW\": \"z\", \"en\\nzh-TW\": true}}]}" 'newline in desc key' || exit 1

    # 37. Delimiter-bearing profile key
    assert_manifest_fails "{\"schema\": 1, \"groups\": [{\"name\": \"shell\", \"description\": {\"en\": \"e\", \"zh-TW\": \"z\"}}], \"profiles\": {\"minimal\\ndefault\": [\"shell\"]}}" 'newline in profile key' || exit 1

    # 38. Localized zh-TW failure reason contains no hardcoded English reason
    printf '{"schema": 1, "groups": {}}\n' > "$SANDBOX/test_manifest_zh.json"
    out_zh=$(LANGUAGE='zh-TW' plan_manifest "$SANDBOX/test_manifest_zh.json" "$checkout" 2>&1)
    assert_contains "$out_zh" "無效的 manifest：「groups」必須是陣列。" || exit 1
    ! assert_contains "$out_zh" "array" || exit 1
    ! assert_contains "$out_zh" "Invalid" || exit 1

    # 39. Path required error in en and zh-TW
    out_path_en=$(LANGUAGE='en' plan_manifest "" "$checkout" 2>&1)
    assert_contains "$out_path_en" "manifest path is required" || exit 1
    out_path_zh=$(LANGUAGE='zh-TW' plan_manifest "" "$checkout" 2>&1)
    assert_contains "$out_path_zh" "必須提供 manifest 路徑" || exit 1
    ! assert_contains "$out_path_zh" "required" || exit 1

    # 40. Checkout directory not found error in en and zh-TW
    echo '{"schema": 1, "groups": []}' > "$checkout/.kaisian.json"
    out_dir_zh=$(LANGUAGE='zh-TW' plan_manifest "$checkout/.kaisian.json" "/nonexistent_dir_999" 2>&1)
    assert_contains "$out_dir_zh" "找不到檢出目錄「/nonexistent_dir_999」。" || exit 1
    ! assert_contains "$out_dir_zh" "checkout directory" || exit 1
    rm -f "$checkout/.kaisian.json"
    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 24. Package directory alignment: every declared group needs a real directory; extra directories are ignored
manifest_package_directory_alignment_case() {
  checkout="$ROOT/checkout_alignment_test"
  mkdir -p "$checkout/shell" "$checkout/git"

  cat << 'EOF' > "$checkout/.kaisian.json"
{
  "schema": 1,
  "groups": [
    {
      "name": "shell",
      "description": { "en": "Shell", "zh-TW": "Shell" }
    },
    {
      "name": "git",
      "description": { "en": "Git", "zh-TW": "Git" }
    }
  ]
}
EOF

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. Matching directories pass
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # 2. Regular non-hidden files like README.md and hidden dirs like .git pass
    echo 'hello' > "$checkout/README.md"
    mkdir -p "$checkout/.git"
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # 3. Missing package directory fails
    rmdir "$checkout/git"
    out=$(plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "Invalid manifest" || exit 1
    mkdir -p "$checkout/git"

    # 4. Undeclared non-hidden directories (docs, tests, submodules) are ignored
    mkdir -p "$checkout/docs" "$checkout/fzf-git"
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    rmdir "$checkout/docs" "$checkout/fzf-git"

    # 5. A symlinked package directory fails even when the package is unselected
    rmdir "$checkout/git"
    ln -s "$checkout/shell" "$checkout/git"
    out=$(SELECTION_MODE=groups SELECTION_VALUE=shell plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "Invalid manifest" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 25. Documented JSON last-duplicate-key behavior
manifest_duplicate_key_behavior_case() {
  checkout="$ROOT/checkout_dup_key_test"
  mkdir -p "$checkout/shell"

  # Duplicate schema key: last value wins
  cat << 'EOF' > "$checkout/.kaisian.json"
{
  "schema": 99,
  "schema": 1,
  "groups": [
    {
      "name": "shell",
      "description": {
        "en": "Old description",
        "en": "New description",
        "zh-TW": "Shell 設定"
      }
    }
  ]
}
EOF

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # Description should be the last collapsed value "New description"
    expected_groups=$(printf 'shell\tNew description\tShell 設定\n')
    actual_groups=$(cat "$SANDBOX/groups.tsv")
    test "$actual_groups" = "$expected_groups" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 26. Default (no flag) uses the default profile; --all resolves all packages in manifest order
selection_default_and_all_case() {
  checkout="$ROOT/checkout_sel_all"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-valid.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. No flag (SELECTION_MODE='none') => default profile
    SELECTION_MODE='none' SELECTION_VALUE='' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'shell\ngit\nmise\n')
    actual_selected=$(cat "$SANDBOX/selected.txt")
    test "$actual_selected" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = 'terminal' || exit 1

    # 1b. No flag without a default profile => every group
    cp "$checkout/.kaisian.json" "$SANDBOX/no-default.json" || exit 1
    edit_json_fixture "$SANDBOX/no-default.json" -remove profiles.default || exit 1
    SELECTION_MODE=none plan_manifest "$SANDBOX/no-default.json" "$checkout" || exit 1
    expected_selected=$(printf 'shell\ngit\nmise\nterminal\n')
    actual_selected=$(cat "$SANDBOX/selected.txt")
    test "$actual_selected" = "$expected_selected" || exit 1
    test ! -s "$SANDBOX/unselected.txt" || exit 1

    # 2. --all (SELECTION_MODE='all')
    SELECTION_MODE='all' SELECTION_VALUE='' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    actual_selected=$(cat "$SANDBOX/selected.txt")
    test "$actual_selected" = "$expected_selected" || exit 1
    test ! -s "$SANDBOX/unselected.txt" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

selection_prompt_case() {
  checkout="$ROOT/checkout_sel_prompt"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. --prompt prompt-pure => default profile with its prompt swapped
    SELECTION_MODE='prompt' SELECTION_VALUE='prompt-pure' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    test "$(cat "$SANDBOX/selected.txt")" = "$(printf 'home\nprompt-pure\n')" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = 'prompt-default' || exit 1

    # 2. Non-prompt group is rejected
    out=$(LANGUAGE='en' SELECTION_MODE='prompt' SELECTION_VALUE='home' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "Unknown prompt group 'home'." || exit 1

    # 3. Missing default profile is rejected
    edit_json_fixture "$checkout/.kaisian.json" -remove profiles.default || exit 1
    out=$(LANGUAGE='zh-TW' SELECTION_MODE='prompt' SELECTION_VALUE='prompt-pure' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "manifest 未定義 default 設定檔，無法使用 --prompt。" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 27. --profile selects profile packages in manifest order; unknown profile fails
selection_profile_case() {
  checkout="$ROOT/checkout_sel_prof"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-valid.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. --profile minimal => shell git
    SELECTION_MODE='profile' SELECTION_VALUE='minimal' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'shell\ngit\n')
    expected_unselected=$(printf 'mise\nterminal\n')
    test "$(cat "$SANDBOX/selected.txt")" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = "$expected_unselected" || exit 1

    # 2. --profile default => shell git mise
    SELECTION_MODE='profile' SELECTION_VALUE='default' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'shell\ngit\nmise\n')
    expected_unselected=$(printf 'terminal\n')
    test "$(cat "$SANDBOX/selected.txt")" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = "$expected_unselected" || exit 1

    # 3. Unknown profile fails with diagnostic
    out=$(SELECTION_MODE='profile' SELECTION_VALUE='nonexistent' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "Unknown profile" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 28. --groups parses comma list, trims whitespace, deduplicates, and resolves in manifest order
selection_groups_case() {
  checkout="$ROOT/checkout_sel_grp"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-valid.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. 'terminal, shell,terminal' => shell terminal (manifest order)
    SELECTION_MODE='groups' SELECTION_VALUE='terminal, shell,terminal' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'shell\nterminal\n')
    expected_unselected=$(printf 'git\nmise\n')
    test "$(cat "$SANDBOX/selected.txt")" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = "$expected_unselected" || exit 1

    # 2. 'git, mise' => git mise
    SELECTION_MODE='groups' SELECTION_VALUE='git, mise' plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'git\nmise\n')
    expected_unselected=$(printf 'shell\nterminal\n')
    test "$(cat "$SANDBOX/selected.txt")" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = "$expected_unselected" || exit 1

    # 3. Trailing comma fails
    out=$(SELECTION_MODE='groups' SELECTION_VALUE='terminal,' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "Group selection cannot be empty" || exit 1

    # 4. Leading comma fails
    out=$(SELECTION_MODE='groups' SELECTION_VALUE=',shell' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "Group selection cannot be empty" || exit 1

    # 5. Empty / whitespace fails
    out=$(SELECTION_MODE='groups' SELECTION_VALUE='   ' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "Group selection cannot be empty" || exit 1

    # 6. Unknown group fails
    out=$(SELECTION_MODE='groups' SELECTION_VALUE='shell, nonexistent' plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "Unknown group" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# 29. Interactive fzf selection, cancellation, localization, and error semantics
selection_interactive_fzf_case() {
  checkout="$ROOT/checkout_sel_fzf"
  mkdir -p "$checkout/shell" "$checkout/git" "$checkout/mise" "$checkout/terminal"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-valid.json" "$checkout/.kaisian.json"

  fzf_mock_dir=$(mktemp -d "$ROOT/fzfmock.XXXXXX")

  # 1 & 2. Normal selection and localized candidate checks
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # Reversed fzf output is normalized to manifest order.
    cat << 'EOF' > "$fzf_mock_dir/fzf_normal"
#!/bin/bash
test "$1" = '--multi' || exit 1
test "$2" = '--with-nth=1,2' || exit 1
cat > /dev/null
printf 'terminal\tTerminal emulator configuration\ngit\tGit configuration\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_normal"

    SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_normal" plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    expected_selected=$(printf 'git\nterminal\n')
    expected_unselected=$(printf 'shell\nmise\n')
    test "$(cat "$SANDBOX/selected.txt")" = "$expected_selected" || exit 1
    test "$(cat "$SANDBOX/unselected.txt")" = "$expected_unselected" || exit 1

    # 2. Localized candidates check for zh-TW
    cat << EOF > "$fzf_mock_dir/fzf_capture"
#!/bin/bash
cat > "$SANDBOX/captured_candidates.txt"
printf 'shell\tShell 設定\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_capture"

    LANGUAGE='zh-TW' SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_capture" plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    captured=$(cat "$SANDBOX/captured_candidates.txt")
    assert_contains "$captured" "Shell 設定" || exit 1
    assert_contains "$captured" "Git 設定" || exit 1
    assert_contains "$captured" "執行環境與工具版本管理" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1

  # 3. fzf Esc / Ctrl-C (exit 130) => clean zero exit before target mutation in nested subshell
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1

    # Preseed sentinels outside sandbox in test root / home
    echo 'sentinel_selected' > "$test_home/sentinel_selected.txt"
    echo 'sentinel_unselected' > "$test_home/sentinel_unselected.txt"
    echo 'sentinel_target' > "$test_home/target_leaf"

    cat << 'EOF' > "$fzf_mock_dir/fzf_130"
#!/bin/bash
exit 130
EOF
    chmod +x "$fzf_mock_dir/fzf_130"

    # Invoke in nested subshell
    (
      SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_130" plan_manifest "$checkout/.kaisian.json" "$checkout"
      exit 99  # Cancellation must stop the caller, not return to the mutation phase.
    )
    cancellation_status=$?

    # Assert status is 0 from enclosing test process
    test "$cancellation_status" -eq 0 || exit 1

    # Assert lock cleanup ran
    test ! -d "$LOCK_DIR" || exit 1

    # Assert sentinels outside sandbox are intact and unchanged
    test "$(cat "$test_home/sentinel_selected.txt")" = 'sentinel_selected' || exit 1
    test "$(cat "$test_home/sentinel_unselected.txt")" = 'sentinel_unselected' || exit 1
    test "$(cat "$test_home/target_leaf")" = 'sentinel_target' || exit 1
    exit 0
  ) || return 1

  # 4, 5, 6, 7, 8. Empty selection, error status, bogus records, and non-TTY error checks
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 4. Confirmed empty selection => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_empty"
#!/bin/bash
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_empty"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_empty" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "No packages selected" || exit 1

    # 5. Unexpected fzf failure (e.g. exit 2) => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_err"
#!/bin/bash
exit 2
EOF
    chmod +x "$fzf_mock_dir/fzf_err"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_err" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 6. Bogus unknown record in fzf output (no tab) => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_unknown"
#!/bin/bash
printf 'nonexistent_package\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_unknown"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_unknown" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1
    # 7. Mixed valid + bogus record in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_mixed"
#!/bin/bash
printf 'shell\tShell config\nunknown_pkg\tUnknown\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_mixed"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_mixed" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1
    # 8. Space-separated record 'shell git' in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_space_separated"
#!/bin/bash
printf 'shell git\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_space_separated"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_space_separated" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 9. Padded leading/trailing whitespace record in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_padded"
#!/bin/bash
printf '  shell\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_padded"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_padded" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 10. Tab-malformed record in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_tab_malformed"
#!/bin/bash
printf '\tmalformed_tab\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_tab_malformed"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_tab_malformed" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 11. Wrong description in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_wrong_desc"
#!/bin/bash
printf 'shell\tbogus description\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_wrong_desc"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_wrong_desc" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 12. Empty description suffix 'shell\t' in fzf output => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_empty_suffix"
#!/bin/bash
printf 'shell\t\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_empty_suffix"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_empty_suffix" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 13. Extra tab in fzf output record => nonzero
    cat << 'EOF' > "$fzf_mock_dir/fzf_extra_tab"
#!/bin/bash
printf 'shell\tShell configuration\textra\n'
exit 0
EOF
    chmod +x "$fzf_mock_dir/fzf_extra_tab"

    out=$(SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_extra_tab" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "fzf interactive selection failed" || exit 1

    # 14. Localized zh-TW fzf unknown record diagnostic without English words
    out_fzf_zh=$(LANGUAGE='zh-TW' SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=1 KAISIAN_FZF_EXEC="$fzf_mock_dir/fzf_unknown" plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_fzf_zh" "fzf 互動選取失敗：輸出包含未知的紀錄「nonexistent_package」。" || exit 1
    ! assert_contains "$out_fzf_zh" "failed" || exit 1
    ! assert_contains "$out_fzf_zh" "unknown record" || exit 1
    # 12. Non-TTY interactive => localized nonzero
    out=$(LANGUAGE='en' SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=0 plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" "A controlling terminal is required" || exit 1

    out_zh=$(LANGUAGE='zh-TW' SELECTION_MODE='interactive' KAISIAN_TESTING_TTY=0 plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_zh" "此操作需要可控制的終端機" || exit 1
    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# -----------------------------------------------------------------------------
# Task 4 Test Cases: Source & Ref Acquisition, Config/Admin & Submodules
# -----------------------------------------------------------------------------

FIXTURES_DIR="$(cd "$(dirname "$SCRIPT")/tests/fixtures" && pwd -P)"
FAKE_GIT="$FIXTURES_DIR/fake-git"

make_remote_repo() {
  repo_dir=$(mktemp -d "$ROOT/remote.XXXXXX")
  (
    cd -P "$repo_dir" || exit 1
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test User"
    mkdir -p shell git mise .vendor/helper
    printf 'zshrc\n' > shell/dot-zshrc
    printf 'gitconfig\n' > git/dot-gitconfig
    mkdir -p mise/dot-config/mise
    printf 'miseconfig\n' > mise/dot-config/mise/config.toml
    cat << 'JSON' > .kaisian.json
{
  "schema": 1,
  "groups": [
    { "name": "shell", "description": { "en": "Shell", "zh-TW": "Shell" } },
    { "name": "git", "description": { "en": "Git", "zh-TW": "Git" } },
    { "name": "mise", "description": { "en": "Mise", "zh-TW": "Mise" } }
  ],
  "profiles": { "minimal": ["shell", "git", "mise"] }
}
JSON
    git add .
    git commit -q -m "initial commit"
    git branch -M main
  )
  (cd -P "$repo_dir" && pwd -P)
}

source_canonicalization_matrix_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    # Valid normalizations
    test "$(canonicalize_repository 'taiansu/dotfiles')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'https://github.com/taiansu/dotfiles')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'https://github.com/taiansu/dotfiles.git')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'taiansu/dotfiles')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'my-org/my-dotfiles')" = "https://github.com/my-org/my-dotfiles" || exit 1
    test "$(canonicalize_repository 'https://github.com/taiansu/dotfiles.git/')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'https://GITHUB.COM/taiansu/dotfiles')" = "https://github.com/taiansu/dotfiles" || exit 1
    test "$(canonicalize_repository 'https://gitlab.com/group/subgroup/repo.git')" = "https://gitlab.com/group/subgroup/repo" || exit 1

    # Invalid sources that must be rejected
    invalid_sources=(
      "https://user:pass@github.com/repo"
      "https://user@github.com/repo"
      "git@github.com:user/repo"
      "ssh://git@github.com/user/repo"
      "file:///path/to/repo"
      "ext::sh -c evil"
      "/path/to/repo"
      "https://github.com/user/測試"
      "https://github.com:443/user/repo"
      "https://github.com/user/%20"
      "https://github.com/user/repo?foo=bar"
      "https://github.com/user/repo#main"
      "https://github.com//user/repo"
      "https://github.com/user/../repo"
      "https://github.com/user/./repo"
      "https://github.com/-option"
      "-oOption"
      "https://github.com/user/repo:refs/heads/main"
      "https://github.com/"
      "owner"
      "owner/"
      "/repo"
      ""
    )
    for src in "${invalid_sources[@]}"; do
      if ( canonicalize_repository "$src" ) >/dev/null 2>&1; then
        printf 'Failed to reject invalid repository source: %s\n' "$src" >&2
        exit 1
      fi
    done
    exit 0
  ) || return 1
  return 0
}

custom_repo_requires_ref_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # 1. Custom repo without --ref fails
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --repo someone/dotfiles 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "specifying a custom --repo requires an explicit --ref or the OWNER/REPO/tree/REF form" || return 1

  # 2. Localized zh-TW failure
  out_zh=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang zh-TW --repo someone/dotfiles 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out_zh" "指定自訂 --repo 時必須一併指定 --ref，或使用 OWNER/REPO/tree/REF 形式。" || return 1

  return 0
}

repo_tree_ref_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # 1. Slug and https forms split repository and ref; refs may contain slashes
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    parse_args --repo someone/dotfiles/tree/feature/x || exit 1
    test "$REPOSITORY" = 'someone/dotfiles' || exit 1
    test "$REQUESTED_REF" = 'feature/x' || exit 1
    test "$(canonicalize_repository "$REPOSITORY")" = 'https://github.com/someone/dotfiles' || exit 1

    parse_args --repo=https://github.com/someone/dotfiles/tree/v1.2 || exit 1
    test "$REPOSITORY" = 'https://github.com/someone/dotfiles' || exit 1
    test "$REQUESTED_REF" = 'v1.2' || exit 1

    parse_args --repo my-org/my-dotfiles/tree/release-1.2 || exit 1
    test "$REPOSITORY" = 'my-org/my-dotfiles' || exit 1
    test "$REQUESTED_REF" = 'release-1.2' || exit 1
    test "$(canonicalize_repository "$REPOSITORY")" = 'https://github.com/my-org/my-dotfiles' || exit 1
    exit 0
  ) || return 1

  # 2. /tree/REF combined with --ref is rejected
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --repo someone/dotfiles/tree/main --ref other 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "--repo with /tree/REF cannot be combined with --ref." || return 1

  # 3. Empty ref after /tree/ is rejected
  out=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --repo someone/dotfiles/tree/ 2>&1)
  test $? -ne 0 || return 1
  assert_contains "$out" "Invalid or unsupported repository source: someone/dotfiles/tree/" || return 1

  return 0
}

origin_ref_resolution_and_ambiguity_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    (
      cd "$remote_repo" || exit 1
      git checkout -q -b feature
      printf 'feature\n' > feature.txt
      git add feature.txt
      git commit -q -m "feature commit"
      git tag -a -m "annotated tag v2.0" v2.0
      git tag v1.0
      # Create ambiguity: release is both a branch and a tag
      git branch release
      git tag release
      git checkout -q main
    )

    trace_log="$TRACE_LOG"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock

    # 1. Remote HEAD resolves
    REQUESTED_REF="HEAD"
    resolve_remote_ref
    test "$RESOLVED_FETCH_REF" = "HEAD" || exit 1
    test -n "$EXPECTED_COMMIT_SHA" || exit 1

    # 2. Full branch ref
    REQUESTED_REF="refs/heads/feature"
    resolve_remote_ref
    test "$RESOLVED_FETCH_REF" = "refs/heads/feature" || exit 1

    # 3. Full tag ref (annotated tag peels to commit)
    REQUESTED_REF="refs/tags/v2.0"
    resolve_remote_ref
    test "$RESOLVED_FETCH_REF" = "refs/tags/v2.0" || exit 1
    peeled_sha=$(git -C "$remote_repo" rev-parse "refs/tags/v2.0^{commit}")
    test "$EXPECTED_COMMIT_SHA" = "$peeled_sha" || exit 1

    # 4. Unambiguous shorthand branch
    REQUESTED_REF="feature"
    resolve_remote_ref
    test "$RESOLVED_FETCH_REF" = "refs/heads/feature" || exit 1

    # 5. Unambiguous shorthand tag
    REQUESTED_REF="v1.0"
    resolve_remote_ref
    test "$RESOLVED_FETCH_REF" = "refs/tags/v1.0" || exit 1

    # 6. Ambiguous shorthand (exists as branch AND tag) MUST reject
    REQUESTED_REF="release"
    if ( resolve_remote_ref ) >/dev/null 2>&1; then
      printf 'Expected resolve_remote_ref to fail on ambiguous shorthand\n' >&2
      exit 1
    fi

    # 7. Nonexistent ref MUST reject
    REQUESTED_REF="nonexistent_branch_xyz"
    if ( resolve_remote_ref ) >/dev/null 2>&1; then
      printf 'Expected resolve_remote_ref to fail on nonexistent ref\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

fetched_object_pinning_beats_malicious_local_refs_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    origin_commit=$(git -C "$remote_repo" rev-parse HEAD)

    checkout_dir=$(mktemp -d "$ROOT/checkout.XXXXXX")
    (
      cd "$checkout_dir" || exit 1
      git init -q
      git config remote.origin.url "https://github.com/taiansu/dotfiles"
      git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
      printf 'evil\n' > evil.txt
      git add evil.txt
      git -c user.email="attacker@example.com" -c user.name="Attacker" commit -q -m "malicious local commit"
      # Malicious local branch and tag named main
      git branch -M main
      git tag -f main
    )

    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    trace_log="$TRACE_LOG"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    CHECKOUT_DIR="$checkout_dir"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref
    (cd "$checkout_dir" && rm -f evil.txt && git -c user.email="attacker@example.com" -c user.name="Attacker" commit -q -a -m "clean")
    update_repository "$checkout_dir"

    # Assert checkout is at origin_commit, not malicious local commit
    actual_head=$(git -C "$checkout_dir" rev-parse HEAD)
    test "$actual_head" = "$origin_commit" || exit 1

    cleanup
    exit 0
  ) || return 1
  return 0
}

new_checkout_uses_init_and_single_fetch_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    origin_commit=$(git -C "$remote_repo" rev-parse HEAD)

    checkout_dir="$ROOT/new-checkout-$(date +%s)-$RANDOM"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    trace_log="$TRACE_LOG"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    CHECKOUT_DIR="$checkout_dir"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref
    initialize_repository "$checkout_dir"

    test -d "$checkout_dir/.git" || exit 1
    actual_head=$(git -C "$checkout_dir" rev-parse HEAD)
    test "$actual_head" = "$origin_commit" || exit 1

    # No local branch created (HEAD is detached)
    local_branches=$(git -C "$checkout_dir" for-each-ref --format='%(refname)' refs/heads/)
    test -z "$local_branches" || exit 1

    cleanup
    exit 0
  ) || return 1
  return 0
}

existing_checkout_cleanliness_and_origin_mismatch_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Origin URL mismatch
    checkout_mismatch=$(mktemp -d "$ROOT/chk-mismatch.XXXXXX")
    initialize_repository "$checkout_mismatch" || exit 1
    git -C "$checkout_mismatch" config remote.origin.url "https://github.com/other/repo"
    if ( validate_git_config "$checkout_mismatch" ) >/dev/null 2>&1; then
      printf 'Expected origin mismatch to fail\n' >&2
      exit 1
    fi

    # 2. Dirty tracked file
    checkout_dirty=$(mktemp -d "$ROOT/chk-dirty.XXXXXX")
    initialize_repository "$checkout_dirty" || exit 1
    printf 'modified\n' >> "$checkout_dirty/shell/dot-zshrc"
    if ( verify_clean_tree "$checkout_dirty" ) >/dev/null 2>&1; then
      printf 'Expected dirty tracked file to fail clean tree check\n' >&2
      exit 1
    fi

    # 3. Untracked file
    checkout_untracked=$(mktemp -d "$ROOT/chk-untracked.XXXXXX")
    initialize_repository "$checkout_untracked" || exit 1
    printf 'untracked\n' > "$checkout_untracked/untracked.txt"
    if ( verify_clean_tree "$checkout_untracked" ) >/dev/null 2>&1; then
      printf 'Expected untracked file to fail clean tree check\n' >&2
      exit 1
    fi

    # 4. Ignored file
    checkout_ignored=$(mktemp -d "$ROOT/chk-ignored.XXXXXX")
    initialize_repository "$checkout_ignored" || exit 1
    printf '.ignored\n' > "$checkout_ignored/.gitignore"
    (cd "$checkout_ignored" && git add .gitignore && git commit -q -m "add gitignore")
    printf 'ignored\n' > "$checkout_ignored/.ignored"
    if ( verify_clean_tree "$checkout_ignored" ) >/dev/null 2>&1; then
      printf 'Expected ignored file to fail clean tree check\n' >&2
      exit 1
    fi

    # 5. In-progress operation markers
    checkout_op=$(mktemp -d "$ROOT/chk-op.XXXXXX")
    initialize_repository "$checkout_op" || exit 1
    touch "$checkout_op/.git/MERGE_HEAD"
    if ( validate_git_admin "$checkout_op" ) >/dev/null 2>&1; then
      printf 'Expected MERGE_HEAD to fail admin validation\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

git_config_allowlist_and_hostile_configs_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    checkout_base=$(mktemp -d "$ROOT/chk-cfg.XXXXXX")
    initialize_repository "$checkout_base" || exit 1

    # Allowed config passes
    validate_git_config "$checkout_base" || exit 1

    # Test hostile config keys:
    hostile_configs=(
      "core.worktree=/tmp"
      "core.symlinks=false"
      "core.hookspath=/tmp/hooks"
      "core.fsmonitor=true"
      "core.unknownkey=value"
      "include.path=/tmp/evil.inc"
      "url.git@github.com:.insteadOf=https://github.com/"
      "filter.evil.clean=cat"
      "diff.evil.command=sh"
      "remote.upstream.url=https://github.com/other/repo"
      "remote.origin.fetch=+refs/heads/*:refs/remotes/evil/*"
      "branch.main.rebase=true"
    )

    for cfg in "${hostile_configs[@]}"; do
      key="${cfg%%=*}"
      val="${cfg#*=}"
      chk=$(mktemp -d "$ROOT/chk-cfg-sub.XXXXXX")
      initialize_repository "$chk" || exit 1
      git -C "$chk" config --local "$key" "$val" 2>/dev/null || printf '\n[%s]\n\t%s = %s\n' "${key%%.*}" "${key#*.}" "$val" >> "$chk/.git/config"
      if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
        printf 'Failed to reject hostile git config: %s\n' "$cfg" >&2
        exit 1
      fi
    done

    cleanup
    exit 0
  ) || return 1
  return 0
}

git_admin_boundaries_and_replacements_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Replacement refs
    chk_replace=$(mktemp -d "$ROOT/chk-rep.XXXXXX")
    initialize_repository "$chk_replace" || exit 1
    mkdir -p "$chk_replace/.git/refs/replace"
    touch "$chk_replace/.git/refs/replace/1234567890123456789012345678901234567890"
    if ( validate_git_admin "$chk_replace" ) >/dev/null 2>&1; then
      printf 'Expected replace refs to fail admin validation\n' >&2
      exit 1
    fi

    # 2. Grafts
    chk_graft=$(mktemp -d "$ROOT/chk-graft.XXXXXX")
    initialize_repository "$chk_graft" || exit 1
    mkdir -p "$chk_graft/.git/info"
    touch "$chk_graft/.git/info/grafts"
    if ( validate_git_admin "$chk_graft" ) >/dev/null 2>&1; then
      printf 'Expected info/grafts to fail admin validation\n' >&2
      exit 1
    fi

    # 3. Info attributes
    chk_attr=$(mktemp -d "$ROOT/chk-attr.XXXXXX")
    initialize_repository "$chk_attr" || exit 1
    mkdir -p "$chk_attr/.git/info"
    touch "$chk_attr/.git/info/attributes"
    if ( validate_git_admin "$chk_attr" ) >/dev/null 2>&1; then
      printf 'Expected info/attributes to fail admin validation\n' >&2
      exit 1
    fi

    # 4. Alternates
    chk_alt=$(mktemp -d "$ROOT/chk-alt.XXXXXX")
    initialize_repository "$chk_alt" || exit 1
    mkdir -p "$chk_alt/.git/objects/info"
    touch "$chk_alt/.git/objects/info/alternates"
    if ( validate_git_admin "$chk_alt" ) >/dev/null 2>&1; then
      printf 'Expected alternates to fail admin validation\n' >&2
      exit 1
    fi

    # 5. Linked worktree (.git is a file)
    chk_wt=$(mktemp -d "$ROOT/chk-wt.XXXXXX")
    mkdir -p "$chk_wt"
    printf 'gitdir: /tmp/other.git\n' > "$chk_wt/.git"
    if ( validate_git_admin "$chk_wt" ) >/dev/null 2>&1; then
      printf 'Expected linked worktree (.git file) to fail admin validation\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

fresh_index_defeats_hidden_worktree_modifications_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. assume-unchanged modified file
    chk_assume=$(mktemp -d "$ROOT/chk-assume.XXXXXX")
    initialize_repository "$chk_assume" || exit 1
    printf 'tampered\n' >> "$chk_assume/shell/dot-zshrc"
    git -C "$chk_assume" update-index --assume-unchanged shell/dot-zshrc
    if ( verify_clean_tree "$chk_assume" ) >/dev/null 2>&1; then
      printf 'Expected assume-unchanged modification to be caught by fresh index verification\n' >&2
      exit 1
    fi

    # 2. skip-worktree modified file
    chk_skip=$(mktemp -d "$ROOT/chk-skip.XXXXXX")
    initialize_repository "$chk_skip" || exit 1
    printf 'tampered\n' >> "$chk_skip/shell/dot-zshrc"
    git -C "$chk_skip" update-index --skip-worktree shell/dot-zshrc
    if ( verify_clean_tree "$chk_skip" ) >/dev/null 2>&1; then
      printf 'Expected skip-worktree modification to be caught by fresh index verification\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

staged_submodules_validation_and_containment_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    subm_repo=$(make_remote_repo)
    subm_commit=$(git -C "$subm_repo" rev-parse HEAD)

    remote_repo=$(make_remote_repo)
    (
      cd "$remote_repo" || exit 1
      git config -f .gitmodules submodule.helper.path ".vendor/fzf-git"
      git config -f .gitmodules submodule.helper.url "https://github.com/taiansu/helper"
      git update-index --add --cacheinfo 160000,"$subm_commit",.vendor/fzf-git
      git add .gitmodules
      git commit -q -m "add submodule helper"
    )

    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    printf 'https://github.com/taiansu/helper=%s\n' "$subm_repo" >> "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Valid submodule (hyphenated path, like the real fzf-git) initializes into embedded child .git
    chk_valid=$(mktemp -d "$ROOT/chk-subm-valid.XXXXXX")
    initialize_repository "$chk_valid" || exit 1

    test -d "$chk_valid/.vendor/fzf-git/.git" || exit 1
    test ! -L "$chk_valid/.vendor/fzf-git/.git" || exit 1
    test ! -f "$chk_valid/.vendor/fzf-git/.git" || exit 1
    sub_head=$(git -C "$chk_valid/.vendor/fzf-git" rev-parse HEAD)
    test "$sub_head" = "$subm_commit" || exit 1

    # 2. Hostile submodule definitions
    # 2a. Relative URL
    repo_rel=$(make_remote_repo)
    (
      cd "$repo_rel" || exit 1
      git config -f .gitmodules submodule.evil.path ".vendor/evil"
      git config -f .gitmodules submodule.evil.url "../evil.git"
      git update-index --add --cacheinfo 160000,"$subm_commit",.vendor/evil
      git add .gitmodules && git commit -q -m "bad sub"
    )
    printf 'https://github.com/taiansu/rel=%s\n' "$repo_rel" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/rel"
    resolve_remote_ref
    chk_bad=$(mktemp -d "$ROOT/chk-bad-rel.XXXXXX")
    if ( initialize_repository "$chk_bad" ) >/dev/null 2>&1; then
      printf 'Expected relative submodule URL to fail\n' >&2
      exit 1
    fi

    # 2b. Submodule inside selectable package (e.g. shell/sub)
    repo_pkg=$(make_remote_repo)
    (
      cd "$repo_pkg" || exit 1
      git config -f .gitmodules submodule.evil.path "shell/sub"
      git config -f .gitmodules submodule.evil.url "https://github.com/taiansu/helper"
      git update-index --add --cacheinfo 160000,"$subm_commit",shell/sub
      git add .gitmodules && git commit -q -m "bad sub inside package"
    )
    printf 'https://github.com/taiansu/pkg=%s\n' "$repo_pkg" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/pkg"
    resolve_remote_ref
    chk_bad_pkg=$(mktemp -d "$ROOT/chk-bad-pkg.XXXXXX")
    if ( initialize_repository "$chk_bad_pkg" ) >/dev/null 2>&1; then
      printf 'Expected submodule inside package directory to fail\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

command_trace_forbidden_operations_case() {
  local trace_log="$TRACE_LOG"
  test -f "$trace_log" || return 1
  test -s "$trace_log" || return 1
  if /usr/bin/grep -Eq -- 'reset --hard|clean -f|stash|submodule update --recursive' "$trace_log"; then
    printf 'Forbidden destructive command found in trace log!\n' >&2
    return 1
  fi
  return 0
}

unadvertised_40_hex_sha_rejection_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    trace_log="$TRACE_LOG"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    # Unadvertised valid 40-hex SHA must be rejected before fetch
    REQUESTED_REF="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    if ( resolve_remote_ref ) >/dev/null 2>&1; then
      printf 'Expected unadvertised 40-hex SHA to be rejected\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

existing_non_repo_and_origin_fetch_counts_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Existing non-repo directory (no .git)
    chk_nonrepo=$(mktemp -d "$ROOT/chk-nonrepo.XXXXXX")
    if ( validate_git_admin "$chk_nonrepo" ) >/dev/null 2>&1; then
      printf 'Expected existing non-repo directory to fail admin validation\n' >&2
      exit 1
    fi

    # 2. Missing remote.origin.fetch
    chk_nofetch=$(mktemp -d "$ROOT/chk-nofetch.XXXXXX")
    initialize_repository "$chk_nofetch" || exit 1
    git -C "$chk_nofetch" config --local --unset remote.origin.fetch
    if ( validate_git_config "$chk_nofetch" ) >/dev/null 2>&1; then
      printf 'Expected missing remote.origin.fetch to fail\n' >&2
      exit 1
    fi

    # 3. Duplicate remote.origin.url
    chk_dupurl=$(mktemp -d "$ROOT/chk-dupurl.XXXXXX")
    initialize_repository "$chk_dupurl" || exit 1
    git -C "$chk_dupurl" config --local --add remote.origin.url "https://github.com/taiansu/dotfiles"
    if ( validate_git_config "$chk_dupurl" ) >/dev/null 2>&1; then
      printf 'Expected duplicate remote.origin.url to fail\n' >&2
      exit 1
    fi

    # 4. Duplicate remote.origin.fetch
    chk_dupfetch=$(mktemp -d "$ROOT/chk-dupfetch.XXXXXX")
    initialize_repository "$chk_dupfetch" || exit 1
    git -C "$chk_dupfetch" config --local --add remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
    if ( validate_git_config "$chk_dupfetch" ) >/dev/null 2>&1; then
      printf 'Expected duplicate remote.origin.fetch to fail\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

admin_nested_symlinks_and_active_hooks_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Nested symlink in .git/objects/pack
    chk_sym_obj=$(mktemp -d "$ROOT/chk-symobj.XXXXXX")
    initialize_repository "$chk_sym_obj" || exit 1
    mkdir -p "$chk_sym_obj/.git/objects/pack"
    ln -s "/tmp" "$chk_sym_obj/.git/objects/pack/evil_link"
    if ( validate_git_admin "$chk_sym_obj" ) >/dev/null 2>&1; then
      printf 'Expected nested symlink in objects/pack to fail admin validation\n' >&2
      exit 1
    fi

    # 2. Nested symlink in .git/refs/heads/foo
    chk_sym_ref=$(mktemp -d "$ROOT/chk-symref.XXXXXX")
    initialize_repository "$chk_sym_ref" || exit 1
    mkdir -p "$chk_sym_ref/.git/refs/heads"
    ln -s "/tmp" "$chk_sym_ref/.git/refs/heads/evil_ref"
    if ( validate_git_admin "$chk_sym_ref" ) >/dev/null 2>&1; then
      printf 'Expected nested symlink in refs/heads to fail admin validation\n' >&2
      exit 1
    fi

    # 3. Active non-sample hook in .git/hooks/pre-commit
    chk_hook=$(mktemp -d "$ROOT/chk-hook.XXXXXX")
    initialize_repository "$chk_hook" || exit 1
    mkdir -p "$chk_hook/.git/hooks"
    printf '#!/bin/sh\nexit 0\n' > "$chk_hook/.git/hooks/pre-commit"
    chmod +x "$chk_hook/.git/hooks/pre-commit"
    if ( validate_git_admin "$chk_hook" ) >/dev/null 2>&1; then
      printf 'Expected active git hook to fail admin validation\n' >&2
      exit 1
    fi

    # 4. Sample hook passes
    rm -f "$chk_hook/.git/hooks/pre-commit"
    printf '#!/bin/sh\nexit 0\n' > "$chk_hook/.git/hooks/pre-commit.sample"
    validate_git_admin "$chk_hook" || exit 1

    cleanup
    exit 0
  ) || return 1
  return 0
}

worktree_leaf_hash_and_crlf_attribute_hiding_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Attribute hiding CRLF tampering
    chk_crlf=$(mktemp -d "$ROOT/chk-crlf.XXXXXX")
    initialize_repository "$chk_crlf" || exit 1
    # Add .gitattributes text=auto and rewrite shell/dot-zshrc with CRLF
    printf '* text=auto\n' > "$chk_crlf/.gitattributes"
    (cd "$chk_crlf" && git add .gitattributes && git -c user.email="t@e.com" -c user.name="T" commit -q -m "attrs")
    printf 'zshrc\r\n' > "$chk_crlf/shell/dot-zshrc"
    if ( verify_clean_tree "$chk_crlf" ) >/dev/null 2>&1; then
      printf 'Expected CRLF modified leaf to be caught by direct blob hash comparison\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

submodule_matrix_and_nested_levels_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    subm_lvl2=$(make_remote_repo)
    subm_lvl2_sha=$(git -C "$subm_lvl2" rev-parse HEAD)

    subm_lvl1=$(make_remote_repo)
    (
      cd "$subm_lvl1" || exit 1
      git config -f .gitmodules submodule.nested.path ".vendor/nested"
      git config -f .gitmodules submodule.nested.url "https://github.com/taiansu/nested"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/nested
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "nested subm"
    )
    subm_lvl1_sha=$(git -C "$subm_lvl1" rev-parse HEAD)

    remote_repo=$(make_remote_repo)
    (
      cd "$remote_repo" || exit 1
      git config -f .gitmodules submodule.helper.path ".vendor/helper"
      git config -f .gitmodules submodule.helper.url "https://github.com/taiansu/helper"
      git update-index --add --cacheinfo 160000,"$subm_lvl1_sha",.vendor/helper
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "subm lvl1"
    )

    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    printf 'https://github.com/taiansu/helper=%s\n' "$subm_lvl1" >> "$map_file"
    printf 'https://github.com/taiansu/nested=%s\n' "$subm_lvl2" >> "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. Multi-level nested submodule initialization
    chk_nested=$(mktemp -d "$ROOT/chk-nested.XXXXXX")
    initialize_repository "$chk_nested" || exit 1

    test -d "$chk_nested/.vendor/helper/.git" || exit 1
    test -d "$chk_nested/.vendor/helper/.vendor/nested/.git" || exit 1
    lvl2_head=$(git -C "$chk_nested/.vendor/helper/.vendor/nested" rev-parse HEAD)
    test "$lvl2_head" = "$subm_lvl2_sha" || exit 1

    # 2. Hostile submodule definitions:
    # 2a. SSH URL
    repo_ssh=$(make_remote_repo)
    (
      cd "$repo_ssh" || exit 1
      git config -f .gitmodules submodule.bad.path ".vendor/bad"
      git config -f .gitmodules submodule.bad.url "git@github.com:bad/bad.git"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/bad
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad ssh"
    )
    printf 'https://github.com/taiansu/ssh=%s\n' "$repo_ssh" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/ssh"
    resolve_remote_ref
    chk_bad=$(mktemp -d "$ROOT/chk-bad-ssh.XXXXXX")
    if ( initialize_repository "$chk_bad" ) >/dev/null 2>&1; then
      printf 'Expected SSH submodule URL to fail\n' >&2
      exit 1
    fi

    # 2b. Overlapping submodule paths (.vendor/a and .vendor/a/b)
    repo_overlap=$(make_remote_repo)
    (
      cd "$repo_overlap" || exit 1
      git config -f .gitmodules submodule.a.path ".vendor/a"
      git config -f .gitmodules submodule.a.url "https://github.com/taiansu/nested"
      git config -f .gitmodules submodule.ab.path ".vendor/a/b"
      git config -f .gitmodules submodule.ab.url "https://github.com/taiansu/nested"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/a
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad overlap"
    )
    printf 'https://github.com/taiansu/overlap=%s\n' "$repo_overlap" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/overlap"
    resolve_remote_ref
    chk_bad_ov=$(mktemp -d "$ROOT/chk-bad-ov.XXXXXX")
    if ( initialize_repository "$chk_bad_ov" ) >/dev/null 2>&1; then
      printf 'Expected overlapping submodule paths to fail\n' >&2
      exit 1
    fi

    # 2c. Command update mode
    repo_cmd=$(make_remote_repo)
    (
      cd "$repo_cmd" || exit 1
      git config -f .gitmodules submodule.cmd.path ".vendor/cmd"
      git config -f .gitmodules submodule.cmd.url "https://github.com/taiansu/nested"
      git config -f .gitmodules submodule.cmd.update "!calc"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/cmd
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad cmd"
    )
    printf 'https://github.com/taiansu/cmd=%s\n' "$repo_cmd" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/cmd"
    resolve_remote_ref
    chk_bad_cmd=$(mktemp -d "$ROOT/chk-bad-cmd.XXXXXX")
    if ( initialize_repository "$chk_bad_cmd" ) >/dev/null 2>&1; then
      printf 'Expected command update mode to fail\n' >&2
      exit 1
    fi

    # 2d. Non-checkout update mode (e.g. merge)
    repo_merge=$(make_remote_repo)
    (
      cd "$repo_merge" || exit 1
      git config -f .gitmodules submodule.merge.path ".vendor/merge"
      git config -f .gitmodules submodule.merge.url "https://github.com/taiansu/nested"
      git config -f .gitmodules submodule.merge.update "merge"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/merge
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad update merge"
    )
    printf 'https://github.com/taiansu/merge=%s\n' "$repo_merge" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/merge"
    resolve_remote_ref
    chk_bad_merge=$(mktemp -d "$ROOT/chk-bad-merge.XXXXXX")
    if ( initialize_repository "$chk_bad_merge" ) >/dev/null 2>&1; then
      printf 'Expected non-checkout update mode to fail\n' >&2
      exit 1
    fi

    # 2e. Duplicate submodule paths
    repo_dup=$(make_remote_repo)
    (
      cd "$repo_dup" || exit 1
      git config -f .gitmodules submodule.sub1.path ".vendor/dup"
      git config -f .gitmodules submodule.sub1.url "https://github.com/taiansu/nested"
      git config -f .gitmodules submodule.sub2.path ".vendor/dup"
      git config -f .gitmodules submodule.sub2.url "https://github.com/taiansu/nested"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/dup
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad duplicate path"
    )
    printf 'https://github.com/taiansu/dup=%s\n' "$repo_dup" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/dup"
    resolve_remote_ref
    chk_bad_dup=$(mktemp -d "$ROOT/chk-bad-dup.XXXXXX")
    if ( initialize_repository "$chk_bad_dup" ) >/dev/null 2>&1; then
      printf 'Expected duplicate submodule path to fail\n' >&2
      exit 1
    fi
    # 2f. File submodule URL
    repo_file=$(make_remote_repo)
    (
      cd "$repo_file" || exit 1
      git config -f .gitmodules submodule.f.path ".vendor/file"
      git config -f .gitmodules submodule.f.url "file:///path/to/repo"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/file
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad file url"
    )
    printf 'https://github.com/taiansu/file=%s\n' "$repo_file" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/file"
    resolve_remote_ref
    chk_bad_file=$(mktemp -d "$ROOT/chk-bad-file.XXXXXX")
    if ( initialize_repository "$chk_bad_file" ) >/dev/null 2>&1; then
      printf 'Expected file:// submodule URL to fail\n' >&2
      exit 1
    fi

    # 2g. Ext submodule URL
    repo_ext=$(make_remote_repo)
    (
      cd "$repo_ext" || exit 1
      git config -f .gitmodules submodule.e.path ".vendor/ext"
      git config -f .gitmodules submodule.e.url "ext::sh -c evil"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/ext
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad ext url"
    )
    printf 'https://github.com/taiansu/ext=%s\n' "$repo_ext" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/ext"
    resolve_remote_ref
    chk_bad_ext=$(mktemp -d "$ROOT/chk-bad-ext.XXXXXX")
    if ( initialize_repository "$chk_bad_ext" ) >/dev/null 2>&1; then
      printf 'Expected ext:: submodule URL to fail\n' >&2
      exit 1
    fi

    # 2h. Unknown submodule key (e.g. branch)
    repo_unk=$(make_remote_repo)
    (
      cd "$repo_unk" || exit 1
      git config -f .gitmodules submodule.u.path ".vendor/u"
      git config -f .gitmodules submodule.u.url "https://github.com/taiansu/nested"
      git config -f .gitmodules submodule.u.branch "main"
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/u
      git add .gitmodules && git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad unknown key"
    )
    printf 'https://github.com/taiansu/unk=%s\n' "$repo_unk" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/unk"
    resolve_remote_ref
    chk_bad_unk=$(mktemp -d "$ROOT/chk-bad-unk.XXXXXX")
    if ( initialize_repository "$chk_bad_unk" ) >/dev/null 2>&1; then
      printf 'Expected unknown submodule key to fail\n' >&2
      exit 1
    fi

    # 2i. Pre-existing non-repo child path with sentinel file
    chk_sentinel=$(mktemp -d "$ROOT/chk-sentinel.XXXXXX")
    mkdir -p "$chk_sentinel/.vendor/helper"
    printf 'sentinel_data\n' > "$chk_sentinel/.vendor/helper/sentinel.txt"
    REPOSITORY="taiansu/dotfiles"
    resolve_remote_ref
    if ( initialize_repository "$chk_sentinel" ) >/dev/null 2>&1; then
      printf 'Expected pre-existing non-repo child path to fail\n' >&2
      exit 1
    fi
    test -f "$chk_sentinel/.vendor/helper/sentinel.txt" || exit 1
    test "$(/bin/cat "$chk_sentinel/.vendor/helper/sentinel.txt")" = "sentinel_data" || exit 1

    # 2j. Wrong existing child submodule commit rejected without mutation
    chk_wrong_child=$(mktemp -d "$ROOT/chk-wrongchild.XXXXXX")
    initialize_repository "$chk_wrong_child" || exit 1
    (
      cd "$chk_wrong_child/.vendor/helper" || exit 1
      printf 'wrong\n' > wrong.txt
      git add wrong.txt
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "wrong commit"
    )
    tampered_child_sha=$(git -C "$chk_wrong_child/.vendor/helper" rev-parse HEAD)
    root_head_before=$(git -C "$chk_wrong_child" rev-parse HEAD)
    root_status_before=$(git -C "$chk_wrong_child" status --porcelain=v1)
    child_status_before=$(git -C "$chk_wrong_child/.vendor/helper" status --porcelain=v1)
    root_files_before=$(cd "$chk_wrong_child" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    child_files_before=$(cd "$chk_wrong_child/.vendor/helper" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    wrong_trace="$ROOT/wrong-child.trace"
    : > "$wrong_trace"
    export KAISIAN_GIT_TRACE_LOG="$wrong_trace"
    if ( update_repository "$chk_wrong_child" ) >/dev/null 2>&1; then
      printf 'Expected wrong child commit to fail update\n' >&2
      exit 1
    fi
    test "$(git -C "$chk_wrong_child" rev-parse HEAD)" = "$root_head_before" || exit 1
    test "$(git -C "$chk_wrong_child" status --porcelain=v1)" = "$root_status_before" || exit 1
    test "$(git -C "$chk_wrong_child/.vendor/helper" rev-parse HEAD)" = "$tampered_child_sha" || exit 1
    test "$(git -C "$chk_wrong_child/.vendor/helper" status --porcelain=v1)" = "$child_status_before" || exit 1
    test "$(cd "$chk_wrong_child" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)" = "$root_files_before" || exit 1
    test "$(cd "$chk_wrong_child/.vendor/helper" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)" = "$child_files_before" || exit 1
    ! /usr/bin/grep -Eq ' (fetch|checkout) ' "$wrong_trace" || exit 1

    # 2k. Gitlink in tree without .gitmodules
    repo_nogm=$(make_remote_repo)
    (
      cd "$repo_nogm" || exit 1
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/helper
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "gitlink without .gitmodules"
    )
    printf 'https://github.com/taiansu/nogm=%s\n' "$repo_nogm" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/nogm"
    resolve_remote_ref
    chk_nogm=$(mktemp -d "$ROOT/chk-nogm.XXXXXX")
    nogm_trace="$ROOT/nogm.trace"
    : > "$nogm_trace"
    export KAISIAN_GIT_TRACE_LOG="$nogm_trace"
    nogm_payload_before=""
    if test -d "$chk_nogm"; then
      nogm_payload_before=$(cd "$chk_nogm" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    fi
    if ( initialize_repository "$chk_nogm" ) >/dev/null 2>&1; then
      printf 'Expected gitlink without .gitmodules to fail\n' >&2
      exit 1
    fi
    nogm_payload_after=$(cd "$chk_nogm" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    test "$nogm_payload_after" = "$nogm_payload_before" || exit 1
    ! /usr/bin/grep -Eq ' checkout ' "$nogm_trace" || exit 1

    # 2l. Orphan definition in .gitmodules without gitlink in tree
    repo_orphan=$(make_remote_repo)
    (
      cd "$repo_orphan" || exit 1
      git config -f .gitmodules submodule.orphan.path ".vendor/orphan"
      git config -f .gitmodules submodule.orphan.url "https://github.com/taiansu/nested"
      git add .gitmodules
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "orphan .gitmodules definition"
    )
    printf 'https://github.com/taiansu/orphan=%s\n' "$repo_orphan" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/orphan"
    resolve_remote_ref
    chk_orphan=$(mktemp -d "$ROOT/chk-orphan.XXXXXX")
    orphan_trace="$ROOT/orphan.trace"
    : > "$orphan_trace"
    export KAISIAN_GIT_TRACE_LOG="$orphan_trace"
    orphan_payload_before=""
    if test -d "$chk_orphan"; then
      orphan_payload_before=$(cd "$chk_orphan" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    fi
    if ( initialize_repository "$chk_orphan" ) >/dev/null 2>&1; then
      printf 'Expected orphan .gitmodules definition without gitlink to fail\n' >&2
      exit 1
    fi
    orphan_payload_after=$(cd "$chk_orphan" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    test "$orphan_payload_after" = "$orphan_payload_before" || exit 1
    ! /usr/bin/grep -Eq ' checkout ' "$orphan_trace" || exit 1

    # 2m. Valid declaration set with an extra unlisted gitlink rejects pre-checkout
    repo_extra=$(make_remote_repo)
    (
      cd "$repo_extra" || exit 1
      git config -f .gitmodules submodule.helper.path ".vendor/helper"
      git config -f .gitmodules submodule.helper.url "https://github.com/taiansu/nested"
      git add .gitmodules
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/helper
      git update-index --add --cacheinfo 160000,"$subm_lvl2_sha",.vendor/unlisted
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "extra unlisted gitlink"
    )
    printf 'https://github.com/taiansu/extra=%s\n' "$repo_extra" >> "$map_file"
    REPOSITORY="https://github.com/taiansu/extra"
    resolve_remote_ref
    chk_extra=$(mktemp -d "$ROOT/chk-extra.XXXXXX")
    extra_trace="$ROOT/extra.trace"
    : > "$extra_trace"
    export KAISIAN_GIT_TRACE_LOG="$extra_trace"
    extra_payload_before=""
    if ( initialize_repository "$chk_extra" ) >/dev/null 2>&1; then
      printf 'Expected extra unlisted gitlink to fail\n' >&2
      exit 1
    fi
    extra_payload_after=$(cd "$chk_extra" && /usr/bin/find . -path './.git' -prune -o -type f -print | /usr/bin/sort)
    test "$extra_payload_after" = "$extra_payload_before" || exit 1
    ! /usr/bin/grep -Eq ' checkout ' "$extra_trace" || exit 1

    # 2m. Bad submodule path grammar cases
    bad_paths=(
      ".vendor/my sub"
      $'.vendor/my\tsub'
      $'.vendor/my\nsub'
      '.vendor\helper'
      '.vendor/helper*'
      '.vendor/helper?'
      '.vendor/[a]'
      '.vendor/./helper'
      '.vendor/helper/'
      '/.vendor/helper'
      '.vendor//helper'
      '.vendor/hel:per'
    )
    for bp in "${bad_paths[@]}"; do
      repo_bp=$(make_remote_repo)
      (
        cd "$repo_bp" || exit 1
        git config -f .gitmodules submodule.badp.path "$bp"
        git config -f .gitmodules submodule.badp.url "https://github.com/taiansu/nested"
        git add .gitmodules
        git -c user.email="t@e.com" -c user.name="T" commit -q -m "bad path"
      )
      printf 'https://github.com/taiansu/badp=%s\n' "$repo_bp" >> "$map_file"
      REPOSITORY="https://github.com/taiansu/badp"
      resolve_remote_ref
      chk_badp=$(mktemp -d "$ROOT/chk-badp.XXXXXX")
      if ( initialize_repository "$chk_badp" ) >/dev/null 2>&1; then
        printf 'Expected bad submodule path grammar to fail: %q\n' "$bp" >&2
        exit 1
      fi
    done

    cleanup
    exit 0
  ) || return 1
  return 0
}

fetch_head_substituted_mismatch_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # Tamper EXPECTED_COMMIT_SHA to simulate remote branch moving / substitution
    EXPECTED_COMMIT_SHA="1111111111111111111111111111111111111111"
    chk_subst=$(mktemp -d "$ROOT/chk-subst.XXXXXX")
    if ( initialize_repository "$chk_subst" ) >/dev/null 2>&1; then
      printf 'Expected FETCH_HEAD mismatch against EXPECTED_COMMIT_SHA to fail\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

worktree_bidirectional_mode_check_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    (
      cd "$remote_repo" || exit 1
      printf '#!/bin/sh\nexit 0\n' > exec_script.sh
      chmod +x exec_script.sh
      printf 'text\n' > normal_text.txt
      chmod -x normal_text.txt
      git add exec_script.sh normal_text.txt
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "modes test"
    )

    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    # 1. 100644 mode tampered to 755 (chmod +x)
    chk_tamper_exec=$(mktemp -d "$ROOT/chk-tamper1.XXXXXX")
    initialize_repository "$chk_tamper_exec" || exit 1
    chmod +x "$chk_tamper_exec/normal_text.txt"
    if ( verify_clean_tree "$chk_tamper_exec" ) >/dev/null 2>&1; then
      printf 'Expected 100644 leaf with chmod +x to fail bidirectional mode check\n' >&2
      exit 1
    fi

    # 2. 100755 mode tampered to 644 (chmod -x)
    chk_tamper_noexec=$(mktemp -d "$ROOT/chk-tamper2.XXXXXX")
    initialize_repository "$chk_tamper_noexec" || exit 1
    chmod -x "$chk_tamper_noexec/exec_script.sh"
    if ( verify_clean_tree "$chk_tamper_noexec" ) >/dev/null 2>&1; then
      printf 'Expected 100755 leaf with chmod -x to fail bidirectional mode check\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}

single_fetch_and_trace_assertions_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    trace_log="$ROOT/trace-single-fetch.log"
    : > "$trace_log"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref
    chk_single=$(mktemp -d "$ROOT/chk-single.XXXXXX")
    initialize_repository "$chk_single" || exit 1

    test -s "$trace_log" || exit 1
    base_env=$(printf 'ENV: HOME=%q PATH=%q LC_ALL=%q GIT_CONFIG_NOSYSTEM=%q GIT_CONFIG_GLOBAL=%q GIT_ATTR_NOSYSTEM=%q GIT_TERMINAL_PROMPT=%q GIT_ASKPASS=%q GIT_NO_REPLACE_OBJECTS=%q GIT_ALLOW_PROTOCOL=%q' "$SANDBOX/git-home" "/usr/bin:/bin:/usr/sbin:/sbin" "C" "1" "/dev/null" "1" "0" "/usr/bin/false" "1" "https")
    index_env="$base_env GIT_INDEX_FILE=$(printf '%q' "$SANDBOX/verify-index-$$")"
    expected_cmd[0]="git ls-remote $(printf '%q' "$CANONICAL_REPO")"
    expected_cmd[1]="git init $(printf '%q' "$chk_single")"
    expected_cmd[2]="git -C $(printf '%q' "$chk_single") config --local remote.origin.url $(printf '%q' "$CANONICAL_REPO")"
    expected_cmd[3]="git -C $(printf '%q' "$chk_single") config --local remote.origin.fetch $(printf '%q' '+refs/heads/*:refs/remotes/origin/*')"
    expected_cmd[4]="git -C $(printf '%q' "$chk_single") fetch --no-tags --depth=1 $(printf '%q' "$CANONICAL_REPO") $(printf '%q' "$RESOLVED_FETCH_REF")"
    expected_cmd[5]="git -C $(printf '%q' "$chk_single") rev-parse --verify $(printf '%q' 'FETCH_HEAD^{commit}')"
    expected_cmd[6]="git -C $(printf '%q' "$chk_single") ls-tree -r $(printf '%q' "$RESOLVED_COMMIT")"
    expected_cmd[7]="git -C $(printf '%q' "$chk_single") cat-file -e $(printf '%q' "$RESOLVED_COMMIT:.gitmodules")"
    expected_cmd[8]="git -C $(printf '%q' "$chk_single") rev-parse --is-bare-repository"
    expected_cmd[9]="git -C $(printf '%q' "$chk_single") rev-parse --absolute-git-dir"
    expected_cmd[10]="git -C $(printf '%q' "$chk_single") rev-parse --git-common-dir"
    expected_cmd[11]="git -C $(printf '%q' "$chk_single") config --local --list"
    expected_cmd[12]="git -C $(printf '%q' "$chk_single") checkout --detach $(printf '%q' "$RESOLVED_COMMIT") --"
    expected_cmd[13]="git -C $(printf '%q' "$chk_single") cat-file -e $(printf '%q' 'HEAD:.gitmodules')"
    expected_cmd[14]="${expected_cmd[8]}"
    expected_cmd[15]="${expected_cmd[9]}"
    expected_cmd[16]="${expected_cmd[10]}"
    expected_cmd[17]="${expected_cmd[11]}"
    expected_cmd[18]="git -C $(printf '%q' "$chk_single") diff-index --quiet HEAD --"
    expected_cmd[19]="git -C $(printf '%q' "$chk_single") read-tree HEAD"
    expected_cmd[20]="git -C $(printf '%q' "$chk_single") update-index -q --refresh"
    expected_cmd[21]="${expected_cmd[18]}"
    expected_cmd[22]="git -C $(printf '%q' "$chk_single") ls-tree -r HEAD"
    expected_cmd[23]="git -C $(printf '%q' "$chk_single") hash-object $(printf '%q' "$chk_single/.kaisian.json")"
    expected_cmd[24]="git -C $(printf '%q' "$chk_single") hash-object $(printf '%q' "$chk_single/git/dot-gitconfig")"
    expected_cmd[25]="git -C $(printf '%q' "$chk_single") hash-object $(printf '%q' "$chk_single/mise/dot-config/mise/config.toml")"
    expected_cmd[26]="git -C $(printf '%q' "$chk_single") hash-object $(printf '%q' "$chk_single/shell/dot-zshrc")"
    expected_cmd[27]="git -C $(printf '%q' "$chk_single") status --porcelain=v1 --untracked-files=all --ignored=matching --ignore-submodules=none"
    pair_index=0
    actual_env=""
    # Four tracked-file probes above are preceded by one ls-tree; this fixture has no extra payload.
    while IFS= read -r trace_line; do
      test -n "$trace_line" || exit 1
      case "$trace_line" in
        ENV:*) test -z "$actual_env" || exit 1; actual_env="$trace_line" ;;
        git\ *)
          test "$actual_env" = "$base_env" || test "$actual_env" = "$index_env" || exit 1
          test "$trace_line" = "${expected_cmd[$pair_index]}" || exit 1
          case "$pair_index" in 19|20|21) test "$actual_env" = "$index_env" ;; *) test "$actual_env" = "$base_env" ;; esac
          pair_index=$((pair_index + 1)); actual_env=""
          ;;
        *) exit 1 ;;
      esac
    done < "$trace_log"
    test "$pair_index" -eq 28 || exit 1
    test -z "$actual_env" || exit 1
    # Assert no refs/heads or refs/remotes created
    test -z "$(git -C "$chk_single" for-each-ref refs/heads/ refs/remotes/ 2>/dev/null)" || exit 1

    cleanup
    exit 0
  ) || return 1
  return 0
}

legitimate_submodule_advancement_c1_to_c2_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    subm_repo=$(make_remote_repo)
    c1_sha=$(git -C "$subm_repo" rev-parse HEAD)

    remote_repo=$(make_remote_repo)
    (
      cd "$remote_repo" || exit 1
      git config -f .gitmodules submodule.helper.path ".vendor/helper"
      git config -f .gitmodules submodule.helper.url "https://github.com/taiansu/helper"
      git update-index --add --cacheinfo 160000,"$c1_sha",.vendor/helper
      git add .gitmodules
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "parent with C1"
    )

    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    printf 'https://github.com/taiansu/helper=%s\n' "$subm_repo" >> "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    chk_advance=$(mktemp -d "$ROOT/chk-advance.XXXXXX")
    initialize_repository "$chk_advance" || exit 1

    # Verify initial checkout has C1
    c1_actual=$(git -C "$chk_advance/.vendor/helper" rev-parse HEAD)
    test "$c1_actual" = "$c1_sha" || exit 1

    # Now advance submodule in remote to C2
    (
      cd "$subm_repo" || exit 1
      printf 'feature2\n' > feature2.txt
      git add feature2.txt
      git -c user.email="t@e.com" -c user.name="T" commit -q -m "commit C2"
    )
    c2_sha=$(git -C "$subm_repo" rev-parse HEAD)

    # In parent remote, advance gitlink to C2 and commit
    (
      cd "$remote_repo" || exit 1
      git update-index --add --cacheinfo 160000,"$c2_sha",.vendor/helper
      git -c user.email="t@e.com" -c user.name="T" commit -q -a -m "parent with C2"
    )

    # Update checkout: must legitimately advance child submodule to C2
    resolve_remote_ref
    update_repository "$chk_advance" || exit 1

    c2_actual=$(git -C "$chk_advance/.vendor/helper" rev-parse HEAD)
    test "$c2_actual" = "$c2_sha" || exit 1

    cleanup
    exit 0
  ) || return 1
  return 0
}

config_lock_failure_suppresses_stderr_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"
    fail_marker="$ROOT/fake-config-failed"
    trace_log="$ROOT/config-failure.trace"
    : > "$trace_log"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"
    export KAISIAN_GIT_TRACE_LOG="$trace_log"
    export KAISIAN_FAKE_GIT_FAIL_ON_CONFIG_ORIGIN=1
    export KAISIAN_FAKE_GIT_FAIL_MARKER="$fail_marker"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    acquire_lock
    EXPECTED_COMMIT_SHA=$(git -C "$remote_repo" rev-parse HEAD)
    RESOLVED_FETCH_REF="refs/heads/main"
    chk_lock=$(mktemp -d "$ROOT/chk-cfglock.XXXXXX")
    out=$( ( initialize_repository "$chk_lock" ) 2>&1 )
    status=$?
    test "$status" -ne 0 || exit 1
    test -e "$fail_marker" || exit 1
    assert_contains "$out" "Git operation failed (failed to set origin url)." || exit 1
    ! assert_contains "$out" "fake-git:" || exit 1
    ! assert_contains "$out" "fatal:" || exit 1

    # The hook fails exactly once at origin.url; init succeeds and later calls never run.
    test "$(/usr/bin/grep -c '^git init ' "$trace_log")" -eq 1 || exit 1
    test "$(/usr/bin/grep -c ' config --local remote.origin.url ' "$trace_log")" -eq 1 || exit 1
    test "$(/usr/bin/grep -c ' config --local remote.origin.fetch ' "$trace_log")" -eq 0 || exit 1
    test "$(/usr/bin/grep -c ' fetch ' "$trace_log")" -eq 0 || exit 1
    cleanup
    exit 0
  ) || return 1
  return 0
}

path_poison_ambient_utility_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    test_home=$(make_home)
    fake_tools=$(make_fake_bin)
    make_behavioral_mock_stow "$fake_tools"
    cat << 'EOF' > "$fake_tools/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/fzf"
    cat << 'EOF' > "$fake_tools/brew"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/brew"
    export KAISIAN_BREW_EXEC="$fake_tools/brew"

    remote_repo=$(make_remote_repo)
    chk_dir="$test_home/.dotfiles"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    poison_marker="$ROOT/poison_triggered"
    poison_bin=$(mktemp -d "$ROOT/poison.XXXXXX")
    for tool in stat uname id find readlink awk tr cp rm dirname basename which plutil osascript git stow fzf; do
      cat << EOF > "$poison_bin/$tool"
#!/bin/sh
: > "$ROOT/poison_triggered_$tool"
exit 99
EOF
      chmod +x "$poison_bin/$tool"
    done
    # Prove the poison fixture itself is live under the restricted PATH.
    if ( PATH="$poison_bin" "$poison_bin/stat" ) >/dev/null 2>&1; then
      exit 1
    fi
    test -e "$ROOT/poison_triggered_stat" || exit 1
    for tool in stat uname id find readlink awk tr cp rm dirname basename which plutil osascript git stow fzf; do
      /bin/rm -f "$ROOT/poison_triggered_$tool"
    done

    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"
    export KAISIAN_GIT_TRACE_LOG="$TRACE_LOG"
    export KAISIAN_STOW_EXEC="$fake_tools/stow"
    export KAISIAN_FZF_EXEC="$fake_tools/fzf"
    export KAISIAN_PLUTIL_EXEC="/usr/bin/plutil"

    # Must succeed using literal /usr/bin and /bin paths without invoking poisoned tools
    (
      HOME="$test_home"
      PATH="$poison_bin"
      main --repo taiansu/dotfiles --ref main
    ) || exit 1

    # Assert no poison sentinels were created
    for tool in stat uname id find readlink awk tr cp rm dirname basename which plutil osascript git stow fzf; do
      test ! -e "$ROOT/poison_triggered_$tool" || exit 1
    done

    test -d "$chk_dir/.git" || exit 1
    exit 0
  ) || return 1
  return 0
}

core_config_pairs_matrix_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    CANONICAL_REPO="https://github.com/taiansu/dotfiles"
    REPOSITORY="taiansu/dotfiles"
    REQUESTED_REF="main"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"

    acquire_lock
    resolve_remote_ref

    chk=$(mktemp -d "$ROOT/chk-core.XXXXXX")
    initialize_repository "$chk" || exit 1

    # 1. Allowed boolean pairs pass
    for val in true false; do
      git -C "$chk" config --local core.filemode "$val"
      git -C "$chk" config --local core.ignorecase "$val"
      git -C "$chk" config --local core.precomposeunicode "$val"
      validate_git_config "$chk" || exit 1
    done

    # 2. Allowed absent/true pairs pass
    git -C "$chk" config --local core.symlinks true
    git -C "$chk" config --local core.protectHFS true
    git -C "$chk" config --local core.protectNTFS true
    validate_git_config "$chk" || exit 1

    # 3. Invalid core.symlinks
    for bad in false 0 1 foo; do
      git -C "$chk" config --local core.symlinks "$bad"
      if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
        printf 'Expected core.symlinks=%s to fail\n' "$bad" >&2
        exit 1
      fi
    done
    git -C "$chk" config --local --unset core.symlinks

    # 4. Invalid core.protectHFS / protectNTFS
    for bad in false 0 1 foo; do
      git -C "$chk" config --local core.protectHFS "$bad"
      if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
        printf 'Expected core.protectHFS=%s to fail\n' "$bad" >&2
        exit 1
      fi
    done
    git -C "$chk" config --local --unset core.protectHFS

    for bad in false 0 1 foo; do
      git -C "$chk" config --local core.protectNTFS "$bad"
      if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
        printf 'Expected core.protectNTFS=%s to fail\n' "$bad" >&2
        exit 1
      fi
    done
    git -C "$chk" config --local --unset core.protectNTFS

    # 5. Invalid core.repositoryformatversion / bare / logallrefupdates
    git -C "$chk" config --local core.repositoryformatversion 1
    if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
      printf 'Expected core.repositoryformatversion=1 to fail\n' >&2
      exit 1
    fi
    git -C "$chk" config --local core.repositoryformatversion 0

    git -C "$chk" config --local core.bare true
    if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
      printf 'Expected core.bare=true to fail\n' >&2
      exit 1
    fi
    git -C "$chk" config --local core.bare false

    git -C "$chk" config --local core.logallrefupdates false
    if ( validate_git_config "$chk" ) >/dev/null 2>&1; then
      printf 'Expected core.logallrefupdates=false to fail\n' >&2
      exit 1
    fi

    cleanup
    exit 0
  ) || return 1
  return 0
}


production_main_integration_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    test_home=$(make_home)
    fake_tools=$(make_fake_bin)
    make_behavioral_mock_stow "$fake_tools"
    cat << 'EOF' > "$fake_tools/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/fzf"

    cat << 'EOF' > "$fake_tools/brew"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/brew"
    export KAISIAN_BREW_EXEC="$fake_tools/brew"
    remote_repo=$(make_remote_repo)
    origin_commit=$(git -C "$remote_repo" rev-parse HEAD)

    chk_dir="$test_home/.dotfiles"
    map_file="$ROOT/fake-map.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"
    export KAISIAN_GIT_TRACE_LOG="$TRACE_LOG"
    export KAISIAN_STOW_EXEC="$fake_tools/stow"
    export KAISIAN_FZF_EXEC="$fake_tools/fzf"

    # 1. First run on absent checkout -> acquires checkout and resolves selection
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main
    ) || exit 1

    # Assert stow created links in HOME root
    test -L "$test_home/.zshrc" || exit 1
    test -L "$test_home/.gitconfig" || exit 1

    # 2. Second run on existing checkout -> updates cleanly
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main
    ) || exit 1

    head_sha2=$(git -C "$chk_dir" rev-parse HEAD)
    test "$head_sha2" = "$origin_commit" || exit 1

    exit 0
  ) || return 1
  return 0
}

run_case 'source repository URL and slug canonicalization matrix' source_canonicalization_matrix_case
run_case 'custom --repo requires explicit --ref' custom_repo_requires_ref_case
run_case '--repo OWNER/REPO/tree/REF supplies the ref' repo_tree_ref_case
run_case 'origin ref resolution and branch/tag ambiguity' origin_ref_resolution_and_ambiguity_case
run_case 'unadvertised 40-hex SHA is rejected before fetch' unadvertised_40_hex_sha_rejection_case
run_case 'FETCH_HEAD mismatch against EXPECTED_COMMIT_SHA rejection' fetch_head_substituted_mismatch_case
run_case 'fetched object pinning beats same-named malicious local refs' fetched_object_pinning_beats_malicious_local_refs_case
run_case 'new checkout uses git init and single fetch without local/tracking branches' new_checkout_uses_init_and_single_fetch_case
run_case 'single fetch count and trace log sanitized environment assertions' single_fetch_and_trace_assertions_case
task5_mapping_fixture_case() {
  t=$(mktemp -d "$ROOT/task5.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/shell/dot-config/zsh" "$t/home" "$t/sandbox" || return 1
  printf x > "$t/checkout/shell/dot-config/zsh/aliasrc" || return 1
  GIT_CONFIG_NOSYSTEM=1 git -C "$t/checkout" init -q || return 1
  GIT_CONFIG_NOSYSTEM=1 git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || return 1
  GIT_CONFIG_NOSYSTEM=1 git -C "$t/checkout" -c commit.gpgSign=false config user.name test || return 1
  GIT_CONFIG_NOSYSTEM=1 git -C "$t/checkout" add . || return 1
  GIT_CONFIG_NOSYSTEM=1 git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || return 1
  printf 'shell\tShell\tShell\n' > "$t/sandbox/groups.tsv" || return 1
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    CHECKOUT_DIR="$t/checkout"
    SANDBOX="$t/sandbox"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    test "$(wc -l < "$SANDBOX/mapping.tsv" | tr -d ' ')" = 3 || exit 1
    test "$(sed -n '1p' "$SANDBOX/mapping.tsv")" = "$(printf 'dir\tshell\tdot-config\t.config\t.config')" || exit 1
    test "$(sed -n '2p' "$SANDBOX/mapping.tsv")" = "$(printf 'dir\tshell\tdot-config/zsh\t.config/zsh\t.config/zsh')" || exit 1
    test "$(sed -n '3p' "$SANDBOX/mapping.tsv")" = "$(printf 'file\tshell\tdot-config/zsh/aliasrc\t.config/zsh/aliasrc\t.config/zsh/aliasrc')" || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}
task5_shared_directory_coalescing_case() {
  t=$(mktemp -d "$ROOT/task5-shared.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/pkg1/dot-config" "$t/checkout/pkg2/dot-config" "$t/sandbox"
  printf a > "$t/checkout/pkg1/dot-config/a"; printf b > "$t/checkout/pkg2/dot-config/b"
  git -C "$t/checkout" init -q
  git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
  git -C "$t/checkout" -c commit.gpgSign=false config user.name test
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture
  printf 'pkg1\tone\tone\npkg2\ttwo\ttwo\n' > "$t/sandbox/groups.tsv"
  printf 'pkg1\npkg2\n' > "$t/sandbox/selected.txt"
  ( export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"; build_package_map && validate_typed_tree && test "$(grep -c '^dir.*\.config' "$SANDBOX/mapping.tsv")" = 1 )
  status=$?; /bin/rm -rf "$t"; return "$status"
}

task5_prefix_collision_case() {
  t=$(mktemp -d "$ROOT/task5-prefix.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/pkg/-q" "$t/checkout/normal" "$t/sandbox"
  printf x > "$t/checkout/pkg/-q/file"; printf y > "$t/checkout/normal/file"
  git -C "$t/checkout" init -q
  git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
  git -C "$t/checkout" -c commit.gpgSign=false config user.name test
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }
  printf 'pkg\tq\tq\nnormal\tn\tn\n' > "$t/sandbox/groups.tsv"; printf 'pkg\nnormal\n' > "$t/sandbox/selected.txt"
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    build_package_map && validate_typed_tree || exit 1
    expected_files=$(printf 'file\tpkg\t-q/file\t-q/file\t-q/file\nfile\tnormal\tfile\tfile\tfile')
    test "$(grep '^file	' "$SANDBOX/mapping.tsv")" = "$expected_files" || exit 1
    expected_full=$(printf 'dir\tpkg\t-q\t-q\t-q\nfile\tpkg\t-q/file\t-q/file\t-q/file\nfile\tnormal\tfile\tfile\tfile')
    test "$(cat "$SANDBOX/mapping.tsv")" = "$expected_full" || exit 1
  )
  status=$?; /bin/rm -rf "$t"; return "$status"
}

task5_unselected_declared_rejection_case() {
  t=$(mktemp -d "$ROOT/task5-declared.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/good" "$t/checkout/bad/dot-config" "$t/sandbox"
  printf g > "$t/checkout/good/file"; printf x > "$t/checkout/bad/dot-config/x"
  git -C "$t/checkout" init -q
  git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
  git -C "$t/checkout" -c commit.gpgSign=false config user.name test
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm baseline || { /bin/rm -rf "$t"; return 1; }
  printf 'good\tgood\tgood\nbad\tbad\tbad\n' > "$t/sandbox/groups.tsv"; printf 'good\n' > "$t/sandbox/selected.txt"
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    build_package_map && validate_typed_tree || exit 1
    test "$(wc -l < "$SANDBOX/mapping.tsv" | tr -d ' ')" = 3 || exit 1
    test "$(sed -n '1p' "$SANDBOX/mapping.tsv")" = "$(printf 'file\tgood\tfile\tfile\tfile')" || exit 1
    test "$(sed -n '2p' "$SANDBOX/mapping.tsv")" = "$(printf 'dir\tbad\tdot-config\t.config\t.config')" || exit 1
    test "$(sed -n '3p' "$SANDBOX/mapping.tsv")" = "$(printf 'file\tbad\tdot-config/x\t.config/x\t.config/x')" || exit 1
  ) || { /bin/rm -rf "$t"; return 1; }
  printf h > "$t/checkout/bad/.hidden"
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm invalid || { /bin/rm -rf "$t"; return 1; }
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    ! build_package_map && grep -F -q -e $'file\tgood\tfile\tfile\tfile' "$SANDBOX/mapping.tsv"
  )
  status=$?; /bin/rm -rf "$t"; return "$status"
}

# The package map must skip what stow's own <package>/.stow-local-ignore skips,
# so preflight never claims (and backs up) a target stow will not link.
task5_stow_local_ignore_case() {
  t=$(mktemp -d "$ROOT/task5-ignore.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/home/dot-config/karabiner" "$t/checkout/home/dot-config/zsh" "$t/checkout/home/notes" "$t/sandbox"
  printf '{}' > "$t/checkout/home/dot-config/karabiner/karabiner.json"
  printf 'a' > "$t/checkout/home/dot-config/zsh/aliasrc"
  printf 'x' > "$t/checkout/home/notes/scratch.md"
  printf 'keep' > "$t/checkout/home/dot-zshrc"
  cat << 'EOF' > "$t/checkout/home/.stow-local-ignore"
# comments and blank lines are fine

^/\.stow-local-ignore$
^/\.config/karabiner$
scratch\.md
EOF
  git -C "$t/checkout" init -q
  git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
  git -C "$t/checkout" -c commit.gpgSign=false config user.name test
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }
  printf 'home\th\th\n' > "$t/sandbox/groups.tsv"; printf 'home\n' > "$t/sandbox/selected.txt"
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    build_package_map && validate_typed_tree || exit 1
    # Only aliasrc and dot-zshrc reach the map: the ignore file, the karabiner
    # subtree, and the bare-name match are absent.
    test "$(grep -c '^file	' "$SANDBOX/mapping.tsv")" = 2 || exit 1
    grep -q 'dot-config/zsh/aliasrc' "$SANDBOX/mapping.tsv" || exit 1
    grep -q 'dot-zshrc' "$SANDBOX/mapping.tsv" || exit 1
    ! grep -q 'karabiner' "$SANDBOX/mapping.tsv" || exit 1
    ! grep -q 'scratch' "$SANDBOX/mapping.tsv" || exit 1
    ! grep -q 'stow-local-ignore' "$SANDBOX/mapping.tsv" || exit 1
  ) || { /bin/rm -rf "$t"; return 1; }
  # A rule outside the literal subset is rejected with the rule in the message
  printf '^/\\.config/.*cache$\n' >> "$t/checkout/home/.stow-local-ignore"
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm regex || { /bin/rm -rf "$t"; return 1; }
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    out=$(build_package_map 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out" 'Unsupported .stow-local-ignore rule' || exit 1
    assert_contains "$out" '^/\.config/.*cache$' || exit 1
  )
  status=$?; /bin/rm -rf "$t"; return "$status"
}

# Six prompt-* packages all ship dot-config/zsh/prompt.zsh. Only the selected
# one competes for the target; selecting two of them is a real collision.
task5_unselected_shared_target_case() {
  t=$(mktemp -d "$ROOT/task5-shared-target.XXXXXX") || return 1
  /bin/mkdir -p "$t/checkout/prompt-a/dot-config/zsh" "$t/checkout/prompt-b/dot-config/zsh" "$t/sandbox"
  printf a > "$t/checkout/prompt-a/dot-config/zsh/prompt.zsh"
  printf b > "$t/checkout/prompt-b/dot-config/zsh/prompt.zsh"
  git -C "$t/checkout" init -q
  git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
  git -C "$t/checkout" -c commit.gpgSign=false config user.name test
  git -C "$t/checkout" add . && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }
  printf 'prompt-a\ta\ta\nprompt-b\tb\tb\n' > "$t/sandbox/groups.tsv"
  printf 'prompt-a\n' > "$t/sandbox/selected.txt"
  (
    export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"
    build_package_map && validate_typed_tree || exit 1
    # Both packages are still mapped; preflight filters by selection later.
    test "$(grep -c '^file	' "$SANDBOX/mapping.tsv")" = 2 || exit 1
    printf 'prompt-a\nprompt-b\n' > "$SANDBOX/selected.txt"
    ! validate_typed_tree || exit 1
  )
  status=$?; /bin/rm -rf "$t"; return "$status"
}

task5_nonascii_locale_rejection_case() {
  t=$(mktemp -d "$ROOT/task5-locale.XXXXXX") || return 1
  /bin/mkdir -p "$t/sandbox"
  printf 'file\tpkg\tbad-é\tbad-é\tbad-é\n' > "$t/sandbox/mapping.tsv"
  ( export KAISIAN_TESTING=1; export LC_ALL=en_US.UTF-8; . "$SCRIPT"; SANDBOX="$t/sandbox"; MAPPING_FILE="$t/sandbox/mapping.tsv"; ! validate_typed_tree )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_all_node_boundary_rejection_case() {
  for kind in clean empty hidden nonascii control symlink nestedgit gitlink untracked ignored; do
    t=$(mktemp -d "$ROOT/task5-nodes.XXXXXX") || return 1
    /bin/mkdir -p "$t/checkout/pkg/dot-config" "$t/sandbox"
    printf x > "$t/checkout/pkg/dot-config/x"
    git -C "$t/checkout" init -q
    git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid
    git -C "$t/checkout" -c commit.gpgSign=false config user.name test
    printf 'pkg\tpkg\tpkg\n' > "$t/sandbox/groups.tsv"; printf 'pkg\n' > "$t/sandbox/selected.txt"
    expect=0
    git -C "$t/checkout" add pkg/dot-config/x
    git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm base || { /bin/rm -rf "$t"; return 1; }
    case "$kind" in
      clean) ;;
      empty) mkdir "$t/checkout/pkg/empty"; expect=1 ;;
      hidden)
        printf h > "$t/checkout/pkg/.hidden"
        git -C "$t/checkout" add -A && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm hidden || { /bin/rm -rf "$t"; return 1; }
        expect=1
        ;;
      nonascii)
        printf n > "$t/checkout/pkg/dot-é"
        git -C "$t/checkout" add -A && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm nonascii || { /bin/rm -rf "$t"; return 1; }
        expect=1
        ;;
      control)
        bad=$(printf 'bad\001')
        printf c > "$t/checkout/pkg/$bad"
        git -C "$t/checkout" add -A && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm control || { /bin/rm -rf "$t"; return 1; }
        expect=1
        ;;
      symlink)
        ln -s dot-config/x "$t/checkout/pkg/link"
        git -C "$t/checkout" add -A && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm symlink || { /bin/rm -rf "$t"; return 1; }
        expect=1
        ;;
      nestedgit)
        mkdir -p "$t/checkout/pkg/nested/.git"
        expect=1
        ;;
      gitlink)
        sha=$(git -C "$t/checkout" rev-parse HEAD)
        mkdir -p "$t/checkout/pkg/gitlink"
        printf g > "$t/checkout/pkg/gitlink/file"
        git -C "$t/checkout" update-index --add --cacheinfo 160000,"$sha",pkg/gitlink
        git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm gitlink || { /bin/rm -rf "$t"; return 1; }
        expect=1
        ;;
      untracked)
        printf u > "$t/checkout/pkg/untracked"
        expect=1
        ;;
      ignored)
        printf 'pkg/ignored\n' > "$t/checkout/.gitignore"
        git -C "$t/checkout" add .gitignore && git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm ignore || { /bin/rm -rf "$t"; return 1; }
        printf i > "$t/checkout/pkg/ignored"
        expect=1
        ;;
    esac
    case "$kind" in
      clean|hidden|nonascii|control|symlink|gitlink)
        test -z "$(git -C "$t/checkout" status --porcelain)" || { /bin/rm -rf "$t"; return 1; }
        ;;
    esac
    ( export KAISIAN_TESTING=1; . "$SCRIPT"; CHECKOUT_DIR="$t/checkout"; SANDBOX="$t/sandbox"; build_package_map )
    actual=$?
    test "$actual" -eq "$expect" || { /bin/rm -rf "$t"; return 1; }
    /bin/rm -rf "$t"
  done
  return 0
}

run_case 'Task 5 shared directory coalescing' task5_shared_directory_coalescing_case
run_case 'Task 5 prefix collision rejection' task5_prefix_collision_case
run_case 'Task 5 declared unselected rejection' task5_unselected_declared_rejection_case
run_case 'Task 5 non-C locale non-ASCII rejection' task5_nonascii_locale_rejection_case
run_case 'Task 5 all-node boundary rejection' task5_all_node_boundary_rejection_case

run_case 'existing checkout cleanliness, untracked/ignored files, and origin mismatch' existing_checkout_cleanliness_and_origin_mismatch_case
run_case 'existing non-repo directory and exact origin/fetch counts' existing_non_repo_and_origin_fetch_counts_case
run_case 'git config strict allowlist and hostile config rejection' git_config_allowlist_and_hostile_configs_case
run_case 'core config allowed pairs and symlinks boolean validation' core_config_pairs_matrix_case
run_case 'git admin boundaries, replacements, grafts, and linked worktrees' git_admin_boundaries_and_replacements_case
run_case 'git admin nested symlinks and active hook rejection' admin_nested_symlinks_and_active_hooks_case
run_case 'fresh index verification defeats assume-unchanged and skip-worktree' fresh_index_defeats_hidden_worktree_modifications_case
run_case 'direct worktree leaf hash comparison catches attribute CRLF hiding' worktree_leaf_hash_and_crlf_attribute_hiding_case
run_case 'worktree leaf bidirectional mode check and CRLF attribute hiding' worktree_bidirectional_mode_check_case
run_case 'staged submodules validation, containment, and non-package isolation' staged_submodules_validation_and_containment_case
run_case 'submodule matrix, nested levels, and hostile definition rejection' submodule_matrix_and_nested_levels_case
run_case 'legitimate submodule advancement C1 to C2 during parent update' legitimate_submodule_advancement_c1_to_c2_case
run_case 'config lock failure suppresses raw stderr and emits localized error' config_lock_failure_suppresses_stderr_case
run_case 'poisoned PATH ambient utility immunity' path_poison_ambient_utility_case
run_case 'production main wiring through acquisition and manifest selection' production_main_integration_case
run_case 'executed command trace contains no forbidden destructive operations' command_trace_forbidden_operations_case
run_case 'manifest planning exposes group metadata and selects the default profile' manifest_valid_and_tsv_output_case
run_case 'invalid manifest syntax, types, schema, and unknown keys fail' manifest_invalid_syntax_and_types_case
run_case 'declared groups need real package directories; extra directories are ignored' manifest_package_directory_alignment_case
run_case 'duplicate JSON keys use the last value' manifest_duplicate_key_behavior_case
run_case 'default (no flag) uses the default profile, else all packages; --all resolves all' selection_default_and_all_case
run_case '--prompt swaps the default profile prompt group' selection_prompt_case
run_case '--profile selects profile packages in manifest order' selection_profile_case
run_case '--groups parses comma list, trims whitespace, deduplicates, and resolves in manifest order' selection_groups_case
run_case 'interactive fzf selection, cancellation, localization, and error semantics' selection_interactive_fzf_case

run_case '--help succeeds when git/stow/fzf are absent' help_without_tools_case
run_case '--profile/--groups/--interactive/--all reject every pair' selection_mutual_exclusion_case
run_case 'unknown arguments and missing values fail' unknown_and_missing_values_case
run_case '--lang accepts only en and zh-TW' lang_validation_case
run_case 'LC_ALL > LC_MESSAGES > LANG > English fallback' locale_precedence_case
run_case 'zh, zh_TW.UTF-8, and zh-Hant select zh-TW text' chinese_locale_variants_case
run_case 'normal execution reports every missing prerequisite without installing it' missing_prerequisites_case
run_case 'relative, missing, symlinked, unowned, or unwritable HOME fails' home_validation_case
run_case 'existing /private/tmp/kaisian-$UID.lock fails and is never removed' existing_lock_case
run_case 'runs with different TMPDIR values contend on the same fixed lock' tmpdir_lock_contention_case
run_case 'checkout/state paths equal to, above, or below the lock fail; sibling paths pass' path_overlap_with_lock_case
run_case 'cleanup leaves an unrecognized lock entry untouched' cleanup_leaves_unrecognized_lock_case
run_case 'bilingual message key parity and unknown key check' message_key_parity_case
run_case 'run_git environment sanitization' run_git_sanitization_case
run_case 'run_stow environment sanitization' run_stow_sanitization_case
run_case 'behavioral stow probes in require_prerequisites' stow_behavioral_probes_case
run_case 'production runner hook immunity' production_hook_immunity_case
run_case 'compat probe failure on ignored compat behavior' compat_probe_failure_on_ignored_compat_case
run_case 'subshell lock cleanup safety on assertion failure' lock_cleanup_on_subshell_failure_case
run_case 'discover_executable does not execute external which, dirname, or basename from PATH' discover_executable_purity_case
run_case 'nonempty .stow-global-ignore makes probe fail while empty succeeds' stow_nonempty_ignore_probe_failure_case
run_case 'Task 5 normalized package mapping fixture' task5_mapping_fixture_case
run_case 'package .stow-local-ignore excludes anchored paths and bare names; other rules are rejected' task5_stow_local_ignore_case
run_case 'unselected packages may share a target; two selected packages may not' task5_unselected_shared_target_case

task5_preflight_targets_classification_case() {
  t=$(mktemp -d "$ROOT/task5-preflight-class.XXXXXX") || return 1
  chk="$t/checkout/pkg"
  hm="$t/home"
  sb="$t/sandbox"
  mkdir -p "$chk/dot-config" "$hm/.config" "$sb"

  printf 'absent\n' > "$chk/dot-config/absent_file"
  printf 'exact_abs\n' > "$chk/dot-zshrc"
  printf 'exact_rel\n' > "$chk/dot-gitconfig"
  printf 'exact_chain\n' > "$chk/dot-config/chain_target"
  printf 'regular\n' > "$chk/dot-config/regular_file"
  printf 'dir_as_file\n' > "$chk/dot-config/dir_target"
  printf 'broken_sym\n' > "$chk/dot-config/broken_sym"
  printf 'wrong_sym\n' > "$chk/dot-config/wrong_sym"

  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" init -q || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" add . || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

  ln -s "$chk/dot-zshrc" "$hm/.zshrc"
  ln -s "../checkout/pkg/dot-gitconfig" "$hm/.gitconfig"
  ln -s "$chk/dot-config/chain_target" "$hm/.config/chain_alias"
  ln -s "$hm/.config/chain_alias" "$hm/.config/chain_target"
  printf 'existing_regular\n' > "$hm/.config/regular_file"
  mkdir -p "$hm/.config/dir_target"
  ln -s "$t/nonexistent_dest" "$hm/.config/broken_sym"
  printf 'other\n' > "$hm/other_file"
  ln -s "$hm/other_file" "$hm/.config/wrong_sym"

  zshrc_target=$(/usr/bin/readlink "$hm/.zshrc")
  gitconfig_target=$(/usr/bin/readlink "$hm/.gitconfig")
  chain_target=$(/usr/bin/readlink "$hm/.config/chain_target")
  regular_ino=$(/usr/bin/stat -f '%i' "$hm/.config/regular_file")
  dir_ino=$(/usr/bin/stat -f '%i' "$hm/.config/dir_target")
  broken_target=$(/usr/bin/readlink "$hm/.config/broken_sym")
  wrong_target=$(/usr/bin/readlink "$hm/.config/wrong_sym")

  # Precreate collision candidate root
  fixed_time="20260819T000000Z"
  precreated_candidate="$hm/.local/state/kaisian/backups/$fixed_time-$$"
  mkdir -p "$precreated_candidate"

  printf 'pkg\tpkg\tpkg\n' > "$sb/groups.tsv"
  printf 'pkg\n' > "$sb/selected.txt"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    CHECKOUT_DIR="$t/checkout"
    SANDBOX="$sb"
    PHYSICAL_HOME="$hm"
    STATE_ROOT="$hm/.local/state/kaisian"
    KAISIAN_TEST_TIME="$fixed_time"

    build_package_map || exit 1
    validate_typed_tree || exit 1
    preflight_targets || exit 1

    # Assert deterministic collision resolution suffix -1
    expected_candidate="$hm/.local/state/kaisian/backups/$fixed_time-$$-1"
    test "$BACKUP_ROOT" = "$expected_candidate" || exit 1

    conflicts_content=$(cat "$sb/conflicts.tsv")

    # Absent, exact absolute, exact relative, and exact chained must NOT be in conflicts
    case "$conflicts_content" in
      *"$hm/.config/absent_file"*) exit 1 ;;
      *"$hm/.zshrc"*) exit 1 ;;
      *"$hm/.gitconfig"*) exit 1 ;;
      *"$hm/.config/chain_target"*) exit 1 ;;
    esac

    # Assert exact two-field format per line
    while IFS= read -r line || test -n "$line"; do
      field1=${line%%$'\t'*}
      field2=${line#*$'\t'}
      test -n "$field1" || exit 1
      test -n "$field2" || exit 1
      case "$field2" in *$'\t'*) exit 1 ;; esac
    done < "$sb/conflicts.tsv"

    # Exact planned paths in conflicts.tsv in deterministic mapping order
    expected_conflicts=$(printf '%s\t%s\n%s\t%s\n%s\t%s\n%s\t%s' \
      "$hm/.config/broken_sym" "$expected_candidate/files/.config/broken_sym" \
      "$hm/.config/dir_target" "$expected_candidate/files/.config/dir_target" \
      "$hm/.config/regular_file" "$expected_candidate/files/.config/regular_file" \
      "$hm/.config/wrong_sym" "$expected_candidate/files/.config/wrong_sym")
    test "$conflicts_content" = "$expected_conflicts" || exit 1

    # Invariant snapshots
    test ! -e "$hm/.config/absent_file" || exit 1
    test "$(/usr/bin/readlink "$hm/.zshrc")" = "$zshrc_target" || exit 1
    test "$(/usr/bin/readlink "$hm/.gitconfig")" = "$gitconfig_target" || exit 1
    test "$(/usr/bin/readlink "$hm/.config/chain_target")" = "$chain_target" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/regular_file")" = "$regular_ino" || exit 1
    test "$(cat "$hm/.config/regular_file")" = "existing_regular" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/dir_target")" = "$dir_ino" || exit 1
    test "$(/usr/bin/readlink "$hm/.config/broken_sym")" = "$broken_target" || exit 1
    test "$(/usr/bin/readlink "$hm/.config/wrong_sym")" = "$wrong_target" || exit 1

    # Candidate BACKUP_ROOT must NOT be created by preflight
    test ! -e "$expected_candidate" || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_preflight_targets_rejection_case() {
  for kind in symlink_parent file_parent fifo_node socket_node char_device control_byte_home control_byte_state escape_home; do
    t=$(mktemp -d "$ROOT/task5-preflight-rej.XXXXXX") || return 1
    chk="$t/checkout/pkg"
    hm="$t/home"
    sb="$t/sandbox"
    mkdir -p "$chk/dot-config/app" "$chk/dev" "$hm/.config" "$sb"

    printf 'leaf\n' > "$chk/dot-config/app/leaf"
    printf 'null\n' > "$chk/dev/null"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" init -q || { /bin/rm -rf "$t"; return 1; }
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" add . || { /bin/rm -rf "$t"; return 1; }
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

    printf 'pkg\tpkg\tpkg\n' > "$sb/groups.tsv"
    printf 'pkg\n' > "$sb/selected.txt"

    case "$kind" in
      symlink_parent)
        mkdir -p "$t/real_app"
        ln -s "$t/real_app" "$hm/.config/app"
        ;;
      file_parent)
        printf 'file_parent\n' > "$hm/.config/app"
        ;;
      fifo_node)
        mkdir -p "$hm/.config/app"
        mkfifo "$hm/.config/app/leaf"
        test -p "$hm/.config/app/leaf" || { /bin/rm -rf "$t"; return 1; }
        ;;
      socket_node)
        mkdir -p "$hm/.config/app"
        ( cd "$hm/.config/app" && python3 -c "import socket as s; sock = s.socket(s.AF_UNIX); sock.bind('leaf')" ) || { /bin/rm -rf "$t"; return 1; }
        test -S "$hm/.config/app/leaf" || { /bin/rm -rf "$t"; return 1; }
        ;;
      char_device)
        ;;
      control_byte_home)
        ;;
      control_byte_state)
        ;;
      escape_home)
        ;;
    esac

    (
      export KAISIAN_TESTING=1
      . "$SCRIPT"
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$sb"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"

      build_package_map || exit 1
      validate_typed_tree || exit 1

      if test "$kind" = "char_device"; then
        PHYSICAL_HOME="/"
        test -c "/dev/null" || exit 1
      elif test "$kind" = "control_byte_home"; then
        tab_char=$'\t'
        PHYSICAL_HOME="$hm/bad${tab_char}home"
      elif test "$kind" = "control_byte_state"; then
        nl_char=$'\n'
        XDG_STATE_HOME="$hm/bad${nl_char}state"
      elif test "$kind" = "escape_home"; then
        PHYSICAL_HOME="/nonexistent/escaped/home"
      fi

      ! preflight_targets
    )
    actual=$?
    test "$actual" -eq 0 || { /bin/rm -rf "$t"; return 1; }
    /bin/rm -rf "$t"
  done
  return 0
}

task5_preflight_selection_filtering_case() {
  t=$(mktemp -d "$ROOT/task5-preflight-filter.XXXXXX") || return 1
  chk="$t/checkout"
  hm="$t/home"
  sb="$t/sandbox"
  mkdir -p "$chk/pkg_sel" "$chk/pkg_unsel" "$hm" "$sb"

  printf 'sel\n' > "$chk/pkg_sel/dot-selected"
  printf 'unsel\n' > "$chk/pkg_unsel/dot-unselected"

  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" init -q || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" add . || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

  mkdir -p "$t/other_dir"
  ln -s "$t/other_dir" "$hm/.unselected"

  printf 'pkg_sel\tsel\tsel\npkg_unsel\tunsel\tunsel\n' > "$sb/groups.tsv"
  printf 'pkg_sel\n' > "$sb/selected.txt"
  printf 'pkg_unsel\n' > "$sb/unselected.txt"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    CHECKOUT_DIR="$chk"
    SANDBOX="$sb"
    PHYSICAL_HOME="$hm"
    STATE_ROOT="$hm/.local/state/kaisian"

    build_package_map || exit 1
    validate_typed_tree || exit 1
    preflight_targets || exit 1
    test ! -s "$sb/conflicts.tsv" || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_preflight_state_root_validation_case() {
  t=$(mktemp -d "$ROOT/task5-preflight-state.XXXXXX") || return 1
  chk="$t/checkout/pkg"
  hm="$t/home"
  sb="$t/sandbox"
  mkdir -p "$chk" "$hm" "$sb"

  printf 'x\n' > "$chk/dot-zshrc"
  printf 'conflict\n' > "$hm/.zshrc"

  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" init -q || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" add . || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

  printf 'pkg\tpkg\tpkg\n' > "$sb/groups.tsv"
  printf 'pkg\n' > "$sb/selected.txt"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    CHECKOUT_DIR="$t/checkout"
    SANDBOX="$sb"
    PHYSICAL_HOME="$hm"

    build_package_map || exit 1
    validate_typed_tree || exit 1

    # 1. Absolute XDG_STATE_HOME succeeds and computes exact custom backup path under candidate BACKUP_ROOT
    XDG_STATE_HOME="$t/custom_state" preflight_targets || exit 1
    conflicts=$(cat "$sb/conflicts.tsv")
    case "$conflicts" in
      *"$BACKUP_ROOT/files/.zshrc"*) ;;
      *) exit 1 ;;
    esac

    # 2. Relative XDG_STATE_HOME fails
    ! XDG_STATE_HOME="relative/state" preflight_targets || exit 1

    # 3. Raw symlink ancestor in STATE_ROOT fails
    mkdir -p "$t/real_sym_ancestor"
    ln -s "$t/real_sym_ancestor" "$t/sym_ancestor_dir"
    ! XDG_STATE_HOME="$t/sym_ancestor_dir/state" preflight_targets || exit 1

    # 4. Non-directory ancestor in STATE_ROOT fails
    touch "$t/file_state"
    ! XDG_STATE_HOME="$t/file_state/sub" preflight_targets || exit 1

    # 5. Symlink in backup base tree fails
    mkdir -p "$t/sym_backup_target"
    mkdir -p "$t/state_with_sym_backup/kaisian"
    ln -s "$t/sym_backup_target" "$t/state_with_sym_backup/kaisian/backups"
    ! XDG_STATE_HOME="$t/state_with_sym_backup" preflight_targets || exit 1

    # 6. Non-directory in backup base tree fails
    mkdir -p "$t/state_with_file_backup/kaisian"
    touch "$t/state_with_file_backup/kaisian/backups"
    ! XDG_STATE_HOME="$t/state_with_file_backup" preflight_targets || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_preflight_overlap_matrix_case() {
  t=$(mktemp -d "$ROOT/task5-preflight-overlap.XXXXXX") || return 1
  chk="$t/checkout/pkg"
  hm="$t/home"
  sb_base="$t/sandboxes"
  lk_base="$t/locks"
  mkdir -p "$chk/dot-config" "$hm/.config" "$sb_base" "$lk_base"

  printf 'file\n' > "$chk/dot-config/file"
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" init -q || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" add . || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    make_valid_sb() {
      sb_dir=$1
      mkdir -p "$sb_dir"
      printf 'pkg\tpkg\tpkg\n' > "$sb_dir/groups.tsv"
      printf 'file\tpkg\tdot-config/file\t.config/file\t.config/file\n' > "$sb_dir/mapping.tsv"
      printf 'pkg\n' > "$sb_dir/selected.txt"
    }

    # 1. Target vs Sandbox (equality, ancestor, descendant)
    target_eq_sb="$hm/.config/file"
    make_valid_sb "$target_eq_sb"
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$target_eq_sb"
      LOCK_DIR="$lk_base/lock1"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1
    rm -rf "$target_eq_sb"

    sb_ancestor="$hm/.config"
    make_valid_sb "$sb_ancestor"
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$sb_ancestor"
      LOCK_DIR="$lk_base/lock2"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1
    rm -rf "$sb_ancestor"
    mkdir -p "$hm/.config"

    sb_descendant="$hm/.config/file/sub_sb"
    make_valid_sb "$sb_descendant"
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$sb_descendant"
      LOCK_DIR="$lk_base/lock3"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1
    rm -rf "$hm/.config/file"

    # 2. Checkout vs Sandbox (equality, ancestor, descendant)
    chk_sb_eq="$t/chk_sb_eq"
    mkdir -p "$chk_sb_eq/pkg/dot-config"
    printf 'file\n' > "$chk_sb_eq/pkg/dot-config/file"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk_sb_eq" init -q || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk_sb_eq" -c commit.gpgSign=false config user.email test@example.invalid || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk_sb_eq" -c commit.gpgSign=false config user.name test || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk_sb_eq" add . || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk_sb_eq" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || exit 1
    make_valid_sb "$chk_sb_eq"
    (
      CHECKOUT_DIR="$chk_sb_eq"
      SANDBOX="$chk_sb_eq"
      LOCK_DIR="$lk_base/lock4"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1

    sb_in_chk="$chk_sb_eq/sub_sb"
    make_valid_sb "$sb_in_chk"
    (
      CHECKOUT_DIR="$chk_sb_eq"
      SANDBOX="$sb_in_chk"
      LOCK_DIR="$lk_base/lock5"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1
    rm -rf "$chk_sb_eq"

    sb_parent="$t/sb_parent"
    mkdir -p "$sb_parent/checkout_sub/pkg/dot-config"
    printf 'file\n' > "$sb_parent/checkout_sub/pkg/dot-config/file"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$sb_parent/checkout_sub" init -q || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$sb_parent/checkout_sub" -c commit.gpgSign=false config user.email test@example.invalid || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$sb_parent/checkout_sub" -c commit.gpgSign=false config user.name test || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$sb_parent/checkout_sub" add . || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$sb_parent/checkout_sub" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || exit 1
    make_valid_sb "$sb_parent"
    (
      CHECKOUT_DIR="$sb_parent/checkout_sub"
      SANDBOX="$sb_parent"
      LOCK_DIR="$lk_base/lock6"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"
      ! preflight_targets
    ) || exit 1
    rm -rf "$sb_parent"
    # 3. State vs Sandbox (equality, ancestor, descendant)
    normal_sb="$sb_base/normal"
    make_valid_sb "$normal_sb"
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$normal_sb"
      STATE_ROOT="$normal_sb"
      LOCK_DIR="$lk_base/lock7"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      ! preflight_targets
    ) || exit 1

    sb_in_state="$hm/.local/state/kaisian/sub_sb"
    make_valid_sb "$sb_in_state"
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$sb_in_state"
      STATE_ROOT="$hm/.local/state/kaisian"
      LOCK_DIR="$lk_base/lock8"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      ! preflight_targets
    ) || exit 1
    rm -rf "$hm/.local/state/kaisian/sub_sb"

    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$normal_sb"
      STATE_ROOT="$normal_sb/sub_state"
      LOCK_DIR="$lk_base/lock9"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      ! preflight_targets
    ) || exit 1

    # 4. Target vs Checkout/State/Lock and Checkout vs State/Lock and State vs Lock
    (
      CHECKOUT_DIR="$t/checkout"
      SANDBOX="$normal_sb"
      LOCK_DIR="$lk_base/lock_matrix"
      mkdir -p "$LOCK_DIR"
      PHYSICAL_HOME="$hm"
      STATE_ROOT="$hm/.local/state/kaisian"

      build_package_map || exit 1
      validate_typed_tree || exit 1

      # Target overlaps
      ! ( CHECKOUT_DIR="$hm/.config/file" preflight_targets ) || exit 1
      ! ( STATE_ROOT="$hm/.config/file" preflight_targets ) || exit 1
      ! ( LOCK_DIR="$hm/.config/file" preflight_targets ) || exit 1

      ! ( CHECKOUT_DIR="$hm/.config" preflight_targets ) || exit 1
      ! ( STATE_ROOT="$hm/.config" preflight_targets ) || exit 1
      ! ( LOCK_DIR="$hm/.config" preflight_targets ) || exit 1

      ! ( CHECKOUT_DIR="$hm/.config/file/sub" preflight_targets ) || exit 1
      ! ( STATE_ROOT="$hm/.config/file/sub" preflight_targets ) || exit 1
      ! ( LOCK_DIR="$hm/.config/file/sub" preflight_targets ) || exit 1

      # Checkout vs State
      ! ( CHECKOUT_DIR="$STATE_ROOT" preflight_targets ) || exit 1
      ! ( CHECKOUT_DIR="$STATE_ROOT/sub" preflight_targets ) || exit 1
      ! ( STATE_ROOT="$CHECKOUT_DIR/sub" preflight_targets ) || exit 1

      # Checkout vs Lock
      ! ( CHECKOUT_DIR="$LOCK_DIR" preflight_targets ) || exit 1
      ! ( CHECKOUT_DIR="$LOCK_DIR/sub" preflight_targets ) || exit 1
      ! ( LOCK_DIR="$CHECKOUT_DIR/sub" preflight_targets ) || exit 1

      # State vs Lock
      ! ( STATE_ROOT="$LOCK_DIR" preflight_targets ) || exit 1
      ! ( STATE_ROOT="$LOCK_DIR/sub" preflight_targets ) || exit 1
      ! ( LOCK_DIR="$STATE_ROOT/sub" preflight_targets ) || exit 1

      # Root '/' ancestor overlap
      ! ( CHECKOUT_DIR="/" preflight_targets ) || exit 1
      ! ( STATE_ROOT="/" preflight_targets ) || exit 1

      # Sibling directories pass
      preflight_targets || exit 1
    ) || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_preflight_cross_device_case() {
  t=$(mktemp -d "$ROOT/task5-preflight-xdev.XXXXXX") || return 1
  chk="$t/checkout/pkg"
  hm="$t/home"
  sb="$t/sandbox"
  mkdir -p "$chk/dot-config/app" "$hm/.config/app" "$hm/.local/state" "$sb"

  printf 'x1\n' > "$chk/dot-zshrc"
  printf 'x2\n' > "$chk/dot-gitconfig"
  printf 'x3\n' > "$chk/dot-config/app/config"
  printf 'x4\n' > "$chk/dot-broken"

  printf 'conflict_1\n' > "$hm/.zshrc"
  printf 'conflict_2\n' > "$hm/.gitconfig"
  printf 'conflict_3\n' > "$hm/.config/app/config"
  ln -s "$t/nonexistent_dest" "$hm/.broken"

  zshrc_ino=$(/usr/bin/stat -f '%i' "$hm/.zshrc")
  gitconfig_ino=$(/usr/bin/stat -f '%i' "$hm/.gitconfig")
  app_ino=$(/usr/bin/stat -f '%i' "$hm/.config/app/config")
  broken_target=$(/usr/bin/readlink "$hm/.broken")

  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" init -q || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.email test@example.invalid || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false config user.name test || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" add . || { /bin/rm -rf "$t"; return 1; }
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$t/checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || { /bin/rm -rf "$t"; return 1; }

  printf 'pkg\tpkg\tpkg\n' > "$sb/groups.tsv"
  printf 'pkg\n' > "$sb/selected.txt"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    CHECKOUT_DIR="$t/checkout"
    SANDBOX="$sb"
    PHYSICAL_HOME="$hm"
    STATE_ROOT="$hm/.local/state/kaisian"

    build_package_map || exit 1
    validate_typed_tree || exit 1

    # 1. Normal run on same filesystem succeeds with 4 conflicts
    preflight_targets || exit 1
    test -s "$sb/conflicts.tsv" || exit 1
    test "$(wc -l < "$sb/conflicts.tsv" | tr -d ' ')" = 4 || exit 1

    # 2. Mock stat: mismatch specifically on the last (.zshrc) backup ancestor after .broken, .config/app/config, .gitconfig pass
    mock_bin="$t/mock_bin"
    mkdir -p "$mock_bin"
    stat_log="$t/stat_trace.log"
    : > "$stat_log"
    nearest_backup_ancestor="$hm/.local/state"

    cat << MOCK > "$mock_bin/stat"
#!/bin/bash
target_path="\${3:-}"
printf '%s\n' "\$target_path" >> "$stat_log"

if test "\$target_path" = "$nearest_backup_ancestor" && grep -Fxq "$hm/.zshrc" "$stat_log"; then
  printf '99999\n'
else
  /usr/bin/stat "\$@"
fi
MOCK
    chmod +x "$mock_bin/stat"

    (
      KAISIAN_STAT_EXEC="$mock_bin/stat"
      ! preflight_targets
    ) || exit 1

    # Assert exact 8 source/nearest-ancestor trace lines in Git conflict order:
    expected_trace=$(printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
      "$hm/.broken" \
      "$nearest_backup_ancestor" \
      "$hm/.config/app/config" \
      "$nearest_backup_ancestor" \
      "$hm/.gitconfig" \
      "$nearest_backup_ancestor" \
      "$hm/.zshrc" \
      "$nearest_backup_ancestor")
    test "$(cat "$stat_log")" = "$expected_trace" || exit 1

    # Assert non-mutation on all 4 target files
    test -f "$hm/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.zshrc")" = "$zshrc_ino" || exit 1
    test "$(cat "$hm/.zshrc")" = "conflict_1" || exit 1

    test -f "$hm/.gitconfig" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.gitconfig")" = "$gitconfig_ino" || exit 1
    test "$(cat "$hm/.gitconfig")" = "conflict_2" || exit 1

    test -f "$hm/.config/app/config" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/app/config")" = "$app_ino" || exit 1
    test "$(cat "$hm/.config/app/config")" = "conflict_3" || exit 1

    test -L "$hm/.broken" || exit 1
    test "$(/usr/bin/readlink "$hm/.broken")" = "$broken_target" || exit 1

    # No backup directory created
    test ! -d "$STATE_ROOT/backups" || test -z "$(find "$STATE_ROOT/backups" -mindepth 1 2>/dev/null)" || exit 1

    # 3. Stat failure (exit 1)
    cat << 'MOCK_FAIL' > "$mock_bin/stat_fail"
#!/bin/bash
exit 1
MOCK_FAIL
    chmod +x "$mock_bin/stat_fail"

    (
      KAISIAN_STAT_EXEC="$mock_bin/stat_fail"
      ! preflight_targets
    ) || exit 1

    # Invariants on all 4 target files and no state/BACKUP_ROOT creation
    test -f "$hm/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.zshrc")" = "$zshrc_ino" || exit 1
    test "$(cat "$hm/.zshrc")" = "conflict_1" || exit 1
    test -f "$hm/.gitconfig" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.gitconfig")" = "$gitconfig_ino" || exit 1
    test "$(cat "$hm/.gitconfig")" = "conflict_2" || exit 1
    test -f "$hm/.config/app/config" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/app/config")" = "$app_ino" || exit 1
    test "$(cat "$hm/.config/app/config")" = "conflict_3" || exit 1
    test -L "$hm/.broken" || exit 1
    test "$(/usr/bin/readlink "$hm/.broken")" = "$broken_target" || exit 1
    test ! -d "$STATE_ROOT/backups" || test -z "$(find "$STATE_ROOT/backups" -mindepth 1 2>/dev/null)" || exit 1

    # 4. Stat empty output
    cat << 'MOCK_EMPTY' > "$mock_bin/stat_empty"
#!/bin/bash
exit 0
MOCK_EMPTY
    chmod +x "$mock_bin/stat_empty"

    (
      KAISIAN_STAT_EXEC="$mock_bin/stat_empty"
      ! preflight_targets
    ) || exit 1

    # Invariants on all 4 target files and no state/BACKUP_ROOT creation
    test -f "$hm/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.zshrc")" = "$zshrc_ino" || exit 1
    test "$(cat "$hm/.zshrc")" = "conflict_1" || exit 1
    test -f "$hm/.gitconfig" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.gitconfig")" = "$gitconfig_ino" || exit 1
    test "$(cat "$hm/.gitconfig")" = "conflict_2" || exit 1
    test -f "$hm/.config/app/config" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/app/config")" = "$app_ino" || exit 1
    test "$(cat "$hm/.config/app/config")" = "conflict_3" || exit 1
    test -L "$hm/.broken" || exit 1
    test "$(/usr/bin/readlink "$hm/.broken")" = "$broken_target" || exit 1
    test ! -d "$STATE_ROOT/backups" || test -z "$(find "$STATE_ROOT/backups" -mindepth 1 2>/dev/null)" || exit 1
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}
task5_confirm_conflicts_matrix_case() {
  local t
  t=$(mktemp -d "$ROOT/task5-confirm-mat.XXXXXX") || return 1
  t=$(cd -P "$t" && pwd -P)
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    unset KAISIAN_TESTING_TTY KAISIAN_TESTING_PROMPT_FAIL KAISIAN_TESTING_READ_FAIL KAISIAN_TESTING_ANSWER KAISIAN_TESTING_PROMPT_TRACE_LOG KAISIAN_TESTING_PRE_MV_HOOK KAISIAN_TESTING_FILES_FAIL KAISIAN_TESTING_APPEND_FAIL KAISIAN_TESTING_TRACKING_CREATE_FAIL KAISIAN_MV_EXEC

    SANDBOX="$t/sandbox"
    /bin/mkdir -p "$SANDBOX" || exit 1
    CONFLICTS_FILE="$SANDBOX/conflicts.tsv"
    BACKUP_ROOT="$t/state/backups/20260819T000000Z-100"

    # 1. Empty / no conflicts: continues without TTY or root, returns 0, CONFIRMED=1 in same shell
    : > "$CONFLICTS_FILE"
    CONFIRMED=0
    KAISIAN_TESTING_TTY=0 confirm_conflicts || exit 1
    test "$CONFIRMED" -eq 1 || exit 1
    test ! -d "$t/state/backups" || exit 1

    # 2. Populated conflicts file with DRY_RUN=1: prints planned moves, skips prompt, returns 0, no backup root
    printf '%s\t%s\n' "$t/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" > "$CONFLICTS_FILE"
    printf '%s\t%s\n' "$t/home/.config/app/config" "$BACKUP_ROOT/files/.config/app/config" >> "$CONFLICTS_FILE"

    CONFIRMED=0
    DRY_RUN=1
    ASSUME_YES=0
    out_dry=$(KAISIAN_TESTING_TTY=0 confirm_conflicts) || exit 1
    expected_moves=$(printf 'Move %s to %s\nMove %s to %s\n' \
      "$t/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" \
      "$t/home/.config/app/config" "$BACKUP_ROOT/files/.config/app/config")
    test "$out_dry" = "$expected_moves" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 3. Populated conflicts file with ASSUME_YES=1: prints planned moves, skips prompt, returns 0, CONFIRMED=1
    DRY_RUN=0
    ASSUME_YES=1
    CONFIRMED=0
    out_yes=$(KAISIAN_TESTING_TTY=0 confirm_conflicts) || exit 1
    test "$out_yes" = "$expected_moves" || exit 1
    res_yes=$(
      CONFIRMED=0
      confirm_conflicts >/dev/null || exit 1
      test "$CONFIRMED" -eq 1 || exit 1
      printf 'ok'
    )
    test "$res_yes" = 'ok' || exit 1

    # 4a. Missing/unusable TTY: returns 1 before backup creation/move, emits localized error to stderr, CONFIRMED=0
    DRY_RUN=0
    ASSUME_YES=0
    err_notty=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=0 confirm_conflicts 2>&1 >/dev/null
      st=$?
      test "$st" -eq 1 || exit 1
      test "$CONFIRMED" -eq 0 || exit 1
    )
    test $? -eq 0 || exit 1
    err_notty_msg=$(LANGUAGE=en message no_tty)
    err_pfx=$(LANGUAGE=en message error_prefix)
    assert_contains "$err_notty" "$err_pfx" || exit 1
    assert_contains "$err_notty" "$err_notty_msg" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 4b. Prompt write failure: returns 1 before backup creation/move, emits localized error, CONFIRMED=0
    err_prompt_fail=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_PROMPT_FAIL=1 confirm_conflicts 2>&1 >/dev/null
      st=$?
      test "$st" -eq 1 || exit 1
      test "$CONFIRMED" -eq 0 || exit 1
    )
    test $? -eq 0 || exit 1
    assert_contains "$err_prompt_fail" "$err_pfx" || exit 1
    assert_contains "$err_prompt_fail" "$err_notty_msg" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 4c. TTY read failure / EOF / nonzero: returns 1 before backup creation/move, emits localized error, CONFIRMED=0
    prompt_trace="$t/prompt_trace.log"
    : > "$prompt_trace"
    err_read_fail=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_READ_FAIL=1 KAISIAN_TESTING_PROMPT_TRACE_LOG="$prompt_trace" confirm_conflicts 2>&1 >/dev/null
      st=$?
      test "$st" -eq 1 || exit 1
      test "$CONFIRMED" -eq 0 || exit 1
    )
    test $? -eq 0 || exit 1
    assert_contains "$err_read_fail" "$err_pfx" || exit 1
    assert_contains "$err_read_fail" "$err_notty_msg" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1
    assert_contains "$(cat "$prompt_trace")" "PROMPT_REACHED" || exit 1
    # 5. Interactive prompt with 'y' / 'yes': returns 0, CONFIRMED=1
    res_y=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_ANSWER='y' confirm_conflicts >/dev/null || exit 1
      test "$CONFIRMED" -eq 1 || exit 1
      printf 'ok'
    )
    test "$res_y" = 'ok' || exit 1

    res_yes_ans=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_ANSWER='yes' confirm_conflicts >/dev/null || exit 1
      test "$CONFIRMED" -eq 1 || exit 1
      printf 'ok'
    )
    test "$res_yes_ans" = 'ok' || exit 1

    # 6. Interactive prompt with 'n' / empty: returns 0 without target/state changes, CONFIRMED=0
    res_n=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_ANSWER='n' confirm_conflicts >/dev/null || exit 1
      test "$CONFIRMED" -eq 0 || exit 1
      printf 'ok'
    )
    test "$res_n" = 'ok' || exit 1

    res_empty=$(
      CONFIRMED=0
      KAISIAN_TESTING_TTY=1 KAISIAN_TESTING_ANSWER='' confirm_conflicts >/dev/null || exit 1
      test "$CONFIRMED" -eq 0 || exit 1
      printf 'ok'
    )
    test "$res_empty" = 'ok' || exit 1

    # 7. Bilingual TTY error check for zh-TW
    err_zhtw=$(
      LANGUAGE=zh-TW KAISIAN_TESTING_TTY=0 confirm_conflicts 2>&1 >/dev/null
    )
    err_zhtw_msg=$(LANGUAGE=zh-TW message no_tty)
    err_zhtw_pfx=$(LANGUAGE=zh-TW message error_prefix)
    assert_contains "$err_zhtw" "$err_zhtw_pfx" || exit 1
    assert_contains "$err_zhtw" "$err_zhtw_msg" || exit 1

    exit 0
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_move_conflicts_execution_case() {
  local t
  t=$(mktemp -d "$ROOT/task5-move-exec.XXXXXX") || return 1
  t=$(cd -P "$t" && pwd -P)
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    unset KAISIAN_TESTING_TTY KAISIAN_TESTING_PROMPT_FAIL KAISIAN_TESTING_READ_FAIL KAISIAN_TESTING_ANSWER KAISIAN_TESTING_PROMPT_TRACE_LOG KAISIAN_TESTING_PRE_MV_HOOK KAISIAN_TESTING_FILES_FAIL KAISIAN_TESTING_APPEND_FAIL KAISIAN_TESTING_TRACKING_CREATE_FAIL KAISIAN_MV_EXEC

    hm="$t/home"
    chk="$t/checkout"
    st="$t/state"
    sb="$t/sandbox"
    lk="$t/lock"
    /bin/mkdir -p "$hm" "$chk" "$st" "$sb" "$lk" || exit 1

    HOME="$hm"
    PHYSICAL_HOME="$hm"
    CHECKOUT_DIR="$chk"
    STATE_ROOT="$st"
    SANDBOX="$sb"
    LOCK_DIR="$lk"

    # Setup manifest packages: shell, git, mise, macos
    /bin/mkdir -p "$chk/shell" "$chk/git" "$chk/mise" "$chk/macos/dot-config/app" "$chk/macos/dot-config" || exit 1
    printf 'new_zshrc_payload\n' > "$chk/shell/dot-zshrc"
    printf 'new_gitconfig_payload\n' > "$chk/git/dot-gitconfig"
    /bin/mkdir -p "$chk/mise/dot-config/mise" || exit 1
    printf 'new_mise_toml\n' > "$chk/mise/dot-config/mise/config.toml"
    printf 'new_app_config\n' > "$chk/macos/dot-config/app/config"
    printf 'new_dir_conflict_payload\n' > "$chk/macos/dot-config/dir_conflict"
    printf 'new_broken_payload\n' > "$chk/macos/dot-broken_link"
    printf 'new_wrong_payload\n' > "$chk/macos/dot-wrong_link"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" init -q || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.email test@example.invalid || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.name test || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" add . || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || exit 1

    printf 'shell\tshell\tshell\ngit\tgit\tgit\nmise\tmise\tmise\nmacos\tmacos\tmacos\n' > "$sb/groups.tsv"
    printf 'shell\ngit\nmise\nmacos\n' > "$sb/selected.txt"
    : > "$sb/unselected.txt"

    # Setup conflicting targets in HOME:
    # 1. Regular file: .zshrc
    printf 'old_zshrc_data_12345\n' > "$hm/.zshrc"
    zshrc_ino=$(/usr/bin/stat -f '%i' "$hm/.zshrc")

    # 2. Nested directory & file: .config/app/config
    /bin/mkdir -p "$hm/.config/app" || exit 1
    printf 'old_app_data_98765\n' > "$hm/.config/app/config"
    app_ino=$(/usr/bin/stat -f '%i' "$hm/.config/app/config")

    # 3. Symlink conflict: .gitconfig pointing to external file
    ext_target="$t/external_gitconfig"
    printf 'ext_gitconfig_data\n' > "$ext_target"
    ln -s "$ext_target" "$hm/.gitconfig" || exit 1

    # 4. Conflicting directory in HOME: .config/dir_conflict (directory with file inside, package has file)
    /bin/mkdir -p "$hm/.config/dir_conflict" || exit 1
    printf 'dir_conflict_child_data\n' > "$hm/.config/dir_conflict/child.txt"
    dir_conflict_child_ino=$(/usr/bin/stat -f '%i' "$hm/.config/dir_conflict/child.txt")

    # 5. Conflicting broken symlink: .broken_link with tabs and newlines in target
    broken_dest=$(printf 'broken\ttarget\nwith\tcontrol\n')
    ln -s "$broken_dest" "$hm/.broken_link" || exit 1

    # 6. Conflicting wrong symlink: .wrong_link with tabs and newlines in target
    wrong_dest=$(printf 'wrong\ttarget\twith\nnewlines\t')
    ln -s "$wrong_dest" "$hm/.wrong_link" || exit 1
    printf 'unrelated_data_555\n' > "$hm/.unrelated"
    unrel_ino=$(/usr/bin/stat -f '%i' "$hm/.unrelated")

    # 7. Non-conflicting directory in HOME: .config/other/data
    /bin/mkdir -p "$hm/.config/other" || exit 1
    printf 'other_data_777\n' > "$hm/.config/other/data"
    other_ino=$(/usr/bin/stat -f '%i' "$hm/.config/other/data")

    # 8. Canonical symlink already pointing to exact package source (no conflict): .config/mise/config.toml
    /bin/mkdir -p "$hm/.config/mise" || exit 1
    ln -s "$chk/mise/dot-config/mise/config.toml" "$hm/.config/mise/config.toml" || exit 1

    # Run mapping and preflight
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T080000Z" preflight_targets || exit 1

    # Verify conflicts table has exactly 6 entries
    test -f "$CONFLICTS_FILE" || exit 1
    test "$(wc -l < "$CONFLICTS_FILE" | tr -d ' ')" = "6" || exit 1

    # Run confirmation (--yes)
    ASSUME_YES=1
    DRY_RUN=0
    confirm_conflicts >/dev/null || exit 1
    test "$CONFIRMED" -eq 1 || exit 1

    # Run move_conflicts
    move_conflicts || exit 1

    # Assertions on BACKUP_ROOT
    test -d "$BACKUP_ROOT" || exit 1
    test "$(/usr/bin/stat -f '%Lp' "$BACKUP_ROOT")" = "700" || exit 1
    test -d "$BACKUP_ROOT/files" || exit 1

    # 1. .zshrc moved
    test ! -e "$hm/.zshrc" && test ! -L "$hm/.zshrc" || exit 1
    test -f "$BACKUP_ROOT/files/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/.zshrc")" = "$zshrc_ino" || exit 1
    test "$(cat "$BACKUP_ROOT/files/.zshrc")" = "old_zshrc_data_12345" || exit 1

    # 2. .config/app/config moved
    test ! -e "$hm/.config/app/config" && test ! -L "$hm/.config/app/config" || exit 1
    test -f "$BACKUP_ROOT/files/.config/app/config" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/.config/app/config")" = "$app_ino" || exit 1
    test "$(cat "$BACKUP_ROOT/files/.config/app/config")" = "old_app_data_98765" || exit 1

    # 3. .gitconfig symlink moved
    test ! -e "$hm/.gitconfig" && test ! -L "$hm/.gitconfig" || exit 1
    test -L "$BACKUP_ROOT/files/.gitconfig" || exit 1
    test "$(/usr/bin/readlink "$BACKUP_ROOT/files/.gitconfig")" = "$ext_target" || exit 1

    # 4. .config/dir_conflict directory moved
    test ! -e "$hm/.config/dir_conflict" && test ! -L "$hm/.config/dir_conflict" || exit 1
    test -d "$BACKUP_ROOT/files/.config/dir_conflict" || exit 1
    test -f "$BACKUP_ROOT/files/.config/dir_conflict/child.txt" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/.config/dir_conflict/child.txt")" = "$dir_conflict_child_ino" || exit 1
    test "$(cat "$BACKUP_ROOT/files/.config/dir_conflict/child.txt")" = "dir_conflict_child_data" || exit 1

    # 5. .broken_link broken symlink moved
    test ! -e "$hm/.broken_link" && test ! -L "$hm/.broken_link" || exit 1
    test -L "$BACKUP_ROOT/files/.broken_link" || exit 1
    test "$(/usr/bin/readlink "$BACKUP_ROOT/files/.broken_link")" = "$broken_dest" || exit 1

    # 6. .wrong_link wrong symlink moved
    test ! -e "$hm/.wrong_link" && test ! -L "$hm/.wrong_link" || exit 1
    test -L "$BACKUP_ROOT/files/.wrong_link" || exit 1
    test "$(/usr/bin/readlink "$BACKUP_ROOT/files/.wrong_link")" = "$wrong_dest" || exit 1

    # 7. Non-conflicting files untouched
    test -f "$hm/.unrelated" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.unrelated")" = "$unrel_ino" || exit 1
    test "$(cat "$hm/.unrelated")" = "unrelated_data_555" || exit 1

    test -f "$hm/.config/other/data" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.config/other/data")" = "$other_ino" || exit 1
    test "$(cat "$hm/.config/other/data")" = "other_data_777" || exit 1

    # 8. Canonical symlink untouched
    test -L "$hm/.config/mise/config.toml" || exit 1
    test "$(/usr/bin/readlink "$hm/.config/mise/config.toml")" = "$chk/mise/dot-config/mise/config.toml" || exit 1
    # 8. Idempotent re-run: 0 conflicts, no new backup directory
    preflight_targets || exit 1
    test ! -s "$CONFLICTS_FILE" || exit 1
    confirm_conflicts >/dev/null || exit 1
    move_conflicts || exit 1
    backup_count=$(/bin/ls -1 "$st/backups" | wc -l | tr -d ' ')
    test "$backup_count" = "1" || exit 1

    exit 0
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_backup_prefix_validation_case() {
  local t
  t=$(mktemp -d "$ROOT/task5-bk-prefix.XXXXXX") || return 1
  t=$(cd -P "$t" && pwd -P)
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    unset KAISIAN_TESTING_TTY KAISIAN_TESTING_PROMPT_FAIL KAISIAN_TESTING_READ_FAIL KAISIAN_TESTING_ANSWER KAISIAN_TESTING_PROMPT_TRACE_LOG KAISIAN_TESTING_PRE_MV_HOOK KAISIAN_TESTING_FILES_FAIL KAISIAN_TESTING_APPEND_FAIL KAISIAN_TESTING_TRACKING_CREATE_FAIL KAISIAN_MV_EXEC

    # 1. Non-matching backup prefix: $BACKUP_ROOT/other/.zshrc with isolated roots
    t1="$t/case1"
    /bin/mkdir -p "$t1/home" "$t1/state" "$t1/sandbox" || exit 1
    HOME="$t1/home" PHYSICAL_HOME="$t1/home" STATE_ROOT="$t1/state" SANDBOX="$t1/sandbox"
    CONFLICTS_FILE="$t1/sandbox/conflicts.tsv" BACKUP_ROOT="$t1/state/backups/20260819T090001Z-1"
    printf 'test_zshrc_1\n' > "$t1/home/.zshrc"
    zshrc_ino_1=$(/usr/bin/stat -f '%i' "$t1/home/.zshrc")
    printf '%s\t%s\n' "$t1/home/.zshrc" "$BACKUP_ROOT/other/.zshrc" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t1/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1
    test -f "$t1/home/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$t1/home/.zshrc")" = "$zshrc_ino_1" || exit 1

    # 2. Traversal in backup path: $BACKUP_ROOT/files/../../outside
    t2="$t/case2"
    /bin/mkdir -p "$t2/home" "$t2/state" "$t2/sandbox" || exit 1
    HOME="$t2/home" PHYSICAL_HOME="$t2/home" STATE_ROOT="$t2/state" SANDBOX="$t2/sandbox"
    CONFLICTS_FILE="$t2/sandbox/conflicts.tsv" BACKUP_ROOT="$t2/state/backups/20260819T090002Z-2"
    printf 'test_zshrc_2\n' > "$t2/home/.zshrc"
    zshrc_ino_2=$(/usr/bin/stat -f '%i' "$t2/home/.zshrc")
    printf '%s\t%s\n' "$t2/home/.zshrc" "$BACKUP_ROOT/files/../../outside" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t2/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1
    test -f "$t2/home/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$t2/home/.zshrc")" = "$zshrc_ino_2" || exit 1

    # 3. Generic /files/ prefix without $BACKUP_ROOT
    t3="$t/case3"
    /bin/mkdir -p "$t3/home" "$t3/state" "$t3/sandbox" || exit 1
    HOME="$t3/home" PHYSICAL_HOME="$t3/home" STATE_ROOT="$t3/state" SANDBOX="$t3/sandbox"
    CONFLICTS_FILE="$t3/sandbox/conflicts.tsv" BACKUP_ROOT="$t3/state/backups/20260819T090003Z-3"
    printf 'test_zshrc_3\n' > "$t3/home/.zshrc"
    zshrc_ino_3=$(/usr/bin/stat -f '%i' "$t3/home/.zshrc")
    printf '%s\t%s\n' "$t3/home/.zshrc" "/files/.zshrc" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t3/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1
    test -f "$t3/home/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$t3/home/.zshrc")" = "$zshrc_ino_3" || exit 1

    # 4. Source outside PHYSICAL_HOME
    t4="$t/case4"
    /bin/mkdir -p "$t4/home" "$t4/state" "$t4/sandbox" "$t4/outside" || exit 1
    HOME="$t4/home" PHYSICAL_HOME="$t4/home" STATE_ROOT="$t4/state" SANDBOX="$t4/sandbox"
    CONFLICTS_FILE="$t4/sandbox/conflicts.tsv" BACKUP_ROOT="$t4/state/backups/20260819T090004Z-4"
    printf 'outside\n' > "$t4/outside/file"
    printf '%s\t%s\n' "$t4/outside/file" "$BACKUP_ROOT/files/file" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t4/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 5. Source does not exist
    t5="$t/case5"
    /bin/mkdir -p "$t5/home" "$t5/state" "$t5/sandbox" || exit 1
    HOME="$t5/home" PHYSICAL_HOME="$t5/home" STATE_ROOT="$t5/state" SANDBOX="$t5/sandbox"
    CONFLICTS_FILE="$t5/sandbox/conflicts.tsv" BACKUP_ROOT="$t5/state/backups/20260819T090005Z-5"
    printf '%s\t%s\n' "$t5/home/.nonexistent" "$BACKUP_ROOT/files/.nonexistent" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t5/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 6. Pre-existing BACKUP_ROOT reservation collision
    t6="$t/case6"
    /bin/mkdir -p "$t6/home" "$t6/state" "$t6/sandbox" || exit 1
    HOME="$t6/home" PHYSICAL_HOME="$t6/home" STATE_ROOT="$t6/state" SANDBOX="$t6/sandbox"
    CONFLICTS_FILE="$t6/sandbox/conflicts.tsv" BACKUP_ROOT="$t6/state/backups/20260819T090006Z-6"
    /bin/mkdir -p "$BACKUP_ROOT" || exit 1
    printf 'test_zshrc_6\n' > "$t6/home/.zshrc"
    zshrc_ino_6=$(/usr/bin/stat -f '%i' "$t6/home/.zshrc")
    printf '%s\t%s\n' "$t6/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" > "$CONFLICTS_FILE"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test -f "$t6/home/.zshrc" || exit 1

    # 7. Missing sidecar file aborts before root/move
    t7="$t/case7"
    /bin/mkdir -p "$t7/home" "$t7/state" "$t7/sandbox" || exit 1
    HOME="$t7/home" PHYSICAL_HOME="$t7/home" STATE_ROOT="$t7/state" SANDBOX="$t7/sandbox"
    CONFLICTS_FILE="$t7/sandbox/conflicts.tsv" BACKUP_ROOT="$t7/state/backups/20260819T090007Z-7"
    printf 'test_zshrc_7\n' > "$t7/home/.zshrc"
    printf '%s\t%s\n' "$t7/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" > "$CONFLICTS_FILE"
    # No sidecar file
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t7/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 8. Truncated sidecar file (cardinality mismatch) aborts before root/move
    t8="$t/case8"
    /bin/mkdir -p "$t8/home" "$t8/state" "$t8/sandbox" || exit 1

    # 10. Literal regex/metacharacter source paths with brackets and asterisks match sidecar literally
    t10="$t/case10"
    /bin/mkdir -p "$t10/home/app[1]" "$t10/state" "$t10/sandbox" || exit 1
    HOME="$t10/home" PHYSICAL_HOME="$t10/home" STATE_ROOT="$t10/state" SANDBOX="$t10/sandbox"
    CONFLICTS_FILE="$t10/sandbox/conflicts.tsv" BACKUP_ROOT="$t10/state/backups/20260819T090010Z-10"
    printf 'bracket_data\n' > "$t10/home/app[1]/conf*ig.txt"
    dev10=$(stat_dev "$t10/home/app[1]/conf*ig.txt")
    ino10=$(/usr/bin/stat -f '%i' "$t10/home/app[1]/conf*ig.txt")
    mode10=$(/usr/bin/stat -f '%p' "$t10/home/app[1]/conf*ig.txt")
    printf '%s\t%s\n' "$t10/home/app[1]/conf*ig.txt" "$BACKUP_ROOT/files/app[1]/conf*ig.txt" > "$CONFLICTS_FILE"
    printf '%s\t%s\t%s\t%s\t%s\n' "$t10/home/app[1]/conf*ig.txt" "$dev10" "$ino10" "Regular File" "$mode10" > "$t10/sandbox/conflicts_identities.tsv"
    ( move_conflicts ) || exit 1
    test ! -e "$t10/home/app[1]/conf*ig.txt" || exit 1
    test -f "$BACKUP_ROOT/files/app[1]/conf*ig.txt" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/app[1]/conf*ig.txt")" = "$ino10" || exit 1
    test "$(cat "$BACKUP_ROOT/files/app[1]/conf*ig.txt")" = "bracket_data" || exit 1
    HOME="$t8/home" PHYSICAL_HOME="$t8/home" STATE_ROOT="$t8/state" SANDBOX="$t8/sandbox"
    CONFLICTS_FILE="$t8/sandbox/conflicts.tsv" BACKUP_ROOT="$t8/state/backups/20260819T090008Z-8"
    printf 'test_zshrc_8a\n' > "$t8/home/.zshrc"
    printf 'test_zshrc_8b\n' > "$t8/home/.other"
    printf '%s\t%s\n' "$t8/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" > "$CONFLICTS_FILE"
    printf '%s\t%s\n' "$t8/home/.other" "$BACKUP_ROOT/files/.other" >> "$CONFLICTS_FILE"
    # Sidecar only has 1 row for 2 conflicts
    dev8=$(stat_dev "$t8/home/.zshrc")
    ino8=$(/usr/bin/stat -f '%i' "$t8/home/.zshrc")
    printf '%s\t%s\t%s\t%s\t%s\n' "$t8/home/.zshrc" "$dev8" "$ino8" "Regular File" "100644" > "$t8/sandbox/conflicts_identities.tsv"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t8/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 9. Duplicate sidecar rows abort before root/move
    t9="$t/case9"
    /bin/mkdir -p "$t9/home" "$t9/state" "$t9/sandbox" || exit 1
    HOME="$t9/home" PHYSICAL_HOME="$t9/home" STATE_ROOT="$t9/state" SANDBOX="$t9/sandbox"
    CONFLICTS_FILE="$t9/sandbox/conflicts.tsv" BACKUP_ROOT="$t9/state/backups/20260819T090009Z-9"
    printf 'test_zshrc_9\n' > "$t9/home/.zshrc"
    printf '%s\t%s\n' "$t9/home/.zshrc" "$BACKUP_ROOT/files/.zshrc" > "$CONFLICTS_FILE"
    dev9=$(stat_dev "$t9/home/.zshrc")
    ino9=$(/usr/bin/stat -f '%i' "$t9/home/.zshrc")
    printf '%s\t%s\t%s\t%s\t%s\n' "$t9/home/.zshrc" "$dev9" "$ino9" "Regular File" "100644" > "$t9/sandbox/conflicts_identities.tsv"
    printf '%s\t%s\t%s\t%s\t%s\n' "$t9/home/.zshrc" "$dev9" "$ino9" "Regular File" "100644" >> "$t9/sandbox/conflicts_identities.tsv"
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t9/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1
    test "$(/usr/bin/stat -f '%i' "$t6/home/.zshrc")" = "$zshrc_ino_6" || exit 1
    exit 0
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}
task5_toctou_premutation_rejection_case() {
  local t
  t=$(mktemp -d "$ROOT/task5-toctou.XXXXXX") || return 1
  t=$(cd -P "$t" && pwd -P)
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    unset KAISIAN_TESTING_TTY KAISIAN_TESTING_PROMPT_FAIL KAISIAN_TESTING_READ_FAIL KAISIAN_TESTING_ANSWER KAISIAN_TESTING_PROMPT_TRACE_LOG KAISIAN_TESTING_PRE_MV_HOOK KAISIAN_TESTING_FILES_FAIL KAISIAN_TESTING_APPEND_FAIL KAISIAN_TESTING_TRACKING_CREATE_FAIL KAISIAN_MV_EXEC

    chk="$t/checkout"
    /bin/mkdir -p "$chk/pkg1" "$chk/pkg2/dot-config/app" || exit 1
    printf 'pkg1_payload\n' > "$chk/pkg1/dot-zshrc"
    printf 'pkg2_payload\n' > "$chk/pkg2/dot-config/app/config"
    printf 'gitconfig_payload\n' > "$chk/pkg1/dot-gitconfig"

    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" init -q || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.email test@example.invalid || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false config user.name test || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" add . || exit 1
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$chk" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture || exit 1

    prepare_backup_identity_case() {
      case_root=$1
      case_time=$2
      /bin/mkdir -p "$case_root/home/.config/app" "$case_root/state" "$case_root/sandbox" "$case_root/outside" "$case_root/lock" || return 1
      printf 'old_zshrc\n' > "$case_root/home/.zshrc"
      printf 'old_app\n' > "$case_root/home/.config/app/config"
      printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$case_root/sandbox/groups.tsv"
      printf 'pkg1\npkg2\n' > "$case_root/sandbox/selected.txt"
      : > "$case_root/sandbox/unselected.txt"
      HOME="$case_root/home"
      PHYSICAL_HOME="$case_root/home"
      CHECKOUT_DIR="$chk"
      STATE_ROOT="$case_root/state"
      SANDBOX="$case_root/sandbox"
      LOCK_DIR="$case_root/lock"
      build_package_map || return 1
      validate_typed_tree || return 1
      KAISIAN_TEST_TIME="$case_time" preflight_targets || return 1
    }

    # 1. TOCTOU Swap: Source parent swapped to symlink after confirmation
    t1="$t/toctou_parent"
    /bin/mkdir -p "$t1/home/.config/app" "$t1/state" "$t1/sandbox" "$t1/real_app" "$t1/lock" || exit 1
    printf 'old_app\n' > "$t1/home/.config/app/config"
    printf 'old_zshrc\n' > "$t1/home/.zshrc"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t1/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t1/sandbox/selected.txt"
    : > "$t1/sandbox/unselected.txt"
    HOME="$t1/home" PHYSICAL_HOME="$t1/home" CHECKOUT_DIR="$chk" STATE_ROOT="$t1/state" SANDBOX="$t1/sandbox" LOCK_DIR="$t1/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120000Z" preflight_targets || exit 1
    mv "$t1/home/.config/app" "$t1/real_app/app" || exit 1
    ln -s "$t1/real_app/app" "$t1/home/.config/app" || exit 1
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t1/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 2. TOCTOU Swap: Source regular file replaced with FIFO / special node
    t2="$t/toctou_fifo"
    /bin/mkdir -p "$t2/home/.config/app" "$t2/state" "$t2/sandbox" "$t2/lock" || exit 1
    printf 'old_app\n' > "$t2/home/.config/app/config"
    printf 'old_zshrc\n' > "$t2/home/.zshrc"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t2/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t2/sandbox/selected.txt"
    : > "$t2/sandbox/unselected.txt"
    HOME="$t2/home" PHYSICAL_HOME="$t2/home" CHECKOUT_DIR="$chk" STATE_ROOT="$t2/state" SANDBOX="$t2/sandbox" LOCK_DIR="$t2/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120001Z" preflight_targets || exit 1
    rm -f "$t2/home/.zshrc" || exit 1
    mkfifo "$t2/home/.zshrc" || exit 1
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t2/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 3. TOCTOU Swap: Source symlink target swapped after confirmation
    t3="$t/toctou_symlink"
    /bin/mkdir -p "$t3/home" "$t3/state" "$t3/sandbox" "$t3/lock" || exit 1
    ext1="$t3/ext1"
    ext2="$t3/ext2"
    printf 'ext1\n' > "$ext1"
    printf 'ext2\n' > "$ext2"
    ln -s "$ext1" "$t3/home/.gitconfig" || exit 1
    printf 'old_zshrc\n' > "$t3/home/.zshrc"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t3/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t3/sandbox/selected.txt"
    : > "$t3/sandbox/unselected.txt"
    HOME="$t3/home" PHYSICAL_HOME="$t3/home" CHECKOUT_DIR="$chk" STATE_ROOT="$t3/state" SANDBOX="$t3/sandbox" LOCK_DIR="$t3/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120002Z" preflight_targets || exit 1
    rm -f "$t3/home/.gitconfig" || exit 1
    ln -s "$ext2" "$t3/home/.gitconfig" || exit 1
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t3/state/backups" || exit 1
    test ! -e "$BACKUP_ROOT" || exit 1

    # 4. TOCTOU Swap: Backup intermediate directory swapped to symlink after confirmation
    t4="$t/toctou_bk_ancestor"
    /bin/mkdir -p "$t4/home/.config/app" "$t4/state/backups/sub" "$t4/sandbox" "$t4/outside" "$t4/lock" || exit 1
    printf 'old_zshrc\n' > "$t4/home/.zshrc"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t4/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t4/sandbox/selected.txt"
    : > "$t4/sandbox/unselected.txt"
    HOME="$t4/home" PHYSICAL_HOME="$t4/home" STATE_ROOT="$t4/state" SANDBOX="$t4/sandbox" LOCK_DIR="$t4/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120003Z" preflight_targets || exit 1
    rm -rf "$t4/state/backups" || exit 1
    ln -s "$t4/outside" "$t4/state/backups" || exit 1
    ( move_conflicts ) >/dev/null 2>&1 && exit 1
    test ! -e "$t4/outside/files" || exit 1
    # 5. TOCTOU Swap during Pass 2 immediately before 2nd mv (using KAISIAN_TESTING_PRE_MV_HOOK)
    t5="$t/toctou_pre_mv"
    /bin/mkdir -p "$t5/home/.config/app" "$t5/state" "$t5/sandbox" "$t5/lock" || exit 1
    printf 'f1_data\n' > "$t5/home/.zshrc"
    f1_ino_5=$(/usr/bin/stat -f '%i' "$t5/home/.zshrc")
    printf 'f2_data\n' > "$t5/home/.config/app/config"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t5/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t5/sandbox/selected.txt"
    : > "$t5/sandbox/unselected.txt"
    HOME="$t5/home" PHYSICAL_HOME="$t5/home" CHECKOUT_DIR="$chk" STATE_ROOT="$t5/state" SANDBOX="$t5/sandbox" LOCK_DIR="$t5/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120005Z" preflight_targets || exit 1

    # Hook triggers before 2nd mv: swaps .config/app/config to a FIFO
    pre_mv_hook="if test -f '$t5/home/.config/app/config'; then rm -f '$t5/home/.config/app/config' && mkfifo '$t5/home/.config/app/config'; fi"

    err_premvh=$(
      CONFIRMED=1
      KAISIAN_TESTING_PRE_MV_HOOK="$pre_mv_hook" move_conflicts 2>&1
    )
    test $? -eq 1 || exit 1

    # Assert .zshrc (1st conflict) was moved and is preserved in backup
    test ! -e "$t5/home/.zshrc" || exit 1
    test -f "$BACKUP_ROOT/files/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/.zshrc")" = "$f1_ino_5" || exit 1

    # Assert restore guidance ONLY emitted for .zshrc, not for the swapped item
    assert_contains "$err_premvh" "Backup root: $BACKUP_ROOT" || exit 1
    assert_contains "$err_premvh" "Restore manually with: mv '$BACKUP_ROOT/files/.zshrc' '$t5/home/.zshrc'" || exit 1
    if printf '%s\n' "$err_premvh" | /usr/bin/grep -q "Restore manually with: mv.*app/config"; then
      exit 1
    fi


    # 6. TOCTOU Swap during Pass 2: dest_parent swapped to outside symlink before 2nd mv
    t6="$t/toctou_dest_parent"
    /bin/mkdir -p "$t6/home/.config/app" "$t6/state" "$t6/sandbox" "$t6/outside" "$t6/lock" || exit 1
    printf 'f1_data\n' > "$t6/home/.zshrc"
    f1_ino_6=$(/usr/bin/stat -f '%i' "$t6/home/.zshrc")
    printf 'f2_data\n' > "$t6/home/.config/app/config"
    printf 'pkg1\tpkg1\tpkg1\npkg2\tpkg2\tpkg2\n' > "$t6/sandbox/groups.tsv"
    printf 'pkg1\npkg2\n' > "$t6/sandbox/selected.txt"
    : > "$t6/sandbox/unselected.txt"
    HOME="$t6/home" PHYSICAL_HOME="$t6/home" CHECKOUT_DIR="$chk" STATE_ROOT="$t6/state" SANDBOX="$t6/sandbox" LOCK_DIR="$t6/lock"
    build_package_map || exit 1
    validate_typed_tree || exit 1
    KAISIAN_TEST_TIME="20260819T120006Z" preflight_targets || exit 1

    # Hook triggers before 2nd mv: replaces dest_parent with symlink -> outside
    pre_dest_hook="if test -d '$BACKUP_ROOT/files/.config/app'; then rm -rf '$BACKUP_ROOT/files/.config/app' && ln -s '$t6/outside' '$BACKUP_ROOT/files/.config/app'; fi"

    err_dest_swp=$(
      CONFIRMED=1
      KAISIAN_TESTING_PRE_MV_HOOK="$pre_dest_hook" move_conflicts 2>&1
    ) || st_dest=$?
    test "${st_dest-0}" -eq 1 || exit 1

    # Assert no files written to outside
    test ! -e "$t6/outside/config" || exit 1
    # Assert .zshrc was moved and preserved
    test ! -e "$t6/home/.zshrc" || exit 1
    test -f "$BACKUP_ROOT/files/.zshrc" || exit 1
    # Assert restore guidance ONLY for .zshrc
    assert_contains "$err_dest_swp" "Backup root: $BACKUP_ROOT" || exit 1
    assert_contains "$err_dest_swp" "Restore manually with: mv '$BACKUP_ROOT/files/.zshrc' '$t6/home/.zshrc'" || exit 1
    if printf '%s\n' "$err_dest_swp" | /usr/bin/grep -q "Restore manually with: mv.*app/config"; then
      exit 1
    fi

    # 7. Reserved BACKUP_ROOT replaced by a same-device external symlink after creation
    t7="$t/toctou_reserved_root"
    prepare_backup_identity_case "$t7" "20260819T120007Z" || exit 1
    reserved_root="$BACKUP_ROOT"
    swap_root_hook="/bin/rm -rf '$reserved_root' && /bin/ln -s '$t7/outside' '$reserved_root'"
    if KAISIAN_TESTING_PRE_MV_HOOK="$swap_root_hook" move_conflicts >/dev/null 2>&1; then
      exit 1
    fi
    test -f "$t7/home/.zshrc" || exit 1
    test -f "$t7/home/.config/app/config" || exit 1
    test -L "$reserved_root" || exit 1
    test -z "$(/usr/bin/find "$t7/outside" -mindepth 1 -print -quit)" || exit 1

    # 8. Upper backup_base replaced by a same-device external symlink after creation
    t8="$t/toctou_backup_base"
    prepare_backup_identity_case "$t8" "20260819T120008Z" || exit 1
    reserved_base=${BACKUP_ROOT%/*}
    swap_base_hook="/bin/rm -rf '$reserved_base' && /bin/ln -s '$t8/outside' '$reserved_base'"
    if KAISIAN_TESTING_PRE_MV_HOOK="$swap_base_hook" move_conflicts >/dev/null 2>&1; then
      exit 1
    fi
    test -f "$t8/home/.zshrc" || exit 1
    test -f "$t8/home/.config/app/config" || exit 1
    test -L "$reserved_base" || exit 1
    test -z "$(/usr/bin/find "$t8/outside" -mindepth 1 -print -quit)" || exit 1
    exit 0
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_partial_failure_and_preservation_case() {
  local t
  t=$(mktemp -d "$ROOT/task5-partial-fail.XXXXXX") || return 1
  t=$(cd -P "$t" && pwd -P)
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    unset KAISIAN_TESTING_TTY KAISIAN_TESTING_PROMPT_FAIL KAISIAN_TESTING_READ_FAIL KAISIAN_TESTING_ANSWER KAISIAN_TESTING_PROMPT_TRACE_LOG KAISIAN_TESTING_PRE_MV_HOOK KAISIAN_TESTING_FILES_FAIL KAISIAN_TESTING_APPEND_FAIL KAISIAN_TESTING_TRACKING_CREATE_FAIL KAISIAN_MV_EXEC

    hm="$t/home"
    st="$t/state"
    sb="$t/sandbox"
    mock_bin="$t/mockbin"
    /bin/mkdir -p "$hm" "$st" "$sb" "$mock_bin" || exit 1

    HOME="$hm"
    PHYSICAL_HOME="$hm"
    STATE_ROOT="$st"
    SANDBOX="$sb"
    CONFLICTS_FILE="$sb/conflicts.tsv"
    BACKUP_ROOT="$st/backups/20260819T100000Z-300"

    # Setup 3 conflicting files
    printf 'file1_data\n' > "$hm/.file1"
    printf 'file2_data\n' > "$hm/.file2"
    printf 'file3_data\n' > "$hm/.file3"

    f1_ino=$(/usr/bin/stat -f '%i' "$hm/.file1")
    f2_ino=$(/usr/bin/stat -f '%i' "$hm/.file2")
    f3_ino=$(/usr/bin/stat -f '%i' "$hm/.file3")

    printf '%s\t%s\n' "$hm/.file1" "$BACKUP_ROOT/files/.file1" > "$CONFLICTS_FILE"
    printf '%s\t%s\n' "$hm/.file2" "$BACKUP_ROOT/files/.file2" >> "$CONFLICTS_FILE"
    printf '%s\t%s\n' "$hm/.file3" "$BACKUP_ROOT/files/.file3" >> "$CONFLICTS_FILE"
    f1_mode=$(/usr/bin/stat -f '%p' "$hm/.file1")
    f2_mode=$(/usr/bin/stat -f '%p' "$hm/.file2")
    f3_mode=$(/usr/bin/stat -f '%p' "$hm/.file3")
    dev1=$(stat_dev "$hm/.file1")
    dev2=$(stat_dev "$hm/.file2")
    dev3=$(stat_dev "$hm/.file3")
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm/.file1" "$dev1" "$f1_ino" "Regular File" "$f1_mode" > "$sb/conflicts_identities.tsv"
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm/.file2" "$dev2" "$f2_ino" "Regular File" "$f2_mode" >> "$sb/conflicts_identities.tsv"
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm/.file3" "$dev3" "$f3_ino" "Regular File" "$f3_mode" >> "$sb/conflicts_identities.tsv"

    # Create mock mv that succeeds on .file1 and fails on .file2
    trace_log="$t/mv_trace.log"
    : > "$trace_log"
    cat << MOCK_MV > "$mock_bin/mv"
#!/bin/bash
printf 'mv %s %s\n' "\$1" "\$2" >> "$trace_log"
if test "\$1" = "$hm/.file2"; then
  exit 1
fi
/bin/mv "\$@"
MOCK_MV
    chmod +x "$mock_bin/mv"

    # 1. Run under LANGUAGE=en
    CONFIRMED=1
    DRY_RUN=0
    KAISIAN_MV_EXEC="$mock_bin/mv"
    LANGUAGE=en

    err_out=$(
      CONFIRMED=1
      move_conflicts 2>&1
    ) || st_err=$?
    test "${st_err-0}" -eq 1 || exit 1

    # Assertions on partial preservation:
    # a. BACKUP_ROOT is kept and not deleted
    test -d "$BACKUP_ROOT" || exit 1
    test -d "$BACKUP_ROOT/files" || exit 1

    # b. file1 was moved and is preserved in backup with original inode and content
    test ! -e "$hm/.file1" || exit 1
    test -f "$BACKUP_ROOT/files/.file1" || exit 1
    test "$(/usr/bin/stat -f '%i' "$BACKUP_ROOT/files/.file1")" = "$f1_ino" || exit 1
    test "$(cat "$BACKUP_ROOT/files/.file1")" = "file1_data" || exit 1

    # c. file2 and file3 remain in home untouched with original inodes and content
    test -f "$hm/.file2" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.file2")" = "$f2_ino" || exit 1
    test "$(cat "$hm/.file2")" = "file2_data" || exit 1

    test -f "$hm/.file3" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm/.file3")" = "$f3_ino" || exit 1
    test "$(cat "$hm/.file3")" = "file3_data" || exit 1

    # d. file2 and file3 are not in backup
    test ! -e "$BACKUP_ROOT/files/.file2" || exit 1
    test ! -e "$BACKUP_ROOT/files/.file3" || exit 1

    root_occurrences=$(printf '%s\n' "$err_out" | /usr/bin/grep -E -c '^(Error|錯誤): (Backup root|備份根目錄)')
    test "$root_occurrences" -eq 1 || exit 1

    assert_contains "$err_out" "Restore manually with: mv '$BACKUP_ROOT/files/.file1' '$hm/.file1'" || exit 1
    if printf '%s\n' "$err_out" | /usr/bin/grep -q "Restore manually with: mv.*\.file2"; then
      exit 1
    fi
    if printf '%s\n' "$err_out" | /usr/bin/grep -q "Restore manually with: mv.*\.file3"; then
      exit 1
    fi

    # f. Assert no cp, rsync, rm, or rollback was executed
    if /usr/bin/grep -E -w -q -- 'cp|rsync|rm' "$trace_log"; then
      exit 1
    fi

    # 1g. Tracking file create/truncate failure before reservation
    t_track_fail=$(mktemp -d "$t/track_fail.XXXXXX")
    t_track_fail=$(cd -P "$t_track_fail" && pwd -P)
    /bin/mkdir -p "$t_track_fail/home" "$t_track_fail/state" "$t_track_fail/sandbox" || exit 1
    bk_tf="$t_track_fail/state/backups/20260819T100000Z-tf"
    printf 'tf_data\n' > "$t_track_fail/home/.file"
    printf '%s\t%s\n' "$t_track_fail/home/.file" "$bk_tf/files/.file" > "$t_track_fail/sandbox/conflicts.tsv"
    dev_tf=$(stat_dev "$t_track_fail/home/.file")
    ino_tf=$(/usr/bin/stat -f '%i' "$t_track_fail/home/.file")
    mode_tf=$(/usr/bin/stat -f '%p' "$t_track_fail/home/.file")
    printf '%s\t%s\t%s\t%s\t%s\n' "$t_track_fail/home/.file" "$dev_tf" "$ino_tf" "Regular File" "$mode_tf" > "$t_track_fail/sandbox/conflicts_identities.tsv"
    (
      CONFIRMED=1
      KAISIAN_TESTING_TRACKING_CREATE_FAIL=1 move_conflicts
    ) >/dev/null 2>&1 && exit 1
    test ! -e "$t_track_fail/state/backups" || exit 1
    test ! -e "$bk_tf" || exit 1
    test -f "$t_track_fail/home/.file" || exit 1

    # 1h. Tracking file append failure after mv succeeds derives recovery from filesystem state
    t_app_fail=$(mktemp -d "$t/app_fail.XXXXXX")
    t_app_fail=$(cd -P "$t_app_fail" && pwd -P)
    /bin/mkdir -p "$t_app_fail/home" "$t_app_fail/state" "$t_app_fail/sandbox" || exit 1
    bk_af="$t_app_fail/state/backups/20260819T100000Z-af"
    printf 'af_data\n' > "$t_app_fail/home/.file"
    printf '%s\t%s\n' "$t_app_fail/home/.file" "$bk_af/files/.file" > "$t_app_fail/sandbox/conflicts.tsv"
    dev_af=$(stat_dev "$t_app_fail/home/.file")
    ino_af=$(/usr/bin/stat -f '%i' "$t_app_fail/home/.file")
    mode_af=$(/usr/bin/stat -f '%p' "$t_app_fail/home/.file")
    printf '%s\t%s\t%s\t%s\t%s\n' "$t_app_fail/home/.file" "$dev_af" "$ino_af" "Regular File" "$mode_af" > "$t_app_fail/sandbox/conflicts_identities.tsv"
    HOME="$t_app_fail/home" PHYSICAL_HOME="$t_app_fail/home" STATE_ROOT="$t_app_fail/state" SANDBOX="$t_app_fail/sandbox" CONFLICTS_FILE="$t_app_fail/sandbox/conflicts.tsv" BACKUP_ROOT="$bk_af"
    err_af=$(
      CONFIRMED=1
      KAISIAN_TESTING_APPEND_FAIL=1 move_conflicts 2>&1
    ) || st_af=$?
    test "${st_af-0}" -eq 1 || exit 1
    assert_contains "$err_af" "Backup root: $bk_af" || exit 1
    assert_contains "$err_af" "Restore manually with: mv '$bk_af/files/.file' '$t_app_fail/home/.file'" || exit 1
    # 2. Initial files directory creation failure reports root and 0 restore commands
    t_files_fail=$(mktemp -d "$t/files_fail.XXXXXX")
    t_files_fail=$(cd -P "$t_files_fail" && pwd -P)
    /bin/mkdir -p "$t_files_fail/home" "$t_files_fail/state" "$t_files_fail/sandbox" || exit 1
    bk_ff="$t_files_fail/state/backups/20260819T100001Z-ff"
    printf 'data\n' > "$t_files_fail/home/.file"
    printf '%s\t%s\n' "$t_files_fail/home/.file" "$bk_ff/files/.file" > "$t_files_fail/sandbox/conflicts.tsv"
    dev_ff=$(stat_dev "$t_files_fail/home/.file")
    ino_ff=$(/usr/bin/stat -f '%i' "$t_files_fail/home/.file")
    mode_ff=$(/usr/bin/stat -f '%p' "$t_files_fail/home/.file")
    printf '%s\t%s\t%s\t%s\t%s\n' "$t_files_fail/home/.file" "$dev_ff" "$ino_ff" "Regular File" "$mode_ff" > "$t_files_fail/sandbox/conflicts_identities.tsv"
    HOME="$t_files_fail/home" PHYSICAL_HOME="$t_files_fail/home" STATE_ROOT="$t_files_fail/state" SANDBOX="$t_files_fail/sandbox" CONFLICTS_FILE="$t_files_fail/sandbox/conflicts.tsv" BACKUP_ROOT="$bk_ff"
    err_ff=$(
      CONFIRMED=1
      KAISIAN_TESTING_FILES_FAIL=1 move_conflicts 2>&1
    ) || st_ff=$?
    test "${st_ff-0}" -eq 1 || exit 1
    assert_contains "$err_ff" "Backup root: $bk_ff" || exit 1
    if printf '%s\n' "$err_ff" | /usr/bin/grep -q "Restore manually with:"; then
      exit 1
    fi

    # 3. Apostrophe-path shell quoting & recovery execution test
    t_apo=$(mktemp -d "$t/apo_test.XXXXXX")
    t_apo=$(cd -P "$t_apo" && pwd -P)
    /bin/mkdir -p "$t_apo/home/Bob's Config" "$t_apo/state" "$t_apo/sandbox" || exit 1
    hm_apo="$t_apo/home"
    st_apo="$t_apo/state"
    sb_apo="$t_apo/sandbox"
    bk_apo="$st_apo/backups/20260819T100002Z-apo"

    printf 'apostrophe_config_payload\n' > "$hm_apo/Bob's Config/app.conf"
    apo_ino=$(/usr/bin/stat -f '%i' "$hm_apo/Bob's Config/app.conf")
    apo_mode=$(/usr/bin/stat -f '%p' "$hm_apo/Bob's Config/app.conf")
    printf 'fail_payload\n' > "$hm_apo/.fail_target"
    fail_ino=$(/usr/bin/stat -f '%i' "$hm_apo/.fail_target")
    fail_mode=$(/usr/bin/stat -f '%p' "$hm_apo/.fail_target")

    printf '%s\t%s\n' "$hm_apo/Bob's Config/app.conf" "$bk_apo/files/Bob's Config/app.conf" > "$sb_apo/conflicts.tsv"
    printf '%s\t%s\n' "$hm_apo/.fail_target" "$bk_apo/files/.fail_target" >> "$sb_apo/conflicts.tsv"

    dev_apo1=$(stat_dev "$hm_apo/Bob's Config/app.conf")
    dev_apo2=$(stat_dev "$hm_apo/.fail_target")
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm_apo/Bob's Config/app.conf" "$dev_apo1" "$apo_ino" "Regular File" "$apo_mode" > "$sb_apo/conflicts_identities.tsv"
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm_apo/.fail_target" "$dev_apo2" "$fail_ino" "Regular File" "$fail_mode" >> "$sb_apo/conflicts_identities.tsv"

    cat << MOCK_APO_MV > "$mock_bin/mv_apo"
#!/bin/bash
if test "\$1" = "$hm_apo/.fail_target"; then
  exit 1
fi
/bin/mv "\$@"
MOCK_APO_MV
    chmod +x "$mock_bin/mv_apo"

    HOME="$hm_apo" PHYSICAL_HOME="$hm_apo" STATE_ROOT="$st_apo" SANDBOX="$sb_apo" CONFLICTS_FILE="$sb_apo/conflicts.tsv" BACKUP_ROOT="$bk_apo" LANGUAGE=en

    err_apo=$(
      CONFIRMED=1
      KAISIAN_MV_EXEC="$mock_bin/mv_apo" move_conflicts 2>&1
    ) || st_apo=$?
    test "${st_apo-0}" -eq 1 || exit 1

    # Verify Bob's Config/app.conf was moved
    test ! -e "$hm_apo/Bob's Config/app.conf" || exit 1
    test -f "$bk_apo/files/Bob's Config/app.conf" || exit 1

    # Extract restore command line
    restore_line=$(printf '%s\n' "$err_apo" | /usr/bin/grep "Restore manually with: mv ")
    test -n "$restore_line" || exit 1
    restore_cmd=${restore_line#*Restore manually with: }

    ( eval "$restore_cmd" ) || exit 1

    # Assert file is safely restored to HOME
    test -f "$hm_apo/Bob's Config/app.conf" || exit 1
    test "$(/usr/bin/stat -f '%i' "$hm_apo/Bob's Config/app.conf")" = "$apo_ino" || exit 1
    test "$(cat "$hm_apo/Bob's Config/app.conf")" = "apostrophe_config_payload" || exit 1

    # 4. Test localized error messages under LANGUAGE=zh-TW on another failure setup
    t2=$(mktemp -d "$t/zhtw.XXXXXX")
    t2=$(cd -P "$t2" && pwd -P)
    /bin/mkdir -p "$t2/home" "$t2/state" "$t2/sandbox" || exit 1
    hm2="$t2/home"
    st2="$t2/state"
    sb2="$t2/sandbox"
    bk2="$st2/backups/20260819T110000Z-400"
    printf 'f2\n' > "$hm2/.file"
    printf '%s\t%s\n' "$hm2/.file" "$bk2/files/.file" > "$sb2/conflicts.tsv"
    dev2=$(stat_dev "$hm2/.file")
    ino2=$(/usr/bin/stat -f '%i' "$hm2/.file")
    mode2=$(/usr/bin/stat -f '%p' "$hm2/.file")
    printf '%s\t%s\t%s\t%s\t%s\n' "$hm2/.file" "$dev2" "$ino2" "Regular File" "$mode2" > "$sb2/conflicts_identities.tsv"
    HOME="$hm2"
    PHYSICAL_HOME="$hm2"
    STATE_ROOT="$st2"
    SANDBOX="$sb2"
    CONFLICTS_FILE="$sb2/conflicts.tsv"
    BACKUP_ROOT="$bk2"
    LANGUAGE=zh-TW

    cat << 'MOCK_FAIL' > "$mock_bin/mv_fail"
#!/bin/bash
exit 1
MOCK_FAIL
    chmod +x "$mock_bin/mv_fail"

    err_zhtw_out=$(
      CONFIRMED=1
      KAISIAN_MV_EXEC="$mock_bin/mv_fail" move_conflicts 2>&1
    ) || st_zhtw=$?
    test "${st_zhtw-0}" -eq 1 || exit 1
    assert_contains "$err_zhtw_out" "備份根目錄：$bk2" || exit 1
    # 0 restore commands because mv_fail failed on the first item
    if printf '%s\n' "$err_zhtw_out" | /usr/bin/grep -q "手動還原指令："; then
      exit 1
    fi

    exit 0
  )
  status=$?
  /bin/rm -rf "$t"
  return "$status"
}

task5_readonly_env_injection_case() {
  (
    res=$(
      KAISIAN_VERSION='evil' DEFAULT_REPOSITORY='evil/repo' DEFAULT_DOTFILES_REF='evil' KAISIAN_TESTING=1 /bin/bash -c "
        . '$SCRIPT'
        test "\$KAISIAN_VERSION" = '0.2.0' || exit 1
        test \"\$DEFAULT_REPOSITORY\" = 'taiansu/dotfiles' || exit 1
        test \"\$DEFAULT_DOTFILES_REF\" = 'kaisian' || exit 1
        printf 'OK'
      " 2>/dev/null
    )
    test "$res" = 'OK' || exit 1
    exit 0
  ) || return 1
  return 0
}
# Schema 2 parsing: valid manifest, TSV generation, group brew deps
schema_2_manifest_parsing_case() {
  checkout="$ROOT/checkout_v2"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    test -f "$SANDBOX/groups.tsv" || exit 1
    test -f "$SANDBOX/fonts.tsv" || exit 1
    test -f "$SANDBOX/brew.tsv" || exit 1
    test -f "$SANDBOX/group_brew_deps.tsv" || exit 1

    # Verify fonts.tsv
    fonts_content=$(cat "$SANDBOX/fonts.tsv")
    assert_contains "$fonts_content" "$(printf 'font-sauce-code-pro-nerd-font\tSauceCodePro NFM')" || exit 1

    # Verify brew.tsv
    brew_content=$(cat "$SANDBOX/brew.tsv")
    assert_contains "$brew_content" "$(printf 'ripgrep\t0')" || exit 1
    assert_contains "$brew_content" "$(printf 'ghostty\t1')" || exit 1
    assert_contains "$brew_content" "$(printf 'gitstatus\t0')" || exit 1

    # Verify group_brew_deps.tsv
    deps_content=$(cat "$SANDBOX/group_brew_deps.tsv")
    assert_contains "$deps_content" "$(printf 'prompt-pure\tgitstatus')" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Two prompt groups selected -> prompt_conflict
prompt_conflict_case() {
  checkout="$ROOT/checkout_prompt_conflict"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # Select both prompt-default and prompt-pure
    SELECTION_MODE='groups'
    SELECTION_VALUE='prompt-default,prompt-pure'
    out=$(plan_manifest "$checkout/.kaisian.json" "$checkout" 2>&1)
    status=$?
    test "$status" -ne 0 || exit 1
    assert_contains "$out" "prompt group" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# CLI rejects malformed language, font, and Homebrew selections
cli_invalid_options_case() {
  checkout="$ROOT/checkout_cli_opts"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # 1. Invalid lang
    out_lang=$(SELECTED_LANGS='-x' validate_langs 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_lang" "Invalid language" || exit 1

    # 2. Invalid font
    SELECTED_FONT='unknown-font-cask'
    out_font=$(validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_font" "Invalid font" || exit 1
    SELECTED_FONT=''

    # 3. Malformed custom brew name
    SELECTED_BREW='Unknown-Brew-Pkg'
    out_brew=$(validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_brew" "Invalid Homebrew package name" || exit 1
    SELECTED_BREW=''

    # 4. Invalid prompt boolean values in validate_custom_selections
    out_ml=$(SELECTED_MULTILINE='yes' validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_ml" "--multiline" || exit 1
    out_st=$(SELECTED_SHOW_TIME='0' validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_st" "--show-time" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1

  # 5. CLI invalid --multiline and --show-time boolean values fail before mutation
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)
  for flag in --multiline --show-time; do
    for bad_bool in 1 0 yes no on off True False TRUE FALSE " true" "true " invalid; do
      out_en=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang en "$flag" "$bad_bool" 2>&1)
      test $? -ne 0 || return 1
      assert_contains "$out_en" "Invalid boolean value" || return 1
      assert_contains "$out_en" "$flag" || return 1

      out_zh=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang zh-TW "$flag=$bad_bool" 2>&1)
      test $? -ne 0 || return 1
      assert_contains "$out_zh" "$flag" || return 1
    done
  done
  test ! -e "$test_home/.dotfiles" || return 1
  test ! -e "$test_home/.config/zsh/kaisian-prompt.zsh" || return 1
  return 0
}
# Custom Homebrew names resolve to formulae/casks before Brewfile generation
custom_brew_resolution_case() {
  checkout="$ROOT/checkout_custom_brew"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260922T120000Z'
    brew_log="$ROOT/custom_brew.log"
    export KAISIAN_BREW_LOG="$brew_log"
    export KAISIAN_BREW_CASKS='visual-studio-code'
    export KAISIAN_BREW_MISSING=''
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    BREW_EXEC="$KAISIAN_BREW_EXEC"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    SELECTION_MODE='profile'
    SELECTION_VALUE='default'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    : > "$brew_log"
    SELECTED_BREW='ripgrep,jq,visual-studio-code,jq'
    validate_custom_selections || exit 1
    test "$(cat "$SANDBOX/custom_brew.tsv")" = "$(printf 'jq\t0\nvisual-studio-code\t1')" || exit 1
    assert_contains "$(cat "$brew_log")" 'info --json=v2 -- jq' || exit 1
    assert_contains "$(cat "$brew_log")" 'info --json=v2 -- visual-studio-code' || exit 1
    if assert_contains "$(cat "$brew_log")" 'info --json=v2 -- ripgrep'; then
      exit 1
    fi

    generate_install_inputs || exit 1
    brewfile="$STATE_ROOT/$KAISIAN_TEST_TIME/Brewfile"
    assert_contains "$(cat "$brewfile")" 'brew "ripgrep"' || exit 1
    assert_contains "$(cat "$brewfile")" 'brew "jq"' || exit 1
    assert_contains "$(cat "$brewfile")" 'cask "visual-studio-code"' || exit 1

    export KAISIAN_BREW_MISSING='does-not-exist'
    SELECTED_BREW='does-not-exist'
    out_missing=$(validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_missing" "was not found as a formula or cask" || exit 1

    export KAISIAN_BREW_MISSING=''
    DRY_RUN=1
    BREW_EXEC=''
    SELECTED_BREW='wget'
    out_dry=$(validate_custom_selections 2>&1) || exit 1
    assert_contains "$out_dry" "Would resolve Homebrew package type: wget" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}


# Generated Brewfile, mise.toml (elixir -> erlang first), and font file content
generated_install_inputs_and_font_content_case() {
  checkout="$ROOT/checkout_generated"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260917T120000Z'
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    SELECTION_MODE='groups'
    SELECTION_VALUE='home,prompt-pure'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    SELECTED_FONT='font-sauce-code-pro-nerd-font'
    SELECTED_BREW='ripgrep'
    SELECTED_LANGS='python,elixir,node'

    validate_custom_selections || exit 1
    write_font_override || exit 1
    generate_install_inputs || exit 1

    # Check font override file
    font_file="$test_home/.config/ghostty/kaisian.conf"
    test -f "$font_file" || exit 1
    font_content=$(cat "$font_file")
    test "$font_content" = "$(printf 'font-family = ""\nfont-family = "SauceCodePro NFM"')" || exit 1

    # Check Brewfile
    brewfile="$STATE_ROOT/$KAISIAN_TEST_TIME/Brewfile"
    test -f "$brewfile" || exit 1
    bf_content=$(cat "$brewfile")
    assert_contains "$bf_content" 'cask "font-sauce-code-pro-nerd-font"' || exit 1
    assert_contains "$bf_content" 'brew "ripgrep"' || exit 1
    # The prompt dependency must install from its trusted third-party tap.
    assert_contains "$bf_content" 'tap "romkatv/gitstatus", trusted: true' || exit 1
    assert_contains "$bf_content" 'brew "romkatv/gitstatus/gitstatus"' || exit 1

    # Check mise.toml
    mise_file="$STATE_ROOT/$KAISIAN_TEST_TIME/mise.toml"
    test -f "$mise_file" || exit 1
    mise_content=$(cat "$mise_file")
    assert_contains "$mise_content" '[tools]' || exit 1
    assert_contains "$mise_content" 'python = "latest"' || exit 1
    assert_contains "$mise_content" 'erlang = "latest"' || exit 1
    assert_contains "$mise_content" 'elixir = "latest"' || exit 1
    assert_contains "$mise_content" 'node = "latest"' || exit 1

    # Ensure erlang appears before elixir
    erlang_line=$(grep -n 'erlang = "latest"' "$mise_file" | cut -d: -f1)
    elixir_line=$(grep -n 'elixir = "latest"' "$mise_file" | cut -d: -f1)
    test "$erlang_line" -lt "$elixir_line" || exit 1

    SELECTED_FONT=''
    write_font_override || exit 1
    test "$(cat "$font_file")" = "$font_content" || exit 1
    SELECTED_FONT=system
    validate_custom_selections || exit 1
    DRY_RUN=1 write_font_override || exit 1
    test "$(cat "$font_file")" = "$font_content" || exit 1
    write_font_override || exit 1
    assert_not_exists "$font_file" || exit 1
    generate_install_inputs || exit 1
    if grep -q '^cask "system"' "$brewfile"; then exit 1; fi

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Tap dependencies and trust apply only to selected catalog entries.
brew_tap_selection_and_validation_case() {
  checkout="$ROOT/checkout_brew_taps"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    acquire_lock || exit 1
    trap 'cleanup' EXIT
    SELECTION_MODE='groups'
    SELECTION_VALUE='home,prompt-default'
    SELECTED_BREW='ripgrep'

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    RUN_TIMESTAMP='tap-unselected'
    generate_install_inputs || exit 1
    content=$(cat "$STATE_ROOT/$RUN_TIMESTAMP/Brewfile")
    if assert_contains "$content" 'romkatv/gitstatus'; then exit 1; fi

    # A selected untrusted entry must not inherit trust from an unselected one.
    edit_json_fixture "$checkout/.kaisian.json" -insert brew.0.tap -json '{"name":"romkatv/gitstatus","trusted":false}' || exit 1
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    RUN_TIMESTAMP='tap-untrusted'
    generate_install_inputs || exit 1
    content=$(cat "$STATE_ROOT/$RUN_TIMESTAMP/Brewfile")
    assert_contains "$content" 'tap "romkatv/gitstatus"' || exit 1
    if assert_contains "$content" 'trusted: true'; then exit 1; fi
    assert_contains "$content" 'brew "romkatv/gitstatus/ripgrep"' || exit 1

    SELECTED_BREW='ripgrep,gitstatus'
    RUN_TIMESTAMP='tap-shared'
    generate_install_inputs || exit 1
    content=$(cat "$STATE_ROOT/$RUN_TIMESTAMP/Brewfile")
    test "$(printf '%s\n' "$content" | /usr/bin/grep -c '^tap ')" -eq 1 || exit 1
    assert_contains "$content" 'tap "romkatv/gitstatus", trusted: true' || exit 1
    assert_contains "$content" 'brew "romkatv/gitstatus/gitstatus"' || exit 1

    # Trust defaults to false when the declaration omits it.
    edit_json_fixture "$checkout/.kaisian.json" -remove brew.2.tap.trusted || exit 1
    SELECTED_BREW='gitstatus'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    RUN_TIMESTAMP='tap-default-trust'
    generate_install_inputs || exit 1
    content=$(cat "$STATE_ROOT/$RUN_TIMESTAMP/Brewfile")
    if assert_contains "$content" 'trusted: true'; then exit 1; fi

    for bad_tap in \
      '"romkatv/gitstatus"' \
      '{"name":"../gitstatus"}' \
      '{"name":"romkatv/gitstatus/extra"}' \
      '{"name":"romkatv/gitstatus","trusted":"yes"}' \
      '{"name":"romkatv/gitstatus","extra":true}'; do
      edit_json_fixture "$checkout/.kaisian.json" -replace brew.2.tap -json "$bad_tap" || exit 1
      if (plan_manifest "$checkout/.kaisian.json" "$checkout") >/dev/null 2>&1; then exit 1; fi
    done

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Package and language installation: brew bundle receives the generated Brewfile,
# mise config lands in conf.d, unknown registry tools abort, --stow-only and --dry-run skip
install_execution_and_flags_case() {
  checkout="$ROOT/checkout_install_exec"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260917T130000Z'
    brew_log="$ROOT/install_brew.log"
    mise_log="$ROOT/install_mise.log"
    export KAISIAN_BREW_LOG="$brew_log"
    export KAISIAN_MISE_LOG="$mise_log"
    export KAISIAN_BREW_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-brew"
    export KAISIAN_MISE_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-mise"
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    BREW_EXEC="$KAISIAN_BREW_EXEC"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    SELECTION_MODE='profile'
    SELECTION_VALUE='default'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    SELECTED_LANGS='python,elixir'
    SELECTED_BREW='ripgrep'

    # 1. Normal run: brew bundle on the generated Brewfile, config copied, mise install
    : > "$brew_log"
    : > "$mise_log"
    generate_install_inputs || exit 1
    install_packages || exit 1
    install_languages || exit 1
    test "$(cat "$brew_log")" = "bundle --file=$STATE_ROOT/$KAISIAN_TEST_TIME/Brewfile" || exit 1
    test "$(cat "$mise_log")" = "$(printf 'registry\ninstall python erlang elixir')" || exit 1
    conf="$test_home/.config/mise/conf.d/kaisian.toml"
    test -f "$conf" || exit 1
    test "$(cat "$conf")" = "$(cat "$STATE_ROOT/$KAISIAN_TEST_TIME/mise.toml")" || exit 1
    assert_contains "$(cat "$conf")" 'erlang = "latest"' || exit 1

    # An unrelated global config must neither expand the install list nor be rewritten.
    global_conf="$test_home/.config/mise/config.toml"
    printf '[tools]\nerlang = "29.0.3"\nelixir = "1.20.2-otp-29"\n' > "$global_conf"
    cp "$global_conf" "$ROOT/mise-before.toml"
    : > "$mise_log"
    SELECTED_LANGS='python,node,rust,bun,go'
    generate_install_inputs || exit 1
    KAISIAN_MISE_REGISTRY="$(printf '%s\n' python node rust bun go erlang elixir)" install_languages || exit 1
    test "$(cat "$mise_log")" = "$(printf 'registry\ninstall python node rust bun go')" || exit 1
    cmp "$global_conf" "$ROOT/mise-before.toml" || exit 1
    assert_contains "$(cat "$conf")" 'elixir = "latest"' || exit 1
    assert_contains "$(cat "$conf")" 'erlang = "latest"' || exit 1
    test "$(grep -c '^python =' "$conf")" = 1 || exit 1

    # A subset, an addition and an empty selection preserve pins and comments.
    printf '[tools]\npython = "3.12" # pinned\nnode = "22"\ngo = "latest"\n' > "$conf"
    cp "$conf" "$ROOT/expected-tools"
    for langs in python python,zig zig ''; do
      SELECTED_LANGS="$langs"
      generate_install_inputs || exit 1
      install_languages || exit 1
      if test "$langs" = python,zig; then printf 'zig = "latest"\n' >> "$ROOT/expected-tools"; fi
      cmp "$ROOT/expected-tools" "$conf" || exit 1
    done
    printf '[tools]\npython = ["3.12", "3.13"]\n' > "$conf"
    cp "$conf" "$ROOT/expected-tools"
    SELECTED_LANGS=node
    generate_install_inputs || exit 1
    if (install_languages) >/dev/null 2>&1; then exit 1; fi
    cmp "$ROOT/expected-tools" "$conf" || exit 1

    # 2. Unknown registry tool aborts before mise install and before writing conf.d
    rm -f "$conf"
    : > "$mise_log"
    RUN_TIMESTAMP='20260917T131500Z'
    SELECTED_LANGS='python,notatool'
    generate_install_inputs || exit 1
    out_unknown=$(LANGUAGE='en' install_languages 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_unknown" "Unknown mise tools: notatool" || exit 1
    test "$(cat "$mise_log")" = 'registry' || exit 1
    test ! -e "$conf" || exit 1

    # 3. Bootstrap mise without creating an empty config.
    : > "$brew_log"
    : > "$mise_log"
    rm -f "$conf"
    RUN_TIMESTAMP='20260917T133000Z'
    SELECTED_LANGS=''
    generate_install_inputs || exit 1
    (
      KAISIAN_MISE_EXEC=''
      export KAISIAN_BREW_BIN_DIR="$ROOT/install_mise_bin"
      PATH="$KAISIAN_BREW_BIN_DIR:$PATH"
      install_languages || exit 1
    ) || exit 1
    test "$(cat "$brew_log")" = 'install mise' || exit 1
    test ! -s "$mise_log" || exit 1
    assert_not_exists "$conf" || exit 1
    SELECTED_LANGS='python,elixir'

    # 4. --stow-only skips generation and installation
    : > "$brew_log"
    : > "$mise_log"
    STOW_ONLY=1
    RUN_TIMESTAMP='20260917T140000Z'
    generate_install_inputs || exit 1
    install_packages || exit 1
    install_languages || exit 1
    test ! -s "$brew_log" || exit 1
    test ! -s "$mise_log" || exit 1
    test ! -d "$STATE_ROOT/20260917T140000Z" || exit 1
    STOW_ONLY=0

    # 5. --dry-run skips execution
    : > "$brew_log"
    : > "$mise_log"
    DRY_RUN=1
    RUN_TIMESTAMP='20260917T150000Z'
    out_dry=$(install_packages 2>&1; install_languages 2>&1)
    test ! -s "$brew_log" || exit 1
    test ! -s "$mise_log" || exit 1
    assert_contains "$out_dry" "Would run brew bundle" || exit 1
    assert_contains "$out_dry" "Would install" || exit 1
    DRY_RUN=0

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

homebrew_installer_confirmation_case() (
  export KAISIAN_TESTING=1
  . "$SCRIPT"
  unset NONINTERACTIVE
  KAISIAN_BREW_INSTALLER='child_mode=$(/usr/bin/printenv NONINTERACTIVE || printf unset)'
  install_homebrew || exit 1
  test "$child_mode" = unset || exit 1
  parse_args --yes
  install_homebrew || exit 1
  test "$child_mode" = 1 && test "${NONINTERACTIVE+x}" != x
)

# Bootstrap with fake brew records `install git stow` only for missing ones
bootstrap_fake_brew_records_missing_case() {
  (
    export KAISIAN_TESTING=1
    brew_log="$ROOT/brew_test.log"
    export KAISIAN_BREW_LOG="$brew_log"
    fake_brew="$(dirname "$SCRIPT")/tests/fixtures/fake-brew"
    export KAISIAN_BREW_EXEC="$fake_brew"
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT
    export KAISIAN_BREW_BIN_DIR="$ROOT/bootstrap-tools/bin"
    PATH="$KAISIAN_BREW_BIN_DIR:/usr/bin:/bin"

    # 1. Both git and stow missing -> fake-brew records "install git stow"
    : > "$brew_log"
    KAISIAN_GIT_EXEC=''
    KAISIAN_STOW_EXEC=''
    bootstrap_prerequisites || exit 1
    test -f "$brew_log" || exit 1
    rec=$(cat "$brew_log")
    test "$rec" = "install git stow" || exit 1

    # 2. Git present, stow missing -> fake-brew records "install stow"
    : > "$brew_log"
    mock_git=$(mktemp "$ROOT/git.XXXXXX")
    chmod +x "$mock_git"
    KAISIAN_GIT_EXEC="$mock_git"
    KAISIAN_STOW_EXEC=''
    bootstrap_prerequisites || exit 1
    rec2=$(cat "$brew_log")
    test "$rec2" = "install stow" || exit 1

    # 3. Stow present, git missing -> fake-brew records "install git"
    : > "$brew_log"
    mock_stow=$(mktemp "$ROOT/stow.XXXXXX")
    chmod +x "$mock_stow"
    KAISIAN_GIT_EXEC=''
    KAISIAN_STOW_EXEC="$mock_stow"
    bootstrap_prerequisites || exit 1
    rec3=$(cat "$brew_log")
    test "$rec3" = "install git" || exit 1

    # 4. Both present -> fake-brew is not invoked
    : > "$brew_log"
    KAISIAN_GIT_EXEC="$mock_git"
    KAISIAN_STOW_EXEC="$mock_stow"
    bootstrap_prerequisites || exit 1
    test ! -s "$brew_log" || exit 1

    # Existing Homebrew, no Homebrew directory on PATH. Install and reuse its actual Stow.
    unset KAISIAN_STOW_EXEC
    PATH='/usr/bin:/bin'
    export KAISIAN_BREW_BIN_DIR="$ROOT/separate brew prefix/bin"
    bootstrap_prerequisites || exit 1
    test "$STOW_EXEC" = "$KAISIAN_BREW_BIN_DIR/stow" && test -x "$STOW_EXEC" || exit 1
    bootstrap_prerequisites || exit 1
    test "$(grep '^install ' "$brew_log")" = 'install stow' || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}
# Feature schema parsing and TSV generation, plus validation failures
features_manifest_parsing_and_validation_failures_case() {
  checkout="$ROOT/checkout_features_valid"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    test -f "$SANDBOX/features.tsv" || exit 1
    test -f "$SANDBOX/feature_brew.tsv" || exit 1
    test -f "$SANDBOX/feature_copy.tsv" || exit 1
    test -f "$SANDBOX/feature_hotkeys.tsv" || exit 1
    test -f "$SANDBOX/feature_notes.tsv" || exit 1

    # Verify features.tsv
    features_txt=$(cat "$SANDBOX/features.tsv")
    assert_contains "$features_txt" "karabiner-ime" || exit 1
    assert_contains "$features_txt" "1" || exit 1

    # Verify feature_brew.tsv
    fb_txt=$(cat "$SANDBOX/feature_brew.tsv")
    assert_contains "$fb_txt" "$(printf 'karabiner-ime\tkarabiner-elements\t1')" || exit 1

    # Verify feature_copy.tsv
    fc_txt=$(cat "$SANDBOX/feature_copy.tsv")
    assert_contains "$fc_txt" "$(printf 'karabiner-ime\tkarabiner/default.json\t.config/karabiner/karabiner.json')" || exit 1

    # Verify feature_hotkeys.tsv
    fhk_txt=$(cat "$SANDBOX/feature_hotkeys.tsv")
    assert_contains "$fhk_txt" "$(printf 'karabiner-ime\t60\t1\t32\t49\t1310720')" || exit 1
    assert_contains "$fhk_txt" "$(printf 'karabiner-ime\t61\t0')" || exit 1

    # Verify feature_notes.tsv
    fn_txt=$(cat "$SANDBOX/feature_notes.tsv")
    assert_contains "$fn_txt" "Installs Karabiner-Elements" || exit 1
    assert_contains "$fn_txt" "會安裝 Karabiner-Elements" || exit 1

    # Validation failure cases:
    fail_checkout="$ROOT/checkout_features_fail"
    mkdir -p "$fail_checkout/home" "$fail_checkout/karabiner"
    echo '{}' > "$fail_checkout/karabiner/default.json"

    test_manifest_failure() {
      local json_content="$1"
      local expected_err="$2"
      printf '%s\n' "$json_content" > "$fail_checkout/.kaisian.json"
      local out
      out=$(plan_manifest "$fail_checkout/.kaisian.json" "$fail_checkout" 2>&1)
      local st=$?
      test "$st" -ne 0 || return 1
      assert_contains "$out" "$expected_err" || return 1
      return 0
    }

    # 1. features not array
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":"bad"}' "must be an array" || exit 1

    # 2. feature item not object
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":["bad"]}' "must be an object" || exit 1

    # 3. feature missing name
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"description":{"en":"h","zh-TW":"h"}}]}' "missing 'name'" || exit 1

    # 4. feature invalid name
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"bad name!","description":{"en":"h","zh-TW":"h"}}]}' "invalid feature name" || exit 1

    # 5. feature duplicate name
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"}},{"name":"feat1","description":{"en":"h","zh-TW":"h"}}]}' "duplicate feature name" || exit 1

    # 6. feature invalid macos
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","macos":"not-bool","description":{"en":"h","zh-TW":"h"}}]}' "must be a boolean" || exit 1

    # 7. feature missing description
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1"}]}' "missing 'description'" || exit 1

    # 8. feature invalid notes
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"notes":"not-object"}]}' "must be an object" || exit 1

    # 9. feature brew not array
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"brew":"not-array"}]}' "must be an array" || exit 1

    # 10. feature brew missing name
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"brew":[{}]}]}' "missing 'name'" || exit 1

    # 11. feature copy not array
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"copy":"not-array"}]}' "must be an array" || exit 1

    # 12. feature copy invalid/missing from
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"copy":[{"from":"nonexistent/file","to":".config/karabiner/karabiner.json"}]}]}' "invalid or missing source" || exit 1

    # 13. feature copy from containing ..
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"copy":[{"from":"../escape","to":".config/karabiner/karabiner.json"}]}]}' "invalid or missing source" || exit 1

    # 14. feature copy invalid to (leading /)
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"copy":[{"from":"karabiner/default.json","to":"/etc/evil"}]}]}' "invalid destination" || exit 1

    # 15. feature hotkeys not array
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"hotkeys":"not-array"}]}' "must be an array" || exit 1

    # 16. feature hotkey missing id
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"hotkeys":[{"enabled":false}]}]}' "missing 'id'" || exit 1

    # 17. feature hotkey enabled missing params
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"hotkeys":[{"id":60,"enabled":true}]}]}' "missing required parameters" || exit 1

    # 18. feature unknown key
    test_manifest_failure '{"schema":2,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[{"name":"feat1","description":{"en":"h","zh-TW":"h"},"unknown_key":"evil"}]}' "unknown key in feature" || exit 1

    # 19. schema 1 with features fails with unknown top-level key
    test_manifest_failure '{"schema":1,"groups":[{"name":"home","description":{"en":"h","zh-TW":"h"}}],"features":[]}' "unknown top-level key" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# CLI unknown features
cli_unknown_features_case() {
  checkout="$ROOT/checkout_cli_feat"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # Unknown feature name
    SELECTED_FEATURES='unknown-feature-name'
    out_feat=$(validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_feat" "Invalid feature" || exit 1
    assert_contains "$out_feat" "unknown-feature-name" || exit 1
    SELECTED_FEATURES=''

    # Empty feature part
    SELECTED_FEATURES='karabiner-ime,'
    out_empty=$(validate_custom_selections 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_empty" "Invalid feature" || exit 1
    SELECTED_FEATURES=''

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Feature copy with existing target gets backed up then copied (mode 600)
feature_copy_conflict_backup_and_mode_case() {
  checkout="$ROOT/checkout_feat_copy"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"new_version":true}' > "$checkout/karabiner/default.json"
  echo 'home' > "$checkout/home/home-file"
  echo 'default' > "$checkout/prompt-default/default-file"
  echo 'pure' > "$checkout/prompt-pure/pure-file"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$checkout" init -q
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$checkout" -c commit.gpgSign=false config user.email test@example.invalid
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$checkout" -c commit.gpgSign=false config user.name test
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$checkout" add .
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -C "$checkout" -c commit.gpgSign=false -c core.hooksPath=/dev/null commit -qm fixture
  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260918T100000Z'
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    CHECKOUT_DIR="$checkout"
    STATE_ROOT="$test_home/state"
    KAISIAN_STOW_EXEC="/usr/bin/true"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # Create pre-existing file at target
    karabiner_target_dir="$test_home/.config/karabiner"
    mkdir -p "$karabiner_target_dir"
    echo '{"old_version":true}' > "$karabiner_target_dir/karabiner.json"
    chmod 644 "$karabiner_target_dir/karabiner.json"

    SELECTION_MODE='groups'
    SELECTION_VALUE='home'
    SELECTED_FEATURES='karabiner-ime'
    ASSUME_YES=1

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    validate_custom_selections || exit 1
    build_package_map || exit 1
    validate_typed_tree || exit 1
    preflight_targets || exit 1

    # Verify conflict was recorded
    test -s "$CONFLICTS_FILE" || exit 1
    conf_content=$(cat "$CONFLICTS_FILE")
    assert_contains "$conf_content" "$karabiner_target_dir/karabiner.json" || exit 1

    confirm_conflicts || exit 1
    move_conflicts || exit 1
    stow_selected_packages || exit 1
    apply_feature_copies || exit 1

    # Verify old file was backed up
    backup_file="$BACKUP_ROOT/files/.config/karabiner/karabiner.json"
    test -f "$backup_file" || exit 1
    backup_content=$(cat "$backup_file")
    assert_contains "$backup_content" "old_version" || exit 1

    # Verify target file has new content
    new_target_file="$karabiner_target_dir/karabiner.json"
    test -f "$new_target_file" || exit 1
    test ! -L "$new_target_file" || exit 1
    new_content=$(cat "$new_target_file")
    assert_contains "$new_content" "new_version" || exit 1

    # Verify mode is 600 (-rw-------)
    target_mode=$(/usr/bin/stat -f '%Lp' "$new_target_file" 2>/dev/null)
    test "$target_mode" = '600' || exit 1
    preflight_targets || exit 1
    test ! -s "$CONFLICTS_FILE" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Feature hotkeys call fake-defaults with exact args and fake-activate-settings once
feature_hotkeys_and_activate_settings_case() {
  checkout="$ROOT/checkout_feat_hotkeys"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    defaults_log="$ROOT/defaults_test.log"
    activate_log="$ROOT/activate_test.log"
    : > "$defaults_log"
    : > "$activate_log"
    export KAISIAN_DEFAULTS_LOG="$defaults_log"
    export KAISIAN_ACTIVATE_SETTINGS_LOG="$activate_log"
    export KAISIAN_DEFAULTS_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-defaults"
    export KAISIAN_ACTIVATE_SETTINGS_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-activate-settings"

    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    SELECTED_FEATURES='karabiner-ime'
    validate_custom_selections || exit 1

    # 1. Hotkeys execution with fake-defaults (no existing value for id 61)
    apply_feature_hotkeys || exit 1

    test -f "$defaults_log" || exit 1
    d_content=$(cat "$defaults_log")
    # Verify read was issued
    assert_contains "$d_content" "read com.apple.symbolichotkeys AppleSymbolicHotKeys" || exit 1
    # Verify id 60 (enabled=true) exact write
    assert_contains "$d_content" "write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 60 { enabled = 1; value = { type = standard; parameters = ( 32, 49, 1310720 ); }; }" || exit 1
    # Verify id 61 (enabled=false) exact write
    assert_contains "$d_content" "write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 61 { enabled = 0; }" || exit 1

    # Verify activateSettings called exactly once with -u
    test -f "$activate_log" || exit 1
    act_lines=$(wc -l < "$activate_log" | tr -d ' ')
    test "$act_lines" -eq 1 || exit 1
    assert_contains "$(cat "$activate_log")" "-u" || exit 1

    # 2. Test activateSettings failure emits warning and does not exit with failure
    export KAISIAN_ACTIVATE_SETTINGS_FAIL=1
    warn_out=$(apply_feature_hotkeys 2>&1)
    st=$?
    test "$st" -eq 0 || exit 1
    assert_contains "$warn_out" "Warning" || exit 1
    assert_contains "$warn_out" "activate settings" || exit 1
    export KAISIAN_ACTIVATE_SETTINGS_FAIL=0

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Feature --dry-run performs no writes
feature_dry_run_performs_no_writes_case() {
  checkout="$ROOT/checkout_feat_dry"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    defaults_log="$ROOT/defaults_dry.log"
    activate_log="$ROOT/activate_dry.log"
    : > "$defaults_log"
    : > "$activate_log"
    export KAISIAN_DEFAULTS_LOG="$defaults_log"
    export KAISIAN_ACTIVATE_SETTINGS_LOG="$activate_log"
    export KAISIAN_DEFAULTS_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-defaults"
    export KAISIAN_ACTIVATE_SETTINGS_EXEC="$(dirname "$SCRIPT")/tests/fixtures/fake-activate-settings"

    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    DRY_RUN=1
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    SELECTED_FEATURES='karabiner-ime'
    validate_custom_selections || exit 1

    copy_out=$(apply_feature_copies 2>&1)
    assert_contains "$copy_out" "Would copy" || exit 1
    assert_contains "$copy_out" ".config/karabiner/karabiner.json" || exit 1

    hk_out=$(apply_feature_hotkeys 2>&1)
    assert_contains "$hk_out" "Would configure symbolic hotkey" || exit 1

    # Verify no file written
    test ! -e "$test_home/.config/karabiner/karabiner.json" || exit 1

    # Verify fake-defaults write was NOT executed
    if test -f "$defaults_log"; then
      assert_contains "$(cat "$defaults_log")" "write" && exit 1
    fi

    # Verify activateSettings was NOT executed
    test ! -s "$activate_log" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Feature notes printed in selected locale
feature_notes_locale_case() {
  checkout="$ROOT/checkout_feat_notes"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1
    SELECTED_FEATURES='karabiner-ime'
    validate_custom_selections || exit 1

    # en
    LANGUAGE='en'
    out_en=$(print_feature_notes)
    assert_contains "$out_en" "Installs Karabiner-Elements" || exit 1

    # zh-TW
    LANGUAGE='zh-TW'
    out_zh=$(print_feature_notes)
    assert_contains "$out_zh" "會安裝 Karabiner-Elements" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

# Brewfile contains cask "karabiner-elements" when feature selected
feature_brewfile_cask_inclusion_case() {
  checkout="$ROOT/checkout_feat_bf"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"default":true}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260918T110000Z'
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    SELECTION_MODE='profile'
    SELECTION_VALUE='default'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # 1. With karabiner-ime selected
    SELECTED_FEATURES='karabiner-ime'
    validate_custom_selections || exit 1
    generate_install_inputs || exit 1

    brewfile="$STATE_ROOT/$KAISIAN_TEST_TIME/Brewfile"
    test -f "$brewfile" || exit 1
    bf_content=$(cat "$brewfile")
    assert_contains "$bf_content" 'cask "karabiner-elements"' || exit 1

    # 2. Without karabiner-ime selected
    SELECTED_FEATURES=''
    RUN_TIMESTAMP='20260918T120000Z'
    validate_custom_selections || exit 1
    generate_install_inputs || exit 1

    brewfile2="$STATE_ROOT/$RUN_TIMESTAMP/Brewfile"
    test -f "$brewfile2" || exit 1
    bf2_content=$(cat "$brewfile2")
    if assert_contains "$bf2_content" 'karabiner-elements'; then
      exit 1
    fi

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

custom_langs_and_validation_case() {
  checkout="$ROOT/checkout_custom_langs"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"
  cp "$(dirname "$SCRIPT")/tests/fixtures/manifest-v2.json" "$checkout/.kaisian.json"

  (
    export KAISIAN_TESTING=1
    export KAISIAN_TEST_TIME='20260917T120000Z'
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    STATE_ROOT="$test_home/state"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    SELECTION_MODE='groups'
    SELECTION_VALUE='home,prompt-default'
    plan_manifest "$checkout/.kaisian.json" "$checkout" || exit 1

    # 1. Valid custom langs: zig,deno accepted and appears in mise.toml
    SELECTED_LANGS='zig,deno'
    validate_langs || exit 1
    generate_install_inputs || exit 1

    mise_file="$STATE_ROOT/$KAISIAN_TEST_TIME/mise.toml"
    test -f "$mise_file" || exit 1
    mise_content=$(cat "$mise_file")
    assert_contains "$mise_content" 'zig = "latest"' || exit 1
    assert_contains "$mise_content" 'deno = "latest"' || exit 1

    # 2. Dedupe: zig,deno,zig normalizes to zig,deno
    SELECTED_LANGS='zig,deno,zig'
    validate_langs || exit 1
    test "$SELECTED_LANGS" = 'zig,deno' || exit 1

    # 3. Invalid lang: Zig (uppercase) dies invalid_lang
    out_upper=$(SELECTED_LANGS='Zig' validate_langs 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_upper" "Invalid language" || exit 1

    # 4. Invalid lang: a..b dies invalid_lang
    out_dots=$(SELECTED_LANGS='a..b' validate_langs 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_dots" "Invalid language" || exit 1

    # 5. Invalid lang: -x dies invalid_lang
    out_dash=$(SELECTED_LANGS='-x' validate_langs 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_dash" "Invalid language" || exit 1

    # 6. Invalid lang: 65-char name dies invalid_lang
    long_65=$(printf 'a%64s' '' | tr ' ' 'b')
    test "${#long_65}" -eq 65 || exit 1
    out_long=$(SELECTED_LANGS="$long_65" validate_langs 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_long" "Invalid language" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

manifest_preview_shape_violations_case() {
  checkout="$ROOT/checkout_preview_violations"
  mkdir -p "$checkout/home" "$checkout/prompt-default" "$checkout/prompt-pure" "$checkout/karabiner"
  echo '{"profiles":[]}' > "$checkout/karabiner/default.json"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    test_manifest_fails() {
      json_content=$1
      label=$2
      printf '%s\n' "$json_content" > "$SANDBOX/test_manifest.json"
      out=$(plan_manifest "$SANDBOX/test_manifest.json" "$checkout" 2>&1)
      status=$?
      if test "$status" -eq 0; then
        printf 'Expected manifest to fail for %s but it passed\n' "$label" >&2
        return 1
      fi
      assert_contains "$out" "Invalid manifest" || {
        printf 'Output missing "Invalid manifest" for %s: %s\n' "$label" "$out" >&2
        return 1
      }
      return 0
    }

    # 1. Segment missing text
    test_manifest_fails '{"schema": 2, "groups": [{"name": "home", "description": {"en": "e", "zh-TW": "z"}}, {"name": "prompt-default", "kind": "prompt", "preview": [[{"color": "blue"}]], "description": {"en": "e", "zh-TW": "z"}}]}' 'segment missing text' || exit 1

    # 2. Unknown segment key
    test_manifest_fails '{"schema": 2, "groups": [{"name": "home", "description": {"en": "e", "zh-TW": "z"}}, {"name": "prompt-default", "kind": "prompt", "preview": [[{"text": "hi", "unknown_key": "val"}]], "description": {"en": "e", "zh-TW": "z"}}]}' 'unknown segment key' || exit 1

    # 3. Non-array line
    test_manifest_fails '{"schema": 2, "groups": [{"name": "home", "description": {"en": "e", "zh-TW": "z"}}, {"name": "prompt-default", "kind": "prompt", "preview": ["not-an-array"], "description": {"en": "e", "zh-TW": "z"}}]}' 'non-array line' || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

agents_selection_and_validation_case() {
  test_home=$(make_home)
  fake_bin=$(make_fake_bin)

  # 1. CLI fails before mutation on invalid/uppercase/empty agent selections (en and zh-TW)
  for bad_val in "cursor" "Codex" "CLAUDE" "Pi" "OMP" "codex," ",pi" "codex,,pi" "codex, ,pi" "   " "https://evil.example/install.sh"; do
    out_en=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang en --agents "$bad_val" 2>&1)
    test $? -ne 0 || return 1

    out_zh=$(env -i HOME="$test_home" PATH="$fake_bin" /bin/bash "$SCRIPT" --lang zh-TW "--agents=$bad_val" 2>&1)
    test $? -ne 0 || return 1
  done

  test ! -e "$test_home/.dotfiles" || return 1
  test ! -e "$test_home/.local/state/kaisian" || return 1

  # Each selected installer must execute once, even with whitespace/duplicates.
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT
    downloader="$ROOT/agents_selected_downloader"
    cat << 'EOF' > "$downloader"
#!/bin/sh
case "$1" in
  https://chatgpt.com/codex/install.sh) selected=codex ;;
  https://pi.dev/install.sh) selected=pi ;;
  https://antigravity.google/cli/install.sh) selected=agy ;;
  *) exit 67 ;;
esac
printf 'mkdir "$HOME/selected-%s"\n' "$selected" > "$2"
EOF
    chmod +x "$downloader"
    export KAISIAN_AGENT_DOWNLOADER="$downloader"
    for args_form in spaced equals; do
      if test "$args_form" = spaced; then
        parse_args --agents ' pi , agy , codex , agy '
      else
        parse_args --agents=agy,codex,pi,codex
      fi
      install_agents || exit 1
      test -d "$HOME/selected-codex" && test -d "$HOME/selected-pi" && test -d "$HOME/selected-agy" || exit 1
      test ! -e "$HOME/selected-claude" && test ! -e "$HOME/selected-omp" || exit 1
      rmdir "$HOME/selected-codex" "$HOME/selected-pi" "$HOME/selected-agy" || exit 1
    done
    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

agents_dry_run_and_stow_only_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    dl_log="$ROOT/agents_dry_dl.log"
    exec_log="$ROOT/agents_dry_exec.log"
    : > "$dl_log"
    : > "$exec_log"
    downloader="$ROOT/fake_agent_dl_dry.sh"
    cat << EOF > "$downloader"
#!/bin/bash
printf '%s\n' "\$1" >> "$dl_log"
printf 'echo RAN >> "%s"\n' "$exec_log" > "\$2"
EOF
    chmod +x "$downloader"
    export KAISIAN_AGENT_DOWNLOADER="$downloader"

    # 1. --dry-run lists selected official commands without downloading/executing
    DRY_RUN=1
    STOW_ONLY=0
    SELECTED_AGENTS='codex, claude, pi, omp, agy, codex'
    out_dry=$(install_agents 2>&1) || exit 1
    for official_source in \
      https://chatgpt.com/codex/install.sh \
      https://claude.ai/install.sh \
      https://pi.dev/install.sh \
      https://omp.sh/install \
      'https://antigravity.google/cli/install.sh | bash'; do
      assert_contains "$out_dry" "$official_source" || exit 1
    done
    test ! -s "$dl_log" || exit 1
    test ! -s "$exec_log" || exit 1
    test ! -d "$SANDBOX/agents" || exit 1

    # 2. --dry-run with no agents selected prints nothing
    SELECTED_AGENTS=''
    out_empty_dry=$(install_agents 2>&1) || exit 1
    test -z "$out_empty_dry" || exit 1

    # 3. --stow-only skips agent installation even when agents are selected
    DRY_RUN=0
    STOW_ONLY=1
    SELECTED_AGENTS='codex,claude,pi,omp,agy'
    out_stow_only=$(install_agents 2>&1) || exit 1
    test -z "$out_stow_only" || exit 1
    test ! -s "$dl_log" || exit 1
    test ! -s "$exec_log" || exit 1

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}


agents_codex_noninteractive_case() (
  export KAISIAN_TESTING=1
  unset CODEX_NON_INTERACTIVE
  . "$SCRIPT"
  target_home=$(make_home)
  probe="$target_home/agent.sh"
  printf '%s\n' 'printf "%s\n" "${CODEX_NON_INTERACTIVE-unset}"' > "$probe"
  ASSUME_YES=0
  test "$(run_agent_child codex "$target_home" "$PATH" /bin/sh "$probe")" = unset || exit 1
  ASSUME_YES=1
  for id in codex claude pi omp agy; do
    expected=unset
    if test "$id" = codex; then expected=1; fi
    test "$(run_agent_child "$id" "$target_home" "$PATH" /bin/sh "$probe")" = "$expected" || exit 1
  done
  DRY_RUN=1
  SELECTED_AGENTS=codex
  assert_contains "$(install_agents)" 'CODEX_NON_INTERACTIVE=1 sh'
)

agents_failure_handling_and_partial_download_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    PHYSICAL_HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    # 1. Downloader writes partial script and exits non-zero -> partial file never executed, subsequent agents skipped
    partial_marker="$ROOT/partial_script_executed"
    dl_log="$ROOT/agents_fail_dl.log"
    : > "$dl_log"
    partial_dl="$ROOT/fake_agent_dl_partial.sh"
    cat << EOF > "$partial_dl"
#!/bin/bash
printf '%s\n' "\$1" >> "$dl_log"
printf 'touch "%s"\n' "$partial_marker" > "\$2"
exit 22
EOF
    chmod +x "$partial_dl"
    export KAISIAN_AGENT_DOWNLOADER="$partial_dl"

    SELECTED_AGENTS='codex,pi'
    out_dl_fail=$(LANGUAGE=en install_agents 2>&1)
    test $? -ne 0 || exit 1
    assert_not_exists "$partial_marker" || exit 1
    test "$(wc -l < "$dl_log" | tr -d ' ')" -eq 1 || exit 1

    # 2. Downloader exits 0 but produces empty file -> fails without executing or continuing
    : > "$dl_log"
    empty_dl="$ROOT/fake_agent_dl_empty.sh"
    cat << EOF > "$empty_dl"
#!/bin/bash
printf '%s\n' "\$1" >> "$dl_log"
: > "\$2"
exit 0
EOF
    chmod +x "$empty_dl"
    export KAISIAN_AGENT_DOWNLOADER="$empty_dl"

    SELECTED_AGENTS='codex,pi'
    out_empty_fail=$(LANGUAGE=zh-TW install_agents 2>&1)
    test $? -ne 0 || exit 1
    test "$(wc -l < "$dl_log" | tr -d ' ')" -eq 1 || exit 1

    # 3. Second agent installer exits non-zero -> first runs, second fails with status, third never downloads/runs
    : > "$dl_log"
    exec_order="$ROOT/agents_fail_order.log"
    : > "$exec_order"
    export KAISIAN_TEST_FAIL_DL_LOG="$dl_log"
    export KAISIAN_TEST_EXEC_ORDER="$exec_order"
    step_dl="$ROOT/fake_agent_dl_step.sh"
    cat << 'EOF' > "$step_dl"
#!/bin/bash
set -u
printf '%s\n' "$1" >> "$KAISIAN_TEST_FAIL_DL_LOG"
case "$1" in
  *claude.ai*)
    printf 'printf "claude\\n" >> "%s"\nprintf "upstream-agent-failure\\n" >&2\nexit 42\n' "$KAISIAN_TEST_EXEC_ORDER" > "$2"
    ;;
  *)
    printf 'printf "other\\n" >> "%s"\nexit 0\n' "$KAISIAN_TEST_EXEC_ORDER" > "$2"
    ;;
esac
EOF
    chmod +x "$step_dl"
    export KAISIAN_AGENT_DOWNLOADER="$step_dl"

    SELECTED_AGENTS='codex,claude,pi'
    out_step_fail=$(LANGUAGE=en install_agents 2>&1)
    test $? -ne 0 || exit 1
    assert_contains "$out_step_fail" 'upstream-agent-failure' || exit 1
    test "$(wc -l < "$dl_log" | tr -d ' ')" -eq 2 || exit 1
    test "$(wc -l < "$exec_order" | tr -d ' ')" -eq 2 || exit 1
    if assert_contains "$(cat "$dl_log")" "pi.dev"; then
      exit 1
    fi

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

incremental_update_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    HOME=$(make_home)
    fake_tools=$(make_fake_bin)
    make_behavioral_mock_stow "$fake_tools"
    export KAISIAN_STOW_EXEC="$fake_tools/stow"
    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$ROOT/incremental-map"
    remote=$(make_remote_repo)
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote" > "$KAISIAN_FAKE_GIT_MAP"
    mkdir -p "$remote"/{home,prompt-default,prompt-pure,karabiner}
    cp "${SCRIPT%/*}/tests/fixtures/manifest-v2.json" "$remote/.kaisian.json"
    printf '{}\n' > "$remote/karabiner/default.json"
    printf 'shared\n' > "$remote/home/dot-shared"
    printf 'original\n' > "$remote/home/dot-personal"
    printf 'pure\n' > "$remote/prompt-pure/dot-prompt"
    printf 'default\n' > "$remote/prompt-default/dot-prompt"
    git -C "$remote" add . && git -C "$remote" commit -qm prompts || exit 1
    PATH="$fake_tools:/usr/bin:/bin"
    (main --ref main --yes --prompt prompt-pure --multiline true --font font-sauce-code-pro-nerd-font --langs python,node) || exit 1
    test "$(cat "$HOME/.prompt")" = pure || exit 1
    mv "$HOME/.personal" "$HOME/old-link"
    printf 'personal\n' > "$HOME/.personal"
    printf 'updated\n' > "$remote/home/dot-shared"
    git -C "$remote" commit -qam update || exit 1
    (main --ref main --yes --langs zig) || exit 1
    test "$(cat "$HOME/.shared")" = updated || exit 1
    test "$(cat "$HOME/.personal")" = personal || exit 1
    test "$(cat "$HOME/.prompt")" = pure || exit 1
    test "$(cat "$HOME/.config/zsh/kaisian-prompt.zsh")" = KAISIAN_PROMPT_MULTILINE=true || exit 1
    grep -q SauceCodePro "$HOME/.config/ghostty/kaisian.conf" || exit 1
    test "$(cat "$HOME/.config/mise/conf.d/kaisian.toml")" = "$(printf '[tools]\npython = "latest"\nnode = "latest"\nzig = "latest"')" || exit 1
    assert_not_exists "$HOME/.local/state/kaisian/backups" || exit 1
    (main --ref main --yes --prompt prompt-default --font system) || exit 1
    test "$(cat "$HOME/.prompt")" = default || exit 1
    test "$(cat "$HOME/.personal")" = personal || exit 1
    assert_not_exists "$HOME/.config/ghostty/kaisian.conf" || exit 1
  )
}

prompt_preferences_cli_and_partial_update_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    test_home=$(make_home)
    fake_tools=$(make_fake_bin)
    make_behavioral_mock_stow "$fake_tools"
    cat << 'EOF' > "$fake_tools/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/fzf"
    cat << 'EOF' > "$fake_tools/brew"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/brew"
    export KAISIAN_BREW_EXEC="$fake_tools/brew"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map-prompt-prefs.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"
    export KAISIAN_GIT_TRACE_LOG="$TRACE_LOG"
    export KAISIAN_STOW_EXEC="$fake_tools/stow"
    export KAISIAN_FZF_EXEC="$fake_tools/fzf"

    prefs_file="$test_home/.config/zsh/kaisian-prompt.zsh"
    local_zsh="$test_home/.config/zsh/local.zsh"

    # 1. No prompt flags when prefs file is absent -> does not create kaisian-prompt.zsh
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main
    ) || exit 1
    assert_not_exists "$prefs_file" || exit 1

    # 2. Existing local.zsh and kaisian-prompt.zsh remain untouched when no prompt flags are passed
    mkdir -p "$test_home/.config/zsh"
    printf "export PROMPT_CHAR='>'\n" > "$local_zsh"
    printf "# custom note\nKAISIAN_PROMPT_MULTILINE=true\n" > "$prefs_file"
    local_ino_before=$(/usr/bin/stat -f '%i' "$local_zsh")
    prefs_ino_before=$(/usr/bin/stat -f '%i' "$prefs_file")
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main
    ) || exit 1
    test "$(cat "$local_zsh")" = "export PROMPT_CHAR='>'" || exit 1
    test "$(/usr/bin/stat -f '%i' "$local_zsh")" = "$local_ino_before" || exit 1
    test "$(cat "$prefs_file")" = "$(printf '# custom note\nKAISIAN_PROMPT_MULTILINE=true')" || exit 1
    test "$(/usr/bin/stat -f '%i' "$prefs_file")" = "$prefs_ino_before" || exit 1

    # 3. Single flag on fresh state writes only that key
    rm -f "$prefs_file"
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline true
    ) || exit 1
    test -f "$prefs_file" && test ! -L "$prefs_file" || exit 1
    test "$(cat "$prefs_file")" = 'KAISIAN_PROMPT_MULTILINE=true' || exit 1
    test "$(/usr/bin/stat -f '%Lp' "$prefs_file")" = '644' || exit 1

    # 4. Partial update with --show-time=false preserves KAISIAN_PROMPT_MULTILINE=true
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --show-time=false
    ) || exit 1
    test "$(cat "$prefs_file")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=true\nKAISIAN_PROMPT_SHOW_TIME=false')" || exit 1

    # 5. Partial update with --multiline=false preserves KAISIAN_PROMPT_SHOW_TIME=false
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline=false
    ) || exit 1
    test "$(cat "$prefs_file")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=false\nKAISIAN_PROMPT_SHOW_TIME=false')" || exit 1

    # 6. --stow-only applies explicit prompt preferences and preserves unrelated local.zsh
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --stow-only --multiline true --show-time true
    ) || exit 1
    test "$(cat "$prefs_file")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=true\nKAISIAN_PROMPT_SHOW_TIME=true')" || exit 1
    test "$(cat "$local_zsh")" = "export PROMPT_CHAR='>'" || exit 1
    test "$(/usr/bin/stat -f '%i' "$local_zsh")" = "$local_ino_before" || exit 1

    # 7. Partial update merges only recognized literal boolean assignments without evaluating content
    pwned_marker="$test_home/pwned_eval_marker"
    cat << EOF > "$prefs_file"
# comment line

\$(touch "$pwned_marker")
\`touch "$pwned_marker"\`
KAISIAN_PROMPT_MULTILINE=false
KAISIAN_PROMPT_SHOW_TIME=1
OTHER_KEY=true
EOF
    (
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --show-time false
    ) || exit 1
    assert_not_exists "$pwned_marker" || exit 1
    test "$(cat "$prefs_file")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=false\nKAISIAN_PROMPT_SHOW_TIME=false')" || exit 1

    # 8. --dry-run describes intended merged writes with zero config mutations
    dry_before=$(cat "$prefs_file")
    dry_ino_before=$(/usr/bin/stat -f '%i' "$prefs_file")
    out_dry=$(
      HOME="$test_home"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --dry-run --multiline true
    ) || exit 1
    test "$(cat "$prefs_file")" = "$dry_before" || exit 1
    test "$(/usr/bin/stat -f '%i' "$prefs_file")" = "$dry_ino_before" || exit 1

    # 9. Absolute XDG_CONFIG_HOME is honored; default HOME/.config file is untouched
    custom_xdg="$test_home/custom-xdg-config"
    custom_prefs="$custom_xdg/zsh/kaisian-prompt.zsh"
    out_xdg_dry=$(
      HOME="$test_home"
      XDG_CONFIG_HOME="$custom_xdg"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --dry-run --multiline=false --show-time=true
    ) || exit 1
    assert_not_exists "$custom_prefs" || exit 1

    (
      HOME="$test_home"
      XDG_CONFIG_HOME="$custom_xdg"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline=false --show-time=true
    ) || exit 1
    test -f "$custom_prefs" && test ! -L "$custom_prefs" || exit 1
    test "$(cat "$custom_prefs")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=false\nKAISIAN_PROMPT_SHOW_TIME=true')" || exit 1
    test "$(cat "$prefs_file")" = "$dry_before" || exit 1

    exit 0
  ) || return 1
  return 0
}

prompt_preferences_output_path_hazards_case() {
  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"

    fake_tools=$(make_fake_bin)
    make_behavioral_mock_stow "$fake_tools"
    cat << 'EOF' > "$fake_tools/fzf"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/fzf"
    cat << 'EOF' > "$fake_tools/brew"
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_tools/brew"
    export KAISIAN_BREW_EXEC="$fake_tools/brew"

    remote_repo=$(make_remote_repo)
    map_file="$ROOT/fake-map-prompt-hazards.txt"
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$remote_repo" > "$map_file"

    export KAISIAN_GIT_EXEC="$FAKE_GIT"
    export KAISIAN_FAKE_GIT_MAP="$map_file"
    export KAISIAN_GIT_TRACE_LOG="$TRACE_LOG"
    export KAISIAN_STOW_EXEC="$fake_tools/stow"
    export KAISIAN_FZF_EXEC="$fake_tools/fzf"

    # 1. Relative, root, or dot-dot XDG_CONFIG_HOME fails before any checkout mutation
    for bad_xdg in "relative/xdg" "/" "$ROOT/a/../b" "$ROOT/a//b"; do
      h_xdg=$(make_home)
      if (
        HOME="$h_xdg"
        XDG_CONFIG_HOME="$bad_xdg"
        PATH="$fake_tools:/usr/bin:/bin"
        main --repo taiansu/dotfiles --ref main --multiline true
      ) >/dev/null 2>&1; then
        exit 1
      fi
      assert_not_exists "$h_xdg/.dotfiles" || exit 1
    done

    # 2. Symlink parent (~/.config or ~/.config/zsh) and non-directory parent fail before mutation
    for parent_hazard in symlink_config symlink_zsh file_zsh; do
      h_par=$(make_home)
      real_outside=$(mktemp -d "$ROOT/real-outside.XXXXXX")
      case "$parent_hazard" in
        symlink_config)
          ln -s "$real_outside" "$h_par/.config"
          ;;
        symlink_zsh)
          mkdir -p "$h_par/.config"
          ln -s "$real_outside" "$h_par/.config/zsh"
          ;;
        file_zsh)
          mkdir -p "$h_par/.config"
          printf 'not-a-dir\n' > "$h_par/.config/zsh"
          ;;
      esac
      if (
        HOME="$h_par"
        PATH="$fake_tools:/usr/bin:/bin"
        main --repo taiansu/dotfiles --ref main --multiline true
      ) >/dev/null 2>&1; then
        exit 1
      fi
      assert_not_exists "$h_par/.dotfiles" || exit 1
      assert_not_exists "$real_outside/zsh/kaisian-prompt.zsh" || exit 1
      assert_not_exists "$real_outside/kaisian-prompt.zsh" || exit 1
    done

    # 3. Symlink leaf (live or dangling) and non-regular leaf (directory or FIFO) fail before mutation
    for leaf_hazard in live_symlink dangling_symlink dir_leaf fifo_leaf; do
      h_leaf=$(make_home)
      mkdir -p "$h_leaf/.config/zsh"
      prefs_leaf="$h_leaf/.config/zsh/kaisian-prompt.zsh"
      outside_file="$ROOT/outside-target-$leaf_hazard"
      printf 'precious\n' > "$outside_file"
      case "$leaf_hazard" in
        live_symlink)
          ln -s "$outside_file" "$prefs_leaf"
          ;;
        dangling_symlink)
          ln -s "$ROOT/nonexistent-$leaf_hazard" "$prefs_leaf"
          ;;
        dir_leaf)
          mkdir -p "$prefs_leaf"
          ;;
        fifo_leaf)
          mkfifo "$prefs_leaf"
          ;;
      esac
      if (
        HOME="$h_leaf"
        PATH="$fake_tools:/usr/bin:/bin"
        main --repo taiansu/dotfiles --ref main --show-time false
      ) >/dev/null 2>&1; then
        exit 1
      fi
      assert_not_exists "$h_leaf/.dotfiles" || exit 1
      test "$(cat "$outside_file")" = 'precious' || exit 1
    done

    # 4. Overlap with LOCK_DIR, CHECKOUT_DIR, or STATE_ROOT fails before mutation
    uid=$(/usr/bin/id -u)
    lock_dir="/private/tmp/kaisian-$uid.lock"
    h_ov=$(make_home)
    out_lock_ov=$(
      HOME="$h_ov"
      XDG_CONFIG_HOME="$lock_dir"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline true 2>&1
    )
    test $? -ne 0 || exit 1
    assert_not_exists "$h_ov/.dotfiles" || exit 1

    if (
      HOME="$h_ov"
      XDG_CONFIG_HOME="$h_ov/.dotfiles"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline true
    ) >/dev/null 2>&1; then
      exit 1
    fi
    assert_not_exists "$h_ov/.dotfiles" || exit 1

    if (
      HOME="$h_ov"
      XDG_CONFIG_HOME="$h_ov/.local/state/kaisian"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --multiline true
    ) >/dev/null 2>&1; then
      exit 1
    fi
    assert_not_exists "$h_ov/.dotfiles" || exit 1

    # 5. Selected stow target collision vs unselected stow package
    collision_repo=$(mktemp -d "$ROOT/collision-remote.XXXXXX")
    (
      cd -P "$collision_repo" || exit 1
      git init -q
      git config user.email "test@example.com"
      git config user.name "Test User"
      mkdir -p shell/dot-config/zsh colliding/dot-config/zsh
      printf 'zshrc\n' > shell/dot-zshrc
      printf 'aliasrc\n' > shell/dot-config/zsh/aliasrc
      printf 'stowed-prompt-prefs\n' > colliding/dot-config/zsh/kaisian-prompt.zsh
      cat << 'JSON' > .kaisian.json
{
  "schema": 1,
  "groups": [
    { "name": "shell", "description": { "en": "Shell", "zh-TW": "Shell" } },
    { "name": "colliding", "description": { "en": "Colliding", "zh-TW": "Colliding" } }
  ],
  "profiles": { "default": ["shell", "colliding"] }
}
JSON
      git add .
      git commit -q -m "collision fixture"
      git branch -M main
    ) || exit 1
    printf 'https://github.com/taiansu/dotfiles=%s\n' "$collision_repo" > "$map_file"

    # 5a. When colliding package is selected, preflight rejects before moving conflicts or stowing
    h_col=$(make_home)
    printf 'existing-zshrc\n' > "$h_col/.zshrc"
    zshrc_ino=$(/usr/bin/stat -f '%i' "$h_col/.zshrc")
    if (
      HOME="$h_col"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --yes --multiline true
    ) >/dev/null 2>&1; then
      exit 1
    fi
    # Existing .zshrc conflict was NOT moved and nothing was stowed or written
    test -f "$h_col/.zshrc" && test ! -L "$h_col/.zshrc" || exit 1
    test "$(/usr/bin/stat -f '%i' "$h_col/.zshrc")" = "$zshrc_ino" || exit 1
    assert_not_exists "$h_col/.config/zsh/kaisian-prompt.zsh" || exit 1
    assert_not_exists "$h_col/.config/zsh/aliasrc" || exit 1

    # 5b. When colliding package is unselected (--groups shell), install succeeds and writes prefs
    (
      HOME="$h_col"
      PATH="$fake_tools:/usr/bin:/bin"
      main --repo taiansu/dotfiles --ref main --yes --groups shell --multiline true --show-time false
    ) || exit 1
    test -L "$h_col/.zshrc" || exit 1
    test -L "$h_col/.config/zsh/aliasrc" || exit 1
    test -f "$h_col/.config/zsh/kaisian-prompt.zsh" && test ! -L "$h_col/.config/zsh/kaisian-prompt.zsh" || exit 1
    test "$(cat "$h_col/.config/zsh/kaisian-prompt.zsh")" = "$(printf 'KAISIAN_PROMPT_MULTILINE=true\nKAISIAN_PROMPT_SHOW_TIME=false')" || exit 1

    exit 0
  ) || return 1
  return 0
}
run_case 'Task 5 preflight target classification and exact conflict planning' task5_preflight_targets_classification_case
run_case 'Task 5 preflight target rejection for symlink parents and special nodes' task5_preflight_targets_rejection_case
run_case 'Task 5 preflight unselected package filtering' task5_preflight_selection_filtering_case
run_case 'Task 5 preflight XDG_STATE_HOME and state root validation' task5_preflight_state_root_validation_case
run_case 'Task 5 preflight path overlap matrix and sibling acceptance' task5_preflight_overlap_matrix_case
run_case 'Task 5 preflight cross-device stat validation rejection' task5_preflight_cross_device_case
run_case 'Task 5 confirm conflicts matrix and TTY prompt cancellation' task5_confirm_conflicts_matrix_case
run_case 'Task 5 move conflicts execution, inode preservation, and idempotency' task5_move_conflicts_execution_case
run_case 'Task 5 backup prefix validation and reservation safety' task5_backup_prefix_validation_case
run_case 'Task 5 TOCTOU pre-mutation rejection for parent swaps, FIFOs, symlink target swaps, and backup ancestors' task5_toctou_premutation_rejection_case
run_case 'Task 5 partial failure preservation and manual restore guidance' task5_partial_failure_and_preservation_case
run_case 'Task 5 readonly constants environment injection immunity' task5_readonly_env_injection_case
run_case 'schema 2 manifest parsing and dependency catalog validation' schema_2_manifest_parsing_case
run_case 'two prompt groups selected triggers prompt_conflict' prompt_conflict_case
run_case 'cli malformed --font, --brew, and --langs values fail' cli_invalid_options_case
run_case 'custom Homebrew formulae and casks resolve before Brewfile generation' custom_brew_resolution_case
run_case 'generated Brewfile, mise.toml, and font file content' generated_install_inputs_and_font_content_case
run_case 'selected Homebrew taps, scoped trust, deduplication, and invalid declarations' brew_tap_selection_and_validation_case
run_case 'brew bundle and mise install execution, --stow-only, and --dry-run' install_execution_and_flags_case
run_case 'initial Homebrew confirmation is skipped only with --yes' homebrew_installer_confirmation_case
run_case 'bootstrap fake brew records install git stow only for missing ones' bootstrap_fake_brew_records_missing_case
run_case 'schema 2 features manifest parsing and validation failures' features_manifest_parsing_and_validation_failures_case
run_case 'cli unknown features fail' cli_unknown_features_case
run_case 'feature copy destination conflict backup and permission mode 600' feature_copy_conflict_backup_and_mode_case
run_case 'feature hotkeys and activate settings execution' feature_hotkeys_and_activate_settings_case
run_case 'feature dry run performs no writes' feature_dry_run_performs_no_writes_case
run_case 'feature notes printed in selected locale' feature_notes_locale_case
run_case 'feature brewfile cask inclusion when feature selected' feature_brewfile_cask_inclusion_case
run_case 'custom --langs validation, deduplication, and mise generation' custom_langs_and_validation_case
run_case 'manifest preview shape violations fail' manifest_preview_shape_violations_case
font_nerd_font_manifest_case() {
  checkout="$ROOT/checkout_nerd_font"
  mkdir -p "$checkout/home" "$checkout/prompt-default"

  (
    export KAISIAN_TESTING=1
    . "$SCRIPT"
    test_home=$(make_home)
    HOME="$test_home"
    acquire_lock || exit 1
    trap 'cleanup' EXIT

    manifest_with_nerd_font() {
      printf '{"schema":2,"groups":[{"name":"home","description":{"en":"Home","zh-TW":"Home"}},{"name":"prompt-default","kind":"prompt","description":{"en":"Prompt","zh-TW":"Prompt"}}],"profiles":{"default":["home","prompt-default"]},"fonts":[{"cask":"font-blex-mono-nerd-font","family":"BlexMono NFM",%s"description":{"en":"BlexMono","zh-TW":"BlexMono"}}]}\n' "$1" > "$SANDBOX/test_manifest.json"
    }

    # Windows consumes nerd_font separately; the shared planner still emits its
    # established cask/family table for all platforms.
    manifest_with_nerd_font '"nerd_font":"IBMPlexMono",'
    plan_manifest "$SANDBOX/test_manifest.json" "$checkout" || exit 1
    test "$(cat "$SANDBOX/fonts.tsv")" = "$(printf 'font-blex-mono-nerd-font\tBlexMono NFM')" || exit 1

    manifest_with_nerd_font ''
    plan_manifest "$SANDBOX/test_manifest.json" "$checkout" || exit 1
    test "$(cat "$SANDBOX/fonts.tsv")" = "$(printf 'font-blex-mono-nerd-font\tBlexMono NFM')" || exit 1

    for bad in '"../IBMPlexMono"' '"IBM Plex"' '""' '42' '["IBMPlexMono"]' '"IBMPlexMono\n"'; do
      manifest_with_nerd_font "\"nerd_font\": $bad,"
      if out=$(plan_manifest "$SANDBOX/test_manifest.json" "$checkout" 2>&1); then
        printf 'nerd_font %s accepted\n' "$bad" >&2
        exit 1
      fi
      assert_contains "$out" "'nerd_font'" || {
        printf 'nerd_font %s failed for another reason: %s\n' "$bad" "$out" >&2
        exit 1
      }
    done

    cleanup
    trap - EXIT
    exit 0
  ) || return 1
  return 0
}

run_case 'cli --agents selection, trimming, deduplication, and validation' agents_selection_and_validation_case
run_case '--agents --dry-run and --stow-only behavior' agents_dry_run_and_stow_only_case
run_case 'only Codex gets non-interactive installation with --yes' agents_codex_noninteractive_case
run_case '--agents downloader failure, partial download non-execution, and step abort' agents_failure_handling_and_partial_download_case
run_case 'incremental update keeps active theme, local files, preferences and runtimes until explicitly changed' incremental_update_case
run_case 'prompt preferences CLI flags, no-flag preservation, partial updates, --stow-only, --dry-run, and XDG_CONFIG_HOME' prompt_preferences_cli_and_partial_update_case
run_case 'prompt preferences output path hazards and selected stow target collisions' prompt_preferences_output_path_hazards_case
run_case 'optional Windows nerd_font metadata is validated by the common planner' font_nerd_font_manifest_case
printf '%s passed; %s failed\n' "$PASS" "$FAIL"
test "$FAIL" -eq 0
