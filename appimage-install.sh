#!/usr/bin/env bash
# appimage-install: Install an AppImage into ~/.local with desktop entry + icon extraction.
# Requires: p7zip (7z) or bsdtar. Optional: appimage-run (NixOS only), update-desktop-database.
set -euo pipefail

# ---------------------------------------------------------------------------
# Directories
# ---------------------------------------------------------------------------
APPDIR="${HOME}/.local/share/applications"
ICONDIR="${HOME}/.local/share/icons"
DESTDIR="${HOME}/AppImages"

# ---------------------------------------------------------------------------
# ANSI colors (disabled automatically for non-terminals)
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  RED=$'\033[31m'
  GREEN=$'\033[32m'
  YELLOW=$'\033[33m'
  CYAN=$'\033[36m'
  BOLD=$'\033[1m'
  RESET=$'\033[0m'
else
  RED="" GREEN="" YELLOW="" CYAN="" BOLD="" RESET=""
fi

# SC2059: never put variables in printf format strings — pass them as %s args instead.
# Tags padded to [ERROR] width so all messages align on the same column.
log()     { printf '%s[*]   %s %s\n' "$CYAN"   "$RESET" "$1"; }
success() { printf '%s[OK]  %s %s\n' "$GREEN"  "$RESET" "$1"; }
warn()    { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$1"; }
error()   { printf '%s[ERR] %s %s\n' "$RED"    "$RESET" "$1" >&2; }
info()    { printf '%s[INFO]%s %s\n' "$BOLD"   "$RESET" "$1"; }

# ---------------------------------------------------------------------------
# Cleanup trap
# ---------------------------------------------------------------------------
TMPWORK=""
cleanup() {
  [[ -n "$TMPWORK" && -d "$TMPWORK" ]] && rm -rf "$TMPWORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
have_cmd() { command -v "$1" &>/dev/null; }

make_tmpdir() {
  if have_cmd mktemp; then
    mktemp -d
  else
    local d="${TMPDIR:-/tmp}/appimage-install.$$"
    mkdir -p "$d"
    printf '%s' "$d"
  fi
}

# Derive a clean display name from a raw filename stem.
# OnlySend_0.1.1_amd64     →  OnlySend
# Signal-Desktop-6.2.0     →  Signal Desktop
# balenaEtcher-1.18.11-x64 →  balenaEtcher
# AppFlowy-0.5.5-linux      →  AppFlowy
clean_display_name() {
  local name="$1"
  # Strip common arch/OS suffixes (longer patterns first to avoid partial matches)
  local suffixes=(
    _x86_64 -x86_64 _amd64  -amd64
    _arm64  -arm64  _aarch64 -aarch64
    _i386   -i386   _i686   -i686
    _x64    -x64    _x32    -x32
    _linux  -linux  _Linux  -Linux
    _AppImage -AppImage
  )
  for s in "${suffixes[@]}"; do
    name="${name//${s}/}"
  done
  # Strip version-like segments: _0.1.2  _v2.3  -1.0.0  -v3  _0  etc.
  name="$(printf '%s' "$name" | sed -E 's/[_-][vV]?[0-9][^_-]*//g')"
  # Replace remaining _ and - with space, collapse runs, trim edges
  name="$(printf '%s' "$name" | tr '_-' '  ' | sed -E 's/  +/ /g' | sed -E 's/^ +| +$//')"
  printf '%s' "$name"
}

sanitize_id() {
  # Lowercase, replace non-alnum with '-', collapse runs, trim edges.
  # Input must be plain text — never pass colored strings here.
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9]/-/g' -e 's/-\{2,\}/-/g' -e 's/^-//' -e 's/-$//'
}

# Return a usable icon path, following symlinks. Empty if not found.
resolve_icon_path() {
  local p="$1" target
  [[ -n "$p" && ( -f "$p" || -L "$p" ) ]] || return 0
  target="$(readlink -f "$p" 2>/dev/null || true)"
  [[ -n "$target" && -f "$target" ]] || return 0
  case "${target,,}" in
    *.png|*.svg|*.xpm) printf '%s' "$target" ;;
  esac
}

