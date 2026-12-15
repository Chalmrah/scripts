#!/usr/bin/env bash
# winimage — image a whole GPT disk (e.g. a Windows 11 SSD) partition by
# partition with partclone + zstd into a single tar, and restore it.
#
# Usage:
#   winimage [-n] backup  <disk> <archive.tar>
#   winimage [-n] restore <archive.tar> <disk>
#
#   -n, --dry-run  check everything and show the plan, but write nothing.
#                  Doesn't need root.
#   <disk>         a whole disk; a bare name like nvme1n1 means /dev/nvme1n1.
#
# Filesystems partclone knows (ntfs, vfat, ext4, ...) are imaged by used blocks
# only; partitions with no filesystem (MSR) are copied raw and compressed.
# Members are zstd-compressed individually, so the tar itself is not.
#
# Env overrides:
#   WINIMAGE_ZSTD_LEVEL=19   compression level (1-22)
#   WINIMAGE_RAW_BITLOCKER=1 dd BitLocker volumes instead of refusing (full
#                            size, won't compress)
#
#   WINIMAGE_RAW=1           show partclone/dd's own output instead of the
#                            formatted view
#
# partclone and dd output isn't kept: a failed partition shows the tool's last
# lines instead.
set -euo pipefail

# Colour only on a terminal, and never when NO_COLOR is set (no-color.org).
if [ -t 1 ] && [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    B=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' CYN=$'\e[36m' RST=$'\e[0m'
else
    B='' DIM='' RED='' GRN='' YEL='' CYN='' RST=''
fi
# Glyphs: the ASCII set when the locale isn't UTF-8 or on the Linux console
# (a live USB's text console is the likely place to run this).
if [ "$(locale charmap 2>/dev/null)" = UTF-8 ] && [ "${TERM:-}" != linux ]; then
    OK='✓' BAD='✗' SEP='·' ARR='→' HR='─' BUSY='⋯' UI_ASCII=0
else
    OK='+' BAD='x' SEP='-' ARR='->' HR='-' BUSY='..' UI_ASCII=1
fi
export UI_ASCII
RULE=$(printf '%60s' '' | sed "s/ /$HR/g")
err()  { printf '%s%s %s%s\n' "$RED" "$BAD" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
warn() { printf '%s! %s%s\n' "$YEL" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
heading() { local t="$HR$HR $1 "; printf '\n%s%s%s%s\n' "$B$CYN" "$t" "${RULE:${#t}}" "$RST"; }
field() { printf '  %s%-9s%s %s\n' "$DIM" "$1" "$RST" "$2"; }
# Under sudo, $HOME is root's; show paths relative to the invoking user's home.
SHOWN_HOME="$HOME"
if [ -n "${SUDO_USER:-}" ]; then
    SHOWN_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
fi
tildify() { printf '%s' "${1/#"$SHOWN_HOME"/\~}"; }
# Decimal units: 512 B, 34 KB, 12 MB, 24.1 GB, 1.3 TB.
human() {
    awk -v b="$1" 'BEGIN { split("B KB MB GB TB PB", u, " "); i = 1
        while (b >= 1000 && i < 6) { b /= 1000; i++ }
        if (i >= 4) printf "%.1f %s", b, u[i]; else printf "%.0f %s", b, u[i] }'
}
duration() { printf '%dm %ds' $(($1 / 60)) $(($1 % 60)); }
# A dim line that overwrites itself; only on a terminal.
STATUS_SHOWN=0
status() { [ -t 1 ] || return 0; printf '\r\e[K%s%s%s' "$DIM" "$1" "$RST"; STATUS_SHOWN=1; }
clear_status() { [ "$STATUS_SHOWN" = 1 ] && printf '\r\e[K'; STATUS_SHOWN=0; }

# Check every tool either mode needs before anything else runs, so a missing
# one fails here rather than halfway through imaging or, worse, after the
# partition table has been rewritten. Each entry is command:package.
# partclone.ntfs and .vfat cover every Windows disk; other filesystems found
# on the disk are checked again when it's planned.
missing=()
for dep in lsblk:util-linux blockdev:util-linux sfdisk:util-linux \
           sgdisk:gptfdisk partprobe:parted udevadm:systemd getent:glibc \
           partclone.ntfs:partclone partclone.vfat:partclone zstd:zstd \
           tar:tar python3:python awk:gawk sed:sed grep:grep \
           dd:coreutils sha256sum:coreutils mktemp:coreutils realpath:coreutils \
           df:coreutils stat:coreutils cut:coreutils wc:coreutils \
           dirname:coreutils sync:coreutils; do
    command -v "${dep%%:*}" > /dev/null || missing+=("${dep%%:*}  (package: ${dep#*:})")
done
# The checksum pass needs GNU tar's --to-command, and waiting on the
# formatter's process substitution needs bash 4.4 or later.
if command -v tar > /dev/null && ! tar --version 2>/dev/null | grep -q 'GNU tar'; then
    missing+=("tar is not GNU tar; the checksum check needs --to-command  (package: tar)")
fi
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    missing+=("bash $BASH_VERSION is too old; needs 4.4 or later  (package: bash)")
fi
if [ "${#missing[@]}" -gt 0 ]; then
    err "winimage can't run until these are sorted:" "${missing[@]}"
    exit 1
fi

usage() {
    sed -n '5,11p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

DRY=0 args=()
for a in "$@"; do
    case "$a" in
        -n|--dry-run) DRY=1 ;;
        -h|--help) usage ;;
        -*) err "Unknown option $a."; usage ;;
        *) args+=("$a") ;;
    esac
done
set -- "${args[@]}"
[ $# -eq 3 ] || usage
MODE=$1
case "$MODE" in
    backup)  DISK=$2 ARCHIVE=$3 ;;
    restore) ARCHIVE=$2 DISK=$3 ;;
    *) usage ;;
