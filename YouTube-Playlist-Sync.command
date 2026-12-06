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
import difflib, hashlib, json, os, re, shutil, sys, time
import unicodedata
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

root, series = sys.argv[1], sys.argv[2]
video_exts = {".mkv", ".mp4", ".webm", ".m4v"}

# Stage 1: explicit numbering formats.
patterns = [
    re.compile(r"\bS\s*(\d{1,2})\s*[:._ -]*\s*E\s*(\d{1,3})\b", re.I),
    re.compile(r"\b(\d{1,2})\s*[x×]\s*(\d{1,3})\b", re.I),
    re.compile(r"\bSeason\s*(\d{1,2})\s*[,._: -]*\s*(?:Episode|Ep\.?)\s*(\d{1,3})\b", re.I),
]
season_only_patterns = [
    re.compile(r"\bSeason\s*(\d{1,2})\b", re.I),
    re.compile(r"\bS\s*(\d{1,2})\b(?!\s*[:._ -]*\s*E\s*\d)", re.I),
]

CACHE_DIR = os.path.join(
    os.path.expanduser("~"), "Library", "Caches",
    "YouTube-Playlist-Sync", "episodes"
)
CACHE_MAX_AGE = 30 * 24 * 60 * 60
MATCH_THRESHOLD = 0.88
MATCH_MARGIN = 0.08

def as_positive_int(value):
    try:
        number = int(value)
        return number if number >= 0 else None
    except (TypeError, ValueError):
        return None

def clean_episode_title(value):
    value = re.sub(r"\[[^\]]+\]\s*$", "", value)
    value = re.sub(r"^[\s._-]+|[\s._-]+$", "", value)
    return re.sub(r"\s+", " ", value).strip()

def normalise_title(value):
    value = unicodedata.normalize("NFKD", unicodedata.normalize("NFKC", str(value or "")).casefold())
    value = "".join(ch for ch in value if not unicodedata.combining(ch))
    value = value.replace("&", " and ")
    value = value.replace("æ", "ae").replace("œ", "oe").replace("ß", "ss")
    value = re.sub(r"['’]", "", value)
    value = re.sub(r"[^a-z0-9]+", " ", value)
    return re.sub(r"\s+", " ", value).strip()

def title_variants(value):
    """Remove YouTube branding and technical suffixes before comparison."""
    value = unicodedata.normalize("NFKC", clean_episode_title(value))
    # YouTube titles often append channel branding after a full-width or
    # ordinary vertical separator (for example: "｜ Pingu - Official Channel").
    value = re.split(r"\s*[｜|]\s*", value, maxsplit=1)[0]
    value = re.sub(r"\s+-\s+(?:pingu\s*[-:]\s*)?official\s+channel\b.*$", "", value, flags=re.I)
    value = re.sub(r"\s+-\s+cartoons?\s+for\s+kids\b.*$", "", value, flags=re.I)
    value = re.sub(r"\[[^\]]*\]|\([^)]*(?:720p|1080p|480p|official|remaster)[^)]*\)", " ", value, flags=re.I)
    value = re.sub(r"\b(?:official\s+)?(?:full\s+)?episode\b", " ", value, flags=re.I)
    value = re.sub(r"\b(?:480p|720p|1080p|4k|hd|sd)\b", " ", value, flags=re.I)
    # Remove a leading series name only when it appears as a complete prefix.
    series_clean = clean_episode_title(series)
    is_treehouse_playlist = "treehouse of horror" in normalise_title(series_clean)
    if series_clean and not is_treehouse_playlist:
        value = re.sub(r"^\s*" + re.escape(series_clean) + r"\s*[-:|–—]*\s*", "", value, flags=re.I)
    # Preserve Treehouse of Horror and its Roman numeral as the episode title.
    value = re.sub(r"^\s*(?:the\s+)?simpsons\s*[-:|–—]*\s*", "", value, flags=re.I)
    value = re.sub(r"^\s*pingu\s*[-:|–—]*\s*", "", value, flags=re.I)
    value = re.sub(r"^\s*treehouse\s+of\s+horror\s+(?:episode\s+)?", "treehouse of horror ", value, flags=re.I)
    return normalise_title(value)

