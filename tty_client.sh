#!/usr/bin/env bash
#
# bashed tty - a custom TTY client for Hacker News, written in bash.
#
# The "Custom client" challenge from Bashed: build a TTY client for an
# existing web application. This one talks to news.ycombinator.com through
# its public JSON API and draws the whole UI with ANSI escape codes:
# alternate screen, raw keyboard input, truecolor panels, no dependencies
# beyond curl, awk, sed and stty.
#
#   ./tty_client.sh          # top stories
#   ./tty_client.sh new      # newest
#   ./tty_client.sh best     # best
#   ./tty_client.sh search QUERY
#   ./tty_client.sh google QUERY
#
# Keys
#   j / k / arrows   move, scroll
#   enter            open a story and its comments
#   o                open the story in your browser
#   s                Google-search the selected title
#   S                search Hacker News full text
#   m                load 30 more stories or results
#   tab              next feed      1 / 2 / 3   jump to a feed
#   g / G            jump to start / end
#   r                reload
#   ?                help
#   q                back / quit
#
# Needs: bash 3.2+, curl, awk, sed, fold, stty; jq for Hacker News search.
# Core rendering has no other dependencies (macOS and Linux both work).

set -o pipefail

# Make ${#str} and ${str:0:n} count characters instead of bytes, so titles with
# accents or curly quotes still line up inside the frame.
for _loc in en_US.UTF-8 UTF-8 C.UTF-8; do
  if locale -a 2>/dev/null | grep -qx "$_loc"; then export LC_ALL=$_loc; break; fi
done
unset _loc

API="https://hacker-news.firebaseio.com/v0"
FEEDS="top new best"
FEED_LIST=(top new best)
STORY_LIMIT=60
BATCH=30
WORKERS=30
COMMENT_LIMIT=150
COMMENT_DEPTH=3
UA="bashed-tty/1.0 (Hack Club Bashed custom client)"

# bash 3.2 (the macOS default) only accepts whole-second read timeouts.
if (( BASH_VERSINFO[0] > 3 )); then
  TICK=0.2
  ESC_TICK=0.05
else
  TICK=1
  ESC_TICK=1
fi

# ------------------------------------------------------------------ colours --
R=$'\e[0m'
B=$'\e[1m'

FG_INK=$'\e[38;2;238;242;250m'
FG_DIM=$'\e[38;2;154;163;187m'
FG_FAINT=$'\e[38;2;108;118;144m'
FG_PRI=$'\e[38;2;97;210;255m'
FG_MINT=$'\e[38;2;151;244;233m'
FG_YEL=$'\e[38;2;255;210;54m'
FG_DARK=$'\e[38;2;27;29;34m'

BG_MAIN=$'\e[48;2;43;46;56m'   # #2b2e38
BG_PANEL=$'\e[48;2;62;69;91m'  # #3e455b
BG_FRAME=$'\e[48;2;27;29;34m'  # #1b1d22
BG_PRI=$'\e[48;2;97;210;255m'

# ------------------------------------------------------- json -> key/value --
# Hacker News items are flat objects (plus an array of numeric `kids`), so a
# single pass scanner is enough: it prints "key<TAB>value" for every scalar.
JSON2TSV=$(cat <<'AWK'
BEGIN { RS = "\001" }
{
  s = $0
  n = length(s)
  i = 1
  key = ""
  while (i <= n) {
    c = substr(s, i, 1)

    if (c == "\"") {                       # string or key
      i++
      val = ""
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == "\\") {
          e = substr(s, i + 1, 1)
          if (e == "u") { i += 6; continue }
          if (e == "n" || e == "t" || e == "r") { val = val " "; i += 2; continue }
          val = val e
          i += 2
          continue
        }
        if (c == "\"") { i++; break }
        val = val c
        i++
      }
      j = i
      while (j <= n && substr(s, j, 1) ~ /[ \t\r\n]/) j++
      if (substr(s, j, 1) == ":") { key = val; i = j + 1 }
      else if (key != "") { emit(key, val); key = "" }
      continue
    }

    if (c == "[") {                        # array of numbers
      i++
      list = ""
      while (i <= n && substr(s, i, 1) != "]") {
        c = substr(s, i, 1)
        if (c ~ /[0-9]/) {
          num = ""
          while (i <= n && substr(s, i, 1) ~ /[0-9]/) { num = num substr(s, i, 1); i++ }
          list = list (list == "" ? "" : ",") num
          continue
        }
        i++
      }
      i++
      if (key != "") { emit(key, list); key = "" }
      continue
    }

    if (c ~ /[-0-9]/) {                     # number
      num = ""
      while (i <= n && substr(s, i, 1) ~ /[-0-9.]/) { num = num substr(s, i, 1); i++ }
      if (key != "") { emit(key, num); key = "" }
      continue
    }

    i++
  }
}
function emit(k, v) { gsub(/[\t\r\n]/, " ", v); printf "%s\t%s\n", k, v }
AWK
)

