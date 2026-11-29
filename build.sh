#!/usr/bin/env bash
#
# Ligma build helper. The script wraps the Zig build with the environment
# checks and desktop-integration steps that a fresh checkout needs.
#
# Examples:
#   ./build.sh                 # install missing dependencies and build
#                              # (downloads a local Zig compiler if needed;
#                              # uses Shelly on Devario and builds QTermWidget
#                              # from source when it is not packaged)
#   ./build.sh --test          # build and run the unit tests
#   ./build.sh --debug         # Debug build
#   ./build.sh                 # build and install (pkexec prompts for auth)
#   ./build.sh --no-install    # build without installing
#   ./build.sh --install-deps  # force a dependency check/install
#   ./build.sh --run           # build and launch
#
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

OPTIMIZE="ReleaseSafe"
RUN_TESTS=0
DO_INSTALL=1
DO_INSTALL_DEPS=0
DO_RUN=0
DO_CLEAN=0
SUDO=()

usage() {
    cat <<'EOF'
Usage: ./build.sh [options]

Options:
  --debug       Build with Debug optimizations instead of ReleaseSafe.
  --release     Build with ReleaseSafe optimizations (default).
  --test        Run the unit tests with an offscreen Qt platform first.
  --install     Install the binary and assets after building (default).
  --no-install  Build only; do not install system-wide.
  --install-deps
                Force the development-package installer to run. This is
                automatic when a dependency is missing. If Zig 0.17+ is not
                available, an official compiler is downloaded to .tools/.
  --run         Launch the built binary after building.
  --clean       Remove .zig-cache/ and zig-out/ before building.
  -h, --help    Show this help text.

Examples:
  ./build.sh
  ./build.sh --test
  ./build.sh --no-install
  ./build.sh --debug --run
EOF
}

while (($# > 0)); do
    case "$1" in
        --debug) OPTIMIZE="Debug" ;;
        --release) OPTIMIZE="ReleaseSafe" ;;
        --test) RUN_TESTS=1 ;;
        --install) DO_INSTALL=1 ;;
        --no-install) DO_INSTALL=0 ;;
        --install-deps) DO_INSTALL_DEPS=1 ;;
        --run) DO_RUN=1 ;;
        --clean) DO_CLEAN=1 ;;
        -h|--help) usage; exit 0 ;;
        *)
            printf 'error: unknown option: %s\n\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

need_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        printf 'error: %s is required but was not found in PATH.\n' "$1" >&2
        exit 1
    fi
}

need_pkg() {
    if ! pkg-config --exists "$1"; then
        printf 'error: pkg-config could not find %s development files.\n' "$1" >&2
        pkg-config --print-errors --exists "$1" >&2 || true
        printf 'Install the missing development package or see README.md.\n' >&2
        exit 1
    fi
}

download_verified_archive() {
    local url="$1"
    local archive="$2"
    local expected_sha="$3"

    need_command tar
    need_command sha256sum
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        printf 'error: curl or wget is required to download %s.\n' "$url" >&2
        exit 1
    fi

    if [[ ! -f "$archive" ]]; then
        local partial="${archive}.part"
        rm -f "$partial"
        printf 'Downloading %s...\n' "$url"
        if command -v curl >/dev/null 2>&1; then
            if ! curl -fL --retry 3 -o "$partial" "$url"; then
                rm -f "$partial"
                printf 'error: could not download %s.\n' "$url" >&2
                exit 1
            fi
        else
            if ! wget -O "$partial" "$url"; then
                rm -f "$partial"
                printf 'error: could not download %s.\n' "$url" >&2
                exit 1
            fi
        fi
        mv -f "$partial" "$archive"
    fi

    local actual_sha
    actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        rm -f "$archive"
        printf 'error: checksum mismatch for %s.\n' "$url" >&2
        exit 1
    fi
}

