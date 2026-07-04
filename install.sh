#!/usr/bin/env bash
# Install Final Fantasy XIV 1.0 to a local Wine prefix on x86_64 Linux.
#
# Prereq: the FFXIV 1.0 install disc (or its ISO) is mounted under one of the
# usual removable-media roots (/run/media/$USER, /media/$USER, /media, /mnt) and
# contains ffxivsetup.exe. You can also pass a mounted directory or an .iso file
# as the first argument. The installer GUI will launch — you click through it
# manually. Everything else is automated.
#
# By default a self-contained Wine build (Kron4ek, amd64 WoW64) is downloaded
# into ./target/runtime/ so the 32-bit game runs on any distro WITHOUT the
# i386/multilib packages Wine 32-bit normally needs, and without admin rights.
# Pass --system-wine (or WINE_SOURCE=system) to use the wine already on $PATH.
#
# Re-running is safe; the download, Wine prefix, and staged ISO are reused if
# already present.
#
# Usage:
#   ./install.sh [--dry-run] [--system-wine] [--iso PATH | MOUNT_DIR | PATH.iso]
#
# Tunables (environment variables):
#   WINE_SOURCE    download (default) | system
#   WINE_VERSION   Kron4ek Wine build version               (default: 10.0)
#   WINE_FLAVOR    Kron4ek asset flavor                     (default: staging-amd64-wow64)
#                  Alternatives: staging-amd64 (needs 32-bit host libs),
#                  amd64-wow64, staging-x86, x86 (32-bit hosts).
#   WINE_URL       full override for the Wine tarball URL
#   WINEARCH       win64 (default for wow64) | win32
#   TARGET         install root                             (default: ./target)

set -euo pipefail
shopt -s nullglob

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${TARGET:-$HERE/target}"
RUNTIME="$TARGET/runtime"
PREFIX="$TARGET/prefix"
STAGE="$TARGET/iso/disc1"
ENV_SCRIPT="$TARGET/wine-env.sh"
WINE_DIR="$RUNTIME/wine"          # extracted, self-contained Kron4ek build

WINE_SOURCE="${WINE_SOURCE:-download}"
WINE_VERSION="${WINE_VERSION:-10.0}"
WINE_FLAVOR="${WINE_FLAVOR:-staging-amd64-wow64}"

USERNAME="${USER:-$(id -un)}"

DRY_RUN=0
ISO_ARG=""
TMP=""          # scratch dir for the Wine download
LOOP_DEV=""     # udisksctl loop device we attached for an .iso, if any

log()  { printf '\n\033[1;36m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Single EXIT handler for everything we might leave behind: the download temp
# dir, and any loop device we attached for an .iso (detached once its contents
# are staged locally, or on any early exit). Runs even when the script die()s.
cleanup() {
    [[ -n "$TMP" ]] && rm -rf "$TMP"
    if [[ -n "$LOOP_DEV" ]]; then
        udisksctl unmount     -b "$LOOP_DEV" >/dev/null 2>&1 || true
        udisksctl loop-delete -b "$LOOP_DEV" >/dev/null 2>&1 || true
    fi
    return 0
}
trap cleanup EXIT

usage() {
    # Print the leading comment block: skip the shebang, strip "# ", stop at the
    # first non-comment line (so it never depends on hardcoded line numbers).
    awk 'NR==1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
}

# ---------- 0. Parse arguments ----------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -n|--dry-run)    DRY_RUN=1; shift ;;
        --system-wine)   WINE_SOURCE="system"; shift ;;
        --iso)
            [[ $# -ge 2 ]] || die "--iso needs a path argument"
            ISO_ARG="$2"; shift 2 ;;
        -h|--help)       usage; exit 0 ;;
        -*)              die "unknown flag: $1 (see --help)" ;;
        *)               ISO_ARG="$1"; shift ;;
    esac
done

fetch() { # url out — download with curl or wget
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -L --fail --retry 3 -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$out" "$url"
    else
        die "need 'curl' or 'wget' to download the Wine build."
    fi
}

