#!/bin/bash
set -u

readonly KAISIAN_VERSION='0.2.0'
readonly DEFAULT_REPOSITORY='taiansu/dotfiles'
readonly DEFAULT_DOTFILES_REF='kaisian'

LANGUAGE='en'
PHYSICAL_HOME=''
CHECKOUT_DIR=''
STATE_ROOT=''
LOCK_DIR=''
SANDBOX=''
DRY_RUN=0
ASSUME_YES=0
SELECTION_MODE='none'
SELECTION_VALUE=''
REPOSITORY="$DEFAULT_REPOSITORY"
REQUESTED_REF="$DEFAULT_DOTFILES_REF"
CANONICAL_REPO=''
RESOLVED_FETCH_REF=''
RESOLVED_COMMIT=''
EXPECTED_COMMIT_SHA=''
RECORDED_LOCK_DEV_INO=''
RECORDED_SANDBOX_DEV_INO=''
GIT_EXEC=''
STOW_EXEC=''
FZF_EXEC=''
PLUTIL_EXEC=''
BREW_EXEC=''
MISE_EXEC=''
SELECTED_FONT=''
SELECTED_BREW=''
SELECTED_LANGS=''
SELECTED_AGENTS=''
SELECTED_FEATURES=''
SELECTED_MULTILINE=''
SELECTED_SHOW_TIME=''
STOW_ONLY=0
UPDATING=0
MISE_TOOLS=''
RUN_TIMESTAMP=''
MAPPING_FILE=''
CONFLICTS_FILE=''
STOW_IGNORE_FILE=''
BACKUP_ROOT=''
CONFIRMED=0
PLATFORM=''
TMP_ROOT=''
JQ_EXEC=''

has_control_char() {
  LC_ALL=C
  case "${1-}" in
    *[[:cntrl:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

shell_quote() {
  local arg=${1-}
  local sq="'"
  local repl="'\\''"
  local escaped="${arg//$sq/$repl}"
  printf "'%s'" "$escaped"
}

append_directory_rows() {
  dir_rel=$1
  dir_seen=$2
  old_ifs=$IFS
  IFS='/'
  set -f
  set -- $dir_rel
  set +f
  IFS=$old_ifs
  prefix=''
  for component in "$@"; do
    test -n "$component" || continue
    if test -n "$prefix"; then prefix="$prefix/$component"; else prefix="$component"; fi
    target=$(normalized_relpath "$prefix") || return 1
    if ! /usr/bin/grep -F -x -q -e "$prefix" "$dir_seen" 2>/dev/null; then
      key=$(ascii_fold "$target")
      printf '%s\n' "$prefix" >> "$dir_seen" || return 1
      printf 'dir\t%s\t%s\t%s\t%s\n' "$CURRENT_PACKAGE" "$prefix" "$target" "$key" >> "$MAPPING_FILE" || return 1
    fi
  done
}
ascii_fold() {
  LC_ALL=C
  printf '%s' "$1" | /usr/bin/tr '[:upper:]' '[:lower:]'
}

normalized_relpath() {
  rel=$1
  old_ifs=$IFS
  IFS='/'
  set -f
  set -- $rel
  set +f
  IFS=$old_ifs
  out=''
  for comp in "$@"; do
    test -n "$comp" || continue
    case "$comp" in
      .|..) return 1 ;;
    esac
    has_control_char "$comp" && return 1
    case "$comp" in
      dot-*) comp=".${comp#dot-}" ;;
    esac
    case "$comp" in
      .|..) return 1 ;;
    esac
    if test -n "$out"; then out="$out/$comp"; else out="$comp"; fi
  done
  test -n "$out" || return 1
  printf '%s\n' "$out"
}

# Stow honors <package>/.stow-local-ignore; the package map must skip the same
# paths or preflight would back up files stow never touches. Only the literal
# subset is supported: `^/path$` (anchored, matched against the translated
# target) and `name` (basename). Anything else is rejected so the manifest
# author sees it rather than a silent mismatch with stow.
load_stow_local_ignore() {
  : > "$STOW_IGNORE_FILE" || return 1
  ignore_file="$1/.stow-local-ignore"
  test -e "$ignore_file" || return 0
  test -f "$ignore_file" && test ! -L "$ignore_file" || die unsupported_stow_ignore "$ignore_file"
  while IFS= read -r line || test -n "$line"; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    has_control_char "$line" && die unsupported_stow_ignore "$line"
    pat=$line
    kind='name'
    case "$pat" in
      '^/'*'$') pat=${pat#'^/'}; pat=${pat%'$'}; kind='path' ;;
      *'^'*|*'$'*|*'/'*) die unsupported_stow_ignore "$line" ;;
    esac
    # Unescape `\.`; any other regex metacharacter is unsupported.
    literal=''
    rest=$pat
    while test -n "$rest"; do
      case "$rest" in
        '\.'*) literal="$literal."; rest=${rest#'\.'} ;;
        [a-zA-Z0-9_./-]*) literal="$literal${rest%"${rest#?}"}"; rest=${rest#?} ;;
        *) die unsupported_stow_ignore "$line" ;;
      esac
    done
    test -n "$literal" || die unsupported_stow_ignore "$line"
    printf '%s\t%s\n' "$kind" "$literal" >> "$STOW_IGNORE_FILE"
  done < "$ignore_file"
}

stow_ignored() {
  target=$1
  test -s "$STOW_IGNORE_FILE" || return 1
  while IFS='	' read -r kind literal || test -n "$kind"; do
    case "$kind" in
      path)
        case "$target" in
          "$literal"|"$literal"/*) return 0 ;;
        esac
        ;;
      name)
        case "/$target/" in
          *"/$literal/"*) return 0 ;;
        esac
        ;;
    esac
  done < "$STOW_IGNORE_FILE"
  return 1
}

build_package_map() {
  test -n "$SANDBOX" && test -d "$SANDBOX" || return 1
  test -n "$CHECKOUT_DIR" && test -d "$CHECKOUT_DIR" || return 1
  MAPPING_FILE="$SANDBOX/mapping.tsv"
  STOW_IGNORE_FILE="$SANDBOX/stow-ignore.txt"
  : > "$MAPPING_FILE" || return 1
  : > "$STOW_IGNORE_FILE" || return 1
  test -f "$SANDBOX/groups.tsv" || return 1
  dir_seen="$SANDBOX/package-dirs-$$"
  : > "$dir_seen" || return 1

  while IFS='	' read -r package desc_en desc_zh || test -n "$package"; do
    test -n "$package" || continue
    is_pure_ascii "$package" || return 1
    case "$package" in */*|.|..) return 1 ;; esac
    pkg="$CHECKOUT_DIR/$package"
    test -d "$pkg" && test ! -L "$pkg" || return 1
    CURRENT_PACKAGE=$package

    # Inspect every filesystem node, not only Git-index entries.
    tree_nodes="$SANDBOX/package-tree-$$"
    /usr/bin/find -P "$pkg" -print0 > "$tree_nodes" || { /bin/rm -f "$tree_nodes"; return 1; }
    while IFS= read -r -d '' node; do
      test "$node" = "$pkg" && continue
      relnode=${node#"$pkg"/}
      is_pure_ascii "$relnode" || { /bin/rm -f "$tree_nodes"; return 1; }
      test ! -L "$node" || { /bin/rm -f "$tree_nodes"; return 1; }
      case "$relnode" in */.git|.git/*|.git) /bin/rm -f "$tree_nodes"; return 1 ;; esac
      if test -d "$node"; then
        child=$(/usr/bin/find -P "$node" -mindepth 1 -maxdepth 1 -print -quit)
        test -n "$child" || { /bin/rm -f "$tree_nodes"; return 1; }
      fi
    done < "$tree_nodes"
    /bin/rm -f "$tree_nodes"

    # Git's NUL-delimited status is the authoritative check for untracked,
    # ignored, modified, deleted, and renamed payload entries.
    status_file="$SANDBOX/package-status-$$"
    run_git -C "$CHECKOUT_DIR" status --porcelain=v1 --untracked-files=all \
      --ignored=matching --ignore-submodules=none -z -- "$package" > "$status_file" 2>/dev/null || {
      /bin/rm -f "$status_file"
      return 1
    }
    test ! -s "$status_file" || {
      /bin/rm -f "$status_file"
      return 1
    }
    /bin/rm -f "$status_file"

    entries="$SANDBOX/package-index-$$"
    : > "$entries" || return 1
    run_git -C "$CHECKOUT_DIR" ls-files --stage -z -- "$package" > "$entries" 2>/dev/null || {
      /bin/rm -f "$entries"
      return 1
    }
    load_stow_local_ignore "$pkg"
    package_count=0
    while IFS= read -r -d '' entry; do
      meta=${entry%%	*}
      rel=${entry#*	}
      case "$rel" in
        "$package"/.stow-local-ignore) continue ;;
      esac
      mode=${meta%% *}
      case "$mode" in
        100644|100755) ;;
        120000|160000) /bin/rm -f "$entries"; return 1 ;;
        *) /bin/rm -f "$entries"; return 1 ;;
      esac
      test -n "$rel" || { /bin/rm -f "$entries"; return 1; }
      case "$rel" in
        "$package"/*) rel=${rel#"$package"/} ;;
        *) /bin/rm -f "$entries"; return 1 ;;
      esac
      target=$(normalized_relpath "$rel") || { /bin/rm -f "$entries"; return 1; }
      stow_ignored "$target" && continue
      file_target=$target
      is_pure_ascii "$rel" || { /bin/rm -f "$entries"; return 1; }
      # Dotfiles must use the explicit dot- encoding; a decoded traversal
      # component (dot-. or dot-..) is never accepted.
      old_ifs=$IFS
      IFS='/'
      set -f
      set -- $rel
      set +f
      IFS=$old_ifs
      for comp in "$@"; do
        test -n "$comp" || continue
        case "$comp" in
          .*) /bin/rm -f "$entries"; return 1 ;;
          dot-.) /bin/rm -f "$entries"; return 1 ;;
          dot-..) /bin/rm -f "$entries"; return 1 ;;
        esac
      done
      source="$CHECKOUT_DIR/$package/$rel"
      test -f "$source" && test ! -L "$source" || {
        /bin/rm -f "$entries"
        return 1
      }
      case "$rel" in
        */*) append_directory_rows "${rel%/*}" "$dir_seen" || {
          /bin/rm -f "$entries" "$dir_seen"
          return 1
        } ;;
      esac
      target=$file_target
      key=$(ascii_fold "$target")
      printf 'file\t%s\t%s\t%s\t%s\n' "$package" "$rel" "$target" "$key" >> "$MAPPING_FILE" || {
        /bin/rm -f "$entries" "$dir_seen"
        return 1
      }
      package_count=$((package_count + 1))
    done < "$entries"
    test "$package_count" -gt 0 || return 1
  done < "$SANDBOX/groups.tsv"
  /bin/rm -f "$dir_seen"
  return 0
}

# Infer the installed groups from Stow links, including installs predating
# incremental updates. A checkout alone may be the result of a dry run.
select_installed_groups() {
  local typ pkg src target folded dst active='' conflicts='' selected=''
  while IFS='	' read -r typ pkg src target folded; do
    test "$typ" = file || continue
    dst="$PHYSICAL_HOME/$target"
    if test -L "$dst" && test "$dst" -ef "$CHECKOUT_DIR/$pkg/$src"; then
      case " $active " in *" $pkg "*) ;; *) active="$active $pkg" ;; esac
    elif test -e "$dst" || test -L "$dst"; then
      conflicts="$conflicts $pkg"
    fi
  done < "$MAPPING_FILE"
  test -n "$active" || return 0
  UPDATING=1
  case "$SELECTION_MODE" in
    prompt)
      # The planner already validated the theme. Don't add unrelated default
      # groups to a custom installation just to switch the prompt.
      printf '%s\n' "$SELECTION_VALUE" > "$SANDBOX/selected.txt" || die invalid_targets
      ;;
    none)
      # Stow operates on whole packages. Existing links still follow the Git
      # update; don't take back a file the user replaced with a personal copy.
      for pkg in $active; do
        case " $conflicts " in
          *" $pkg "*) printf '%s\n' "$(message keep_local_group "$pkg")" >&2 ;;
          *) selected="$selected $pkg" ;;
        esac
      done
      : > "$SANDBOX/selected.txt" || die invalid_targets
      for pkg in $selected; do
        printf '%s\n' "$pkg" >> "$SANDBOX/selected.txt" || die invalid_targets
      done
      ;;
  esac
}

validate_typed_tree() {
  test -f "$MAPPING_FILE" || return 1
  rows="$SANDBOX/typed-tree-$$"
  : > "$rows" || return 1
  selected_pkgs=''
  if test -f "$SANDBOX/selected.txt"; then
    selected_pkgs=$(/usr/bin/tr '\n' ' ' < "$SANDBOX/selected.txt")
  fi
  while IFS='	' read -r typ pkg src target folded extra || test -n "$typ"; do
    case "$typ" in dir|file) ;; *) /bin/rm -f "$rows"; return 1 ;; esac
    test -n "$pkg" && test -n "$src" && test -n "$target" && test -n "$folded" || {
      /bin/rm -f "$rows"
      return 1
    }
    test -z "$extra" || { /bin/rm -f "$rows"; return 1; }
    is_pure_ascii "$pkg" && is_pure_ascii "$src" && is_pure_ascii "$target" || {
      /bin/rm -f "$rows"
      return 1
    }
    expected_target=$(normalized_relpath "$src") || { /bin/rm -f "$rows"; return 1; }
    test "$target" = "$expected_target" || { /bin/rm -f "$rows"; return 1; }
    expected_folded=$(ascii_fold "$target")
    test "$folded" = "$expected_folded" || { /bin/rm -f "$rows"; return 1; }
    # Only selected packages compete for a target: unselected groups (say, the
    # other prompt-* layouts) may map the same file without conflict.
    if test -n "$selected_pkgs" || test "$UPDATING" -eq 1; then
      case " $selected_pkgs " in
        *" $pkg "*) ;;
        *) continue ;;
      esac
    fi
    while IFS='	' read -r oldtyp oldtarget oldfolded || test -n "$oldtarget"; do
      test -n "$oldtarget" || continue
      if test "$folded" = "$oldfolded"; then
        test "$typ" = dir && test "$oldtyp" = dir || { /bin/rm -f "$rows"; return 1; }
      elif test "$typ" = file && test "$oldtyp" = file; then
        case "$folded/" in "$oldfolded/"*) /bin/rm -f "$rows"; return 1 ;; esac
        case "$oldfolded/" in "$folded/"*) /bin/rm -f "$rows"; return 1 ;; esac
      fi
    done < "$rows"
    printf '%s\t%s\t%s\n' "$typ" "$target" "$folded" >> "$rows" || {
      /bin/rm -f "$rows"
      return 1
    }
  done < "$MAPPING_FILE"
  test -s "$rows" || { test "$UPDATING" -eq 1 && test -z "$selected_pkgs"; }
  result=$?
  /bin/rm -f "$rows"
  return "$result"
}

paths_overlap() {
  test "$1" = "$2" && return 0
  test "$1" = '/' && return 0
  test "$2" = '/' && return 0
  case "$1/" in "$2/"*) return 0 ;; esac
  case "$2/" in "$1/"*) return 0 ;; esac
  return 1
}

physical_parent_safe() {
  target_path=$1
  case "$target_path" in
    "$PHYSICAL_HOME"/*) ;;
    *) return 1 ;;
  esac
  parent=${target_path%/*}
  while test "$parent" != "$PHYSICAL_HOME" && test "$parent" != '/'; do
    if test -L "$parent"; then return 1; fi
    if test -e "$parent" && test ! -d "$parent"; then return 1; fi
    parent=${parent%/*}
    test -n "$parent" || parent='/'
  done
  test "$parent" = "$PHYSICAL_HOME" || return 1
  return 0
}

nearest_existing() {
  p=$1
  while test ! -e "$p" && test ! -L "$p"; do
    p=${p%/*}
    test -n "$p" || p='/'
    test "$p" != '/' || break
  done
  printf '%s\n' "$p"
}

is_ubuntu_os_release() {
  local osrelease_file=${1:-/etc/os-release} osrelease_line os_id=''
  test -r "$osrelease_file" || return 1
  while IFS= read -r osrelease_line || test -n "$osrelease_line"; do
    case "$osrelease_line" in ID=*) os_id=${osrelease_line#ID=} ;; esac
  done < "$osrelease_file"
  case "$os_id" in ubuntu|\"ubuntu\"|\'ubuntu\') return 0 ;; *) return 1 ;; esac
}

# Sets PLATFORM to macos or ubuntu; any other system is unsupported.
detect_platform() {
  test -z "$PLATFORM" || return 0
  os_name=$(/usr/bin/uname -s 2>/dev/null) || die unsupported_os
  case "$os_name" in
    Darwin)
      PLATFORM='macos'
      TMP_ROOT='/private/tmp'
      ;;
    Linux)
      is_ubuntu_os_release /etc/os-release || die unsupported_os
      PLATFORM='ubuntu'
      TMP_ROOT='/tmp'
      ;;
    *) die unsupported_os ;;
  esac
}

# Prints one file attribute without following symlinks. BSD and GNU stat spell
# the formats differently; values are only compared within one platform.
stat_field() {
  sf_field=$1
  sf_path=$2
  if test "$PLATFORM" = 'ubuntu'; then
    case "$sf_field" in
      dev) sf_format='%d' ;;
      ino) sf_format='%i' ;;
      type) sf_format='%F' ;;
      mode) sf_format='%f' ;;
      uid) sf_format='%u' ;;
      devino) sf_format='%d %i' ;;
      *) return 2 ;;
    esac
    /usr/bin/stat -c "$sf_format" -- "$sf_path" 2>/dev/null
  else
    case "$sf_field" in
      dev) sf_format='%d' ;;
      ino) sf_format='%i' ;;
      type) sf_format='%HT' ;;
      mode) sf_format='%p' ;;
      uid) sf_format='%u' ;;
      devino) sf_format='%d %i' ;;
      *) return 2 ;;
    esac
    /usr/bin/stat -f "$sf_format" "$sf_path" 2>/dev/null
  fi
}

stat_dev() {
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_STAT_EXEC-}"; then
    "$KAISIAN_STAT_EXEC" -f '%d' "$1" 2>/dev/null
  else
    stat_field dev "$1"
  fi
}

prompt_prefs_requested() {
  test -n "${SELECTED_MULTILINE-}" || test -n "${SELECTED_SHOW_TIME-}"
}

resolve_prompt_prefs_path() {
  local base_home="${PHYSICAL_HOME:-${HOME-}}"
  local raw_cfg_root=''
  local old_ifs=''
  local seg=''

  test -n "$base_home" || return 1
  has_control_char "$base_home" && return 1
  case "$base_home" in
    /*) ;;
    *) return 1 ;;
  esac

  if test -n "${XDG_CONFIG_HOME+x}" && test -n "$XDG_CONFIG_HOME"; then
    has_control_char "$XDG_CONFIG_HOME" && return 1
    case "$XDG_CONFIG_HOME" in
      /*) raw_cfg_root="$XDG_CONFIG_HOME" ;;
      *) return 1 ;;
    esac
    while test "$raw_cfg_root" != '/' && case "$raw_cfg_root" in */) true ;; *) false ;; esac; do
      raw_cfg_root=${raw_cfg_root%/}
    done
    test -n "$raw_cfg_root" && test "$raw_cfg_root" != '/' || return 1
    case "$raw_cfg_root" in
      *//*) return 1 ;;
    esac
    old_ifs=$IFS
    IFS='/'
    set -f
    # shellcheck disable=SC2086
    set -- $raw_cfg_root
    set +f
    IFS=$old_ifs
    for seg in "$@"; do
      test -n "$seg" || continue
      case "$seg" in
        .|..) return 1 ;;
      esac
    done
  else
    raw_cfg_root="${base_home%/}/.config"
  fi

  printf '%s/zsh/kaisian-prompt.zsh\n' "$raw_cfg_root"
}