zig_version_ok() {
    command -v zig >/dev/null 2>&1 || return 1
    local version
    version="$(zig version 2>/dev/null || true)"
    [[ -n "$version" ]] || return 1
    [[ "$(printf '%s\n' 0.17.0 "$version" | sort -V | head -n1)" == "0.17.0" ]]
}

is_devario() {
    [[ -r /etc/os-release ]] || return 1
    local id
    id="$(sed -n 's/^ID="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release)"
    [[ "$id" == "devario" ]]
}

system_deps_ready() {
    command -v g++ >/dev/null 2>&1 || return 1
    command -v pkg-config >/dev/null 2>&1 || return 1
    command -v lsblk >/dev/null 2>&1 || return 1
    command -v udisksctl >/dev/null 2>&1 || return 1
    command -v ffmpeg >/dev/null 2>&1 || return 1
    if is_devario && ! command -v matugen >/dev/null 2>&1; then
        return 1
    fi
    pkg-config --exists qtermwidget6 gstreamer-1.0 sqlite3 Qt6DBus Qt6Multimedia Qt6MultimediaWidgets
}

ZIG_BOOTSTRAP_VERSION="0.17.0"
QTERMWIDGET_VERSION="2.5.0"
LXQT_BUILD_TOOLS_VERSION="2.5.0"

activate_local_zig() {
    local dir
    for dir in "$ROOT"/.tools/zig-*-linux-*; do
        [[ -x "$dir/zig" ]] || continue
        export PATH="$dir:$PATH"
        hash -r
        if zig_version_ok; then
            return 0
        fi
    done
    return 1
}

bootstrap_zig() {
    if zig_version_ok; then
        return 0
    fi
    activate_local_zig && return 0

    local machine
    machine="$(uname -m)"
    local zig_arch
    local expected_sha
    case "$machine" in
        x86_64|amd64)
            zig_arch="x86_64"
            expected_sha="1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026"
            ;;
        aarch64|arm64)
            zig_arch="aarch64"
            expected_sha="9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8"
            ;;
        armv7l|armv6l|arm)
            zig_arch="arm"
            expected_sha="53f0045cdef7ba06da70a12b2ef654e4c5283b0139bc441aa7d84f364b46de43"
            ;;
        riscv64)
            zig_arch="riscv64"
            expected_sha="18ff032ac6cecf746a84259f6463264f13160ff88bc3b80722ce06f9479b82ed"
            ;;
        ppc64le|powerpc64le)
            zig_arch="powerpc64le"
            expected_sha="731e2887e66fff41fdc34f7fd9d8afa814d86d7426f5827805f8854b2977684b"
            ;;
        i386|i686|x86)
            zig_arch="x86"
            expected_sha="55e39e175cd5b3098afc29ec47b2590134f5b874175369fb9ae7b8e836d7531a"
            ;;
        loongarch64)
            zig_arch="loongarch64"
            expected_sha="5a6000b866201c3b3820b563fcfd29641185393e7d35039e50235db418d8367c"
            ;;
        s390x)
            zig_arch="s390x"
            expected_sha="13905f11989b65566c544d191d4bc5bd5d6f858e303208cf1d2f090e5d91b512"
            ;;
        *)
            printf 'error: no official Zig build is available for %s.\n' "$machine" >&2
            printf 'Download Zig 0.17.0 or newer manually from https://ziglang.org/download/\n' >&2
            exit 1
            ;;
    esac

    need_command tar
    need_command sha256sum
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        printf 'error: curl or wget is required to download Zig.\n' >&2
        exit 1
    fi

    local zig_name="zig-${zig_arch}-linux-${ZIG_BOOTSTRAP_VERSION}"
    local tools_dir="$ROOT/.tools"
    local archive="$tools_dir/${zig_name}.tar.xz"
    local destination="$tools_dir/$zig_name"
    local url="https://ziglang.org/download/${ZIG_BOOTSTRAP_VERSION}/${zig_name}.tar.xz"

    mkdir -p "$tools_dir"
    if [[ ! -f "$archive" ]]; then
        printf 'Zig %s was not found; downloading the official compiler...\n' "$ZIG_BOOTSTRAP_VERSION"
        printf '  %s\n' "$url"
        if command -v curl >/dev/null 2>&1; then
            if ! curl -fL --retry 3 -o "$archive" "$url"; then
                rm -f "$archive"
                printf 'error: could not download Zig.\n' >&2
                exit 1
            fi
        else
            if ! wget -O "$archive" "$url"; then
                rm -f "$archive"
                printf 'error: could not download Zig.\n' >&2
                exit 1
            fi
        fi
    fi

    local actual_sha
    actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        rm -f "$archive"
        printf 'error: Zig archive checksum mismatch.\n' >&2
        exit 1
    fi

    printf 'Extracting Zig %s into %s...\n' "$ZIG_BOOTSTRAP_VERSION" "$tools_dir"
    if ! tar -xJf "$archive" -C "$tools_dir"; then
        printf 'error: could not extract the Zig archive.\n' >&2
        exit 1
    fi
    rm -f "$archive"

    if [[ ! -x "$destination/zig" ]]; then
        printf 'error: Zig executable not found after extraction.\n' >&2
        exit 1
    fi

    export PATH="$destination:$PATH"
    hash -r
    if ! zig_version_ok; then
        printf 'error: the downloaded Zig compiler failed its version check.\n' >&2
        exit 1
    fi
    printf 'Using local Zig: %s (%s)\n' "$(zig version)" "$destination"
}