def similarity(a, b):
    a, b = normalise_title(a), normalise_title(b)
    if not a or not b:
        return 0.0
    if a == b:
        return 1.0
    seq = difflib.SequenceMatcher(None, a, b).ratio()
    wa, wb = set(a.split()), set(b.split())
    overlap = len(wa & wb) / float(max(len(wa), len(wb)) or 1)
    # Both character order and meaningful word overlap must contribute.
    return max(seq, overlap * 0.96)

def api_json(url):
    # Wikimedia asks API clients to identify themselves. Retry transient
    # throttling/server responses instead of immediately abandoning lookup.
    headers = {
        "User-Agent": "YouTube-Playlist-Sync/1.1 (https://github.com/git2358/YouTube-Playlist-Sync)",
        "Accept": "application/json",
    }
    last_error = None
    for attempt in range(4):
        request = Request(url, headers=headers)
        try:
            with urlopen(request, timeout=20) as response:
                return json.loads(response.read().decode("utf-8"))
        except HTTPError as exc:
            last_error = exc
            if exc.code not in (429, 500, 502, 503, 504) or attempt == 3:
                raise
            retry_after = exc.headers.get("Retry-After") if exc.headers else None
            try:
                delay = min(30, max(2, int(retry_after))) if retry_after else (2 ** attempt) * 2
            except ValueError:
                delay = (2 ** attempt) * 2
            time.sleep(delay)
        except (URLError, TimeoutError) as exc:
            last_error = exc
            if attempt == 3:
                raise
            time.sleep((2 ** attempt) * 2)
    raise last_error

def series_queries(series_name):
    queries = [series_name]
    normal = normalise_title(series_name)
    if "simpsons" in normal:
        queries.append("The Simpsons")
    if "pingu" in normal:
        queries.append("Pingu")
    if "super mario" in normal:
        queries.append("The Super Mario Bros. Super Show!")
    result = []
    seen = set()
    for query in queries:
        key = normalise_title(query)
        if key and key not in seen:
            seen.add(key)
            result.append(query)
    return result

def cache_path(key):
    digest = hashlib.sha1(normalise_title(key).encode("utf-8")).hexdigest()
    return os.path.join(CACHE_DIR, digest + ".json")

