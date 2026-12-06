# YouTube Playlist Sync

A macOS command-line tool that synchronises selected YouTube playlist videos into a local folder suitable for a Jellyfin library.

**Default destination:** `/Volumes/MEDIA/YouTube`

Designed for macOS Bash 3.2. No Docker or separate server is required.

## Features

- Multiple playlists configured in a plain-text file.
- Menu to synchronise all playlists or select an individual playlist by its configured name.
- Playlist names can be supplied with a `# NAME:` comment in the configuration file.
- Selection: `top`, `random`, `newest`, or `oldest`; limit: a positive number or `all`.
- Selected videos are started individually in the chosen selection order, with up to two videos downloading simultaneously. Filenames contain the YouTube title and stable video ID, with no playlist-position prefix.
- Existing video IDs are indexed with one directory scan before downloading, rather than recursively rescanning the media folder for every selected video. Final verification checks all selected IDs in one scan.
- Up to two videos download simultaneously, with up to four concurrent fragments per video (`--concurrent-fragments 4`). This can improve overall throughput when bandwidth allows, but does not affect every YouTube format.
- NFO maintenance gathers video, metadata, and NFO files in one directory traversal.
- Playlist runs display a clear separator, and logs record timings for metadata retrieval, selection, downloads, verification, post-processing, and the full playlist.
- Python, yt-dlp, and ffmpeg are checked only when you choose **C) Check requirements** from the menu. Starting a playlist does not run a preliminary dependency check; if a required tool is missing or fails, the script reports the problem and suggests the manual check. The external MEDIA drive mount is still safety-checked before the script writes to the destination.
- Duplicate YouTube video IDs are removed before applying the selection limit.
- `add` mode keeps existing files; `replace` stages a new folder before swapping it in.
- Each playlist can define a target resolution (default 480p): prefers the target, otherwise the closest available resolution above it; only if none exists does it fall back to the highest available resolution below it. No video conversion or re-encoding.
- Original frame rate is preserved, audio is copied without re-encoding, and JPG thumbnails are retained.
- Jellyfin `tvshow.nfo` for each playlist and an episode `.nfo` beside each newly downloaded video, built from YouTube metadata.
- Copies the first available JPG video thumbnail to `poster.jpg` when available.
- Safari cookies are used by default for videos requiring your signed-in browser session.
- Optional local installation of the official standalone yt-dlp macOS build. The updater remains available even when yt-dlp is not installed.
- Logs beside the script; external MEDIA drive mount check before downloads.

## Requirements

- macOS and Bash.
- Python 3.
- `ffmpeg` (install with `brew install ffmpeg`).
- `yt-dlp` (can be installed from the menu).

The script prefers `bin/yt-dlp`, then `~/.local/bin/yt-dlp`, then yt-dlp on PATH. Use **Update yt-dlp** in the menu to install the official standalone release locally. The menu can be opened without yt-dlp so that the updater can be used to install it.

## Setup

1. Download or clone this repository.
2. Copy `YouTube-Playlists.example.txt` to `YouTube-Playlists.txt`.
3. Add your playlist URLs and settings.
4. Run `chmod +x YouTube-Playlist-Sync.command` if needed.
5. Mount the external drive at `/Volumes/MEDIA`.
6. Double-click the command file or run it from Terminal.

## Configuration

Each non-comment line has five required fields and one optional sixth field:

```text
URL | LIMIT | SELECTION | MODE | FOLDER | TARGET_RESOLUTION
```

| Field | Values | Meaning |
|---|---|---|
| URL | YouTube playlist URL | Playlist to synchronise |
| LIMIT | `all` or a positive number | Maximum number of unique videos to select |
| SELECTION | `top`, `random`, `newest`, `oldest` | Selection method and download order |
| MODE | `add`, `replace` | Keep existing files or replace the folder |
| FOLDER | `auto` or a name | YouTube playlist title or custom folder |
| TARGET_RESOLUTION | `480`, `720`, `1080`, etc. | Preferred video height in pixels; defaults to `480` when omitted |

