# Scripts

- **convert-folder.sh** transcodes every non-HEVC video under a folder to HEVC MKV with HandBrake NVENC, passing audio and subtitles through, with the same settings as micromediamanager.
  Output goes to `<dest>/<folder name>/` (default `~/data/tmp`); files already converted or already HEVC are skipped. Run `convert-folder.sh <folder> [dest] [quality]`.
- **ripcd.sh** backs up an audio CD you legally own to tagged FLAC with whipper, using MusicBrainz metadata and AccurateRip verification.
  Rips land in `~/Music/CDs/<Album Artist>/<Album>/` with a cue, log, m3u and cover art. Run `ripcd` with a disc in the drive.
- **ripbd.py** backs up a Blu-ray or DVD you legally own to MKV with MakeMKV, from the disc itself or from an ISO image, BDMV or VIDEO_TS folder made from it.
  Run it bare to pick sources and titles in a TUI, or use `ripbd -l` and `ripbd -t main` to list and rip from the command line. See `ripbd -h`.
- **winimage.sh** images a whole GPT disk, such as a Windows SSD, into one tar: partclone for each filesystem (used blocks only), raw for MSR, every member zstd-compressed and checksummed. `winimage restore` writes it back to a disk the same size or bigger.
  Run `sudo winimage backup <disk> <archive.tar>`, or add `-n` to check everything and see the plan without writing. See the header for env overrides.
