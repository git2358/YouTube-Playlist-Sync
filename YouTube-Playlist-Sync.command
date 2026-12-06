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
check_deps() {
  [ -n "$PY" ] || { echo "Python 3 is required."; return 1; }
  command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg is required (brew install ffmpeg)."; return 1; }
  YTDLP="$(find_ytdlp)"; [ -n "$YTDLP" ] || { echo "yt-dlp missing. Choose Update yt-dlp."; return 1; }
  say "yt-dlp: $("$YTDLP" --version)"; say "ffmpeg: $(ffmpeg -version 2>/dev/null | head -n 1)"
}
check_drive() {
  if [ ! -d /Volumes/MEDIA ] || ! /usr/sbin/diskutil info /Volumes/MEDIA >/dev/null 2>&1; then
    echo "MEDIA is not mounted at /Volumes/MEDIA. Stopping to protect the internal drive."; return 1
  fi
  mkdir -p "$MEDIA"
}
make_config() {
cat > "$CONFIG" <<'EOF'
# One playlist per line:
# URL | LIMIT | SELECTION | MODE | FOLDER | TARGET_RESOLUTION
# LIMIT: all or a number. SELECTION: top, random, newest, oldest.
# MODE: add or replace. FOLDER: auto or a folder name.
# TARGET_RESOLUTION: target video height in pixels (e.g. 480, 720, 1080); defaults to 480.
# Example:
# https://www.youtube.com/playlist?list=PLxxxxxxxx | 10 | top | add | auto
EOF
}
load_config() {
  [ -f "$CONFIG" ] || make_config
  URLS=(); LIMITS=(); SELECTS=(); MODES=(); FOLDERS=(); TARGETS=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue;; esac
    oldifs="$IFS"; IFS='|'; set -- $line; IFS="$oldifs"
    u="$(printf '%s' "${1:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    l="$(printf '%s' "${2:-all}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    s="$(printf '%s' "${3:-top}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    m="$(printf '%s' "${4:-add}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    f="$(printf '%s' "${5:-auto}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    r="$(printf '%s' "${6:-480}" | tr -d '[:space:]')"
    [ -n "$r" ] || r=480
    [ -n "$u" ] || continue
    case "$l" in all|*[!0-9]*|'') echo "Skipping invalid limit: $u"; continue;; esac
    case "$s" in top|random|newest|oldest) ;; *) echo "Skipping invalid selection: $u"; continue;; esac
    case "$m" in add|replace) ;; *) echo "Skipping invalid mode: $u"; continue;; esac
    case "$r" in *[!0-9]*) echo "Skipping invalid target resolution: $u"; continue;; esac
    if [ "$r" -lt 1 ] 2>/dev/null || [ "$r" -gt 4320 ] 2>/dev/null; then
      echo "Skipping invalid target resolution (use 1-4320): $u"; continue
    fi
    [ -n "$f" ] || f=auto
    URLS[${#URLS[@]}]="$u"; LIMITS[${#LIMITS[@]}]="$l"; SELECTS[${#SELECTS[@]}]="$s"; MODES[${#MODES[@]}]="$m"; FOLDERS[${#FOLDERS[@]}]="$f"; TARGETS[${#TARGETS[@]}]="$r"
  done < "$CONFIG"
}
playlist_json() { "$YTDLP" --flat-playlist --dump-single-json --skip-download "$1" > "$2" 2>>"$LOG"; }
title_from_json() {
  "$PY" - "$1" <<'PY'
import json,sys
try:
 d=json.load(open(sys.argv[1],encoding="utf-8")); print(d.get("title") or "YouTube Playlist")
except Exception: print("YouTube Playlist")
PY
}
select_items() {
  "$PY" - "$1" "$2" "$3" <<'PY'
import json,sys,random
d=json.load(open(sys.argv[1],encoding="utf-8"))
entries=[(i,e) for i,e in enumerate(d.get("entries") or [],1) if e and e.get("id")]
method=sys.argv[3]; limit=sys.argv[2]
if method in ("newest","oldest"):
 def date(x): return x[1].get("upload_date") or x[1].get("release_date") or ""
 known=[x for x in entries if date(x)]
 unknown=[x for x in entries if not date(x)]
 if not known:
  print("ERROR: YouTube did not provide upload dates; cannot safely sort newest/oldest.",file=sys.stderr); sys.exit(3)
 known.sort(key=date,reverse=(method=="newest"))
 entries=known+unknown
elif method=="random": random.SystemRandom().shuffle(entries)
if limit!="all": entries=entries[:int(limit)]
for i,e in entries: print("%d\t%s"%(e.get("playlist_index") or i,e["id"]))
PY
}
organise_jellyfin() {
  "$PY" - "$1" "$2" <<'PY'
import json, os, re, sys, shutil
root, series = sys.argv[1], sys.argv[2]
video_exts = {".mkv", ".mp4", ".webm", ".m4v"}

# Accept common season/episode spellings, with optional punctuation and spaces.
# Examples: S05E05, S5E5, S05:E05, S03-E9, S 3 . E 9, 3x9,
# Season 3 Episode 9, Season 3 - Ep 9.
patterns = [
    re.compile(r"\bS\s*(\d{1,2})\s*[:._ -]*\s*E\s*(\d{1,3})\b", re.I),
    re.compile(r"\b(\d{1,2})\s*[x×]\s*(\d{1,3})\b", re.I),
    re.compile(r"\bSeason\s*(\d{1,2})\s*[,._: -]*\s*(?:Episode|Ep)\s*(\d{1,3})\b", re.I),
]
season_only_patterns = [
    re.compile(r"\bSeason\s*(\d{1,2})\b", re.I),
    re.compile(r"\bS\s*(\d{1,2})\b(?!\s*[:._ -]*\s*E\s*\d)", re.I),
]

def as_positive_int(value):
    try:
        number = int(value)
        return number if number >= 0 else None
    except (TypeError, ValueError):
        return None

def clean_episode_title(value):
    value = re.sub(r"\[[^\]]+\]\s*$", "", value)
    value = re.sub(r"^[\s._-]+|[\s._-]+$", "", value)
    value = re.sub(r"\s+", " ", value)
    return value

for name in list(os.listdir(root)):
    src = os.path.join(root, name)
    if not os.path.isfile(src) or os.path.splitext(name)[1].lower() not in video_exts:
        continue

    stem, ext = os.path.splitext(name)
    match_name = re.match(r"^\d+\s+-\s+(.*)$", stem)
    title = match_name.group(1) if match_name else stem

    # yt-dlp metadata is the preferred source when it supplies both values.
    # Filename parsing remains the fallback for videos without useful metadata.
    info_path = os.path.join(root, stem + ".info.json")
    info = {}
    if os.path.isfile(info_path):
        try:
            with open(info_path, encoding="utf-8") as handle:
                info = json.load(handle)
        except (OSError, ValueError):
            info = {}

    metadata_season = as_positive_int(info.get("season_number"))
    metadata_episode = as_positive_int(info.get("episode_number"))

    filename_match = None
    for pattern in patterns:
        filename_match = pattern.search(title)
        if filename_match:
            break

    season_match = next((p.search(title) for p in season_only_patterns if p.search(title)), None)

    if metadata_season is not None and metadata_episode is not None:
        season, episode = metadata_season, metadata_episode
        # Strip a recognised numbering marker from the display title, if present.
        title_match = filename_match
        episode_title = clean_episode_title(
            title[:title_match.start()] + " " + title[title_match.end()]
        ) if title_match else clean_episode_title(title)
    elif filename_match:
        season, episode = int(filename_match.group(1)), int(filename_match.group(2))
        episode_title = clean_episode_title(
            title[:filename_match.start()] + " " + title[filename_match.end()]
        )
    elif metadata_season is not None or season_match:
        season = metadata_season if metadata_season is not None else int(season_match.group(1))
        season_dir = "Season %02d" % season
        new_name = name
        dest_dir = os.path.join(root, season_dir)
        os.makedirs(dest_dir, exist_ok=True)
        dest = os.path.join(dest_dir, new_name)
        if os.path.exists(dest):
            print("Jellyfin naming skipped (destination exists): " + dest)
            continue
        shutil.move(src, dest)
        old_thumb = os.path.join(root, stem + ".jpg")
        old_info = os.path.join(root, stem + ".info.json")
        if os.path.isfile(old_thumb) and not os.path.exists(os.path.join(dest_dir, stem + ".jpg")):
            shutil.move(old_thumb, os.path.join(dest_dir, stem + ".jpg"))
        if os.path.isfile(old_info) and not os.path.exists(os.path.join(dest_dir, stem + ".info.json")):
            shutil.move(old_info, os.path.join(dest_dir, stem + ".info.json"))
        print("Jellyfin season folder: " + os.path.relpath(dest, root))
        continue
    else:
        # No reliable season number: retain the current filename and location.
        continue

    season_dir = "Season %02d" % season
    new_name = "%s S%02dE%02d%s" % (
        series, season, episode,
        (" - " + episode_title) if episode_title else ""
    ) + ext

    dest_dir = os.path.join(root, season_dir)
    os.makedirs(dest_dir, exist_ok=True)
    dest = os.path.join(dest_dir, new_name)
    if os.path.exists(dest):
        print("Jellyfin naming skipped (destination exists): " + dest)
        continue

    old_thumb = os.path.join(root, stem + ".jpg")
    old_info = os.path.join(root, stem + ".info.json")
    new_stem = os.path.splitext(new_name)[0]
    new_thumb = os.path.join(dest_dir, new_stem + ".jpg")
    new_info = os.path.join(dest_dir, new_stem + ".info.json")
    shutil.move(src, dest)
    if os.path.isfile(old_thumb) and not os.path.exists(new_thumb):
        shutil.move(old_thumb, new_thumb)
    if os.path.isfile(old_info) and not os.path.exists(new_info):
        shutil.move(old_info, new_info)
    print("Jellyfin episode: " + os.path.relpath(dest, root))
PY
}
download_series_poster() {
  "$PY" - "$3" <<'PY'
import glob, os, shutil, sys
root = sys.argv[1]
candidates = sorted(
    p for p in glob.glob(os.path.join(root, "000 - *.jpg"))
    if os.path.isfile(p) and os.path.basename(p) != "poster.jpg"
)
if not candidates:
    print("WARNING: no first-playlist thumbnail matching '000 - *.jpg' was found.")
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
    playlist = json.load(open(playlist_json, encoding="utf-8"))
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
for base, _, files in os.walk(root):
    for name in files:
        if os.path.splitext(name)[1].lower() in video_exts:
            videos[os.path.splitext(os.path.join(base, name))[0]] = os.path.join(base, name)
# Remove stale episode NFO files whose corresponding video no longer exists.
for base, _, files in os.walk(root):
    for name in files:
        if name.lower() == "tvshow.nfo" or not name.lower().endswith(".nfo"):
            continue
        path = os.path.join(base, name)
        if os.path.splitext(path)[0] not in videos:
            try:
                os.remove(path)
                print("Removed orphan NFO: " + os.path.relpath(path, root))
            except OSError as exc:
                print("WARNING: could not remove orphan NFO %s: %s" % (path, exc))
# Convert yt-dlp's temporary per-video metadata into Jellyfin episode NFO files.
for base, _, files in os.walk(root):
    for name in files:
        if not name.endswith(".info.json"):
            continue
        info_path = os.path.join(base, name)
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
            add(nfo, "season", info.get("season_number"))
            add(nfo, "episode", info.get("episode_number"))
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

sync_one() {
  n="$1"; url="${URLS[$n]}"; limit="${LIMITS[$n]}"; method="${SELECTS[$n]}"; mode="${MODES[$n]}"; folderopt="${FOLDERS[$n]}"; targetres="${TARGETS[$n]}"
  meta="$LOGDIR/playlist-$n.json"; selected="$LOGDIR/selected-$n.tsv"
  say "Reading playlist: $url"
  playlist_json "$url" "$meta" || { say "ERROR: playlist metadata could not be read."; return 1; }
  title="$(title_from_json "$meta")"
  if [ "$folderopt" = auto ]; then folder="$(safe_name "$title")"; else folder="$(safe_name "$folderopt")"; fi
  target="$MEDIA/$folder"; stage="$MEDIA/.${folder}.stage-$$"
  select_items "$meta" "$limit" "$method" > "$selected" || return 1
  count="$(wc -l < "$selected" | tr -d ' ')"; [ "$count" -gt 0 ] || { say "ERROR: no playlist entries found."; return 1; }
  indexes="$(awk -F '\t' '{print $1}' "$selected" | paste -sd, -)"
  say "$title | $folder | $method $limit | $mode | $count videos"
  if [ "$mode" = replace ]; then rm -rf "$stage"; mkdir -p "$stage" || return 1; out="$stage"
  else mkdir -p "$target" || return 1; out="$target"; fi
  cookie_args=(); [ "${YOUTUBE_COOKIES:-safari}" = safari ] && cookie_args=(--cookies-from-browser safari)
  if ! "$YTDLP" "${cookie_args[@]}" --yes-playlist --playlist-items "$indexes" -f "bv*[height>=$targetres]+ba/b[height>=$targetres]/bv*+ba/b" -S "height:$targetres,fps,+vcodec:h264" --merge-output-format mkv \
      --write-thumbnail --write-info-json --convert-thumbnails jpg --windows-filenames --no-overwrites --newline \
      -o "$out/%(playlist_index)03d - %(title).180B [%(id)s].%(ext)s" "$url" >>"$LOG" 2>&1; then
    say "ERROR: download failed; old files retained."; [ "$mode" = replace ] && rm -rf "$stage"; return 1
  fi
  download_series_poster "$n" "$url" "$out" || say "WARNING: continuing without a new series poster."
  organise_jellyfin "$out" "$folder" >>"$LOG" 2>&1 || { say "WARNING: Jellyfin filename organisation had an issue; downloaded files retained."; }
  write_nfo_files "$out" "$meta" "$folder" >>"$LOG" 2>&1 || { say "WARNING: NFO generation had an issue; downloaded files retained."; }
  actual="$(find "$out" -type f \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.m4v' \) | wc -l | tr -d ' ')"
  if [ "$actual" -lt "$count" ]; then
    say "ERROR: expected $count video files, found $actual. Existing folder retained."; [ "$mode" = replace ] && rm -rf "$stage"; return 1
  fi
  if [ "$mode" = replace ]; then
    backup="$MEDIA/.${folder}.backup-$$"; rm -rf "$backup"
    [ ! -d "$target" ] || mv "$target" "$backup" || { rm -rf "$stage"; return 1; }
    if mv "$stage" "$target"; then rm -rf "$backup"; else
      [ -d "$backup" ] && mv "$backup" "$target"; say "ERROR: replacement failed; restored previous folder."; return 1
    fi
  fi
  say "Completed: $target"
}
update_ytdlp() {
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
  echo "YouTube Playlist Sync"; load_config
  if [ "${#URLS[@]}" -eq 0 ]; then echo "No playlists configured. Edit $CONFIG"; open -t "$CONFIG" 2>/dev/null; pause; exit 0; fi
  check_deps || { pause; exit 1; }; check_drive || { pause; exit 1; }
  while true; do
    load_config; echo; echo "1) Synchronise all playlists"
    for ((i=0;i<${#URLS[@]};i++)); do
      meta="$LOGDIR/playlist-$i.json"
      [ -f "$meta" ] || playlist_json "${URLS[$i]}" "$meta" >/dev/null 2>&1
      pname="$(title_from_json "$meta")"
      echo "$((i+2))) $pname [${SELECTS[$i]} ${LIMITS[$i]} | ${MODES[$i]}]"
    done
    edit=$((${#URLS[@]}+2)); echo "$edit) Edit playlist configuration"; echo "$((edit+1))) Update yt-dlp"; echo "$((edit+2))) Exit"
    read -r -p "Choose: " choice
    case "$choice" in
      1) failures=0; for ((i=0;i<${#URLS[@]};i++)); do sync_one "$i" || failures=$((failures+1)); done; echo "Finished. Failed playlists: $failures";;
      *) if [ "$choice" -ge 2 ] 2>/dev/null && [ "$choice" -le $((${#URLS[@]}+1)) ] 2>/dev/null; then sync_one "$((choice-2))"
         elif [ "$choice" -eq "$edit" ] 2>/dev/null; then open -t "$CONFIG"
         elif [ "$choice" -eq $((edit+1)) ] 2>/dev/null; then update_ytdlp
         elif [ "$choice" -eq $((edit+2)) ] 2>/dev/null; then break
         else echo "Invalid choice."; fi;;
    esac
  done
}
main "$@"
