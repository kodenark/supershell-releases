#!/bin/sh
set -eu

fail() { printf 'SuperShell: %s\n' "$*" >&2; exit 1; }
for tool in curl tar awk grep mktemp; do
  command -v "$tool" >/dev/null 2>&1 || fail "Required command missing: $tool"
done
case "$(uname -s)" in
  Darwin) os=darwin ;;
  Linux) os=linux ;;
  *) fail 'Supported systems: macOS and Linux.' ;;
esac
case "$(uname -m)" in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64) arch=x64 ;;
  *) fail 'Supported processors: arm64 and x64.' ;;
esac
if command -v sha256sum >/dev/null 2>&1; then
  hash() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  hash() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  fail 'SHA256 verification needs sha256sum or shasum.'
fi
repo=${SUPERSHELL_RELEASES_REPO:-kodenark/supershell-releases}
base=${SUPERSHELL_RELEASES_URL:-https://github.com/$repo/releases}
case "$base" in
  https://*|http://127.0.0.1:*|http://localhost:*) ;;
  *) fail 'The releases URL must use HTTPS (or localhost for tests).' ;;
esac
version=${SUPERSHELL_VERSION:-}
if [ -z "$version" ]; then
  latest=$(curl -fsSL --connect-timeout 10 --max-time 30 -o /dev/null -w '%{url_effective}' "$base/latest") || fail 'Cannot find the latest release.'
  version=${latest##*/}
fi
printf '%s\n' "$version" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9.-]+)?$' || fail 'SUPERSHELL_VERSION must be a version such as v1.2.3.'
case "$HOME" in
  /) home_dir=/ ;;
  *) home_dir=${HOME%/} ;;
esac
root=${SUPERSHELL_INSTALL_DIR:-$home_dir/.supershell}
case "$root" in
  /) ;;
  *) root=${root%/} ;;