# AppDir spec: root .desktop first, then */share/applications/*.desktop.
find_embedded_desktop() {
  local d="$1" desktop resolved
  desktop="$(find "$d" -maxdepth 1 -name '*.desktop' \( -type f -o -type l \) 2>/dev/null \
    | sort | head -n1 || true)"
  if [[ -n "$desktop" ]]; then
    resolved="$(readlink -f "$desktop" 2>/dev/null || true)"
    [[ -n "$resolved" && -f "$resolved" ]] && printf '%s' "$resolved" && return
  fi
  desktop="$(find "$d" \( -path '*/usr/share/applications/*.desktop' -o -path '*/share/applications/*.desktop' \) \
    \( -type f -o -type l \) 2>/dev/null | sort | head -n1 || true)"
  if [[ -n "$desktop" ]]; then
    resolved="$(readlink -f "$desktop" 2>/dev/null || true)"
    [[ -n "$resolved" && -f "$resolved" ]] && printf '%s' "$resolved"
  fi
}

desktop_field() {
  local file="$1" key="$2"
  grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- | tr -d '\r'
}

is_valid_embedded_desktop() {
  local file="$1" type name exec
  [[ -f "$file" ]] || return 1
  grep -q '^\[Desktop Entry\]' "$file" 2>/dev/null || return 1
  type="$(desktop_field "$file" Type)"
  name="$(desktop_field "$file" Name)"
  exec="$(desktop_field "$file" Exec)"
  [[ "${type,,}" == "application" ]] || return 1
  [[ -n "$name" && -n "$exec" ]]
}

# Icon= value from the embedded .desktop file.
desktop_icon_name() {
  local d="$1" desktop icon
  desktop="$(find_embedded_desktop "$d")"
  [[ -n "$desktop" ]] || return 0
  icon="$(desktop_field "$desktop" Icon)"
  if [[ -n "$icon" && "$icon" != "application-x-executable" ]]; then
    printf '%s' "$icon"
  fi
}

# Preserve %F / %U / etc. from the AppDir Exec=AppRun line.
build_exec_line() {
  local dest_appimage="$1" original_exec="${2:-}" args=""
  if [[ "$original_exec" =~ ^AppRun(.*)$ ]]; then
    args="${BASH_REMATCH[1]}"
  fi
  if [[ -n "$APPIMAGE_EXEC" ]]; then
    printf '%s "%s"%s' "$APPIMAGE_EXEC" "$dest_appimage" "$args"
  else
    printf '"%s"%s' "$dest_appimage" "$args"
  fi
}

write_desktop_from_template() {
  local src="$1" dest="$2" exec_line="$3" icon_path="$4"
  local line had_icon=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
      Exec=*) printf 'Exec=%s\n' "$exec_line" ;;
      Icon=*) printf 'Icon=%s\n' "$icon_path"; had_icon=1 ;;
      *)      printf '%s\n' "$line" ;;
    esac
  done < "$src" > "$dest"
  if (( ! had_icon )); then
    printf 'Icon=%s\n' "$icon_path" >> "$dest"
  fi
}

write_desktop_fallback() {
  local dest="$1" display_name="$2" exec_line="$3" icon_path="$4"
  cat > "$dest" <<EOF
[Desktop Entry]
Name=${display_name}
Exec=${exec_line}
Icon=${icon_path}
Type=Application
Categories=Utility;
Terminal=false
StartupNotify=true
EOF
}

# AppDir root icon file for a logical Icon= name (no extension per XDG spec).
root_icon_by_name() {
  local d="$1" name="$2" ext resolved
  for ext in png svg xpm; do
    resolved="$(resolve_icon_path "${d}/${name}.${ext}")"
    [[ -n "$resolved" ]] && printf '%s' "$resolved" && return
  done
}

# AppImage / AppDir spec: .DirIcon, then root icon matching desktop Icon=.
find_appdir_icon() {
  local d="$1" resolved icon_name
  resolved="$(resolve_icon_path "${d}/.DirIcon")"
  [[ -n "$resolved" ]] && printf '%s' "$resolved" && return

  icon_name="$(desktop_icon_name "$d")"
  if [[ -n "$icon_name" ]]; then
    resolved="$(root_icon_by_name "$d" "$icon_name")"
    [[ -n "$resolved" ]] && printf '%s' "$resolved"
  fi
}

# Rank hicolor size dirs: scalable > NxN (by pixel area).
hicolor_size_rank() {
  local segment="$1"
  if [[ "$segment" == "scalable" ]]; then
    printf '1000000'
  elif [[ "$segment" =~ ^([0-9]+)x([0-9]+)$ ]]; then
    printf '%d' $(( BASH_REMATCH[1] * BASH_REMATCH[2] ))
  else
    printf '0'
  fi
}