ensure_zig() {
    if zig_version_ok; then
        return 0
    fi
    activate_local_zig || true
    if zig_version_ok; then
        return 0
    fi
    bootstrap_zig
}

PRIV_KIND=""

setup_privilege() {
    if ((EUID == 0)); then
        PRIV_KIND="direct"
    elif command -v pkexec >/dev/null 2>&1; then
        PRIV_KIND="pkexec"
    elif command -v sudo >/dev/null 2>&1; then
        PRIV_KIND="sudo"
        sudo -v
    else
        printf 'error: this action needs root, pkexec, or sudo.\n' >&2
        exit 1
    fi
}

run_priv() {
    if [[ "$PRIV_KIND" == "direct" ]]; then
        "$@"
        return
    fi
    if [[ "$PRIV_KIND" == "sudo" ]]; then
        sudo "$@"
        return
    fi

    local status=0
    pkexec "$@" || status=$?
    if ((status == 0)); then
        return 0
    fi
    if ((status == 126 || status == 127)) && command -v sudo >/dev/null 2>&1; then
        printf 'pkexec was cancelled or unavailable; retrying with sudo.\n' >&2
        sudo "$@"
        return
    fi
    return "$status"
}

qtermwidget_ready() {
    pkg-config --exists qtermwidget6
}

