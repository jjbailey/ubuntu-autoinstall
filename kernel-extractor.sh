#!/bin/bash
# kernel-extractor.sh
# vim: set tabstop=4 shiftwidth=4 expandtab:

if [[ $# -ne 2 ]] ; then
    echo "Usage: $0 <path-to.iso> <output-dir>"
    exit 1
fi

set -euo pipefail

ISO="$1"
OUTDIR="$2"

if [[ ! -f $ISO ]] ; then
    echo "ERROR: ISO file not found: $ISO"
    exit 1
fi

if [[ $EUID -ne 0 ]] ; then
    echo "ERROR: must be run as root -- mounting the ISO needs loopback privileges"
    echo "       try: sudo $0 $ISO $OUTDIR"
    exit 1
fi

RUN_UID=${SUDO_UID:-$EUID}
RUN_GID=${SUDO_GID:-$(id -g)}
OUTDIR_CREATED=false
if [[ ! -d $OUTDIR ]] ; then
    OUTDIR_CREATED=true
fi
mkdir -p "$OUTDIR"
if [[ $OUTDIR_CREATED == true ]] ; then
    chown "$RUN_UID:$RUN_GID" "$OUTDIR"
fi

if [ ! -w "$OUTDIR" ] ; then
    echo "ERROR: Output directory not writable: $OUTDIR"
    exit 1
fi

MNT=$(mktemp -d)
FILE_LIST=""

cleanup()
{
    umount "$MNT" 2> /dev/null || true
    rmdir "$MNT" 2> /dev/null || true
    if [[ -n ${FILE_LIST:-} ]] ; then
        rm -f -- "$FILE_LIST"
    fi
}

trap cleanup EXIT

FILE_LIST=$(mktemp)

echo "[+] Mounting ISO..."

if ! mount -o loop,ro "$ISO" "$MNT" ; then
    echo "ERROR: Failed to mount ISO at $MNT"
    exit 1
fi

echo "[+] Searching for kernel, initrd, and squashfs root filesystem..."

KERNEL_LIST=()
INITRD_LIST=()

SQUASHFS_LIST=()

find "$MNT" -type f \( \
    -name 'linux' -o \
    -name 'vmlinuz*' -o \
    -name 'bzImage' -o \
    -name 'vmlinux' -o \
    -name 'initrd*' -o \
    -name 'initramfs*' -o \
    -name '*.squashfs' -o \
    -name 'install.img' \
    \) -print0 | sort -z > "$FILE_LIST"

while IFS= read -r -d '' f ; do
    fname=${f##*/}
    case "$fname" in
        linux | vmlinuz* | bzImage | vmlinux)
            KERNEL_LIST+=("$f")
            ;;
        initrd* | initramfs*)
            INITRD_LIST+=("$f")
            ;;
        *.squashfs | install.img)
            SQUASHFS_LIST+=("$f")
            ;;
    esac
done < "$FILE_LIST"

if [[ ${#KERNEL_LIST[@]} -eq 0 || ${#INITRD_LIST[@]} -eq 0 ]] ; then
    echo "[-] Failed to locate kernel or initrd"
    exit 1
fi

KERNEL=""
INITRD=""
if [[ ${#KERNEL_LIST[@]} -eq 1 && ${#INITRD_LIST[@]} -eq 1 ]] ; then
    KERNEL=${KERNEL_LIST[0]}
    INITRD=${INITRD_LIST[0]}
else
    MATCH_COUNT=0
    for kernel_candidate in "${KERNEL_LIST[@]}" ; do
        for initrd_candidate in "${INITRD_LIST[@]}" ; do
            if [[ ${kernel_candidate%/*} == "${initrd_candidate%/*}" ]] ; then
                MATCH_COUNT=$((MATCH_COUNT + 1))
                KERNEL=$kernel_candidate
                INITRD=$initrd_candidate
            fi
        done
    done

    if [[ $MATCH_COUNT -ne 1 ]] ; then
        echo "ERROR: Could not identify one unambiguous kernel/initrd pair"
        echo "       Kernel candidates:"
        printf '         %s\n' "${KERNEL_LIST[@]}"
        echo "       Initrd candidates:"
        printf '         %s\n' "${INITRD_LIST[@]}"
        exit 1
    fi
fi

echo "[+] Kernel : $KERNEL"
echo "[+] Initrd : $INITRD"
if [ "${#SQUASHFS_LIST[@]}" -gt 0 ] ; then
    echo "[+] Root filesystem images (${#SQUASHFS_LIST[@]}):"
    for f in "${SQUASHFS_LIST[@]}" ; do
        echo "      ${f#"$MNT"/}"
    done
else
    echo "[-] No .squashfs or install.img found (continuing)"
fi

echo "[+] Checking available disk space..."
TOTAL_SIZE=0
TOTAL_SIZE=$((TOTAL_SIZE + $(stat -c%s "$KERNEL")))
TOTAL_SIZE=$((TOTAL_SIZE + $(stat -c%s "$INITRD")))
DEST_NAMES=()
register_destination()
{
    local source=$1
    local name=${source##*/}
    local previous

    for previous in "${DEST_NAMES[@]}" ; do
        if [[ $previous == "$name" ]] ; then
            echo "ERROR: Multiple input files would overwrite $OUTDIR/$name"
            return 1
        fi
    done
    DEST_NAMES+=("$name")
}

register_destination "$KERNEL"
register_destination "$INITRD"
for f in "${SQUASHFS_LIST[@]}" ; do
    register_destination "$f"
done

for f in "${SQUASHFS_LIST[@]}" ; do
    TOTAL_SIZE=$((TOTAL_SIZE + $(stat -c%s "$f")))
done

AVAIL_KB=$(df -Pk "$OUTDIR" | awk 'NR==2 {print $4}')
TOTAL_SIZE_KB=$(((TOTAL_SIZE + 1023) / 1024))
if [ "$AVAIL_KB" -lt "$TOTAL_SIZE_KB" ] ; then
    echo "ERROR: Not enough space in $OUTDIR (need ${TOTAL_SIZE_KB} KB, available ${AVAIL_KB} KB)"
    exit 1
fi

echo "[+] Copying files to $OUTDIR..."

copy_file()
{
    local source=$1
    local destination="$OUTDIR/${source##*/}"

    cp --remove-destination --preserve=mode,timestamps -- "$source" "$destination"
    chown "$RUN_UID:$RUN_GID" "$destination"
    if [ ! -f "$destination" ] || [ "$(stat -c%s "$source")" != "$(stat -c%s "$destination")" ] ; then
        echo "ERROR: Failed to copy ${source##*/}"
        return 1
    fi
}

copy_file "$KERNEL"
copy_file "$INITRD"

for f in "${SQUASHFS_LIST[@]}" ; do
    copy_file "$f"
done

echo "[+] Done."
echo "Kernel: $OUTDIR/${KERNEL##*/}"
echo "Initrd: $OUTDIR/${INITRD##*/}"
for f in "${SQUASHFS_LIST[@]}" ; do
    echo "Root FS: $OUTDIR/${f##*/}"
done
