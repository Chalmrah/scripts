#!/usr/bin/env python3
# ripbd — rip Blu-ray or DVD titles to MKV with makemkvcon, picked in a TUI or
# named on the command line.
#
#   Titles -> <Folder>/<Folder> - tNN.mkv     (Folder defaults to the disc name)
#
# With no -t or -l it opens the TUI. Sources are the optical drives (found
# through udev, so listing them never touches a busy drive), or only those
# named with -d, plus any ISO images or BDMV/VIDEO_TS folders given as PATH or
# added with `a`. Pick sources (those named with -d or PATH are scanned
# straight away), tick titles per source, and all sources rip at the same time.
# Titles within one source rip one after another, since a drive reads one thing
# at a time. With sources named, ripbd quits 5 s after every rip succeeds (a key
# keeps it open), so a caller such as ripdesk can eject the disc.
#
# With -t or -l it runs straight through on the command line instead, which
# also suits scripts and cron (no colour or progress line off a terminal).
#
# Usage: ripbd [-d DEVICE]... [-t TITLES | -l] [-n NAME] [-o DIR] [PATH...]
#   -d DEVICE  optical drive; a bare name like sr1 means /dev/sr1. Repeatable.
#              With no -d or PATH, -t and -l use the only drive there is.
#   -t TITLES  rip without the TUI: title numbers and ranges as -l shows them
#              (0,3-5), "main" for the main feature, or "all"
#   -l         list each source's titles and exit
#   -n NAME    folder name instead of the disc's own title (one source only)
#   -o DIR     where rips go (overrides RIPBD_ARCHIVE)
#   PATH       an .iso image, or a folder holding BDMV/ or VIDEO_TS/ (or that
#              folder itself)
#
# Examples:
#   ripbd                              TUI over every drive
#   ripbd -l                           what's on the disc in the only drive
#   ripbd -t main                      rip its main feature
#   ripbd -d sr1 -t 1,4-6 -n "Film (2024)"
#   ripbd -t main a.iso b.iso          main feature of two images at once
#
# Env overrides:
#   RIPBD_ARCHIVE     where rips go          (default <XDG videos dir>/Blu-ray,
#                                             usually ~/Videos/Blu-ray; DVDs too)
#   RIPBD_MINLENGTH   shortest title listed, in seconds (default 120). Title
#                     numbers depend on it, so -l and -t must see the same value.
#   RIPBD_MAKEMKVCON  makemkvcon binary      (default makemkvcon)
#
# Needs MakeMKV's makemkvcon (with a registration key or the current free beta
# key) and udevadm; both are checked before anything runs. makemkvcon's
# unformatted output for the last scan and rips of each source is kept in
# ${XDG_STATE_HOME:-~/.local/state}/ripbd/<source>-last.txt.
import fcntl
import glob
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field

try:
    import curses
except ImportError:          # reported by check_deps()
    curses = None

HOME = os.path.expanduser('~')
ARCHIVE = None               # set in main(): -o, RIPBD_ARCHIVE or the XDG default
MINLENGTH = int(os.environ.get('RIPBD_MINLENGTH', '120'))
MAKEMKVCON = os.environ.get('RIPBD_MAKEMKVCON', 'makemkvcon')
AUTOQUIT_S = 5                # with sources named, quit this long after every rip succeeds
STATE_DIR = os.path.join(os.environ.get('XDG_STATE_HOME') or os.path.join(HOME, '.local/state'), 'ripbd')

LOCK = threading.RLock()     # guards Source/Job fields shared with workers
STOP = threading.Event()     # set on quit: workers stop and clean up
SPIN = '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'


def tildify(p):
    return '~' + p[len(HOME):] if p == HOME or p.startswith(HOME + '/') else p


def human(n):
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1000 or unit == 'TB':
            return f'{n:.1f} {unit}' if unit in ('GB', 'TB') else f'{n:.0f} {unit}'
        n /= 1000


# ── makemkvcon robot output ──────────────────────────────────────────────────
# Each line is KEY:field,field,... with string fields in double quotes, e.g.
#   TINFO:0,9,0,"2:23:41"          title 0, attribute 9 (duration)
#   SINFO:0,1,6,0,"DTS-HD MA"      title 0, stream 1, attribute 6 (codec)
#   PRGV:12000,30000,65536         current, total, max
#   MSG:5036,0,1,"Copy complete. 1 titles saved.",...
# Attribute ids are makemkv's apdefs.h ap_iaXxx numbers.

def robot_fields(s):
    out, i, n = [], 0, len(s)
    while i <= n:
        if i < n and s[i] == '"':
            j, buf = i + 1, []
            while j < n and s[j] != '"':
                if s[j] == '\\' and j + 1 < n:
                    j += 1
                buf.append(s[j])
                j += 1
            out.append(''.join(buf))
            i = j + 2
        else:
            j = s.find(',', i)
            j = n if j < 0 else j
            out.append(s[i:j])
            i = j + 1
    return out


def parse_line(line):
    key, sep, rest = line.rstrip('\r\n').partition(':')
    return (key, robot_fields(rest)) if sep and key.isupper() else (None, [])


def seconds(hms):
    try:
        h, m, s = (int(x) for x in hms.split(':'))
        return h * 3600 + m * 60 + s
    except ValueError:
        return 0


@dataclass
class Title:
    idx: int
    attrs: dict = field(default_factory=dict)     # TINFO attribute -> value
    streams: list = field(default_factory=list)   # [{SINFO attribute -> value}]

    length = property(lambda self: seconds(self.attrs.get(9, '')))
    duration = property(lambda self: self.attrs.get(9, '?'))
    size = property(lambda self: int(self.attrs.get(11, 0) or 0))
    chapters = property(lambda self: self.attrs.get(8, ''))
    playlist = property(lambda self: self.attrs.get(16, ''))
    segments = property(lambda self: self.attrs.get(26, ''))