install_qtermwidget() {
    if qtermwidget_ready; then
        return 0
    fi

    need_command cmake
    need_command make
    need_command nproc

    local tools_dir="$ROOT/.tools"
    local source_root="$tools_dir/qtermwidget-sources"
    local lxqt_archive="$tools_dir/lxqt-build-tools-${LXQT_BUILD_TOOLS_VERSION}.tar.gz"
    local qterm_archive="$tools_dir/qtermwidget-${QTERMWIDGET_VERSION}.tar.gz"
    local lxqt_src="$source_root/lxqt-build-tools-${LXQT_BUILD_TOOLS_VERSION}"
    local qterm_src="$source_root/qtermwidget-${QTERMWIDGET_VERSION}"
    local lxqt_prefix="$tools_dir/lxqt-build-tools-${LXQT_BUILD_TOOLS_VERSION}-prefix"
    local lxqt_build="$tools_dir/lxqt-build-tools-${LXQT_BUILD_TOOLS_VERSION}-build"
    local qterm_build="$tools_dir/qtermwidget-${QTERMWIDGET_VERSION}-build"

    mkdir -p "$tools_dir"
    download_verified_archive \
        "https://github.com/lxqt/lxqt-build-tools/archive/refs/tags/${LXQT_BUILD_TOOLS_VERSION}.tar.gz" \
        "$lxqt_archive" \
        "77dec4deef59576c00230df8d0adabdd598f8df4fc7007a895a5e10ad3208e81"
    download_verified_archive \
        "https://github.com/lxqt/qtermwidget/archive/refs/tags/${QTERMWIDGET_VERSION}.tar.gz" \
        "$qterm_archive" \
        "d21977cf4b4b0f37883a3d6c9af23b85604edc53b1281fc9170d189aaa8a4559"

    rm -rf "$source_root" "$lxqt_build" "$qterm_build"
    mkdir -p "$source_root"
    tar -xzf "$lxqt_archive" -C "$source_root"
    tar -xzf "$qterm_archive" -C "$source_root"

    printf '\nQTermWidget 2.x development files are missing; building %s from source...\n' "$QTERMWIDGET_VERSION"
    cmake -S "$lxqt_src" -B "$lxqt_build" \
        -DCMAKE_INSTALL_PREFIX="$lxqt_prefix" \
        -DCMAKE_BUILD_TYPE=Release
    cmake --build "$lxqt_build" --parallel "$(nproc)"
    cmake --install "$lxqt_build"

    cmake -S "$qterm_src" -B "$qterm_build" \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_PREFIX_PATH="$lxqt_prefix" \
        -DQTERMWIDGET_BUILD_PYTHON_BINDING=OFF \
        -DUSE_UTF8PROC=OFF
    cmake --build "$qterm_build" --parallel "$(nproc)"

    if [[ -z "${PRIV_KIND:-}" ]]; then
        setup_privilege
    fi
    printf 'Installing QTermWidget %s into /usr...\n' "$QTERMWIDGET_VERSION"
    run_priv cmake --install "$qterm_build"
    if command -v ldconfig >/dev/null 2>&1; then
        run_priv ldconfig
    fi

    if ! qtermwidget_ready; then
        printf 'error: QTermWidget was built but qtermwidget6.pc is still unavailable.\n' >&2
        exit 1
    fi
}

