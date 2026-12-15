#!/usr/bin/env bash
# ripcd — rip an audio CD to FLAC with whipper into the local archive.
#
#   Tracks     ->  <AlbumArtist>/Album/D-NN - TrackArtist - Title.flac
#   Disc files ->  <AlbumArtist>/Album/<AlbumArtist> - Album.{cue,log,m3u} + cover.jpg
#
# One track template serves both albums and compilations, since whipper has no
# conditional templates. Compilations land under Various Artists/ automatically
# because MusicBrainz reports a true comp's ALBUM artist (%A) as "Various
# Artists"; the filename uses %a (per-TRACK artist) so each track keeps its
# real performer.
#
# Whipper variable quirk: %t = track number (zero-padded), %n = track TITLE,
# %A = album artist, %a = track artist, %d = album title, %N = disc number
# (not padded). %N only exists when MusicBrainz matched the disc: with -U and
# no metadata whipper raises KeyError on it, so -U rips drop the disc prefix.
#
# Usage: ripcd [-d DEVICE] [whipper rip args...]
#   -d DEVICE  optical device; a bare name like sr1 means /dev/sr1.
#              Overrides RIPCD_DEVICE. Each device has its own lock, so two
#              drives can rip at the same time.
#
# Env overrides:
#   RIPCD_DEVICE      optical device            (default /dev/sr0)
#   RIPCD_ARCHIVE     where rips go             (default <XDG music dir>/CDs,
#                                               usually ~/Music/CDs)
#
#   RIPCD_RAW=1       show whipper's own output instead of the formatted view
#
# Any other args are passed straight through to `whipper cd rip`
# (e.g. -U to rip an unknown disc, -o OFFSET to override the drive offset).
# whipper's unformatted output for the last rip on each drive is kept in
# ${XDG_STATE_HOME:-~/.local/state}/ripcd/<device>-last.txt.
set -euo pipefail