def stream_desc(s):
    kind = s.get(1, '')
    if kind == 'Video':
        parts = [s.get(7) or s.get(6), s.get(19), s.get(21) and s[21] + ' fps', s.get(20)]
    elif kind == 'Audio':
        parts = [s.get(4), s.get(7) or s.get(6), s.get(40) or (s.get(14) and s[14] + 'ch')]
    elif kind == 'Subtitles':
        parts = [s.get(4), s.get(6)]
    else:
        parts = [s.get(30)]
    return kind or '?', ' · '.join(p for p in parts if p)


# ── sources ──────────────────────────────────────────────────────────────────

@dataclass
class Job:
    title: Title
    state: str = 'queued'     # queued ripping done failed exists stopped
    pct: float = 0.0
    phase: str = ''
    msg: str = ''
    out: str = ''
    started: float = 0.0


@dataclass
class Source:
    kind: str                 # drive | iso | file
    path: str
    label: str
    detail: str
    media: str = ''           # drives: what udev says is in the tray
    picked: bool = False
    state: str = 'idle'       # idle scanning ready error ripping done
    msg: str = ''
    pct: float = None
    scanned_media: str = ''
    disc_name: str = ''
    titles: list = field(default_factory=list)
    selected: set = field(default_factory=set)
    folder: str = ''
    jobs: list = field(default_factory=list)
    lock_fd: int = None
    proc: subprocess.Popen = None
    cur: int = 0
    top: int = 0

    @property
    def spec(self):
        return {'drive': 'dev:', 'iso': 'iso:', 'file': 'file:'}[self.kind] + self.path

    @property
    def has_disc(self):
        return self.kind != 'drive' or not self.media.startswith('no disc')


def udev_props(dev):
    try:
        out = subprocess.run(['udevadm', 'info', '--query=property', dev],
                             capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    return dict(line.split('=', 1) for line in out.splitlines() if '=' in line)


def drive_media(dev):
    p = udev_props(dev)
    if p.get('ID_CDROM_MEDIA') != '1':
        return 'no disc'
    kind = ('Blu-ray' if 'ID_CDROM_MEDIA_BD' in p or any(k.startswith('ID_CDROM_MEDIA_BD_') for k in p)
            else 'DVD' if any(k.startswith('ID_CDROM_MEDIA_DVD') for k in p) else 'CD')
    label = re.sub(r'\\x([0-9a-fA-F]{2})', lambda m: chr(int(m[1], 16)),
                   p.get('ID_FS_LABEL_ENC', '')).strip()
    return f'{kind}  {label}' if label else kind


def find_drives():
    drives = []
    for blk in sorted(glob.glob('/sys/block/sr*')):
        name = os.path.basename(blk)
        model = []
        for f in ('vendor', 'model'):
            try:
                with open(os.path.join(blk, 'device', f)) as fh:
                    model.append(' '.join(fh.read().split()))
            except OSError:
                pass
        dev = '/dev/' + name
        drives.append(Source('drive', dev, name, ' '.join(model), media=drive_media(dev)))
    return drives


def path_source(p):
    p = os.path.realpath(os.path.expanduser(p))
    if os.path.isfile(p) and p.lower().endswith('.iso'):
        return Source('iso', p, os.path.basename(p), 'ISO image')
    if os.path.isdir(p):
        if os.path.basename(p) in ('BDMV', 'VIDEO_TS'):
            p = os.path.dirname(p)
        for sub in ('BDMV', 'VIDEO_TS'):
            if os.path.isdir(os.path.join(p, sub)):
                return Source('file', p, os.path.basename(p), f'{sub} folder')
    raise ValueError(f'{tildify(p)}: not an .iso image or a folder holding BDMV/ or VIDEO_TS/')


def main_title(titles):
    # Longest wins. Discs often list the feature twice, as its playlist and as
    # the bare .m2ts it plays; the playlist carries the chapters, so prefer it.
    return max(titles, key=lambda t: (t.length, t.size, t.playlist.endswith('.mpls')))


def safe_name(s):
    # Volume labels come through as SHOUTY_UNDERSCORES; the disc's own title
    # metadata (CINFO 2) is usually proper case already.
    if '_' in s and s == s.upper():
        s = s.replace('_', ' ').title()
    s = s.replace(':', ' -').replace('/', '-')     # colons upset SMB/Plex
    s = re.sub(r'[\x00-\x1f<>"\\|?*]', '', s)
    return re.sub(r'\s+', ' ', s).strip(' .') or 'disc'


# Same lock file as ripcd, so the two scripts never use one drive at once.
def lock_path(dev):
    return os.path.join(os.environ.get('TMPDIR', '/tmp'),
                        'ripcd.' + dev.replace('/', '_').replace(' ', '_') + '.lock')


def take_lock(src):
    if src.kind != 'drive' or src.lock_fd is not None:
        return True
    path = lock_path(src.path)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        try:
            pids = subprocess.run(['lsof', '-t', path], capture_output=True, text=True).stdout.split()
        except OSError:      # lsof is only for this message; not worth requiring
            pids = []
        src.state, src.msg = 'error', f'{src.path} is in use by another rip (PID {" ".join(pids) or "?"})'
        return False
    src.lock_fd = fd
    return True


def raw_log(src):
    return os.path.join(STATE_DIR, re.sub(r'[^\w.-]', '_', src.label) + '-last.txt')


def run_makemkv(src, args, on_line, fresh_log=False):
    """Run makemkvcon in robot mode, feeding each parsed line to on_line."""
    cmd = [MAKEMKVCON, '-r', '--noscan', '--progress=-same', f'--minlength={MINLENGTH}', *args]
    # Own session, so a Ctrl-C in the terminal doesn't kill it behind our back;
    # stopping goes through stop_all().
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL, text=True, errors='replace',
                            bufsize=1, start_new_session=True)
    with LOCK:
        src.proc = proc
    with open(raw_log(src), 'w' if fresh_log else 'a', encoding='utf-8') as raw:
        raw.write(f'$ {" ".join(cmd)}\n')
        for line in proc.stdout:
            raw.write(line)
            key, f = parse_line(line)
            with LOCK:
                if key == 'MSG' and len(f) > 3:
                    src.msg = f[3]
                elif key == 'PRGV' and len(f) > 2 and int(f[2] or 0):
                    src.pct = int(f[1]) / int(f[2])
                on_line(key, f)
    rc = proc.wait()
    with LOCK:
        src.proc = None
    return rc


