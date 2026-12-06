# YouTube Playlist Sync

A macOS command-line tool that synchronises selected YouTube playlist videos into a local folder suitable for a Jellyfin library.

**Default destination:** `/Volumes/MEDIA/YouTube`

Designed for macOS Bash 3.2. No Docker or separate server is required.

## Features

- Multiple playlists configured in a plain-text file.
- Menu to synchronise all playlists or select an individual playlist by its YouTube title.
- Selection: `top`, `random`, `newest`, or `oldest`; limit: a number or `all`.
- `add` mode keeps existing files; `replace` stages a new folder before swapping it in.
- Each playlist can define a target resolution (default 480p): prefers the target, otherwise the closest available resolution above it; only if none exists does it fall back to the highest available resolution below it. No video conversion or re-encoding.
- Original frame rate is preserved, audio is copied without re-encoding, and JPG thumbnails are retained.
- Jellyfin `tvshow.nfo` for each playlist and an episode `.nfo` beside each newly downloaded video, built from YouTube metadata.
- Copies the first playlist thumbnail to `poster.jpg` when available.
- Safari cookies are used by default for videos requiring your signed-in browser session.
- Optional local installation of the official standalone yt-dlp macOS build.
- Logs beside the script; external MEDIA drive mount check before downloads.

## Requirements

- macOS and Bash.
- Python 3.
- `ffmpeg` (install with `brew install ffmpeg`).
- `yt-dlp`.

The script prefers `bin/yt-dlp`, then `~/.local/bin/yt-dlp`, then yt-dlp on PATH. Use **Update yt-dlp** in the menu to install the official standalone release locally.

## Setup

1. Download or clone this repository.
2. Copy `YouTube-Playlists.example.txt` to `YouTube-Playlists.txt`.
3. Add your playlist URLs and settings.
4. Run `chmod +x YouTube-Playlist-Sync.command` if needed.
5. Mount the external drive at `/Volumes/MEDIA`.
6. Double-click the command file or run it from Terminal.

## Configuration

Each non-comment line has five fields:

```text
URL | LIMIT | SELECTION | MODE | FOLDER | TARGET_RESOLUTION
```

| Field | Values | Meaning |
|---|---|---|
| URL | YouTube playlist URL | Playlist to synchronise |
| LIMIT | `all` or a number | Maximum number of selected videos |
| SELECTION | `top`, `random`, `newest`, `oldest` | Selection order |
| MODE | `add`, `replace` | Keep existing files or replace the folder |
| FOLDER | `auto` or a name | Playlist title or custom folder |
| TARGET_RESOLUTION | `480`, `720`, `1080`, etc. | Preferred video height in pixels; defaults to `480` when omitted |

Example:

```text
https://www.youtube.com/playlist?list=PLxxxxxxxx | 10 | top | add | auto | 480
```

## Safety and behaviour

- **Add** never intentionally deletes existing videos and uses yt-dlp's no-overwrite behaviour. It refreshes `tvshow.nfo`, creates episode NFO files for newly downloaded videos, and removes episode NFO files that no longer have a matching video.
- **Replace** downloads to a staging folder first. If yt-dlp fails or the staged video count is below the selected count, the old folder is kept. The folder swap uses a temporary backup and attempts restoration if installation fails. Because the replacement folder is built from scratch, NFO files for removed/replaced videos are not carried over; fresh NFO files are generated for the new downloads.
- The script stops if `/Volumes/MEDIA` is not mounted, avoiding accidental downloads to the internal disk.
- Safari cookies are read locally and are not stored in this repository. Set `YOUTUBE_COOKIES=none` to disable Safari cookie use.
- Video is downloaded directly from YouTube using the per-playlist target resolution (480p by default). It prefers the target, then the closest resolution above it, and only falls back to the highest available resolution below it when no format at or above the target exists. Existing five-field configuration lines remain valid and default to 480p. No video re-encoding or resizing is performed, so the source frame rate, picture and audio streams are retained. FFmpeg is still required to merge separate video/audio streams into MKV and to convert thumbnails.
- Keep your personal `YouTube-Playlists.txt`, cookies, and downloaded media out of Git.

## Logs

Logs are stored in `YouTube-Playlist-Sync-Logs/` beside the script.

## Limitations in this first version

- YouTube may change its player challenge or access requirements; update yt-dlp when downloads stop working.
- Newest/oldest selection uses dates returned by YouTube's flat playlist metadata. If no dates are supplied, the script stops rather than pretending the playlist is chronologically sorted. Some entries without dates are placed after dated entries.
- Replace mode checks yt-dlp's exit status and the staged video count. Per-video ID verification and a full metadata fallback for missing upload dates are planned for a hardening update.

## Licence

MIT. See [LICENSE](LICENSE).