setup_devario_matugen() {
    if ! is_devario; then
        return 0
    fi
    if ((EUID == 0)) && [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        printf 'note: run ./build.sh as %s without sudo to configure Matugen for that account.\n' "$SUDO_USER" >&2
        return 0
    fi
    if ! command -v matugen >/dev/null 2>&1; then
        printf 'Matugen is not installed; skipping Ligma color setup.\n'
        return 0
    fi

    local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    local matugen_dir="$config_home/matugen"
    local template_dir="$matugen_dir/templates"
    local template_path="$template_dir/ligma-qt6ct.conf"
    local scheme_path="$config_home/qt6ct/colors/matugen.conf"
    local qt6ct_conf="$config_home/qt6ct/qt6ct.conf"
    local main_config="$matugen_dir/config.toml"
    local ligma_config="$config_home/ligma/matugen.toml"
    local marker_begin="# >>> ligma qt6ct >>>"
    local marker_end="# <<< ligma qt6ct <<<"

    mkdir -p "$template_dir" "$(dirname "$scheme_path")" "$(dirname "$ligma_config")"

    cat > "$template_path" <<'EOF'
[ColorScheme]
active_colors={{colors.on_surface.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.surface_container_high.default.hex}}, {{colors.surface_container_highest.default.hex}}, {{colors.surface_container_low.default.hex}}, {{colors.surface_container_lowest.default.hex}}, {{colors.on_surface.default.hex}}, {{colors.on_background.default.hex}}, {{colors.on_surface.default.hex}}, {{colors.background.default.hex}}, {{colors.background.default.hex}}, {{colors.shadow.default.hex}}, {{colors.primary.default.hex}}, {{colors.on_primary.default.hex}}, {{colors.secondary.default.hex}}, {{colors.primary.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.scrim.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.on_surface.default.hex}}, {{colors.on_surface_variant.default.hex}}
inactive_colors={{colors.on_surface_variant.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.surface_container_high.default.hex}}, {{colors.surface_container_highest.default.hex}}, {{colors.surface_container_low.default.hex}}, {{colors.surface_container_lowest.default.hex}}, {{colors.on_surface_variant.default.hex}}, {{colors.on_background.default.hex}}, {{colors.on_surface_variant.default.hex}}, {{colors.background.default.hex}}, {{colors.background.default.hex}}, {{colors.shadow.default.hex}}, {{colors.primary.default.hex}}, {{colors.on_primary.default.hex}}, {{colors.secondary.default.hex}}, {{colors.primary.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.scrim.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.on_surface_variant.default.hex}}, {{colors.outline.default.hex}}
disabled_colors={{colors.outline.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.surface_container_high.default.hex}}, {{colors.surface_container_highest.default.hex}}, {{colors.surface_container_low.default.hex}}, {{colors.surface_container_lowest.default.hex}}, {{colors.outline.default.hex}}, {{colors.on_background.default.hex}}, {{colors.outline.default.hex}}, {{colors.background.default.hex}}, {{colors.background.default.hex}}, {{colors.shadow.default.hex}}, {{colors.outline_variant.default.hex}}, {{colors.on_surface.default.hex}}, {{colors.outline.default.hex}}, {{colors.primary.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.scrim.default.hex}}, {{colors.surface_container.default.hex}}, {{colors.on_surface.default.hex}}, {{colors.outline.default.hex}}
EOF

    # Keep a Ligma-owned config so the scheme can always be regenerated with:
    # matugen color hex <seed> --config ~/.config/ligma/matugen.toml
    cat > "$ligma_config" <<EOF
[config]

[templates.ligma_qt6ct]
input_path = '$template_path'
output_path = '$scheme_path'
EOF

    local main_has_marker=0
    local main_has_qt6ct=0
    if [[ -f "$main_config" ]]; then
        if grep -qF "$marker_begin" "$main_config"; then main_has_marker=1; fi
        if grep -qF 'qt6ct/colors/matugen.conf' "$main_config"; then main_has_qt6ct=1; fi
    fi

    if ((main_has_marker == 0 && main_has_qt6ct == 0)); then
        if [[ ! -f "$main_config" ]]; then
            cat > "$main_config" <<EOF
[config]

$marker_begin
[templates.ligma_qt6ct]
input_path = '$template_path'
output_path = '$scheme_path'
$marker_end
EOF
        elif grep -Eq '^\[config\]' "$main_config"; then
            {
                printf '\n%s\n' "$marker_begin"
                printf '[templates.ligma_qt6ct]\n'
                printf "input_path = '%s'\n" "$template_path"
                printf "output_path = '%s'\n" "$scheme_path"
                printf '%s\n' "$marker_end"
            } >> "$main_config"
        else
            printf 'warning: %s has no [config] table; leaving it unchanged.\n' "$main_config" >&2
        fi
    fi

    if [[ ! -f "$qt6ct_conf" ]]; then
        cat > "$qt6ct_conf" <<EOF
[Appearance]
color_scheme_path=$scheme_path
custom_palette=true
EOF
    elif ! grep -qF 'matugen.conf' "$qt6ct_conf"; then
        printf 'note: %s selects another qt6ct scheme; Ligma will use that scheme instead.\n' "$qt6ct_conf" >&2
    fi

    # Respect an existing Matugen qt6ct template owned by the user.
    if ((main_has_qt6ct == 1 && main_has_marker == 0)) && [[ -f "$scheme_path" ]]; then
        printf 'Using the existing Matugen qt6ct setup in %s.\n' "$main_config"
        return 0
    fi

    local seed="#6750a4"
    local mode="dark"
    local scheme="scheme-fruit-salad"
    local prefs="$config_home/pearl/preferences.json"
    if [[ -r "$prefs" ]]; then
        local value
        value="$(sed -n 's/.*"seed"[[:space:]]*:[[:space:]]*"\(#[0-9A-Fa-f][0-9A-Fa-f]*\)".*/\1/p' "$prefs" | head -n1)"
        if [[ -n "$value" ]]; then seed="$value"; fi
        value="$(sed -n 's/.*"variant"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$prefs" | head -n1)"
        case "$value" in
            light|dark) mode="$value" ;;
        esac
        value="$(sed -n 's/.*"scheme"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$prefs" | head -n1)"
        if [[ -n "$value" ]]; then
            value="${value//_/-}"
            if [[ "$value" != scheme-* ]]; then value="scheme-$value"; fi
            case "$value" in
                scheme-content|scheme-expressive|scheme-fidelity|scheme-fruit-salad|scheme-monochrome|scheme-neutral|scheme-rainbow|scheme-tonal-spot|scheme-vibrant|scheme-smart)
                    scheme="$value" ;;
            esac
        fi
    fi

    printf 'Setting up Matugen for Ligma (%s, %s, %s)...\n' "$seed" "$mode" "$scheme"
    if ! matugen color hex "$seed" --mode "$mode" --type "$scheme" --config "$ligma_config"; then
        printf 'warning: Matugen could not generate %s.\n' "$scheme_path" >&2
        return 0
    fi
    if [[ -f "$scheme_path" ]]; then
        printf 'Matugen qt6ct scheme ready: %s\n' "$scheme_path"
    else
        printf 'warning: Matugen did not create %s.\n' "$scheme_path" >&2
    fi
}