def scan(src):
    with LOCK:
        src.state, src.msg, src.pct = 'scanning', 'Opening disc', None
        src.titles, src.selected, src.scanned_media = [], set(), src.media
        if not take_lock(src):
            return
    titles, cinfo = {}, {}

    def on(key, f):
        if key == 'CINFO' and len(f) > 2:
            cinfo[int(f[0])] = f[2]
        elif key == 'TINFO' and len(f) > 3:
            titles.setdefault(int(f[0]), Title(int(f[0]))).attrs[int(f[1])] = f[3]
        elif key == 'SINFO' and len(f) > 4:
            t = titles.setdefault(int(f[0]), Title(int(f[0])))
            while len(t.streams) <= int(f[1]):
                t.streams.append({})
            t.streams[int(f[1])][int(f[2])] = f[4]

    try:
        rc = run_makemkv(src, ['info', src.spec], on, fresh_log=True)
    except OSError as e:
        with LOCK:
            src.state, src.msg = 'error', f'{MAKEMKVCON}: {e.strerror}'
        return
    with LOCK:
        if STOP.is_set():
            src.state = 'idle'
        elif not titles:
            src.state = 'error'
            if re.search(r'too old|key has expired|registration key', src.msg):
                # An expired beta key gets deleted and then reported as the app
                # being out of date, which sends people looking for an update.
                src.msg = ('MakeMKV has no valid key (it says "version is too old"). The free '
                           'beta key is at https://forum.makemkv.com/forum/viewtopic.php?t=1053')
            else:
                src.msg = (src.msg or f'makemkvcon exited {rc}') + f'  (see {tildify(raw_log(src))})'
        else:
            src.titles = [titles[k] for k in sorted(titles)]
            src.disc_name = cinfo.get(2) or cinfo.get(32) or src.label
            src.folder = src.folder or safe_name(src.disc_name)
            main = main_title(src.titles)
            src.selected, src.cur, src.top = {main.idx}, src.titles.index(main), 0
            src.state, src.msg, src.pct = 'ready', '', None


def out_path(src, t):
    return os.path.join(ARCHIVE, src.folder, f'{src.folder} - t{t.idx:02d}.mkv')


def to_rip_size(src):
    # Titles already in the archive are skipped, so they need no space.
    return sum(t.size for t in src.titles
               if t.idx in src.selected and not os.path.exists(out_path(src, t)))


def rip(src):
    folder = os.path.join(ARCHIVE, src.folder)
    created = not os.path.isdir(folder)
    os.makedirs(folder, exist_ok=True)
    for job in src.jobs:
        t = job.title
        if STOP.is_set():
            job.state = 'stopped'
            continue
        job.out = out_path(src, t)
        if os.path.exists(job.out):
            job.state = 'exists'
            continue
        # makemkvcon picks its own file name, so each title goes to a scratch
        # dir first and is renamed out only once it's complete.
        tmp = os.path.join(folder, f'.ripbd-t{t.idx:02d}.partial')
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        job.state, job.started = 'ripping', time.time()
        saved = []

        def on(key, f):
            if key == 'PRGV' and len(f) > 2 and int(f[2] or 0):
                job.pct = int(f[1]) / int(f[2])
            elif key == 'PRGC' and len(f) > 2:
                job.phase = f[2]
            elif key == 'MSG' and len(f) > 3:
                job.msg = f[3]
                m = re.match(r'Copy complete\. (\d+) titles? saved', f[3])
                if m:
                    saved.append(int(m[1]))

        try:
            rc = run_makemkv(src, ['mkv', src.spec, str(t.idx), tmp], on)
        except OSError as e:
            rc, job.msg = -1, e.strerror
        mkvs = [os.path.join(tmp, f) for f in os.listdir(tmp) if f.endswith('.mkv')]
        ok = (rc == 0 and not STOP.is_set() and len(mkvs) == 1
              and os.path.getsize(mkvs[0]) > 0 and saved[-1:] != [0])
        if ok:
            os.rename(mkvs[0], job.out)
        shutil.rmtree(tmp, ignore_errors=True)
        with LOCK:
            if ok:
                job.state, job.pct, job.msg = 'done', 1.0, ''
            else:
                job.state = 'stopped' if STOP.is_set() else 'failed'
                if rc and not saved:
                    job.msg = f'{job.msg}  (makemkvcon exited {rc})'.strip()
    if created and not os.listdir(folder):
        os.rmdir(folder)
    with LOCK:
        src.state = 'done'


# ── TUI ──────────────────────────────────────────────────────────────────────

