#!/usr/bin/env bash
# convert-folder — transcode every non-HEVC video under a folder to HEVC MKV
# with HandBrake (NVENC), using the same settings as micromediamanager.
#
# Usage: convert-folder.sh FOLDER [DEST] [QUALITY]   (zsh wrapper: cf / convert_folder)
#   FOLDER    searched recursively for videos
#   DEST      output root (default ~/data/tmp); files go to DEST/<folder name>/
#   QUALITY   HandBrake -q value (default 24; lower is better and bigger)
#
# Files whose .mkv already exists in the output folder are skipped, as are
# videos that are already HEVC. Output is flat: subfolders are not recreated.
#
# Env overrides:
#   CONVERT_RAW=1   show HandBrake's own output instead of the progress row
#
# HandBrake's output isn't kept; a failed file shows its last error line.
set -uo pipefail

# ── Output helpers (house style: ~/.claude/terminal-ui-style.md) ─────────────
if [ -t 1 ] && [ -t 2 ]; then TTY=1; else TTY=0; fi
if [ "$TTY" = 1 ] && [ -z "${NO_COLOR:-}" ]; then
    B=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' CYN=$'\e[36m' RST=$'\e[0m'
else
    B='' DIM='' RED='' GRN='' YEL='' CYN='' RST=''
fi
if [ "$(locale charmap 2>/dev/null)" = UTF-8 ] && [ "${TERM:-}" != linux ]; then
    OK='✓' BAD='✗' ARR='→' SEP='·' HR='─' FULL='█' EMPTY='░' ELL='…'
else
    OK='+' BAD='x' ARR='->' SEP='-' HR='-' FULL='#' EMPTY='.' ELL='~'
fi
COLS=$(tput cols 2>/dev/null || echo 80)
RULE=$(printf "%$(( COLS < 70 ? COLS : 70 ))s" '' | sed "s/ /$HR/g")
LIVE=0
clear_live() { if [ "$LIVE" = 1 ]; then printf '\r\e[K'; LIVE=0; fi; }
live() { [ "$TTY" = 1 ] || return 0; printf '\r\e[K%s%s%s' "${2:-}" "${1:0:$((COLS - 1))}" "${2:+$RST}"; LIVE=1; }
err()  { clear_live; printf '%s%s %s%s\n' "$RED" "$BAD" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
warn() { clear_live; printf '%s! %s%s\n' "$YEL" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
heading() { clear_live; local t="$HR$HR $1 "; printf '\n%s%s%s%s\n' "$B$CYN" "$t" "${RULE:${#t}}" "$RST"; }
tildify() { printf '%s' "${1/#"$HOME"/\~}"; }
dur() { local s=$1; if [ "$s" -ge 3600 ]; then printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60));
        elif [ "$s" -ge 60 ]; then printf '%dm %02ds' $((s / 60)) $((s % 60)); else printf '%ds' "$s"; fi; }
human() { awk -v b="$1" 'BEGIN { if (b >= 1e12) printf "%.1f TB", b/1e12; else if (b >= 1e9) printf "%.1f GB", b/1e9;
          else if (b >= 1e6) printf "%.0f MB", b/1e6; else if (b >= 1e3) printf "%.0f KB", b/1e3; else printf "%d B", b }'; }
clip() { local s=$1 n=$2; if [ "${#s}" -gt "$n" ]; then printf '%s%s' "${s:0:$((n - ${#ELL}))}" "$ELL"; else printf '%s' "$s"; fi; }
bar() { local n=$(( $1 / 5 )) s='' i; for ((i = 0; i < 20; i++)); do ((i < n)) && s+=$FULL || s+=$EMPTY; done; printf '%s' "$s"; }

# ── Arguments and checks ─────────────────────────────────────────────────────
if [ $# -lt 1 ] || [ "$1" = -h ] || [ "$1" = --help ]; then
    err "Usage: cf FOLDER [DEST] [QUALITY]" "DEST defaults to ~/data/tmp, QUALITY to 24."
    exit 2
fi
SRC=$(realpath -- "$1") || { err "Can't find $1."; exit 1; }
[ -d "$SRC" ] || { err "$(tildify "$SRC") isn't a folder."; exit 1; }
DEST_ROOT=${2:-$HOME/data/tmp}
QUALITY=${3:-24}
[[ $QUALITY =~ ^[0-9]+$ ]] || { err "Quality must be a number, not $QUALITY."; exit 2; }
OUT="$DEST_ROOT/$(basename "$SRC")"

missing=()
for dep in HandBrakeCLI:handbrake-cli ffprobe:ffmpeg awk:gawk; do
    command -v "${dep%%:*}" > /dev/null || missing+=("${dep%%:*}  (package: ${dep#*:})")
done
if [ "${#missing[@]}" -gt 0 ]; then
    err "convert-folder can't run until these are sorted:" "${missing[@]}"
    exit 1
fi

HB_ERR=$(mktemp)
trap 'rm -f "$HB_ERR"' EXIT

CURRENT_OUT=''
on_interrupt() {
    # Don't leave a half-written file: the next run would skip it as done.
    [ -n "$CURRENT_OUT" ] && rm -f "$CURRENT_OUT"
    err "Interrupted."
    exit 130
}
trap on_interrupt INT TERM

# ── Plan: probe everything first, so the counts and columns are real ─────────
heading "convert-folder"
mapfile -d '' FILES < <(find "$SRC" -type f ! -name '.*' \
    -regextype posix-extended -iregex '.*\.(mkv|mp4|m4v|avi|mov|ts|m2ts|wmv|webm|mpg|mpeg|flv)$' -print0 | sort -z)
videos="${#FILES[@]} videos"; [ "${#FILES[@]}" -eq 1 ] && videos="1 video"
printf '%s%s %s %s %s %s %s quality %s%s\n' "$DIM" "$(tildify "$SRC")" "$ARR" "$(tildify "$OUT")" \
    "$SEP" "$videos" "$SEP" "$QUALITY" "$RST"

JOBS=() done_count=0 hevc_count=0 novideo=()
for i in "${!FILES[@]}"; do
    f=${FILES[i]}
    base=${f##*/}
    live "  probing $((i + 1))/${#FILES[@]} $SEP $base" "$DIM"
    if [ -e "$OUT/${base%.*}.mkv" ]; then done_count=$((done_count + 1)); continue; fi
    codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$f" 2>/dev/null)
    case "$codec" in
        hevc) hevc_count=$((hevc_count + 1)) ;;
        '')   novideo+=("$base") ;;
        *)    JOBS+=("$f") ;;
    esac
done
clear_live

# Column widths: name sized to the longest, capped to fit the terminal.
size_w=6
for f in "${JOBS[@]}"; do s=$(human "$(stat -c %s "$f")"); [ ${#s} -gt "$size_w" ] && size_w=${#s}; done
SIZE_W=$(( size_w * 2 + 2 + ${#ARR} ))
NAME_W=20
for f in "${JOBS[@]}"; do b=${f##*/}; b=${b%.*}; [ ${#b} -gt "$NAME_W" ] && NAME_W=${#b}; done
room=$(( COLS - 1 - (2 + 2 + 9 + 2 + SIZE_W + 2 + 6) ))
[ "$NAME_W" -gt "$room" ] && NAME_W=$room
[ "$NAME_W" -lt 20 ] && NAME_W=20

row() { # row GLYPH COLOUR NAME SIZE DURATION   (or, for failures, NAME REASON)
    clear_live
    local name; name=$(clip "$3" "$NAME_W")
    if [ $# -eq 4 ]; then
        printf '%s%s%s %-*s  %stranscode%s  %s%s%s\n' "$2" "$1" "$RST" "$NAME_W" "$name" "$DIM" "$RST" "$RED" "$4" "$RST"
    else
        printf '%s%s%s %-*s  %stranscode  %-*s  %6s%s\n' "$2" "$1" "$RST" "$NAME_W" "$name" "$DIM" "$SIZE_W" "$4" "$5" "$RST"
    fi
}

# ── Work ─────────────────────────────────────────────────────────────────────
[ "${#JOBS[@]}" -gt 0 ] && mkdir -p "$OUT"
converted=0 failed=() src_total=0 dst_total=0
re='Encoding: task [0-9]+ of [0-9]+, ([0-9]+)\.[0-9]+ %( \(([0-9.]+) fps, avg [0-9.]+ fps, ETA ([0-9]+)h([0-9]+)m([0-9]+)s\))?'
for f in "${JOBS[@]}"; do
    base=${f##*/}
    name=${base%.*}
    CURRENT_OUT="$OUT/$name.mkv"
    src_size=$(stat -c %s "$f")
    start=$SECONDS
    live "  $(printf '%-*s' "$NAME_W" "$(clip "$name" "$NAME_W")")  $(bar 0)    0%  starting"

    # Same settings as micromediamanager. NVENC presets run fastest..slowest;
    # the old "veryslow" isn't one and HandBrake silently ran it as medium.
    # Audio is passed through: --all-audio alone re-encodes every track to
    # 128k stereo MP3.
    hb=(HandBrakeCLI --encoder nvenc_h265 --encoder-preset=medium --encoder-profile=main
        --all-audio --aencoder copy --audio-copy-mask aac,ac3,eac3,truehd,dts,dtshd,mp2,mp3,flac,opus
        --audio-fallback av_aac --all-subtitles -q "$QUALITY" -f av_mkv --input "$f" --output "$CURRENT_OUT")
    if [ "${CONVERT_RAW:-}" = 1 ]; then
        clear_live
        "${hb[@]}" < /dev/null 2>&1 | tee "$HB_ERR"
        rc=${PIPESTATUS[0]}
    else
        # HandBrake redraws its status with \r on stdout; its log goes to stderr.
        "${hb[@]}" < /dev/null 2>"$HB_ERR" | while IFS= read -r -d $'\r' chunk; do
            [[ $chunk =~ $re ]] || continue
            pct=${BASH_REMATCH[1]} extra='starting'
            [ -n "${BASH_REMATCH[3]}" ] && extra="${BASH_REMATCH[3]%.*} fps $SEP $(( 10#${BASH_REMATCH[4]} * 60 + 10#${BASH_REMATCH[5]} )):${BASH_REMATCH[6]}"
            live "  $(printf '%-*s' "$NAME_W" "$(clip "$name" "$NAME_W")")  $(bar "$pct")  $(printf '%3d%%' "$pct")  $extra"
        done
        rc=${PIPESTATUS[0]}
        LIVE=$TTY   # the progress row was drawn in a subshell
    fi

    if [ "$rc" -ne 0 ] || [ ! -s "$CURRENT_OUT" ]; then
        rm -f "$CURRENT_OUT"
        row "$BAD" "$RED" "$name" "HandBrake exited $rc"
        last=$(grep -v '^\s*$' "$HB_ERR" | tail -n 1 | tr -d '\r')
        failed+=("$name${last:+: $last}")
    else
        dst_size=$(stat -c %s "$CURRENT_OUT")
        row "$OK" "$GRN" "$name" "$(human "$src_size") $ARR $(human "$dst_size")" "$(dur $((SECONDS - start)))"
        converted=$((converted + 1))
        src_total=$((src_total + src_size)) dst_total=$((dst_total + dst_size))
    fi
    CURRENT_OUT=''
done

# ── Summary ──────────────────────────────────────────────────────────────────
heading "Done in $(dur "$SECONDS")"
parts=()
[ "$converted" -gt 0 ] && parts+=("$converted converted")
[ "$src_total" -gt "$dst_total" ] && parts+=("$(human $((src_total - dst_total))) saved")
[ "$done_count" -gt 0 ] && parts+=("$done_count already converted")
[ "$hevc_count" -gt 0 ] && parts+=("$hevc_count already HEVC")
[ "${#parts[@]}" -eq 0 ] && [ "${#failed[@]}" -eq 0 ] && parts=("nothing to convert")
if [ "${#parts[@]}" -gt 0 ]; then
    line=$(printf " $SEP %s" "${parts[@]}")
    printf '%s%s %s%s\n' "$GRN" "$OK" "${line:$(( ${#SEP} + 2 ))}" "$RST"
fi
[ "${#failed[@]}" -gt 0 ] && err "${#failed[@]} failed" "${failed[@]}"
[ "${#novideo[@]}" -gt 0 ] && warn "${#novideo[@]} with no video stream $SEP skipped" "${novideo[@]}"
[ "${#failed[@]}" -eq 0 ]