# Colour only on a terminal, and never when NO_COLOR is set (no-color.org).
if [ -t 1 ] && [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    B=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' CYN=$'\e[36m' RST=$'\e[0m'
else
    B='' DIM='' RED='' GRN='' YEL='' CYN='' RST=''
fi
# Glyphs: the ASCII set when the locale isn't UTF-8 or on the Linux console
# (the live-ripper ISO before a desktop starts). The formatter reads UI_ASCII.
if [ "$(locale charmap 2>/dev/null)" = UTF-8 ] && [ "${TERM:-}" != linux ]; then
    BAD='✗' HR='─' UI_ASCII=0
else
    BAD='x' HR='-' UI_ASCII=1
fi
export UI_ASCII
RULE=$(printf '%60s' '' | sed "s/ /$HR/g")
err()  { printf '%s'"$BAD"' %s%s\n' "$RED" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
warn() { printf '%s! %s%s\n' "$YEL" "$1" "$RST" >&2; shift; [ $# -eq 0 ] || printf '  %s\n' "$@" >&2; }
heading() { local t="$HR$HR $1 "; printf '\n%s%s%s%s\n' "$B$CYN" "$t" "${RULE:${#t}}" "$RST"; }
field() { printf '  %s%-9s%s %s\n' "$DIM" "$1" "$RST" "$2"; }
tildify() { printf '%s' "${1/#"$HOME"/\~}"; }

# Check every tool this needs before touching the drive, so a missing one fails
# here rather than halfway through a rip. Each entry is command:package.
missing=()
for dep in whipper:whipper python3:python3 flock:util-linux pgrep:procps \
           find:findutils realpath:coreutils mktemp:coreutils comm:coreutils \
           du:coreutils; do
    command -v "${dep%%:*}" > /dev/null || missing+=("${dep%%:*}  (package: ${dep#*:})")
done
# Installed isn't enough: a Python upgrade can leave whipper's modules behind.
if command -v whipper > /dev/null && ! whipper --version > /dev/null 2>&1; then
    missing+=("whipper is installed but won't start; try 'whipper --version' to see why")
fi
if [ "${#missing[@]}" -gt 0 ]; then
    err "ripcd can't run until these are sorted:" "${missing[@]}"
    exit 1
fi

DEVICE="${RIPCD_DEVICE:-/dev/sr0}"
if [ "${1:-}" = "-d" ]; then
    [ -n "${2:-}" ] || { err "-d needs a device (e.g. -d sr1)"; exit 2; }
    DEVICE="$2"
    shift 2
fi
case "$DEVICE" in /*) ;; *) DEVICE="/dev/$DEVICE" ;; esac
[ -b "$DEVICE" ] || { err "$DEVICE is not a block device"; exit 1; }
# Default to a CDs folder inside the desktop's Music directory (XDG user dirs,
# so it follows a localised or relocated Music folder). xdg-user-dir prints
# $HOME when MUSIC isn't configured, so treat that as unset. A subfolder rather
# than the Music root, because an interrupted rip deletes new album folders
# that have no .log, and that must never catch albums added by something else.
MUSIC_DIR="$(xdg-user-dir MUSIC 2>/dev/null || true)"
if [ -z "$MUSIC_DIR" ] || [ "$MUSIC_DIR" = "$HOME" ]; then
    MUSIC_DIR="$HOME/Music"
fi
# Canonical absolute path: the summary and cleanup match paths as strings, so
# a trailing slash or a relative path would otherwise break them.
ARCHIVE="$(realpath -m -- "${RIPCD_ARCHIVE:-$MUSIC_DIR/CDs}")"

TRACK_TEMPLATE='%A/%d/%N-%t - %a - %n'
for arg in "$@"; do
    case "$arg" in -U|--unknown) TRACK_TEMPLATE='%A/%d/%t - %a - %n' ;; esac
done
DISC_TEMPLATE='%A/%d/%A - %d'

# Refuse to start if another rip is already using this drive. Concurrent access
# to the optical device can wedge it hard (learned the hard way). The lock is an
# exclusive, non-blocking flock held for the life of this process via fd 9; it
# releases automatically on exit, so a crashed run never leaves a stale lock.
LOCKFILE="${TMPDIR:-/tmp}/ripcd.$(printf '%s' "$DEVICE" | tr '/ ' '__').lock"
exec 9>"$LOCKFILE"
if ! flock -n 9; then
    err "Another rip is already using $DEVICE." \
        "Lock: $LOCKFILE (held by PID(s): $(lsof -t "$LOCKFILE" 2>/dev/null | tr '\n' ' '))" \
        "Wait for it to finish, or check 'pgrep -af whipper'."
    exit 1
fi

mkdir -p "$ARCHIVE"

# Working out which album dirs belong to this run, given that another drive may
# be ripping into the same archive at the same time:
#   - START marks when the run began; whipper writes the .log only once a rip
#     completes, so a finished album is one with a .log newer than START...
#   - ...whose "Drive:" line names this drive (the log concatenates vendor and
#     model, so match on the model with whitespace squeezed).
#   - BEFORE lists the album dirs that already existed, so a run that dies only
#     ever cleans up dirs it created, never an album that was already archived.
START="$(mktemp "${TMPDIR:-/tmp}/ripcd.start.XXXXXX")"
BEFORE="$(mktemp "${TMPDIR:-/tmp}/ripcd.before.XXXXXX")"
trap 'rm -f "$START" "$BEFORE"' EXIT
find "$ARCHIVE" -mindepth 2 -maxdepth 2 -type d -printf '%P\n' | sort > "$BEFORE"
SYSDEV="/sys/block/$(basename "$(readlink -f "$DEVICE")")/device"
DRIVE_MODEL="$(tr -s ' ' < "$SYSDEV/model" | sed 's/^ //; s/ $//')"
DRIVE_VENDOR="$({ tr -s ' ' < "$SYSDEV/vendor" | sed 's/^ //; s/ $//'; } 2>/dev/null || true)"

heading ripcd
field Drive "$DEVICE  $DIM($DRIVE_VENDOR $DRIVE_MODEL)$RST"
field Archive "$(tildify "$ARCHIVE")"

# Album dirs (Artist/Album) this run finished.
finished_albums() {
    find "$ARCHIVE" -mindepth 3 -maxdepth 3 -name '*.log' -newer "$START" -print0 |
        while IFS= read -r -d '' log; do
            if grep -m1 '^  Drive:' "$log" | tr -s ' ' | grep -qF -- "$DRIVE_MODEL"; then
                dirname "${log#"$ARCHIVE"/}"
            fi
        done | sort -u
}

# Album dirs created since the run started that never got a .log.
# Dot-folders are skipped: whipper never makes one (its path filter turns a
# leading . into _), but ripbd keeps its in-progress titles in
# <Disc>/.ripbd-tNN.partial, and that must survive a failed CD rip into the
# same folder.
unfinished_new_albums() {
    find "$ARCHIVE" -mindepth 2 -maxdepth 2 -type d -not -name '.*' -printf '%P\n' | sort |
        comm -13 "$BEFORE" - |
        while IFS= read -r album; do
            compgen -G "$ARCHIVE/$album/*.log" > /dev/null || printf '%s\n' "$album"
        done
}

# A stopped or failed rip leaves a half-written album dir behind; whipper can't
# resume it, so it's deleted. With another rip still running into the same
# archive the new dirs can't be told apart (the other drive's in-progress album
# has no .log yet either), so they're listed for manual cleanup instead.
cleanup_partial() {
    mapfile -t partial < <(unfinished_new_albums)
    [ "${#partial[@]}" -gt 0 ] || return 0
    if pgrep -af 'whipper cd .*rip' | grep -qF -- " -W $ARCHIVE "; then
        warn "Another rip is running into this archive, so left these partial album(s) in place:" \
            "${partial[@]}"
    else
        for album in "${partial[@]}"; do
            rm -rf "${ARCHIVE:?}/$album"
            rmdir --ignore-fail-on-non-empty "$ARCHIVE/$(dirname "$album")"
            warn "Removed partial rip: $album"
        done
    fi
}

# whipper's console output is a mix of logging lines (INFO:whipper...), bare
# prints and \r progress updates. Pipe it through a formatter that keeps what
# matters and lays it out in sections; the unfiltered output is saved to
# RAWLOG, and RIPCD_RAW=1 bypasses the formatter entirely.
RAWLOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/ripcd"
mkdir -p "$RAWLOG_DIR"
RAWLOG="$RAWLOG_DIR/$(basename "$(readlink -f "$DEVICE")")-last.txt"

FORMATTER_PY=$(cat <<'PY'
import codecs, os, re, select, shutil, signal, sys, time

# Ctrl-C reaches the whole pipeline; keep going so whipper's last words get
# shown, and exit on EOF once whipper is gone.
signal.signal(signal.SIGINT, signal.SIG_IGN)

out = sys.stdout
ISTTY = out.isatty()
COLOUR = ISTTY and not os.environ.get('NO_COLOR')
raw = open(sys.argv[1], 'w', encoding='utf-8') if len(sys.argv) > 1 else None

def c(code):
    return (lambda s: f'\x1b[{code}m{s}\x1b[0m') if COLOUR else (lambda s: s)
B, DIM, RED, GRN, YEL, CYN = c('1'), c('2'), c('31'), c('32'), c('33'), c('1;36')
if os.environ.get('UI_ASCII') == '1':
    OK, BAD, SEP, HR, BUSY = '+', 'x', '-', '-', '..'
else:
    OK, BAD, SEP, HR, BUSY = '✓', '✗', '·', '─', '⋯'
RULE = HR * 60

status_shown = False
def clear_status():
    global status_shown
    if status_shown:
        out.write('\r\x1b[K')
        status_shown = False

def status(text):
    global status_shown
    if not ISTTY:
        return
    width = shutil.get_terminal_size((80, 24)).columns - 1
    out.write('\r\x1b[K' + DIM(text[:width]))
    out.flush()
    status_shown = True

# Overall progress as an OSC 9;4 report, which kitty, Ghostty, WezTerm and
# Windows Terminal show in the window or tab title. Only on those: other
# terminals (iTerm2, for one) take any OSC 9 as a desktop notification.
OSC_PROGRESS = ISTTY and bool(os.environ.get('KITTY_WINDOW_ID') or os.environ.get('WT_SESSION')
                              or os.environ.get('TERM_PROGRAM') in ('ghostty', 'WezTerm'))
osc = dict(last=None, sent=0.0, best=0)

def term_progress(state, pct=0):
    # kitty drops a report it hasn't heard about for 60s, so repeat it.
    now = time.monotonic()
    if not OSC_PROGRESS or ((state, pct) == osc['last'] and now - osc['sent'] < 30):
        return
    osc['last'], osc['sent'] = (state, pct), now
    out.write(f'\x1b]9;4;{state};{pct}\x1b\\')
    out.flush()

def track_progress(n, p=0):
    # whipper restarts its % for each pass over a track (read, verify,
    # encode, ...), so keep the bar from going backwards.
    if st['total']:
        osc['best'] = max(osc['best'], int((100 * (n - 1) + p) / st['total']))
        term_progress(1, osc['best'])

def say(s=''):
    clear_status()
    out.write(s + '\n')
    out.flush()

def heading(t):
    t = f'{HR}{HR} {t} '
    say()
    say(CYN(t + RULE[len(t):]))

def field(k, v):
    say(f'  {DIM(f"{k:<9}")} {v}')

LOG = re.compile(r'^(DEBUG|INFO|WARNING|ERROR|CRITICAL):[\w.]+:(.*)$')
KV = re.compile(r'^(Artist|Title|Duration|URL|Release|Type|Barcode|Country|Cat no)\s*:\s*(.*)$')

st = dict(phase=None, releases=[], picked={}, lookup=None, total=0, track=None,
          crc_ok=False, scanned=0, qerr=0, ripping=False, ar=[])

def trackname(fn):
    fn = re.sub(r'\.flac$', '', fn)
    return re.sub(r'^(\d+-)?\d+ - ', '', fn)

def tnum(n):
    w = len(str(st['total'] or n))
    return f'{n:0{w}d}/{st["total"] or "?"}'

def flush_releases():
    rels = st['releases']
    if st['phase'] != 'matches':
        return
    st['phase'] = None
    for r in rels:
        field('Release', B(f"{r.get('Artist', '?')} – {r.get('Title', '?')}"))
        extra = [r.get('Type'), r.get('Country'),
                 'cat ' + r['Cat no'] if r.get('Cat no') else None]
        if len(rels) > 1:
            extra = [f"id {r.get('Release', '?')}", r.get('Duration', '')] + extra
        if extra:
            field('', DIM(f' {SEP} '.join(x for x in extra if x)))
        if r.get('URL'):
            field('', DIM(r['URL']))

def start_ripping():
    if not st['ripping']:
        flush_releases()
        heading('Ripping')
        st['ripping'] = True

def end_scan():
    if st['scanned']:
        qerr = st['qerr']
        note = '  ' + DIM(f'({qerr} Q sub-channel CRC errors)') if qerr else ''
        say(f"  {GRN(OK)} Read table of contents{note}")
        st['scanned'] = 0

def log(level, msg):
    if level == 'DEBUG':
        return
    if level == 'INFO':
        m = re.match(r'ripping track (\d+) of (\d+)(?: \(try (\d+)\))?: (.*)$', msg)
        if m:
            start_ripping()
            end_scan()
            n, st['total'] = int(m[1]), int(m[2])
            st['track'], st['crc_ok'] = (n, trackname(m[4])), False
            if m[3]:
                say(f"  {YEL('!')} {tnum(n)}  {YEL('retry ' + m[3])}")
            status(f'  {BUSY} {tnum(n)}  {st["track"][1]}')
            track_progress(n)
        elif msg.startswith('CRCs match for track'):
            st['crc_ok'] = True
        return
    if 'eject -t' in msg:   # tray-close not supported by the drive; harmless
        return
    if level == 'WARNING':
        say(f"  {YEL('! ' + msg)}")
    else:
        say(f"  {RED(BAD + ' ' + msg)}")

def handle(line):
    s = line.rstrip()
    if not s.strip():
        return
    m = LOG.match(s)
    if m:
        return log(m[1], m[2])
    m = KV.match(s)
    if m and st['phase'] == 'matches':
        if m[1] == 'Artist':
            st['releases'].append({})
        if st['releases']:
            st['releases'][-1][m[1]] = m[2]
        return
    flush_releases()
    if m and m[1] in ('Artist', 'Title'):
        st['picked'][m[1]] = m[2]
        if m[1] == 'Title':
            field('Picked', B(f"{st['picked'].get('Artist', '?')} – {m[2]}"))
        return
    if re.match(r'(CDDB|MusicBrainz) disc id', s):
        return
    m = re.match(r'MusicBrainz lookup URL (\S+)', s)
    if m:
        st['lookup'] = m[1]
        return
    m = re.match(r'Disc duration: (\S+), (\d+) audio tracks', s)
    if m:
        st['total'] = int(m[2])
        dur = re.sub(r'^(00:)?0?', '', m[1].split('.')[0])
        heading('Disc')
        field('Tracks', f'{m[2]}  {DIM("(" + dur + ")")}')
        return
    if s == 'Matching releases:':
        st['phase'] = 'matches'
        return
    if s.startswith('Submit this disc to MusicBrainz'):
        say(f"  {YEL('! Not in MusicBrainz. Add it here, then rip again without -U:')}")
        say(f"    {st['lookup'] or '(see ' + (sys.argv[1] if len(sys.argv) > 1 else 'raw output') + ')'}")
        return
    m = re.match(r'Track (\d+) finished, found (\d+) Q sub-channels with CRC errors', s)
    if m:
        start_ripping()
        st['scanned'] = int(m[1])
        st['qerr'] += int(m[2])
        status(f"  {BUSY} Reading table of contents  {tnum(int(m[1]))}")
        term_progress(3)
        return
    if s.startswith('Peak level:'):
        return
    m = re.match(r'Rip quality: ([\d.]+)%', s)
    if m and st['track']:
        n, name = st['track']
        mark = GRN(OK) if st['crc_ok'] else YEL('?')
        q = f'{m[1]:>6}%'
        say(f"  {mark} {tnum(n)}  {DIM(q) if float(m[1]) >= 100 else YEL(q)}  {name}")
        st['track'] = None
        return
    m = re.match(r'Skipping CRC comparison for track (\d+)', s)
    if m:
        name = st['track'][1] if st['track'] else ''
        say(f"  {RED(BAD)} {tnum(int(m[1]))}  {RED('failed')}  {name}")
        st['track'] = None
        return
    m = re.match(r'track\s+(\d+): (.+?)\s+\((.*?)\)', s)
    if m:
        conf = re.search(r'(\d+)\s*$', m[3])
        st['ar'].append((int(m[1]), m[2], int(conf[1]) if conf else None))
        return
    say(s)

def progress(seg):
    s = seg.strip()
    if not s:
        return
    m = re.match(r'^(.*?)\s+(\d+) %$', s)
    if not m:
        return handle(seg)
    desc = re.sub(r'\s*\.\.\.$', '', m[1])
    if st['track']:
        desc = re.sub(r' track \d+ of \d+( \(try \d+\))?', '', desc)
    if st['track']:
        status(f"  {BUSY} {tnum(st['track'][0])}  {st['track'][1]}  {SEP} {desc} {m[2]}%")
        track_progress(st['track'][0], int(m[2]))
    else:
        status(f'  {BUSY} {desc} {m[2]}%')

def prompt(text):
    flush_releases()
    clear_status()
    out.write('\n  ' + YEL('? ') + B(text.strip()) + ' ')
    out.flush()

def finish():
    term_progress(0)
    flush_releases()
    end_scan()
    clear_status()
    if st['ar']:
        ok = [a for a in st['ar'] if a[1] == 'rip accurate']
        confs = [a[2] for a in ok if a[2] is not None]
        if len(ok) == len(st['ar']):
            rng = f'{min(confs)}–{max(confs)}' if confs and min(confs) != max(confs) else (str(confs[0]) if confs else '?')
            say(f"  {GRN(OK)} AccurateRip  {len(ok)}/{len(st['ar'])} accurate  {DIM('(confidence ' + rng + ')')}")
        else:
            say(f"  {YEL('!')} AccurateRip  {len(ok)}/{len(st['ar'])} accurate")
            for n, what, conf in st['ar']:
                if what != 'rip accurate':
                    say(f"      {YEL(tnum(n) + '  ' + what)}")
    out.flush()

dec = codecs.getincrementaldecoder('utf-8')('replace')
buf = ''
while True:
    ready, _, _ = select.select([0], [], [], 0.3)
    if ready:
        data = os.read(0, 65536)
        if not data:
            break
        text = dec.decode(data)
        if raw:
            raw.write(text)
            raw.flush()
        buf += text
        while True:
            m = re.search(r'[\r\n]', buf)
            if not m:
                break
            seg, term, buf = buf[:m.start()], buf[m.start()], buf[m.end():]
            (progress if term == '\r' else handle)(seg)
        if 'Please select a release' in buf:
            prompt(buf)
            buf = ''
    elif buf:
        # A partial line that has sat for a moment is a question waiting on
        # the user; show it as-is.
        prompt(buf)
        buf = ''
if buf:
    handle(buf)
finish()
PY
)

trap 'echo >&2; err "Interrupted." "Full whipper output: $(tildify "$RAWLOG")"; cleanup_partial; exit 130' INT TERM

WHIPPER=(whipper cd -d "$DEVICE" rip
    -W "$ARCHIVE"
    --track-template "$TRACK_TEMPLATE"
    --disc-template "$DISC_TEMPLATE"
    --cover-art complete
    --prompt
    --keep-going
    "$@")

set +e
if [ "${RIPCD_RAW:-0}" = "1" ]; then
    "${WHIPPER[@]}"
    rc=$?
else
    PYTHONUNBUFFERED=1 "${WHIPPER[@]}" 2>&1 | python3 -c "$FORMATTER_PY" "$RAWLOG"
    rc=${PIPESTATUS[0]}
fi
set -e

if [ "$rc" -ne 0 ]; then
    err "whipper failed (exit $rc)." "Full whipper output: $(tildify "$RAWLOG")"
    cleanup_partial
    exit 1
fi
trap - INT TERM

mapfile -t ALBUMS < <(finished_albums)

# Colour a log status line green when it's the all-clear wording, yellow if not.
status() {
    if [ "$2" = "$3" ]; then printf '%s%s%s' "$GRN" "$2" "$RST"; else printf '%s%s%s' "$YEL" "${2:-unknown}" "$RST"; fi
}

heading "Done in $((SECONDS / 60))m $((SECONDS % 60))s"
if [ "${#ALBUMS[@]}" -eq 0 ]; then
    warn "No finished album found for this drive in $(tildify "$ARCHIVE")."
fi
for album in "${ALBUMS[@]}"; do
    dir="$ARCHIVE/$album"
    log="$(compgen -G "$dir/*.log" | head -1)"
    ar="$(sed -n 's/^  AccurateRip summary: //p' "$log")"
    health="$(sed -n 's/^  Health status: //p' "$log")"
    tracks="$(find "$dir" -maxdepth 1 -name '*.flac' | wc -l)"
    size="$(du -sh -- "$dir" | cut -f1)"
    printf '  %s%s%s %s/%s %s%s%s\n' "$B" "${album%%/*}" "$RST" "$DIM" "$RST" "$B" "${album#*/}" "$RST"
    field Tracks "$tracks  $DIM($size)$RST"
    field Verify "$(status AR "$ar" 'All tracks accurately ripped')"
    field Health "$(status HS "$health" 'No errors occurred')"
    field Path "$(tildify "$dir")"
    echo
done