validate_prompt_prefs_target() {
  local prefs_file=$1
  local guard_checkout=${2-}
  local guard_state=${3-}
  local guard_lock=${4-}
  local guard_sandbox=${5-}
  local guard_backup=${6-}
  local prefs_dir=''
  local p_curr=''
  local canon_prefs=''
  local canon_dir=''
  local guard=''

  test -n "$prefs_file" || return 1
  has_control_char "$prefs_file" && return 1
  case "$prefs_file" in
    /*) ;;
    *) return 1 ;;
  esac

  prefs_dir=${prefs_file%/*}
  test -n "$prefs_dir" && test "$prefs_dir" != '/' || return 1

  p_curr="$prefs_dir"
  while test "$p_curr" != '/' && test -n "$p_curr"; do
    if test -L "$p_curr"; then return 1; fi
    if test -e "$p_curr" && test ! -d "$p_curr"; then return 1; fi
    p_curr=${p_curr%/*}
    test -n "$p_curr" || p_curr='/'
  done

  if test -L "$prefs_file"; then
    return 1
  fi
  if test -e "$prefs_file"; then
    test -f "$prefs_file" && test -r "$prefs_file" || return 1
  fi

  canon_prefs=$(canonicalize_path "$prefs_file") || return 1
  has_control_char "$canon_prefs" && return 1
  canon_dir=$(canonicalize_path "$prefs_dir") || return 1
  has_control_char "$canon_dir" && return 1

  for guard in "$guard_checkout" "$guard_state" "$guard_lock" "$guard_sandbox" "$guard_backup"; do
    test -n "$guard" || continue
    paths_overlap "$canon_prefs" "$guard" && return 1
    case "$guard/" in "$canon_dir/"*) return 1 ;; esac
  done

  return 0
}

validate_prompt_prefs_early() {
  local prefs_file=''
  local canon_checkout=''
  local canon_state=''
  local canon_lock=''
  local canon_sandbox=''

  prefs_file=$(resolve_prompt_prefs_path) || return 1
  if test -n "$CHECKOUT_DIR"; then
    canon_checkout=$(canonicalize_path "$CHECKOUT_DIR") || return 1
  fi
  if test -n "$STATE_ROOT"; then
    canon_state=$(canonicalize_path "$STATE_ROOT") || return 1
  fi
  if test -n "$LOCK_DIR"; then
    canon_lock=$(canonicalize_path "$LOCK_DIR") || return 1
  fi
  if test -n "$SANDBOX"; then
    canon_sandbox=$(canonicalize_path "$SANDBOX") || return 1
  fi
  validate_prompt_prefs_target "$prefs_file" "$canon_checkout" "$canon_state" "$canon_lock" "$canon_sandbox" '' || return 1
  return 0
}

preflight_targets() {
  has_control_char "${PHYSICAL_HOME-}" && return 1
  has_control_char "${HOME-}" && return 1
  has_control_char "${XDG_STATE_HOME-}" && return 1
  has_control_char "${STATE_ROOT-}" && return 1
  has_control_char "${CHECKOUT_DIR-}" && return 1
  has_control_char "${LOCK_DIR-}" && return 1
  has_control_char "${SANDBOX-}" && return 1

  : "${PHYSICAL_HOME:=${HOME-}}"
  test -n "$PHYSICAL_HOME" && test "${PHYSICAL_HOME#/}" != "$PHYSICAL_HOME" || return 1
  test -d "$PHYSICAL_HOME" && test ! -L "$PHYSICAL_HOME" || return 1
  PHYSICAL_HOME=$(canonicalize_path "$PHYSICAL_HOME") || return 1
  if test -n "${XDG_STATE_HOME+x}" && test -n "$XDG_STATE_HOME"; then
    case "$XDG_STATE_HOME" in
      /*) raw_state_root="$XDG_STATE_HOME/kaisian" ;;
      *) return 1 ;;
    esac
  elif test -z "$STATE_ROOT"; then
    raw_state_root="$PHYSICAL_HOME/.local/state/kaisian"
  else
    raw_state_root="$STATE_ROOT"
  fi
  case "$raw_state_root" in
    /*) ;;
    *) return 1 ;;
  esac
  has_control_char "$raw_state_root" && return 1

  # Walk every raw absolute existing component before canonicalize
  sr_curr="$raw_state_root"
  while test "$sr_curr" != '/' && test -n "$sr_curr"; do
    if test -L "$sr_curr"; then return 1; fi
    if test -e "$sr_curr" && test ! -d "$sr_curr"; then return 1; fi
    sr_curr=${sr_curr%/*}
    test -n "$sr_curr" || sr_curr='/'
  done

  STATE_ROOT=$(canonicalize_path "$raw_state_root") || return 1
  has_control_char "$STATE_ROOT" && return 1
  backup_base="$STATE_ROOT/backups"

  # Compute unique non-reserved timestamped candidate BACKUP_ROOT
  n=0
  while :; do
    if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TEST_TIME-}"; then
      utc_ts="$KAISIAN_TEST_TIME"
    else
      utc_ts=$(/bin/date -u '+%Y%m%dT%H%M%SZ')
    fi
    BACKUP_ROOT="$backup_base/$utc_ts-$$"
    test "$n" -eq 0 || BACKUP_ROOT="$BACKUP_ROOT-$n"
    test ! -e "$BACKUP_ROOT" && test ! -L "$BACKUP_ROOT" && break
    n=$((n + 1))
  done
  b_curr="$backup_base"
  while test "$b_curr" != '/' && test "$b_curr" != "$STATE_ROOT"; do
    if test -L "$b_curr"; then return 1; fi
    if test -e "$b_curr" && test ! -d "$b_curr"; then return 1; fi
    b_curr=${b_curr%/*}
    test -n "$b_curr" || b_curr='/'
  done

  canon_checkout=''
  if test -n "$CHECKOUT_DIR"; then
    canon_checkout=$(canonicalize_path "$CHECKOUT_DIR") || return 1
  fi
  canon_lock=''
  if test -n "$LOCK_DIR"; then
    canon_lock=$(canonicalize_path "$LOCK_DIR") || return 1
  fi
  canon_sandbox=''
  if test -n "$SANDBOX"; then
    canon_sandbox=$(canonicalize_path "$SANDBOX") || return 1
  fi

  if test -n "$canon_checkout" && test -n "$STATE_ROOT"; then
    paths_overlap "$canon_checkout" "$STATE_ROOT" && return 1
  fi
  if test -n "$canon_checkout" && test -n "$canon_lock"; then
    paths_overlap "$canon_checkout" "$canon_lock" && return 1
  fi
  if test -n "$canon_checkout" && test -n "$canon_sandbox"; then
    paths_overlap "$canon_checkout" "$canon_sandbox" && return 1
  fi
  if test -n "$STATE_ROOT" && test -n "$canon_lock"; then
    paths_overlap "$STATE_ROOT" "$canon_lock" && return 1
  fi
  if test -n "$STATE_ROOT" && test -n "$canon_sandbox"; then
    paths_overlap "$STATE_ROOT" "$canon_sandbox" && return 1
  fi
  prompt_prefs_file=''
  folded_prompt_prefs=''
  if prompt_prefs_requested; then
    case "${SELECTED_MULTILINE-}" in
      ''|true|false) ;;
      *) return 1 ;;
    esac
    case "${SELECTED_SHOW_TIME-}" in
      ''|true|false) ;;
      *) return 1 ;;
    esac
    prompt_prefs_file=$(resolve_prompt_prefs_path) || return 1
    validate_prompt_prefs_target "$prompt_prefs_file" "$canon_checkout" "$STATE_ROOT" "$canon_lock" "$canon_sandbox" "$BACKUP_ROOT" || return 1
    folded_prompt_prefs=$(ascii_fold "$prompt_prefs_file")
    if test -n "${SELECTED_FONT-}"; then
      paths_overlap "$folded_prompt_prefs" "$(ascii_fold "$PHYSICAL_HOME/.config/ghostty/kaisian.conf")" && return 1
    fi
  fi


  test -n "$SANDBOX" && test -d "$SANDBOX" || return 1
  MAPPING_FILE="$SANDBOX/mapping.tsv"
  test -f "$MAPPING_FILE" || return 1
  test -f "$SANDBOX/selected.txt" || return 1

  CONFLICTS_FILE="$SANDBOX/conflicts.tsv"
  : > "$CONFLICTS_FILE" || return 1
  IDENTITIES_FILE="$SANDBOX/conflicts_identities.tsv"
  : > "$IDENTITIES_FILE" || return 1

  while IFS='	' read -r typ pkg src target folded extra || test -n "$typ"; do
    test -n "$typ" || continue
    /usr/bin/grep -F -x -q -e "$pkg" "$SANDBOX/selected.txt" || continue

    dst="$PHYSICAL_HOME/$target"
    case "$dst" in
      "$PHYSICAL_HOME"/*) ;;
      *) return 1 ;;
    esac

    for guard in "$canon_checkout" "$STATE_ROOT" "$canon_lock" "$canon_sandbox" "$BACKUP_ROOT"; do
      test -n "$guard" || continue
      if test "$typ" = 'dir'; then
        # With --no-folding a directory row is only ever a real directory, so it
        # may be an ancestor of the state/lock/backup roots (~/.local above
        # ~/.local/state/kaisian); it must not be one of them or live inside one.
        case "$dst/" in "$guard/"*) return 1 ;; esac
      else
        paths_overlap "$dst" "$guard" && return 1
      fi
    done

    if test "$typ" = 'dir'; then
      physical_parent_safe "$dst" || return 1
      if test -L "$dst"; then
        return 1
      fi
      if test -e "$dst" && test ! -d "$dst"; then
        return 1
      fi
      if test -n "$folded_prompt_prefs"; then
        folded_dst=$(ascii_fold "$dst")
        case "$folded_dst/" in "$folded_prompt_prefs/"*) return 1 ;; esac
      fi
      continue
    fi

    test "$typ" = 'file' || return 1
    source="$CHECKOUT_DIR/$pkg/$src"

    physical_parent_safe "$dst" || return 1

    if test -n "$folded_prompt_prefs"; then
      folded_dst=$(ascii_fold "$dst")
      paths_overlap "$folded_dst" "$folded_prompt_prefs" && return 1
    fi

    if test ! -e "$dst" && test ! -L "$dst"; then
      continue
    fi

    if test -e "$dst" && test ! -L "$dst" && test ! -f "$dst" && test ! -d "$dst"; then
      return 1
    fi

    is_exact_leaf=0
    if test -L "$dst"; then
      if test -e "$dst" && test "$dst" -ef "$source"; then
        is_exact_leaf=1
      fi
    fi

    if test "$is_exact_leaf" -eq 1; then
      continue
    fi

    backup="$BACKUP_ROOT/files/$target"

    # Validate that every existing ancestor of backup destination is safe (no symlink, real dir)
    bk_ancestor_check="$backup"
    while test "$bk_ancestor_check" != '/' && test -n "$bk_ancestor_check"; do
      if test -L "$bk_ancestor_check"; then return 1; fi
      if test -e "$bk_ancestor_check" && test ! -d "$bk_ancestor_check"; then return 1; fi
      bk_ancestor_check=${bk_ancestor_check%/*}
      test -n "$bk_ancestor_check" || bk_ancestor_check='/'
    done

    dst_dev=$(stat_dev "$dst") || return 1
    test -n "$dst_dev" || return 1
    backup_ancestor=$(nearest_existing "$backup")
    backup_dev=$(stat_dev "$backup_ancestor") || return 1
    test -n "$backup_dev" || return 1
    test "$dst_dev" = "$backup_dev" || return 1

    printf '%s\t%s\n' "$dst" "$backup" >> "$CONFLICTS_FILE" || return 1
    dst_ino=$(stat_field ino "$dst") || return 1
    test -n "$dst_ino" || return 1
    has_control_char "$dst_ino" && return 1
    dst_type=$(stat_field type "$dst") || return 1
    test -n "$dst_type" || return 1
    has_control_char "$dst_type" && return 1
    dst_mode=$(stat_field mode "$dst") || return 1
    test -n "$dst_mode" || return 1
    has_control_char "$dst_mode" && return 1
    printf '%s\t%s\t%s\t%s\t%s\n' "$dst" "$dst_dev" "$dst_ino" "$dst_type" "$dst_mode" >> "$IDENTITIES_FILE" || return 1
  done < "$MAPPING_FILE"

  if test -f "$SANDBOX/selected_features.txt" && test -f "$SANDBOX/feature_copy.tsv"; then
    while IFS= read -r sel_feat || test -n "$sel_feat"; do
      test -n "$sel_feat" || continue
      while IFS='	' read -r c_feat c_from c_to || test -n "$c_feat"; do
        test "$c_feat" = "$sel_feat" || continue
        test -n "$c_to" || continue

        dst="$PHYSICAL_HOME/$c_to"
        case "$dst" in
          "$PHYSICAL_HOME"/*) ;;
          *) return 1 ;;
        esac

        for guard in "$canon_checkout" "$STATE_ROOT" "$canon_lock" "$canon_sandbox" "$BACKUP_ROOT"; do
          test -n "$guard" || continue
          paths_overlap "$dst" "$guard" && return 1
        done

        physical_parent_safe "$dst" || return 1

        if test -n "$folded_prompt_prefs"; then
          folded_dst=$(ascii_fold "$dst")
          paths_overlap "$folded_dst" "$folded_prompt_prefs" && return 1
        fi

        if test ! -e "$dst" && test ! -L "$dst"; then
          continue
        fi

        if test -e "$dst" && test ! -L "$dst" && test ! -f "$dst" && test ! -d "$dst"; then
          return 1
        fi

        if test -f "$dst" && test ! -L "$dst" && /usr/bin/cmp -s "$CHECKOUT_DIR/$c_from" "$dst"; then
          continue
        fi
        backup="$BACKUP_ROOT/files/$c_to"

        bk_ancestor_check="$backup"
        while test "$bk_ancestor_check" != '/' && test -n "$bk_ancestor_check"; do
          if test -L "$bk_ancestor_check"; then return 1; fi
          if test -e "$bk_ancestor_check" && test ! -d "$bk_ancestor_check"; then return 1; fi
          bk_ancestor_check=${bk_ancestor_check%/*}
          test -n "$bk_ancestor_check" || bk_ancestor_check='/'
        done

        dst_dev=$(stat_dev "$dst") || return 1
        test -n "$dst_dev" || return 1
        backup_ancestor=$(nearest_existing "$backup")
        backup_dev=$(stat_dev "$backup_ancestor") || return 1
        test -n "$backup_dev" || return 1
        test "$dst_dev" = "$backup_dev" || return 1

        if ! /usr/bin/grep -F -e "$(printf '%s\t' "$dst")" "$CONFLICTS_FILE" 2>/dev/null; then
          printf '%s\t%s\n' "$dst" "$backup" >> "$CONFLICTS_FILE" || return 1
          dst_ino=$(stat_field ino "$dst") || return 1
          test -n "$dst_ino" || return 1
          has_control_char "$dst_ino" && return 1
          dst_type=$(stat_field type "$dst") || return 1
          test -n "$dst_type" || return 1
          has_control_char "$dst_type" && return 1
          dst_mode=$(stat_field mode "$dst") || return 1
          test -n "$dst_mode" || return 1
          has_control_char "$dst_mode" && return 1
          printf '%s\t%s\t%s\t%s\t%s\n' "$dst" "$dst_dev" "$dst_ino" "$dst_type" "$dst_mode" >> "$IDENTITIES_FILE" || return 1
        fi
      done < "$SANDBOX/feature_copy.tsv"
    done < "$SANDBOX/selected_features.txt"
  fi
  return 0
}

run_mv() {
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_MV_EXEC-}"; then
    "$KAISIAN_MV_EXEC" "$@"
  else
    /bin/mv "$@"
  fi
}

prompt_tty() {
  if test "${KAISIAN_TESTING-0}" = '1'; then
    if test -n "${KAISIAN_TESTING_PROMPT_FAIL-}"; then
      return 1
    fi
    if test "${KAISIAN_TESTING_TTY-}" = '1'; then
      if test -n "${KAISIAN_TESTING_PROMPT_TRACE_LOG-}"; then
        printf 'PROMPT_REACHED\n' >> "$KAISIAN_TESTING_PROMPT_TRACE_LOG"
      fi
      return 0
    fi
  fi
  printf '%s ' 'Proceed? [y/N]' > /dev/tty
}

read_tty() {
  if test "${KAISIAN_TESTING-0}" = '1'; then
    if test -n "${KAISIAN_TESTING_READ_FAIL-}"; then
      return 1
    fi
    if test -n "${KAISIAN_TESTING_ANSWER+x}"; then
      answer="$KAISIAN_TESTING_ANSWER"
      return 0
    fi
    if test "${KAISIAN_TESTING_TTY-}" = '1'; then
      return 1
    fi
  fi
  IFS= read -r answer < /dev/tty
}

confirm_conflicts() {
  test -f "$CONFLICTS_FILE" || return 1
  if test ! -s "$CONFLICTS_FILE"; then
    CONFIRMED=1
    return 0
  fi
  while IFS='	' read -r source backup extra || test -n "$source"; do
    test -n "$source" || continue
    printf 'Move %s to %s\n' "$source" "$backup"
  done < "$CONFLICTS_FILE"
  if test "$DRY_RUN" -eq 1; then
    # Nothing downstream mutates under --dry-run; keep going so the whole plan
    # (stow, font, features, brew, mise, agents) is shown, not just the backups.
    CONFIRMED=1
    return 0
  fi
  if test "$ASSUME_YES" -eq 1; then
    CONFIRMED=1
    return 0
  fi
  if test "${KAISIAN_TESTING-0}" = '1' && test "${KAISIAN_TESTING_TTY-}" = '0'; then
    err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
    msg=$(message no_tty 2>/dev/null) || msg='A controlling terminal is required.'
    printf '%s: %s\n' "$err_pfx" "$msg" >&2
    CONFIRMED=0
    return 1
  elif test "${KAISIAN_TESTING-0}" != '1' || test "${KAISIAN_TESTING_TTY-}" != '1'; then
    if ! ( : < /dev/tty && : > /dev/tty ) 2>/dev/null; then
      err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
      msg=$(message no_tty 2>/dev/null) || msg='A controlling terminal is required.'
      printf '%s: %s\n' "$err_pfx" "$msg" >&2
      CONFIRMED=0
      return 1
    fi
  fi
  if ! prompt_tty 2>/dev/null; then
    err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
    msg=$(message no_tty 2>/dev/null) || msg='A controlling terminal is required.'
    printf '%s: %s\n' "$err_pfx" "$msg" >&2
    CONFIRMED=0
    return 1
  fi
  if ! read_tty; then
    err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
    msg=$(message no_tty 2>/dev/null) || msg='A controlling terminal is required.'
    printf '%s: %s\n' "$err_pfx" "$msg" >&2
    CONFIRMED=0
    return 1
  fi
  case "$answer" in
    y|Y|yes|YES)
      CONFIRMED=1
      return 0
      ;;
    *)
      CONFIRMED=0
      return 0
      ;;
  esac
}

revalidate_conflict() {
  local target_src=$1
  local target_bk=$2
  local match_count=0
  local row_src row_dev row_ino row_type row_mode extra_id
  local cur_dev cur_ino cur_type cur_mode bk_ancestor bk_dev

  # Re-run physical_parent_safe on source
  physical_parent_safe "$target_src" || return 1

  # Source must exist (regular, directory, or symlink)
  if test ! -e "$target_src" && test ! -L "$target_src"; then
    return 1
  fi
  if test -e "$target_src" && test ! -L "$target_src" && test ! -f "$target_src" && test ! -d "$target_src"; then
    return 1
  fi

  # Find matching row in $IDENTITIES_FILE using pure literal comparison
  while IFS='	' read -r row_src row_dev row_ino row_type row_mode extra_id || test -n "$row_src"; do
    test -n "$row_src" || return 1
    test -n "$row_dev" || return 1
    test -n "$row_ino" || return 1
    test -n "$row_type" || return 1
    test -n "$row_mode" || return 1
    test -z "$extra_id" || return 1
    if test "$row_src" = "$target_src"; then
      match_count=$((match_count + 1))
      test "$match_count" -eq 1 || return 1 # reject duplicates

      cur_dev=$(stat_dev "$target_src") || return 1
      test -n "$cur_dev" || return 1
      test "$cur_dev" = "$row_dev" || return 1

      cur_ino=$(stat_field ino "$target_src") || return 1
      test "$cur_ino" = "$row_ino" || return 1

      cur_type=$(stat_field type "$target_src") || return 1
      test "$cur_type" = "$row_type" || return 1

      cur_mode=$(stat_field mode "$target_src") || return 1
      test "$cur_mode" = "$row_mode" || return 1
    fi
  done < "$IDENTITIES_FILE"

  test "$match_count" -eq 1 || return 1

  # Re-check source device against nearest destination ancestor device
  bk_ancestor=$(nearest_existing "$target_bk")
  bk_dev=$(stat_dev "$bk_ancestor") || return 1
  test -n "$bk_dev" || return 1
  test "$cur_dev" = "$bk_dev" || return 1

  return 0
}

record_backup_tree_identities() {
  local identity_file=$1
  local path canon dev ino
  : > "$identity_file" || return 1
  for path in "$STATE_ROOT" "$backup_base" "$BACKUP_ROOT" "$BACKUP_ROOT/files"; do
    test -d "$path" && test ! -L "$path" || return 1
    canon=$(canonicalize_path "$path") || return 1
    dev=$(stat_dev "$path") || return 1
    ino=$(stat_field ino "$path") || return 1
    test -n "$canon" && test -n "$dev" && test -n "$ino" || return 1
    has_control_char "$path" && return 1
    has_control_char "$canon" && return 1
    printf '%s\t%s\t%s\t%s\n' "$path" "$canon" "$dev" "$ino" >> "$identity_file" || return 1
  done
  test "$(/usr/bin/wc -l < "$identity_file" | /usr/bin/tr -d ' ')" = '4'
}

verify_backup_tree_identities() {
  local identity_file=$1
  local path canon dev ino extra current_canon current_dev current_ino count=0
  test -f "$identity_file" && test -s "$identity_file" || return 1
  while IFS='	' read -r path canon dev ino extra || test -n "$path"; do
    test -n "$path" && test -n "$canon" && test -n "$dev" && test -n "$ino" || return 1
    test -z "$extra" || return 1
    test -d "$path" && test ! -L "$path" || return 1
    current_canon=$(canonicalize_path "$path") || return 1
    current_dev=$(stat_dev "$path") || return 1
    current_ino=$(stat_field ino "$path") || return 1
    test "$current_canon" = "$canon" || return 1
    test "$current_dev" = "$dev" || return 1
    test "$current_ino" = "$ino" || return 1
    count=$((count + 1))
  done < "$identity_file"
  test "$count" -eq 4
}

emit_restore_guidance() {
  local err_pfx bk_root_msg q_dest q_src restore_msg s b
  err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
  bk_root_msg=$(message backup_root "$BACKUP_ROOT" 2>/dev/null) || bk_root_msg="Backup root: $BACKUP_ROOT"
  printf '%s: %s\n' "$err_pfx" "$bk_root_msg" >&2

  while IFS='	' read -r s b extra || test -n "$s"; do
    test -n "$s" || continue
    if (test ! -e "$s" && test ! -L "$s") && (test -e "$b" || test -L "$b"); then
      q_dest=$(shell_quote "$b")
      q_src=$(shell_quote "$s")
      restore_msg=$(message manual_restore "$q_dest" "$q_src" 2>/dev/null) || restore_msg="Restore manually with: mv $q_dest $q_src"
      printf '%s: %s\n' "$err_pfx" "$restore_msg" >&2
    fi
  done < "$CONFLICTS_FILE"
}

move_conflicts() {
  test "$DRY_RUN" -eq 0 || return 0
  test -f "$CONFLICTS_FILE" || return 1
  test ! -s "$CONFLICTS_FILE" && return 0
  test -n "${BACKUP_ROOT-}" || return 1
  has_control_char "$BACKUP_ROOT" && return 1
  case "$BACKUP_ROOT" in
    /*) ;;
    *) return 1 ;;
  esac

  test -n "$SANDBOX" && test -d "$SANDBOX" || return 1
  completed_file="$SANDBOX/completed_moves.tsv"
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TESTING_TRACKING_CREATE_FAIL-}"; then
    return 1
  fi
  : > "$completed_file" || return 1

  backup_base=${BACKUP_ROOT%/*}
  test -n "$backup_base" || return 1

  IDENTITIES_FILE="$SANDBOX/conflicts_identities.tsv"
  test -f "$IDENTITIES_FILE" && test -s "$IDENTITIES_FILE" || return 1

  conflicts_cnt=$(/usr/bin/wc -l < "$CONFLICTS_FILE" | /usr/bin/tr -d ' ')
  identities_cnt=$(/usr/bin/wc -l < "$IDENTITIES_FILE" | /usr/bin/tr -d ' ')
  test "$conflicts_cnt" = "$identities_cnt" || return 1

  # Pass 1: Validate EVERY row without any filesystem mutation
  while IFS='	' read -r source backup extra || test -n "$source"; do
    test -n "$source" || return 1
    test -n "$backup" || return 1
    test -z "$extra" || return 1
    has_control_char "$source" && return 1
    has_control_char "$backup" && return 1
    case "$source" in
      "$PHYSICAL_HOME"/*) ;;
      *) return 1 ;;
    esac
    case "$backup" in
      "$BACKUP_ROOT/files"/*) ;;
      *) return 1 ;;
    esac

    rel_src=${source#"$PHYSICAL_HOME/"}
    test -n "$rel_src" || return 1
    old_ifs=$IFS
    IFS='/'
    set -f
    set -- $rel_src
    set +f
    IFS=$old_ifs
    test $# -gt 0 || return 1
    for comp in "$@"; do
      test -n "$comp" || return 1
      test "$comp" != '.' || return 1
      test "$comp" != '..' || return 1
    done
    if test "$backup" != "$BACKUP_ROOT/files/$rel_src"; then
      return 1
    fi

    revalidate_conflict "$source" "$backup" || return 1
  done < "$CONFLICTS_FILE"

  # Immediately before mutation: re-walk ALL raw state/backup ancestors, reject symlink/non-dir
  chk_ancestor="$backup_base"
  while test "$chk_ancestor" != '/' && test -n "$chk_ancestor"; do
    if test -L "$chk_ancestor"; then return 1; fi
    if test -e "$chk_ancestor" && test ! -d "$chk_ancestor"; then return 1; fi
    chk_ancestor=${chk_ancestor%/*}
    test -n "$chk_ancestor" || chk_ancestor='/'
  done

  # Re-check each source against nearest destination ancestor device
  while IFS='	' read -r source backup extra || test -n "$source"; do
    test -n "$source" || continue
    src_dev=$(stat_dev "$source") || return 1
    test -n "$src_dev" || return 1
    bk_ancestor=$(nearest_existing "$backup")
    bk_dev=$(stat_dev "$bk_ancestor") || return 1
    test -n "$bk_dev" || return 1
    test "$src_dev" = "$bk_dev" || return 1
  done < "$CONFLICTS_FILE"

  # Defensively create backup_base and re-walk ALL components after creation to ensure no intermediate symlinks
  /bin/mkdir -p "$backup_base" || return 1
  chk_after="$backup_base"
  while test "$chk_after" != '/' && test -n "$chk_after"; do
    if test -L "$chk_after"; then return 1; fi
    if test ! -d "$chk_after"; then return 1; fi
    chk_after=${chk_after%/*}
    test -n "$chk_after" || chk_after='/'
  done

  # Atomically reserve BACKUP_ROOT
  /bin/mkdir -m 0700 "$BACKUP_ROOT" 2>/dev/null || return 1
  if test -L "$BACKUP_ROOT" || test ! -d "$BACKUP_ROOT"; then return 1; fi

  # Create $BACKUP_ROOT/files
  files_ok=1
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TESTING_FILES_FAIL-}"; then
    files_ok=0
  elif ! /bin/mkdir -p "$BACKUP_ROOT/files" || test -L "$BACKUP_ROOT/files"; then
    files_ok=0
  fi
  if test "$files_ok" -eq 0; then
    emit_restore_guidance
    return 1
  fi

  BACKUP_TREE_IDENTITIES_FILE="$SANDBOX/backup_tree_identities.tsv"
  if ! record_backup_tree_identities "$BACKUP_TREE_IDENTITIES_FILE"; then
    emit_restore_guidance
    return 1
  fi

  # Pass 2: Move execution with exact completed move tracking and derivation
  while IFS='	' read -r source backup extra || test -n "$source"; do
    test -n "$source" || continue
    dest="$backup"
    dest_parent=${dest%/*}

    if ! /bin/mkdir -p "$dest_parent" || test -L "$dest_parent"; then
      emit_restore_guidance
      return 1
    fi

    if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TESTING_PRE_MV_HOOK-}"; then
      eval "$KAISIAN_TESTING_PRE_MV_HOOK" || true
    fi

    if ! verify_backup_tree_identities "$BACKUP_TREE_IDENTITIES_FILE"; then
      emit_restore_guidance
      return 1
    fi

    # Re-walk raw backup destination parents from dest_parent up to $BACKUP_ROOT/files
    p_chk="$dest_parent"
    files_root="$BACKUP_ROOT/files"
    while test "$p_chk" != "$files_root" && test "$p_chk" != '/' && test -n "$p_chk"; do
      if test -L "$p_chk" || test ! -d "$p_chk"; then
        emit_restore_guidance
        return 1
      fi
      p_chk=${p_chk%/*}
      test -n "$p_chk" || p_chk='/'
    done
    if test -L "$files_root" || test ! -d "$files_root"; then
      emit_restore_guidance
      return 1
    fi

    # Verify canonical containment under BACKUP_ROOT/files
    canon_dest_p=$(canonicalize_path "$dest_parent") || {
      emit_restore_guidance
      return 1
    }
    canon_files_r=$(canonicalize_path "$files_root") || {
      emit_restore_guidance
      return 1
    }
    case "$canon_dest_p" in
      "$canon_files_r"|"$canon_files_r"/*) ;;
      *)
        emit_restore_guidance
        return 1
        ;;
    esac

    if ! revalidate_conflict "$source" "$backup"; then
      emit_restore_guidance
      return 1
    fi
    if ! run_mv "$source" "$dest"; then
      emit_restore_guidance
      return 1
    fi

    if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TESTING_APPEND_FAIL-}"; then
      emit_restore_guidance
      return 1
    fi

    printf '%s\t%s\n' "$dest" "$source" >> "$completed_file" || {
      emit_restore_guidance
      return 1
    }
  done < "$CONFLICTS_FILE"
  return 0
}

usage() {
  printf '%s\n' \
'setup.sh [OPTIONS]

Selection, exactly zero or one (none: keep linked groups, otherwise use the default profile):
  --prompt NAME
  --profile NAME
  --groups GROUPS
  --interactive
  --all

Customization (optional):
  --font CASK|system
  --multiline true|false
  --show-time true|false
  --brew PKG[,PKG...]
  --langs LANG[,LANG...]
  --agents AGENT[,AGENT...]
  --features NAME[,NAME...]
  --stow-only

Source and execution:
  --repo URL|OWNER/REPO[/tree/REF]
  --ref REF
  --dir PATH
  --lang en|zh-TW
  --dry-run
  --yes
  -h, --help'
}

resolve_language() {
  if test $# -gt 0 && test -n "${1-}"; then
    case "$1" in
      en) LANGUAGE='en'; return 0 ;;
      zh-TW) LANGUAGE='zh-TW'; return 0 ;;
      *) return 1 ;;
    esac
  fi

  raw_loc=''
  if test -n "${LC_ALL-}"; then
    raw_loc="$LC_ALL"
  elif test -n "${LC_MESSAGES-}"; then
    raw_loc="$LC_MESSAGES"
  elif test -n "${LANG-}"; then
    raw_loc="$LANG"
  fi

  case "$raw_loc" in
    zh*|ZH*) LANGUAGE='zh-TW' ;;
    *) LANGUAGE='en' ;;
  esac
  return 0
}

message_en() {
  key=${1-}
  shift || true
  case "$key" in
    error_prefix) printf 'Error' ;;
    missing_tools) printf 'Missing required commands: %s' "${1-}" ;;
    unsupported_os) printf 'Kaisian requires macOS or Ubuntu Linux.' ;;
    planner_failed) printf 'Could not run the manifest planner.' ;;
    no_tty) printf 'A controlling terminal is required.' ;;
    selection_conflict) printf 'Selection flags (--prompt, --profile, --groups, --interactive, --all) are mutually exclusive.' ;;
    unknown_argument) printf 'Unknown argument: %s' "${1-}" ;;
    missing_option_value) printf "Option '%s' requires a non-empty value." "${1-}" ;;
    invalid_language) printf "Invalid language '%s'. Supported: en, zh-TW." "${1-}" ;;
    invalid_home) printf 'HOME directory is invalid, relative, missing, symlinked, unwritable, or unowned: %s' "${1-}" ;;
    lock_failed) printf 'Failed to acquire lock at %s. Another instance may be running, or a stale lock directory exists.' "${1-}" ;;
    unsafe_path_overlap) printf "Path '%s' overlaps with lock or sandbox directory '%s'." "${1-}" "${2-}" ;;
    unsupported_stow) printf 'GNU Stow does not support required behavior (%s).' "${1-}" ;;
    unsupported_stow_ignore) printf 'Unsupported .stow-local-ignore rule (only ^/path$ and bare names, with \\. escapes, are accepted): %s' "${1-}" ;;
    invalid_manifest)
      reason_key=${1-}
      case "$reason_key" in
        path_required) printf 'Invalid manifest: manifest path is required.' ;;
        file_not_found) printf "Invalid manifest: manifest file '%s' not found or unreadable." "${2-}" ;;
        checkout_dir_not_found) printf "Invalid manifest: checkout directory '%s' not found." "${2-}" ;;
        malformed_syntax) printf 'Invalid manifest: malformed JSON syntax.' ;;
        root_not_object) printf 'Invalid manifest: root must be a JSON object.' ;;
        unknown_top_key) printf "Invalid manifest: unknown top-level key '%s'." "${2-}" ;;
        missing_schema) printf "Invalid manifest: missing 'schema' key." ;;
        missing_groups) printf "Invalid manifest: missing 'groups' key." ;;
        schema_not_integer) printf "Invalid manifest: 'schema' must be an integer." ;;
        unsupported_schema) printf "Invalid manifest: unsupported schema version '%s'." "${2-}" ;;
        groups_not_array) printf "Invalid manifest: 'groups' must be an array." ;;
        empty_groups) printf "Invalid manifest: 'groups' cannot be empty." ;;
        group_not_object) printf "Invalid manifest: group item %s must be an object." "${2-}" ;;
        group_missing_name) printf "Invalid manifest: group %s missing 'name'." "${2-}" ;;
        group_missing_description) printf "Invalid manifest: group %s missing 'description'." "${2-}" ;;
        group_invalid_name) printf "Invalid manifest: invalid group name '%s'." "${2-}" ;;
        group_duplicate_name) printf "Invalid manifest: duplicate group name '%s'." "${2-}" ;;
        group_unknown_key) printf "Invalid manifest: unknown key in group %s." "${2-}" ;;
        description_not_object) printf "Invalid manifest: group %s 'description' must be an object." "${2-}" ;;
        description_missing_en) printf "Invalid manifest: group %s description missing 'en'." "${2-}" ;;
        description_missing_zhtw) printf "Invalid manifest: group %s description missing 'zh-TW'." "${2-}" ;;
        description_unknown_key) printf "Invalid manifest: unknown key in group %s description." "${2-}" ;;
        description_empty_en) printf "Invalid manifest: group %s description.en cannot be empty." "${2-}" ;;
        description_empty_zhtw) printf "Invalid manifest: group %s description.zh-TW cannot be empty." "${2-}" ;;
        description_control_char) printf "Invalid manifest: group %s description contains control/tab/newline characters." "${2-}" ;;
        missing_package_dir) printf "Invalid manifest: missing package directory '%s'." "${2-}" ;;
        profiles_not_object) printf "Invalid manifest: 'profiles' must be an object." ;;
        profile_invalid_name) printf "Invalid manifest: invalid profile name '%s'." "${2-}" ;;
        profile_not_array) printf "Invalid manifest: profile '%s' must be an array." "${2-}" ;;
        profile_empty) printf "Invalid manifest: profile '%s' cannot be empty." "${2-}" ;;
        profile_unknown_group) printf "Invalid manifest: profile '%s' references unknown group '%s'." "${2-}" "${3-}" ;;
        profile_duplicate_group) printf "Invalid manifest: profile '%s' contains duplicate group '%s'." "${2-}" "${3-}" ;;
        profile_unknown_key) printf "Invalid manifest: unknown key in 'profiles'." ;;
        group_invalid_kind) printf "Invalid manifest: group %s invalid 'kind'." "${2-}" ;;
        fonts_not_array) printf "Invalid manifest: 'fonts' must be an array." ;;
        font_not_object) printf 'Invalid manifest: font item %s must be an object.' "${2-}" ;;
        font_missing_cask) printf "Invalid manifest: font %s missing 'cask'." "${2-}" ;;
        font_invalid_cask) printf "Invalid manifest: invalid font cask '%s'." "${2-}" ;;
        font_duplicate_cask) printf "Invalid manifest: duplicate font cask '%s'." "${2-}" ;;
        font_missing_family) printf "Invalid manifest: font %s missing 'family'." "${2-}" ;;
        font_empty_family) printf "Invalid manifest: font %s family cannot be empty." "${2-}" ;;
        font_control_char) printf "Invalid manifest: font %s family contains control/tab/newline characters." "${2-}" ;;
        font_missing_description) printf "Invalid manifest: font %s missing 'description'." "${2-}" ;;
        font_unknown_key) printf 'Invalid manifest: unknown key in font %s.' "${2-}" ;;
        brew_not_array) printf "Invalid manifest: 'brew' must be an array." ;;
        brew_not_object) printf 'Invalid manifest: brew item %s must be an object.' "${2-}" ;;
        brew_missing_name) printf "Invalid manifest: brew item %s missing 'name'." "${2-}" ;;
        brew_invalid_name) printf "Invalid manifest: invalid brew name '%s'." "${2-}" ;;
        brew_duplicate_name) printf "Invalid manifest: duplicate brew name '%s'." "${2-}" ;;
        brew_invalid_cask) printf "Invalid manifest: brew item %s 'cask' must be a boolean." "${2-}" ;;
        brew_invalid_tap) printf "Invalid manifest: brew item %s has an invalid tap declaration." "${2-}" ;;
        brew_missing_description) printf "Invalid manifest: brew item %s missing 'description'." "${2-}" ;;
        brew_unknown_key) printf 'Invalid manifest: unknown key in brew item %s.' "${2-}" ;;
        group_invalid_brew) printf "Invalid manifest: group %s invalid 'brew' dependencies." "${2-}" ;;
        group_unknown_brew) printf "Invalid manifest: group %s references undeclared brew dependency '%s'." "${2-}" "${3-}" ;;
        group_preview_not_array) printf "Invalid manifest: group %s 'preview' must be an array." "${2-}" ;;
        group_preview_line_not_array) printf "Invalid manifest: group %s preview line %s must be an array." "${2-}" "${3-}" ;;
        group_preview_segment_not_object) printf "Invalid manifest: group %s preview line %s segment %s must be an object." "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_missing_text) printf "Invalid manifest: group %s preview line %s segment %s missing 'text'." "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_text) printf "Invalid manifest: group %s preview line %s segment %s 'text' must be a string." "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_color) printf "Invalid manifest: group %s preview line %s segment %s 'color' must be a string." "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_bg) printf "Invalid manifest: group %s preview line %s segment %s 'bg' must be a string." "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_unknown_key) printf "Invalid manifest: unknown key in group %s preview line %s segment %s." "${2-}" "${3-}" "${4-}" ;;
        font_invalid_preview) printf "Invalid manifest: font %s 'preview' must be a string." "${2-}" ;;
        font_invalid_nerd_font) printf "Invalid manifest: font %s 'nerd_font' must be an ASCII letters-and-digits Nerd Fonts asset name." "${2-}" ;;
        features_not_array) printf "Invalid manifest: 'features' must be an array." ;;
        feature_not_object) printf 'Invalid manifest: feature item %s must be an object.' "${2-}" ;;
        feature_missing_name) printf "Invalid manifest: feature %s missing 'name'." "${2-}" ;;
        feature_invalid_name) printf "Invalid manifest: invalid feature name '%s'." "${2-}" ;;
        feature_duplicate_name) printf "Invalid manifest: duplicate feature name '%s'." "${2-}" ;;
        feature_invalid_macos) printf "Invalid manifest: feature %s 'macos' must be a boolean." "${2-}" ;;
        feature_missing_description) printf "Invalid manifest: feature %s missing 'description'." "${2-}" ;;
        feature_invalid_notes) printf "Invalid manifest: feature %s 'notes' must be an object." "${2-}" ;;
        notes_not_object) printf "Invalid manifest: feature %s 'notes' must be an object." "${2-}" ;;
        notes_missing_en) printf "Invalid manifest: feature %s notes missing 'en'." "${2-}" ;;
        notes_missing_zhtw) printf "Invalid manifest: feature %s notes missing 'zh-TW'." "${2-}" ;;
        notes_empty_en) printf "Invalid manifest: feature %s notes.en cannot be empty." "${2-}" ;;
        notes_empty_zhtw) printf "Invalid manifest: feature %s notes.zh-TW cannot be empty." "${2-}" ;;
        notes_control_char) printf "Invalid manifest: feature %s notes contains control/tab/newline characters." "${2-}" ;;
        notes_unknown_key) printf "Invalid manifest: unknown key in feature %s notes." "${2-}" ;;
        feature_brew_not_array) printf "Invalid manifest: feature %s 'brew' must be an array." "${2-}" ;;
        feature_brew_not_object) printf 'Invalid manifest: feature %s brew item %s must be an object.' "${2-}" "${3-}" ;;
        feature_brew_missing_name) printf "Invalid manifest: feature %s brew item %s missing 'name'." "${2-}" "${3-}" ;;
        feature_brew_invalid_name) printf "Invalid manifest: feature %s invalid brew name '%s'." "${2-}" "${3-}" ;;
        feature_brew_invalid_cask) printf "Invalid manifest: feature %s brew item %s 'cask' must be a boolean." "${2-}" "${3-}" ;;
        feature_brew_unknown_key) printf 'Invalid manifest: unknown key in feature %s brew item %s.' "${2-}" "${3-}" ;;
        feature_copy_not_array) printf "Invalid manifest: feature %s 'copy' must be an array." "${2-}" ;;
        feature_copy_not_object) printf 'Invalid manifest: feature %s copy item %s must be an object.' "${2-}" "${3-}" ;;
        feature_copy_missing_from) printf "Invalid manifest: feature %s copy item %s missing 'from'." "${2-}" "${3-}" ;;
        feature_copy_invalid_from) printf "Invalid manifest: feature %s copy item %s invalid or missing source '%s'." "${2-}" "${3-}" "${4-}" ;;
        feature_copy_missing_to) printf "Invalid manifest: feature %s copy item %s missing 'to'." "${2-}" "${3-}" ;;
        feature_copy_invalid_to) printf "Invalid manifest: feature %s copy item %s invalid destination '%s'." "${2-}" "${3-}" "${4-}" ;;
        feature_copy_unknown_key) printf 'Invalid manifest: unknown key in feature %s copy item %s.' "${2-}" "${3-}" ;;
        feature_hotkeys_not_array) printf "Invalid manifest: feature %s 'hotkeys' must be an array." "${2-}" ;;
        feature_hotkey_not_object) printf 'Invalid manifest: feature %s hotkey item %s must be an object.' "${2-}" "${3-}" ;;
        feature_hotkey_missing_id) printf "Invalid manifest: feature %s hotkey item %s missing 'id'." "${2-}" "${3-}" ;;
        feature_hotkey_invalid_id) printf "Invalid manifest: feature %s hotkey item %s 'id' must be an integer." "${2-}" "${3-}" ;;
        feature_hotkey_invalid_enabled) printf "Invalid manifest: feature %s hotkey item %s 'enabled' must be a boolean." "${2-}" "${3-}" ;;
        feature_hotkey_missing_params) printf "Invalid manifest: feature %s hotkey item %s missing required parameters (ascii, keycode, modifiers)." "${2-}" "${3-}" ;;
        feature_hotkey_invalid_param) printf "Invalid manifest: feature %s hotkey item %s parameter '%s' must be an integer." "${2-}" "${3-}" "${4-}" ;;
        feature_hotkey_unknown_key) printf 'Invalid manifest: unknown key in feature %s hotkey item %s.' "${2-}" "${3-}" ;;
        feature_unknown_key) printf 'Invalid manifest: unknown key in feature %s.' "${2-}" ;;
        *) printf 'Invalid manifest: %s' "${1-}" ;;
      esac
      ;;
    unknown_profile) printf "Unknown profile '%s'." "${1-}" ;;
    unknown_prompt) printf "Unknown prompt group '%s'." "${1-}" ;;
    no_default_profile) printf 'The manifest defines no default profile; --prompt cannot be used.' ;;
    unknown_group) printf "Unknown group '%s'." "${1-}" ;;
    empty_group_selection) printf 'Group selection cannot be empty.' ;;
    empty_selection) printf 'No packages selected.' ;;
    fzf_failed)
      reason_key=${1-}
      case "$reason_key" in
        empty_record) printf 'fzf interactive selection failed: output contains an empty or whitespace record.' ;;
        unknown_record) printf "fzf interactive selection failed: output contains unknown record '%s'." "${2-}" ;;
        invalid_format) printf "fzf interactive selection failed: malformed record format '%s'." "${2-}" ;;
        *) printf 'fzf interactive selection failed (%s).' "${1-}" ;;
      esac
      ;;
    invalid_repository) printf 'Invalid or unsupported repository source: %s' "${1-}" ;;
    custom_repo_requires_ref) printf 'specifying a custom --repo requires an explicit --ref or the OWNER/REPO/tree/REF form' ;;
    repo_tree_ref_conflict) printf '%s' '--repo with /tree/REF cannot be combined with --ref.' ;;
    invalid_ref) printf 'Invalid git reference: %s' "${1-}" ;;
    ambiguous_ref) printf "Reference '%s' is ambiguous on origin (matches both branch and tag)." "${1-}" ;;
    ref_not_found) printf "Reference '%s' was not found on remote origin." "${1-}" ;;
    invalid_git_config) printf 'Invalid or unallowed git configuration: %s' "${1-}" ;;
    invalid_git_admin) printf 'Invalid git administrative directory or state: %s' "${1-}" ;;
    dirty_checkout) printf 'Working tree is dirty or contains untracked/ignored files.' ;;
    invalid_submodule) printf 'Invalid or unallowed submodule definition: %s' "${1-}" ;;
    submodule_failed) printf "Failed to initialize submodule '%s'." "${1-}" ;;
    git_operation_failed) printf 'Git operation failed (%s).' "${1-}" ;;
    invalid_package_tree) printf 'Package tree contains unsafe, duplicate, or colliding paths.' ;;
    invalid_targets) printf 'Targets contain unsafe paths, overlaps, or cross-device conflicts.' ;;
    backup_root) printf 'Backup root: %s' "${1-}" ;;
    manual_restore) printf 'Restore manually with: mv %s %s' "${1-}" "${2-}" ;;
    invalid_font) printf "Invalid font '%s'. It is not declared in the manifest." "${1-}" ;;
    invalid_boolean) printf "Invalid boolean value '%s' for '%s'. Supported: true, false." "${2-}" "${1-}" ;;
    invalid_brew) printf "Invalid Homebrew package name '%s'." "${1-}" ;;
    brew_not_found) printf "Homebrew package '%s' was not found as a formula or cask." "${1-}" ;;
    brew_resolve_dry_run) printf "Would resolve Homebrew package type: %s" "${1-}" ;;
    invalid_lang) printf "Invalid language '%s'." "${1-}" ;;
    invalid_agent) printf "Invalid agent '%s'. Supported: codex, claude, pi, omp, agy." "${1-}" ;;
    invalid_feature) printf "Invalid feature '%s'. It is not declared in the manifest." "${1-}" ;;
    copy_failed) printf "Failed to copy feature file '%s' (%s)." "${1-}" "${2-}" ;;
    hotkey_failed) printf "Failed to configure symbolic hotkey '%s' (%s)." "${1-}" "${2-}" ;;
    activate_settings_failed) printf 'Failed to activate settings. Please log out and log back in for hotkey changes to take effect.' ;;
    warning_prefix) printf 'Warning' ;;
    prompt_conflict) printf 'Multiple prompt groups selected. At most one prompt group may be selected.' ;;
    brew_bundle_failed) printf 'brew bundle failed (%s).' "${1-}" ;;
    unknown_mise_tools) printf 'Unknown mise tools: %s — see https://mise.jdx.dev/registry.html' "${1-}" ;;
    mise_install_failed) printf 'mise install failed (%s).' "${1-}" ;;
    agent_install_failed) printf "Failed to install agent '%s' (%s)." "${1-}" "${2-}" ;;
    bootstrap_failed) printf 'Bootstrap failed: %s' "${1-}" ;;
    bootstrap_brew_installing) printf 'Installing Homebrew...' ;;
    bootstrap_tools_installing) printf 'Installing missing tools: %s' "${1-}" ;;
    bootstrap_dry_run) printf 'Would bootstrap: %s' "${1-}" ;;
    ubuntu_root_unsupported) printf 'Run kaisian as your regular Ubuntu user, not root.' ;;
    ubuntu_font_unsupported) printf '%s' '--font is not supported on Ubuntu.' ;;
    keep_local_group) printf "Keeping local files; skipping new links for group '%s'." "${1-}" ;;
    mise_merge_failed) printf "Cannot safely add tools to %s. Keep a flat [tools] table in this file." "${1-}" ;;
    ubuntu_cask_unsupported) printf "Homebrew cask '%s' is macOS-only and cannot be installed on Ubuntu." "${1-}" ;;
    ubuntu_cask_skipped) printf "Skipping macOS-only cask '%s' on Ubuntu." "${1-}" ;;
    ubuntu_feature_unsupported) printf "Feature '%s' is macOS-only and cannot be selected on Ubuntu." "${1-}" ;;
    default_shell_dry_run) printf 'Would set the default login shell to %s' "${1-}" ;;
    default_shell_changed) printf 'Default login shell set to %s; it takes effect in new Ubuntu sessions.' "${1-}" ;;
    ubuntu_dry_run_needs_tools) printf 'Stopping the dry run here: previewing the dotfiles needs jq and system Node.js, installed by apt during a real run.' ;;
    *) return 64 ;;
  esac
}

message_zh_tw() {
  key=${1-}
  shift || true
  case "$key" in
    error_prefix) printf '錯誤' ;;
    missing_tools) printf '缺少必要指令：%s' "${1-}" ;;
    unsupported_os) printf 'Kaisian 僅支援 macOS 或 Ubuntu Linux。' ;;
    planner_failed) printf '無法執行 manifest 選取程式。' ;;
    no_tty) printf '此操作需要可控制的終端機。' ;;
    selection_conflict) printf '選取選項（--prompt, --profile, --groups, --interactive, --all）不可同時使用。' ;;
    unknown_argument) printf '未知的參數：%s' "${1-}" ;;
    missing_option_value) printf '選項「%s」需要非空值。' "${1-}" ;;
    invalid_language) printf '不支援的語言「%s」。僅支援：en, zh-TW。' "${1-}" ;;
    invalid_home) printf 'HOME 目錄無效、為相對路徑、不存在、為符號連結、無法寫入或非當前使用者所有：%s' "${1-}" ;;
    lock_failed) printf '無法取得鎖定：%s。可能有其他執行個體正在執行，或存在殘留的鎖定目錄。' "${1-}" ;;
    unsafe_path_overlap) printf '路徑「%s」與鎖定或沙盒目錄「%s」重疊。' "${1-}" "${2-}" ;;
    unsupported_stow) printf 'GNU Stow 不支援必要功能（%s）。' "${1-}" ;;
    unsupported_stow_ignore) printf '.stow-local-ignore 規則不受支援（只接受 ^/路徑$ 與純檔名，允許 \\. 跳脫）：%s' "${1-}" ;;
    invalid_manifest)
      reason_key=${1-}
      case "$reason_key" in
        path_required) printf '無效的 manifest：必須提供 manifest 路徑。' ;;
        file_not_found) printf '無效的 manifest：找不到 manifest 檔案或無法讀取「%s」。' "${2-}" ;;
        checkout_dir_not_found) printf '無效的 manifest：找不到檢出目錄「%s」。' "${2-}" ;;
        malformed_syntax) printf '無效的 manifest：JSON 語法錯誤。' ;;
        root_not_object) printf '無效的 manifest：根節點必須是 JSON 物件。' ;;
        unknown_top_key) printf '無效的 manifest：未知的頂層鍵值「%s」。' "${2-}" ;;
        missing_schema) printf '無效的 manifest：缺少「schema」鍵值。' ;;
        missing_groups) printf '無效的 manifest：缺少「groups」鍵值。' ;;
        schema_not_integer) printf '無效的 manifest：「schema」必須是整數。' ;;
        unsupported_schema) printf '無效的 manifest：不支援的 schema 版本「%s」。' "${2-}" ;;
        groups_not_array) printf '無效的 manifest：「groups」必須是陣列。' ;;
        empty_groups) printf '無效的 manifest：「groups」不能為空。' ;;
        group_not_object) printf '無效的 manifest：群組項目 %s 必須是物件。' "${2-}" ;;
        group_missing_name) printf '無效的 manifest：群組 %s 缺少「name」。' "${2-}" ;;
        group_missing_description) printf '無效的 manifest：群組 %s 缺少「description」。' "${2-}" ;;
        group_invalid_name) printf '無效的 manifest：無效的群組名稱「%s」。' "${2-}" ;;
        group_duplicate_name) printf '無效的 manifest：重複的群組名稱「%s」。' "${2-}" ;;
        group_unknown_key) printf '無效的 manifest：群組 %s 包含未知鍵值。' "${2-}" ;;
        description_not_object) printf '無效的 manifest：群組 %s 的「description」必須是物件。' "${2-}" ;;
        description_missing_en) printf '無效的 manifest：群組 %s 的 description 缺少「en」。' "${2-}" ;;
        description_missing_zhtw) printf '無效的 manifest：群組 %s 的 description 缺少「zh-TW」。' "${2-}" ;;
        description_unknown_key) printf '無效的 manifest：群組 %s 的 description 包含未知鍵值。' "${2-}" ;;
        description_empty_en) printf '無效的 manifest：群組 %s 的 description.en 不能為空。' "${2-}" ;;
        description_empty_zhtw) printf '無效的 manifest：群組 %s 的 description.zh-TW 不能為空。' "${2-}" ;;
        description_control_char) printf '無效的 manifest：群組 %s 的說明包含控制字元、Tab 或換行。' "${2-}" ;;
        missing_package_dir) printf '無效的 manifest：缺少套件目錄「%s」。' "${2-}" ;;
        profiles_not_object) printf '無效的 manifest：「profiles」必須是物件。' ;;
        profile_invalid_name) printf '無效的 manifest：無效的設定檔名稱「%s」。' "${2-}" ;;
        profile_not_array) printf '無效的 manifest：設定檔「%s」必須是陣列。' "${2-}" ;;
        profile_empty) printf '無效的 manifest：設定檔「%s」不能為空。' "${2-}" ;;
        profile_unknown_group) printf '無效的 manifest：設定檔「%s」引用了未知的群組「%s」。' "${2-}" "${3-}" ;;
        profile_duplicate_group) printf '無效的 manifest：設定檔「%s」包含重複的群組「%s」。' "${2-}" "${3-}" ;;
        profile_unknown_key) printf '無效的 manifest：「profiles」包含未知鍵值。' ;;
        group_invalid_kind) printf '無效的 manifest：群組 %s 的「kind」無效。' "${2-}" ;;
        fonts_not_array) printf '無效的 manifest：「fonts」必須是陣列。' ;;
        font_not_object) printf '無效的 manifest：字型項目 %s 必須是物件。' "${2-}" ;;
        font_missing_cask) printf '無效的 manifest：字型 %s 缺少「cask」。' "${2-}" ;;
        font_invalid_cask) printf '無效的 manifest：無效的字型 cask「%s」。' "${2-}" ;;
        font_duplicate_cask) printf '無效的 manifest：重複的字型 cask「%s」。' "${2-}" ;;
        font_missing_family) printf '無效的 manifest：字型 %s 缺少「family」。' "${2-}" ;;
        font_empty_family) printf '無效的 manifest：字型 %s 的 family 不能為空。' "${2-}" ;;
        font_control_char) printf '無效的 manifest：字型 %s 的 family 包含控制字元、Tab 或換行。' "${2-}" ;;
        font_missing_description) printf '無效的 manifest：字型 %s 缺少「description」。' "${2-}" ;;
        font_unknown_key) printf '無效的 manifest：字型 %s 包含未知鍵值。' "${2-}" ;;
        brew_not_array) printf '無效的 manifest：「brew」必須是陣列。' ;;
        brew_not_object) printf '無效的 manifest：brew 項目 %s 必須是物件。' "${2-}" ;;
        brew_missing_name) printf '無效的 manifest：brew 項目 %s 缺少「name」。' "${2-}" ;;
        brew_invalid_name) printf '無效的 manifest：無效的 brew 名稱「%s」。' "${2-}" ;;
        brew_duplicate_name) printf '無效的 manifest：重複的 brew 名稱「%s」。' "${2-}" ;;
        brew_invalid_cask) printf '無效的 manifest：brew 項目 %s 的「cask」必須是布林值。' "${2-}" ;;
        brew_invalid_tap) printf '無效的 manifest：brew 項目 %s 的 tap 宣告不合法。' "${2-}" ;;
        brew_missing_description) printf '無效的 manifest：brew 項目 %s 缺少「description」。' "${2-}" ;;
        brew_unknown_key) printf '無效的 manifest：brew 項目 %s 包含未知鍵值。' "${2-}" ;;
        group_invalid_brew) printf '無效的 manifest：群組 %s 的「brew」相依項目無效。' "${2-}" ;;
        group_unknown_brew) printf '無效的 manifest：群組 %s 引用了未宣告的 brew 相依項目「%s」。' "${2-}" "${3-}" ;;
        group_preview_not_array) printf '無效的 manifest：群組 %s 的「preview」必須是陣列。' "${2-}" ;;
        group_preview_line_not_array) printf '無效的 manifest：群組 %s preview 第 %s 行必須是陣列。' "${2-}" "${3-}" ;;
        group_preview_segment_not_object) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段必須是物件。' "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_missing_text) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段缺少「text」。' "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_text) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段的「text」必須是字串。' "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_color) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段的「color」必須是字串。' "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_invalid_bg) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段的「bg」必須是字串。' "${2-}" "${3-}" "${4-}" ;;
        group_preview_segment_unknown_key) printf '無效的 manifest：群組 %s preview 第 %s 行第 %s 個片段包含未知鍵值。' "${2-}" "${3-}" "${4-}" ;;
        font_invalid_preview) printf '無效的 manifest：字型 %s 的「preview」必須是字串。' "${2-}" ;;
        font_invalid_nerd_font) printf '無效的 manifest：字型 %s 的「nerd_font」必須是只含英文字母與數字的 Nerd Fonts 檔名。' "${2-}" ;;
        features_not_array) printf '無效的 manifest：「features」必須是陣列。' ;;
        feature_not_object) printf '無效的 manifest：feature 項目 %s 必須是物件。' "${2-}" ;;
        feature_missing_name) printf '無效的 manifest：feature %s 缺少「name」。' "${2-}" ;;
        feature_invalid_name) printf '無效的 manifest：無效的 feature 名稱「%s」。' "${2-}" ;;
        feature_duplicate_name) printf '無效的 manifest：重複的 feature 名稱「%s」。' "${2-}" ;;
        feature_invalid_macos) printf '無效的 manifest：feature %s 的「macos」必須是布林值。' "${2-}" ;;
        feature_missing_description) printf '無效的 manifest：feature %s 缺少「description」。' "${2-}" ;;
        feature_invalid_notes) printf '無效的 manifest：feature %s 的「notes」必須是物件。' "${2-}" ;;
        notes_not_object) printf '無效的 manifest：feature %s 的「notes」必須是物件。' "${2-}" ;;
        notes_missing_en) printf '無效的 manifest：feature %s 的 notes 缺少「en」。' "${2-}" ;;
        notes_missing_zhtw) printf '無效的 manifest：feature %s 的 notes 缺少「zh-TW」。' "${2-}" ;;
        notes_empty_en) printf '無效的 manifest：feature %s 的 notes.en 不能為空。' "${2-}" ;;
        notes_empty_zhtw) printf '無效的 manifest：feature %s 的 notes.zh-TW 不能為空。' "${2-}" ;;
        notes_control_char) printf '無效的 manifest：feature %s 的 notes 包含控制字元、Tab 或換行。' "${2-}" ;;
        notes_unknown_key) printf '無效的 manifest：feature %s 的 notes 包含未知鍵值。' "${2-}" ;;
        feature_brew_not_array) printf '無效的 manifest：feature %s 的「brew」必須是陣列。' "${2-}" ;;
        feature_brew_not_object) printf '無效的 manifest：feature %s 的 brew 項目 %s 必須是物件。' "${2-}" "${3-}" ;;
        feature_brew_missing_name) printf '無效的 manifest：feature %s 的 brew 項目 %s 缺少「name」。' "${2-}" "${3-}" ;;
        feature_brew_invalid_name) printf '無效的 manifest：feature %s 包含無效的 brew 名稱「%s」。' "${2-}" "${3-}" ;;
        feature_brew_invalid_cask) printf '無效的 manifest：feature %s 的 brew 項目 %s 的「cask」必須是布林值。' "${2-}" "${3-}" ;;
        feature_brew_unknown_key) printf '無效的 manifest：feature %s 的 brew 項目 %s 包含未知鍵值。' "${2-}" "${3-}" ;;
        feature_copy_not_array) printf '無效的 manifest：feature %s 的「copy」必須是陣列。' "${2-}" ;;
        feature_copy_not_object) printf '無效的 manifest：feature %s 的 copy 項目 %s 必須是物件。' "${2-}" "${3-}" ;;
        feature_copy_missing_from) printf '無效的 manifest：feature %s 的 copy 項目 %s 缺少「from」。' "${2-}" "${3-}" ;;
        feature_copy_invalid_from) printf '無效的 manifest：feature %s 的 copy 項目 %s 來源無效或不存在「%s」。' "${2-}" "${3-}" "${4-}" ;;
        feature_copy_missing_to) printf '無效的 manifest：feature %s 的 copy 項目 %s 缺少「to」。' "${2-}" "${3-}" ;;
        feature_copy_invalid_to) printf '無效的 manifest：feature %s 的 copy 項目 %s 目的端路徑無效「%s」。' "${2-}" "${3-}" "${4-}" ;;
        feature_copy_unknown_key) printf '無效的 manifest：feature %s 的 copy 項目 %s 包含未知鍵值。' "${2-}" "${3-}" ;;
        feature_hotkeys_not_array) printf '無效的 manifest：feature %s 的「hotkeys」必須是陣列。' "${2-}" ;;
        feature_hotkey_not_object) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 必須是物件。' "${2-}" "${3-}" ;;
        feature_hotkey_missing_id) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 缺少「id」。' "${2-}" "${3-}" ;;
        feature_hotkey_invalid_id) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 的「id」必須是整數。' "${2-}" "${3-}" ;;
        feature_hotkey_invalid_enabled) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 的「enabled」必須是布林值。' "${2-}" "${3-}" ;;
        feature_hotkey_missing_params) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 缺少必要參數（ascii, keycode, modifiers）。' "${2-}" "${3-}" ;;
        feature_hotkey_invalid_param) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 的參數「%s」必須是整數。' "${2-}" "${3-}" "${4-}" ;;
        feature_hotkey_unknown_key) printf '無效的 manifest：feature %s 的 hotkey 項目 %s 包含未知鍵值。' "${2-}" "${3-}" ;;
        feature_unknown_key) printf '無效的 manifest：feature %s 包含未知鍵值。' "${2-}" ;;
        *) printf '無效的 manifest：%s' "${1-}" ;;
      esac
      ;;
    unknown_profile) printf '未知的設定檔「%s」。' "${1-}" ;;
    unknown_prompt) printf '未知的提示字元群組「%s」。' "${1-}" ;;
    no_default_profile) printf 'manifest 未定義 default 設定檔，無法使用 --prompt。' ;;
    unknown_group) printf '未知的群組「%s」。' "${1-}" ;;
    empty_group_selection) printf '群組選取不能為空。' ;;
    empty_selection) printf '未選取任何套件。' ;;
    fzf_failed)
      reason_key=${1-}
      case "$reason_key" in
        empty_record) printf 'fzf 互動選取失敗：輸出包含空紀錄或空白字元。' ;;
        unknown_record) printf 'fzf 互動選取失敗：輸出包含未知的紀錄「%s」。' "${2-}" ;;
        invalid_format) printf 'fzf 互動選取失敗：無效的紀錄格式「%s」。' "${2-}" ;;
        *) printf 'fzf 互動選取失敗（%s）。' "${1-}" ;;
      esac
      ;;
    invalid_repository) printf '無效或不支援的儲存庫來源：%s' "${1-}" ;;
    custom_repo_requires_ref) printf '指定自訂 --repo 時必須一併指定 --ref，或使用 OWNER/REPO/tree/REF 形式。' ;;
    repo_tree_ref_conflict) printf '%s' '--repo 的 /tree/REF 與 --ref 不可同時使用。' ;;
    invalid_ref) printf '無效的 Git 參照：%s' "${1-}" ;;
    ambiguous_ref) printf '來源上的參照「%s」具歧義（同時符合分支與標籤）。' "${1-}" ;;
    ref_not_found) printf '在遠端來源找不到參照「%s」。' "${1-}" ;;
    invalid_git_config) printf '無效或不允許的 Git 設定：%s' "${1-}" ;;
    invalid_git_admin) printf '無效的 Git 管理目錄或狀態：%s' "${1-}" ;;
    dirty_checkout) printf '工作目錄有未提交變更或包含未追蹤/已忽略的檔案。' ;;
    invalid_submodule) printf '無效或不允許的子模組定義：%s' "${1-}" ;;
    submodule_failed) printf '初始化子模組「%s」失敗。' "${1-}" ;;
    git_operation_failed) printf 'Git 操作失敗（%s）。' "${1-}" ;;
    invalid_package_tree) printf '套件樹包含不安全、重複或衝突的路徑。' ;;
    invalid_targets) printf '目標包含不安全路徑、重疊或跨裝置衝突。' ;;
    backup_root) printf '備份根目錄：%s' "${1-}" ;;
    manual_restore) printf '手動還原指令：mv %s %s' "${1-}" "${2-}" ;;
    invalid_font) printf '無效的字型「%s」。未在 manifest 中宣告。' "${1-}" ;;
    invalid_boolean) printf '選項「%s」的布林值「%s」無效。僅支援：true, false。' "${1-}" "${2-}" ;;
    invalid_brew) printf '無效的 Homebrew 套件名稱「%s」。' "${1-}" ;;
    brew_not_found) printf '找不到 Homebrew formula 或 cask「%s」。' "${1-}" ;;
    brew_resolve_dry_run) printf '將會辨識 Homebrew 套件類型：%s' "${1-}" ;;
    invalid_lang) printf '無效的語言「%s」。' "${1-}" ;;
    invalid_agent) printf '無效的 agent「%s」。僅支援：codex, claude, pi, omp, agy。' "${1-}" ;;
    invalid_feature) printf '無效的 feature「%s」。未在 manifest 中宣告。' "${1-}" ;;
    copy_failed) printf '複製 feature 檔案失敗「%s」（%s）。' "${1-}" "${2-}" ;;
    hotkey_failed) printf '設定快捷鍵失敗「%s」（%s）。' "${1-}" "${2-}" ;;
    activate_settings_failed) printf '無法套用設定。請登出並重新登入以讓快捷鍵變更生效。' ;;
    warning_prefix) printf '警告' ;;
    prompt_conflict) printf '選取了多個提示字元群組。最多只能選取一個提示字元群組。' ;;
    brew_bundle_failed) printf 'brew bundle 執行失敗（%s）。' "${1-}" ;;
    unknown_mise_tools) printf 'mise 不認識這些工具：%s — 參考 https://mise.jdx.dev/registry.html' "${1-}" ;;
    mise_install_failed) printf 'mise install 執行失敗（%s）。' "${1-}" ;;
    agent_install_failed) printf '安裝 agent「%s」失敗（%s）。' "${1-}" "${2-}" ;;
    bootstrap_failed) printf '引導安裝失敗：%s' "${1-}" ;;
    bootstrap_brew_installing) printf '正在安裝 Homebrew...' ;;
    bootstrap_tools_installing) printf '正在安裝缺少工具：%s' "${1-}" ;;
    bootstrap_dry_run) printf '將會引導安裝：%s' "${1-}" ;;
    ubuntu_root_unsupported) printf '請以一般 Ubuntu 使用者執行 kaisian，不要使用 root。' ;;
    ubuntu_font_unsupported) printf '%s' 'Ubuntu 不支援 --font。' ;;
    keep_local_group) printf '保留個人檔案，略過群組「%s」的新連結。' "${1-}" ;;
    mise_merge_failed) printf '無法安全地將工具加入 %s，請在此檔案使用單層 [tools] 表格。' "${1-}" ;;
    ubuntu_cask_unsupported) printf 'Homebrew cask「%s」僅適用於 macOS，無法在 Ubuntu 安裝。' "${1-}" ;;
    ubuntu_cask_skipped) printf '在 Ubuntu 略過僅適用於 macOS 的 cask「%s」。' "${1-}" ;;
    ubuntu_feature_unsupported) printf '功能「%s」僅適用於 macOS，無法在 Ubuntu 選取。' "${1-}" ;;
    default_shell_dry_run) printf '將會把預設登入 shell 設為 %s' "${1-}" ;;
    default_shell_changed) printf '預設登入 shell 已設為 %s，新的 Ubuntu 工作階段才會生效。' "${1-}" ;;
    ubuntu_dry_run_needs_tools) printf '預覽在此停止：預覽設定檔需要 jq 和系統的 Node.js，實際執行時會由 apt 安裝。' ;;
    *) return 64 ;;
  esac
}

message() {
  case "$LANGUAGE" in
    zh-TW|zh_TW) message_zh_tw "$@" ;;
    *) message_en "$@" ;;
  esac
}

die() {
  err_pfx=$(message error_prefix 2>/dev/null) || err_pfx='Error'
  msg=$(message "$@" 2>/dev/null) || msg="$*"
  printf '%s: %s\n' "$err_pfx" "$msg" >&2
  exit 1
}

trim_whitespace() {
  var=$1
  while case "$var" in [[:space:]]*) var="${var#[[:space:]]}"; true ;; *) false ;; esac; do :; done
  while case "$var" in *[[:space:]]) var="${var%[[:space:]]}"; true ;; *) false ;; esac; do :; done
  printf '%s' "$var"
}

validate_langs() {
  test -n "$SELECTED_LANGS" || return 0
  cur="$SELECTED_LANGS"
  deduped_langs=''
  seen_langs=''
  while :; do
    has_more=0
    case "$cur" in
      *,*)
        part="${cur%%,*}"
        cur="${cur#*,}"
        has_more=1
        ;;
      *)
        part="$cur"
        cur=''
        ;;
    esac
    trimmed=$(trim_whitespace "$part")
    test -n "$trimmed" || die invalid_lang '<empty>'
    is_valid_lang "$trimmed" || die invalid_lang "$trimmed"
    case " $seen_langs " in
      *" $trimmed "*) ;;
      *)
        if test -z "$seen_langs"; then
          seen_langs="$trimmed"
          deduped_langs="$trimmed"
        else
          seen_langs="$seen_langs $trimmed"
          deduped_langs="$deduped_langs,$trimmed"
        fi
        ;;
    esac
    test "$has_more" -eq 0 && break
  done
  SELECTED_LANGS="$deduped_langs"
}

validate_agents() {
  test -n "$SELECTED_AGENTS" || return 0
  cur="$SELECTED_AGENTS"
  deduped_agents=''
  seen_agents=''
  while :; do
    has_more=0
    case "$cur" in
      *,*)
        part="${cur%%,*}"
        cur="${cur#*,}"
        has_more=1
        ;;
      *)
        part="$cur"
        cur=''
        ;;
    esac
    trimmed=$(trim_whitespace "$part")
    test -n "$trimmed" || die invalid_agent '<empty>'
    is_valid_agent "$trimmed" || die invalid_agent "$trimmed"
    case " $seen_agents " in
      *" $trimmed "*) ;;
      *)
        if test -z "$seen_agents"; then
          seen_agents="$trimmed"
          deduped_agents="$trimmed"
        else
          seen_agents="$seen_agents $trimmed"
          deduped_agents="$deduped_agents,$trimmed"
        fi
        ;;
    esac
    test "$has_more" -eq 0 && break
  done
  SELECTED_AGENTS="$deduped_agents"
}

validate_prompt_options() {
  if test -n "${SELECTED_MULTILINE-}"; then
    case "$SELECTED_MULTILINE" in
      true|false) ;;
      *) die invalid_boolean '--multiline' "$SELECTED_MULTILINE" ;;
    esac
  fi
  if test -n "${SELECTED_SHOW_TIME-}"; then
    case "$SELECTED_SHOW_TIME" in
      true|false) ;;
      *) die invalid_boolean '--show-time' "$SELECTED_SHOW_TIME" ;;
    esac
  fi
}

parse_args() {
  prev=''
  for arg in "$@"; do
    case "$prev" in
      --lang)
        case "$arg" in
          en|zh-TW) LANGUAGE="$arg" ;;
        esac
        prev=''
        ;;
      *)
        case "$arg" in
          --lang=en) LANGUAGE='en' ;;
          --lang=zh-TW) LANGUAGE='zh-TW' ;;
          --lang) prev='--lang' ;;
        esac
        ;;
    esac
  done

  selection_count=0
  repo_explicit=0
  ref_explicit=0
  tree_ref=''
  while test $# -gt 0; do
    arg=$1
    shift
    case "$arg" in
      -h|--help)
        usage
        exit 0
        ;;
      --prompt|--prompt=*)
        if test "$arg" = '--prompt'; then
          test $# -gt 0 || die missing_option_value '--prompt'
          val=$1
          shift
        else
          val=${arg#--prompt=}
        fi
        test -n "$val" || die missing_option_value '--prompt'
        SELECTION_MODE='prompt'
        SELECTION_VALUE="$val"
        selection_count=$((selection_count + 1))
        ;;
      --profile|--profile=*)
        if test "$arg" = '--profile'; then
          test $# -gt 0 || die missing_option_value '--profile'
          val=$1
          shift
        else
          val=${arg#--profile=}
        fi
        test -n "$val" || die missing_option_value '--profile'
        SELECTION_MODE='profile'
        SELECTION_VALUE="$val"
        selection_count=$((selection_count + 1))
        ;;
      --groups|--groups=*)
        if test "$arg" = '--groups'; then
          test $# -gt 0 || die missing_option_value '--groups'
          val=$1
          shift
        else
          val=${arg#--groups=}
        fi
        test -n "$val" || die missing_option_value '--groups'
        SELECTION_MODE='groups'
        SELECTION_VALUE="$val"
        selection_count=$((selection_count + 1))
        ;;
      --interactive)
        SELECTION_MODE='interactive'
        SELECTION_VALUE=''
        selection_count=$((selection_count + 1))
        ;;
      --all)
        SELECTION_MODE='all'
        SELECTION_VALUE=''
        selection_count=$((selection_count + 1))
        ;;
      --repo|--repo=*)
        if test "$arg" = '--repo'; then
          test $# -gt 0 || die missing_option_value '--repo'
          val=$1
          shift
        else
          val=${arg#--repo=}
        fi
        test -n "$val" || die missing_option_value '--repo'
        case "$val" in
          */tree/*)
            tree_ref=${val#*/tree/}
            test -n "$tree_ref" || die invalid_repository "$val"
            val=${val%%/tree/*}
            ;;
        esac
        REPOSITORY="$val"
        repo_explicit=1
        ;;
      --ref|--ref=*)
        if test "$arg" = '--ref'; then
          test $# -gt 0 || die missing_option_value '--ref'
          val=$1
          shift
        else
          val=${arg#--ref=}
        fi
        test -n "$val" || die missing_option_value '--ref'
        REQUESTED_REF="$val"
        ref_explicit=1
        ;;
      --dir|--dir=*)
        if test "$arg" = '--dir'; then
          test $# -gt 0 || die missing_option_value '--dir'
          val=$1
          shift
        else
          val=${arg#--dir=}
        fi
        test -n "$val" || die missing_option_value '--dir'
        CHECKOUT_DIR="$val"
        ;;
      --lang|--lang=*)
        if test "$arg" = '--lang'; then
          test $# -gt 0 || die missing_option_value '--lang'
          val=$1
          shift
        else
          val=${arg#--lang=}
        fi
        test -n "$val" || die missing_option_value '--lang'
        case "$val" in
          en|zh-TW) LANGUAGE="$val" ;;
          *) die invalid_language "$val" ;;
        esac
        ;;
      --font|--font=*)
        if test "$arg" = '--font'; then
          test $# -gt 0 || die missing_option_value '--font'
          val=$1
          shift
        else
          val=${arg#--font=}
        fi
        test -n "$val" || die missing_option_value '--font'
        SELECTED_FONT="$val"
        ;;
      --multiline|--multiline=*)
        if test "$arg" = '--multiline'; then
          test $# -gt 0 || die missing_option_value '--multiline'
          val=$1
          shift
        else
          val=${arg#--multiline=}
        fi
        test -n "$val" || die missing_option_value '--multiline'
        case "$val" in
          true|false) SELECTED_MULTILINE="$val" ;;
          *) die invalid_boolean '--multiline' "$val" ;;
        esac
        ;;
      --show-time|--show-time=*)
        if test "$arg" = '--show-time'; then
          test $# -gt 0 || die missing_option_value '--show-time'
          val=$1
          shift
        else
          val=${arg#--show-time=}
        fi
        test -n "$val" || die missing_option_value '--show-time'
        case "$val" in
          true|false) SELECTED_SHOW_TIME="$val" ;;
          *) die invalid_boolean '--show-time' "$val" ;;
        esac
        ;;
      --brew|--brew=*)
        if test "$arg" = '--brew'; then
          test $# -gt 0 || die missing_option_value '--brew'
          val=$1
          shift
        else
          val=${arg#--brew=}
        fi
        test -n "$val" || die missing_option_value '--brew'
        SELECTED_BREW="$val"
        ;;
      --langs|--langs=*)
        if test "$arg" = '--langs'; then
          test $# -gt 0 || die missing_option_value '--langs'
          val=$1
          shift
        else
          val=${arg#--langs=}
        fi
        test -n "$val" || die missing_option_value '--langs'
        SELECTED_LANGS="$val"
        ;;
      --agents|--agents=*)
        if test "$arg" = '--agents'; then
          test $# -gt 0 || die missing_option_value '--agents'
          val=$1
          shift
        else
          val=${arg#--agents=}
        fi
        test -n "$val" || die missing_option_value '--agents'
        SELECTED_AGENTS="$val"
        ;;
      --features|--features=*)
        if test "$arg" = '--features'; then
          test $# -gt 0 || die missing_option_value '--features'
          val=$1
          shift
        else
          val=${arg#--features=}
        fi
        test -n "$val" || die missing_option_value '--features'
        SELECTED_FEATURES="$val"
        ;;
      --stow-only)
        STOW_ONLY=1
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      --yes)
        ASSUME_YES=1
        ;;
      *)
        die unknown_argument "$arg"
        ;;
    esac
  done

  if test "$selection_count" -gt 1; then
    die selection_conflict
  fi

  if test -n "$tree_ref"; then
    test "$ref_explicit" -eq 0 || die repo_tree_ref_conflict
    REQUESTED_REF="$tree_ref"
    ref_explicit=1
  fi

  if test "$repo_explicit" -eq 1 && test "$ref_explicit" -eq 0; then
    if test "$REPOSITORY" != "$DEFAULT_REPOSITORY"; then
      die custom_repo_requires_ref
    fi
  fi
  validate_langs
  validate_agents
  validate_prompt_options
}

validate_home() {
  detect_platform
  raw_home=${HOME-}
  test -n "$raw_home" || die invalid_home '<empty>'
  case "$raw_home" in
    /*) ;;
    *) die invalid_home "$raw_home" ;;
  esac
  test -d "$raw_home" || die invalid_home "$raw_home"

  physical=$(cd -P -- "$raw_home" 2>/dev/null && pwd -P) || die invalid_home "$raw_home"
  test "$raw_home" = "$physical" || die invalid_home "$raw_home"

  test -r "$raw_home" && test -w "$raw_home" && test -x "$raw_home" || die invalid_home "$raw_home"

  owner_uid=$(stat_field uid "$raw_home") || die invalid_home "$raw_home"
  curr_uid=$(/usr/bin/id -u 2>/dev/null) || die invalid_home "$raw_home"
  test "$owner_uid" = "$curr_uid" || die invalid_home "$raw_home"

  PHYSICAL_HOME="$physical"
  if test -z "$CHECKOUT_DIR"; then
    CHECKOUT_DIR="$PHYSICAL_HOME/.dotfiles"
  fi
  if test -z "$STATE_ROOT"; then
    xdg_state=${XDG_STATE_HOME-}
    if test -n "$xdg_state"; then
      case "$xdg_state" in
        /*) STATE_ROOT="$xdg_state/kaisian" ;;
        *) die invalid_targets "XDG_STATE_HOME must be absolute: $xdg_state" ;;
      esac
    else
      STATE_ROOT="$PHYSICAL_HOME/.local/state/kaisian"
    fi
  fi
}

canonicalize_path() {
  in_path=$1
  test -n "$in_path" || return 1
  case "$in_path" in
    /*) ;;
    *) return 1 ;;
  esac

  old_ifs=$IFS
  IFS='/'
  set -f
  # shellcheck disable=SC2086
  set -- $in_path
  set +f
  IFS=$old_ifs

  curr_dir='/'
  suffix=''
  for seg in "$@"; do
    case "$seg" in
      ''|'.') ;;
      '..')
        if test -z "$suffix"; then
          if test -d "$curr_dir"; then
            curr_dir=$(cd -P -- "$curr_dir/.." 2>/dev/null && pwd -P) || curr_dir='/'
          else
            curr_dir=${curr_dir%/*}
            test -n "$curr_dir" || curr_dir='/'
          fi
        else
          suffix=${suffix%/*}
        fi
        ;;
      *)
        if test -z "$suffix"; then
          next_path="$curr_dir/$seg"
          if test "$curr_dir" = '/'; then
            next_path="/$seg"
          fi
          if test -L "$next_path"; then
            if test -d "$next_path"; then
              curr_dir=$(cd -P -- "$next_path" 2>/dev/null && pwd -P) || curr_dir="$next_path"
            else
              phys_parent=$(cd -P -- "${next_path%/*}" 2>/dev/null && pwd -P) || phys_parent=${next_path%/*}
              base=${next_path##*/}
              suffix="/$base"
              curr_dir="$phys_parent"
            fi
          elif test -d "$next_path"; then
            curr_dir=$(cd -P -- "$next_path" 2>/dev/null && pwd -P) || curr_dir="$next_path"
          else
            suffix="/$seg"
          fi
        else
          suffix="$suffix/$seg"
        fi
        ;;
    esac
  done

  if test "$curr_dir" = '/'; then
    final_path="$suffix"
    test -n "$final_path" || final_path='/'
  else
    final_path="$curr_dir$suffix"
  fi
  printf '%s\n' "$final_path"
}

