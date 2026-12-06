#!/bin/bash
# YouTube-Playlist-Sync.command - macOS Bash 3.2 compatible
set -o pipefail
IFS=$'\n\t'
HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$HERE/YouTube-Playlists.txt"
LOGDIR="$HERE/YouTube-Playlist-Sync-Logs"
BINDIR="$HERE/bin"
MEDIA="/Volumes/MEDIA/YouTube"
PY="$(command -v python3 2>/dev/null)"
mkdir -p "$LOGDIR" "$BINDIR"
LOG="$LOGDIR/Sync-$(date '+%Y%m%d-%H%M%S').log"
touch "$LOG"
say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }
pause() { echo; read -r -p "Press Return to close..." _; }
safe_name() { printf '%s' "$1" | "$PY" -c 'import re,sys,unicodedata; s=unicodedata.normalize("NFKC",sys.stdin.read()); s="".join("-" if c in "/\\:*?\"<>|" or ord(c)<32 else c for c in s); s=re.sub(r"\s+"," ",s).strip(" .-"); print(s[:120] or "YouTube Playlist")'; }
find_ytdlp() { [ -x "$BINDIR/yt-dlp" ] && { echo "$BINDIR/yt-dlp"; return; }; [ -x "$HOME/.local/bin/yt-dlp" ] && { echo "$HOME/.local/bin/yt-dlp"; return; }; command -v yt-dlp 2>/dev/null; }
# Resolve yt-dlp silently at startup; dependency/version checks remain manual.
YTDLP="$(find_ytdlp)"
check_deps() {
  [ -n "$PY" ] || { echo "Python 3 is required."; return 1; }
  command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg is required (brew install ffmpeg)."; return 1; }
  YTDLP="$(find_ytdlp)"; [ -n "$YTDLP" ] || { echo "yt-dlp is missing. Choose U) Update yt-dlp from the menu."; return 1; }
  say "yt-dlp: $("$YTDLP" --version)"
  say "ffmpeg: $(ffmpeg -version 2>/dev/null | head -n 1)"
}
check_drive() {
  if [ ! -d /Volumes/MEDIA ] || ! /usr/sbin/diskutil info /Volumes/MEDIA >/dev/null 2>&1; then
    echo "MEDIA is not mounted at /Volumes/MEDIA. Stopping to protect the internal drive."; return 1
  fi
  mkdir -p "$MEDIA"
}
make_config() {
cat > "$CONFIG" <<'EOF'
# One playlist per entry. Optional name comment immediately above each URL:
# NAME: My Playlist
# URL | LIMIT | SELECTION | MODE | FOLDER | TARGET_RESOLUTION
# LIMIT: all or a positive number. SELECTION: top, random, newest, oldest.
# MODE: add or replace. FOLDER: auto or a folder name.
# TARGET_RESOLUTION: target video height in pixels (e.g. 480, 720, 1080); defaults to 480.
#
# Example:
# NAME: Example Playlist
# https://www.youtube.com/playlist?list=PLxxxxxxxx | 10 | top | add | auto | 480
EOF
}
load_config() {
  [ -f "$CONFIG" ] || make_config
  URLS=(); LIMITS=(); SELECTS=(); MODES=(); FOLDERS=(); TARGETS=(); NAMES=()
  pending_name=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '') continue;;
      '#'*)
        comment="$(printf '%s' "${line#\#}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        case "$comment" in
          NAME:*)
            pending_name="$(printf '%s' "${comment#NAME:}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            ;;
          ""|"Copy this file"*|"One playlist per line:"*|"URL |"*|"LIMIT:"*|"SELECTION:"*|"MODE:"*|"FOLDER:"*|"TARGET_RESOLUTION:"*|"Examples:"*|"Example:"*) ;;
          *)
            pending_name="$comment"
            ;;
        esac
        continue;;
    esac
    IFS='|' read -r u l s m f r <<EOF