confirm_install() {
    if [[ "${LIGMA_ASSUME_YES:-0}" == "1" ]]; then
        return 0
    fi
    local answer
    read -r -p "Install these packages with $1? [y/N] " answer
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
        *) printf 'Cancelled.\n'; exit 1 ;;
    esac
}

install_deps() {
    setup_privilege

    if command -v pacman >/dev/null 2>&1; then
        local packages=(base-devel pkgconf qt6-base qt6-multimedia sqlite qtermwidget
            gstreamer gst-plugins-base gst-plugins-good
            gst-plugins-bad gst-plugins-ugly gst-plugin-pipewire
            udisks2 util-linux ffmpeg zig)
        # Upstream Arch calls this package utf8proc, but some Arch-derived
        # distributions (for example Featherlite) package it as libutf8proc.
        if pacman -Si utf8proc >/dev/null 2>&1; then
            packages+=(utf8proc)
        elif pacman -Si libutf8proc >/dev/null 2>&1; then
            packages+=(libutf8proc)
        fi
        printf 'Detected pacman. Installing: %s\n' "${packages[*]}"
        confirm_install pacman
        run_priv pacman -S --needed --noconfirm "${packages[@]}"
    elif command -v apt-get >/dev/null 2>&1; then
        local packages=(build-essential pkg-config qt6-base-dev qt6-multimedia-dev
            libsqlite3-dev libutf8proc-dev libgstreamer1.0-dev
            libgstreamer-plugins-base1.0-dev gstreamer1.0-plugins-base
            gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
            gstreamer1.0-plugins-ugly gstreamer1.0-pipewire
            gstreamer1.0-alsa udisks2 util-linux ffmpeg)
        run_priv apt-get update
        local candidate=""
        local qterm_package=""
        for candidate in libqtermwidget-dev libqtermwidget6-2-dev \
            libqtermwidget6-dev libqtermwidget6-1-dev; do
            if apt-cache show "$candidate" >/dev/null 2>&1; then
                qterm_package="$candidate"
                break
            fi
        done
        if [[ -z "$qterm_package" ]]; then
            printf 'error: no Qt 6 QTermWidget development package was found.\n' >&2
            printf 'Install qtermwidget6 for Qt 6 manually, then rerun the build.\n' >&2
            exit 1
        fi
        packages+=("$qterm_package")
        printf 'Detected apt. Installing: %s\n' "${packages[*]}"
        confirm_install apt
        run_priv apt-get install -y "${packages[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        local packages=(gcc-c++ pkgconf-pkg-config qt6-qtbase-devel qt6-qtmultimedia-devel
            sqlite-devel qtermwidget-devel utf8proc-devel
            gstreamer1-devel gstreamer1-plugins-base-devel
            gstreamer1-plugins-base gstreamer1-plugins-good
            gstreamer1-plugins-bad-free gstreamer1-plugins-ugly-free
            pipewire-gstreamer udisks2 util-linux ffmpeg)
        printf 'Detected dnf. Installing: %s\n' "${packages[*]}"
        confirm_install dnf
        run_priv dnf install -y "${packages[@]}"
    elif command -v shelly >/dev/null 2>&1; then
        local packages=(gcc make pkgconf cmake qt6-base qt6-tools qt6-multimedia
            qt6-multimedia-gstreamer qt6-wayland sqlite gstreamer gst-plugins-base
            gst-plugins-good gst-plugins-bad gst-plugins-ugly
            gst-plugin-pipewire udisks2 util-linux ffmpeg matugen zig)
        printf 'Detected Shelly (Devario). Installing: %s\n' "${packages[*]}"
        confirm_install shelly
        run_priv shelly install standard --needed --no-confirm "${packages[@]}"
    else
        printf 'error: unsupported package manager.\n' >&2
        printf 'Install the packages listed in README.md manually.\n' >&2
        exit 1
    fi

    if ! qtermwidget_ready; then
        install_qtermwidget
    fi

    hash -r
}