check_path_overlap_with_lock() {
  target_path=$1
  test -n "$target_path" || return 0

  canon_target=$(canonicalize_path "$target_path") || die unsafe_path_overlap "$target_path" "$LOCK_DIR"
  canon_lock=$(canonicalize_path "$LOCK_DIR") || die unsafe_path_overlap "$target_path" "$LOCK_DIR"

  if test "$canon_target" = "$canon_lock"; then
    die unsafe_path_overlap "$target_path" "$LOCK_DIR"
  fi

  case "$canon_lock" in
    "$canon_target"/*)
      die unsafe_path_overlap "$target_path" "$LOCK_DIR"
      ;;
  esac

  case "$canon_target" in
    "$canon_lock"/*)
      die unsafe_path_overlap "$target_path" "$LOCK_DIR"
      ;;
  esac
}

on_signal() {
  sig=$1
  trap - EXIT HUP INT TERM
  cleanup
  case "$sig" in
    HUP) exit 129 ;;
    INT) exit 130 ;;
    TERM) exit 143 ;;
    *) exit 1 ;;
  esac
}

acquire_lock() {
  detect_platform
  curr_uid=$(/usr/bin/id -u 2>/dev/null) || die lock_failed "$LOCK_DIR"
  LOCK_DIR="$TMP_ROOT/kaisian-$curr_uid.lock"

  test -d "$TMP_ROOT" || die lock_failed "$LOCK_DIR"
  tmp_owner=$(stat_field uid "$TMP_ROOT") || die lock_failed "$LOCK_DIR"
  test "$tmp_owner" = '0' || die lock_failed "$LOCK_DIR"
  test -k "$TMP_ROOT" || die lock_failed "$LOCK_DIR"
  check_path_overlap_with_lock "$CHECKOUT_DIR"
  check_path_overlap_with_lock "$STATE_ROOT"
  if prompt_prefs_requested; then
    if test -n "${XDG_CONFIG_HOME-}"; then
      check_path_overlap_with_lock "$XDG_CONFIG_HOME/zsh/kaisian-prompt.zsh"
    else
      check_path_overlap_with_lock "$PHYSICAL_HOME/.config/zsh/kaisian-prompt.zsh"
    fi
  fi

  if ! ( umask 077 && /bin/mkdir "$LOCK_DIR" 2>/dev/null ); then
    die lock_failed "$LOCK_DIR"
  fi

  RECORDED_LOCK_DEV_INO=$(stat_field devino "$LOCK_DIR")
  if test -z "$RECORDED_LOCK_DEV_INO"; then
    /bin/rmdir "$LOCK_DIR" 2>/dev/null || true
    die lock_failed "$LOCK_DIR"
  fi

  trap 'cleanup' EXIT
  trap 'on_signal HUP' HUP
  trap 'on_signal INT' INT
  trap 'on_signal TERM' TERM

  printf '%s\n' "$$" > "$LOCK_DIR/pid" || die lock_failed "$LOCK_DIR"

  SANDBOX="$LOCK_DIR/sandbox"
  /bin/mkdir -m 0700 "$SANDBOX" 2>/dev/null || die lock_failed "$LOCK_DIR"
  RECORDED_SANDBOX_DEV_INO=$(stat_field devino "$SANDBOX")
  if test -z "$RECORDED_SANDBOX_DEV_INO"; then
    /bin/rmdir "$SANDBOX" 2>/dev/null || true
    die lock_failed "$LOCK_DIR"
  fi

  /bin/mkdir -m 0700 "$SANDBOX/git-home" "$SANDBOX/stow-cwd" "$SANDBOX/stow-home" 2>/dev/null || die lock_failed "$LOCK_DIR"
  : > "$SANDBOX/stow-home/.stow-global-ignore" || die lock_failed "$LOCK_DIR"

  # Re-check path overlap after sandbox exists to ensure symlink-plus-.. cannot bypass lock containment
  check_path_overlap_with_lock "$CHECKOUT_DIR"
  check_path_overlap_with_lock "$STATE_ROOT"
  if prompt_prefs_requested; then
    if test -n "${XDG_CONFIG_HOME-}"; then
      check_path_overlap_with_lock "$XDG_CONFIG_HOME/zsh/kaisian-prompt.zsh"
    else
      check_path_overlap_with_lock "$PHYSICAL_HOME/.config/zsh/kaisian-prompt.zsh"
    fi
  fi
}

cleanup() {
  test -n "$LOCK_DIR" || return 0
  test -n "$RECORDED_LOCK_DEV_INO" || return 0

  curr_lock_dev_ino=$(stat_field devino "$LOCK_DIR" || true)
  if test "$curr_lock_dev_ino" != "$RECORDED_LOCK_DEV_INO"; then
    return 0
  fi

  if test -n "$SANDBOX" && test -n "$RECORDED_SANDBOX_DEV_INO"; then
    curr_sb_dev_ino=$(stat_field devino "$SANDBOX" || true)
    if test "$curr_sb_dev_ino" = "$RECORDED_SANDBOX_DEV_INO"; then
      case "$SANDBOX" in
        "$LOCK_DIR"/*)
          /bin/rm -rf -- "$SANDBOX" 2>/dev/null || true
          ;;
      esac
    fi
  fi

  /bin/rm -f -- "$LOCK_DIR/pid" 2>/dev/null || true
  /bin/rmdir -- "$LOCK_DIR" 2>/dev/null || true
}

discover_executable() {
  name=$1
  test -n "$name" || return 1
  raw_path=$(type -P -- "$name" 2>/dev/null || true)
  if test -z "$raw_path"; then
    old_ifs=$IFS
    IFS=':'
    set -f
    # shellcheck disable=SC2086
    set -- ${PATH-}
    set +f
    IFS=$old_ifs
    for pdir in "$@"; do
      test -n "$pdir" || pdir='.'
      candidate="$pdir/$name"
      if test -f "$candidate" && test -x "$candidate"; then
        raw_path="$candidate"
        break
      fi
    done
  fi
  test -n "$raw_path" || return 1

  case "$raw_path" in
    /*)
      dir_part="${raw_path%/*}"
      file_part="${raw_path##*/}"
      test -n "$dir_part" || dir_part='/'
      abs_dir=$(cd -P -- "$dir_part" 2>/dev/null && pwd -P) || return 1
      if test "$abs_dir" = '/'; then
        abs_path="/$file_part"
      else
        abs_path="$abs_dir/$file_part"
      fi
      ;;
    */*)
      dir_part="${raw_path%/*}"
      file_part="${raw_path##*/}"
      test -n "$dir_part" || dir_part='.'
      abs_dir=$(cd -P -- "$dir_part" 2>/dev/null && pwd -P) || return 1
      if test "$abs_dir" = '/'; then
        abs_path="/$file_part"
      else
        abs_path="$abs_dir/$file_part"
      fi
      ;;
    *)
      abs_dir=$(cd -P -- '.' 2>/dev/null && pwd -P) || return 1
      if test "$abs_dir" = '/'; then
        abs_path="/$raw_path"
      else
        abs_path="$abs_dir/$raw_path"
      fi
      ;;
  esac

  test -n "$abs_path" || return 1
  test -f "$abs_path" || return 1
  test -x "$abs_path" || return 1
  printf '%s\n' "$abs_path"
}