Use a `# NAME:` comment immediately above a playlist URL to give it a predictable menu label. A plain comment immediately above a URL is also accepted as a fallback name. Instructional comments such as `# LIMIT:`, `# SELECTION:`, `# MODE:`, `# FOLDER:`, and `# TARGET_RESOLUTION:` are ignored as labels.

Example:

```text
# NAME: Super Mario Brothers Super Show
https://www.youtube.com/playlist?list=PLxxxxxxxx | 10 | random | replace | auto | 480

# NAME: Pingu
https://www.youtube.com/playlist?list=PLyyyyyyyy | 15 | newest | add | Pingu | 720
```

Older five-field configuration lines remain valid and default to 480p.

## Selection and download order

- `top` uses the order supplied by YouTube.
- `random` shuffles the unique entries before downloading.
- `newest` and `oldest` sort entries using upload or release dates returned by YouTube's flat playlist metadata. Entries without dates are placed after dated entries. If no entries have dates, the script stops rather than pretending it can sort chronologically.
- Each selected video is downloaded separately using its YouTube video ID. Download jobs start in the chosen selection order, with a maximum of two active at once; completion order may differ. This preserves deterministic selection and skip behaviour without relying on yt-dlp's playlist-item processing order.
- Downloaded filenames use `Title [videoID].mkv` with no playlist-position prefix. Playlist ordering affects download order only; it does not affect filenames.

## Safety and behaviour

- **Add** never intentionally deletes existing videos and uses yt-dlp's no-overwrite behaviour. It checks selected YouTube IDs against video filenames in the destination, rather than relying on the total number of files in the folder. It refreshes `tvshow.nfo`, creates episode NFO files for newly downloaded videos, and removes episode NFO files that no longer have a matching video.
- **Replace** downloads to a staging folder first. The old folder is retained unless every selected video ID is present in the staged folder. The folder swap uses a temporary backup and attempts restoration if installation fails. Interrupt handling removes the active staging folder and attempts to restore a backup if the target folder is missing; a backup is retained for manual recovery if a target already exists.
- Duplicate IDs in playlist metadata are removed before the selection limit is applied.
- The series title in `tvshow.nfo` is the actual YouTube playlist title, even when a custom folder name is used.
- The series poster is copied from the first available JPG video thumbnail.
- The script stops if `/Volumes/MEDIA` is not mounted, avoiding accidental downloads to the internal disk.
- Safari cookies are read locally and are not stored in this repository. Safari cookies are enabled when `YOUTUBE_COOKIES` is unset, empty, or set to `safari`. Any other value (for example, `YOUTUBE_COOKIES=none`) skips Safari cookie use.
- Video is downloaded directly from YouTube using the per-playlist target resolution (480p by default). It prefers the target, then the closest resolution above it, and only falls back to the highest available resolution below it when no format at or above the target exists. No video re-encoding or resizing is performed, so the source frame rate, picture and audio streams are retained. FFmpeg is still required to merge separate video/audio streams into MKV and to convert thumbnails.
- Keep your personal `YouTube-Playlists.txt`, cookies, and downloaded media out of Git.

## Logs

Logs are stored in `YouTube-Playlist-Sync-Logs/` beside the script.

## Limitations

- YouTube may change its player challenge or access requirements; update yt-dlp when downloads stop working.
- Newest/oldest selection depends on dates returned by YouTube's flat playlist metadata. Entries without dates are placed after dated entries, so their exact chronological position is unknown.
- In `add` mode, existing files keep their existing filenames. New downloads use unnumbered filenames, so playlist additions, removals, and reordering do not make filename prefixes stale. Existing files that were downloaded by an older version with numeric prefixes are not automatically renamed.
- ID verification depends on the YouTube ID being present in the downloaded video filename in square brackets.

## Licence

MIT. See [LICENSE](LICENSE).