class App:
    def __init__(self, scr, sources):
        self.scr, self.sources = scr, sources
        self.screen, self.cur, self.tab, self.rip_top = 'sources', 0, 0, 0
        self.note, self.workers, self.last_poll = '', [], 0.0
        # Scan the picked sources as soon as they all have a disc, until a key
        # is pressed: set for sources named on the command line.
        self.autoscan = False
        # Quit AUTOQUIT_S after every rip ends done or skipped, unless a key is
        # pressed after that: set for sources named on the command line, so a
        # caller like ripdesk can eject. finished_at: when the rips ended.
        self.autoquit, self.finished_at = False, None
        curses.curs_set(0)
        curses.use_default_colors()
        for i, c in enumerate((curses.COLOR_CYAN, curses.COLOR_GREEN, curses.COLOR_YELLOW,
                               curses.COLOR_RED), 1):
            curses.init_pair(i, c, -1)
        self.CYN = curses.color_pair(1) | curses.A_BOLD
        self.GRN, self.YEL, self.RED = (curses.color_pair(i) for i in (2, 3, 4))
        self.DIM, self.B, self.REV = curses.A_DIM, curses.A_BOLD, curses.A_REVERSE
        scr.timeout(200)

    # drawing helpers
    def put(self, y, x, s, attr=0):
        h, w = self.scr.getmaxyx()
        if 0 <= y < h and x < w:
            try:
                self.scr.addstr(y, x, s[:max(0, w - x - (y == h - 1))], attr)
            except curses.error:
                pass

    def heading(self, y, text):
        w = self.scr.getmaxyx()[1]
        t = f'── {text} '
        self.put(y, 0, t + '─' * max(0, w - len(t)), self.CYN)

    def footer(self, keys):
        h = self.scr.getmaxyx()[0]
        if self.note:
            self.put(h - 2, 1, self.note, self.YEL)
        x = 1
        for k, what in keys:
            self.put(h - 1, x, k, self.B)
            self.put(h - 1, x + len(k) + 1, what, self.DIM)
            x += len(k) + len(what) + 4

    def picked(self):
        return [s for s in self.sources if s.picked]

    def busy(self):
        return any(s.state in ('scanning', 'ripping') for s in self.sources)

    def ripping(self):
        return any(s.state == 'ripping' for s in self.sources)

    def all_ripped(self):
        jobs = [j for s in self.sources for j in s.jobs]
        return bool(jobs) and not self.ripping() and all(j.state in ('done', 'exists') for j in jobs)

    def spawn(self, fn, src):
        t = threading.Thread(target=fn, args=(src,), daemon=True)
        t.start()
        self.workers.append(t)

    def status(self, src):
        if src.state == 'scanning':
            pct = f' {src.pct * 100:.0f}%' if src.pct is not None else ''
            return f'{SPIN[int(time.time() * 8) % len(SPIN)]} scanning{pct}  {src.msg}', self.DIM
        if src.state == 'error':
            return f'✗ {src.msg}', self.RED
        if src.state == 'ready':
            return f'✓ {len(src.titles)} titles · {len(src.selected)} picked', self.GRN
        return (src.media, 0) if src.kind == 'drive' else ('', 0)

    def ask(self, label, default=''):
        buf = list(default)
        curses.curs_set(1)
        try:
            while True:
                self.draw()
                h, w = self.scr.getmaxyx()
                self.scr.move(h - 1, 0)
                self.scr.clrtoeol()
                text = ''.join(buf)[-(w - len(label) - 3):]
                self.put(h - 1, 1, label, self.YEL | self.B)
                self.put(h - 1, len(label) + 2, text)
                self.scr.move(h - 1, min(w - 1, len(label) + 2 + len(text)))
                try:
                    ch = self.scr.get_wch()
                except curses.error:
                    continue
                if ch in ('\n', '\r', curses.KEY_ENTER):
                    return ''.join(buf)
                if ch == '\x1b':
                    return None
                if ch in (curses.KEY_BACKSPACE, '\x7f', '\b'):
                    buf[-1:] = []
                elif ch == '\x15':
                    buf.clear()
                elif isinstance(ch, str) and ch.isprintable():
                    buf.append(ch)
        finally:
            curses.curs_set(0)

    def confirm(self, lines, question):
        while True:
            self.draw()
            h, w = self.scr.getmaxyx()
            bw = min(w - 4, max(len(question), *(len(l) for l, _ in lines)) + 4)
            top = max(1, (h - len(lines) - 4) // 2)
            for i in range(len(lines) + 4):
                self.put(top + i, (w - bw) // 2, ' ' * bw, self.REV)
            for i, (l, a) in enumerate(lines):
                self.put(top + 1 + i, (w - bw) // 2 + 2, l, self.REV | a)
            self.put(top + len(lines) + 2, (w - bw) // 2 + 2, question, self.REV | self.B)
            try:
                ch = self.scr.get_wch()
            except curses.error:
                continue
            if ch in ('y', 'Y'):
                return True
            if ch in ('n', 'N', '\x1b', 'q'):
                return False

    # screens
    def draw(self):
        self.scr.erase()
        getattr(self, 'draw_' + self.screen)()
        self.scr.noutrefresh()
        curses.doupdate()
        PROGRESS.show(self.sources)

    def draw_sources(self):
        self.heading(0, 'ripbd · sources')
        self.put(1, 2, 'Archive', self.DIM)
        self.put(1, 12, tildify(ARCHIVE))
        for i, s in enumerate(self.sources):
            y = 3 + i
            mark = '[x]' if s.picked else '[ ]'
            line = f' {mark} {s.label[:24]:<24} {s.detail[:26]:<26} '
            self.put(y, 1, line, self.REV if i == self.cur else 0)
            text, attr = self.status(s)
            self.put(y, 1 + len(line) + 1, text, attr)
        self.footer([('space', 'pick'), ('a', 'add ISO/folder'), ('enter', 'scan picked'),
                     ('q', 'quit')])

    def draw_titles(self):
        h, w = self.scr.getmaxyx()
        picked = self.picked()
        self.tab = min(self.tab, len(picked) - 1)
        self.heading(0, 'ripbd · titles')
        x = 1
        for i, s in enumerate(picked):
            tab = f' {s.label} '
            self.put(1, x, tab, self.REV | self.B if i == self.tab else self.DIM)
            x += len(tab) + 1
        src = picked[self.tab]
        self.put(2, 2, src.detail, self.DIM)
        text, attr = self.status(src)
        self.put(2, 4 + len(src.detail), text, attr)
        keys = [('tab', 'next source'), ('r', 'rescan'), ('b', 'back'), ('q', 'quit')]
        if src.state != 'ready':
            self.footer(keys)
            return
        self.put(3, 2, 'Disc', self.DIM)
        self.put(3, 12, src.disc_name, self.B)
        self.put(4, 2, 'Folder', self.DIM)
        self.put(4, 12, tildify(os.path.join(ARCHIVE, src.folder)))
        self.put(6, 6, f'{"#":>3}  {"Length":>8}  {"Size":>9}  {"Ch":>3}  {"Playlist":<11} Segments',
                 self.DIM)
        t = src.titles[src.cur]
        detail_h = min(len(t.streams) + 1, max(3, (h - 10) // 3))
        list_h = max(1, h - 9 - detail_h)
        src.top = min(max(src.top, src.cur - list_h + 1), src.cur)
        longest = max(x.length for x in src.titles)
        for row, t2 in enumerate(src.titles[src.top:src.top + list_h]):
            i = src.top + row
            mark = '[x]' if t2.idx in src.selected else '[ ]'
            line = (f' {mark} {t2.idx:>3}  {t2.duration:>8}  {human(t2.size):>9}  '
                    f'{t2.chapters:>3}  {t2.playlist:<11} {t2.segments}')
            attr = self.REV if i == src.cur else (self.B if t2.length == longest else 0)
            self.put(7 + row, 1, line, attr)
        y = 8 + list_h
        self.put(y, 2, f'Title {t.idx} streams', self.DIM)
        for j, s in enumerate(t.streams[:detail_h - 1]):
            kind, desc = stream_desc(s)
            self.put(y + 1 + j, 4, f'{kind:<10}', self.DIM)
            self.put(y + 1 + j, 15, desc)
        self.footer([('space', 'pick'), ('a', 'all/none'), ('m', 'main only'), ('n', 'folder'),
                     ('enter', 'rip'), *keys])

    def draw_rip(self):
        h, w = self.scr.getmaxyx()
        self.heading(0, 'ripbd · ripping')
        lines = []
        for s in self.sources:
            if not s.jobs:
                continue
            lines.append((f'{s.label}  →  {tildify(os.path.join(ARCHIVE, s.folder))}', self.B))
            for j in s.jobs:
                t = j.title
                head = f'   t{t.idx:02d}  {t.duration:>8}  {human(t.size):>9}  '
                if j.state == 'ripping':
                    n = int(j.pct * 20)
                    lines.append((f'{head}{"█" * n}{"░" * (20 - n)} {j.pct * 100:3.0f}%  '
                                  f'{j.phase or j.msg}', 0))
                elif j.state == 'done':
                    lines.append((f'{head}✓ {os.path.basename(j.out)}', self.GRN))
                elif j.state == 'exists':
                    lines.append((f'{head}! already there, skipped', self.YEL))
                elif j.state in ('failed', 'stopped'):
                    lines.append((f'{head}✗ {j.state}  {j.msg}', self.RED))
                else:
                    lines.append((f'{head}· queued', self.DIM))
            lines.append(('', 0))
        avail = h - 4
        self.rip_top = max(0, min(self.rip_top, len(lines) - avail))
        for i, (l, a) in enumerate(lines[self.rip_top:self.rip_top + avail]):
            self.put(2 + i, 1, l, a)
        if self.ripping():
            self.footer([('↑↓', 'scroll'), ('q', 'stop and quit')])
        elif self.autoquit and self.finished_at is not None:
            left = max(0, AUTOQUIT_S - int(time.time() - self.finished_at))
            self.note = f'All rips finished. Closing in {left} s; any key keeps this open.'
            self.footer([('q', 'quit')])
        else:
            self.note = 'All rips finished.'
            self.footer([('q', 'quit')])

    # input
    def run(self):
        while True:
            if self.screen == 'sources' and time.time() - self.last_poll > 2:
                self.poll_media()
            if self.autoscan:
                self.scan_picked()
                self.autoscan = self.screen == 'sources'
            if self.autoquit and self.screen == 'rip' and self.all_ripped():
                self.finished_at = self.finished_at or time.time()
                if time.time() - self.finished_at >= AUTOQUIT_S:
                    return
            self.draw()
            try:
                ch = self.scr.get_wch()
            except curses.error:
                continue
            except KeyboardInterrupt:
                ch = 'q'
            if ch == curses.KEY_RESIZE:
                continue
            self.note, self.autoscan = '', False
            if self.finished_at is not None:
                self.autoquit = False
            if not getattr(self, 'key_' + self.screen)(ch):
                return

    def poll_media(self):
        # Discs get swapped while ripbd is open; a changed disc drops its scan.
        self.last_poll = time.time()
        for s in self.sources:
            if s.kind == 'drive' and s.state not in ('scanning', 'ripping'):
                s.media = drive_media(s.path)
                if s.state in ('ready', 'error') and s.media != s.scanned_media:
                    s.state, s.titles, s.selected, s.folder = 'idle', [], set(), ''

    def quit(self):
        if self.busy():
            what = 'Rips are' if self.ripping() else 'A scan is'
            if not self.confirm([(f'{what} still running.', 0),
                                 ('Partial files will be deleted.', self.DIM)], 'Stop and quit? y/n'):
                return True
            stop_all(self.sources, self.workers)
        return False

    def move(self, ch, cur, n):
        if ch in (curses.KEY_UP, 'k'):
            return max(0, cur - 1)
        if ch in (curses.KEY_DOWN, 'j'):
            return min(n - 1, cur + 1)
        if ch == curses.KEY_PPAGE:
            return max(0, cur - 10)
        if ch == curses.KEY_NPAGE:
            return min(n - 1, cur + 10)
        if ch == curses.KEY_HOME:
            return 0
        if ch == curses.KEY_END:
            return n - 1
        return cur

    def key_sources(self, ch):
        if ch == 'q':
            return self.quit()
        if self.sources:
            self.cur = self.move(ch, self.cur, len(self.sources))
        if ch == ' ' and self.sources:
            s = self.sources[self.cur]
            s.picked = not s.picked
        elif ch == 'a':
            p = self.ask('Path to .iso, BDMV or VIDEO_TS folder:')
            if p:
                try:
                    s = path_source(p)
                except ValueError as e:
                    self.note = str(e)
                else:
                    if any(x.path == s.path for x in self.sources):
                        self.note = f'{tildify(s.path)} is already listed'
                    else:
                        s.picked = True
                        self.sources.append(s)
                        self.cur = len(self.sources) - 1
        elif ch in ('\n', '\r', curses.KEY_ENTER):
            self.scan_picked()
        return True

    def scan_picked(self):
        """Scan the picked sources and go to the titles screen, or say why not."""
        picked = self.picked()
        if not picked:
            self.note = 'Pick at least one source with space.'
            return
        empty = [s.label for s in picked if not s.has_disc]
        if empty:
            self.note = f'No disc in {", ".join(empty)}.'
            return
        for s in picked:
            if s.state in ('idle', 'error'):
                self.spawn(scan, s)
        self.screen, self.tab = 'titles', 0

    def key_titles(self, ch):
        picked = self.picked()
        src = picked[self.tab]
        if ch == 'q':
            return self.quit()
        if ch in ('\t', curses.KEY_RIGHT, 'l'):
            self.tab = (self.tab + 1) % len(picked)
        elif ch in (curses.KEY_BTAB, curses.KEY_LEFT, 'h'):
            self.tab = (self.tab - 1) % len(picked)
        elif ch in ('b', '\x1b'):
            self.screen = 'sources'
        elif ch == 'r' and src.state != 'scanning':
            self.spawn(scan, src)
        elif src.state != 'ready':
            if ch in ('\n', '\r', curses.KEY_ENTER):
                self.start()
        elif ch == ' ':
            src.selected ^= {src.titles[src.cur].idx}
            src.cur = min(src.cur + 1, len(src.titles) - 1)
        elif ch == 'a':
            all_ = {t.idx for t in src.titles}
            src.selected = set() if src.selected == all_ else all_
        elif ch == 'm':
            src.selected = {main_title(src.titles).idx}
        elif ch == 'n':
            name = self.ask('Folder name:', src.folder)
            if name and safe_name(name):
                src.folder = safe_name(name)
        elif ch in ('\n', '\r', curses.KEY_ENTER):
            self.start()
        else:
            src.cur = self.move(ch, src.cur, len(src.titles))
        return True

    def start(self):
        picked = self.picked()
        scanning = [s.label for s in picked if s.state == 'scanning']
        if scanning:
            self.note = f'Still scanning {", ".join(scanning)}.'
            return
        todo = [s for s in picked if s.state == 'ready' and s.selected]
        if not todo:
            self.note = 'Nothing picked to rip.'
            return
        folders = [s.folder for s in todo]
        dupes = sorted({f for f in folders if folders.count(f) > 1})
        if dupes:
            self.note = f'Two sources share the folder "{dupes[0]}"; rename one with n.'
            return
        lines, total = [], 0
        for s in todo:
            size = to_rip_size(s)
            total += size
            lines.append((f'{s.label}: {len(s.selected)} title(s), {human(size)}  →  {s.folder}', 0))
        os.makedirs(ARCHIVE, exist_ok=True)
        free = shutil.disk_usage(ARCHIVE).free
        lines.append(('', 0))
        lines.append((f'Total {human(total)}, {human(free)} free on {tildify(ARCHIVE)}',
                      self.RED if total > free else self.DIM))
        skipped = [s.label for s in picked if s not in todo]
        if skipped:
            lines.append((f'Not ripping: {", ".join(skipped)}', self.DIM))
        if not self.confirm(lines, 'Start ripping? y/n'):
            return
        for s in todo:
            s.jobs = [Job(t) for t in s.titles if t.idx in s.selected]
            s.state = 'ripping'
            self.spawn(rip, s)
        self.screen = 'rip'

    def key_rip(self, ch):
        if ch == 'q':
            return self.quit()
        if ch in (curses.KEY_UP, 'k'):
            self.rip_top = max(0, self.rip_top - 1)
        elif ch in (curses.KEY_DOWN, 'j'):
            self.rip_top += 1
        return True


def stop_all(sources, workers):
    STOP.set()
    with LOCK:
        procs = [s.proc for s in sources if s.proc]
    for p in procs:
        try:
            os.killpg(p.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.time() + 10
    for p in procs:
        try:
            p.wait(timeout=max(0.1, deadline - time.time()))
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
    for t in workers:
        t.join(timeout=15)


# ── plain terminal output: the summary after the TUI, and the whole CLI ──────

def colours():
    on = sys.stdout.isatty() and not os.environ.get('NO_COLOR')
    c = (lambda code: lambda s: f'\x1b[{code}m{s}\x1b[0m') if on else (lambda code: lambda s: s)
    return c('1'), c('2'), c('31'), c('32'), c('33'), c('1;36')


B, DIM, RED, GRN, YEL, CYN = colours()
RULE = '─' * 60


def heading(text):
    t = f'── {text} '
    print(f'\n{CYN(t + RULE[len(t):])}')


def fieldline(k, v):
    print(f'  {DIM(f"{k:<9}")} {v}')


def err(msg, *more):
    sys.stdout.flush()           # keep order when stdout is a pipe or file
    print(RED(f'✗ {msg}'), file=sys.stderr)
    for m in more:
        print(f'  {m}', file=sys.stderr)


def job_line(j):
    head = f't{j.title.idx:02d}  {j.title.duration:>8}'
    if j.state == 'done':
        return f'  {GRN("✓")} {head}  {human(os.path.getsize(j.out)):>9}  {os.path.basename(j.out)}'
    if j.state == 'exists':
        return f'  {YEL("!")} {head}  already there: {os.path.basename(j.out)}'
    return f'  {RED("✗")} {head}  {j.state}  {j.msg}'


def summary(sources):
    worst = 0
    for s in sources:
        if not s.jobs:
            continue
        heading(f'{s.label} · {s.folder}')
        fieldline('Folder', tildify(os.path.join(ARCHIVE, s.folder)))
        for j in s.jobs:
            print(job_line(j))
            if j.state in ('failed', 'stopped'):
                worst = max(worst, 130 if j.state == 'stopped' else 1)
        if any(j.state not in ('done', 'exists') for j in s.jobs):
            fieldline('Raw log', tildify(raw_log(s)))
    return worst


class StatusLine:
    """One self-overwriting progress line on a terminal; nothing otherwise."""

    def __init__(self):
        self.tty, self.shown = sys.stdout.isatty(), False

    def show(self, text):
        if self.tty:
            width = shutil.get_terminal_size((80, 24)).columns - 1
            sys.stdout.write('\r\x1b[K' + DIM(text[:width]))
            sys.stdout.flush()
            self.shown = True

    def clear(self):
        if self.shown:
            sys.stdout.write('\r\x1b[K')
            sys.stdout.flush()
            self.shown = False


class TermProgress:
    """Overall progress as an OSC 9;4 report, which kitty, Ghostty, WezTerm and
    Windows Terminal show in the window or tab title. Only on those: other
    terminals (iTerm2, for one) take any OSC 9 as a desktop notification."""

    def __init__(self):
        env = os.environ
        self.on = sys.stdout.isatty() and bool(
            env.get('KITTY_WINDOW_ID') or env.get('WT_SESSION')
            or env.get('TERM_PROGRAM') in ('ghostty', 'WezTerm'))
        self.last, self.sent = None, 0.0

    def show(self, sources):
        state, pct = 0, 0
        jobs = [j for s in sources for j in s.jobs]
        if any(s.state == 'ripping' for s in sources) and jobs:
            weight = [j.title.size or 1 for j in jobs]
            got = sum(w * (j.pct if j.state == 'ripping' else j.state != 'queued')
                      for w, j in zip(weight, jobs))
            state, pct = 1, int(got * 100 / sum(weight))
        elif any(s.state == 'scanning' for s in sources):
            pcts = [s.pct for s in sources if s.state == 'scanning' and s.pct is not None]
            state, pct = (1, int(min(pcts) * 100)) if pcts else (3, 0)
        self.send(state, pct)

    def send(self, state, pct=0):
        # kitty drops a report it hasn't heard about for 60s, so repeat it.
        if not self.on or ((state, pct) == self.last and time.time() - self.sent < 30):
            return
        self.last, self.sent = (state, pct), time.time()
        sys.stdout.write(f'\x1b]9;4;{state};{pct}\x1b\\')
        sys.stdout.flush()


PROGRESS = TermProgress()


def pick_titles(spec, titles):
    have = {t.idx for t in titles}
    if spec.strip() == 'all':
        return have
    picked = set()
    for part in (p.strip() for p in spec.split(',')):
        m = re.fullmatch(r'(\d+)(?:-(\d+))?', part)
        if part == 'main':
            picked.add(main_title(titles).idx)
        elif m:
            picked.update(range(int(m[1]), int(m[2] or m[1]) + 1))
        else:
            raise ValueError(f'bad title "{part}": use numbers, ranges (3-5), main or all')
    missing = sorted(picked - have)
    if missing:
        raise ValueError(f'no title {", ".join(map(str, missing))} on this disc '
                         f'(it has {min(have)}–{max(have)})')
    return picked


def eta(job):
    if job.pct < 0.02 or not job.started:
        return ''
    left = (time.time() - job.started) * (1 - job.pct) / job.pct
    return f' · {int(left // 60)}m left' if left >= 60 else ' · <1m left'


def cli(sources, args):
    status, workers = StatusLine(), []

    def spawn(fn, src):
        t = threading.Thread(target=fn, args=(src,), daemon=True)
        t.start()
        workers.append(t)

    def wait(render):
        while any(t.is_alive() for t in workers):
            status.show(render())
            PROGRESS.show(sources)
            time.sleep(0.2)
        status.clear()
        workers.clear()

    heading('ripbd')
    fieldline('Archive', tildify(ARCHIVE))
    for s in sources:
        fieldline('Source', f'{s.label}  {DIM(s.detail)}  {s.media}'.rstrip())
    empty = [s.label for s in sources if not s.has_disc]
    if empty:
        err(f'No disc in {", ".join(empty)}.')
        return 1

    try:
        for s in sources:
            spawn(scan, s)
        wait(lambda: '  ⋯ scanning  ' + '  ·  '.join(
            f'{s.label} {s.pct * 100:.0f}%' if s.pct is not None else f'{s.label} {s.msg}'
            for s in sources if s.state == 'scanning'))
        failed = [s for s in sources if s.state != 'ready']
        for s in failed:
            err(f'{s.label}: {s.msg}')
        if failed:
            return 1

        if args.list:
            for s in sources:
                heading(f'{s.label} · {s.disc_name}')
                fieldline('Folder', tildify(os.path.join(ARCHIVE, s.folder)))
                print(DIM(f'     {"#":>3}  {"Length":>8}  {"Size":>9}  {"Ch":>3}  {"Playlist":<11} Segments'))
                main = main_title(s.titles)
                for t in s.titles:
                    line = (f'{t.idx:>3}  {t.duration:>8}  {human(t.size):>9}  {t.chapters:>3}  '
                            f'{t.playlist:<11} {t.segments}')
                    print(f'  {GRN("★")}  {B(line)}' if t is main else f'     {line}')
            print(DIM('\n  ★ main feature (what -t main picks)'))
            return 0

        for s in sources:
            try:
                s.selected = pick_titles(args.titles, s.titles)
            except ValueError as e:
                err(f'{s.label}: {e}')
                return 2
            if args.name:
                s.folder = safe_name(args.name)
        folders = [s.folder for s in sources]
        dupes = sorted({f for f in folders if folders.count(f) > 1})
        if dupes:
            err(f'More than one source would rip into "{dupes[0]}".',
                'Rip them separately, giving each its own -n.')
            return 2
        os.makedirs(ARCHIVE, exist_ok=True)
        total = sum(to_rip_size(s) for s in sources)
        free = shutil.disk_usage(ARCHIVE).free
        if total > free:
            err(f'Not enough space: these titles need {human(total)}, '
                f'{tildify(ARCHIVE)} has {human(free)} free.')
            return 1

        for s in sources:
            heading(f'{s.label} · {s.disc_name}')
            fieldline('Folder', tildify(os.path.join(ARCHIVE, s.folder)))
            for t in s.titles:
                if t.idx in s.selected:
                    fieldline('Title', f't{t.idx:02d}  {t.duration}  {human(t.size)}  '
                                       f'{DIM(f"{t.chapters or 0} ch · {t.playlist}")}')
            s.jobs = [Job(t) for t in s.titles if t.idx in s.selected]
            s.state = 'ripping'
        heading(f'Ripping {human(total)}')
        started = time.time()
        for s in sources:
            spawn(rip, s)

        # Print each title as it finishes; the status line shows the rest.
        reported = set()

        def render():
            for s in sources:
                for j in s.jobs:
                    if j.state not in ('queued', 'ripping') and id(j) not in reported:
                        reported.add(id(j))
                        status.clear()
                        print(f'{s.label + ":":<6}' + job_line(j) if len(sources) > 1 else job_line(j))
            return '  ⋯ ' + '  ·  '.join(
                f'{s.label} t{j.title.idx:02d} {j.pct * 100:.0f}%{eta(j)}  {j.phase}'
                for s in sources for j in s.jobs if j.state == 'ripping')

        wait(render)
        render()
    except KeyboardInterrupt:
        status.clear()
        print()
        err('Interrupted, stopping makemkvcon and removing partial files.')
        stop_all(sources, workers)
        for s in sources:
            for j in s.jobs:
                if j.state in ('queued', 'ripping'):
                    j.state = 'stopped'
        summary(sources)
        return 130

    mins, secs = divmod(int(time.time() - started), 60)
    heading(f'Done in {mins}m {secs}s')
    worst = 0
    for s in sources:
        for j in s.jobs:
            if j.state in ('failed', 'stopped'):
                worst = 1
        if any(j.state == 'failed' for j in s.jobs):
            fieldline('Raw log', tildify(raw_log(s)))
        fieldline('Folder', tildify(os.path.join(ARCHIVE, s.folder)))
    return worst


# ── startup ──────────────────────────────────────────────────────────────────

def check_deps():
    """Everything ripbd needs, checked before any drive is touched."""
    problems = []
    if curses is None:
        problems.append('Python curses module  (part of a normal python3 install; '
                        'some minimal builds leave it out)')
    for cmd, pkg in ((MAKEMKVCON, 'MakeMKV: makemkv.com, or the makemkv AUR package on Arch'),
                     ('udevadm', 'systemd / udev')):
        if not shutil.which(cmd):
            problems.append(f'{cmd}  ({pkg})')
    if shutil.which(MAKEMKVCON):
        # A makemkv built against an older ffmpeg dies in the loader after an
        # ffmpeg soname bump; catch that here rather than as a cryptic scan error.
        try:
            probe = subprocess.run([MAKEMKVCON], capture_output=True, text=True, timeout=30)
            out = probe.stdout + probe.stderr
        except (OSError, subprocess.TimeoutExpired) as e:
            out = str(e)
        if 'error while loading shared libraries' in out:
            lib = re.search(r'loading shared libraries: ([^:\s]+)', out)
            problems.append(f'{MAKEMKVCON} is installed but won\'t start '
                            f'({lib[1] if lib else "a library"} is missing). Rebuild or '
                            'reinstall MakeMKV against the current ffmpeg.')
    return problems


def default_archive():
    # A Blu-ray folder inside the desktop's Videos directory (XDG user dirs, so
    # it follows a localised or relocated Videos folder). xdg-user-dir prints
    # $HOME when VIDEOS isn't configured, so treat that as unset.
    try:
        videos = subprocess.run(['xdg-user-dir', 'VIDEOS'], capture_output=True,
                                text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        videos = ''
    if not videos or os.path.realpath(videos) == os.path.realpath(HOME):
        videos = os.path.join(HOME, 'Videos')
    return os.path.join(videos, 'Blu-ray')


def print_help():
    with open(__file__) as fh:
        for line in fh.readlines()[1:]:
            if not line.startswith('#'):
                break
            print(line[2:].rstrip())


def main(argv):
    global ARCHIVE
    import argparse

    class Parser(argparse.ArgumentParser):
        def error(self, message):
            err(message, 'See ripbd -h.')
            sys.exit(2)

    p = Parser(add_help=False)
    p.add_argument('-h', '--help', action='store_true')
    p.add_argument('-d', '--device', action='append', default=[])
    p.add_argument('-t', '--titles')
    p.add_argument('-l', '--list', action='store_true')
    p.add_argument('-n', '--name')
    p.add_argument('-o', '--output')
    p.add_argument('paths', nargs='*')
    args = p.parse_args(argv)
    if args.help:
        print_help()
        return 0
    if args.list and args.titles:
        err('-l and -t don\'t mix: list first, then rip.')
        return 2

    problems = check_deps()
    if problems:
        err('ripbd can\'t run until these are sorted:', *problems)
        return 1

    ARCHIVE = os.path.realpath(os.path.expanduser(
        args.output or os.environ.get('RIPBD_ARCHIVE') or default_archive()))
    try:
        paths = [path_source(x) for x in args.paths]
    except ValueError as e:
        err(str(e))
        return 2
    drives = find_drives()
    wanted = []
    for d in args.device:
        dev = d if d.startswith('/') else '/dev/' + d
        match = [s for s in drives if s.path == os.path.realpath(dev) or s.path == dev]
        if not match:
            err(f'{dev} is not an optical drive.',
                'Drives here: ' + (', '.join(s.path for s in drives) or 'none'))
            return 2
        wanted.append(match[0])
    os.makedirs(STATE_DIR, exist_ok=True)

    if args.titles or args.list:
        sources = wanted + paths
        if not sources:
            if len(drives) != 1:
                err('No source given.' if drives else 'No optical drive found.',
                    ('Several drives here; pick one with -d: ' + ', '.join(s.label for s in drives))
                    if drives else 'Give an .iso, BDMV or VIDEO_TS folder instead.')
                return 2
            sources = drives
        if args.name and len(sources) > 1:
            err('-n names one folder, so it needs exactly one source.')
            return 2
        return cli(sources, args)

    # -d limits the TUI to those drives, so a caller that owns one drive (a
    # ripdesk pane) never offers another.
    sources = (wanted or drives) + paths
    if not sources:
        err('No optical drives found and no ISO/BDMV/VIDEO_TS paths given.')
        return 1
    # Sources named on the command line are obviously wanted; so is a lone drive.
    for s in (wanted + paths) or (sources if len(sources) == 1 else []):
        s.picked = True
    if args.name:
        for s in wanted + paths:
            s.folder = safe_name(args.name)
    os.environ.setdefault('ESCDELAY', '25')
    app = None

    def tui(scr):
        nonlocal app
        app = App(scr, sources)
        # Sources named on the command line need no picking: scan them now.
        app.autoscan = app.autoquit = bool(wanted or paths)
        app.run()

    try:
        curses.wrapper(tui)
    except BaseException:
        stop_all(sources, app.workers if app else [])
        raise
    return summary(sources)


if __name__ == '__main__':
    try:
        rc = main(sys.argv[1:])
    finally:
        PROGRESS.send(0)
    sys.exit(rc)