run_git() {
  test -n "$SANDBOX" || die lock_failed 'sandbox not initialized'
  /bin/mkdir -p "$SANDBOX/git-home" 2>/dev/null || true
  if test "${KAISIAN_TESTING-0}" = '1'; then
    git_bin="${KAISIAN_GIT_EXEC:-${GIT_EXEC:-/usr/bin/git}}"
    runner_path="${KAISIAN_RUNNER_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
    /usr/bin/env -i \
      PATH="$runner_path" \
      HOME="$SANDBOX/git-home" \
      LC_ALL=C \
      GIT_CONFIG_NOSYSTEM=1 \
      GIT_CONFIG_GLOBAL=/dev/null \
      GIT_ATTR_NOSYSTEM=1 \
      GIT_TERMINAL_PROMPT=0 \
      GIT_ASKPASS=/usr/bin/false \
      GIT_NO_REPLACE_OBJECTS=1 \
      GIT_ALLOW_PROTOCOL=https \
      ${GIT_INDEX_FILE:+GIT_INDEX_FILE="$GIT_INDEX_FILE"} \
      KAISIAN_TESTING=1 \
      KAISIAN_FAKE_GIT_MAP="${KAISIAN_FAKE_GIT_MAP-}" \
      KAISIAN_GIT_TRACE_LOG="${KAISIAN_GIT_TRACE_LOG-}" \
      KAISIAN_FAKE_GIT_FAIL_ON_CONFIG_ORIGIN="${KAISIAN_FAKE_GIT_FAIL_ON_CONFIG_ORIGIN-}" \
      KAISIAN_FAKE_GIT_FAIL_MARKER="${KAISIAN_FAKE_GIT_FAIL_MARKER-}" \
      "$git_bin" "$@"
  else
    git_bin="${GIT_EXEC:-/usr/bin/git}"
    runner_path='/usr/bin:/bin:/usr/sbin:/sbin'
    /usr/bin/env -i \
      PATH="$runner_path" \
      HOME="$SANDBOX/git-home" \
      LC_ALL=C \
      GIT_CONFIG_NOSYSTEM=1 \
      GIT_CONFIG_GLOBAL=/dev/null \
      GIT_ATTR_NOSYSTEM=1 \
      GIT_TERMINAL_PROMPT=0 \
      GIT_ASKPASS=/usr/bin/false \
      GIT_NO_REPLACE_OBJECTS=1 \
      GIT_ALLOW_PROTOCOL=https \
      ${GIT_INDEX_FILE:+GIT_INDEX_FILE="$GIT_INDEX_FILE"} \
      "$git_bin" "$@"
  fi
}

run_stow() {
  test -n "$SANDBOX" || die lock_failed 'sandbox not initialized'
  /bin/mkdir -p "$SANDBOX/stow-cwd" "$SANDBOX/stow-home" 2>/dev/null || true
  test -f "$SANDBOX/stow-home/.stow-global-ignore" || : > "$SANDBOX/stow-home/.stow-global-ignore"
  if test "${KAISIAN_TESTING-0}" = '1'; then
    stow_bin="${KAISIAN_STOW_EXEC:-${STOW_EXEC:-stow}}"
    runner_path="${KAISIAN_RUNNER_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
  else
    stow_bin="${STOW_EXEC:-stow}"
    runner_path='/usr/bin:/bin:/usr/sbin:/sbin'
  fi
  (
    cd "$SANDBOX/stow-cwd" && \
    /usr/bin/env -i \
      PATH="$runner_path" \
      LC_ALL=C \
      HOME="$SANDBOX/stow-home" \
      "$stow_bin" "$@"
  )
}