esac
case "$DISK" in /*) ;; *) DISK="/dev/$DISK" ;; esac
ARCHIVE="$(realpath -m -- "$ARCHIVE")"
ZSTD_LEVEL=${WINIMAGE_ZSTD_LEVEL:-${ZSTD_LEVEL:-19}}
RAW_BITLOCKER=${WINIMAGE_RAW_BITLOCKER:-${RAW_BITLOCKER:-0}}


[ -b "$DISK" ] || { err "$DISK is not a block device."; exit 1; }
[ "$(lsblk -dno TYPE "$DISK")" = disk ] ||
    { err "$DISK is a partition, not a whole disk." "Pass the disk itself, e.g. ${DISK%p[0-9]*}."; exit 1; }

# The formatter leaves the tool's last lines here, for the failure message.
TAILF="$(mktemp)"

# Things that stop the run. Collected rather than fatal one at a time, so a
# dry run (and a real one) lists everything wrong in one go.
problems=()
[ "$DRY" = 1 ] || [ "$EUID" -eq 0 ] || problems+=("Not running as root: use sudo winimage $MODE ...")
check_unmounted() {
    local name mnt
    while read -r name mnt; do
        [ -n "$mnt" ] && problems+=("$name is mounted on $mnt; unmount it first.")
    done < <(lsblk -lnpo NAME,MOUNTPOINTS "$DISK" | awk 'NF > 1 { print $1, $2 }')
}
check_unmounted

disk_desc() {
    local model size
    model="$(lsblk -dno MODEL "$1" | sed 's/ *$//')"
    size="$(lsblk -bdno SIZE "$1")"
    printf '%s  %s(%s%s)%s' "$1" "$DIM" "${model:+$model $SEP }" "$(human "$size")" "$RST"
}

# One line per partition: <path> <partnum> <fstype or -> <bytes> <type name>
partitions() {
    # -r escapes spaces as \x20, so fields split cleanly; %b decodes them.
    local name type partn fstype size tname
    lsblk -rnpbo NAME,TYPE,PARTN,FSTYPE,SIZE,PARTTYPENAME "$1" |
        while read -r name type partn fstype size tname; do
            [ "$type" = part ] || continue
            # An empty FSTYPE collapses its column, so the type name moves left.
            if [[ ! $size =~ ^[0-9]+$ ]]; then
                tname=$size size=$fstype fstype=''
            fi
            printf '%s\t%s\t%s\t%s\t%b\n' "$name" "$partn" "${fstype:--}" "$size" "$tname"
        done
}

partition_path() {
    lsblk -lnpo NAME,TYPE,PARTN "$1" | awk -v n="$2" '$2 == "part" && $3 == n { print $1 }'
}

# partclone/dd stderr goes through this: a 20-cell progress bar on one dim
# status line, real errors shown, and the last 15 other lines written to the
# tail file at EOF (nothing else is kept).
FORMATTER_PY=$(cat <<'PY'
import collections, os, re, select, shutil, signal, sys, time

# Ctrl-C reaches the whole pipeline; keep reading so the tool's last words get
# shown, and exit on EOF once it's gone.
signal.signal(signal.SIGINT, signal.SIG_IGN)

tailpath, label, total = sys.argv[1], sys.argv[2], int(sys.argv[3] or 0)
if os.environ.get('UI_ASCII') == '1':
    FULL, EMPTY, BUSY, SEP = '#', '.', '..', '-'
else:
    FULL, EMPTY, BUSY, SEP = '█', '░', '⋯', '·'
out = sys.stdout
ISTTY = out.isatty()
COLOUR = ISTTY and not os.environ.get('NO_COLOR')
def c(code):
    return (lambda s: f'\x1b[{code}m{s}\x1b[0m') if COLOUR else (lambda s: s)
DIM, RED, YEL = c('2'), c('31'), c('33')
tail = collections.deque(maxlen=15)
ANSI = re.compile(r'\x1b\[[0-9;?]*[A-Za-z]')
start = time.monotonic()

shown = False
def status(text):
    global shown
    if not ISTTY:
        return
    width = shutil.get_terminal_size((80, 24)).columns - 1
    out.write('\r\x1b[K' + DIM(text[:width]))
    out.flush()
    shown = True

def say(s):
    global shown
    if shown:
        out.write('\r\x1b[K')
        shown = False
    out.write(s + '\n')
    out.flush()

def bar(p):
    n = max(0, min(20, int(p / 5)))
    return FULL * n + EMPTY * (20 - n)

def dur(s):
    s = int(s)
    return f'{s // 60}m {s % 60:02d}s' if s >= 60 else f'{s}s'

def human_rate(bps):
    for u in ('B', 'KB', 'MB', 'GB', 'TB'):
        if bps < 1000 or u == 'TB':
            return f'{bps:.0f} {u}/s' if u in ('B', 'KB', 'MB') else f'{bps:.1f} {u}/s'
        bps /= 1000

def show(pct, extra):
    status(f'  {BUSY} {label}  {bar(pct)} {pct:3.0f}%  ' + f' {SEP} '.join(x for x in extra if x))

NOISE = re.compile(r'current block:|Total Time:|records (in|out)$|^Partclone v|^Syncing|'
                   r'^(Starting to|Reading Super|Calculating bitmap|done!|memory needed|'
                   r'File system:|Device size:|Space in use:|Free Space:|Block size:|'
                   r'Partclone successfully|Cloned successfully|Restored successfully)')
BAD = re.compile(r'(?i)error|fail|abort|dirty|hibernat|bad sector|cannot|can.t|unable|denied')

def handle(seg):
    s = ANSI.sub('', seg).strip()
    if not s:
        return
    m = re.search(r'Completed:\s*([\d.]+)%', s)
    if m:   # partclone
        rate = re.search(r'Rate:\s*([\d.]+)\s*([KMGT]?B)/min', s)
        rem = re.search(r'Remaining:\s*(\d+):(\d+):(\d+)', s)
        left = int(rem[1]) * 3600 + int(rem[2]) * 60 + int(rem[3]) if rem else None
        show(float(m[1]), [f'{rate[1]} {rate[2]}/min' if rate else '',
                           f'{dur(left)} left' if left else ''])
        return
    m = re.match(r'(\d+) bytes .*copied, ([\d.]+) s', s)
    if m:   # dd status=progress
        done, secs = int(m[1]), float(m[2])
        bps = done / secs if secs else 0
        pct = 100 * done / total if total else 0
        left = (total - done) / bps if bps and total else None
        show(pct, [human_rate(bps) if bps else '', f'{dur(left)} left' if left else ''])
        return
    if NOISE.search(s):
        return
    tail.append(s)
    if BAD.search(s):
        say('    ' + RED(s))
    elif re.search(r'(?i)warn', s):
        say('    ' + YEL(s))

buf = ''
while True:
    data = os.read(0, 65536)
    if not data:
        break
    text = data.decode('utf-8', 'replace')
    buf += text
    while True:
        m = re.search(r'[\r\n]', buf)
        if not m:
            break
        handle(buf[:m.start()])
        buf = buf[m.end():]
handle(buf)
if shown:
    out.write('\r\x1b[K')
out.flush()
with open(tailpath, 'w', encoding='utf-8') as f:
    f.write('\n'.join(tail) + '\n' if tail else '')
PY
)

# Where a partition's partclone/dd stderr goes: the formatter, or straight
# through with WINIMAGE_RAW=1.
progress() {
    if [ "${WINIMAGE_RAW:-0}" = 1 ]; then
        cat >&2
    else
        python3 -c "$FORMATTER_PY" "$TAILF" "$@"
    fi
}

# Cleanup state for the EXIT trap.
STAGE='' PARTIAL='' INTERRUPT_NOTE=''
cleanup() {
    [ -n "$STAGE" ] && rm -rf "$STAGE"
    [ -n "$PARTIAL" ] && rm -f "$PARTIAL"
    rm -f "$TAILF"
    return 0
}
trap cleanup EXIT
on_interrupt() {
    clear_status
    echo >&2
    err "Interrupted." ${INTERRUPT_NOTE:+"$INTERRUPT_NOTE"}
    exit 130
}

show_problems() {
    [ "${#problems[@]}" -eq 0 ] && return 0
    echo >&2
    if [ "$DRY" = 1 ]; then
        err "The $MODE would stop here:" "${problems[@]}"
    else
        err "winimage can't $MODE until these are sorted:" "${problems[@]}"
    fi
    exit 1
}

dry_done() {
    echo
    printf '  %s'"$OK"' Dry run: nothing written.%s\n' "$GRN" "$RST"
    exit 0
}

backup() {
    local part n fs size tname method file t0 rcs free disk_bytes
    local -a parts=()

    heading "winimage $SEP backup"
    field Disk "$(disk_desc "$DISK")"
    field Archive "$(tildify "$ARCHIVE")"
    field Zstd "level $ZSTD_LEVEL"
    disk_bytes="$(lsblk -bdno SIZE "$DISK")"
    if [ -d "$(dirname "$ARCHIVE")" ]; then
        free="$(df -B1 --output=avail "$(dirname "$ARCHIVE")" | tail -1)"
        field Free "$(human "$free")  $DIM(on $(df --output=target "$(dirname "$ARCHIVE")" | tail -1))$RST"
    fi

    [ "$(lsblk -dno PTTYPE "$DISK")" = gpt ] || problems+=("$DISK doesn't have a GPT partition table.")
    [ -e "$ARCHIVE" ] && problems+=("$(tildify "$ARCHIVE") already exists.")
    [ -d "$(dirname "$ARCHIVE")" ] || problems+=("$(tildify "$(dirname "$ARCHIVE")") doesn't exist.")

    heading Partitions
    while IFS=$'\t' read -r part n fs size tname; do
        parts+=("$part"$'\t'"$n"$'\t'"$fs"$'\t'"$size")
        if [ "$fs" = BitLocker ]; then
            method=raw
            [ "$RAW_BITLOCKER" = 1 ] ||
                problems+=("p$n is BitLocker-encrypted: decrypt it in Windows (manage-bde -off C:), or set WINIMAGE_RAW_BITLOCKER=1.")
        elif [ "$fs" = - ]; then
            method=raw
        else
            method=partclone
            # Only filesystem-less partitions (MSR) may fall back to raw; a
            # raw copy of a real filesystem reads every sector, free space
            # included.
            command -v "partclone.$fs" > /dev/null ||
                problems+=("p$n is $fs, but partclone.$fs isn't installed  (package: partclone)")
        fi
        printf '  %-4s %-6s %10s  %-9s  %s%s%s\n' "p$n" "$fs" "$(human "$size")" "$method" "$DIM" "$tname" "$RST"
    done < <(partitions "$DISK")
    [ "${#parts[@]}" -gt 0 ] || problems+=("$DISK has no partitions.")
    if [ -n "${free:-}" ] && [ "$free" -lt "$disk_bytes" ]; then
        echo
        warn "Less free space than the disk's size ($(human "$disk_bytes"))." \
             "Usually fine: only used blocks are imaged, then compressed."
    fi

    show_problems
    [ "$DRY" = 1 ] && dry_done

    INTERRUPT_NOTE="Partial archive removed."
    trap on_interrupt INT TERM

    # Stage next to the archive so appends don't cross filesystems; each
    # partition image is appended and deleted, so peak overhead is one image.
    STAGE=$(mktemp -d "$(dirname "$ARCHIVE")/.winimage.XXXXXX")
    PARTIAL=$ARCHIVE

    heading Imaging
    sgdisk --backup="$STAGE/gpt.bin" "$DISK" > /dev/null
    sfdisk -d "$DISK" > "$STAGE/layout.txt"
    printf 'disk_bytes\t%s\nsector\t%s\n' \
        "$(blockdev --getsize64 "$DISK")" "$(blockdev --getss "$DISK")" > "$STAGE/disk.info"
    (cd "$STAGE" && sha256sum gpt.bin layout.txt disk.info > SHA256SUMS)
    tar -cf "$ARCHIVE" -C "$STAGE" gpt.bin layout.txt disk.info
    printf '  %s'"$OK"'%s Partition table\n' "$GRN" "$RST"

    : > "$STAGE/manifest"
    for p in "${parts[@]}"; do
        IFS=$'\t' read -r part n fs size <<< "$p"
        file=p$n.img.zst
        t0=$SECONDS
        set +e
        if [ "$fs" != - ] && [ "$fs" != BitLocker ]; then
            method=partclone
            "partclone.$fs" -c -s "$part" -o - 2> >(progress "p$n  $fs" "$size") |
                zstd -q --ultra -"$ZSTD_LEVEL" -T0 -o "$STAGE/$file"
        else
            method=raw
            dd if="$part" bs=4M status=progress 2> >(progress "p$n  $fs" "$size") |
                zstd -q --ultra -"$ZSTD_LEVEL" -T0 -o "$STAGE/$file"
        fi
        rcs=("${PIPESTATUS[@]}")
        wait $!
        set -e
        if [ "${rcs[0]}" -ne 0 ] || [ "${rcs[1]}" -ne 0 ]; then
            clear_status
            mapfile -t tool_tail < "$TAILF"
            if [ "$method" = partclone ] && [ "${rcs[0]}" -ne 0 ]; then
                err "partclone.$fs failed on p$n (exit ${rcs[0]})." \
                    "A dirty or hibernated NTFS volume means Fast Startup is on: turn it off and do a full shutdown." \
                    "" "Last lines from partclone:" "${tool_tail[@]}"
            else
                err "Imaging p$n failed ($method exit ${rcs[0]}, zstd exit ${rcs[1]})." \
                    "" "Last lines from $method:" "${tool_tail[@]}"
            fi
            echo >&2
            err "Partial archive removed."
            exit 1
        fi
        printf '%s\t%s\t%s\t%s\n' "$n" "$fs" "$method" "$file" >> "$STAGE/manifest"
        (cd "$STAGE" && sha256sum "$file" >> SHA256SUMS)
        printf '  %s'"$OK"'%s %-4s %-6s %10s  '"$ARR"'  %-9s %s%s%s\n' "$GRN" "$RST" "p$n" "$fs" \
            "$(human "$size")" "$(human "$(stat -c %s "$STAGE/$file")")" \
            "$DIM" "$(duration $((SECONDS - t0)))" "$RST"
        tar -rf "$ARCHIVE" -C "$STAGE" "$file"
        rm -f "$STAGE/$file"
    done

    (cd "$STAGE" && sha256sum manifest >> SHA256SUMS)
    tar -rf "$ARCHIVE" -C "$STAGE" manifest SHA256SUMS
    PARTIAL=''
    trap - INT TERM

    heading "Done in $(duration "$SECONDS")"
    printf '  %s'"$OK"' Archive written%s\n' "$GRN" "$RST"
    field Size "$(human "$(stat -c %s "$ARCHIVE")")  $DIM(from $(human "$disk_bytes") disk)$RST"
    field Path "$(tildify "$ARCHIVE")"
    field Restore "sudo winimage restore $(tildify "$ARCHIVE") <disk>"
}

restore() {
    local n fs method file part src_bytes src_ss tgt_bytes tgt_ss ans t0 rcs
    local -a members=()

    heading "winimage $SEP restore"
    field Archive "$(tildify "$ARCHIVE")"
    [ -f "$ARCHIVE" ] || { err "$(tildify "$ARCHIVE") is not a file."; exit 1; }
    [ -r "$ARCHIVE" ] || { err "Can't read $(tildify "$ARCHIVE")."; exit 1; }

    STAGE=$(mktemp -d)
    tar -xf "$ARCHIVE" -C "$STAGE" gpt.bin disk.info manifest SHA256SUMS 2> /dev/null ||
        { err "$(tildify "$ARCHIVE") is not a winimage archive." "It needs gpt.bin, disk.info, manifest and SHA256SUMS."; exit 1; }

    src_bytes=$(awk '$1 == "disk_bytes" { print $2 }' "$STAGE/disk.info")
    src_ss=$(awk '$1 == "sector" { print $2 }' "$STAGE/disk.info")
    tgt_bytes=$(lsblk -bdno SIZE "$DISK")
    tgt_ss=$(lsblk -dno LOG-SEC "$DISK" | tr -d ' ')
    field Size "$(human "$(stat -c %s "$ARCHIVE")")  $DIM(from a $(human "$src_bytes") disk, $src_ss-byte sectors)$RST"
    field Target "$(disk_desc "$DISK")"

    [ "$tgt_bytes" -ge "$src_bytes" ] ||
        problems+=("$DISK ($(human "$tgt_bytes")) is smaller than the source disk ($(human "$src_bytes")).")
    [ "$tgt_ss" = "$src_ss" ] ||
        problems+=("$DISK has $tgt_ss-byte sectors; the source had $src_ss.")

    heading Partitions
    while IFS=$'\t' read -r n fs method file; do
        members+=("$n"$'\t'"$fs"$'\t'"$method"$'\t'"$file")
        printf '  %-4s %-6s %-9s  %s%s%s\n' "p$n" "$fs" "$method" "$DIM" "$file" "$RST"
        case "$method" in
            partclone) command -v "partclone.$fs" > /dev/null ||
                problems+=("p$n needs partclone.$fs  (package: partclone)") ;;
            raw) ;;
            *) problems+=("Unknown method '$method' for p$n in the manifest.") ;;
        esac
    done < "$STAGE/manifest"
    if [ "$(lsblk -lnpo TYPE "$DISK" | grep -c part)" -gt 0 ]; then
        echo
        warn "$DISK has partitions now; the restore replaces them all:"
        while IFS=$'\t' read -r part n fs size _; do
            printf '    %-16s %10s  %s\n' "$part" "$(human "$size")" "$fs"
        done < <(partitions "$DISK") >&2
    fi

    show_problems
    if [ "$DRY" = 1 ]; then
        echo
        printf '  %sChecksums not verified in a dry run (that reads the whole archive).%s\n' "$DIM" "$RST"
        dry_done
    fi

    trap on_interrupt INT TERM

    # One pass over the archive: hash each member as tar extracts it to stdout.
    heading Verify
    status "  $BUSY Reading $(human "$(stat -c %s "$ARCHIVE")") to check checksums"
    tar -xf "$ARCHIVE" --to-command='printf "%s  %s\n" "$(sha256sum | cut -d" " -f1)" "$TAR_FILENAME"' \
        > "$STAGE/got"
    clear_status
    local bad
    bad=$(awk 'NR == FNR { got[$2] = $1; next } got[$2] != $1 { print $2 }' "$STAGE/got" "$STAGE/SHA256SUMS")
    if [ -n "$bad" ]; then
        err "Checksum mismatch; $DISK not touched:" $bad
        exit 1
    fi
    printf '  %s'"$OK"'%s Checksums match  %s(%s files)%s\n' "$GRN" "$RST" "$DIM" "$(wc -l < "$STAGE/SHA256SUMS")" "$RST"

    echo
    lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,LABEL "$DISK" | sed 's/^/  /'
    printf '\n  %sEverything on %s will be destroyed. Type its path to continue:%s ' "$YEL$B" "$DISK" "$RST"
    read -r ans
    [ "$ans" = "$DISK" ] || { err "Stopped; $DISK not touched."; exit 1; }

    INTERRUPT_NOTE="$DISK is only partly restored; run the restore again before using it."
    heading Restoring
    sgdisk --zap-all "$DISK" > /dev/null
    sgdisk --load-backup="$STAGE/gpt.bin" "$DISK" > /dev/null
    sgdisk -e "$DISK" > /dev/null   # move the backup GPT to the end if the disk is bigger
    partprobe "$DISK"
    udevadm settle
    printf '  %s'"$OK"'%s Partition table\n' "$GRN" "$RST"

    for m in "${members[@]}"; do
        IFS=$'\t' read -r n fs method file <<< "$m"
        part=$(partition_path "$DISK" "$n")
        [ -b "$part" ] || { err "Partition $n isn't on $DISK after restoring the table." "$INTERRUPT_NOTE"; exit 1; }
        t0=$SECONDS
        set +e
        case "$method" in
            partclone)
                tar -xOf "$ARCHIVE" "$file" | zstd -dc |
                    "partclone.$fs" -r -s - -o "$part" 2> >(progress "p$n  $fs" 0) ;;
            raw)
                tar -xOf "$ARCHIVE" "$file" | zstd -dc |
                    dd of="$part" bs=4M iflag=fullblock conv=fsync status=progress \
                       2> >(progress "p$n  $fs" "$(lsblk -bdno SIZE "$part")") ;;
        esac
        rcs=("${PIPESTATUS[@]}")
        wait $!
        set -e
        if [ "${rcs[*]}" != "0 0 0" ]; then
            clear_status
            mapfile -t tool_tail < "$TAILF"
            err "Restoring p$n failed (tar/zstd/$method exits: ${rcs[*]})." \
                "$INTERRUPT_NOTE" "" "Last lines from $method:" "${tool_tail[@]}"
            exit 1
        fi
        printf '  %s'"$OK"'%s %-4s %-6s '"$ARR"'  %-16s %s%s%s\n' "$GRN" "$RST" "p$n" "$fs" "$part" \
            "$DIM" "$(duration $((SECONDS - t0)))" "$RST"
    done

    sync
    trap - INT TERM
    heading "Done in $(duration "$SECONDS")"
    printf '  %s'"$OK"' %s restored%s\n' "$GRN" "$DISK" "$RST"
    if [ "$tgt_bytes" -gt "$src_bytes" ]; then
        field Next "$(human $((tgt_bytes - src_bytes))) unallocated: grow C: in Disk Management (or ntfsresize)."
    fi
}

"$MODE"
