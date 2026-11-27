# Scripts

- **ripcd.sh** backs up an audio CD you legally own to tagged FLAC with whipper, using MusicBrainz metadata and AccurateRip verification.
  Rips land in `~/Music/CDs/<Album Artist>/<Album>/` with a cue, log, m3u and cover art. Run `ripcd` with a disc in the drive.
- **ripbd.py** backs up a Blu-ray you legally own to MKV with MakeMKV, from the disc itself or from an ISO image or BDMV folder made from it.
  Run it bare to pick sources and titles in a TUI, or use `ripbd -l` and `ripbd -t main` to list and rip from the command line. See `ripbd -h`.