get_tool_exec() {
  local formula_prefix candidate
  tool_name=$1
  case "$tool_name" in
    git)
      if test -n "${KAISIAN_GIT_EXEC-}"; then
        printf '%s\n' "$KAISIAN_GIT_EXEC"
        return 0
      elif test "${KAISIAN_GIT_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    stow)
      if test -n "${KAISIAN_STOW_EXEC-}"; then
        printf '%s\n' "$KAISIAN_STOW_EXEC"
        return 0
      elif test "${KAISIAN_STOW_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    fzf)
      if test -n "${KAISIAN_FZF_EXEC-}"; then
        printf '%s\n' "$KAISIAN_FZF_EXEC"
        return 0
      elif test "${KAISIAN_FZF_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    plutil)
      if test -n "${KAISIAN_PLUTIL_EXEC-}"; then
        printf '%s\n' "$KAISIAN_PLUTIL_EXEC"
        return 0
      elif test "${KAISIAN_PLUTIL_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    jq)
      if test -n "${KAISIAN_JQ_EXEC-}"; then
        printf '%s\n' "$KAISIAN_JQ_EXEC"
        return 0
      elif test "${KAISIAN_JQ_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    brew)
      if test -n "${KAISIAN_BREW_EXEC-}"; then
        printf '%s\n' "$KAISIAN_BREW_EXEC"
        return 0
      elif test "${KAISIAN_BREW_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
    mise)
      if test -n "${KAISIAN_MISE_EXEC-}"; then
        printf '%s\n' "$KAISIAN_MISE_EXEC"
        return 0
      elif test "${KAISIAN_MISE_EXEC+x}" = 'x'; then
        return 1
      fi
      ;;
  esac
  raw=$(discover_executable "$tool_name") && {
    printf '%s\n' "$raw"
    return 0
  }
  case "$tool_name" in
    brew)
      if test -f '/opt/homebrew/bin/brew' && test -x '/opt/homebrew/bin/brew'; then
        printf '/opt/homebrew/bin/brew\n'
        return 0
      elif test -f '/usr/local/bin/brew' && test -x '/usr/local/bin/brew'; then
        printf '/usr/local/bin/brew\n'
        return 0
      elif test -f '/home/linuxbrew/.linuxbrew/bin/brew' && test -x '/home/linuxbrew/.linuxbrew/bin/brew'; then
        printf '/home/linuxbrew/.linuxbrew/bin/brew\n'
        return 0
      fi
      ;;
    git|stow|mise)
      # An existing Homebrew can be found by absolute path even before shellenv
      # is loaded. Its formula prefix also works when the tool is not linked.
      test -n "$BREW_EXEC" || return 1
      formula_prefix=$("$BREW_EXEC" --prefix "$tool_name" 2>/dev/null) || return 1
      case "$formula_prefix" in /*) ;; *) return 1 ;; esac
      candidate="$formula_prefix/bin/$tool_name"
      test -f "$candidate" && test -x "$candidate" || return 1
      printf '%s\n' "$candidate"
      return 0
      ;;
  esac
  return 1
}

install_homebrew() {
  if test "$ASSUME_YES" -eq 1; then
    local -x NONINTERACTIVE=1
  fi
  if test -n "${KAISIAN_BREW_INSTALLER-}"; then
    eval "$KAISIAN_BREW_INSTALLER"
  else
    local installer
    installer=$(/usr/bin/curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh) || return 1
    /bin/bash -c "$installer"
  fi
}

bootstrap_prerequisites() {
  # 1. Discover or bootstrap Homebrew
  BREW_EXEC=$(get_tool_exec brew) || true
  if test -z "$BREW_EXEC"; then
    if test "$DRY_RUN" -eq 1; then
      msg=$(message bootstrap_dry_run "Homebrew" 2>/dev/null) || msg="Would bootstrap: Homebrew"
      printf '%s\n' "$msg"
    else
      install_homebrew || die bootstrap_failed 'Homebrew installation failed'
      for brew_prefix_bin in '/opt/homebrew/bin' '/usr/local/bin' '/home/linuxbrew/.linuxbrew/bin'; do
        if test -d "$brew_prefix_bin"; then
          PATH="$brew_prefix_bin:$PATH"
          export PATH
        fi
      done
      BREW_EXEC=$(get_tool_exec brew) || die bootstrap_failed 'Homebrew executable not found after installation'
    fi
  fi

  # Homebrew on Linux is usually off PATH until the user's shell runs
  # brew shellenv; tools it installs (stow, mise) must still be discoverable.
  if test "$PLATFORM" = 'ubuntu' && test -n "$BREW_EXEC" && test -z "${KAISIAN_BREW_EXEC-}"; then
    case ":$PATH:" in
      *":${BREW_EXEC%/*}:"*) ;;
      *)
        PATH="${BREW_EXEC%/*}:$PATH"
        export PATH
        ;;
    esac
  fi

  # 2. Discover git and stow
  GIT_EXEC=$(get_tool_exec git) || true
  STOW_EXEC=$(get_tool_exec stow) || true

  missing_pkgs=''
  if test -z "$GIT_EXEC"; then
    missing_pkgs='git'
  fi
  if test -z "$STOW_EXEC"; then
    if test -z "$missing_pkgs"; then
      missing_pkgs='stow'
    else
      missing_pkgs="$missing_pkgs stow"
    fi
  fi

  if test -n "$missing_pkgs"; then
    if test "$DRY_RUN" -eq 1; then
      msg=$(message bootstrap_dry_run "brew install $missing_pkgs" 2>/dev/null) || msg="Would bootstrap: brew install $missing_pkgs"
      printf '%s\n' "$msg"
    else
      test -n "$BREW_EXEC" || die bootstrap_failed "Homebrew is required to install: $missing_pkgs"
      "$BREW_EXEC" install $missing_pkgs || die bootstrap_failed "brew install $missing_pkgs failed"
      if test "${KAISIAN_GIT_EXEC+x}" = 'x' && test -z "$KAISIAN_GIT_EXEC"; then
        unset KAISIAN_GIT_EXEC
      fi
      if test "${KAISIAN_STOW_EXEC+x}" = 'x' && test -z "$KAISIAN_STOW_EXEC"; then
        unset KAISIAN_STOW_EXEC
      fi
      GIT_EXEC=$(get_tool_exec git) || die bootstrap_failed 'git executable not found after installation'
      STOW_EXEC=$(get_tool_exec stow) || die bootstrap_failed 'stow executable not found after installation'
    fi
  fi
}

# Use the distro's Node for the shared planner, independently of mise selections.
readonly UBUNTU_APT_PACKAGES='build-essential procps curl file git nodejs jq zsh'

bootstrap_ubuntu_packages() {
  dpkg_query_bin=${KAISIAN_DPKG_QUERY_EXEC:-/usr/bin/dpkg-query}
  missing_apt=''
  for apt_pkg in $UBUNTU_APT_PACKAGES; do
    apt_status=$("$dpkg_query_bin" -W -f='${db:Status-Status}' "$apt_pkg" 2>/dev/null || true)
    test "$apt_status" = 'installed' || missing_apt="$missing_apt $apt_pkg"
  done
  missing_apt=${missing_apt# }
  test -n "$missing_apt" || return 0

  if test "$DRY_RUN" -eq 1; then
    msg=$(message bootstrap_dry_run "sudo apt-get install -y $missing_apt" 2>/dev/null) || msg="Would bootstrap: sudo apt-get install -y $missing_apt"
    printf '%s\n' "$msg"
    return 0
  fi
  msg=$(message bootstrap_tools_installing "$missing_apt" 2>/dev/null) || msg="Installing missing tools: $missing_apt"
  printf '%s\n' "$msg"
  sudo_bin=${KAISIAN_SUDO_EXEC:-/usr/bin/sudo}
  "$sudo_bin" /usr/bin/apt-get update || die bootstrap_failed 'apt-get update failed'
  # shellcheck disable=SC2086
  "$sudo_bin" /usr/bin/env DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get install -y $missing_apt || die bootstrap_failed "apt-get install $missing_apt failed"
}

# Ubuntu only: zsh becomes the login shell so new sessions load the stowed zsh
# files. macOS already defaults to zsh and is left alone.
set_default_shell() {
  test "$PLATFORM" = 'ubuntu' || return 0
  test "$UPDATING" -eq 0 || return 0
  zsh_path='/usr/bin/zsh'
  user_name=$(/usr/bin/id -un 2>/dev/null) || die bootstrap_failed 'cannot determine the current user'
  current_shell=$(/usr/bin/getent passwd "$user_name" 2>/dev/null) || current_shell=''
  current_shell=${current_shell##*:}
  test "$current_shell" != "$zsh_path" || return 0

  if test "$DRY_RUN" -eq 1; then
    msg=$(message default_shell_dry_run "$zsh_path" 2>/dev/null) || msg="Would set the default login shell to $zsh_path"
    printf '%s\n' "$msg"
    return 0
  fi
  sudo_bin=${KAISIAN_SUDO_EXEC:-/usr/bin/sudo}
  "$sudo_bin" /usr/bin/chsh -s "$zsh_path" "$user_name" || die bootstrap_failed "chsh -s $zsh_path failed"
  msg=$(message default_shell_changed "$zsh_path" 2>/dev/null) || msg="Default login shell set to $zsh_path"
  printf '%s\n' "$msg"
}

require_prerequisites() {
  detect_platform
  if test "$PLATFORM" = 'ubuntu'; then
    curr_uid=$(/usr/bin/id -u 2>/dev/null) || die ubuntu_root_unsupported
    test "$curr_uid" != '0' || die ubuntu_root_unsupported
    test -z "$SELECTED_FONT" || die ubuntu_font_unsupported
    bootstrap_ubuntu_packages
    if ! JQ_EXEC=$(get_tool_exec jq) || ! test -x /usr/bin/node; then
      test "$DRY_RUN" -eq 1 || die missing_tools 'jq /usr/bin/node'
      bootstrap_prerequisites
      msg=$(message ubuntu_dry_run_needs_tools)
      printf '%s\n' "$msg"
      exit 0
    fi
  else
    PLUTIL_EXEC=$(get_tool_exec plutil) || die missing_tools 'plutil'
  fi

  bootstrap_prerequisites

  if test "$SELECTION_MODE" = 'interactive'; then
    FZF_EXEC=$(get_tool_exec fzf) || die missing_tools 'fzf'
  else
    FZF_EXEC=$(get_tool_exec fzf 2>/dev/null || true)
  fi

  if test "$DRY_RUN" -eq 1 && test -z "$STOW_EXEC"; then
    return 0
  fi

  probe_src="$SANDBOX/stow-probe-src"
  probe_tgt="$SANDBOX/stow-probe-tgt"
  /bin/mkdir -p "$probe_src/pkg1/dot-config/app" "$probe_src/pkg2/excluded" "$probe_tgt" 2>/dev/null || die lock_failed "$SANDBOX"

  # 1. --dotfiles and --no-folding (nested directory structure)
  echo 'test' > "$probe_src/pkg1/dot-testfile"
  echo 'ignoreme' > "$probe_src/pkg1/README"
  echo 'nested' > "$probe_src/pkg1/dot-config/app/dot-nested"
  echo 'obsolete' > "$probe_src/pkg1/dot-obsolete"
  if ! run_stow -d "$probe_src" -t "$probe_tgt" --dotfiles --no-folding pkg1 >/dev/null 2>&1; then
    die unsupported_stow '--dotfiles --no-folding'
  fi
  test -L "$probe_tgt/.testfile" || die unsupported_stow '--dotfiles link creation'
  test -L "$probe_tgt/README" || die unsupported_stow 'built-in-ignore disabling'
  test -d "$probe_tgt/.config" && test ! -L "$probe_tgt/.config" || die unsupported_stow '--no-folding directory creation'
  test -d "$probe_tgt/.config/app" && test ! -L "$probe_tgt/.config/app" || die unsupported_stow '--no-folding nested directory'
  test -L "$probe_tgt/.config/app/.nested" || die unsupported_stow '--no-folding leaf link'
  test -L "$probe_tgt/.obsolete" || die unsupported_stow '--dotfiles link creation'

  # 2. --simulate
  echo 'test2' > "$probe_src/pkg2/dot-test2"
  if ! run_stow -d "$probe_src" -t "$probe_tgt" --dotfiles --no-folding --simulate pkg2 >/dev/null 2>&1; then
    die unsupported_stow '--simulate'
  fi
  test ! -e "$probe_tgt/.test2" || die unsupported_stow '--simulate isolated'

  # 3. Mixed -R / -D with --compat and anchored subtree ignore
  echo 'sub' > "$probe_src/pkg2/excluded/dot-sub"
  /bin/rm -f "$probe_src/pkg1/dot-obsolete"
  if ! run_stow -d "$probe_src" -t "$probe_tgt" --dotfiles --no-folding --compat --ignore='^excluded(/.*)?$' -R pkg2 -D pkg1 >/dev/null 2>&1; then
    die unsupported_stow 'mixed -R/-D --compat'
  fi
  test -L "$probe_tgt/.test2" || die unsupported_stow 'mixed -R restow'
  test ! -e "$probe_tgt/.testfile" || die unsupported_stow 'mixed -D unstow'
  test ! -e "$probe_tgt/.obsolete" && test ! -L "$probe_tgt/.obsolete" || die unsupported_stow '--compat obsolete link deletion'
  test ! -e "$probe_tgt/excluded" || die unsupported_stow 'anchored ignore exclusion'

  /bin/rm -rf -- "$probe_src" "$probe_tgt" 2>/dev/null || true
}

is_pure_ascii() {
  LC_ALL=C
  test -n "${1-}" || return 1
  case "$1" in
    *[!a-zA-Z0-9._:/-]*) return 1 ;;
    *) return 0 ;;
  esac
}

canonicalize_repository() {
  local raw_repo=${1-}
  local rest host_part path_part canon_host old_ifs seg_count seg canon_path owner_part repo_part
  test -n "$raw_repo" || die invalid_repository '<empty>'

  case "$raw_repo" in
    *[!a-zA-Z0-9_./:-]*)
      die invalid_repository "$raw_repo"
      ;;
  esac

  case "$raw_repo" in
    -*|*@*|*\?*|*#*|*%*|*\\*)
      die invalid_repository "$raw_repo"
      ;;
  esac

  case "$raw_repo" in
    *://*)
      case "$raw_repo" in
        https://*) ;;
        *) die invalid_repository "$raw_repo" ;;
      esac
      ;;
    *:*)
      die invalid_repository "$raw_repo"
      ;;
  esac

  if case "$raw_repo" in https://*) true ;; *) false ;; esac; then
    rest=${raw_repo#https://}
    case "$rest" in
      */*)
        host_part=${rest%%/*}
        path_part=/${rest#*/}
        ;;
      *)
        die invalid_repository "$raw_repo"
        ;;
    esac

    case "$host_part" in
      *:*|*@*|'') die invalid_repository "$raw_repo" ;;
    esac
    case "$host_part" in
      *[!a-zA-Z0-9.-]*) die invalid_repository "$raw_repo" ;;
      .*|-*|*.|*-|*..*) die invalid_repository "$raw_repo" ;;
    esac

    canon_host=$(printf '%s' "$host_part" | /usr/bin/tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')

    test -n "$path_part" || die invalid_repository "$raw_repo"
    case "$path_part" in
      /*) ;;
      *) die invalid_repository "$raw_repo" ;;
    esac

    case "$path_part" in
      *//*) die invalid_repository "$raw_repo" ;;
    esac

    case "$path_part" in
      */) path_part=${path_part%/} ;;
    esac
    test -n "$path_part" || die invalid_repository "$raw_repo"

    case "$path_part" in
      *.git) path_part=${path_part%.git} ;;
    esac
    test -n "$path_part" || die invalid_repository "$raw_repo"

    old_ifs=$IFS
    IFS='/'
    set -- $path_part
    IFS=$old_ifs

    seg_count=0
    for seg in "$@"; do
      test -n "$seg" || continue
      seg_count=$((seg_count + 1))
      case "$seg" in
        .|..) die invalid_repository "$raw_repo" ;;
        -*|*@*|*:*) die invalid_repository "$raw_repo" ;;
        *[!a-zA-Z0-9_.-]*) die invalid_repository "$raw_repo" ;;
      esac
    done
    test "$seg_count" -ge 1 || die invalid_repository "$raw_repo"

    canon_path=''
    for seg in "$@"; do
      test -n "$seg" || continue
      canon_path="$canon_path/$seg"
    done

    printf 'https://%s%s\n' "$canon_host" "$canon_path"
    return 0
  else
    case "$raw_repo" in
      *//*) die invalid_repository "$raw_repo" ;;
    esac

    case "$raw_repo" in
      */*)
        owner_part=${raw_repo%%/*}
        repo_part=${raw_repo#*/}
        ;;
      *)
        die invalid_repository "$raw_repo"
        ;;
    esac

    case "$repo_part" in
      */*) die invalid_repository "$raw_repo" ;;
    esac

    case "$repo_part" in
      *.git) repo_part=${repo_part%.git} ;;
    esac

    test -n "$owner_part" || die invalid_repository "$raw_repo"
    test -n "$repo_part" || die invalid_repository "$raw_repo"

    case "$owner_part" in
      .|..|-*|*[!a-zA-Z0-9_.-]*) die invalid_repository "$raw_repo" ;;
    esac
    case "$repo_part" in
      .|..|-*|*[!a-zA-Z0-9_.-]*) die invalid_repository "$raw_repo" ;;
    esac

    printf 'https://github.com/%s/%s\n' "$owner_part" "$repo_part"
    return 0
  fi
}

resolve_remote_ref() {
  local ls_output sha refname peeled_target peeled_sha tag_sha
  local branch_match tag_match tag_peeled_match target_branch target_tag target_tag_peeled is_40_hex
  test -n "$REPOSITORY" || die invalid_repository '<empty>'
  CANONICAL_REPO=$(canonicalize_repository "$REPOSITORY") || exit 1
  test -n "$REQUESTED_REF" || die invalid_ref '<empty>'

  case "$REQUESTED_REF" in
    *[!a-zA-Z0-9_./^{}-]*)
      die invalid_ref "$REQUESTED_REF"
      ;;
    -*|*:*|*..*|*//*|*.lock|*/)
      die invalid_ref "$REQUESTED_REF"
      ;;
  esac

  ls_output=$(run_git ls-remote "$CANONICAL_REPO" 2>/dev/null) || die ref_not_found "$REQUESTED_REF"

  RESOLVED_FETCH_REF=''
  EXPECTED_COMMIT_SHA=''

  if test "$REQUESTED_REF" = 'HEAD'; then
    while IFS="$(printf '\t')" read -r sha refname || test -n "$sha"; do
      if test "$refname" = 'HEAD'; then
        RESOLVED_FETCH_REF='HEAD'
        EXPECTED_COMMIT_SHA="$sha"
        break
      fi
    done << EOF