# Best matching icon under */share/icons/*/apps/ (largest resolution wins).
find_hicolor_icon() {
  local d="$1" icon_name="${2:-}" path best="" best_rank=0 rank size_dir
  if [[ -z "$icon_name" ]]; then
    icon_name="$(desktop_icon_name "$d")"
  fi
  [[ -n "$icon_name" ]] || return 0

  while IFS= read -r path; do
    [[ -f "$path" ]] || continue
    size_dir="$(printf '%s' "$path" | sed -n 's|.*/share/icons/[^/]*/\([^/]*\)/apps/.*|\1|p')"
    rank="$(hicolor_size_rank "$size_dir")"
    if (( rank > best_rank )); then
      best_rank=$rank
      best="$path"
    fi
  done < <(find "$d" -type f -path '*/share/icons/*/apps/*' \
    \( -iname "${icon_name}.png" -o -iname "${icon_name}.svg" -o -iname "${icon_name}.xpm" \) \
    2>/dev/null | sort)

  [[ -n "$best" ]] && printf '%s' "$best"
}

# Last resort: any png/svg in the tree (alphabetically first).
first_icon_in_dir() {
  local d="$1"
  # head closes the pipe after one line; with pipefail that SIGPIPEs sort/find on
  # large trees (500+ icons). Swallow the pipeline status — empty output means none.
  find "$d" -type f \( -iname '*.png' -o -iname '*.svg' \) 2>/dev/null \
    | sort \
    | head -n1 \
    || true
}

# Search order: AppDir spec → hicolor theme → any icon file.
find_icon_in_payload() {
  local d="$1" found icon_name
  found="$(find_appdir_icon "$d")"
  [[ -n "$found" ]] && printf '%s' "$found" && return

  icon_name="$(desktop_icon_name "$d")"
  found="$(find_hicolor_icon "$d" "$icon_name")"
  [[ -n "$found" ]] && printf '%s' "$found" && return

  first_icon_in_dir "$d"
}

extract_appimage_payload() {
  local appimage="$1" outdir="$2"
  if have_cmd 7z; then
    7z x "$appimage" "-o${outdir}" &>/dev/null || true
  elif have_cmd bsdtar; then
    bsdtar -xf "$appimage" -C "$outdir" &>/dev/null || true
  else
    warn "No extractor found (7z / bsdtar). Skipping icon extraction."
  fi
}

# prompt_yn "Question [y/N]" — returns 0 for yes, 1 for no
# Reads directly from /dev/tty to avoid any subshell stdout capture issues.
prompt_yn() {
  local answer
  printf '%s%-6s%s %s ' "$YELLOW" "[?]" "$RESET" "$1" >/dev/tty
  read -r answer </dev/tty
  case "${answer,,}" in
    y|yes) return 0 ;;
    *)     return 1 ;;
  esac
}

# prompt_value varname "Message" "default"
# Stores result in varname — avoids subshell so read works correctly.
prompt_value() {
  local _pv_var="$1" _pv_msg="$2" _pv_default="$3" _pv_answer
  printf '%s%-6s%s %s [%s]: ' "$YELLOW" "[?]" "$RESET" "$_pv_msg" "$_pv_default" >/dev/tty
  read -r _pv_answer </dev/tty
  # Assign to the caller's variable by name (no subshell needed)
  printf -v "$_pv_var" '%s' "${_pv_answer:-$_pv_default}"
}

usage() {
  printf '\n%sUsage:%s\n' "$BOLD" "$RESET"
  printf '  appimage-install <path/to/App.AppImage>\n\n'
}

# ---------------------------------------------------------------------------
# OS detection for targeted install hints
# ---------------------------------------------------------------------------
detect_os() {
  if [[ -f /etc/os-release ]]; then
    # shellcheck source=/dev/null
    source /etc/os-release
    printf '%s' "${ID:-unknown}"
  elif have_cmd uname; then
    printf '%s' "$(uname -s | tr '[:upper:]' '[:lower:]')"
  else
    printf '%s' "unknown"
  fi
}

