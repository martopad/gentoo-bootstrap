#!/usr/bin/env bash
#
# stage3-fetch.sh — fetch, sha256-verify and extract the Gentoo stage3
# tarball into a mounted root. Form-A idempotence (MIGRATION-PLAN.md §1):
# gated on the stage's own /etc/portage/make.conf "S2 done" marker.
#
# Port of server-setup-live/src/stage3.rs:
#   - marker gate          install()             stage3.rs:48-62
#   - fetch + verify loop  download_and_verify   stage3.rs:83-155
#   - extraction           extract_archive       stage3.rs:157-177
#
# Usage: stage3-fetch.sh ROOT IMAGE CHECKSUM
#   ROOT       host-side mount target of the Gentoo root (e.g. /mnt/gentoo)
#   IMAGE      http(s) URL or local path of the stage3 tarball
#   CHECKSUM   expected sha256 of the tarball — bare hex digest or a full
#              `sha256sum` line ("HASH  name"); only the hash field is used

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "stage3-fetch.sh: must be run as root (lib.rs:54-58)" >&2
    exit 1
fi

if [ "$#" -ne 3 ]; then
    echo "usage: $(basename "$0") ROOT IMAGE CHECKSUM" >&2
    exit 2
fi

root=$1
image=$2
checksum=$3

if [ -z "$root" ] || [ ! -d "$root" ]; then
    echo "stage3-fetch.sh: root '$root' is empty or not a directory" >&2
    exit 2
fi
# Refuse the host root itself (a mis-specified ROOT must not resolve to '/';
# extracting stage3 into '/' is catastrophic). Mirror clean-mounts.sh.
if [ "$(realpath "$root")" = "/" ]; then
    echo "stage3-fetch.sh: refusing to operate on the host root '/'" >&2
    exit 2
fi

# --- form-A idempotence gate (stage3.rs:48-62) ---------------------------
# The stage's own /etc/portage/make.conf (the 507-byte stage file — no
# portage tree is shipped, so usr/portage is NOT the marker) is the stable
# "S2 done" marker. Re-extracting over a live tree would clobber the
# in-chroot state built up by later stages (stage3.rs:20-31).
marker="$root/etc/portage/make.conf"
if [ -f "$marker" ]; then
    echo "stage3-fetch: stage3 tree already extracted at $root ($marker present); skipping re-extraction to preserve the in-chroot state. To force a re-extraction, remove the marker and re-run."
    exit 0
fi

# --- fetch + verify, up to 3 attempts (stage3.rs:83-155) -----------------
readonly MAX_ATTEMPTS=3

# Archive filename: last path segment of IMAGE, fallback "stage3.tar.xz"
# (stage3.rs:85: `url.split('/').next_back().unwrap_or("stage3.tar.xz")`).
filename=$(basename "$image")
if [ -z "$filename" ]; then
    filename="stage3.tar.xz"
fi

# IMAGE is a local path when it is not an http/https URL
# (stage3.rs:90: `!url.starts_with("http://") && !url.starts_with("https://")`).
is_remote=0
case $image in
    http://* | https://*) is_remote=1 ;;
esac

# Download dir: temp, removed on exit, as the Rust tempdir is on drop
# (stage3.rs:67 `tempfile::tempdir()`, stage3.rs:75 "automatically deleted
# when temp_dir is dropped").
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

archive="$tmp_dir/$filename"
checksum_file="$tmp_dir/$filename.sha256"

# CHECKSUM is passed as an argument (this script's contract), so render
# the `<hash>  <name>` file that `sha256sum -c` consumes, instead of the
# Rust's per-attempt fetch of `{url}.sha256` (stage3.rs:107-132). A bare
# hex digest and a full `sha256sum` line both work: only the hash field
# is used.
expected=${checksum%% *}

attempt=0
while :; do
    attempt=$((attempt + 1))
    echo "stage3-fetch: attempt $attempt/$MAX_ATTEMPTS — fetching $image"

    # Download the archive: local path -> `cp` (stage3.rs:96-98);
    # http(s) URL -> `wget -O` (stage3.rs:100-103).
    downloaded=0
    if [ "$is_remote" -eq 1 ]; then
        if wget -O "$archive" "$image"; then
            downloaded=1
        fi
    else
        if cp "$image" "$archive"; then
            downloaded=1
        fi
    fi

    if [ "$downloaded" -eq 1 ]; then
        # The archive is named by its ABSOLUTE path so `sha256sum -c` works
        # from any CWD. (The Rust's relative `$filename` is a latent defect —
        # CommandRunner never sets current_dir, so a relative name resolves
        # against the caller's CWD and fails; MIGRATION-PLAN.md §7.)
        printf '%s  %s\n' "$expected" "$archive" > "$checksum_file"

        # Verify using sha256sum -c (stage3.rs:136-139). Capture the output so
        # a failure shows the real cause (open error vs. true mismatch).
        if verify_out=$(sha256sum -c "$checksum_file" 2>&1); then
            echo "stage3-fetch: checksum verified ($filename)"
            break
        else
            echo "stage3-fetch: checksum verification failed on attempt $attempt: $verify_out" >&2
        fi
    else
        echo "stage3-fetch: fetch failed on attempt $attempt" >&2
    fi

    # Constraint (stage3.rs:151-153): if the attempt failed, delete the
    # corrupted/partial download and its checksum file before retrying.
    rm -f "$archive" "$checksum_file"

    if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
        echo "stage3-fetch: failed to download and verify stage3 image after $MAX_ATTEMPTS attempts. IMAGE: $image" >&2
        exit 1
    fi
done

# --- extraction (stage3.rs:157-177) --------------------------------------
# Extract into the root of the target partition, preserving xattrs and
# numeric owners, per HANDBOOK §5 (stage3.rs:159-160; exact command
# stage3.rs:161-173).
echo "stage3-fetch: extracting $archive into $root"
tar -xpvf "$archive" --xattrs-include='*.*' --numeric-owner -C "$root"
echo "stage3-fetch: extraction complete"