esac
mkdir -p "$root/versions" "$root/bin"
mkdir "$root/.install-lock" 2>/dev/null || fail "Another install is running, or remove stale $root/.install-lock."
work=
shim_tmp=
cleanup() {
  [ -z "$work" ] || rm -rf "$work"
  [ -z "$shim_tmp" ] || rm -f "$shim_tmp" 2>/dev/null || true
  rm -f "$root/.current-$$" "$root/bin/.supershell-$$"
  rmdir "$root/.install-lock"
}
trap cleanup 0
trap 'exit 1' 1 2 15
work=$(mktemp -d "$root/versions/.install-XXXXXXXX")
asset=supershell-$version-$os-$arch.tar.gz
download() {
  if [ "${SUPERSHELL_UPDATE:-0}" = 1 ] && [ -n "${SUPERSHELL_UPDATE_DOWNLOAD_DIR:-}" ]; then
    cp "$SUPERSHELL_UPDATE_DOWNLOAD_DIR/$1" "$work/$1" || fail "Cannot read downloaded $1."
  else
    curl -fsSL --connect-timeout 10 --max-time 300 "$base/download/$version/$1" -o "$work/$1" || fail "Cannot download $1 from $repo."
  fi
}
download SHA256SUMS
download "$asset"
expected=$(awk -v name="$asset" '$2 == name { print $1; count++ } END { if (count != 1) exit 1 }' "$work/SHA256SUMS") || fail "Missing or duplicate checksum for $asset."
printf '%s\n' "$expected" | grep -Eq '^[a-fA-F0-9]{64}$' || fail 'Invalid SHA256 checksum.'
actual=$(hash "$work/$asset")
[ "$actual" = "$expected" ] || fail 'SHA256 mismatch; the current installation was kept.'
tar -tzf "$work/$asset" > "$work/entries" || fail 'Invalid release archive.'
while IFS= read -r entry; do
  entry=${entry#./}
  case "$entry" in
    ''|.) continue ;;
    /*|..|../*|*/../*|*/..|*/./*) fail 'Unsafe release archive path.' ;;
    bin|bin/|bin/supershell|chrome|chrome/*|native|native/*|LICENSES.txt) ;;
    *) fail "Unexpected release archive path: $entry" ;;
  esac
done < "$work/entries"
tar -tvzf "$work/$asset" | awk 'substr($0,1,1) != "-" && substr($0,1,1) != "d" { exit 1 }' || fail 'Release archives cannot contain links or special files.'
mkdir "$work/unpacked"
tar -xzf "$work/$asset" -C "$work/unpacked"
binary=$work/unpacked/bin/supershell
[ -x "$binary" ] || fail 'The release has no executable bin/supershell.'
reported=$(SUPERSHELL_MEASUREMENTS=0 "$binary" --version) || fail 'The downloaded binary cannot run on this system.'
[ "$reported" = "${version#v}" ] || fail 'The binary version does not match the release.'
[ "${SUPERSHELL_UPDATE:-0}" != 1 ] || printf 'SUPERSHELL_UPDATE:installing\n'
destination=$root/versions/$version
if [ -e "$destination" ]; then
  if [ ! -f "$destination/.archive.sha256" ] || [ "$(cat "$destination/.archive.sha256")" != "$actual" ]; then
    fail "Version $version already exists with different contents."
  fi
else
  printf '%s\n' "$actual" > "$work/unpacked/.archive.sha256"
  mv "$work/unpacked" "$destination"
fi

# These OS-specific mv flags replace a symlink to a directory instead of following it.
replace_link() {
  ln -s "$1" "$2"
  case "$os" in
    darwin) mv -fh "$2" "$3" ;;
    linux) mv -fT "$2" "$3" ;;
  esac
}
replace_link "versions/$version" "$root/.current-$$" "$root/current"
replace_link '../current/bin/supershell' "$root/bin/.supershell-$$" "$root/bin/supershell"

try_link() {
  if ln -s "$1" "$2" 2>/dev/null; then
    case "$os" in
      darwin) mv -fh "$2" "$3" 2>/dev/null && return 0 ;;
      linux) mv -fT "$2" "$3" 2>/dev/null && return 0 ;;
    esac
    rm -f "$2" 2>/dev/null || true
  fi
  return 1
}

path_contains_dir() {
  case ":$PATH:" in
    *":$1:"*|*":$1/:"*) return 0 ;;
    *) return 1 ;;
  esac
}

append_path_line() {
  rc_file=$1
  rc_line=$2
  mkdir -p "$(dirname "$rc_file")"
  if ! grep -Fqx "$rc_line" "$rc_file" 2>/dev/null; then
    printf '\n%s\n' "$rc_line" >> "$rc_file"
  fi
}

is_installed_binary() {
  candidate_bin=$1
  [ -n "$candidate_bin" ] || return 1
  case "$candidate_bin" in
    "$root/bin/supershell"|"$root/bin//supershell") return 0 ;;
  esac
  if [ -L "$candidate_bin" ]; then
    link_dest=$(readlink "$candidate_bin" 2>/dev/null || true)
    [ "$link_dest" = "$root/bin/supershell" ] && return 0
  fi
  return 1
}

try_shim_dir() {
  dir=$1
  [ -z "$shim_path" ] || return 0
  path_contains_dir "$dir" || return 0
  if [ "$dir" = "$home_dir/.local/bin" ] && [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
    mkdir -p "$dir" 2>/dev/null || true
  fi
  [ -d "$dir" ] && [ -w "$dir" ] || return 0
  target_link="$dir/supershell"
  if [ -e "$target_link" ] || [ -L "$target_link" ]; then
    [ -L "$target_link" ] || return 0
    [ "$(readlink "$target_link" 2>/dev/null || true)" = "$root/bin/supershell" ] || return 0
  fi
  shim_tmp="$dir/.supershell-$$"
  if try_link "$root/bin/supershell" "$shim_tmp" "$target_link"; then
    shim_tmp=
    found=$(command -v supershell 2>/dev/null || true)
    if [ -n "$found" ] && [ "$(readlink "$found" 2>/dev/null || true)" = "$root/bin/supershell" ]; then
      shim_path=$target_link
    fi
  else
    shim_tmp=
  fi
}

shim_path=
path_ready=0
shadowed_by=
configured_rcs=
activate_cmd=
if [ "${SUPERSHELL_UPDATE:-0}" != 1 ]; then
  if [ -z "${SUPERSHELL_INSTALL_DIR:-}" ]; then
    posix_path_line="export PATH=\"\$HOME/.supershell/bin:\$PATH\""
    fish_path_line="fish_add_path \"\$HOME/.supershell/bin\""
  else
    posix_path_line="export PATH=\"$root/bin:\$PATH\""
    fish_path_line="fish_add_path \"$root/bin\""
  fi
  case "${SHELL:-/bin/sh}" in
    */zsh)
      zdot=${ZDOTDIR:-$home_dir}
      rc_primary=$zdot/.zshrc
      rc_login=$zdot/.zprofile
      append_path_line "$rc_primary" "$posix_path_line"
      append_path_line "$rc_login" "$posix_path_line"
      configured_rcs="$rc_primary and $rc_login"
      activate_cmd=$posix_path_line
      ;;
    */bash)
      rc_primary=$home_dir/.bashrc
      if [ -f "$home_dir/.bash_profile" ]; then
        rc_login=$home_dir/.bash_profile
      elif [ -f "$home_dir/.bash_login" ]; then
        rc_login=$home_dir/.bash_login
      elif [ -f "$home_dir/.profile" ]; then
        rc_login=$home_dir/.profile
      elif [ "$os" = darwin ]; then
        rc_login=$home_dir/.bash_profile
      else
        rc_login=$home_dir/.profile
      fi
      append_path_line "$rc_primary" "$posix_path_line"
      append_path_line "$rc_login" "$posix_path_line"
      configured_rcs="$rc_primary and $rc_login"
      activate_cmd=$posix_path_line
      ;;
    */fish)
      rc_primary=${XDG_CONFIG_HOME:-$home_dir/.config}/fish/config.fish
      append_path_line "$rc_primary" "$fish_path_line"
      configured_rcs=$rc_primary
      activate_cmd=$fish_path_line
      ;;
    *)
      rc_primary=$home_dir/.profile
      append_path_line "$rc_primary" "$posix_path_line"
      configured_rcs=$rc_primary
      activate_cmd=$posix_path_line
      ;;
  esac

  existing=$(command -v supershell 2>/dev/null || true)
  if is_installed_binary "$existing"; then
    path_ready=1
    case "$existing" in
      "$root/bin/supershell"|"$root/bin//supershell") ;;
      *) shim_path=$existing ;;
    esac
  elif [ -n "$existing" ]; then
    shadowed_by=$existing
  else
    try_shim_dir "$home_dir/.local/bin"
    try_shim_dir "$home_dir/bin"
    if [ -z "${SUPERSHELL_INSTALL_DIR:-}" ]; then
      try_shim_dir /opt/homebrew/bin
      try_shim_dir /usr/local/bin
    fi
    if [ -n "$shim_path" ]; then
      path_ready=1
    fi
  fi