def read_cache(path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
        if time.time() - float(data.get("cached_at", 0)) <= CACHE_MAX_AGE:
            return data
    except (OSError, ValueError, TypeError):
        pass
    return None

def write_cache(path, data):
    try:
        os.makedirs(CACHE_DIR, exist_ok=True)
        temporary = path + ".tmp"
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(data, handle, ensure_ascii=False)
        os.replace(temporary, path)
    except OSError as exc:
        print("Episode cache warning: " + str(exc))

def load_episode_database():
    """
    Stage 2: use TVMaze's public, no-key API to obtain a show's episode list.
    Search is cached by playlist/series name; the episode list is cached with
    it for 30 days. Network/API errors simply leave the video unmatched.
    """
    path = cache_path(series)
    cached = read_cache(path)
    if cached and isinstance(cached.get("episodes"), list):
        print("Episode database: cache hit for " + str(cached.get("show_name") or series))
        return cached["episodes"]

    for query in series_queries(series):
        try:
            results = api_json("https://api.tvmaze.com/search/shows?" + urlencode({"q": query}))
        except Exception as exc:
            print("Episode database unavailable (TVMaze): " + str(exc))
            return []

        if not isinstance(results, list):
            continue

        candidates = []
        for item in results:
            show = item.get("show") or {}
            name = show.get("name") or ""
            score = similarity(series, name)
            # Allow the known aliases above, but reject weak or ambiguous
            # search results rather than selecting the first returned show.
            query_score = similarity(query, name)
            candidates.append((max(score, query_score), show))

        candidates.sort(key=lambda item: item[0], reverse=True)
        if not candidates or candidates[0][0] < 0.78:
            continue
        if len(candidates) > 1 and candidates[0][0] - candidates[1][0] < 0.04:
            best_name = normalise_title(candidates[0][1].get("name"))
            next_name = normalise_title(candidates[1][1].get("name"))
            if best_name != next_name:
                print("Episode database: ambiguous TVMaze show search for " + series)
                return []

        show = candidates[0][1]
        show_id = show.get("id")
        if not show_id:
            continue
        try:
            episodes = api_json("https://api.tvmaze.com/shows/%s/episodes" % int(show_id))
        except Exception as exc:
            print("Episode database episode-list request failed: " + str(exc))
            return []
        if not isinstance(episodes, list) or not episodes:
            continue

        # Retain only episodes with usable title and numbering.
        usable = []
        for episode in episodes:
            season = as_positive_int(episode.get("season"))
            number = as_positive_int(episode.get("number"))
            title = (episode.get("name") or "").strip()
            if season is not None and number is not None and title:
                usable.append({
                    "season": season,
                    "episode": number,
                    "title": title,
                })
        if usable:
            write_cache(path, {
                "cached_at": time.time(),
                "show_id": show_id,
                "show_name": show.get("name"),
                "episodes": usable,
            })
            print("Episode database loaded: %s (%d episodes)" % (show.get("name"), len(usable)))
            return usable
    print("Episode database: no confident TVMaze series match for " + series)
    return []


def load_wikidata_episode_database():
    """
    Fallback episode catalogue from Wikidata.
    Reuses Picks' multilingual entity search, alias-aware scoring and
    cached lookup pattern, adapted for television series and episode items.
    Only structured episode records with both season and episode ordinals
    are accepted. Wikipedia sitelinks are retained for diagnostics/source
    traceability; no season numbers are guessed from prose.
    """
    path = cache_path(series + " | Wikidata")
    cached = read_cache(path)
    if cached and isinstance(cached.get("episodes"), list):
        print("Episode database: Wikidata cache hit for " + str(cached.get("show_name") or series))
        return cached["episodes"]

    entity_ids = set()
    queries = series_queries(series)
    # Picks uses multilingual lookup for film titles. For series discovery,
    # use the canonical alias in English first: repeated language searches
    # triggered Wikimedia rate limits and rarely added useful candidates.
    canonical_queries = list(reversed(queries))
    for query in canonical_queries:
        try:
            result = api_json("https://www.wikidata.org/w/api.php?" + urlencode({
                "action": "wbsearchentities",
                "search": query,
                "language": "en",
                "uselang": "en",
                "type": "item",
                "limit": 20,
                "format": "json",
            }))
            for item in result.get("search", []):
                if item.get("id"):
                    entity_ids.add(item["id"])
            if entity_ids:
                break
        except Exception as exc:
            print("Wikidata series search warning: " + str(exc))
            # Do not hammer the service with alternate queries after a
            # throttling response; the next run can retry using backoff.
            break

    if not entity_ids:
        print("Wikidata: no series entity candidates for " + series)
        return []

    entities = []
    ids = sorted(entity_ids)
    for offset in range(0, len(ids), 50):
        try:
            data = api_json("https://www.wikidata.org/w/api.php?" + urlencode({
                "action": "wbgetentities",
                "ids": "|".join(ids[offset:offset + 50]),
                "props": "labels|aliases|claims|sitelinks|descriptions",
                "languages": "en",
                "sitefilter": "enwiki",
                "format": "json",
            }))
            entities.extend((data.get("entities") or {}).values())
        except Exception as exc:
            print("Wikidata entity lookup warning: " + str(exc))

    def entity_aliases(entity):
        values = []
        for language_values in (entity.get("aliases") or {}).values():
            values.extend(item.get("value", "") for item in language_values)
        return [value for value in values if value]

    def is_series_entity(entity):
        description = ((entity.get("descriptions") or {}).get("en") or {}).get("value", "").casefold()
        return any(term in description for term in (
            "television series", "tv series", "animated series",
            "animated television", "children's series", "children's television",
            "animated sitcom", "sitcom", "cartoon series", "stop-motion series",
        ))

    def entity_score(entity):
        if not is_series_entity(entity):
            return -1.0
        label = ((entity.get("labels") or {}).get("en") or {}).get("value", "")
        aliases = entity_aliases(entity)
        best = max([similarity(query, label) for query in queries] +
                   [similarity(query, alias) for query in queries for alias in aliases] +
                   [0.0])
        if any(normalise_title(label) == normalise_title(query) for query in queries):
            best += 0.20
        elif any(normalise_title(alias) == normalise_title(query)
                 for alias in aliases for query in queries):
            best += 0.15
        if entity.get("sitelinks", {}).get("enwiki"):
            best += 0.03
        return best

    entities = [entity for entity in entities if entity.get("id") and is_series_entity(entity)]
    entities.sort(key=entity_score, reverse=True)
    if not entities or entity_score(entities[0]) < 0.82:
        print("Wikidata: no sufficiently confident television-series match for " + series)
        return []
    if len(entities) > 1 and entity_score(entities[0]) - entity_score(entities[1]) < 0.04:
        print("Wikidata: ambiguous series match (%s / %s)" % (
            entities[0].get("id"), entities[1].get("id")))
        return []

    show = entities[0]
    show_id = show["id"]
    wikipedia_title = (show.get("sitelinks") or {}).get("enwiki", {}).get("title")
    print("Wikidata series match: %s (%s)%s" % (
        ((show.get("labels") or {}).get("en") or {}).get("value", series),
        show_id,
        " | Wikipedia: " + wikipedia_title if wikipedia_title else "",
    ))

    # P179 = part of series; P1545 = series ordinal; P1476 = title;
    # P4908 = season. The season item's own P1545 supplies its season ordinal.
    sparql = """
    SELECT ?episode ?episodeLabel ?seasonNumber ?episodeNumber ?title WHERE {
      { ?episode wdt:P179 wd:%s. }
      UNION
      { ?episode wdt:P361 wd:%s. }
      ?episode wdt:P1545 ?episodeNumber.
      ?episode wdt:P4908 ?season.
      ?season wdt:P1545 ?seasonNumber.
      OPTIONAL { ?episode wdt:P1476 ?title. }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    }
    """ % (show_id, show_id)
    try:
        response = api_json("https://query.wikidata.org/sparql?" + urlencode({
            "query": sparql,
            "format": "json",
        }))
        bindings = response.get("results", {}).get("bindings", [])
    except Exception as exc:
        print("Wikidata episode query failed: " + str(exc))
        return []

    usable = []
    seen = set()
    for item in bindings:
        season_raw = (item.get("seasonNumber") or {}).get("value", "")
        episode_raw = (item.get("episodeNumber") or {}).get("value", "")
        title_value = (item.get("title") or {}).get("value", "")
        title = title_value or (item.get("episodeLabel") or {}).get("value", "")
        season_match = re.search(r"\d+", str(season_raw))
        episode_match = re.search(r"\d+", str(episode_raw))
        if not season_match or not episode_match or not title:
            continue
        season_number = int(season_match.group(0))
        episode_number = int(episode_match.group(0))
        if season_number < 1 or episode_number < 1:
            continue
        key = (season_number, episode_number, normalise_title(title))
        if key in seen:
            continue
        seen.add(key)
        usable.append({
            "season": season_number,
            "episode": episode_number,
            "title": title,
        })

    if usable:
        write_cache(path, {
            "cached_at": time.time(),
            "show_id": show_id,
            "show_name": ((show.get("labels") or {}).get("en") or {}).get("value", series),
            "wikipedia_title": wikipedia_title,
            "source": "Wikidata",
            "episodes": usable,
        })
        print("Episode database loaded: Wikidata (%d numbered episodes)" % len(usable))
    else:
        print("Wikidata: no episodes with reliable season and episode ordinals for " + series)
    return usable

def roman_to_int(value):
    values = {"I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000}
    total = 0
    previous = 0
    for char in reversed(value.upper()):
        current = values.get(char, 0)
        total += -current if current < previous else current
        previous = max(previous, current)
    return total

def int_to_roman(number):
    pairs = ((1000, "M"), (900, "CM"), (500, "D"), (400, "CD"),
             (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
             (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"))
    result = []
    for value, numeral in pairs:
        while number >= value:
            result.append(numeral)
            number -= value
    return "".join(result)

def match_episode_title(filename_title, episodes):
    query = title_variants(filename_title)
    if not query or not episodes:
        return None

    # Exact normalised title matches are safe even when other episodes have
    # similar names. This handles punctuation and Unicode variants.
    exact_titles = [
        episode for episode in episodes
        if title_variants(episode.get("title")) == query
    ]
    if len(exact_titles) == 1:
        episode = exact_titles[0]
        print("Exact episode title match: %s -> %s S%02dE%02d" % (
            filename_title, episode["title"], episode["season"], episode["episode"]))
        return episode, 1.0
    if len(exact_titles) > 1:
        print("Exact episode title match ambiguous: " + filename_title)
        return None

    # Simpsons Treehouse videos often identify the anthology instalment
    # rather than the segment. Accept Roman numerals and Arabic numbers.
    if "treehouse of horror" in normalise_title(series):
        marker = re.search(
            r"\btreehouse\s+of\s+horror\s+(?:episode\s+)?"
            r"((?=[MDCLXVI])M{0,3}(?:CM|CD|D?C{0,3})(?:XC|XL|L?X{0,3})(?:IX|IV|V?I{0,3})|\d{1,2})\b",
            unicodedata.normalize("NFKC", filename_title), re.I,
        )
        if marker:
            raw_number = marker.group(1).upper()
            number = int(raw_number) if raw_number.isdigit() else roman_to_int(raw_number)
            if number > 0:
                target = normalise_title("Treehouse of Horror " + int_to_roman(number))
                exact = [
                    episode for episode in episodes
                    if normalise_title(episode.get("title")) == target
                ]
                if len(exact) == 1:
                    episode = exact[0]
                    print("Treehouse anthology marker: %s -> %s S%02dE%02d" % (
                        raw_number, episode["title"], episode["season"], episode["episode"]))
                    return episode, 1.0
                if len(exact) > 1:
                    print("Treehouse anthology marker ambiguous: " + raw_number)
                    return None

    scored = []
    for episode in episodes:
        candidate = title_variants(episode.get("title"))
        score = similarity(query, candidate)
        scored.append((score, episode))
    scored.sort(key=lambda item: item[0], reverse=True)

    best_score, best = scored[0]
    second_score = scored[1][0] if len(scored) > 1 else 0.0
    print("Episode title candidates: %s | best=%s S%02dE%02d %.3f | runner-up=%.3f" % (
        filename_title, best.get("title"), best.get("season"),
        best.get("episode"), best_score, second_score))
    if best_score < MATCH_THRESHOLD:
        return None
    if best_score - second_score < MATCH_MARGIN:
        print("Episode title match ambiguous: %s (%.3f / %.3f)" %
              (filename_title, best_score, second_score))
        return None
    return best, best_score

def move_sidecars(source_stem, destination_stem):
    for suffix in (".jpg", ".jpeg", ".png", ".webp", ".info.json", ".nfo", ".yps-match.json"):
        old = source_stem + suffix
        new = destination_stem + suffix
        if os.path.isfile(old) and not os.path.exists(new):
            shutil.move(old, new)

def mario_three_digit_match(title, series_name):
    # The configured playlist/folder may add descriptors such as
    # "- Full Series"; use the canonical series name in the actual title.
    canonical = re.search(
        r"Super\s+Mario\s+Brothers\s+Super\s+Show",
        series_name, re.I,
    )
    if not canonical:
        return None
    prefix = re.escape(canonical.group(0))
    match = re.match(
        r"^\s*" + prefix +
        r"(?:\s*[-–—]\s*Full\s+Series)?\s*[-:._ ]*\s*(\d{3})(?:\s*[-:._]\s*|\s+)(.*)$",
        title, re.I,
    )
    if not match:
        return None
    code = match.group(1)
    season, episode = int(code[0]), int(code[1:])
    if season < 1 or episode < 1:
        return None
    return season, episode, clean_episode_title(match.group(2))

# Load the external episode list once per organiser run, not once per video.
episode_database = None
database_attempted = False
wikidata_episode_database = None
wikidata_database_attempted = False

# Revisit existing Season folders as well as the playlist root. This allows
# files left unmatched by an earlier run to be reconsidered after matching
# rules improve. Already correctly numbered SxxExx files are left untouched.
for base, dirs, files in os.walk(root):
    for name in list(files):
        if name.startswith("._"):
            continue
        if os.path.splitext(name)[1].lower() not in video_exts:
            continue

        src = os.path.join(base, name)
        stem, ext = os.path.splitext(name)
        indexed = re.match(r"^\d+\s+-\s+(.*)$", stem)
        title = indexed.group(1) if indexed else stem
        provenance_path = os.path.join(base, stem + ".yps-match.json")
        provenance = {}
        if os.path.isfile(provenance_path):
            try:
                with open(provenance_path, encoding="utf-8") as marker:
                    provenance = json.load(marker)
                title = provenance.get("source_title") or title
                print("Rechecking previously auto-numbered episode: " + name)
            except (OSError, ValueError):
                provenance = {}
        elif re.search(r"\bS\d{1,2}E\d{1,3}\b", title, re.I):
            # No provenance means this may have been named manually. Never
            # overwrite it automatically.
            print("Jellyfin episode already numbered (manual/protected; skipped): " + name)
            continue

        info_path = os.path.join(base, stem + ".info.json")
        info = {}
        if os.path.isfile(info_path):
            try:
                with open(info_path, encoding="utf-8") as handle:
                    info = json.load(handle)
            except (OSError, ValueError):
                info = {}

        metadata_season = as_positive_int(info.get("season_number"))
        metadata_episode = as_positive_int(info.get("episode_number"))
        filename_match = next((p.search(title) for p in patterns if p.search(title)), None)
        season_match = next((p.search(title) for p in season_only_patterns if p.search(title)), None)
        detected = None
        match_source = None

        # Priority 1: explicit yt-dlp season + episode metadata.
        if metadata_season is not None and metadata_episode is not None:
            episode_title = clean_episode_title(title)
            if filename_match:
                episode_title = clean_episode_title(
                    title[:filename_match.start()] + " " + title[filename_match.end():]
                )
            detected = (metadata_season, metadata_episode, episode_title)
            match_source = "yt-dlp metadata"

        # Priority 2: explicit filename season/episode markers.
        elif filename_match:
            detected = (
                int(filename_match.group(1)),
                int(filename_match.group(2)),
                clean_episode_title(
                    title[:filename_match.start()] + " " + title[filename_match.end():]
                ),
            )
            match_source = "explicit filename numbering"

        # Priority 3: narrowly scoped Super Mario three-digit code.
        elif re.search(r"super\s+mario\s+brothers\s+super\s+show", series, re.I):
            detected = mario_three_digit_match(title, series)
            if detected:
                match_source = "Super Mario three-digit code"

        # Priority 4: title lookup against the cached TVMaze episode list.
        # This is attempted only when stronger local evidence is absent.
        if not detected:
            if not database_attempted:
                episode_database = load_episode_database()
                database_attempted = True
            result = match_episode_title(title, episode_database) if episode_database else None
            if not result:
                # Try Wikidata for titles TVMaze does not recognise. This is
                # especially useful for alternate episode titles and sparse
                # TVMaze catalogues; weak/ambiguous matches remain unmatched.
                if not wikidata_database_attempted:
                    wikidata_episode_database = load_wikidata_episode_database()
                    wikidata_database_attempted = True
                result = match_episode_title(title, wikidata_episode_database) if wikidata_episode_database else None
                if result:
                    match_source = "Wikidata episode title database (%.3f)" % result[1]
            if result:
                episode, confidence = result
                detected = (
                    episode["season"],
                    episode["episode"],
                    clean_episode_title(episode["title"]),
                )
                if not match_source:
                    match_source = "TVMaze episode title database (%.3f)" % confidence

        if detected:
            season, episode, episode_title = detected
            if season < 1 or episode < 1:
                continue
            dest_dir = os.path.join(root, "Season %02d" % season)
            os.makedirs(dest_dir, exist_ok=True)
            new_name = "%s S%02dE%02d%s%s" % (
                series, season, episode,
                (" - " + episode_title) if episode_title else "",
                ext,
            )
            dest = os.path.join(dest_dir, new_name)
            if os.path.abspath(src) == os.path.abspath(dest):
                continue
            if os.path.exists(dest):
                print("Jellyfin naming skipped (destination exists): " + dest)
                continue
            shutil.move(src, dest)
            move_sidecars(os.path.join(base, stem), os.path.splitext(dest)[0])
            # Save provenance for future safe re-evaluation. Existing numbered
            # files without this marker are treated as potentially manual.
            marker_path = os.path.splitext(dest)[0] + ".yps-match.json"
            try:
                with open(marker_path, "w", encoding="utf-8") as marker:
                    json.dump({
                        "source_title": title,
                        "match_source": match_source,
                        "season": season,
                        "episode": episode,
                    }, marker, ensure_ascii=False, indent=2)
            except OSError as exc:
                print("WARNING: could not write match provenance: " + str(exc))
            print("Jellyfin episode (%s): %s" %
                  (match_source, os.path.relpath(dest, root)))
            continue

        # Season-only metadata remains useful even without an episode number.
        if metadata_season is not None or season_match:
            season = metadata_season if metadata_season is not None else int(season_match.group(1))
            dest_dir = os.path.join(root, "Season %02d" % season)
            os.makedirs(dest_dir, exist_ok=True)
            dest = os.path.join(dest_dir, name)
            if os.path.abspath(src) == os.path.abspath(dest):
                continue
            if os.path.exists(dest):
                print("Jellyfin naming skipped (destination exists): " + dest)
                continue
            shutil.move(src, dest)
            move_sidecars(os.path.join(base, stem), os.path.join(dest_dir, stem))
            print("Jellyfin season folder: " + os.path.relpath(dest, root))
            continue

        print("Jellyfin episode unmatched (left unchanged): " + name)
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
        if name.startswith("._"):
            continue
        if os.path.splitext(name)[1].lower() in video_exts:
            videos[os.path.splitext(os.path.join(base, name))[0]] = os.path.join(base, name)
# Remove stale episode NFO files whose corresponding video no longer exists.
for base, _, files in os.walk(root):
    for name in files:
        if name.startswith("._") or name.lower() == "tvshow.nfo" or not name.lower().endswith(".nfo"):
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
        if name.startswith("._") or not name.endswith(".info.json"):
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
            season_number = info.get("season_number")
            episode_number = info.get("episode_number")
            if season_number is None or episode_number is None:
                numbered = re.search(r"\bS(\d{1,2})E(\d{1,3})\b", os.path.basename(stem), re.I)
                if numbered:
                    season_number = int(numbered.group(1))
                    episode_number = int(numbered.group(2))
            add(nfo, "season", season_number)
            add(nfo, "episode", episode_number)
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
reorganise_existing() {
  load_config
  failures=0
  for ((i=0;i<${#URLS[@]};i++)); do
    folderopt="${FOLDERS[$i]}"
    meta="$LOGDIR/playlist-$i.json"
    if [ ! -f "$meta" ]; then
      playlist_json "${URLS[$i]}" "$meta" || { say "ERROR: could not read playlist metadata for existing-folder organisation."; failures=$((failures+1)); continue; }
    fi
    title="$(title_from_json "$meta")"
    if [ "$folderopt" = auto ]; then folder="$(safe_name "$title")"; else folder="$(safe_name "$folderopt")"; fi
    target="$MEDIA/$folder"
    if [ ! -d "$target" ]; then say "Existing folder not found; skipped: $target"; continue; fi
    say "Reorganising existing files (no downloads): $target"
    organise_jellyfin "$target" "$folder" >>"$LOG" 2>&1 || { say "WARNING: episode organisation had an issue: $target"; failures=$((failures+1)); }
    write_nfo_files "$target" "$meta" "$folder" >>"$LOG" 2>&1 || { say "WARNING: NFO generation had an issue: $target"; failures=$((failures+1)); }
    say "Reorganisation completed: $target"
  done
  say "Existing-folder reorganisation finished. Issues: $failures"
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
    reorganise=$((${#URLS[@]}+2)); echo "$reorganise) Reorganise existing folders (no downloads)"
    edit=$((${#URLS[@]}+3)); echo "$edit) Edit playlist configuration"; echo "$((edit+1))) Update yt-dlp"; echo "$((edit+2))) Exit"
    read -r -p "Choose: " choice
    case "$choice" in
      1) failures=0; for ((i=0;i<${#URLS[@]};i++)); do sync_one "$i" || failures=$((failures+1)); done; echo "Finished. Failed playlists: $failures";;
      *) if [ "$choice" -ge 2 ] 2>/dev/null && [ "$choice" -le $((${#URLS[@]}+1)) ] 2>/dev/null; then sync_one "$((choice-2))"
         elif [ "$choice" -eq "$reorganise" ] 2>/dev/null; then reorganise_existing
         elif [ "$choice" -eq "$edit" ] 2>/dev/null; then open -t "$CONFIG"
         elif [ "$choice" -eq $((edit+1)) ] 2>/dev/null; then update_ytdlp
         elif [ "$choice" -eq $((edit+2)) ] 2>/dev/null; then break
         else echo "Invalid choice."; fi;;
    esac
  done
}
main "$@"