$ls_output
EOF
    test -n "$RESOLVED_FETCH_REF" || die ref_not_found 'HEAD'
    return 0
  fi

  case "$REQUESTED_REF" in
    refs/heads/*)
      while IFS="$(printf '\t')" read -r sha refname || test -n "$sha"; do
        if test "$refname" = "$REQUESTED_REF"; then
          RESOLVED_FETCH_REF="$REQUESTED_REF"
          EXPECTED_COMMIT_SHA="$sha"
          break
        fi
      done << EOF
$ls_output
EOF
      test -n "$RESOLVED_FETCH_REF" || die ref_not_found "$REQUESTED_REF"
      return 0
      ;;
    refs/tags/*)
      peeled_target="${REQUESTED_REF}^{}"
      peeled_sha=''
      tag_sha=''
      while IFS="$(printf '\t')" read -r sha refname || test -n "$sha"; do
        if test "$refname" = "$peeled_target"; then
          peeled_sha="$sha"
        elif test "$refname" = "$REQUESTED_REF"; then
          tag_sha="$sha"
        fi
      done << EOF
$ls_output
EOF
      if test -n "$peeled_sha"; then
        RESOLVED_FETCH_REF="$REQUESTED_REF"
        EXPECTED_COMMIT_SHA="$peeled_sha"
      elif test -n "$tag_sha"; then
        RESOLVED_FETCH_REF="$REQUESTED_REF"
        EXPECTED_COMMIT_SHA="$tag_sha"
      else
        die ref_not_found "$REQUESTED_REF"
      fi
      return 0
      ;;
  esac

  branch_match=''
  tag_match=''
  tag_peeled_match=''
  target_branch="refs/heads/$REQUESTED_REF"
  target_tag="refs/tags/$REQUESTED_REF"
  target_tag_peeled="refs/tags/${REQUESTED_REF}^{}"

  is_40_hex=0
  case "$REQUESTED_REF" in
    [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
      is_40_hex=1
      ;;
  esac

  while IFS="$(printf '\t')" read -r sha refname || test -n "$sha"; do
    if test "$refname" = "$target_branch"; then
      branch_match="$sha"
    elif test "$refname" = "$target_tag_peeled"; then
      tag_peeled_match="$sha"
    elif test "$refname" = "$target_tag"; then
      tag_match="$sha"
    fi
  done << EOF
$ls_output
EOF

  if test -n "$branch_match" && { test -n "$tag_match" || test -n "$tag_peeled_match"; }; then
    die ambiguous_ref "$REQUESTED_REF"
  fi

  if test -n "$branch_match"; then
    RESOLVED_FETCH_REF="$target_branch"
    EXPECTED_COMMIT_SHA="$branch_match"
    return 0
  fi

  if test -n "$tag_peeled_match"; then
    RESOLVED_FETCH_REF="$target_tag"
    EXPECTED_COMMIT_SHA="$tag_peeled_match"
    return 0
  fi

  if test -n "$tag_match"; then
    RESOLVED_FETCH_REF="$target_tag"
    EXPECTED_COMMIT_SHA="$tag_match"
    return 0
  fi

  if test "$is_40_hex" -eq 1; then
    advertised_sha=''
    while IFS="$(printf '\t')" read -r sha refname || test -n "$sha"; do
      if test "$sha" = "$REQUESTED_REF"; then
        advertised_sha="$sha"
        break
      fi
    done << EOF
$ls_output
EOF
    if test -n "$advertised_sha"; then
      RESOLVED_FETCH_REF="$REQUESTED_REF"
      EXPECTED_COMMIT_SHA="$REQUESTED_REF"
      return 0
    fi
  fi

  die ref_not_found "$REQUESTED_REF"
}

validate_git_admin() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  local is_bare git_dir canon_chk canon_git_dir common_dir canon_common op replace_loose hook_f symlink_f
  test -n "$chk_dir" || die invalid_git_admin 'checkout directory path required'
  test -d "$chk_dir" || die invalid_git_admin "not a directory: $chk_dir"
  test ! -L "$chk_dir" || die invalid_git_admin "checkout directory is a symlink: $chk_dir"

  test -d "$chk_dir/.git" || die invalid_git_admin "missing .git directory: $chk_dir"
  test ! -L "$chk_dir/.git" || die invalid_git_admin ".git is a symlink: $chk_dir"
  test ! -f "$chk_dir/.git" || die invalid_git_admin ".git is a gitfile/linked worktree: $chk_dir"

  is_bare=$(run_git -C "$chk_dir" rev-parse --is-bare-repository 2>/dev/null) || die invalid_git_admin "$chk_dir"
  test "$is_bare" = 'false' || die invalid_git_admin "bare repository not supported: $chk_dir"

  git_dir=$(run_git -C "$chk_dir" rev-parse --absolute-git-dir 2>/dev/null) || die invalid_git_admin "$chk_dir"
  canon_chk=$(canonicalize_path "$chk_dir") || die invalid_git_admin "$chk_dir"
  canon_git_dir=$(canonicalize_path "$git_dir") || die invalid_git_admin "$chk_dir"
  test "$canon_git_dir" = "$canon_chk/.git" || die invalid_git_admin "separate gitdir: $git_dir != $canon_chk/.git"

  common_dir=$(run_git -C "$chk_dir" rev-parse --git-common-dir 2>/dev/null) || die invalid_git_admin "$chk_dir"
  case "$common_dir" in
    /*) ;;
    *) common_dir="$chk_dir/$common_dir" ;;
  esac
  canon_common=$(canonicalize_path "$common_dir") || die invalid_git_admin "$chk_dir"
  test "$canon_common" = "$canon_chk/.git" || die invalid_git_admin "common dir mismatch: $canon_common"

  symlink_f=$(/usr/bin/find "$chk_dir/.git" -type l 2>/dev/null || true)
  test -z "$symlink_f" || die invalid_git_admin "administrative symlink detected: $symlink_f"

  if test -d "$chk_dir/.git/hooks"; then
    for hook_f in "$chk_dir/.git/hooks"/*; do
      test -e "$hook_f" || continue
      case "$hook_f" in
        *.sample) ;;
        *) die invalid_git_admin "active git hook detected: $hook_f" ;;
      esac
    done
  fi

  for op in MERGE_HEAD MERGE_MSG MERGE_MODE rebase-apply rebase-merge CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG sequencer AUTO_MERGE; do
    if test -e "$chk_dir/.git/$op"; then
      die invalid_git_admin "in-progress git operation marker detected: $op"
    fi
  done

  if test -d "$chk_dir/.git/refs/replace"; then
    replace_loose=$(/bin/ls -A "$chk_dir/.git/refs/replace" 2>/dev/null || true)
    test -z "$replace_loose" || die invalid_git_admin 'refs/replace ref detected'
  fi
  if test -f "$chk_dir/.git/packed-refs"; then
    if /usr/bin/grep -Fq 'refs/replace/' "$chk_dir/.git/packed-refs" 2>/dev/null; then
      die invalid_git_admin 'refs/replace ref detected'
    fi
  fi
  test ! -e "$chk_dir/.git/info/grafts" || die invalid_git_admin 'info/grafts detected'
  test ! -e "$chk_dir/.git/info/attributes" || die invalid_git_admin 'info/attributes detected'
  test ! -e "$chk_dir/.git/objects/info/alternates" || die invalid_git_admin 'objects/info/alternates detected'
  return 0
}

validate_git_config() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  local expected_url=${2:-$CANONICAL_REPO}
  local cfg_list key val norm_key canon_val
  local origin_url_count=0 origin_fetch_count=0
  test -n "$chk_dir" || die invalid_git_config 'checkout directory required'

  cfg_list=$(run_git -C "$chk_dir" config --local --list 2>/dev/null) || die invalid_git_config 'failed to read local git config'

  while IFS='=' read -r key val || test -n "$key"; do
    test -n "$key" || continue
    norm_key=$(printf '%s' "$key" | /usr/bin/tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')

    case "$norm_key" in
      core.repositoryformatversion)
        test "$val" = '0' || die invalid_git_config "$key=$val"
        ;;
      core.bare)
        test "$val" = 'false' || die invalid_git_config "$key=$val"
        ;;
      core.logallrefupdates)
        test "$val" = 'true' || die invalid_git_config "$key=$val"
        ;;
      core.filemode|core.ignorecase|core.precomposeunicode)
        case "$val" in
          true|false) ;;
          *) die invalid_git_config "$key=$val" ;;
        esac
        ;;
      core.symlinks)
        test "$val" = 'true' || die invalid_git_config "$key=$val"
        ;;
      core.protecthfs|core.protectntfs)
        test "$val" = 'true' || die invalid_git_config "$key=$val"
        ;;
      remote.origin.url)
        if test -n "$expected_url"; then
          canon_val=$(canonicalize_repository "$val" 2>/dev/null) || die invalid_git_config "$key=$val"
          test "$canon_val" = "$expected_url" || die invalid_git_config "$key=$val"
          origin_url_count=$((origin_url_count + 1))
        fi
        ;;
      remote.origin.fetch)
        test "$val" = '+refs/heads/*:refs/remotes/origin/*' || die invalid_git_config "$key=$val"
        origin_fetch_count=$((origin_fetch_count + 1))
        ;;
      branch.*.remote)
        test "$val" = 'origin' || die invalid_git_config "$key=$val"
        ;;
      branch.*.merge)
        case "$val" in
          refs/heads/*) ;;
          *) die invalid_git_config "$key=$val" ;;
        esac
        ;;
      submodule.*.url)
        canon_val=$(canonicalize_repository "$val" 2>/dev/null) || die invalid_git_config "$key=$val"
        ;;
      submodule.*.active)
        case "$val" in
          true|false) ;;
          *) die invalid_git_config "$key=$val" ;;
        esac
        ;;
      submodule.*.update)
        case "$val" in
          checkout|'') ;;
          *) die invalid_git_config "$key=$val" ;;
        esac
        ;;
      *)
        die invalid_git_config "$key=$val"
        ;;
    esac
  done << EOF
$cfg_list
EOF

  if test -n "$expected_url"; then
    test "$origin_url_count" -eq 1 || die invalid_git_config "expected exactly one remote.origin.url entry (found $origin_url_count)"
    test "$origin_fetch_count" -eq 1 || die invalid_git_config "expected exactly one remote.origin.fetch entry (found $origin_fetch_count)"
  fi

  return 0
}

verify_clean_tree() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  local fresh_idx porcelain_out
  local meta filepath mode entry_type obj_sha actual_sha actual_link expected_link sub_dir sub_head
  test -n "$chk_dir" || die dirty_checkout

  run_git -C "$chk_dir" diff-index --quiet HEAD -- 2>/dev/null || die dirty_checkout

  test -n "$SANDBOX" || die lock_failed 'sandbox not initialized'
  fresh_idx="$SANDBOX/verify-index-$$"
  /bin/rm -f "$fresh_idx" 2>/dev/null || true

  GIT_INDEX_FILE="$fresh_idx" run_git -C "$chk_dir" read-tree HEAD 2>/dev/null || {
    /bin/rm -f "$fresh_idx" 2>/dev/null || true
    die dirty_checkout
  }
  GIT_INDEX_FILE="$fresh_idx" run_git -C "$chk_dir" update-index -q --refresh 2>/dev/null || true
  GIT_INDEX_FILE="$fresh_idx" run_git -C "$chk_dir" diff-index --quiet HEAD -- 2>/dev/null || {
    /bin/rm -f "$fresh_idx" 2>/dev/null || true
    die dirty_checkout
  }
  /bin/rm -f "$fresh_idx" 2>/dev/null || true

  while IFS="$(printf '\t')" read -r meta filepath || test -n "$meta"; do
    test -n "$meta" || continue
    mode=$(printf '%s' "$meta" | /usr/bin/awk '{print $1}')
    entry_type=$(printf '%s' "$meta" | /usr/bin/awk '{print $2}')
    obj_sha=$(printf '%s' "$meta" | /usr/bin/awk '{print $3}')

    case "$entry_type" in
      blob)
        if test "$mode" = '120000'; then
          test -L "$chk_dir/$filepath" || die dirty_checkout
          actual_link=$(/usr/bin/readlink "$chk_dir/$filepath" 2>/dev/null || true)
          expected_link=$(run_git -C "$chk_dir" cat-file blob "$obj_sha" 2>/dev/null || true)
          test "$actual_link" = "$expected_link" || die dirty_checkout
        else
          test -f "$chk_dir/$filepath" && test ! -L "$chk_dir/$filepath" || die dirty_checkout
          if test "$mode" = '100755'; then
            test -x "$chk_dir/$filepath" || die dirty_checkout
          elif test "$mode" = '100644'; then
            test ! -x "$chk_dir/$filepath" || die dirty_checkout
          fi
          actual_sha=$(run_git -C "$chk_dir" hash-object "$chk_dir/$filepath" 2>/dev/null || true)
          test "$actual_sha" = "$obj_sha" || die dirty_checkout
        fi
        ;;
      commit)
        sub_dir="$chk_dir/$filepath"
        test -d "$sub_dir/.git" || die dirty_checkout
        sub_head=$(run_git -C "$sub_dir" rev-parse HEAD 2>/dev/null || true)
        test "$sub_head" = "$obj_sha" || die dirty_checkout
        ;;
    esac
  done << EOF
$(run_git -C "$chk_dir" ls-tree -r HEAD 2>/dev/null)
EOF

  porcelain_out=$(run_git -C "$chk_dir" status --porcelain=v1 --untracked-files=all --ignored=matching --ignore-submodules=none 2>/dev/null) || die dirty_checkout
  test -z "$porcelain_out" || die dirty_checkout

  return 0
}

validate_submodules_spec() {
  local chk_dir=$1
  local commit_sha=$2
  local subm_file subm_list subm_names sname key val prop
  local spath surl supdate canon_surl tree_entry entry_mode entry_type entry_sha
  local manifest_file manifest_groups g_count g_idx g_name first_comp seen_paths seen_p plutil_bin
  local path_count url_count update_count
  local tree_gitlinks tree_gitlink_count has_gitmodules validated_subm_count meta gpath gmode gtype

  test -n "$chk_dir" || return 0
  test -n "$commit_sha" || return 0

  tree_gitlinks=''
  tree_gitlink_count=0
  while IFS="$(printf '\t')" read -r meta gpath || test -n "$meta"; do
    test -n "$meta" || continue
    gmode=$(printf '%s' "$meta" | /usr/bin/awk '{print $1}')
    gtype=$(printf '%s' "$meta" | /usr/bin/awk '{print $2}')
    if test "$gmode" = '160000' && test "$gtype" = 'commit'; then
      tree_gitlinks="$tree_gitlinks $gpath "
      tree_gitlink_count=$((tree_gitlink_count + 1))
    fi
  done << EOF
$(run_git -C "$chk_dir" ls-tree -r "$commit_sha" 2>/dev/null)
EOF

  has_gitmodules=0
  if run_git -C "$chk_dir" cat-file -e "${commit_sha}:.gitmodules" 2>/dev/null; then
    has_gitmodules=1
  fi

  if test "$has_gitmodules" -eq 0; then
    if test "$tree_gitlink_count" -gt 0; then
      die invalid_submodule "gitlink present in commit tree without .gitmodules"
    fi
    return 0
  fi

  test -n "$SANDBOX" || die lock_failed 'sandbox not initialized'
  subm_file="$SANDBOX/gitmodules-spec-$$"
  run_git -C "$chk_dir" cat-file blob "${commit_sha}:.gitmodules" > "$subm_file" 2>/dev/null || {
    /bin/rm -f "$subm_file" 2>/dev/null || true
    die invalid_submodule 'failed to extract .gitmodules from commit'
  }

  subm_list=$(run_git config --file "$subm_file" --list 2>/dev/null) || {
    /bin/rm -f "$subm_file" 2>/dev/null || true
    die invalid_submodule 'failed to parse .gitmodules'
  }
  /bin/rm -f "$subm_file" 2>/dev/null || true

  manifest_groups=''
  if run_git -C "$chk_dir" cat-file -e "${commit_sha}:.kaisian.json" 2>/dev/null; then
    manifest_file="$SANDBOX/manifest-spec-$$"
    run_git -C "$chk_dir" cat-file blob "${commit_sha}:.kaisian.json" > "$manifest_file" 2>/dev/null || true
    if test "$PLATFORM" = 'ubuntu'; then
      manifest_groups=$("$JQ_EXEC" -er '" " + ([.groups[].name] | join(" ")) + " "' "$manifest_file") ||
        die invalid_submodule 'cannot read manifest groups before checking submodule paths'
    elif test -f "$manifest_file"; then
      if test "${KAISIAN_TESTING-0}" = '1'; then
        plutil_bin="${KAISIAN_PLUTIL_EXEC:-${PLUTIL_EXEC:-/usr/bin/plutil}}"
      else
        plutil_bin="${PLUTIL_EXEC:-/usr/bin/plutil}"
      fi
      if "$plutil_bin" -convert json -o /dev/null -- "$manifest_file" 2>/dev/null; then
        g_count=$("$plutil_bin" -extract groups raw "$manifest_file" 2>/dev/null || echo 0)
        g_idx=0
        while test "$g_idx" -lt "$g_count"; do
          g_name=$("$plutil_bin" -extract "groups.$g_idx.name" raw "$manifest_file" 2>/dev/null || true)
          if test -n "$g_name"; then
            manifest_groups="$manifest_groups $g_name "
          fi
          g_idx=$((g_idx + 1))
        done
      fi
    fi
    /bin/rm -f "$manifest_file" 2>/dev/null || true
  fi

  subm_names=''
  while IFS='=' read -r key val || test -n "$key"; do
    test -n "$key" || continue
    case "$key" in
      submodule.*.path|submodule.*.url|submodule.*.update)
        sname=${key#submodule.}
        prop=${sname##*.}
        sname=${sname%.*}
        case "$sname" in
          *[!a-zA-Z0-9_.-]*|-*|''|.*) die invalid_submodule "invalid submodule name: $sname" ;;
        esac
        case " $subm_names " in
          *" $sname "*) ;;
          *) subm_names="$subm_names $sname" ;;
        esac
        ;;
      submodule.*)
        die invalid_submodule "unallowed submodule key '$key'"
        ;;
      *)
        die invalid_submodule "unallowed non-submodule key '$key'"
        ;;
    esac
  done << EOF
$subm_list
EOF

  seen_paths=''
  validated_subm_count=0
  for sname in $subm_names; do
    test -n "$sname" || continue

    spath=''
    surl=''
    supdate=''
    path_count=0
    url_count=0
    update_count=0

    while IFS='=' read -r key val || test -n "$key"; do
      case "$key" in
        submodule."$sname".path)
          spath="$val"
          path_count=$((path_count + 1))
          ;;
        submodule."$sname".url)
          surl="$val"
          url_count=$((url_count + 1))
          ;;
        submodule."$sname".update)
          supdate="$val"
          update_count=$((update_count + 1))
          ;;
      esac
    done << EOF
$subm_list
EOF

    test "$path_count" -eq 1 || die invalid_submodule "submodule '$sname' path count must be 1 (found $path_count)"
    test "$url_count" -eq 1 || die invalid_submodule "submodule '$sname' url count must be 1 (found $url_count)"
    test "$update_count" -le 1 || die invalid_submodule "duplicate update key in submodule '$sname'"

    case "$supdate" in
      ''|checkout) ;;
      *) die invalid_submodule "unallowed update mode '$supdate' for submodule $sname" ;;
    esac

    case "$spath" in
      *[!a-zA-Z0-9_./-]*|*[[:space:]]*|*[[:cntrl:]]*|*\\*|*\*|*\?*|*\[*|*\]*|*~*)
        die invalid_submodule "unallowed characters in submodule path '$spath'"
        ;;
      /*|*/|..|../|../*|*/..|*/../*|*//*)
        die invalid_submodule "uncontained submodule path '$spath'"
        ;;
    esac

    old_ifs=$IFS
    IFS='/'
    set -- $spath
    IFS=$old_ifs
    for comp in "$@"; do
      test -n "$comp" || die invalid_submodule "empty component in submodule path '$spath'"
      case "$comp" in
        .|..) die invalid_submodule "relative segment in submodule path '$spath'" ;;
        *[!a-zA-Z0-9_.-]*) die invalid_submodule "invalid character in submodule component '$comp'" ;;
      esac
    done

    first_comp=${spath%%/*}
    if test -n "$manifest_groups"; then
      case "$manifest_groups" in
        *" $first_comp "*)
          die invalid_submodule "submodule root inside selectable package: $spath"
          ;;
      esac
    fi

    for seen_p in $seen_paths; do
      if test "$seen_p" = "$spath"; then
        die invalid_submodule "duplicate submodule path: $spath"
      fi
      case "$spath" in
        "$seen_p"/*) die invalid_submodule "overlapping submodule paths: '$seen_p' and '$spath'" ;;
      esac
      case "$seen_p" in
        "$spath"/*) die invalid_submodule "overlapping submodule paths: '$seen_p' and '$spath'" ;;
      esac
    done
    seen_paths="$seen_paths $spath"

    canon_surl=$(canonicalize_repository "$surl") || die invalid_submodule "invalid submodule url: $surl"

    if test -e "$chk_dir/$spath" || test -L "$chk_dir/$spath"; then
      if test -d "$chk_dir/$spath" && test ! -L "$chk_dir/$spath" && test -d "$chk_dir/$spath/.git" && test ! -L "$chk_dir/$spath/.git"; then
        :
      else
        die invalid_git_admin "existing path is not an initialized submodule repository: $chk_dir/$spath"
      fi
    fi

    tree_entry=$(run_git -C "$chk_dir" ls-tree "$commit_sha" "$spath" 2>/dev/null || true)
    test -n "$tree_entry" || die invalid_submodule "submodule path not found in commit tree: $spath"

    entry_mode=$(printf '%s' "$tree_entry" | /usr/bin/awk '{print $1}')
    entry_type=$(printf '%s' "$tree_entry" | /usr/bin/awk '{print $2}')
    entry_sha=$(printf '%s' "$tree_entry" | /usr/bin/awk '{print $3}')

    test "$entry_mode" = '160000' || die invalid_submodule "not a gitlink: $spath ($entry_mode)"
    test "$entry_type" = 'commit' || die invalid_submodule "not a commit object: $spath ($entry_type)"
    test -n "$entry_sha" || die invalid_submodule "missing commit SHA for gitlink: $spath"

    validated_subm_count=$((validated_subm_count + 1))
  done

  test "$validated_subm_count" -eq "$tree_gitlink_count" || die invalid_submodule "gitlink count in commit tree does not match .gitmodules ($tree_gitlink_count != $validated_subm_count)"

  return 0
}

initialize_submodules() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  local subm_file subm_list subm_names key val sname spath surl supdate canon_surl
  local tree_entry entry_sha child_dir child_head child_fetched_sha
  test -n "$chk_dir" || return 0

  run_git -C "$chk_dir" cat-file -e "HEAD:.gitmodules" 2>/dev/null || return 0

  test -n "$SANDBOX" || die lock_failed 'sandbox not initialized'
  subm_file="$SANDBOX/gitmodules-$$"
  run_git -C "$chk_dir" cat-file blob "HEAD:.gitmodules" > "$subm_file" 2>/dev/null || {
    /bin/rm -f "$subm_file" 2>/dev/null || true
    die invalid_submodule 'failed to extract .gitmodules'
  }

  subm_list=$(run_git config --file "$subm_file" --list 2>/dev/null) || {
    /bin/rm -f "$subm_file" 2>/dev/null || true
    die invalid_submodule 'failed to parse .gitmodules'
  }
  /bin/rm -f "$subm_file" 2>/dev/null || true

  subm_names=''
  while IFS='=' read -r key val || test -n "$key"; do
    case "$key" in
      submodule.*.path)
        sname=${key#submodule.}
        sname=${sname%.path}
        case " $subm_names " in
          *" $sname "*) ;;
          *) subm_names="$subm_names $sname" ;;
        esac
        ;;
    esac
  done << EOF
$subm_list
EOF

  for sname in $subm_names; do
    test -n "$sname" || continue

    spath=''
    surl=''
    while IFS='=' read -r key val || test -n "$key"; do
      case "$key" in
        submodule."$sname".path) spath="$val" ;;
        submodule."$sname".url) surl="$val" ;;
      esac
    done << EOF
$subm_list
EOF

    canon_surl=$(canonicalize_repository "$surl") || die invalid_submodule "invalid submodule url: $surl"

    tree_entry=$(run_git -C "$chk_dir" ls-tree HEAD "$spath" 2>/dev/null || true)
    entry_sha=$(printf '%s' "$tree_entry" | /usr/bin/awk '{print $3}')

    child_dir="$chk_dir/$spath"
    if test -d "$child_dir/.git"; then
      validate_git_admin "$child_dir" || die submodule_failed "$sname"
      validate_git_config "$child_dir" "$canon_surl" || die submodule_failed "$sname"
      verify_clean_tree "$child_dir" || die submodule_failed "$sname"

      child_head=$(run_git -C "$child_dir" rev-parse HEAD 2>/dev/null || true)
      if test "$child_head" != "$entry_sha"; then
        run_git -C "$child_dir" fetch --no-tags --depth=1 "$canon_surl" "$entry_sha" >/dev/null 2>&1 || die submodule_failed "$sname"
        child_fetched_sha=$(run_git -C "$child_dir" rev-parse --verify "FETCH_HEAD^{commit}" 2>/dev/null) || die submodule_failed "$sname"
        test "$child_fetched_sha" = "$entry_sha" || die submodule_failed "$sname"
        validate_submodules_spec "$child_dir" "$entry_sha"
        run_git -C "$child_dir" checkout --detach "$entry_sha" -- >/dev/null 2>&1 || die submodule_failed "$sname"
        validate_git_config "$child_dir" "$canon_surl" || die submodule_failed "$sname"
        validate_git_admin "$child_dir" || die submodule_failed "$sname"
      else
        validate_submodules_spec "$child_dir" "$entry_sha"
      fi
    else
      /bin/mkdir -p "$child_dir" 2>/dev/null || true
      run_git init "$child_dir" >/dev/null 2>&1 || die submodule_failed "$sname"
      validate_git_admin "$child_dir" || die submodule_failed "$sname"
      run_git -C "$child_dir" config --local remote.origin.url "$canon_surl" >/dev/null 2>&1 || die submodule_failed "$sname"
      run_git -C "$child_dir" config --local remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*" >/dev/null 2>&1 || die submodule_failed "$sname"

      run_git -C "$child_dir" fetch --no-tags --depth=1 "$canon_surl" "$entry_sha" >/dev/null 2>&1 || die submodule_failed "$sname"
      child_fetched_sha=$(run_git -C "$child_dir" rev-parse --verify "FETCH_HEAD^{commit}" 2>/dev/null) || die submodule_failed "$sname"
      test "$child_fetched_sha" = "$entry_sha" || die submodule_failed "$sname"

      validate_submodules_spec "$child_dir" "$entry_sha"

      run_git -C "$child_dir" checkout --detach "$entry_sha" -- >/dev/null 2>&1 || die submodule_failed "$sname"
      validate_git_config "$child_dir" "$canon_surl" || die submodule_failed "$sname"
      validate_git_admin "$child_dir" || die submodule_failed "$sname"
    fi

    initialize_submodules "$child_dir" || die submodule_failed "$sname"
    verify_clean_tree "$child_dir" || die submodule_failed "$sname"
  done
  return 0
}

initialize_repository() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  local chk_parent
  test -n "$chk_dir" || die git_operation_failed 'checkout directory required'

  case "$chk_dir" in
    /*) ;;
    *) die git_operation_failed "checkout directory must be absolute: $chk_dir" ;;
  esac

  check_path_overlap_with_lock "$chk_dir"

  test -n "$CANONICAL_REPO" || die invalid_repository 'canonical repository not set'
  test -n "$RESOLVED_FETCH_REF" || die invalid_ref 'fetch ref not resolved'

  chk_parent=$(/usr/bin/dirname "$chk_dir")
  test -d "$chk_parent" || /bin/mkdir -p "$chk_parent" 2>/dev/null || die git_operation_failed "failed to create $chk_parent"

  run_git init "$chk_dir" >/dev/null 2>&1 || die git_operation_failed 'git init failed'
  run_git -C "$chk_dir" config --local remote.origin.url "$CANONICAL_REPO" >/dev/null 2>&1 || die git_operation_failed 'failed to set origin url'
  run_git -C "$chk_dir" config --local remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*" >/dev/null 2>&1 || die git_operation_failed 'failed to set origin fetch'

  run_git -C "$chk_dir" fetch --no-tags --depth=1 "$CANONICAL_REPO" "$RESOLVED_FETCH_REF" >/dev/null 2>&1 || die git_operation_failed 'git fetch failed'

  RESOLVED_COMMIT=$(run_git -C "$chk_dir" rev-parse --verify "FETCH_HEAD^{commit}" 2>/dev/null) || die git_operation_failed 'failed to peel FETCH_HEAD'
  test "$RESOLVED_COMMIT" = "$EXPECTED_COMMIT_SHA" || die git_operation_failed "fetched commit mismatch: $RESOLVED_COMMIT != $EXPECTED_COMMIT_SHA"

  validate_submodules_spec "$chk_dir" "$RESOLVED_COMMIT"

  validate_git_admin "$chk_dir"
  validate_git_config "$chk_dir"

  run_git -C "$chk_dir" checkout --detach "$RESOLVED_COMMIT" -- >/dev/null 2>&1 || die git_operation_failed 'git checkout failed'

  initialize_submodules "$chk_dir"

  validate_git_admin "$chk_dir"
  validate_git_config "$chk_dir"
  verify_clean_tree "$chk_dir"

  return 0
}

update_repository() {
  local chk_dir=${1:-$CHECKOUT_DIR}
  test -n "$chk_dir" || die git_operation_failed 'checkout directory required'

  case "$chk_dir" in
    /*) ;;
    *) die git_operation_failed "checkout directory must be absolute: $chk_dir" ;;
  esac

  check_path_overlap_with_lock "$chk_dir"

  validate_git_admin "$chk_dir"
  validate_git_config "$chk_dir"
  verify_clean_tree "$chk_dir"

  test -n "$CANONICAL_REPO" || die invalid_repository 'canonical repository not set'
  test -n "$RESOLVED_FETCH_REF" || die invalid_ref 'fetch ref not resolved'

  run_git -C "$chk_dir" fetch --no-tags --depth=1 "$CANONICAL_REPO" "$RESOLVED_FETCH_REF" >/dev/null 2>&1 || die git_operation_failed 'git fetch failed'

  RESOLVED_COMMIT=$(run_git -C "$chk_dir" rev-parse --verify "FETCH_HEAD^{commit}" 2>/dev/null) || die git_operation_failed 'failed to peel FETCH_HEAD'
  test "$RESOLVED_COMMIT" = "$EXPECTED_COMMIT_SHA" || die git_operation_failed "fetched commit mismatch: $RESOLVED_COMMIT != $EXPECTED_COMMIT_SHA"

  validate_submodules_spec "$chk_dir" "$RESOLVED_COMMIT"
  run_git -C "$chk_dir" checkout --detach "$RESOLVED_COMMIT" -- >/dev/null 2>&1 || die git_operation_failed 'git checkout failed'
  initialize_submodules "$chk_dir"

  validate_git_admin "$chk_dir"
  validate_git_config "$chk_dir"
  verify_clean_tree "$chk_dir"

  return 0
}


is_valid_brew_name() {
  token=$1
  test -n "$token" || return 1
  test ${#token} -le 64 || return 1
  case "$token" in
    *..*) return 1 ;;
    [!abcdefghijklmnopqrstuvwxyz0123456789]*) return 1 ;;
    *[!abcdefghijklmnopqrstuvwxyz0123456789._@+-]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_valid_lang() {
  token=$1
  test -n "$token" || return 1
  test ${#token} -le 64 || return 1
  case "$token" in
    *..*) return 1 ;;
    [!abcdefghijklmnopqrstuvwxyz0123456789]*) return 1 ;;
    *[!abcdefghijklmnopqrstuvwxyz0123456789._@+-]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_valid_agent() {
  case "${1-}" in
    codex|claude|pi|omp|agy) return 0 ;;
    *) return 1 ;;
  esac
}

agent_install_spec() {
  case "${1-}" in
    codex)
      AGENT_URL='https://chatgpt.com/codex/install.sh'
      AGENT_SHELL='/bin/sh'
      AGENT_CMD='curl -fsSL https://chatgpt.com/codex/install.sh | sh'
      if test "$ASSUME_YES" -eq 1; then
        AGENT_CMD='curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh'
      fi
      ;;
    claude)
      AGENT_URL='https://claude.ai/install.sh'
      AGENT_SHELL='/bin/bash'
      AGENT_CMD='curl -fsSL https://claude.ai/install.sh | bash'
      ;;
    pi)
      AGENT_URL='https://pi.dev/install.sh'
      AGENT_SHELL='/bin/sh'
      AGENT_CMD='curl -fsSL https://pi.dev/install.sh | sh'
      ;;
    omp)
      AGENT_URL='https://omp.sh/install'
      AGENT_SHELL='/bin/sh'
      AGENT_CMD='curl -fsSL https://omp.sh/install | sh'
      ;;
    agy)
      AGENT_URL='https://antigravity.google/cli/install.sh'
      AGENT_SHELL='/bin/bash'
      AGENT_CMD='curl -fsSL https://antigravity.google/cli/install.sh | bash'
      ;;
    *)
      return 1
      ;;
  esac
  return 0
}

has_control_char() {
  (
    LC_ALL=C
    case "$1" in
      *[[:cntrl:]]*) exit 0 ;;
      *) exit 1 ;;
    esac
  )
}


plan_manifest() {
  local manifest="${1-}" checkout="${2:-${CHECKOUT_DIR:-}}" result tty=0 fzf="$FZF_EXEC" arg
  local -a diagnostic=()
  test -n "$manifest" || die invalid_manifest path_required
  test -f "$manifest" && test -r "$manifest" || die invalid_manifest file_not_found "$manifest"
  if test -z "$checkout"; then
    case "$manifest" in */*) checkout="${manifest%/*}";; *) checkout='.';; esac
  fi
  test -d "$checkout" || die invalid_manifest checkout_dir_not_found "$checkout"
  test -n "$SANDBOX" && test -d "$SANDBOX" || die lock_failed "$SANDBOX"
  if test "$SELECTION_MODE" = interactive; then
    if test "${KAISIAN_TESTING-0}" = 1 && test -n "${KAISIAN_TESTING_TTY-}"; then
      tty="$KAISIAN_TESTING_TTY"
    elif ( : < /dev/tty && : > /dev/tty ) 2>/dev/null; then
      tty=1
    fi
    if test "${KAISIAN_TESTING-0}" = 1; then
      fzf="${KAISIAN_FZF_EXEC:-$FZF_EXEC}"
    fi
  fi

  result=$(run_manifest_planner "$manifest" "$checkout" "$SANDBOX" \
    "$SELECTION_MODE" "$SELECTION_VALUE" "$LANGUAGE" "$tty" "$fzf") || die planner_failed
  case "$result" in
    ok) return 0 ;;
    cancel) cleanup; exit 0 ;;
    error)
      while IFS= read -r -d '' arg; do diagnostic+=("$arg"); done < "$SANDBOX/plan.error"
      die "${diagnostic[@]}" ;;
    *) die planner_failed ;;
  esac
}

