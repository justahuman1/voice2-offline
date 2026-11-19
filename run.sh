#!/bin/bash
set -euo pipefail

kokoro_dir=Vendor/kokoro-swift
cache_dir=.build/speak2-launcher

usage() {
    printf 'Usage: %s [setup|debug]\n' "$0"
}

select_build() {
    configuration=release
    xcode_configuration=Release
    if [[ "$1" == debug ]]; then
        configuration=debug
        xcode_configuration=Debug
    fi

    local xcode_version
    if xcode_version="$(xcodebuild -version 2>/dev/null)" && xcrun --find metal >/dev/null 2>&1; then
        backend=xcode
        toolchain="$xcode_version"
        binary_dir=".build/xcode/Build/Products/$xcode_configuration"
    else
        backend=clt
        toolchain="$(swift --version)" || return
        binary_dir=".build/$configuration"
    fi
    binary="$binary_dir/Speak2"
    stamp="$cache_dir/$backend-$configuration.fingerprint"
}

source_changes() {
    local directory="$1" source_tree
    shift
    git -C "$directory" diff --binary --no-ext-diff --no-textconv HEAD -- "$@" || return
    while IFS= read -r -d '' source_tree; do
        printf '%s\0' "$source_tree"
        git -C "$directory" hash-object -- "$source_tree" || return
    done < <(git -C "$directory" ls-files --others --exclude-standard -z -- "$@")
}

build_fingerprint() {
    {
        printf '%s\n' "$backend" "$configuration" "$toolchain"
        xcrun --show-sdk-path || return
        git rev-parse HEAD:Package.swift HEAD:Package.resolved HEAD:Sources || return
        git -C "$kokoro_dir" rev-parse HEAD || return
        source_changes . Package.swift Package.resolved Sources || return
        source_changes "$kokoro_dir" Package.swift Sources Packages || return
    } | git hash-object --stdin
}

binary_identity() {
    stat -f '%i:%m:%z' "$binary"
}

write_stamp() {
    local identity
    identity="$(binary_identity)" || return
    printf '%s %s\n' "$1" "$identity" > "$stamp"
}

sha256() {
    shasum -a 256 "$1" | awk '{ print $1 }'
}

install_metal_library() (
    if ! grep -Fq '"revision" : "61b9e011e09a62b489f6bd647958f1555bdf2896"' Package.resolved; then
        printf '%s\n' 'The Command Line Tools fallback needs a Metal library matching the pinned MLX source. Update the library pins in run.sh or build with Xcode.' >&2
        exit 1
    fi

    # MLX Swift 0.31.3 pins the same MLX source as the official 0.31.1 wheel.
    local os_major path_fragment wheel_sha library checksum temporary wheel
    os_major="$(sw_vers -productVersion)"
    os_major="${os_major%%.*}"
    if (( os_major >= 26 )); then
        path_fragment=51/bc/987cb99e3aafb296aa11ce5133838a10eae8447edd53168d0804d4fb3a14/mlx_metal-0.31.1-py3-none-macosx_26_0_arm64.whl
        wheel_sha=e7324b7c56b519ae67c025d3ced07e5d35bc3a9f19d4c45fe4927f385148c59e
    else
        path_fragment=39/66/2313497fdbc7fbadf8e026c09366e3f049f9114e65ca4edc23cdb8699186/mlx_metal-0.31.1-py3-none-macosx_14_0_arm64.whl
        wheel_sha=70741174131dbf7fdd479cb730e06e08c358eac3bf7905d9e884e7960cfdd5b8
    fi
    library="$cache_dir/mlx-$wheel_sha.metallib"
    checksum="$library.sha256"
    if [[ ! -s "$library" || ! -s "$checksum" || "$(sha256 "$library")" != "$(cat "$checksum")" ]]; then
        printf '%s\n' 'Downloading the matching precompiled MLX Metal library...'
        temporary="$(mktemp -d "$cache_dir/metal.XXXXXX")"
        trap 'rm -rf "$temporary"' EXIT
        wheel="$temporary/mlx.whl"
        curl --fail --silent --show-error --location --retry 2 "https://files.pythonhosted.org/packages/$path_fragment" -o "$wheel"
        if [[ "$(sha256 "$wheel")" != "$wheel_sha" ]]; then
            printf '%s\n' 'The downloaded MLX wheel failed checksum verification.' >&2
            exit 1
        fi
        unzip -p "$wheel" mlx/lib/mlx.metallib > "$temporary/mlx.metallib"
        test -s "$temporary/mlx.metallib"
        sha256 "$temporary/mlx.metallib" > "$temporary/mlx.sha256"
        mv "$temporary/mlx.metallib" "$library"
        mv "$temporary/mlx.sha256" "$checksum"
    fi

    if ! cmp -s "$library" "$binary_dir/mlx.metallib"; then
        install -m 644 "$library" "$binary_dir/mlx.metallib"
    fi
)

main() {
    cd "$(dirname "${BASH_SOURCE[0]}")"
    if [[ $# -gt 1 ]]; then usage >&2; return 2; fi
    local mode="${1:-}" fingerprint
    case "$mode" in
        ""|setup|debug) ;;
        -h|--help) usage; return 0 ;;
        *) usage >&2; return 2 ;;
    esac

    git submodule update --init --recursive -- "$kokoro_dir"
    if [[ "$mode" == setup ]] && xcodebuild -version >/dev/null 2>&1 && ! xcrun --find metal >/dev/null 2>&1; then
        printf '%s\n' 'Installing the Xcode Metal Toolchain...'
        xcodebuild -downloadComponent MetalToolchain
    fi
    select_build "$mode"
    mkdir -p "$cache_dir"
    fingerprint="$(build_fingerprint)"

    if [[ -x "$binary" && -f "$stamp" && "$(cat "$stamp")" == "$fingerprint $(binary_identity)" ]]; then
        printf 'Speak2 is up to date (%s, %s).\n' "$configuration" "$backend"
    else
        printf 'Building Speak2 (%s, %s)...\n' "$configuration" "$backend"
        if [[ "$backend" == xcode ]]; then
            xcodebuild -quiet -scheme Speak2 -configuration "$xcode_configuration" \
                -destination 'platform=macOS' -derivedDataPath .build/xcode build
        else
            swift build --build-system native -c "$configuration" --product Speak2 -j 6
        fi
        if [[ "$(build_fingerprint)" == "$fingerprint" ]]; then
            write_stamp "$fingerprint"
        fi
    fi

    if [[ "$backend" == clt ]]; then install_metal_library; fi
    if [[ "$mode" == setup ]]; then return 0; fi
    exec "$binary"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