fi

SUPERSHELL_MEASUREMENTS=0 "$root/bin/supershell" --version
if [ "${SUPERSHELL_UPDATE:-0}" != 1 ]; then
  if [ "$path_ready" = 1 ]; then
    printf 'Installed %s. Run: supershell\n' "$version"
    if [ -n "$shim_path" ]; then
      printf 'Linked %s -> %s/bin/supershell (PATH also configured in %s).\n' "$shim_path" "$root" "$configured_rcs"
    fi
    printf 'Update: supershell update\n'
  else
    printf 'Installed %s. Update: supershell update\n' "$version"
    if [ -n "$shadowed_by" ]; then
      printf 'Note: %s is currently earlier in PATH than %s/bin/supershell.\n' "$shadowed_by" "$root"
    fi
    printf 'PATH is configured in %s.\n' "$configured_rcs"
    printf 'To start supershell in this terminal right now, run:\n  %s && supershell\n' "$activate_cmd"
    printf 'Or open a new terminal and run: supershell\n'
  fi
else
  printf 'Installed %s. Update: supershell update\n' "$version"
fi
if [ -n "$shim_path" ]; then
  printf 'Uninstall: remove %s, ~/.supershell/bin, versions and current; remove the PATH line from your shell config.\n' "$shim_path"
else
  printf 'Uninstall: remove ~/.supershell/bin, versions and current; remove the PATH line from your shell config.\n'
fi

if [ "$os" = darwin ]; then
  printf 'SuperShell will ask once to send notifications. Click Allow on the macOS banner.\n'
fi