# ---------- 1. Host prerequisites ----------
log "Checking host prerequisites"
[[ "$(uname -s)" == "Linux" ]] || die "Linux only. (For macOS, use XIV-1.0-Apple-Silicon-Installer.)"

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    x86_64|amd64) ;;
    i?86)
        if [[ "$WINE_SOURCE" == "download" && "$WINE_FLAVOR" != *x86* ]]; then
            warn "32-bit host detected; switching WINE_FLAVOR to 'staging-x86'."
            WINE_FLAVOR="staging-x86"
        fi
        ;;
    *) die "unsupported CPU architecture '$HOST_ARCH' (this installer targets x86/x86_64)." ;;
esac

# The InstallShield GUI needs a graphical session. Warn, don't hard-fail (the
# user may be forwarding a display).
if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
    warn "no DISPLAY or WAYLAND_DISPLAY set — the installer GUI needs a graphical session."
fi

# Tools required for the download+extract path.
if [[ "$WINE_SOURCE" == "download" ]]; then
    command -v tar >/dev/null 2>&1 || die "'tar' is required to unpack the Wine build."
    command -v xz  >/dev/null 2>&1 || die "'xz' is required to unpack the Wine build (install xz-utils)."
fi

# Derive the prefix architecture (may be overridden below by an existing prefix).
if [[ -z "${WINEARCH:-}" ]]; then
    if [[ "$WINE_SOURCE" == "system" ]]; then
        WINEARCH="win64"
    else
        case "$WINE_FLAVOR" in *x86*) WINEARCH="win32" ;; *) WINEARCH="win64" ;; esac
    fi
fi

WINE_BUILD_BASENAME="wine-${WINE_VERSION}-${WINE_FLAVOR}"
WINE_URL="${WINE_URL:-https://github.com/Kron4ek/Wine-Builds/releases/download/${WINE_VERSION}/${WINE_BUILD_BASENAME}.tar.xz}"

# ---------- 2. Locate the FFXIV installer disc ----------
log "Locating the FFXIV installer disc"

# Returns 0 and echoes the containing directory if it holds ffxivsetup.exe.
dir_has_setup() {
    local d="$1" hit
    [[ -d "$d" ]] || return 1
    hit="$(find "$d" -maxdepth 1 -iname 'ffxivsetup.exe' 2>/dev/null | head -n1)"
    [[ -n "$hit" ]]
}

# Resolve a 7-Zip binary once: modern upstream '7zz' (the '7zip' package), or the
# legacy p7zip names '7z'/'7za'. Empty if none is installed.
SEVENZIP=""
for b in 7zz 7z 7za; do
    if command -v "$b" >/dev/null 2>&1; then SEVENZIP="$b"; break; fi
done

ISO_ROOT=""
STAGED_ALREADY=0
ISO_FILE_INPUT=0

# A completed stage always wins, so every source path is idempotent: re-runs
# reuse it instead of re-extracting/re-copying, and it works even if the
# original disc/.iso is gone. The sentinel is written only after a *full* stage,
# so an interrupted copy/extract is never mistaken for a complete one.
if [[ -f "$STAGE/.stage-complete" ]]; then
    STAGED_ALREADY=1
fi