# --------------------------------------------------------------- text bits --
decode_stdin() {
  sed -e 's/&quot;/"/g' -e "s/&#x27;/'/g" -e "s/&#39;/'/g" \
      -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g'
}

decode() { printf '%s' "$1" | decode_stdin; }

strip_html() {
  printf '%s' "$1" | sed -e 's/<[^>]*>/ /g' | decode_stdin | tr -s ' '
}

trunc_set() { # $1 output variable, $2 text, $3 max width
  local __out=$1 __t=$2 __n=$3
  if (( __n <= 0 )); then printf -v "$__out" '%s' ''; return; fi
  if (( ${#__t} <= __n )); then printf -v "$__out" '%s' "$__t"; return; fi
  if (( __n < 3 )); then
    printf -v "$__out" '%s' "${__t:0:__n}"
  else
    local __keep=$(( __n - 3 ))
    printf -v "$__out" '%s' "${__t:0:__keep}..."
  fi
}

space_set() { printf -v "$1" '%*s' "$2" ''; }

urlencode() { # percent-encode one query string, byte-for-byte
  local LC_ALL=C
  local string=$1 i c hex
  local encoded=""
  for (( i=0; i < ${#string}; i++ )); do
    c=${string:i:1}
    case $c in
      [a-zA-Z0-9.~_-]) encoded+="$c" ;;
      *)
        printf -v hex '%02X' "'$c"
        hex=${hex: -2}   # Bash prints signed bytes as FFFFFFFFFFFFFFxx.
        encoded+="%$hex"
        ;;
    esac
  done
  printf '%s' "$encoded"
}

domain() {
  local u=$1
  [[ -z $u ]] && { printf ''; return; }
  u=${u#*://}; u=${u%%/*}; u=${u#www.}
  printf '%s' "$u"
}

ago_set() { # $1 output variable, $2 timestamp
  local __out=$1 __t=$2 __now __delta
  if (( __t > 0 )) 2>/dev/null; then :; else printf -v "$__out" '%s' '?'; return; fi
  __now=${NOW:-$(date +%s)}
  __delta=$(( __now - __t ))
  if (( __delta < 60 )); then printf -v "$__out" '%s' 'now'; return; fi
  if (( __delta < 3600 )); then printf -v "$__out" '%dm ago' $(( __delta / 60 )); return; fi
  if (( __delta < 86400 )); then printf -v "$__out" '%dh ago' $(( __delta / 3600 )); return; fi
  printf -v "$__out" '%dd ago' $(( __delta / 86400 ))
}

ago() {
  local __value
  ago_set __value "$1"
  printf '%s' "$__value"
}

# ------------------------------------------------------------------ state ----
FEED=top
SOURCE=feed
SEARCH_QUERY=""
MORE_COUNT=30
CURSOR=0
SCROLL=0
VIEW=list
STATUS=""
BUSY=0
SPIN=0
SHOW_HELP=0
DSCROLL=0
COLS=80
ROWS=24
BODY_H=20
ROW=1
DETAIL_W=0
FRAME_LINES=()

S_TITLE=(); S_BY=(); S_SCORE=(); S_TIME=(); S_URL=(); S_KIDS=(); S_DOM=(); S_CMT=(); S_ID=()

D_DEPTH=(); D_BY=(); D_TEXT=()
DETAIL_KIND=(); DETAIL_TEXT=()

CACHE=""
ORIG_STTY=""

# --------------------------------------------------------------- terminal ---
cleanup() {
  [[ -n $ORIG_STTY ]] && stty "$ORIG_STTY" 2>/dev/null
  printf '\e[0m\e[?25h\e[?1049l'
  [[ -n $CACHE && -d $CACHE ]] && rm -rf "$CACHE"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

setup_term() {
  CACHE=$(mktemp -d "${TMPDIR:-/tmp}/bashed-tty.XXXXXX") || exit 1
  ORIG_STTY=$(stty -g 2>/dev/null)
  # -icrnl keeps enter as \r (read would otherwise eat a \n as its delimiter),
  # -ixon stops ctrl-s from freezing the client mid-frame.
  stty -echo -icanon -icrnl -ixon min 1 time 0 2>/dev/null || {
    printf 'bashed tty needs a real terminal\n' >&2
    exit 1
  }
  printf '\e[?1049h\e[?25l\e[2J'
  FRAME_LINES=()
}

read_size() {
  local size
  # Querying stty forks a process. Re-check size periodically rather than once
  # per keypress; resize still updates within a few frames.
  if (( SPIN % 10 == 0 )); then
    size=$(stty size 2>/dev/null) || size="24 80"
    ROWS=${size% *}
    COLS=${size#* }
  fi
  (( ROWS < 12 )) && ROWS=12
  (( COLS < 40 )) && COLS=40
  BODY_H=$(( ROWS - 4 ))
}

read_key() { # sets KEY
  KEY=""
  if ! IFS= read -rsn1 -t "$TICK" KEY; then
    KEY=""            # timeout: nothing was typed
    return
  fi
  # read eats CR and LF without storing them, so a successful read that still
  # left KEY empty is the enter key.
  if [[ -z $KEY ]]; then
    KEY=enter
    return
  fi
  case $KEY in
    $'\t') KEY=tab ;;
    $'\x7f'|$'\b') KEY=back ;;
  esac
  if [[ $KEY == $'\e' ]]; then
    local seq=""
    IFS= read -rsn2 -t "$ESC_TICK" seq || seq=""
    case $seq in
      '[A') KEY=up ;;
      '[B') KEY=down ;;
      '[C') KEY=right ;;
      '[D') KEY=left ;;
      '')   KEY=esc ;;
      *)    KEY="" ;;
    esac
  fi
}

