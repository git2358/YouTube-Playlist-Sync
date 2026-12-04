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
# URL | LIMIT | SELECTION | MODE | FOLDER
# LIMIT: all or a number. SELECTION: top, random, newest, oldest.
# MODE: add or replace. FOLDER: auto or a folder name.
# Example:
# https://www.youtube.com/playlist?list=PLxxxxxxxx | 10 | top | add | auto
EOF
}
load_config() {
  [ -f "$CONFIG" ] || make_config
  URLS=(); LIMITS=(); SELECTS=(); MODES=(); FOLDERS=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue;; esac
    oldifs="$IFS"; IFS='|'; set -- $line; IFS="$oldifs"
    u="$(printf '%s' "${1:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    l="$(printf '%s' "${2:-all}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    s="$(printf '%s' "${3:-top}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    m="$(printf '%s' "${4:-add}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
    f="$(printf '%s' "${5:-auto}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -n "$u" ] || continue
    case "$l" in all|*[!0-9]*|'') echo "Skipping invalid limit: $u"; continue;; esac
    case "$s" in top|random|newest|oldest) ;; *) echo "Skipping invalid selection: $u"; continue;; esac
    case "$m" in add|replace) ;; *) echo "Skipping invalid mode: $u"; continue;; esac
    [ -n "$f" ] || f=auto
    URLS[${#URLS[@]}]="$u"; LIMITS[${#LIMITS[@]}]="$l"; SELECTS[${#SELECTS[@]}]="$s"; MODES[${#MODES[@]}]="$m"; FOLDERS[${#FOLDERS[@]}]="$f"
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
import os, re, sys, shutil
root, series = sys.argv[1], sys.argv[2]
video_exts = {".mkv", ".mp4", ".webm", ".m4v"}
patterns = [
    re.compile(r"\bS(\d{1,2})\s*[._ -]?\s*E(\d{1,3})\b", re.I),
    re.compile(r"\b(\d{1,2})x(\d{1,3})\b", re.I),
    re.compile(r"\bSeason\s*(\d{1,2})\s*(?:[,._ -]*Episode|Ep)\s*(\d{1,3})\b", re.I),
]
season_only = re.compile(r"\bSeason\s*(\d{1,2})\b", re.I)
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
    found = None
    for pattern in patterns:
        found = pattern.search(title)
        if found:
            break
    season_match = season_only.search(title)
    if found:
        season, episode = int(found.group(1)), int(found.group(2))
        episode_title = clean_episode_title(title[:found.start()] + " " + title[found.end():])
        season_dir = "Season %02d" % season
        new_name = "%s S%02dE%02d%s" % (
            series, season, episode,
            (" - " + episode_title) if episode_title else ""
        ) + ext
    elif season_match:
        season = int(season_match.group(1))
        season_dir = "Season %02d" % season
        new_name = name
    else:
        # No reliable season number: retain the current filename and location.
        continue
    dest_dir = os.path.join(root, season_dir)
    os.makedirs(dest_dir, exist_ok=True)
    dest = os.path.join(dest_dir, new_name)
    if os.path.exists(dest):
        print("Jellyfin naming skipped (destination exists): " + dest)
        continue
    old_thumb = os.path.join(root, stem + ".jpg")
    new_stem = os.path.splitext(new_name)[0]
    new_thumb = os.path.join(dest_dir, new_stem + ".jpg")
    shutil.move(src, dest)
    if os.path.isfile(old_thumb) and not os.path.exists(new_thumb):
        shutil.move(old_thumb, new_thumb)
    print("Jellyfin episode: " + os.path.relpath(dest, root))
PY
}
download_series_poster() {
  poster_tmp="$LOGDIR/poster-$1-$(date '+%s')"
  mkdir -p "$poster_tmp" || return 1
  # Fetch the thumbnail for playlist item 1 only; do not download its video.
  if "$YTDLP" "${cookie_args[@]}" --yes-playlist --playlist-items 1 --skip-download \
      --write-thumbnail --convert-thumbnails jpg --no-warnings \
      -o "$poster_tmp/playlist-poster.%(ext)s" "$2" >>"$LOG" 2>&1; then
    poster_source="$(find "$poster_tmp" -type f -iname '*.jpg' -print | head -n 1)"
    if [ -n "$poster_source" ] && [ -f "$poster_source" ]; then
      cp -f "$poster_source" "$3/poster.jpg" || { rm -rf "$poster_tmp"; return 1; }
      say "Series poster saved: $3/poster.jpg"
      rm -rf "$poster_tmp"
      return 0
    fi
  fi
  rm -rf "$poster_tmp"
  say "WARNING: could not retrieve the first playlist video thumbnail for poster.jpg."
  return 1
}
sync_one() {
  n="$1"; url="${URLS[$n]}"; limit="${LIMITS[$n]}"; method="${SELECTS[$n]}"; mode="${MODES[$n]}"; folderopt="${FOLDERS[$n]}"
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
  if ! "$YTDLP" "${cookie_args[@]}" --yes-playlist --playlist-items "$indexes" -f "bv*+ba/b" --merge-output-format mkv \
      --write-thumbnail --convert-thumbnails jpg --windows-filenames --no-overwrites --newline \
      -o "$out/%(playlist_index)03d - %(title).180B [%(id)s].%(ext)s" "$url" >>"$LOG" 2>&1; then
    say "ERROR: download failed; old files retained."; [ "$mode" = replace ] && rm -rf "$stage"; return 1
  fi
  download_series_poster "$n" "$url" "$out" || say "WARNING: continuing without a new series poster."
  organise_jellyfin "$out" "$folder" >>"$LOG" 2>&1 || { say "WARNING: Jellyfin filename organisation had an issue; downloaded files retained."; }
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