$line
EOF
    u="$(printf '%s' "${u:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    l="$(printf '%s' "${l:-all}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    s="$(printf '%s' "${s:-top}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    m="$(printf '%s' "${m:-add}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    f="$(printf '%s' "${f:-auto}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    r="$(printf '%s' "${r:-480}" | tr -d '[:space:]')"
    [ -n "$r" ] || r=480
    [ -n "$u" ] || continue
    case "$l" in all) ;; *[!0-9]*|'') echo "Skipping invalid limit: $u"; continue;; esac
    if [ "$l" != all ] && [ "$l" -lt 1 ] 2>/dev/null; then echo "Skipping invalid limit (use all or a positive number): $u"; continue; fi
    case "$s" in top|random|newest|oldest) ;; *) echo "Skipping invalid selection: $u"; continue;; esac
    case "$m" in add|replace) ;; *) echo "Skipping invalid mode: $u"; continue;; esac
    case "$r" in *[!0-9]*) echo "Skipping invalid target resolution: $u"; continue;; esac
    if [ "$r" -lt 1 ] 2>/dev/null || [ "$r" -gt 4320 ] 2>/dev/null; then
      echo "Skipping invalid target resolution (use 1-4320): $u"; continue
    fi
    [ -n "$f" ] || f=auto
    URLS[${#URLS[@]}]="$u"; LIMITS[${#LIMITS[@]}]="$l"; SELECTS[${#SELECTS[@]}]="$s"; MODES[${#MODES[@]}]="$m"; FOLDERS[${#FOLDERS[@]}]="$f"; TARGETS[${#TARGETS[@]}]="$r"
    NAMES[${#NAMES[@]}]="${pending_name:-Playlist ${#URLS[@]}}"
    pending_name=""
  done < "$CONFIG"
}
playlist_json() {
  if [ -z "$YTDLP" ] || [ ! -x "$YTDLP" ]; then
    say "ERROR: yt-dlp is unavailable. Choose C) Check requirements for details, or U) Update yt-dlp."
    return 1
  fi
  "$YTDLP" --flat-playlist --dump-single-json --skip-download "$1" > "$2" 2>>"$LOG"
}
title_from_json() {
  "$PY" - "$1" <<'PY'
import json,sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
    print(data.get("title") or "YouTube Playlist")
except Exception:
    print("YouTube Playlist")
PY
}
select_items() {
  "$PY" - "$1" "$2" "$3" <<'PY'
import json, sys, random
with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
entries = []
seen = set()
for index, entry in enumerate(data.get("entries") or [], 1):
    if not entry or not entry.get("id") or entry["id"] in seen:
        continue
    seen.add(entry["id"])
    entries.append((index, entry))
method, limit = sys.argv[3], sys.argv[2]
if method in ("newest", "oldest"):
    def date(item):
        return item[1].get("upload_date") or item[1].get("release_date") or ""
    known = [item for item in entries if date(item)]
    unknown = [item for item in entries if not date(item)]
    if not known:
        print("ERROR: YouTube did not provide upload dates; cannot safely sort newest/oldest.", file=sys.stderr)
        sys.exit(3)
    known.sort(key=date, reverse=(method == "newest"))
    entries = known + unknown
elif method == "random":
    random.SystemRandom().shuffle(entries)
if limit != "all":
    entries = entries[:int(limit)]
for _, entry in entries:
    print(entry["id"])
PY
}
download_series_poster() {
  "$PY" - "$3" <<'PY'
import glob, os, shutil, sys
root = sys.argv[1]
candidates = sorted(
    p for p in glob.glob(os.path.join(root, "*.jpg"))
    if os.path.isfile(p) and os.path.basename(p).lower() != "poster.jpg"
)
if not candidates:
    print("WARNING: no downloaded numbered JPG thumbnail was found.")
    sys.exit(1)
source = candidates[0]
destination = os.path.join(root, "poster.jpg")
try:
    shutil.copy2(source, destination)
except Exception as exc:
    print("WARNING: could not create poster.jpg: %s" % exc)
    sys.exit(1)
print("Series poster copied from %s to poster.jpg" % os.path.basename(source))
PY
}

write_nfo_files() {
  "$PY" - "$1" "$2" "$3" <<'PY'
import json, os, re, sys, xml.etree.ElementTree as ET
root, playlist_json, series = sys.argv[1:4]
def add(parent, tag, value):
    if value is None or value == "":
        return
    node = ET.SubElement(parent, tag)
    node.text = str(value)
def write_xml(node, path):
    tree = ET.ElementTree(node)
    try:
        ET.indent(tree, space="  ")
    except AttributeError:
        pass
    tree.write(path, encoding="UTF-8", xml_declaration=True)
try:
    with open(playlist_json, encoding="utf-8") as handle:
        playlist = json.load(handle)
except Exception as exc:
    print("WARNING: could not read playlist metadata for tvshow.nfo: %s" % exc)
    playlist = {}
show = ET.Element("tvshow")
add(show, "title", series)
add(show, "sorttitle", series)
add(show, "plot", playlist.get("description") or playlist.get("title") or series)
add(show, "studio", playlist.get("uploader") or playlist.get("channel"))
add(show, "genre", "YouTube")
add(show, "premiered", playlist.get("release_date") or playlist.get("upload_date"))
if playlist.get("id"):
    uid = ET.SubElement(show, "uniqueid", {"type": "youtube", "default": "true"})
    uid.text = str(playlist["id"])
write_xml(show, os.path.join(root, "tvshow.nfo"))
video_exts = {".mkv", ".mp4", ".webm", ".m4v"}
videos = {}
info_files = []
nfo_files = []
# One directory traversal collects all files needed for NFO maintenance.
for base, _, files in os.walk(root):
    for name in files:
        if name.startswith("._"):
            continue
        path = os.path.join(base, name)
        lower = name.lower()
        if os.path.splitext(name)[1].lower() in video_exts:
            videos[os.path.splitext(path)[0]] = path
        elif lower.endswith(".info.json"):
            info_files.append(path)
        elif lower.endswith(".nfo") and lower != "tvshow.nfo":
            nfo_files.append(path)
# Remove stale episode NFO files whose corresponding video no longer exists.
for path in nfo_files:
    if os.path.splitext(path)[0] not in videos:
        try:
            os.remove(path)
            print("Removed orphan NFO: " + os.path.relpath(path, root))
        except OSError as exc:
            print("WARNING: could not remove orphan NFO %s: %s" % (path, exc))
# Convert yt-dlp's temporary per-video metadata into Jellyfin episode NFO files.
for info_path in info_files:
        name = os.path.basename(info_path)
        stem = info_path[:-10]
        video_path = next((stem + ext for ext in video_exts if os.path.isfile(stem + ext)), None)
        if not video_path:
            continue
        try:
            with open(info_path, encoding="utf-8") as handle:
                info = json.load(handle)
            nfo = ET.Element("episodedetails")
            title = info.get("title") or os.path.basename(stem)
            add(nfo, "title", title)
            add(nfo, "originaltitle", title)
            add(nfo, "showtitle", series)
            add(nfo, "plot", info.get("description") or info.get("alt_title") or title)
            date = info.get("upload_date") or info.get("release_date")
            if date and re.match(r"^\d{8}$", str(date)):
                date = "%s-%s-%s" % (date[:4], date[4:6], date[6:8])
            add(nfo, "aired", date)
            add(nfo, "year", str(date)[:4] if date else None)
            duration = info.get("duration")
            if duration is not None:
                add(nfo, "runtime", max(1, int(round(float(duration) / 60.0))))
            if info.get("id"):
                uid = ET.SubElement(nfo, "uniqueid", {"type": "youtube", "default": "true"})
                uid.text = str(info["id"])
            write_xml(nfo, stem + ".nfo")
            os.remove(info_path)
            print("Created episode NFO: " + os.path.relpath(stem + ".nfo", root))
        except Exception as exc:
            print("WARNING: could not create NFO for %s: %s" % (video_path, exc))
PY
}

build_video_id_index() {
  "$PY" - "$1" "$2" <<'PY'
import os, re, sys
root, output = sys.argv[1:3]
extensions = {".mkv", ".mp4", ".webm", ".m4v"}
ids = set()
for base, _, files in os.walk(root):
    for name in files:
        if os.path.splitext(name)[1].lower() not in extensions:
            continue
        match = re.search(r"\[([A-Za-z0-9_-]{6,})\](?=\.[^.]+$)", name)
        if match:
            ids.add(match.group(1))
with open(output, "w", encoding="utf-8") as handle:
    for video_id in sorted(ids):
        handle.write(video_id + "\n")
PY
}
video_exists_by_id() {
  grep -F -x -q -e "$2" "$1"
}
verify_selected_ids() {
  "$PY" - "$1" "$2" <<'PY'
import os, re, sys
selected, root = sys.argv[1:3]
extensions = {".mkv", ".mp4", ".webm", ".m4v"}
with open(selected, encoding="utf-8") as handle:
    required = {line.strip() for line in handle if line.strip()}
found = set()
for base, _, files in os.walk(root):
    for name in files:
        if os.path.splitext(name)[1].lower() not in extensions:
            continue
        match = re.search(r"\[([A-Za-z0-9_-]{6,})\](?=\.[^.]+$)", name)
        if match and match.group(1) in required:
            found.add(match.group(1))
missing = sorted(required - found)
for video_id in missing:
    print(video_id)
sys.exit(1 if missing else 0)
PY
}
ACTIVE_STAGE=""
ACTIVE_BACKUP=""
ACTIVE_TARGET=""
cleanup_on_signal() {
  signal="$1"
  for worker_pid in $(jobs -pr); do kill "$worker_pid" 2>/dev/null; done
  wait 2>/dev/null
  if [ -n "$ACTIVE_STAGE" ] && [ -d "$ACTIVE_STAGE" ]; then rm -rf "$ACTIVE_STAGE"; fi
  if [ -n "$ACTIVE_BACKUP" ] && [ -d "$ACTIVE_BACKUP" ]; then
    if [ -n "$ACTIVE_TARGET" ] && [ ! -e "$ACTIVE_TARGET" ]; then
      mv "$ACTIVE_BACKUP" "$ACTIVE_TARGET" 2>/dev/null
    else
      say "Recovery backup retained after interruption: $ACTIVE_BACKUP"
    fi
  fi
  exit 130
}
trap 'cleanup_on_signal INT' INT
trap 'cleanup_on_signal TERM' TERM

finish_download_worker() {
  worker_pid="$1"; worker_log="$2"; worker_id="$3"
  wait "$worker_pid"; worker_status=$?
  [ -f "$worker_log" ] && cat "$worker_log" >> "$LOG"
  if [ "$worker_status" -ne 0 ]; then
    download_failed=1
    if [ -f "$worker_log" ] && grep -Eiq 'Video unavailable.*private|This video is private' "$worker_log"; then
      say "WARNING: video is private and inaccessible: $worker_id."
    elif [ -f "$worker_log" ] && grep -Eiq 'Video unavailable|has been removed|video has been removed' "$worker_log"; then
      say "WARNING: video is unavailable or has been removed: $worker_id."
    elif [ -f "$worker_log" ] && grep -Eiq 'Join this channel|members-only' "$worker_log"; then
      say "WARNING: video requires a channel membership: $worker_id."
    elif [ -f "$worker_log" ] && grep -Eiq 'Sign in to confirm your age|age-restricted' "$worker_log"; then
      say "WARNING: video requires age verification: $worker_id."
    elif [ -f "$worker_log" ] && grep -Eiq 'not available in your country|geo-restricted' "$worker_log"; then
      say "WARNING: video is geo-restricted: $worker_id."
    else
      say "WARNING: download failed for selected video $worker_id; see the detailed yt-dlp error in this log."
    fi
  else
    say "Download worker completed: $worker_id"
  fi
  rm -f "$worker_log"
}

sync_one() {
  n="$1"; url="${URLS[$n]}"; limit="${LIMITS[$n]}"; method="${SELECTS[$n]}"; mode="${MODES[$n]}"; folderopt="${FOLDERS[$n]}"; targetres="${TARGETS[$n]}"
  playlist_start="$(date +%s)"
  printf '\n============================================================\n'
  printf ' STARTING PLAYLIST %s: %s\n' "$((n+1))" "${NAMES[$n]}"
  printf '%s\n' '============================================================'
  meta="$LOGDIR/playlist-$n.json"; selected="$LOGDIR/selected-$n.tsv"
  phase_start="$(date +%s)"
  say "Reading playlist: $url"
  playlist_json "$url" "$meta" || { say "ERROR: playlist metadata could not be read."; return 1; }
  phase_end="$(date +%s)"
  say "Playlist metadata phase: $((phase_end-phase_start)) seconds"
  title="$(title_from_json "$meta")"
  if [ "$folderopt" = auto ]; then folder="$(safe_name "$title")"; else folder="$(safe_name "$folderopt")"; fi
  target="$MEDIA/$folder"; stage="$MEDIA/.${folder}.stage-$$"
  phase_start="$(date +%s)"
  select_items "$meta" "$limit" "$method" > "$selected" || return 1
  phase_end="$(date +%s)"
  say "Selection phase: $((phase_end-phase_start)) seconds"
  count="$(wc -l < "$selected" | tr -d ' ')"; [ "$count" -gt 0 ] || { say "ERROR: no playlist entries found."; return 1; }
  say "$title | $folder | $method $limit | $mode | $count videos"
  # Keep this safety guard immediately before accessing the external media destination.
  check_drive || { say "Check the MEDIA drive mount, then try again."; return 1; }
  if [ "$mode" = replace ]; then
    rm -rf "$stage"
    mkdir -p "$stage" || return 1
    out="$stage"
    ACTIVE_STAGE="$stage"
    ACTIVE_TARGET="$target"
    ACTIVE_BACKUP=""
  else
    mkdir -p "$target" || return 1
    out="$target"
    ACTIVE_STAGE=""
    ACTIVE_BACKUP=""
    ACTIVE_TARGET="$target"
  fi
  id_index="$LOGDIR/existing-ids-$n-$$.txt"
  build_video_id_index "$out" "$id_index" || { say "ERROR: could not index existing video files."; return 1; }
  cookie_args=()
  [ "${YOUTUBE_COOKIES:-safari}" = safari ] && cookie_args=(--cookies-from-browser safari)
  download_failed=0
  download_start="$(date +%s)"
  selected_item=0
  worker_pids=()
  worker_logs=()
  worker_ids=()
  max_parallel=2
  say "Download concurrency: $max_parallel videos at a time; 4 fragments per video."
  while IFS= read -r video_id; do
    [ -n "$video_id" ] || continue
    selected_item=$((selected_item+1))
    if video_exists_by_id "$id_index" "$video_id"; then
      say "Already present: $video_id"
      continue
    fi
    video_url="https://www.youtube.com/watch?v=$video_id"
    say "Starting download $selected_item/$count: $video_id"
    worker_log="$LOGDIR/download-$n-$video_id-$$.log"
    (
      "$YTDLP" "${cookie_args[@]}" --no-playlist --concurrent-fragments 4 -f "bv*[height>=$targetres]+ba/b[height>=$targetres]/bv*+ba/b" -S "height:$targetres,fps,+vcodec:h264" --merge-output-format mkv \
        --write-thumbnail --write-info-json --convert-thumbnails jpg --windows-filenames --no-overwrites --newline \
        -o "$out/%(title).180B [%(id)s].%(ext)s" "$video_url" >"$worker_log" 2>&1
    ) &
    worker_pids[${#worker_pids[@]}]=$!
    worker_logs[${#worker_logs[@]}]="$worker_log"
    worker_ids[${#worker_ids[@]}]="$video_id"
    printf '%s\n' "$video_id" >> "$id_index"
    if [ "${#worker_pids[@]}" -ge "$max_parallel" ]; then
      finish_download_worker "${worker_pids[0]}" "${worker_logs[0]}" "${worker_ids[0]}"
      worker_pids=("${worker_pids[@]:1}")
      worker_logs=("${worker_logs[@]:1}")
      worker_ids=("${worker_ids[@]:1}")
    fi
  done < "$selected"
  while [ "${#worker_pids[@]}" -gt 0 ]; do
    finish_download_worker "${worker_pids[0]}" "${worker_logs[0]}" "${worker_ids[0]}"
    worker_pids=("${worker_pids[@]:1}")
    worker_logs=("${worker_logs[@]:1}")
    worker_ids=("${worker_ids[@]:1}")
  done
  download_end="$(date +%s)"
  say "Download phase: $((download_end-download_start)) seconds"
  rm -f "$id_index"
  verify_start="$(date +%s)"
  missing_ids="$(verify_selected_ids "$selected" "$out")"
  verify_status=$?
  if [ "$verify_status" -ne 0 ]; then
    missing_count="$(printf '%s\\n' "$missing_ids" | awk 'NF { n++ } END { print n+0 }')"
    say "ERROR: $missing_count of $count selected videos could not be found after download:"
    printf '%s\\n' "$missing_ids" | while IFS= read -r missing_id; do
      [ -n "$missing_id" ] && say "  Missing: $missing_id"
    done
    if [ "$mode" = replace ]; then
      rm -rf "$stage"
      ACTIVE_STAGE=""
      say "Playlist replacement cancelled; the existing playlist folder has been preserved."
    else
      say "Add mode: existing files were retained; any successfully downloaded additions remain."
    fi
    return 1
  fi
  verify_end="$(date +%s)"
  say "Verification phase: $((verify_end-verify_start)) seconds"
  if [ "$download_failed" -ne 0 ]; then
    say "WARNING: yt-dlp reported an error, but every selected video ID is present."
  fi
  post_start="$(date +%s)"
  download_series_poster "$n" "$url" "$out" || say "WARNING: continuing without a new series poster."
  write_nfo_files "$out" "$meta" "$title" >>"$LOG" 2>&1 || { say "WARNING: NFO generation had an issue; downloaded files retained."; }
  post_end="$(date +%s)"
  say "Poster/NFO phase: $((post_end-post_start)) seconds"
  if [ "$mode" = replace ]; then
    backup="$MEDIA/.${folder}.backup-$$"
    rm -rf "$backup"
    if [ -d "$target" ]; then
      ACTIVE_BACKUP="$backup"
      mv "$target" "$backup" || { ACTIVE_BACKUP=""; rm -rf "$stage"; ACTIVE_STAGE=""; return 1; }
    fi
    if mv "$stage" "$target"; then
      ACTIVE_STAGE=""
      if [ -d "$backup" ]; then rm -rf "$backup"; fi
      ACTIVE_BACKUP=""
      ACTIVE_TARGET=""
    else
      if [ -d "$backup" ]; then mv "$backup" "$target"; fi
      [ -d "$stage" ] && rm -rf "$stage"
      ACTIVE_BACKUP=""
      ACTIVE_STAGE=""
      say "ERROR: replacement failed; restored previous folder."
      return 1
    fi
  fi
  say "Completed: $target"
  playlist_end="$(date +%s)"
  say "Playlist total time: $((playlist_end-playlist_start)) seconds"
  ACTIVE_TARGET=""
  printf '%s\n' '------------------------------------------------------------'
}
update_ytdlp() {
  [ -n "$PY" ] || { echo "Python 3 is required to update yt-dlp."; return 1; }
  command -v curl >/dev/null 2>&1 || { echo "curl is required to update yt-dlp."; return 1; }
  url="$("$PY" - <<'PY'
import json,urllib.request
r=urllib.request.Request("https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest",headers={"User-Agent":"YouTube-Playlist-Sync"})
with urllib.request.urlopen(r,timeout=30) as f: d=json.load(f)
print(next((a["browser_download_url"] for a in d.get("assets",[]) if a["name"]=="yt-dlp_macos"),""))
PY
)"
  [ -n "$url" ] || { echo "Could not find official macOS yt-dlp release."; return 1; }
  tmp="$BINDIR/yt-dlp.download"; curl -fL --retry 2 "$url" -o "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 755 "$tmp"; "$tmp" --version >/dev/null 2>&1 || { rm -f "$tmp"; echo "Downloaded binary failed launch check."; return 1; }
  mv "$tmp" "$BINDIR/yt-dlp" || return 1; YTDLP="$BINDIR/yt-dlp"; say "Installed yt-dlp $("$YTDLP" --version)"
}
main() {
  echo "YouTube Playlist Sync"
  while true; do
    load_config
    if [ "${#URLS[@]}" -eq 0 ]; then
      echo
      echo "No playlists configured. Choose E to edit the configuration or U to install/update yt-dlp."
    fi
    echo
    echo "============================================================"
    echo "                    YOUTUBE PLAYLISTS"
    echo "============================================================"
    echo "  0) Synchronise ALL playlists"
    echo
    for ((i=0;i<${#URLS[@]};i++)); do
      pname="${NAMES[$i]}"
      printf "  %2d) %s\n" "$((i+1))" "$pname"
      printf "      Limit: %s | Selection: %s | Mode: %s | Folder: %s | Resolution: %sp\n" "${LIMITS[$i]}" "${SELECTS[$i]}" "${MODES[$i]}" "${FOLDERS[$i]}" "${TARGETS[$i]}"
      echo "------------------------------------------------------------"
    done
    echo
    echo "OTHER OPTIONS"
    echo "------------------------------------------------------------"
    echo "  C) Check requirements (Python, yt-dlp, ffmpeg)"
    echo "  E) Edit playlist configuration"
    echo "  U) Update yt-dlp"
    echo "  Q) Quit"
    echo "============================================================"
    read -r -p "Choose a playlist number or option letter: " choice
    case "$choice" in
      0)
        if [ "${#URLS[@]}" -eq 0 ]; then
          echo "No playlists configured."
        else
          failures=0
          for ((i=0;i<${#URLS[@]};i++)); do sync_one "$i" || failures=$((failures+1)); done
          echo "Finished. Failed playlists: $failures"
          if [ "$failures" -gt 0 ]; then
            echo "If a failure appears related to missing or outdated tools, choose C) Check requirements."
          fi
        fi;;
      [1-9]|[1-9][0-9]*)
        if [ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "${#URLS[@]}" ] 2>/dev/null; then
          if ! sync_one "$((choice-1))"; then
            echo "If this looks like a missing or outdated dependency, choose C) Check requirements."
          fi
        else
          echo "Invalid playlist number."
        fi;;
      [Cc]) check_deps || echo "Requirements check failed.";;
      [Ee]) open -t "$CONFIG";;
      [Uu]) update_ytdlp;;
      [Qq]) break;;
      *) echo "Invalid choice. Enter a playlist number, 0, E, U or Q.";;
    esac
  done
}
main "$@"