activate_local_zig || true

if ((DO_INSTALL_DEPS)) || ! system_deps_ready; then
    if ! system_deps_ready; then
        printf 'Missing build dependencies; starting the package installer.\n'
    fi
    install_deps
fi

setup_devario_matugen

ensure_zig

need_command zig
need_command g++
need_command pkg-config
need_pkg qtermwidget6
need_pkg gstreamer-1.0
need_pkg sqlite3
need_pkg Qt6DBus
need_pkg Qt6Multimedia
need_pkg Qt6MultimediaWidgets
need_command ffmpeg

printf 'Ligma build\n'
printf '  Zig:      %s\n' "$(zig version)"
printf '  Optimize: %s\n' "$OPTIMIZE"
printf '  Root:     %s\n\n' "$ROOT"

if ((DO_CLEAN)); then
    printf 'Cleaning build outputs...\n'
    rm -rf .zig-cache zig-out
fi

printf 'Building...\n'
zig build -Doptimize="$OPTIMIZE"

if ((RUN_TESTS)); then
    printf '\nRunning tests...\n'
    QT_QPA_PLATFORM=offscreen zig build test -Doptimize="$OPTIMIZE"
fi

printf '\nBuild complete:\n'
printf '  %s\n' "$ROOT/zig-out/bin/ligma"
printf '  %s\n' "$ROOT/zig-out/share"

if ((DO_INSTALL)); then
    setup_privilege
    printf '\nInstalling to /usr...\n'
    if ! run_priv sh -c '
        set -e
        install -Dm755 "$1" /usr/bin/ligma
        cp -a "$2/." /usr/share/
        if command -v gtk-update-icon-cache >/dev/null 2>&1; then
            gtk-update-icon-cache -f -t /usr/share/icons/hicolor || true
        fi
        if command -v update-desktop-database >/dev/null 2>&1; then
            update-desktop-database /usr/share/applications || true
        fi
    ' sh "$ROOT/zig-out/bin/ligma" "$ROOT/zig-out/share"; then
        printf 'error: installation failed.\n' >&2
        exit 1
    fi
    printf 'Installed /usr/bin/ligma and desktop assets.\n'
fi

if ((DO_RUN)); then
    printf '\nLaunching Ligma...\n'
    exec "$ROOT/zig-out/bin/ligma"
fi