# install_hint "pkg-nixos" "pkg-arch" "pkg-debian" "pkg-fedora"
# Prints a ready-to-run install command based on the detected OS.
install_hint() {
  local nix_pkg="$1" arch_pkg="$2" deb_pkg="$3" fed_pkg="$4"
  local os
  os="$(detect_os)"
  case "$os" in
    nixos)
      printf '  $ nix profile install nixpkgs#%s\n' "$nix_pkg" ;;
    arch|manjaro|endeavouros|garuda)
      printf '  $ sudo pacman -S %s\n' "$arch_pkg" ;;
    ubuntu|debian|linuxmint|pop)
      printf '  $ sudo apt install %s\n' "$deb_pkg" ;;
    fedora|rhel|centos|rocky|alma)
      printf '  $ sudo dnf install %s\n' "$fed_pkg" ;;
    opensuse*|sles)
      printf '  $ sudo zypper install %s\n' "$deb_pkg" ;;
    *)
      # Show all options when OS is unknown
      printf '  NixOS:  nix profile install nixpkgs#%s\n' "$nix_pkg"
      printf '  Arch:   sudo pacman -S %s\n' "$arch_pkg"
      printf '  Debian: sudo apt install %s\n' "$deb_pkg"
      printf '  Fedora: sudo dnf install %s\n' "$fed_pkg"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Dependency detection
# ---------------------------------------------------------------------------
detect_extractor() {
  if have_cmd 7z;     then printf '7z';     return; fi
  if have_cmd bsdtar; then printf 'bsdtar'; return; fi
  printf ''
}

is_nixos() {
  [[ -f /etc/os-release ]] && grep -qi '^ID=nixos' /etc/os-release
}

# appimage-run is an FHS wrapper for NixOS. Everywhere else, AppImages run
# directly (Type 2 runtimes are static-pie and do not need a system ld-linux).
# Override: APPIMAGE_EXEC=wrapper to force, APPIMAGE_EXEC= to opt out.
needs_appimage_run() {
  if [[ "${APPIMAGE_EXEC:-UNSET}" == "" ]]; then
    return 1
  fi
  if [[ "${APPIMAGE_EXEC:-UNSET}" != "UNSET" ]]; then
    return 0
  fi
  is_nixos
}