# -------------------------------------------------------------- line build --
lb_reset() { L=""; LW=0; }
lb_add() { L+="$1$2"; LW=$(( LW + ${#2} )); }
lb_pad() { # $1 = background colour
  local padding
  if (( LW < COLS )); then
    space_set padding $(( COLS - LW ))
    L+="$R$1$padding"
  fi
  L+="$R"
}
emit_row() {
  local previous=${FRAME_LINES[ROW-1]:-}
  if [[ $previous != "$L" ]]; then
    printf '\e[%d;1H%s' "$ROW" "$L"
    FRAME_LINES[ROW-1]="$L"
  fi
  ROW=$(( ROW + 1 ))
}
row_blank() { # $1 = background
  local padding
  lb_reset
  space_set padding "$COLS"
  lb_add "$1" "$padding"
  L+="$R"
  emit_row
}

# --------------------------------------------------------------- fetching ---
fetch_one() { # url outfile
  curl -fsS --max-time 15 -A "$UA" "$1" -o "$2" 2>/dev/null
}

fetch_many() { # ids...
  local pending=() id
  for id in "$@"; do
    [[ -s $CACHE/item_$id.json ]] || pending+=("$id")
  done
  (( ${#pending[@]} == 0 )) && return 0
  printf '%s\n' "${pending[@]}" |
    xargs -P "$WORKERS" -I@ curl -fsS --max-time 15 -A "$UA" "$API/item/@.json" \
      -o "$CACHE/item_@.json" 2>/dev/null
  return 0
}

parse_item() { # $1 = json file, sets J_*
  J_id=""; J_title=""; J_by=""; J_score=""; J_time=""
  J_url=""; J_kids=""; J_type=""; J_text=""; J_descendants=""
  local k v
  while IFS=$'\t' read -r k v; do
    case $k in
      id|title|by|score|time|url|kids|type|text|descendants)
        printf -v "J_$k" '%s' "$v" ;;
    esac
  done < <(awk "$JSON2TSV" "$1" 2>/dev/null)
}

count_kids() {
  [[ -z $1 ]] && { printf '0'; return; }
  printf '%s' "$1" | tr ',' '\n' | grep -c .
}

add_story() {
  S_ID+=("$J_id")
  S_TITLE+=("$(decode "$J_title")")
  S_BY+=("${J_by:-?}")
  S_SCORE+=("${J_score:-0}")
  S_TIME+=("${J_time:-0}")
  S_URL+=("$J_url")
  S_KIDS+=("$J_kids")
  S_DOM+=("$(domain "$J_url")")
  S_CMT+=("$(count_kids "$J_kids")")
}

reset_stories() {
  S_TITLE=(); S_BY=(); S_SCORE=(); S_TIME=(); S_URL=()
  S_KIDS=(); S_DOM=(); S_CMT=(); S_ID=()
}

load_feed() {
  local feed=$1 ids=() id list=() i=0
  SOURCE=feed
  STATUS="loading /$feed ..."
  BUSY=1
  draw

  if ! fetch_one "$API/${feed}stories.json" "$CACHE/feed_$feed.json"; then
    BUSY=0
    STATUS="could not reach Hacker News - press r to retry"
    draw
    return
  fi

  while IFS= read -r id; do
    [[ $id =~ ^[0-9]+$ ]] && ids+=("$id")
  done < <(tr -d '[]' < "$CACHE/feed_$feed.json" | tr ',' '\n')
  ids=("${ids[@]:0:STORY_LIMIT}")
  [[ $feed == "$FEED" ]] && { CURSOR=0; SCROLL=0; }
  reset_stories

  while (( i < ${#ids[@]} )); do
    fetch_many "${ids[@]:i:BATCH}"
    for id in "${ids[@]:i:BATCH}"; do
      [[ -s $CACHE/item_$id.json ]] || continue
      parse_item "$CACHE/item_$id.json"
      [[ $J_type == story ]] || continue
      add_story
    done
    i=$(( i + BATCH ))
    (( ${#S_TITLE[@]} > CURSOR )) || CURSOR=$(( ${#S_TITLE[@]} - 1 ))
    (( CURSOR < 0 )) && CURSOR=0
    STATUS="${#S_TITLE[@]} stories"
    draw
  done

  BUSY=0
  STATUS="${#S_TITLE[@]} stories"
  draw
}

load_search() { # $1 = Hacker News full-text query
  local query="$1" ids=() id i=0
  local search_file="$CACHE/search_query.json"
  local search_url
  local limit=${STORY_LIMIT:-60}

  [[ -n $query ]] || { STATUS="empty search"; return 1; }
  if ! command -v jq >/dev/null 2>&1; then
    STATUS="Hacker News search needs jq"
    draw
    return 1
  fi

  SOURCE=search
  SEARCH_QUERY=$query
  STATUS="searching: $query ..."
  BUSY=1
  CURSOR=0
  SCROLL=0
  draw

  search_url="https://hn.algolia.com/api/v1/search?query=$(urlencode "$query")&tags=story&hitsPerPage=$limit"
  if ! fetch_one "$search_url" "$search_file"; then
    BUSY=0
    STATUS="could not reach Hacker News search - press r to retry"
    draw
    return 1
  fi

  while IFS= read -r id; do
    [[ $id =~ ^[0-9]+$ ]] && ids+=("$id")
  done < <(jq -r '.hits[].objectID // empty' "$search_file" 2>/dev/null)
  ids=("${ids[@]:0:limit}")
  reset_stories

  while (( i < ${#ids[@]} )); do
    fetch_many "${ids[@]:i:BATCH}"
    for id in "${ids[@]:i:BATCH}"; do
      [[ -s $CACHE/item_$id.json ]] || continue
      parse_item "$CACHE/item_$id.json"
      [[ -n $J_title || -n $J_by ]] || continue
      add_story
    done
    i=$(( i + BATCH ))
    STATUS="${#S_TITLE[@]} search results"
    draw
  done

  BUSY=0
  if (( ${#S_TITLE[@]} == 0 )); then STATUS="no search results"; else STATUS="${#S_TITLE[@]} search results"; fi
  draw
  return 0
}

prefetch_thread() { # ids... - pull every level in one parallel round first
  local level=("$@") next=() id kids depth=0
  while (( depth < COMMENT_DEPTH )); do
    (( ${#level[@]} == 0 )) && break
    fetch_many "${level[@]:0:300}"
    next=()
    for id in "${level[@]}"; do
      [[ -s $CACHE/item_$id.json ]] || continue
      parse_item "$CACHE/item_$id.json"
      [[ -n $J_kids ]] || continue
      kids=()
      IFS=',' read -r -a kids <<< "$J_kids"
      next+=("${kids[@]}")
    done
    level=("${next[@]}")
    depth=$(( depth + 1 ))
  done
}

walk() { # depth ids... - renders depth first, straight from the cache
  local depth=$1
  shift
  (( depth > COMMENT_DEPTH )) && return 0
  (( ${#D_TEXT[@]} >= COMMENT_LIMIT )) && return 0
  local id kids
  for id in "$@"; do
    (( ${#D_TEXT[@]} >= COMMENT_LIMIT )) && return 0
    [[ -s $CACHE/item_$id.json ]] || continue
    parse_item "$CACHE/item_$id.json"
    [[ -z $J_text && -z $J_by ]] && continue
    D_DEPTH+=("$depth")
    D_BY+=("${J_by:-?}")
    D_TEXT+=("$(strip_html "$J_text")")
    if [[ -n $J_kids ]]; then
      kids=()
      IFS=',' read -r -a kids <<< "$J_kids"
      walk $(( depth + 1 )) "${kids[@]}"
    fi
  done
}

load_comments() {
  D_DEPTH=(); D_BY=(); D_TEXT=()
  DETAIL_KIND=(); DETAIL_TEXT=(); DETAIL_W=0
  DSCROLL=0
  BUSY=1
  STATUS="loading comments ..."
  draw

  local kids=()
  if [[ -n ${S_KIDS[CURSOR]} ]]; then
    IFS=',' read -r -a kids <<< "${S_KIDS[CURSOR]}"
    prefetch_thread "${kids[@]}"
    walk 0 "${kids[@]}"
  fi

  BUSY=0
  STATUS="${#D_TEXT[@]} comments"
}

# ---------------------------------------------------------------- drawing ---
draw_header() {
  local f st room
  lb_reset
  lb_add "$BG_FRAME$FG_MINT$B" " bashed"
  lb_add "$BG_FRAME$FG_PRI$B" " tty "
  lb_add "$BG_FRAME$FG_FAINT" "|"
  for f in $FEEDS; do
    if [[ $f == "$FEED" ]]; then
      lb_add "$BG_FRAME$BG_PRI$FG_DARK$B" " $f "
    else
      lb_add "$BG_FRAME$FG_DIM" " $f "
    fi
  done

  st=$STATUS
  if (( BUSY )); then
    local frames='|/-\'
    st="${frames:SPIN:1} $st"
  fi
  room=$(( COLS - LW - 1 ))
  if (( room > 0 )); then
    local padding
    trunc_set st "$st" "$room"
    space_set padding $(( room - ${#st} ))
    lb_add "$BG_FRAME" "$padding"
    lb_add "$BG_FRAME$FG_DIM" "$st"
  fi
  lb_add "$BG_FRAME" " "
  emit_row
}

draw_rule() {
  local rule
  lb_reset
  space_set rule "$COLS"
  rule=${rule// /-}
  lb_add "$BG_FRAME$FG_FAINT" "$rule"
  emit_row
}

draw_footer() {
  local k
  lb_reset
  lb_add "$BG_FRAME" " "
  if [[ $VIEW == detail ]]; then
    local pairs=("j/k:scroll" "o:browser" "s:google" "esc:back" "q:back")
  elif (( SHOW_HELP )); then
    local pairs=("any key:close")
  else
    local pairs=("j/k:move" "enter:open" "o:browser" "s:google" "S:search" "m:more" "tab:feed" "r:reload" "?:help" "q:quit")
  fi
  for k in "${pairs[@]}"; do
    lb_add "$BG_FRAME$FG_PRI$B" "${k%%:*}"
    lb_add "$BG_FRAME$FG_DIM" " ${k#*:} "
  done
  lb_pad "$BG_FRAME"
  emit_row
}

draw_list() {
  local count=${#S_TITLE[@]} visible i shown ground rank title dom maxw head meta mark age
  visible=$(( BODY_H / 2 ))
  (( visible < 1 )) && visible=1

  (( CURSOR < SCROLL )) && SCROLL=$CURSOR
  (( CURSOR >= SCROLL + visible )) && SCROLL=$(( CURSOR - visible + 1 ))

  if (( count == 0 )); then
    lb_reset
    lb_add "$BG_MAIN$FG_FAINT" "  ${STATUS:-nothing here - press r to reload}"
    lb_pad "$BG_MAIN"
    emit_row
    while (( ROW < ROWS - 1 )); do row_blank "$BG_MAIN"; done
    return
  fi

  shown=0
  while (( shown < visible )); do
    i=$(( SCROLL + shown ))
    (( i < count )) || break

    ground=$BG_MAIN
    mark=" "
    rank=$FG_FAINT
    if (( i == CURSOR )); then
      ground=$BG_PANEL
      mark=">"
      rank=$FG_YEL
    fi

    head=$(printf '%3d ' $(( i + 1 )))
    dom=${S_DOM[i]}
    maxw=$(( COLS - ${#head} - 2 ))
    (( ${#dom} > 0 )) && maxw=$(( maxw - ${#dom} - 2 ))
    trunc_set title "${S_TITLE[i]}" "$maxw"

    lb_reset
    lb_add "$ground$rank" "$head"
    lb_add "$ground$FG_PRI" "$mark"
    if (( i == CURSOR )); then
      lb_add "$ground$FG_INK$B" " $title"
    else
      lb_add "$ground$FG_INK" " $title"
    fi
    [[ -n $dom ]] && lb_add "$ground$FG_DIM" "  $dom"
    lb_pad "$ground"
    emit_row

    ago_set age "${S_TIME[i]}"
    meta="     ${S_SCORE[i]} pts | ${S_BY[i]} | $age | ${S_CMT[i]} comments"
    lb_reset
    trunc_set meta "$meta" "$COLS"
    lb_add "$ground$FG_DIM" "$meta"
    lb_pad "$ground"
    emit_row

    shown=$(( shown + 1 ))
  done

  while (( ROW < ROWS - 1 )); do row_blank "$BG_MAIN"; done
}

build_detail() {
  DETAIL_KIND=(); DETAIL_TEXT=()
  local i=${CURSOR} title url meta age
  title=${S_TITLE[i]}
  url=${S_URL[i]}
  [[ -z $url ]] && url="https://news.ycombinator.com/item?id=${S_ID[i]}"
  ago_set age "${S_TIME[i]}"
  meta="${S_SCORE[i]} pts | ${S_BY[i]} | $age | ${S_CMT[i]} comments"

  local truncated
  trunc_set truncated "$title" $(( COLS - 1 )); DETAIL_KIND+=("title"); DETAIL_TEXT+=("$truncated")
  trunc_set truncated "$meta" $(( COLS - 1 ));  DETAIL_KIND+=("meta");  DETAIL_TEXT+=("$truncated")
  trunc_set truncated "$url" $(( COLS - 1 ));   DETAIL_KIND+=("url");   DETAIL_TEXT+=("$truncated")
  DETAIL_KIND+=("blank"); DETAIL_TEXT+=("")

  if (( ${#D_TEXT[@]} == 0 )); then
    DETAIL_KIND+=("note")
    if (( BUSY )); then
      DETAIL_TEXT+=("  fetching comments ...")
    else
      DETAIL_TEXT+=("  no comments yet")
    fi
    DETAIL_W=$COLS
    return
  fi

  local n=0 depth prefix w wrapped line first
  while (( n < ${#D_TEXT[@]} )); do
    depth=${D_DEPTH[n]}
    space_set prefix $(( depth * 2 + 2 ))
    w=$(( COLS - ${#prefix} - 1 ))
    (( w < 20 )) && w=20
    wrapped=$(printf '%s' "${D_TEXT[n]}" | fold -s -w "$w")
    first=1
    while IFS= read -r line; do
      DETAIL_KIND+=("c$depth")
      if (( first )); then
        DETAIL_TEXT+=("${prefix}* $line")
        first=0
      else
        DETAIL_TEXT+=("${prefix}  $line")
      fi
    done <<< "$wrapped"
    n=$(( n + 1 ))
  done
  DETAIL_W=$COLS
}

draw_detail() {
  local total n line kind style maxscroll
  if (( DETAIL_W != COLS )); then build_detail; fi
  total=${#DETAIL_TEXT[@]}
  maxscroll=$(( total - BODY_H ))
  (( maxscroll < 0 )) && maxscroll=0
  (( DSCROLL > maxscroll )) && DSCROLL=$maxscroll
  (( DSCROLL < 0 )) && DSCROLL=0

  n=0
  while (( n < BODY_H )); do
    local idx=$(( DSCROLL + n ))
    if (( idx >= total )); then
      row_blank "$BG_MAIN"
      n=$(( n + 1 ))
      continue
    fi
    kind=${DETAIL_KIND[idx]}
    trunc_set line "${DETAIL_TEXT[idx]}" "$COLS"
    lb_reset
    case $kind in
      title) lb_add "$BG_FRAME$FG_MINT$B" " $line" ;;
      meta)  lb_add "$BG_FRAME$FG_DIM" " $line" ;;
      url)   lb_add "$BG_FRAME$FG_PRI" " $line" ;;
      note)  lb_add "$BG_MAIN$FG_FAINT" "$line" ;;
      blank) : ;;
      *)     lb_add "$BG_MAIN$FG_DIM" "$line" ;;
    esac
    lb_pad "$BG_MAIN"
    emit_row
    n=$(( n + 1 ))
  done
}

draw_help() {
  local rows=(
    "j / k, arrows|move or scroll"
    "enter|open story and comments"
    "o|open the story in your browser"
    "s|Google-search the selected title"
    "S|search Hacker News full text"
    "m|load 30 more stories or results"
    "tab, 1 2 3|switch between top / new / best"
    "g / G|jump to start or end"
    "r|reload the current feed or results"
    "esc|back to the list"
    "q|back, or quit from the list"
  )
  local entry key label

  lb_reset
  lb_add "$BG_FRAME$FG_MINT$B" " bashed tty "
  lb_add "$BG_FRAME$FG_DIM" "keys"
  lb_pad "$BG_FRAME"
  emit_row
  row_blank "$BG_MAIN"

  for entry in "${rows[@]}"; do
    key=${entry%%|*}
    label=${entry#*|}
    lb_reset
    lb_add "$BG_MAIN$FG_PRI$B" "  $(printf '%-16s' "$key")"
    lb_add "$BG_MAIN$FG_DIM" "$label"
    lb_pad "$BG_MAIN"
    emit_row
  done

  row_blank "$BG_MAIN"
  lb_reset
  lb_add "$BG_MAIN$FG_FAINT" "  press any key to go back"
  lb_pad "$BG_MAIN"
  emit_row

  while (( ROW < ROWS - 1 )); do row_blank "$BG_MAIN"; done
}

draw() {
  read_size
  ROW=1
  NOW=$(date +%s)
  draw_header
  draw_rule
  if (( SHOW_HELP )); then
    draw_help
  elif [[ $VIEW == detail ]]; then
    draw_detail
  else
    draw_list
  fi
  draw_rule
  draw_footer
  SPIN=$(( (SPIN + 1) % 4 ))
}

# ------------------------------------------------------------------ input ---
story_url() {
  local i=$CURSOR
  if [[ -n ${S_URL[i]} ]]; then
    printf '%s' "${S_URL[i]}"
  else
    printf 'https://news.ycombinator.com/item?id=%s' "${S_ID[i]}"
  fi
}

open_url() { # $1 = absolute URL
  local url="$1"
  if command -v open >/dev/null 2>&1; then
    if open "$url" >/dev/null 2>&1; then return 0; fi
  elif command -v xdg-open >/dev/null 2>&1; then
    if xdg-open "$url" >/dev/null 2>&1; then return 0; fi
  fi
  return 1
}

open_browser() {
  local url
  url=$(story_url)
  if open_url "$url"; then STATUS="opened in browser"; else STATUS="could not open browser; URL: $url"; fi
}

google_url() { # $1 = query
  printf 'https://www.google.com/search?q=%s' "$(urlencode "$1")"
}

open_google_search() { # $1 = query
  local query="$1" url
  if [[ -z $query ]]; then STATUS="nothing to search for"; return; fi
  url=$(google_url "$query")
  if open_url "$url"; then STATUS="opened Google search"; else STATUS="could not open browser; URL: $url"; fi
}

search_prompt() {
  local query=""
  stty echo icanon 2>/dev/null
  printf '\e[?25h\e[%d;1H\e[2K' "$ROWS"
  read -r -p "Search Hacker News: " query || query=""
  stty -echo -icanon 2>/dev/null
  printf '\e[?25l\e[2K'
  FRAME_LINES=()
  if [[ -n $query ]]; then load_search "$query"; fi
}

more_stories() {
  local preserve_cursor=$CURSOR preserve_scroll=$SCROLL
  STORY_LIMIT=$(( STORY_LIMIT + MORE_COUNT ))
  if [[ $SOURCE == search ]]; then
    local query="$SEARCH_QUERY"
    rm -f "$CACHE/search_query.json"
    load_search "$query"
  else
    load_feed "$FEED"
  fi
  CURSOR=$preserve_cursor
  SCROLL=$preserve_scroll
  if (( CURSOR >= ${#S_TITLE[@]} )); then CURSOR=$(( ${#S_TITLE[@]} - 1 )); fi
  if (( CURSOR < 0 )); then CURSOR=0; fi
}

switch_feed() { # $1 = +1 / -1 around the feed ring
  local cur=0 n=0 f
  for f in "${FEED_LIST[@]}"; do
    [[ $f == "$FEED" ]] && cur=$n
    n=$(( n + 1 ))
  done
  n=$(( (cur + $1 + ${#FEED_LIST[@]}) % ${#FEED_LIST[@]} ))
  FEED=${FEED_LIST[n]}
  CURSOR=0
  SCROLL=0
  load_feed "$FEED"
}

go_feed() { # $1 = absolute feed name
  if [[ $1 == "$FEED" && $SOURCE == feed ]]; then return; fi
  FEED=$1
  CURSOR=0
  SCROLL=0
  load_feed "$FEED"
}

handle() {
  local key=$1 count=${#S_TITLE[@]}
  case $key in
    ''|unknown) return ;;
  esac

  if [[ $key == quit ]]; then
    CLEAN_EXIT=1
    exit 0
  fi

  if (( SHOW_HELP )); then
    SHOW_HELP=0
    return
  fi

  if [[ $VIEW == detail ]]; then
    case $key in
      q|esc|left)
        VIEW=list
        D_DEPTH=(); D_BY=(); D_TEXT=()
        DETAIL_KIND=(); DETAIL_TEXT=(); DETAIL_W=0
        ;;
      j|down) DSCROLL=$(( DSCROLL + 1 )) ;;
      k|up)   DSCROLL=$(( DSCROLL - 1 )) ;;
      g)      DSCROLL=0 ;;
      G)      DSCROLL=999999 ;;
      o)      open_browser ;;
      s)      open_google_search "${S_TITLE[CURSOR]}" ;;
      r)      load_comments ;;
    esac
    return
  fi

  case $key in
    j|down) (( CURSOR < count - 1 )) && CURSOR=$(( CURSOR + 1 )) ;;
    k|up)   (( CURSOR > 0 )) && CURSOR=$(( CURSOR - 1 )) ;;
    g)      CURSOR=0 ;;
    G)      CURSOR=$(( count - 1 )); (( CURSOR < 0 )) && CURSOR=0 ;;
    enter|right)
      if (( count > 0 )); then
        VIEW=detail
        load_comments
        build_detail
      fi
      ;;
    o)      open_browser ;;
    s)
      if (( count > 0 )); then open_google_search "${S_TITLE[CURSOR]}"; fi
      ;;
    S)      search_prompt ;;
    m)      more_stories ;;
    r)
      if [[ $SOURCE == search ]]; then load_search "$SEARCH_QUERY"; else load_feed "$FEED"; fi
      ;;
    '?')    SHOW_HELP=1 ;;
    tab)    switch_feed 1 ;;
    backtab) switch_feed -1 ;;
    1)      go_feed top ;;
    2)      go_feed new ;;
    3)      go_feed best ;;
    q)      exit 0 ;;
  esac
}

search_cli() { # $1 = query
  local query="$1" i=0
  local count

  [[ -n $query ]] || { printf 'Search query is required.\n' >&2; return 2; }
  command -v curl >/dev/null 2>&1 || { printf 'bashed tty needs curl\n' >&2; return 1; }
  command -v jq >/dev/null 2>&1 || { printf 'Hacker News search needs jq\n' >&2; return 1; }

  CACHE=$(mktemp -d "${TMPDIR:-/tmp}/bashed-tty.XXXXXX") || return 1
  trap - EXIT
  trap 'exit 130' INT TERM
  draw() { :; }  # load_search reports progress; CLI prints final results

  SOURCE=search
  SEARCH_QUERY=$query
  CURSOR=0
  SCROLL=0
  BUSY=0
  STATUS=""
  STORY_LIMIT=${STORY_LIMIT:-60}
  if ! load_search "$query"; then
    printf '%s\n' "${STATUS:-Search failed}" >&2
    rm -rf "$CACHE"
    return 1
  fi

  count=${#S_TITLE[@]}
  if (( count == 0 )); then
    printf 'No search results.\n'
  else
    while (( i < count )); do
      printf '%d. %s\n' $(( i + 1 )) "${S_TITLE[i]}"
      [[ -n ${S_URL[i]} ]] && printf '   %s\n' "${S_URL[i]}"
      printf '   %s pts | %s | %s comments\n' "${S_SCORE[i]}" "${S_BY[i]}" "${S_CMT[i]}"
      i=$(( i + 1 ))
    done
  fi

  rm -rf "$CACHE"
  return 0
}

google_cli() { # $1 = query
  local query="$1" url
  [[ -n $query ]] || { printf 'Search query is required.\n' >&2; return 2; }
  url=$(google_url "$query")
  open_url "$url"
  printf '%s\n' "$url"
}

# -------------------------------------------------------------------- main --
usage() {
  cat <<'EOF'
bashed tty - a terminal client for Hacker News

usage:
  ./tty_client.sh [top|new|best]   Full-screen feed
  ./tty_client.sh search QUERY     Search Hacker News full text
  ./tty_client.sh google QUERY     Open Google search in your browser

keys:
  j/k move · enter open · o browser · s Google · S search · m more
  tab feed · r reload · ? help · q quit
EOF
}

main() {
  local arg=${1:-top}
  case $arg in
    -h|--help|help) usage; exit 0 ;;
    top|new|best) FEED=$arg ;;
    search)
      shift
      if [ "$#" -eq 0 ]; then printf 'Search query is required.\n' >&2; usage >&2; exit 2; fi
      search_cli "$*"
      exit $?
      ;;
    google)
      shift
      if [ "$#" -eq 0 ]; then printf 'Search query is required.\n' >&2; usage >&2; exit 2; fi
      google_cli "$*"
      exit $?
      ;;
    *) printf 'unknown feed: %s\n\n' "$arg" >&2; usage >&2; exit 2 ;;
  esac

  [[ -t 0 && -t 1 ]] || { printf 'bashed tty needs a real terminal\n' >&2; exit 1; }
  command -v curl >/dev/null 2>&1 || { printf 'bashed tty needs curl\n' >&2; exit 1; }

  setup_term
  load_feed "$FEED"

  draw
  while :; do
    read_key
    if [[ -n $KEY ]]; then
      handle "$KEY"
      draw
    fi
  done
}

main "$@"