if [[ "$STAGED_ALREADY" -eq 0 && -n "$ISO_ARG" ]]; then
    if [[ -d "$ISO_ARG" ]] && dir_has_setup "$ISO_ARG"; then
        ISO_ROOT="${ISO_ARG%/}"
    elif [[ -f "$ISO_ARG" && "$ISO_ARG" == *.[iI][sS][oO] ]]; then
        # An .iso file was given. Prefer a rootless extraction straight into the
        # stage dir (7-Zip), else a rootless loop-mount via udisksctl. Both avoid sudo.
        ISO_FILE_INPUT=1
        if [[ $DRY_RUN -eq 1 ]]; then
            :  # dry run: it *would* be staged into $STAGE; make no changes here
        elif [[ -n "$SEVENZIP" ]]; then
            log "Extracting ISO with $SEVENZIP into $STAGE (rootless, no mount)"
            mkdir -p "$STAGE"
            "$SEVENZIP" x -y "$ISO_ARG" -o"$STAGE" >/dev/null \
                || { rm -rf "$STAGE"; die "$SEVENZIP failed to extract '$ISO_ARG' — corrupt or truncated ISO?"; }
            dir_has_setup "$STAGE" || { rm -rf "$STAGE"; die "extracted ISO has no ffxivsetup.exe — is this the 1.0 disc?"; }
            touch "$STAGE/.stage-complete"
            STAGED_ALREADY=1
        elif command -v udisksctl >/dev/null 2>&1; then
            log "Loop-mounting ISO with udisksctl (rootless)"
            mp="$(udisksctl loop-setup -f "$ISO_ARG" 2>/dev/null | sed -n 's/.* as \(.*\)\.$/\1/p')" || true
            [[ -n "$mp" ]] || die "udisksctl loop-setup failed; mount the ISO manually and pass its mount dir."
            LOOP_DEV="$mp"   # cleanup() detaches this on exit
            # Mount it ourselves — headless/SSH sessions have no desktop auto-mount agent.
            ISO_ROOT="$(udisksctl mount -b "$mp" 2>/dev/null | sed -n 's/^Mounted .* at \(.*\)$/\1/p' | sed 's/\.$//')" || true
            if [[ -z "$ISO_ROOT" ]]; then
                # Already mounted by an agent, or slow to appear — discover via lsblk.
                for _ in 1 2 3 4 5; do
                    ISO_ROOT="$(lsblk -no MOUNTPOINT "$mp" 2>/dev/null | awk 'NF{print; exit}')" || true
                    [[ -n "$ISO_ROOT" ]] && break
                    sleep 1
                done
            fi
            [[ -n "$ISO_ROOT" ]] || die "could not mount loop device $mp for '$ISO_ARG'; mount it manually and pass its dir."
            dir_has_setup "$ISO_ROOT" || die "mounted ISO has no ffxivsetup.exe — is this the 1.0 disc?"
        else
            die "no 7-Zip (7zz/7z/7za) or udisksctl to open '$ISO_ARG'. Mount it (e.g. 'sudo mount -o loop \"$ISO_ARG\" /mnt') and re-run with that dir."
        fi
    else
        die "'$ISO_ARG' is neither a mounted disc dir containing ffxivsetup.exe nor an .iso file."
    fi
fi