check_dependencies() {
  local missing_critical=() missing_optional=()

  # --- appimage-run (NixOS only, unless APPIMAGE_EXEC overrides) ---
  if needs_appimage_run; then
    APPIMAGE_EXEC="${APPIMAGE_EXEC:-appimage-run}"
    if ! have_cmd "$APPIMAGE_EXEC"; then
      missing_critical+=("appimage-run")
    fi
  else
    APPIMAGE_EXEC=""
  fi

  # --- extractor ---
  if [[ -z "$(detect_extractor)" ]]; then
    missing_optional+=("p7zip")
  fi

  # --- Critical: must have to continue ---
  if [[ ${#missing_critical[@]} -gt 0 ]]; then
    printf '\n'
    error "Missing required dependency: appimage-run"
    printf '\n'
    if is_nixos; then
      warn  "NixOS has no FHS layout; AppImages need appimage-run (or programs.appimage)."
    else
      warn  "APPIMAGE_EXEC is set to '${APPIMAGE_EXEC}' but that command was not found."
    fi
    warn  "Install it with:"
    printf '\n'
    install_hint "appimage-run" "appimage-run" "appimage-run" "appimage-run" | while IFS= read -r line; do
      info "$line"
    done
    printf '\n'
    if prompt_yn "Continue anyway and fix Exec= manually later? [y/N]"; then
      warn "Proceeding. The generated .desktop will use direct Exec= (may not work on NixOS)."
      APPIMAGE_EXEC=""
    else
      exit 1
    fi
  fi

  # --- Optional: warn but never block ---
  if [[ ${#missing_optional[@]} -gt 0 ]]; then
    warn "p7zip not found — icon extraction will be skipped."
    warn "Install with:"
    install_hint "p7zip" "p7zip" "p7zip-full" "p7zip" | while IFS= read -r line; do
      warn "  ${line}"
    done
    printf '\n'
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  if [[ $# -lt 1 ]]; then
    error "No AppImage file provided."
    usage
    exit 1
  fi

  local appimage="$1"
  if [[ ! -f "$appimage" ]]; then
    error "File not found: ${appimage}"
    exit 1
  fi

  # Make path absolute
  appimage="$(cd "$(dirname "$appimage")" && pwd)/$(basename "$appimage")"

  printf '\n%sAppImage Installer%s\n' "$BOLD" "$RESET"
  printf '%s\n\n' "──────────────────"

  check_dependencies
  if [[ -n "$APPIMAGE_EXEC" ]]; then
    log "Launcher : ${APPIMAGE_EXEC}"
  else
    log "Launcher : direct AppImage path"
  fi

  # --- Extract payload early for embedded .desktop + icon metadata ---
  local filename stem default_name display_name file_id embedded_desktop=""
  filename="$(basename "$appimage")"
  stem="${filename%%.*}"                       # drop extension(s): foo.AppImage → foo
  default_name="$(clean_display_name "$stem")" # fallback when no embedded .desktop

  log "Reading AppImage metadata..."
  TMPWORK="$(make_tmpdir)"
  extract_appimage_payload "$appimage" "$TMPWORK"
  embedded_desktop="$(find_embedded_desktop "$TMPWORK")"
  if [[ -n "$embedded_desktop" ]] && is_valid_embedded_desktop "$embedded_desktop"; then
    default_name="$(desktop_field "$embedded_desktop" Name)"
  else
    embedded_desktop=""
  fi

  # --- Prompt for display name — default from embedded .desktop or filename ---
  prompt_value display_name "Application name (for install paths)" "$default_name"
  [[ -z "$display_name" ]] && display_name="$default_name"

  file_id="$(sanitize_id "$display_name")"
  [[ -z "$file_id" ]] && file_id="$(sanitize_id "$default_name")"

  local dest_appimage="${DESTDIR}/${file_id}.AppImage"
  local desktop_file="${APPDIR}/${file_id}.desktop"

  printf '\n'
  log "Name     : ${display_name}"
  log "ID       : ${file_id}"
  log "AppImage : ${dest_appimage}"
  log "Desktop  : ${desktop_file}"
  if [[ -n "$embedded_desktop" ]]; then
    log "Source   : embedded .desktop"
  else
    warn "No embedded .desktop — will generate a minimal launcher."
  fi
  printf '\n'

  mkdir -p "$APPDIR" "$ICONDIR" "$DESTDIR"

  # --- Make executable ---
  if [[ ! -x "$appimage" ]]; then
    chmod +x "$appimage"
    success "Made executable: ${appimage}"
  fi

  # --- Move / rename ---
  if [[ "$appimage" != "$dest_appimage" ]]; then
    if [[ -f "$dest_appimage" ]]; then
      error "'${file_id}.AppImage' already exists in ${DESTDIR}."
      if prompt_yn "Overwrite? [y/N]"; then
        rm -f "$dest_appimage"
      else
        exit 1
      fi
    fi
    mv "$appimage" "$dest_appimage"
    success "Moved to: ${dest_appimage}"
  else
    success "AppImage already in the correct location."
  fi

  [[ ! -x "$dest_appimage" ]] && chmod +x "$dest_appimage"

  # --- Extract icon (payload already in TMPWORK) ---
  local icon_path="${file_id}"
  log "Extracting icon from AppImage..."

  local found_icon
  found_icon="$(find_icon_in_payload "$TMPWORK")"

  if [[ -n "$found_icon" && -f "$found_icon" ]]; then
    local ext="${found_icon##*.}"
    cp "$found_icon" "${ICONDIR}/${file_id}.${ext}"
    icon_path="${ICONDIR}/${file_id}.${ext}"
    success "Icon saved: ${icon_path}"
  else
    warn "No icon found — using name as icon fallback."
  fi

  # --- Write .desktop from embedded file or fallback template ---
  local exec_line original_exec=""
  if [[ -n "$embedded_desktop" ]]; then
    original_exec="$(desktop_field "$embedded_desktop" Exec)"
  fi
  exec_line="$(build_exec_line "$dest_appimage" "$original_exec")"

  if [[ -n "$embedded_desktop" ]]; then
    write_desktop_from_template "$embedded_desktop" "$desktop_file" "$exec_line" "$icon_path"
    success ".desktop created from AppImage metadata: ${desktop_file}"
  else
    write_desktop_fallback "$desktop_file" "$display_name" "$exec_line" "$icon_path"
    success ".desktop created: ${desktop_file}"
  fi

  # --- Optionally edit .desktop ---
  printf '\n'
  if prompt_yn "Open the .desktop file in your editor? [y/N]"; then
    local editor="${EDITOR:-}"
    if [[ -z "$editor" ]]; then
      for e in nano vim vi micro; do
        if have_cmd "$e"; then editor="$e"; break; fi
      done
    fi
    if [[ -n "$editor" ]] && have_cmd "$editor"; then
      "$editor" "$desktop_file" </dev/tty
    else
      warn "No suitable editor found. Set \$EDITOR to your preferred editor."
    fi
  fi

  # --- Update desktop database ---
  if have_cmd update-desktop-database; then
    update-desktop-database "$APPDIR" &>/dev/null || true
    log "Desktop database updated."
  fi

  printf '\n'
  success "${display_name} installed and integrated successfully."
}

main "$@"