run_manifest_planner() {
  local -a runtime=(/usr/bin/osascript -l JavaScript)
  if test "$PLATFORM" = 'ubuntu'; then
    runtime=(/usr/bin/env -u NODE_OPTIONS -u NODE_PATH /usr/bin/node --input-type=commonjs)
  fi
  "${runtime[@]}" - "$@" <<'KAISIAN_PLANNER_JS'
// BEGIN generated planner
// Validate the checkout's JSON before its values cross into shell/TSV consumers.
function parseManifest(text, isPackageDirectory, tables, isCheckoutFile) {
  function invalid(reason, ...args) { fail('invalid_manifest', reason, ...args); }
  function has(obj, key) { return Object.prototype.hasOwnProperty.call(obj, key); }
  function record(value, reason, ...args) {
    if (value === null || typeof value !== 'object' || Array.isArray(value)) invalid(reason, ...args);
    return value;
  }
  function array(value, reason, ...args) {
    if (!Array.isArray(value)) invalid(reason, ...args);
    return value;
  }
  function required(obj, key, reason, ...args) {
    if (!has(obj, key)) invalid(reason, ...args);
    return obj[key];
  }
  function keys(obj, allowed, reason, ...args) {
    if (Object.keys(obj).some(key => !allowed.includes(key))) invalid(reason, ...args);
  }
  function unique(seen, value, reason) {
    if (seen.has(value)) invalid(reason, value);
    seen.add(value);
  }
  function flag(obj, key, reason, ...args) {
    if (!has(obj, key)) return 0;
    if (typeof obj[key] !== 'boolean') invalid(reason, ...args);
    return obj[key] ? 1 : 0;
  }

  const asciiToken = /^[A-Za-z0-9._@+-]+$/;
  const legacyName = /^[a-z][a-z0-9_-]*$/;
  const control = /[\x00-\x1f\x7f]/;
  function token(value, reason, index, pattern = asciiToken) {
    if (typeof value !== 'string') invalid(reason, index);
    if (!pattern.test(value)) invalid(reason, value);
    return value;
  }
  function fieldText(value, emptyReason, controlReason, owner) {
    if (typeof value !== 'string' || !value.length) invalid(emptyReason, owner);
    if (control.test(value)) invalid(controlReason, owner);
  }
  function localized(value, field, owner) {
    record(value, field === 'notes' ? 'feature_invalid_notes' : 'description_not_object', owner);
    required(value, 'en', field + '_missing_en', owner);
    required(value, 'zh-TW', field + '_missing_zhtw', owner);
    keys(value, ['en', 'zh-TW'], field + '_unknown_key', owner);
    fieldText(value.en, field + '_empty_en', field + '_control_char', owner);
    fieldText(value['zh-TW'], field + '_empty_zhtw', field + '_control_char', owner);
  }

  let manifest;
  try { manifest = JSON.parse(text); } catch (error) { invalid('malformed_syntax'); }

  // JSON.parse cannot distinguish 1 from 1.0 or retain all 64-bit hotkey IDs.
  // Only for such inputs, keep the original number spellings alongside the parsed types.
  let spellings;
  if (/\d(?:[.eE]|\d{15})/.test(text)) {
    const stringsOrNumbers = /"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g;
    spellings = JSON.parse(text.replace(stringsOrNumbers, s => s[0] === '"' ? s : '"' + s + '"'));
  }
  function integer(value, spelling) {
    if (!Number.isInteger(value)) return null;
    if (spelling !== undefined && /[.eE]/.test(spelling)) return null;
    if (Number.isSafeInteger(value)) return value;
    const digits = spelling.replace(/^-/, '');
    const limit = value < 0 ? '9223372036854775808' : '18446744073709551615';
    return digits.length < limit.length || (digits.length === limit.length && digits <= limit) ? spelling : null;
  }
  record(manifest, 'root_not_object');
  const schema = integer(required(manifest, 'schema', 'missing_schema'), spellings && spellings.schema);
  required(manifest, 'groups', 'missing_groups');
  if (schema === null) invalid('schema_not_integer');
  if (schema !== 1 && schema !== 2) invalid('unsupported_schema', schema);
  const rootKeys = ['schema', 'groups', 'profiles'];
  if (schema === 2) rootKeys.push('fonts', 'brew', 'features');
  const unknownKeys = Object.keys(manifest).filter(key => !rootKeys.includes(key));
  if (unknownKeys.length) {
    const residual = Object.create(null);
    for (const key of unknownKeys) residual[key] = manifest[key];
    invalid('unknown_top_key', JSON.stringify(residual));
  }

  for (const key of ['groups', 'fonts', 'brew', 'brew_taps', 'group_brew_deps', 'features',
                     'feature_brew', 'feature_copy', 'feature_hotkeys', 'feature_notes']) {
    tables[key + '.tsv'] = [];
  }

  function preview(lines, groupIndex) {
    array(lines, 'group_preview_not_array', groupIndex).forEach((line, i) => {
      array(line, 'group_preview_line_not_array', groupIndex, i).forEach((seg, j) => {
        record(seg, 'group_preview_segment_not_object', groupIndex, i, j);
        required(seg, 'text', 'group_preview_segment_missing_text', groupIndex, i, j);
        for (const key of ['text', 'color', 'bg']) {
          if (has(seg, key) && typeof seg[key] !== 'string') {
            invalid('group_preview_segment_invalid_' + key, groupIndex, i, j);
          }
        }
        keys(seg, ['text', 'color', 'bg'], 'group_preview_segment_unknown_key', groupIndex, i, j);
      });
    });
  }

  const groups = array(manifest.groups, 'groups_not_array');
  if (!groups.length) invalid('empty_groups');
  const groupNames = new Set();
  const groupKeys = schema === 1 ? ['name', 'description'] : ['name', 'description', 'kind', 'brew', 'preview'];
  groups.forEach((group, i) => {
    record(group, 'group_not_object', i);
    required(group, 'name', 'group_missing_name', i);
    required(group, 'description', 'group_missing_description', i);
    const name = token(group.name, 'group_invalid_name', i, schema === 1 ? legacyName : asciiToken);
    if (name === '.' || name === '..') invalid('group_invalid_name', name);
    if (schema === 2) {
      if (has(group, 'kind') && group.kind !== 'prompt') invalid('group_invalid_kind', i);
      if (has(group, 'brew')) {
        for (const dep of array(group.brew, 'group_invalid_brew', i)) {
          if (typeof dep !== 'string' || !asciiToken.test(dep)) invalid('group_invalid_brew', i);
          tables['group_brew_deps.tsv'].push([name, dep]);
        }
      }
      if (has(group, 'preview')) preview(group.preview, i);
    }
    keys(group, groupKeys, 'group_unknown_key', i);
    unique(groupNames, name, 'group_duplicate_name');
    localized(group.description, 'description', i);
    tables['groups.tsv'].push([name, group.description.en, group.description['zh-TW']]);
  });

  if (has(manifest, 'profiles')) {
    const profiles = record(manifest.profiles, 'profiles_not_object');
    for (const name of Object.keys(profiles)) {
      if (!legacyName.test(name)) invalid('profile_invalid_name', name);
      const members = array(profiles[name], 'profile_not_array', name);
      if (!members.length) invalid('profile_empty', name);
      const seen = new Set();
      members.forEach((member, j) => {
        if (typeof member !== 'string') invalid('profile_unknown_group', name, j);
        if (!groupNames.has(member)) invalid('profile_unknown_group', name, member);
        if (seen.has(member)) invalid('profile_duplicate_group', name, member);
        seen.add(member);
      });
    }
  }

  if (has(manifest, 'fonts')) {
    const fontCasks = new Set();
    array(manifest.fonts, 'fonts_not_array').forEach((font, i) => {
      record(font, 'font_not_object', i);
      const cask = token(required(font, 'cask', 'font_missing_cask', i), 'font_invalid_cask', i);
      unique(fontCasks, cask, 'font_duplicate_cask');
      if (has(font, 'preview') && typeof font.preview !== 'string') invalid('font_invalid_preview', i);
      if (has(font, 'nerd_font') &&
          (typeof font.nerd_font !== 'string' || !font.nerd_font.length ||
           /[^A-Za-z0-9]/.test(font.nerd_font))) {
        invalid('font_invalid_nerd_font', i);
      }
      const family = required(font, 'family', 'font_missing_family', i);
      fieldText(family, 'font_empty_family', 'font_control_char', i);
      localized(required(font, 'description', 'font_missing_description', i), 'description', i);
      keys(font, ['cask', 'family', 'description', 'preview', 'nerd_font'], 'font_unknown_key', i);
      tables['fonts.tsv'].push([cask, family]);
    });
  }
  const brewNames = new Set();
  if (has(manifest, 'brew')) {
    array(manifest.brew, 'brew_not_array').forEach((item, i) => {
      record(item, 'brew_not_object', i);
      const name = token(required(item, 'name', 'brew_missing_name', i), 'brew_invalid_name', i);
      unique(brewNames, name, 'brew_duplicate_name');
      const cask = flag(item, 'cask', 'brew_invalid_cask', i);
      if (has(item, 'tap')) {
        const tap = record(item.tap, 'brew_invalid_tap', i);
        const tapName = required(tap, 'name', 'brew_invalid_tap', i);
        if (typeof tapName !== 'string' || tapName.includes('..') ||
            !/^[a-z0-9][a-z0-9._-]*\/[a-z0-9][a-z0-9._-]*$/.test(tapName)) {
          invalid('brew_invalid_tap', i);
        }
        const trusted = flag(tap, 'trusted', 'brew_invalid_tap', i);
        keys(tap, ['name', 'trusted'], 'brew_invalid_tap', i);
        tables['brew_taps.tsv'].push([name, tapName, trusted]);
      }
      localized(required(item, 'description', 'brew_missing_description', i), 'description', i);
      keys(item, ['name', 'description', 'cask', 'tap'], 'brew_unknown_key', i);
      tables['brew.tsv'].push([name, cask]);
    });
  }
  for (const [group, dep] of tables['group_brew_deps.tsv']) {
    if (!brewNames.has(dep)) invalid('group_unknown_brew', group, dep);
  }

  function featureBrew(items, owner) {
    array(items, 'feature_brew_not_array', owner).forEach((item, i) => {
      record(item, 'feature_brew_not_object', owner, i);
      const name = required(item, 'name', 'feature_brew_missing_name', owner, i);
      if (typeof name !== 'string') invalid('feature_brew_invalid_name', owner, i);
      if (!asciiToken.test(name)) invalid('feature_brew_invalid_name', owner, name);
      const cask = flag(item, 'cask', 'feature_brew_invalid_cask', owner, i);
      keys(item, ['name', 'cask'], 'feature_brew_unknown_key', owner, i);
      tables['feature_brew.tsv'].push([owner, name, cask]);
    });
  }
  function copyPath(item, key, owner, i) {
    const path = required(item, key, 'feature_copy_missing_' + key, owner, i);
    const reason = 'feature_copy_invalid_' + key;
    if (typeof path !== 'string') invalid(reason, owner, i);
    if (!path || control.test(path) || path[0] === '/' || path.split('/').includes('..')) {
      invalid(reason, owner, path || '<empty>');
    }
    return path;
  }
  function featureCopies(items, owner) {
    array(items, 'feature_copy_not_array', owner).forEach((item, i) => {
      record(item, 'feature_copy_not_object', owner, i);
      const from = copyPath(item, 'from', owner, i);
      if (!isCheckoutFile(from)) invalid('feature_copy_invalid_from', owner, from);
      const to = copyPath(item, 'to', owner, i);
      keys(item, ['from', 'to'], 'feature_copy_unknown_key', owner, i);
      tables['feature_copy.tsv'].push([owner, from, to]);
    });
  }
  function featureHotkeys(items, owner, rawItems) {
    array(items, 'feature_hotkeys_not_array', owner).forEach((item, i) => {
      record(item, 'feature_hotkey_not_object', owner, i);
      const raw = rawItems && rawItems[i];
      const id = integer(required(item, 'id', 'feature_hotkey_missing_id', owner, i), raw && raw.id);
      if (id === null || id < 0) invalid('feature_hotkey_invalid_id', owner, i);
      required(item, 'enabled', 'feature_hotkey_invalid_enabled', owner, i);
      const enabled = flag(item, 'enabled', 'feature_hotkey_invalid_enabled', owner, i);
      const row = [owner, id, enabled];
      for (const key of ['ascii', 'keycode', 'modifiers']) {
        const param = has(item, key) ? integer(item[key], raw && raw[key]) : '';
        if (param === null) invalid('feature_hotkey_invalid_param', owner, i, key);
        row.push(param);
      }
      if (enabled && row.includes('')) invalid('feature_hotkey_missing_params', owner, i);
      keys(item, ['id', 'enabled', 'ascii', 'keycode', 'modifiers'], 'feature_hotkey_unknown_key', owner, i);
      tables['feature_hotkeys.tsv'].push(row);
    });
  }

  if (has(manifest, 'features')) {
    const featureNames = new Set();
    array(manifest.features, 'features_not_array').forEach((feature, i) => {
      record(feature, 'feature_not_object', i);
      const name = token(required(feature, 'name', 'feature_missing_name', i), 'feature_invalid_name', i);
      unique(featureNames, name, 'feature_duplicate_name');
      const macos = flag(feature, 'macos', 'feature_invalid_macos', name);
      const desc = required(feature, 'description', 'feature_missing_description', name);
      localized(desc, 'description', name);
      if (has(feature, 'notes')) {
        localized(feature.notes, 'notes', name);
        tables['feature_notes.tsv'].push([name, feature.notes.en, feature.notes['zh-TW']]);
      }
      if (has(feature, 'brew')) featureBrew(feature.brew, name);
      if (has(feature, 'copy')) featureCopies(feature.copy, name);
      if (has(feature, 'hotkeys')) featureHotkeys(feature.hotkeys, name, spellings && spellings.features[i].hotkeys);
      keys(feature, ['name', 'description', 'macos', 'notes', 'brew', 'copy', 'hotkeys'], 'feature_unknown_key', name);
      tables['features.tsv'].push([name, macos, desc.en, desc['zh-TW']]);
    });
  }

  // Never pass an unvalidated path component into the filesystem adapter.
  for (const name of groupNames) {
    if (!isPackageDirectory(name)) invalid('missing_package_dir', name);
  }
  return manifest;
}
// Resolve a validated manifest. Only interactive mode calls choose, with literal fzf lines.
function resolveSelection(manifest, mode, value, language, choose) {
  const groups = manifest.groups;
  const profiles = manifest.profiles;
  const names = new Set(groups.map(group => group.name));
  let wanted;

  function profile(name) {
    return profiles && Object.prototype.hasOwnProperty.call(profiles, name)
      ? profiles[name] : undefined;
  }

  switch (mode) {
    case 'none': {
      const defaults = profile('default');
      wanted = defaults ? new Set(defaults) : names;
      break;
    }
    case 'all':
      wanted = names;
      break;
    case 'profile': {
      if (!value) fail('missing_option_value', '--profile');
      const entries = profile(value);
      if (!entries) fail('unknown_profile', value);
      wanted = new Set(entries);
      break;
    }
    case 'prompt': {
      if (!value) fail('missing_option_value', '--prompt');
      const defaults = profile('default');
      if (!defaults) fail('no_default_profile');
      const prompts = new Set(groups.filter(group => group.kind === 'prompt').map(group => group.name));
      if (!prompts.has(value)) fail('unknown_prompt', value);
      wanted = new Set(defaults.filter(name => !prompts.has(name)));
      wanted.add(value);
      break;
    }
    case 'groups':
      if (!value) fail('missing_option_value', '--groups');
      wanted = new Set();
      for (const part of value.split(',')) {
        const name = part.trim();
        if (!name) fail('empty_group_selection');
        if (!names.has(name)) fail('unknown_group', name);
        wanted.add(name);
      }
      break;
    case 'interactive': {
      const locale = language === 'zh-TW' || language === 'zh_TW' ? 'zh-TW' : 'en';
      const candidates = groups.map(group => group.name + '\t' + group.description[locale]);
      const records = new Set(candidates);
      const lines = choose(candidates);
      if (!lines.length) fail('empty_selection');
      wanted = new Set();
      for (const line of lines) {
        if (!line) fail('fzf_failed', 'empty_record');
        const tab = line.indexOf('\t');
        if (tab !== -1) {
          if (!records.has(line)) fail('fzf_failed', 'invalid_format', line);
          wanted.add(line.slice(0, tab));
        } else {
          // Name-only fzf output uses the legacy lowercase grammar even in schema 2.
          if (!/^[a-z][a-z0-9_-]*$/.test(line)) fail('fzf_failed', 'invalid_format', line);
          if (!names.has(line)) fail('fzf_failed', 'unknown_record', line);
          wanted.add(line);
        }
      }
      break;
    }
    default:
      fail('selection_conflict');
  }

  const selected = [];
  const unselected = [];
  let hasPrompt = false;
  for (const group of groups) {
    if (wanted.has(group.name)) {
      if (group.kind === 'prompt') {
        if (hasPrompt) fail('prompt_conflict');
        hasPrompt = true;
      }
      selected.push(group.name);
    } else {
      unselected.push(group.name);
    }
  }
  return {selected, unselected};
}
// macOS adapter. Only this file uses JXA; manifest and selection rules are plain JS.
class PlanError extends Error {
  constructor(key, args) {
    super(key);
    this.fields = [key, ...args];
  }
}

function fail(key, ...args) {
  throw new PlanError(key, args);
}

function runPlanner(argv, io, canceled) {
  const [manifestPath, checkout, , mode, value, language, tty] = argv;
  function choose(candidates) {
    if (tty !== '1') fail('no_tty');
    return io.choose(candidates);
  }
  try {
    const tables = Object.create(null);
    const text = io.readText(manifestPath);
    if (typeof text !== 'string') fail('invalid_manifest', 'malformed_syntax');
    const manifest = parseManifest(text, io.isPackageDirectory, tables, io.isCheckoutFile);
    const {selected, unselected} = resolveSelection(manifest, mode, value, language, choose);
    for (const name of Object.keys(tables)) {
      io.writeText(name, tables[name].map(row => row.join('\t') + '\n').join(''));
    }
    io.writeText('selected.txt', selected.length ? selected.join('\n') + '\n' : '');
    io.writeText('unselected.txt', unselected.length ? unselected.join('\n') + '\n' : '');
    return 'ok';
  } catch (error) {
    if (error === canceled) return 'cancel';
    if (!(error instanceof PlanError)) throw error;
    // NUL-delimited arguments are read as data by Bash, never as shell code.
    io.writeText('plan.error', error.fields.map(field => String(field).replace(/\0/g, '\\0') + '\0').join(''));
    return 'error';
  }
}

function run(argv) {
  ObjC.import('Foundation');
  const [manifestPath, checkout, sandbox, , , , , fzf] = argv;
  const files = $.NSFileManager.defaultManager;
  const canceled = {};
  const io = {
    readText(path) {
      const text = $.NSString.stringWithContentsOfFileEncodingError($(path), $.NSUTF8StringEncoding, null);
      return ObjC.unwrap(text);
    },
    writeText(name, text) {
      if (!$(text).writeToFileAtomicallyEncodingError($(sandbox + '/' + name), true, $.NSUTF8StringEncoding, null)) {
        throw new Error('Could not write ' + name);
      }
    },
    isPackageDirectory(name) {
      // Inspect the last path component itself, not the target of a symbolic link.
      const attrs = files.attributesOfItemAtPathError($(checkout + '/' + name), null);
      return !attrs.isNil() && ObjC.unwrap(attrs.objectForKey($.NSFileType)) === ObjC.unwrap($.NSFileTypeDirectory);
    },
    isCheckoutFile(path) {
      const resolved = $(checkout + '/' + path).stringByResolvingSymlinksInPath;
      const attrs = files.attributesOfItemAtPathError(resolved, null);
      return !attrs.isNil() && ObjC.unwrap(attrs.objectForKey($.NSFileType)) === ObjC.unwrap($.NSFileTypeRegular);
    },
    choose(candidates) {
      this.writeText('fzf_candidates.txt', candidates.join('\n') + '\n');
      this.writeText('fzf_output.txt', '');
      const input = $.NSFileHandle.fileHandleForReadingAtPath($(sandbox + '/fzf_candidates.txt'));
      const output = $.NSFileHandle.fileHandleForWritingAtPath($(sandbox + '/fzf_output.txt'));
      const task = $.NSTask.alloc.init;
      task.launchPath = $(fzf);
      task.arguments = $(['--multi', '--with-nth=1,2']);
      task.standardInput = input;
      task.standardOutput = output;
      try {
        if (!task.launchAndReturnError(null)) fail('fzf_failed', 127);
        task.waitUntilExit;
      } finally {
        input.closeFile;
        output.closeFile;
      }
      if (task.terminationStatus === 130) throw canceled;
      if (task.terminationStatus !== 0) fail('fzf_failed', task.terminationStatus);
      const text = this.readText(sandbox + '/fzf_output.txt');
      if (typeof text !== 'string') fail('fzf_failed', 'invalid output');
      if (text === '') return [];
      const lines = text.split('\n');
      if (lines[lines.length - 1] === '') lines.pop();
      return lines;
    }
  };
  return runPlanner(argv, io, canceled);
}
// Ubuntu adapter. The shared planner is embedded before this file.
function runNode(argv) {
  const fs = require('fs');
  const path = require('path');
  const childProcess = require('child_process');
  const [manifestPath, checkout, sandbox, , , , tty, fzf] = argv;
  const canceled = {};

  function readText(filename) {
    try {
      return fs.readFileSync(filename, 'utf8');
    } catch (error) {
      fail('invalid_manifest', 'file_not_found', filename);
    }
  }
  function writeText(name, text) {
    fs.writeFileSync(path.join(sandbox, name), text, 'utf8');
  }

  const io = {
    readText,
    writeText,
    isPackageDirectory(name) {
      try {
        return fs.lstatSync(path.join(checkout, name)).isDirectory();
      } catch (error) {
        return false;
      }
    },
    isCheckoutFile(name) {
      try {
        return fs.statSync(path.join(checkout, name)).isFile();
      } catch (error) {
        return false;
      }
    },
    choose(candidates) {
      const inputPath = path.join(sandbox, 'fzf_candidates.txt');
      const outputPath = path.join(sandbox, 'fzf_output.txt');
      writeText('fzf_candidates.txt', candidates.join('\n') + '\n');
      writeText('fzf_output.txt', '');

      let input;
      let output;
      const onInterrupt = () => {};
      process.on('SIGINT', onInterrupt);
      try {
        input = fs.openSync(inputPath, 'r');
        output = fs.openSync(outputPath, 'w');
        const result = childProcess.spawnSync(fzf, ['--multi', '--with-nth=1,2'], {
          stdio: [input, output, 'inherit']
        });
        if (result.error) fail('fzf_failed', 127);
        if (result.status === 130 || result.signal === 'SIGINT') throw canceled;
        if (result.status !== 0) fail('fzf_failed', result.status === null ? 127 : result.status);
      } finally {
        process.removeListener('SIGINT', onInterrupt);
        if (input !== undefined) fs.closeSync(input);
        if (output !== undefined) fs.closeSync(output);
      }

      let text;
      try {
        text = fs.readFileSync(outputPath, 'utf8');
      } catch (error) {
        fail('fzf_failed', 'invalid output');
      }
      if (typeof text !== 'string') fail('fzf_failed', 'invalid output');
      if (text === '') return [];
      const lines = text.split('\n');
      if (lines[lines.length - 1] === '') lines.pop();
      return lines;
    }
  };

  return runPlanner(argv, io, canceled);
}

// `node --input-type=commonjs - < eight planner arguments` reads this bundle from stdin.
if (typeof process !== 'undefined' && process.argv[1] === '-') {
  process.stdout.write(runNode(process.argv.slice(2)));
}
// END generated planner
KAISIAN_PLANNER_JS
}

resolve_custom_brew() {
  rb_name=$1
  if test -z "$BREW_EXEC"; then
    if test "$DRY_RUN" -eq 1; then
      rb_msg=$(message brew_resolve_dry_run "$rb_name" 2>/dev/null) || rb_msg="Would resolve Homebrew package type: $rb_name"
      printf '%s\n' "$rb_msg"
      return 0
    fi
    die bootstrap_failed 'Homebrew is required to resolve custom packages'
  fi

  rb_json="$SANDBOX/brew_info.json"
  if ! HOMEBREW_NO_AUTO_UPDATE=1 "$BREW_EXEC" info --json=v2 -- "$rb_name" > "$rb_json" 2>/dev/null; then
    /bin/rm -f "$rb_json" 2>/dev/null || true
    die brew_not_found "$rb_name"
  fi
  if test "$PLATFORM" = 'ubuntu'; then
    rb_kind=$("$JQ_EXEC" -er '
      select((.formulae | type) == "array" and (.casks | type) == "array") |
      if (.formulae | length) == 1 and (.casks | length) == 0 then "formula"
      elif (.formulae | length) == 0 and (.casks | length) == 1 then "cask" else empty end
    ' "$rb_json") || die brew_not_found "$rb_name"
    test "$rb_kind" = formula || die ubuntu_cask_unsupported "$rb_name"
    return
  fi
  rb_plutil="${PLUTIL_EXEC:-/usr/bin/plutil}"
  rb_formula_count=$("$rb_plutil" -extract formulae raw "$rb_json" 2>/dev/null || true)
  rb_cask_count=$("$rb_plutil" -extract casks raw "$rb_json" 2>/dev/null || true)
  if test "$rb_formula_count" = '1' && test "$rb_cask_count" = '0'; then
    printf '%s\t0\n' "$rb_name" >> "$SANDBOX/custom_brew.tsv"
  elif test "$rb_formula_count" = '0' && test "$rb_cask_count" = '1'; then
    printf '%s\t1\n' "$rb_name" >> "$SANDBOX/custom_brew.tsv"
  else
    die brew_not_found "$rb_name"
  fi
}

validate_custom_selections() {
  if test -n "$SELECTED_FONT" && test "$SELECTED_FONT" != system; then
    found_font=0
    if test -f "$SANDBOX/fonts.tsv"; then
      while IFS='	' read -r fcask ffamily || test -n "$fcask"; do
        if test "$fcask" = "$SELECTED_FONT"; then
          found_font=1
          break
        fi
      done < "$SANDBOX/fonts.tsv"
    fi
    test "$found_font" -eq 1 || die invalid_font "$SELECTED_FONT"
  fi

  custom_brew_tsv="$SANDBOX/custom_brew.tsv"
  : > "$custom_brew_tsv"
  if test -n "$SELECTED_BREW"; then
    cur="$SELECTED_BREW"
    seen_selected_brew=''
    while :; do
      has_more=0
      case "$cur" in
        *,*)
          part="${cur%%,*}"
          cur="${cur#*,}"
          has_more=1
          ;;
        *)
          part="$cur"
          cur=''
          ;;
      esac
      trimmed=$(trim_whitespace "$part")
      test -n "$trimmed" || die invalid_brew '<empty>'
      case " $seen_selected_brew " in
        *" $trimmed "*) ;;
        *)
          seen_selected_brew="$seen_selected_brew $trimmed"
          found_brew=0
          if test -f "$SANDBOX/brew.tsv"; then
            while IFS='	' read -r bname bcask || test -n "$bname"; do
              if test "$bname" = "$trimmed"; then
                found_brew=1
                test "$PLATFORM" != 'ubuntu' || test "$bcask" != '1' || die ubuntu_cask_unsupported "$trimmed"
                break
              fi
            done < "$SANDBOX/brew.tsv"
          fi
          if test "$found_brew" -eq 0; then
            is_valid_brew_name "$trimmed" || die invalid_brew "$trimmed"
            resolve_custom_brew "$trimmed"
          fi
          ;;
      esac
      test "$has_more" -eq 0 && break
    done
  fi

  selected_features_file="$SANDBOX/selected_features.txt"
  : > "$selected_features_file"
  if test -n "$SELECTED_FEATURES"; then
    cur="$SELECTED_FEATURES"
    while :; do
      has_more=0
      case "$cur" in
        *,*)
          part="${cur%%,*}"
          cur="${cur#*,}"
          has_more=1
          ;;
        *)
          part="$cur"
          cur=''
          ;;
      esac
      trimmed=$(trim_whitespace "$part")
      test -n "$trimmed" || die invalid_feature '<empty>'
      found_feature=0
      if test -f "$SANDBOX/features.tsv"; then
        while IFS='	' read -r fname fmacos fden fdzh || test -n "$fname"; do
          if test "$fname" = "$trimmed"; then
            found_feature=1
            test "$PLATFORM" != 'ubuntu' || test "$fmacos" != '1' || die ubuntu_feature_unsupported "$trimmed"
            break
          fi
        done < "$SANDBOX/features.tsv"
      fi
      test "$found_feature" -eq 1 || die invalid_feature "$trimmed"
      if ! /usr/bin/grep -F -x -q -e "$trimmed" "$selected_features_file" 2>/dev/null; then
        printf '%s\n' "$trimmed" >> "$selected_features_file"
      fi
      test "$has_more" -eq 0 && break
    done
  fi
  validate_agents
  validate_prompt_options
}

stow_selected_packages() {
  test -f "$SANDBOX/selected.txt" || return 0
  test -s "$SANDBOX/selected.txt" || return 0

  pkgs=''
  while IFS= read -r pkg || test -n "$pkg"; do
    test -n "$pkg" || continue
    if test -z "$pkgs"; then
      pkgs="$pkg"
    else
      pkgs="$pkgs $pkg"
    fi
  done < "$SANDBOX/selected.txt"
  test -n "$pkgs" || return 0

  if test "$DRY_RUN" -eq 1; then
    printf 'Would stow packages: %s\n' "$pkgs"
    return 0
  fi

  # shellcheck disable=SC2086
  run_stow -d "$CHECKOUT_DIR" -t "$PHYSICAL_HOME" --dotfiles --no-folding $pkgs || die unsupported_stow 'stow execution failed'
}

write_font_override() {
  test -n "$SELECTED_FONT" || return 0
  local ghostty_dir="$PHYSICAL_HOME/.config/ghostty"
  local font_conf="$ghostty_dir/kaisian.conf"
  physical_parent_safe "$font_conf" || die invalid_targets "$font_conf"
  if test "$SELECTED_FONT" = system; then
    test -e "$font_conf" || test -L "$font_conf" || return 0
    if test "$DRY_RUN" -eq 1; then
      printf 'Would remove font override %s\n' "$font_conf"
    else
      /bin/rm -f -- "$font_conf" || die invalid_targets "$font_conf"
    fi
    return 0
  fi

  font_family=''
  if test -f "$SANDBOX/fonts.tsv"; then
    while IFS='	' read -r fcask ffamily || test -n "$fcask"; do
      if test "$fcask" = "$SELECTED_FONT"; then
        font_family="$ffamily"
        break
      fi
    done < "$SANDBOX/fonts.tsv"
  fi
  test -n "$font_family" || die invalid_font "$SELECTED_FONT"

  if test "$DRY_RUN" -eq 1; then
    printf 'Would write font override %s/.config/ghostty/kaisian.conf: font-family = "%s"\n' "$PHYSICAL_HOME" "$font_family"
    return 0
  fi

  /bin/mkdir -p "$ghostty_dir" 2>/dev/null || die invalid_targets "failed to create $ghostty_dir"
  /bin/rm -f "$font_conf" || die invalid_targets "$font_conf"
  # Ghostty loads config-file includes after the main file and appends font-family
  # as a fallback; an empty value resets the list so the chosen font becomes primary.
  ( umask 022 && printf 'font-family = ""\nfont-family = "%s"\n' "$font_family" > "$font_conf" ) || die invalid_targets "failed to write $font_conf"
  /bin/chmod 644 "$font_conf" 2>/dev/null || true
}