# Auto-discover a mounted disc only when nothing has been resolved yet.
if [[ -z "$ISO_ROOT" && "$STAGED_ALREADY" -eq 0 && "$ISO_FILE_INPUT" -eq 0 ]]; then
    for cand in \
        "/run/media/$USERNAME"/* /run/media/*/* \
        "/media/$USERNAME"/* /media/* /mnt/*; do
        if dir_has_setup "$cand"; then ISO_ROOT="${cand%/}"; break; fi
    done
fi

if [[ "$STAGED_ALREADY" -eq 1 ]]; then
    log "Using previously staged ISO at $STAGE"
elif [[ "$ISO_FILE_INPUT" -eq 1 && $DRY_RUN -eq 1 ]]; then
    log "Dry run — ISO file '$ISO_ARG' would be staged to $STAGE"
elif [[ -n "$ISO_ROOT" ]]; then
    log "Found installer at: $ISO_ROOT"
else
    die "No mounted volume contains ffxivsetup.exe. Mount the FFXIV 1.0 ISO (or pass its
       mount dir / an .iso path) and retry. Searched: /run/media/$USERNAME, /media/$USERNAME,
       /media, /mnt."
fi

# If a prefix already exists, its architecture wins over the derived default.
# Done here (a pure filesystem read) so the dry-run plan reports the arch and
# install path a real run would actually use.
if [[ -f "$PREFIX/system.reg" ]]; then
    if [[ -d "$PREFIX/drive_c/windows/syswow64" ]]; then WINEARCH="win64"; else WINEARCH="win32"; fi
fi

# ---------- Plan summary / dry-run ----------
print_plan() {
    cat <<EOF
  ISO source     : ${ISO_ROOT:-$STAGE (staged)}
  Wine source    : $WINE_SOURCE
$( [[ "$WINE_SOURCE" == download ]] && printf '  Wine build     : %s\n  Wine URL       : %s\n' "$WINE_BUILD_BASENAME" "$WINE_URL" )
  Prefix arch    : $WINEARCH
  Target dir     : $TARGET
  Wine prefix    : $PREFIX
  Install path   : $PREFIX/drive_c/$( [[ "$WINEARCH" == win64 ]] && echo 'Program Files (x86)' || echo 'Program Files' )/SquareEnix/FINAL FANTASY XIV
EOF
}

if [[ $DRY_RUN -eq 1 ]]; then
    log "Dry run — plan only, no downloads or changes:"
    print_plan
    exit 0
fi

# ---------- 3. Lay down the target directory ----------
mkdir -p "$TARGET" "$RUNTIME"

# ---------- 4. Fetch (or locate) the Wine build ----------
if [[ "$WINE_SOURCE" == "download" ]]; then
    # Re-download when the extracted build doesn't match the requested
    # version/flavor, so changing WINE_VERSION/WINE_FLAVOR actually takes effect.
    if [[ ! -x "$WINE_DIR/bin/wine" \
          || "$(cat "$WINE_DIR/.build-id" 2>/dev/null || true)" != "$WINE_BUILD_BASENAME" ]]; then
        log "Fetching self-contained Wine build ($WINE_BUILD_BASENAME)"
        TMP="$(mktemp -d)"                       # cleanup() removes this on exit
        fetch "$WINE_URL" "$TMP/wine.tar.xz"
        tar -xJf "$TMP/wine.tar.xz" -C "$TMP"
        src="$(find "$TMP" -maxdepth 1 -type d -name 'wine-*' | head -n1)"
        [[ -n "$src" && -x "$src/bin/wine" ]] || die "extracted Wine build has no bin/wine — bad download?"
        rm -rf "$WINE_DIR"
        mv "$src" "$WINE_DIR"
        printf '%s\n' "$WINE_BUILD_BASENAME" > "$WINE_DIR/.build-id"
        rm -rf "$TMP"; TMP=""
    else
        log "Wine build already installed ($WINE_BUILD_BASENAME) — skipping download"
    fi
    WINE="$WINE_DIR/bin/wine"
    WINESERVER="$WINE_DIR/bin/wineserver"
else
    command -v wine >/dev/null 2>&1 || die "--system-wine set but no 'wine' on \$PATH. Install your distro's
       wine package (with 32-bit support) or drop --system-wine to download a self-contained build."
    WINE="$(command -v wine)"
    WINESERVER="$(command -v wineserver || echo "$(dirname "$WINE")/wineserver")"
    log "Using system Wine: $WINE"
fi

# ---------- 5. Write the environment helper script ----------
log "Writing $ENV_SCRIPT"
mkdir -p "$(dirname "$ENV_SCRIPT")"
{
    printf '%s\n' '# Source this file to use this install'\''s Wine:  source target/wine-env.sh'
    printf '%s\n' 'HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"'
    printf '%s\n' 'export WINEPREFIX="$HERE/prefix"'
    printf 'export WINEARCH="%s"\n' "$WINEARCH"
    if [[ "$WINE_SOURCE" == "download" ]]; then
        printf '%s\n' 'export WINE="$HERE/runtime/wine/bin/wine"'
        printf '%s\n' 'export WINESERVER="$HERE/runtime/wine/bin/wineserver"'
        printf '%s\n' 'export PATH="$HERE/runtime/wine/bin:$PATH"'
    else
        printf 'export WINE="%s"\n'       "$WINE"
        printf 'export WINESERVER="%s"\n' "$WINESERVER"
    fi
    # Disable the Mono/Gecko install prompts — FFXIV 1.0 needs neither. Merge
    # onto any value the user already exported rather than skip when it is set.
    printf '%s\n' 'export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}mscoree=;mshtml="'
    printf '%s\n' 'export WINEDEBUG="${WINEDEBUG:-fixme-all,err-all}"'
} > "$ENV_SCRIPT"

# shellcheck disable=SC1090
source "$ENV_SCRIPT"
"$WINE" --version >/dev/null 2>&1 || die "Wine failed to execute ($WINE). For a downloaded build this usually
       means a missing host library; for --system-wine, that wine isn't installed correctly."

# ---------- 6. Initialize the Wine prefix ----------
if [[ ! -f "$PREFIX/system.reg" ]]; then
    log "Bootstrapping Wine prefix at $PREFIX (arch: $WINEARCH)"
    "$WINE" wineboot --init
    "$WINESERVER" -w || true
    # Re-detect the arch the prefix was actually created with.
    if [[ -d "$PREFIX/drive_c/windows/syswow64" ]]; then WINEARCH="win64"; else WINEARCH="win32"; fi
else
    log "Wine prefix already initialized — skipping wineboot"
fi

# Install path depends on the prefix arch: a 32-bit app lands in "Program Files
# (x86)" on a win64 prefix, but plain "Program Files" on a win32 prefix.
if [[ "$WINEARCH" == "win64" ]]; then PF="Program Files (x86)"; else PF="Program Files"; fi
SE_DIR_REL="drive_c/$PF/SquareEnix/FINAL FANTASY XIV"
INSTALL_DIR="$PREFIX/$SE_DIR_REL"

# ---------- 7. Stage the ISO locally (survives disc eject/unmount) ----------
# Gate on the completion sentinel, not merely ffxivsetup.exe's presence, so an
# interrupted prior copy is re-done rather than trusted. A fresh copy starts
# from an empty dir so no stale partial files survive.
if [[ "$STAGED_ALREADY" -eq 1 || -f "$STAGE/.stage-complete" ]]; then
    log "ISO already staged at $STAGE — skipping copy"
else
    log "Staging ISO contents to $STAGE"
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    cp -R "$ISO_ROOT/." "$STAGE/"
    chmod -R u+w "$STAGE"
    touch "$STAGE/.stage-complete"
fi

# ---------- 8. Run the installer (requires manual click-through) ----------
if [[ -f "$INSTALL_DIR/ffxivboot.exe" ]]; then
    log "FFXIV already installed at $INSTALL_DIR — skipping installer"
else
    setup="$(find "$STAGE" -maxdepth 1 -iname 'ffxivsetup.exe' | head -n1)"
    [[ -n "$setup" ]] || die "ffxivsetup.exe not found in staged ISO at $STAGE."
    log "Launching ffxivsetup.exe — drive the InstallShield GUI manually."
    log "Leave the default install path (C:\\$PF\\SquareEnix\\FINAL FANTASY XIV)."
    # Don't let a non-zero installer exit (e.g. user Cancel, or a reboot-required
    # code) trip set -e — the verification block below decides success/failure.
    ( cd "$STAGE" && "$WINE" "$(basename "$setup")" ) || true
    log "Installer exited. Giving wineserver a moment to flush…"
    "$WINESERVER" -w || true
fi

# ---------- 9. Post-install verification ----------
log "Verifying install"

# If the expected path is empty, fall back to searching the prefix so we report
# where the install actually landed (e.g. a non-default path was chosen).
if [[ ! -f "$INSTALL_DIR/ffxivboot.exe" ]]; then
    found="$(find "$PREFIX/drive_c" -iname 'ffxivboot.exe' 2>/dev/null | head -n1)"
    if [[ -n "$found" ]]; then
        INSTALL_DIR="$(dirname "$found")"
        warn "install found at a non-default path: $INSTALL_DIR"
    fi
fi

fail=0
for exe in ffxivboot.exe ffxivupdater.exe ffxivconfig.exe; do
    if [[ -f "$INSTALL_DIR/$exe" ]]; then
        printf '  \342\234\223 %s\n' "$exe"
    else
        printf '  \342\234\227 %s (missing)\n' "$exe"
        fail=1
    fi
done

# `|| true`: on a missing/partial install, find/du exit non-zero and pipefail
# would otherwise abort the script here, skipping the diagnostic and the die below.
data_count=$(find "$INSTALL_DIR/data"   -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ' || true)
client_count=$(find "$INSTALL_DIR/client" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ' || true)
printf '  data/   subdirs: %s\n' "$data_count"
printf '  client/ subdirs: %s\n' "$client_count"
[[ "$data_count"   -ge 50 ]] || { printf '    (expected ~80+ data archives)\n'; fail=1; }
[[ "$client_count" -ge  3 ]] || { printf '    (expected chara, cut, script, sqwt, vfx)\n'; fail=1; }

install_size=$(du -sh "$INSTALL_DIR" 2>/dev/null | awk '{print $1}' || true)
printf '  total size: %s\n' "$install_size"

if [[ "$fail" -eq 0 ]]; then
    log "Install verified."
    cat <<EOF

Re-enter the environment later with:
  cd "$TARGET" && source ./wine-env.sh
  "\$WINE" "\$WINEPREFIX/$SE_DIR_REL/ffxivboot.exe"

Or point Garlemald Client at this install directory:
  $INSTALL_DIR
EOF
else
    die "Verification failed — check the installer output above."
fi