write_prompt_preferences() {
  prompt_prefs_requested || return 0
  validate_prompt_options

  local prefs_file=''
  local prefs_dir=''
  local canon_checkout=''
  local canon_lock=''
  local canon_sandbox=''
  local existing_multiline=''
  local existing_show_time=''
  local final_multiline=''
  local final_show_time=''
  local line=''
  local summary=''
  local tmp_prefs=''
  local chk_p=''

  prefs_file=$(resolve_prompt_prefs_path) || die invalid_targets 'invalid prompt preferences path'
  if test -n "$CHECKOUT_DIR"; then
    canon_checkout=$(canonicalize_path "$CHECKOUT_DIR" 2>/dev/null) || canon_checkout="$CHECKOUT_DIR"
  fi
  if test -n "$LOCK_DIR"; then
    canon_lock=$(canonicalize_path "$LOCK_DIR" 2>/dev/null) || canon_lock="$LOCK_DIR"
  fi
  if test -n "$SANDBOX"; then
    canon_sandbox=$(canonicalize_path "$SANDBOX" 2>/dev/null) || canon_sandbox="$SANDBOX"
  fi
  validate_prompt_prefs_target "$prefs_file" "$canon_checkout" "${STATE_ROOT-}" "$canon_lock" "$canon_sandbox" "${BACKUP_ROOT-}" || die invalid_targets "$prefs_file"

  if test -f "$prefs_file" && test ! -L "$prefs_file"; then
    while IFS= read -r line || test -n "$line"; do
      case "$line" in
        'KAISIAN_PROMPT_MULTILINE=true')
          existing_multiline='true'
          ;;
        'KAISIAN_PROMPT_MULTILINE=false')
          existing_multiline='false'
          ;;
        'KAISIAN_PROMPT_MULTILINE='*)
          existing_multiline=''
          ;;
        'KAISIAN_PROMPT_SHOW_TIME=true')
          existing_show_time='true'
          ;;
        'KAISIAN_PROMPT_SHOW_TIME=false')
          existing_show_time='false'
          ;;
        'KAISIAN_PROMPT_SHOW_TIME='*)
          existing_show_time=''
          ;;
      esac
    done < "$prefs_file"
  fi

  if test -n "${SELECTED_MULTILINE-}"; then
    final_multiline="$SELECTED_MULTILINE"
  else
    final_multiline="$existing_multiline"
  fi

  if test -n "${SELECTED_SHOW_TIME-}"; then
    final_show_time="$SELECTED_SHOW_TIME"
  else
    final_show_time="$existing_show_time"
  fi

  if test "$DRY_RUN" -eq 1; then
    if test -n "$final_multiline" && test -n "$final_show_time"; then
      summary="KAISIAN_PROMPT_MULTILINE=$final_multiline KAISIAN_PROMPT_SHOW_TIME=$final_show_time"
    elif test -n "$final_multiline"; then
      summary="KAISIAN_PROMPT_MULTILINE=$final_multiline"
    else
      summary="KAISIAN_PROMPT_SHOW_TIME=$final_show_time"
    fi
    printf 'Would write prompt preferences %s: %s\n' "$prefs_file" "$summary"
    return 0
  fi

  prefs_dir="${prefs_file%/*}"
  /bin/mkdir -p "$prefs_dir" 2>/dev/null || die invalid_targets "failed to create $prefs_dir"
  chk_p="$prefs_dir"
  while test "$chk_p" != '/' && test -n "$chk_p"; do
    if test -L "$chk_p" || test ! -d "$chk_p"; then
      die invalid_targets "$prefs_file"
    fi
    chk_p=${chk_p%/*}
    test -n "$chk_p" || chk_p='/'
  done
  if test -L "$prefs_file" || { test -e "$prefs_file" && test ! -f "$prefs_file"; }; then
    die invalid_targets "$prefs_file"
  fi

  tmp_prefs="$prefs_dir/.kaisian-prompt.zsh.tmp.$$"
  if test -L "$tmp_prefs" || { test -e "$tmp_prefs" && test ! -f "$tmp_prefs"; }; then
    die invalid_targets "$tmp_prefs"
  fi
  /bin/rm -f -- "$tmp_prefs" 2>/dev/null || true
  (
    umask 022
    : > "$tmp_prefs" || exit 1
    if test -n "$final_multiline"; then
      printf 'KAISIAN_PROMPT_MULTILINE=%s\n' "$final_multiline" >> "$tmp_prefs" || exit 1
    fi
    if test -n "$final_show_time"; then
      printf 'KAISIAN_PROMPT_SHOW_TIME=%s\n' "$final_show_time" >> "$tmp_prefs" || exit 1
    fi
  ) || {
    /bin/rm -f -- "$tmp_prefs" 2>/dev/null || true
    die invalid_targets "failed to write $prefs_file"
  }
  /bin/chmod 644 "$tmp_prefs" 2>/dev/null || {
    /bin/rm -f -- "$tmp_prefs" 2>/dev/null || true
    die invalid_targets "failed to chmod $prefs_file"
  }
  if test -L "$prefs_file" || { test -e "$prefs_file" && test ! -f "$prefs_file"; }; then
    /bin/rm -f -- "$tmp_prefs" 2>/dev/null || true
    die invalid_targets "$prefs_file"
  fi
  if ! /bin/mv -f "$tmp_prefs" "$prefs_file" 2>/dev/null; then
    /bin/rm -f -- "$tmp_prefs" 2>/dev/null || true
    die invalid_targets "failed to move $prefs_file"
  fi
  test -f "$prefs_file" && test ! -L "$prefs_file" || die invalid_targets "$prefs_file"
}

apply_feature_copies() {
  test -f "$SANDBOX/selected_features.txt" || return 0
  test -f "$SANDBOX/feature_copy.tsv" || return 0
  test -s "$SANDBOX/selected_features.txt" || return 0
  test -s "$SANDBOX/feature_copy.tsv" || return 0

  while IFS= read -r sel_feat || test -n "$sel_feat"; do
    test -n "$sel_feat" || continue
    while IFS='	' read -r fname fc_from fc_to || test -n "$fname"; do
      test "$fname" = "$sel_feat" || continue
      test -n "$fc_from" && test -n "$fc_to" || continue

      src_file="$CHECKOUT_DIR/$fc_from"
      dst_file="$PHYSICAL_HOME/$fc_to"

      if test "$DRY_RUN" -eq 1; then
        printf 'Would copy %s to %s\n' "$src_file" "$dst_file"
      else
        dst_dir="${dst_file%/*}"
        if test ! -d "$dst_dir"; then
          /bin/mkdir -p "$dst_dir" 2>/dev/null || die copy_failed "$fc_to" "failed to create directory"
        fi
        if test -L "$dst_file"; then
          /bin/rm -f "$dst_file" 2>/dev/null || true
        fi
        if ! /usr/bin/cmp -s "$src_file" "$dst_file"; then
          /bin/cp -f "$src_file" "$dst_file" 2>/dev/null || die copy_failed "$fc_to" "failed to copy file"
        fi
        test -f "$dst_file" && test ! -L "$dst_file" || die copy_failed "$fc_to" "destination is not a regular file"
        case "$fc_to" in
          .config/karabiner/*|.config/karabiner)
            /bin/chmod 600 "$dst_file" 2>/dev/null || die copy_failed "$fc_to" "failed to chmod"
            ;;
          *)
            /bin/chmod 644 "$dst_file" 2>/dev/null || die copy_failed "$fc_to" "failed to chmod"
            ;;
        esac
      fi
    done < "$SANDBOX/feature_copy.tsv"
  done < "$SANDBOX/selected_features.txt"
}

apply_feature_hotkeys() {
  # Symbolic hotkeys are a macOS preference domain; Ubuntu has nothing to apply.
  test "$PLATFORM" != 'ubuntu' || return 0
  test -f "$SANDBOX/selected_features.txt" || return 0
  test -f "$SANDBOX/feature_hotkeys.tsv" || return 0
  test -s "$SANDBOX/selected_features.txt" || return 0
  test -s "$SANDBOX/feature_hotkeys.tsv" || return 0

  defaults_bin='/usr/bin/defaults'
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_DEFAULTS_EXEC-}"; then
    defaults_bin="$KAISIAN_DEFAULTS_EXEC"
  elif test -n "${KAISIAN_DEFAULTS_EXEC-}"; then
    defaults_bin="$KAISIAN_DEFAULTS_EXEC"
  fi

  activate_settings_bin='/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings'
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_ACTIVATE_SETTINGS_EXEC-}"; then
    activate_settings_bin="$KAISIAN_ACTIVATE_SETTINGS_EXEC"
  elif test -n "${KAISIAN_ACTIVATE_SETTINGS_EXEC-}"; then
    activate_settings_bin="$KAISIAN_ACTIVATE_SETTINGS_EXEC"
  fi

  applied_any_hotkey=0
  existing_hotkeys=''
  read_existing=0

  while IFS= read -r sel_feat || test -n "$sel_feat"; do
    test -n "$sel_feat" || continue
    while IFS='	' read -r fname hk_id hk_enabled hk_ascii hk_keycode hk_modifiers || test -n "$fname"; do
      test "$fname" = "$sel_feat" || continue
      test -n "$hk_id" || continue

      applied_any_hotkey=1

      if test "$hk_enabled" -eq 1; then
        dict_val="{ enabled = 1; value = { type = standard; parameters = ( $hk_ascii, $hk_keycode, $hk_modifiers ); }; }"
      else
        if test -n "$hk_ascii" && test -n "$hk_keycode" && test -n "$hk_modifiers"; then
          dict_val="{ enabled = 0; value = { type = standard; parameters = ( $hk_ascii, $hk_keycode, $hk_modifiers ); }; }"
        else
          if test "$read_existing" -eq 0; then
            existing_hotkeys=$("$defaults_bin" read com.apple.symbolichotkeys AppleSymbolicHotKeys 2>/dev/null || true)
            read_existing=1
          fi

          existing_params=''
          if test -n "$existing_hotkeys"; then
            existing_params=$(printf '%s\n' "$existing_hotkeys" | /usr/bin/awk -v id="$hk_id" '
              $1 == id && $2 == "=" { in_id = 1; depth = 0; next }
              in_id {
                if ($0 ~ /\{/) depth++
                if ($0 ~ /parameters[[:space:]]*=/) in_params = 1
                if (in_params && $0 ~ /[0-9]+/) {
                  gsub(/[^0-9]/, "", $0)
                  if (length($0) > 0) params = (params ? params ", " : "") $0
                }
                if (in_params && $0 ~ /\)/) in_params = 0
                if ($0 ~ /\}/) {
                  depth--
                  if (depth <= 0) { in_id = 0 }
                }
              }
              END { print params }
            ')
          fi

          if test -n "$existing_params"; then
            dict_val="{ enabled = 0; value = { type = standard; parameters = ( $existing_params ); }; }"
          else
            dict_val="{ enabled = 0; }"
          fi
        fi
      fi

      if test "$DRY_RUN" -eq 1; then
        printf 'Would configure symbolic hotkey %s: %s\n' "$hk_id" "$dict_val"
      else
        "$defaults_bin" write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add "$hk_id" "$dict_val" 2>/dev/null || die hotkey_failed "$hk_id" "defaults write failed"
      fi
    done < "$SANDBOX/feature_hotkeys.tsv"
  done < "$SANDBOX/selected_features.txt"

  if test "$applied_any_hotkey" -eq 1 && test "$DRY_RUN" -eq 0; then
    if ! "$activate_settings_bin" -u 2>/dev/null; then
      warn_pfx=$(message warning_prefix 2>/dev/null) || warn_pfx='Warning'
      warn_msg=$(message activate_settings_failed 2>/dev/null) || warn_msg='Failed to activate settings. Please log out and log back in for hotkey changes to take effect.'
      printf '%s: %s\n' "$warn_pfx" "$warn_msg" >&2
    fi
  fi
}

generate_install_inputs() {
  test "$STOW_ONLY" -eq 0 || return 0

  if test -z "$RUN_TIMESTAMP"; then
    if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_TEST_TIME-}"; then
      RUN_TIMESTAMP="$KAISIAN_TEST_TIME"
    else
      RUN_TIMESTAMP=$(/bin/date -u '+%Y%m%dT%H%M%SZ')
    fi
  fi

  run_dir="$STATE_ROOT/$RUN_TIMESTAMP"
  brewfile_path="$run_dir/Brewfile"
  mise_config_path="$run_dir/mise.toml"

  if test "$DRY_RUN" -eq 1; then
    printf 'Would generate %s and %s\n' "$brewfile_path" "$mise_config_path"
    return 0
  fi

  /bin/mkdir -p "$run_dir" 2>/dev/null || die invalid_targets "failed to create $run_dir"

  # 1. Brewfile
  : > "$brewfile_path"
  seen_emitted_brew=''
  # Font cask if selected
  if test -n "$SELECTED_FONT" && test "$SELECTED_FONT" != system; then
    printf 'cask "%s"\n' "$SELECTED_FONT" >> "$brewfile_path"
    seen_emitted_brew="$SELECTED_FONT"
  fi
  # Gather brew items: CLI selections + selected group dependencies
  all_brew_items=''

  # CLI selections
  if test -n "$SELECTED_BREW"; then
    cur="$SELECTED_BREW"
    while :; do
      has_more=0
      case "$cur" in
        *,*)
          part="${cur%%,*}"
          cur="${cur#*,}"
          has_more=1
          ;;
        *)
          part="$cur"
          cur=''
          ;;
      esac
      trimmed=$(trim_whitespace "$part")
      if test -n "$trimmed"; then
        case " $all_brew_items " in
          *" $trimmed "*) ;;
          *)
            if test -z "$all_brew_items"; then
              all_brew_items="$trimmed"
            else
              all_brew_items="$all_brew_items $trimmed"
            fi
            ;;
        esac
      fi
      test "$has_more" -eq 0 && break
    done
  fi

  # Group brew dependencies for selected groups
  if test -f "$SANDBOX/group_brew_deps.tsv" && test -f "$SANDBOX/selected.txt"; then
    while IFS= read -r sel_grp || test -n "$sel_grp"; do
      test -n "$sel_grp" || continue
      while IFS='	' read -r dep_grp dep_pkg || test -n "$dep_grp"; do
        if test "$dep_grp" = "$sel_grp" && test -n "$dep_pkg"; then
          # Filter before collecting taps: a skipped cask must not grant trust.
          if test "$PLATFORM" = ubuntu && /usr/bin/grep -Fxq -e "$(printf '%s\t1' "$dep_pkg")" "$SANDBOX/brew.tsv"; then
            printf '%s\n' "$(message ubuntu_cask_skipped "$dep_pkg")"
            continue
          fi
          case " $all_brew_items " in
            *" $dep_pkg "*) ;;
            *)
              if test -z "$all_brew_items"; then
                all_brew_items="$dep_pkg"
              else
                all_brew_items="$all_brew_items $dep_pkg"
              fi
              ;;
          esac
        fi
      done < "$SANDBOX/group_brew_deps.tsv"
    done < "$SANDBOX/selected.txt"
  fi

  # Only selected catalog entries may add taps or grant tap trust.
  seen_emitted_taps=''
  if test -f "$SANDBOX/brew_taps.tsv"; then
    while IFS='	' read -r tap_package tap_name tap_trusted || test -n "$tap_package"; do
      case " $all_brew_items " in *" $tap_package "*) ;; *) continue ;; esac
      case " $seen_emitted_taps " in *" $tap_name "*) continue ;; esac
      seen_emitted_taps="$seen_emitted_taps $tap_name"
      # A selected entry's explicit trust applies to its whole tap.
      selected_tap_trusted=0
      while IFS='	' read -r other_package other_tap other_trusted || test -n "$other_package"; do
        test "$other_tap" = "$tap_name" && test "$other_trusted" = '1' || continue
        case " $all_brew_items " in *" $other_package "*) selected_tap_trusted=1 ;; esac
      done < "$SANDBOX/brew_taps.tsv"
      if test "$selected_tap_trusted" -eq 1; then
        printf 'tap "%s", trusted: true\n' "$tap_name" >> "$brewfile_path"
      else
        printf 'tap "%s"\n' "$tap_name" >> "$brewfile_path"
      fi
    done < "$SANDBOX/brew_taps.tsv"
  fi

  # Emit brew / cask lines
  for item in $all_brew_items; do
    case " $seen_emitted_brew " in
      *" $item "*) ;;
      *)
        seen_emitted_brew="$seen_emitted_brew $item"
        is_cask=0
        found_brew_type=0
        if test -f "$SANDBOX/brew.tsv"; then
          while IFS='	' read -r bname bcask || test -n "$bname"; do
            if test "$bname" = "$item"; then
              is_cask="$bcask"
              found_brew_type=1
              break
            fi
          done < "$SANDBOX/brew.tsv"
        fi
        if test "$found_brew_type" -eq 0 && test -f "$SANDBOX/custom_brew.tsv"; then
          while IFS='	' read -r bname bcask || test -n "$bname"; do
            if test "$bname" = "$item"; then
              is_cask="$bcask"
              found_brew_type=1
              break
            fi
          done < "$SANDBOX/custom_brew.tsv"
        fi
        test "$found_brew_type" -eq 1 || die brew_not_found "$item"
        install_name="$item"
        if test -f "$SANDBOX/brew_taps.tsv"; then
          while IFS='	' read -r tap_package tap_name tap_trusted || test -n "$tap_package"; do
            if test "$tap_package" = "$item"; then
              install_name="$tap_name/$item"
              break
            fi
          done < "$SANDBOX/brew_taps.tsv"
        fi
        if test "$is_cask" = '1'; then
          printf 'cask "%s"\n' "$install_name" >> "$brewfile_path"
        else
          printf 'brew "%s"\n' "$install_name" >> "$brewfile_path"
        fi
        ;;
    esac
  done

  # Feature brew dependencies
  if test -f "$SANDBOX/feature_brew.tsv" && test -f "$SANDBOX/selected_features.txt"; then
    while IFS= read -r sel_feat || test -n "$sel_feat"; do
      test -n "$sel_feat" || continue
      while IFS='	' read -r ffeat fpkg fcask || test -n "$ffeat"; do
        if test "$ffeat" = "$sel_feat" && test -n "$fpkg"; then
          case " $seen_emitted_brew " in
            *" $fpkg "*) ;;
            *)
              seen_emitted_brew="$seen_emitted_brew $fpkg"
              if test "$fcask" = '1' && test "$PLATFORM" = 'ubuntu'; then
                msg=$(message ubuntu_cask_skipped "$fpkg" 2>/dev/null) || msg="Skipping macOS-only cask '$fpkg' on Ubuntu."
                printf '%s\n' "$msg"
              elif test "$fcask" = '1'; then
                printf 'cask "%s"\n' "$fpkg" >> "$brewfile_path"
              else
                printf 'brew "%s"\n' "$fpkg" >> "$brewfile_path"
              fi
              ;;
          esac
        fi
      done < "$SANDBOX/feature_brew.tsv"
    done < "$SANDBOX/selected_features.txt"
  fi
  /bin/chmod 644 "$brewfile_path" 2>/dev/null || true

  # 2. mise.toml
  printf '[tools]\n' > "$mise_config_path"
  seen_mise_tools=''
  if test -n "$SELECTED_LANGS"; then
    cur="$SELECTED_LANGS"
    while :; do
      has_more=0
      case "$cur" in
        *,*)
          part="${cur%%,*}"
          cur="${cur#*,}"
          has_more=1
          ;;
        *)
          part="$cur"
          cur=''
          ;;
      esac
      trimmed=$(trim_whitespace "$part")
      if test -n "$trimmed"; then
        if test "$trimmed" = 'elixir'; then
          case " $seen_mise_tools " in
            *" erlang "*) ;;
            *)
              seen_mise_tools="$seen_mise_tools erlang"
              printf 'erlang = "latest"\n' >> "$mise_config_path"
              ;;
          esac
          case " $seen_mise_tools " in
            *" elixir "*) ;;
            *)
              seen_mise_tools="$seen_mise_tools elixir"
              printf 'elixir = "latest"\n' >> "$mise_config_path"
              ;;
          esac
        else
          case " $seen_mise_tools " in
            *" $trimmed "*) ;;
            *)
              seen_mise_tools="$seen_mise_tools $trimmed"
              case "$trimmed" in
                *[!a-z0-9_-]*) printf '"%s" = "latest"\n' "$trimmed" ;;
                *) printf '%s = "latest"\n' "$trimmed" ;;
              esac >> "$mise_config_path"
              ;;
          esac
        fi
      fi
      test "$has_more" -eq 0 && break
    done
  fi
  MISE_TOOLS="${seen_mise_tools# }"
  /bin/chmod 644 "$mise_config_path" 2>/dev/null || true
}

install_packages() {
  test "$STOW_ONLY" -eq 0 || return 0

  brewfile_path="$STATE_ROOT/$RUN_TIMESTAMP/Brewfile"

  if test "$DRY_RUN" -eq 1; then
    printf 'Would run brew bundle --file=%s\n' "$brewfile_path"
    return 0
  fi

  test -s "$brewfile_path" || return 0
  test -n "$BREW_EXEC" || die bootstrap_failed 'Homebrew is required to install packages'
  "$BREW_EXEC" bundle --file="$brewfile_path" || die brew_bundle_failed "$?"
}

# Merge only the flat [tools] format kaisian generates. Keep user pins and
# comments verbatim; never guess at nested tables or multiline TOML values.
merge_mise_tools() {
  local conf=$1 additions=$2 tmp new
  test ! -L "$conf" || die invalid_targets "$conf"
  if test -e "$conf"; then
    test -f "$conf" && test -r "$conf" || die invalid_targets "$conf"
  fi
  if test -s "$conf"; then
    new=$(LC_ALL=C /usr/bin/awk '
      NR == FNR {
        if (/^[[:space:]]*(#|$)/) next
        if (/^[[:space:]]*\[tools\][[:space:]]*(#.*)?$/ && !tools) { tools = 1; next }
        if (!tools || !/^[[:space:]]*([a-zA-Z0-9_-]+|"[a-zA-Z0-9_.@+-]+"|\047[a-zA-Z0-9_.@+-]+\047)[[:space:]]*=[[:space:]]*("[^"]*"|\047[^\047]*\047)[[:space:]]*(#.*)?$/) exit 1
        key = $0
        sub(/=.*/, "", key)
        gsub(/[[:space:]"\047]/, "", key)
        seen[key] = 1
        next
      }
      FNR == 1 { if (!tools) print; next }
      { key = $1; gsub(/"/, "", key); if (!(key in seen)) print }
    ' "$conf" "$additions") || die mise_merge_failed "$conf"
    test -n "$new" || return 0
  fi
  tmp=$(/usr/bin/mktemp "${conf}.XXXXXXXX") || die invalid_targets "$conf"
  if test -n "${new-}"; then
    /usr/bin/awk '1' "$conf" > "$tmp" && printf '%s\n' "$new" >> "$tmp"
  else
    /bin/cp "$additions" "$tmp"
  fi && /bin/mv -f "$tmp" "$conf" || {
    /bin/rm -f -- "$tmp"
    die invalid_targets "$conf"
  }
}

install_languages() {
  test "$STOW_ONLY" -eq 0 || return 0

  mise_config_path="$STATE_ROOT/$RUN_TIMESTAMP/mise.toml"
  mise_conf_dir="$PHYSICAL_HOME/.config/mise/conf.d"
  mise_conf="$mise_conf_dir/kaisian.toml"

  if test "$DRY_RUN" -eq 1; then
    if test -n "$SELECTED_LANGS"; then
      printf 'Would install missing tool entries in %s\n' "$mise_conf"
      printf 'Would run mise install for selected languages: %s\n' "$SELECTED_LANGS"
    fi
    return 0
  fi

  MISE_EXEC=$(get_tool_exec mise) || true
  if test -z "$MISE_EXEC"; then
    test -n "$BREW_EXEC" || die bootstrap_failed 'Homebrew is required to install: mise'
    "$BREW_EXEC" install mise || die bootstrap_failed 'brew install mise failed'
    # An empty override means "absent"; after installing, discover normally.
    if test "${KAISIAN_MISE_EXEC+x}" = 'x' && test -z "$KAISIAN_MISE_EXEC"; then
      unset KAISIAN_MISE_EXEC
    fi
    MISE_EXEC=$(get_tool_exec mise) || die bootstrap_failed 'mise executable not found after installation'
  fi

  # MISE_TOOLS is a space-separated list of validated, deduplicated tool names.
  # shellcheck disable=SC2086
  set -- $MISE_TOOLS
  test "$#" -gt 0 || return 0
  nl=$(printf '\n.')
  nl=${nl%.}
  registry="$nl$("$MISE_EXEC" registry 2>/dev/null | /usr/bin/awk 'NF {print $1}')$nl"
  unknown_tools=''
  for tool in "$@"; do
    case "$registry" in
      *"$nl$tool$nl"*) ;;
      *) unknown_tools="$unknown_tools $tool" ;;
    esac
  done
  test -z "$unknown_tools" || die unknown_mise_tools "${unknown_tools# }"

  physical_parent_safe "$mise_conf" || die invalid_targets "$mise_conf"
  /bin/mkdir -p "$mise_conf_dir" 2>/dev/null || die invalid_targets "failed to create $mise_conf_dir"
  merge_mise_tools "$mise_conf" "$mise_config_path"
  "$MISE_EXEC" install "$@" || die mise_install_failed "$?"
}

prepend_path_dir() {
  local base_path=$1
  local new_dir=$2
  test -n "$new_dir" || { printf '%s\n' "$base_path"; return 0; }
  case ":$base_path:" in
    *":$new_dir:"*)
      printf '%s\n' "$base_path"
      ;;
    *)
      if test -n "$base_path"; then
        printf '%s:%s\n' "$new_dir" "$base_path"
      else
        printf '%s\n' "$new_dir"
      fi
      ;;
  esac
}

is_selected_mise_runtime() {
  local rt=$1
  case " ${MISE_TOOLS-} " in
    *" $rt "*) return 0 ;;
  esac
  case ",${SELECTED_LANGS-}," in
    *,"$rt",*) return 0 ;;
  esac
  return 1
}

resolve_mise_runtime_bin() {
  local rt=$1
  local target_home="${PHYSICAL_HOME:-${HOME-}}"
  local mise_bin="${MISE_EXEC-}"
  local where_out=''
  if test -z "$mise_bin" || test ! -x "$mise_bin"; then
    mise_bin=$(get_tool_exec mise) || return 1
  fi
  where_out=$(HOME="$target_home" "$mise_bin" where "$rt") || return 1
  if test -d "$where_out/bin" && test -x "$where_out/bin/$rt"; then
    printf '%s\n' "$where_out/bin"
  elif test -d "$where_out" && test -x "$where_out/$rt"; then
    printf '%s\n' "$where_out"
  else
    return 1
  fi
}

download_agent_script() {
  local url=$1
  local dest=$2
  if test "${KAISIAN_TESTING-0}" = '1' && test -n "${KAISIAN_AGENT_DOWNLOADER-}"; then
    "$KAISIAN_AGENT_DOWNLOADER" "$url" "$dest"
  else
    /usr/bin/curl -fsSL -o "$dest" -- "$url"
  fi
}

run_agent_child() {
  local agent_id=$1
  local target_home=$2
  local child_path=$3
  local agent_shell=$4
  local script_path=$5
  if test "$agent_id" = 'omp'; then
    local omp_bun_bin="${BUN_INSTALL_BIN:-$target_home/.local/bin}"
    BUN_INSTALL_BIN="$omp_bun_bin" HOME="$target_home" PATH="$child_path" "$agent_shell" "$script_path"
  elif test "$agent_id" = 'codex' && test "$ASSUME_YES" -eq 1; then
    CODEX_NON_INTERACTIVE=1 HOME="$target_home" PATH="$child_path" "$agent_shell" "$script_path"
  else
    HOME="$target_home" PATH="$child_path" "$agent_shell" "$script_path"
  fi
}

install_agents() {
  test "$STOW_ONLY" -eq 0 || return 0
  validate_agents
  test -n "$SELECTED_AGENTS" || return 0

  local cur="$SELECTED_AGENTS"
  local has_more=0
  local part=''
  local agent_id=''
  if test "$DRY_RUN" -eq 1; then
    while :; do
      has_more=0
      case "$cur" in
        *,*)
          part="${cur%%,*}"
          cur="${cur#*,}"
          has_more=1
          ;;
        *)
          part="$cur"
          cur=''
          ;;
      esac
      agent_id=$(trim_whitespace "$part")
      if test -n "$agent_id"; then
        agent_install_spec "$agent_id" || die invalid_agent "$agent_id"
        printf 'Would run: %s\n' "$AGENT_CMD"
      fi
      test "$has_more" -eq 0 && break
    done
    return 0
  fi

  test -n "$SANDBOX" && test -d "$SANDBOX" && test ! -L "$SANDBOX" || die lock_failed "$SANDBOX"
  local agents_sandbox="$SANDBOX/agents"
  /bin/mkdir -p -m 0700 "$agents_sandbox" 2>/dev/null || die lock_failed "$agents_sandbox"
  test -d "$agents_sandbox" && test ! -L "$agents_sandbox" || die lock_failed "$agents_sandbox"

  local target_home="${PHYSICAL_HOME:-${HOME-}}"
  local child_path="${PATH-}"
  local rt=''
  local rt_bin=''
  for rt in bun node; do
    if is_selected_mise_runtime "$rt"; then
      rt_bin=$(resolve_mise_runtime_bin "$rt") || die bootstrap_failed "selected mise runtime is unavailable: $rt"
      child_path=$(prepend_path_dir "$child_path" "$rt_bin")
    fi
  done
  if test -n "$target_home"; then
    child_path=$(prepend_path_dir "$child_path" "$target_home/.local/bin")
  fi

  local tmp_script=''
  local final_script=''
  local rc=0
  cur="$SELECTED_AGENTS"
  while :; do
    has_more=0
    case "$cur" in
      *,*)
        part="${cur%%,*}"
        cur="${cur#*,}"
        has_more=1
        ;;
      *)
        part="$cur"
        cur=''
        ;;
    esac
    agent_id=$(trim_whitespace "$part")
    if test -n "$agent_id"; then
      agent_install_spec "$agent_id" || die invalid_agent "$agent_id"
      tmp_script="$agents_sandbox/${agent_id}.tmp.$$"
      final_script="$agents_sandbox/${agent_id}.sh"
      /bin/rm -f -- "$tmp_script" "$final_script" 2>/dev/null || true

      if ! download_agent_script "$AGENT_URL" "$tmp_script" < /dev/null; then
        /bin/rm -f -- "$tmp_script" "$final_script" 2>/dev/null || true
        die agent_install_failed "$agent_id" 'download failed'
      fi

      if test ! -f "$tmp_script" || test -L "$tmp_script" || test ! -s "$tmp_script"; then
        /bin/rm -f -- "$tmp_script" "$final_script" 2>/dev/null || true
        die agent_install_failed "$agent_id" 'invalid or empty installer script'
      fi

      if ! /bin/chmod 0600 "$tmp_script" 2>/dev/null || ! /bin/mv -f "$tmp_script" "$final_script" 2>/dev/null; then
        /bin/rm -f -- "$tmp_script" "$final_script" 2>/dev/null || true
        die agent_install_failed "$agent_id" 'failed to stage installer script'
      fi

      if test ! -f "$final_script" || test -L "$final_script" || test ! -s "$final_script"; then
        /bin/rm -f -- "$tmp_script" "$final_script" 2>/dev/null || true
        die agent_install_failed "$agent_id" 'staged installer script invalid'
      fi

      rc=0
      if ( : < /dev/tty ) 2>/dev/null; then
        run_agent_child "$agent_id" "$target_home" "$child_path" "$AGENT_SHELL" "$final_script" < /dev/tty || rc=$?
      else
        run_agent_child "$agent_id" "$target_home" "$child_path" "$AGENT_SHELL" "$final_script" < /dev/null || rc=$?
      fi

      /bin/rm -f -- "$final_script" 2>/dev/null || true
      if test "$rc" -ne 0; then
        die agent_install_failed "$agent_id" "exit status $rc"
      fi
    fi
    test "$has_more" -eq 0 && break
  done
  return 0
}

print_feature_notes() {
  test -f "$SANDBOX/selected_features.txt" || return 0
  test -f "$SANDBOX/feature_notes.tsv" || return 0
  test -s "$SANDBOX/selected_features.txt" || return 0
  test -s "$SANDBOX/feature_notes.tsv" || return 0

  while IFS= read -r sel_feat || test -n "$sel_feat"; do
    test -n "$sel_feat" || continue
    while IFS='	' read -r fname notes_en notes_zh || test -n "$fname"; do
      test "$fname" = "$sel_feat" || continue
      case "$LANGUAGE" in
        zh-TW|zh_TW)
          if test -n "$notes_zh"; then
            printf '%s\n' "$notes_zh"
          fi
          ;;
        *)
          if test -n "$notes_en"; then
            printf '%s\n' "$notes_en"
          fi
          ;;
      esac
    done < "$SANDBOX/feature_notes.tsv"
  done < "$SANDBOX/selected_features.txt"
}

main() {
  resolve_language ''
  parse_args "$@"
  detect_platform
  validate_home
  acquire_lock
  if prompt_prefs_requested; then
    validate_prompt_prefs_early || die invalid_targets
  fi
  require_prerequisites

  if test -z "$CHECKOUT_DIR"; then
    CHECKOUT_DIR="$PHYSICAL_HOME/.dotfiles"
  fi

  CANONICAL_REPO=$(canonicalize_repository "$REPOSITORY") || exit 1
  resolve_remote_ref

  if test -e "$CHECKOUT_DIR" || test -L "$CHECKOUT_DIR"; then
    test -d "$CHECKOUT_DIR" && test ! -L "$CHECKOUT_DIR" || die invalid_git_admin "checkout directory is not a real directory: $CHECKOUT_DIR"
    test -d "$CHECKOUT_DIR/.git" && test ! -L "$CHECKOUT_DIR/.git" || die invalid_git_admin "existing checkout directory is not a git repository: $CHECKOUT_DIR"
    update_repository "$CHECKOUT_DIR"
  else
    initialize_repository "$CHECKOUT_DIR"
  fi

  plan_manifest "$CHECKOUT_DIR/.kaisian.json" "$CHECKOUT_DIR"
  validate_custom_selections
  build_package_map || die invalid_package_tree
  select_installed_groups
  validate_typed_tree || die invalid_package_tree
  preflight_targets || die invalid_targets
  confirm_conflicts || exit 1
  test "${CONFIRMED-0}" -eq 1 || return 0
  move_conflicts || exit 1
  stow_selected_packages
  write_font_override
  write_prompt_preferences
  apply_feature_copies
  apply_feature_hotkeys
  generate_install_inputs
  install_packages
  install_languages
  install_agents
  set_default_shell
  print_feature_notes
  return 0
}
if test "${KAISIAN_TESTING-0}" != 1; then
  main "$@"
fi
