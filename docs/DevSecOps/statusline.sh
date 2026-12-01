#!/usr/bin/env bash
# Status line: dir | git | worktree | context bar | session stats | model | 5h/7d limits | clock
# Reads the session JSON on stdin; prints one line. The context bar autosizes to the
# terminal width (max 50 cells).

input=$(cat)

US=$'\x1f'
IFS="$US" read -r cwd git_wt sess_wt used size tokens model effort \
  sid lines_add lines_del cost dur_ms rl_5h rl_7d cols r5_reset r7_reset < <(
  jq -r '[
    (.workspace.current_dir // .cwd // ""),
    (.workspace.git_worktree // ""),
    (.worktree.name // ""),
    ((.context_window.used_percentage // "") | tostring),
    ((.context_window.context_window_size // "") | tostring),
    ((.context_window.total_input_tokens // "") | tostring),
    (.model.display_name // .model.id // ""),
    (.effort.level // ""),
    (.session_id // ""),
    ((.cost.total_lines_added // "") | tostring),
    ((.cost.total_lines_removed // "") | tostring),
    ((.cost.total_cost_usd // "") | tostring),
    ((.cost.total_duration_ms // "") | tostring),
    ((.rate_limits.five_hour.used_percentage // "") | tostring),
    ((.rate_limits.seven_day.used_percentage // "") | tostring),
    ((.columns // "") | tostring),
    ((.rate_limits.five_hour.resets_at // "") | tostring),
    ((.rate_limits.seven_day.resets_at // "") | tostring)
  ] | join("\u001f")' <<<"$input"
)

RST=$'\e[0m'; DIM=$'\e[2m'; BOLD=$'\e[1m'
RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; MAG=$'\e[35m'; CYN=$'\e[36m'
SEP="${DIM} | ${RST}"

isnum() { [[ $1 =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

vislen() { # visible width of a string: strip colour codes, count UTF-8 chars
  printf '%s' "$1" | sed 's/\x1b\[[0-9;]*m//g' | LC_ALL=C.UTF-8 wc -m
}

left() { # epoch seconds -> time until then: 2d4h / 1h30m / 45m
  local s=$(( $1 - $(date +%s) ))
  ((s < 0)) && s=0
  local d=$((s / 86400)) h=$(((s % 86400) / 3600)) m=$(((s % 3600) / 60))
  if   ((d)); then echo "${d}d${h}h"
  elif ((h)); then echo "${h}h${m}m"
  else             echo "${m}m"
  fi
}

fmt_k() { # 84321 -> 84k, 1000000 -> 1M
  local n=$1
  if [ -z "$n" ] || [ "$n" = "null" ]; then echo "?"; return; fi
  if ((n >= 1000000)); then
    awk -v n="$n" 'BEGIN { s = sprintf("%.1f", n/1000000); sub(/\.0$/, "", s); print s "M" }'
  elif ((n >= 1000)); then echo "$((n / 1000))k"
  else echo "$n"
  fi
}

ui=""
isnum "$used" && ui=$(printf '%.0f' "$used")

ctx_seg() { # $1 = bar width in cells
  local w=$1 bar="" i filled C
  if [ -z "$ui" ]; then printf '%s' "${DIM}ctx --${RST}"; return; fi
  if   ((ui >= 80)); then C=$RED
  elif ((ui >= 50)); then C=$YLW
  else C=$GRN
  fi
  filled=$(( (ui * w + 50) / 100 ))
  ((filled > w)) && filled=$w
  for ((i = 0; i < w; i++)); do
    if ((i < filled)); then bar+="█"; else bar+="░"; fi
  done
  printf '%s' "ctx ${C}${bar} ${ui}%${RST} ${DIM}$(fmt_k "$tokens")/$(fmt_k "$size")${RST}"
}

render() { # join all parts with the separator
  local out="" p
  for p in "${parts[@]}"; do
    [ -n "$out" ] && out+="$SEP"
    out+="$p"
  done
  printf '%s' "$out"
}

parts=()

# --- directory (full path, with $HOME shown as ~) ---
[ -n "$cwd" ] || cwd=$PWD
disp=$cwd
case "$cwd" in
  "$HOME")   disp="~" ;;
  "$HOME"/*) disp="~${cwd#"$HOME"}" ;;
esac
parts+=("${BOLD}${BLU}${disp}${RST}")

# --- git ---
export GIT_OPTIONAL_LOCKS=0
if cd "$cwd" 2>/dev/null \
  && { read -r inside; read -r gcd_raw; } < <(git rev-parse --is-inside-work-tree --git-common-dir 2>/dev/null) \
  && [ "$inside" = "true" ]; then
  gcd_abs=$(cd "$gcd_raw" 2>/dev/null && pwd -P)
  branch=$(git symbolic-ref --short -q HEAD 2>/dev/null) \
    || branch="@$(git rev-parse --short HEAD 2>/dev/null)"

  staged=0 modified=0 untracked=0 conflicted=0 ahead=0 behind=0
  while IFS= read -r line; do
    case "$line" in
      '## '*)
        [[ $line =~ ahead\ ([0-9]+) ]] && ahead=${BASH_REMATCH[1]}
        [[ $line =~ behind\ ([0-9]+) ]] && behind=${BASH_REMATCH[1]}
        ;;
      '??'*) ((untracked++)) ;;
      UU*|AA*|DD*|AU*|UA*|DU*|UD*) ((conflicted++)) ;;
      *)
        [ "${line:0:1}" != " " ] && ((staged++))
        [ "${line:1:1}" != " " ] && ((modified++))
        ;;
    esac
  done < <(git status --porcelain -b 2>/dev/null)

  g="${MAG}${branch}${RST}"
  state=""
  ((staged))     && state+=" ${GRN}+${staged}${RST}"
  ((modified))   && state+=" ${YLW}~${modified}${RST}"
  ((untracked))  && state+=" ${DIM}?${untracked}${RST}"
  ((conflicted)) && state+=" ${RED}!${conflicted}${RST}"
  ((ahead))      && state+=" ${CYN}↑${ahead}${RST}"
  ((behind))     && state+=" ${CYN}↓${behind}${RST}"
  [ -z "$state" ] && state=" ${GRN}✓${RST}"

  # ahead/behind the default branch (skipped when on it)
  # read origin/HEAD straight from disk to avoid a git process
  def=""
  if [ -r "$gcd_abs/refs/remotes/origin/HEAD" ]; then
    read -r _ ref < "$gcd_abs/refs/remotes/origin/HEAD"
    [[ $ref == refs/remotes/* ]] && def=${ref#refs/remotes/}
  fi
  if [ -z "$def" ]; then
    for c in origin/main origin/master; do
      git rev-parse -q --verify "$c" >/dev/null 2>&1 && { def=$c; break; }
    done
  fi
  if [ -n "$def" ] && [ "$branch" != "${def#origin/}" ]; then
    read -r d_behind d_ahead < <(git rev-list --left-right --count "$def...HEAD" 2>/dev/null)
    if ((d_ahead || d_behind)); then
      ab=""
      ((d_ahead))  && ab+="↑${d_ahead}"
      ((d_behind)) && ab+="↓${d_behind}"
      state+=" ${DIM}${def#origin/}${ab}${RST}"
    fi
  fi

  # stash count
  stashes=0
  if [ -r "$gcd_abs/logs/refs/stash" ]; then
    mapfile -t _st < "$gcd_abs/logs/refs/stash"; stashes=${#_st[@]}
  fi
  ((stashes)) && state+=" ${YLW}≡${stashes}${RST}"

  # last commit age
  ct=$(git log -1 --format=%ct 2>/dev/null)
  if [ -n "$ct" ]; then
    age=$(( $(date +%s) - ct ))
    if   ((age < 3600));   then a="$((age / 60))m"
    elif ((age < 86400));  then a="$((age / 3600))h"
    elif ((age < 604800)); then a="$((age / 86400))d"
    else a="$((age / 604800))w"
    fi
    state+=" ${DIM}${a}${RST}"
  fi

  parts+=("${g}${state}")

  # --- worktree ---
  # Prefer what the session reports; fall back to asking git directly.
  wt="${sess_wt:-$git_wt}"
  if [ -z "$wt" ]; then
    gd=$(git rev-parse --absolute-git-dir 2>/dev/null)
    gcd=$gcd_abs
    [ -n "$gd" ] && [ -n "$gcd" ] && [ "$gd" != "$gcd" ] && wt=${gd##*/}
  fi
  if [ -n "$wt" ]; then
    parts+=("${CYN}wt:${wt}${RST}")
  else
    parts+=("${DIM}wt:main${RST}")
  fi
fi

# --- context: placeholder here, bar width is set at the end (autosize) ---
ctx_idx=${#parts[@]}
parts+=("")

# --- session stats: lines changed, cost, duration, id ---
s=""
if isnum "$lines_add" || isnum "$lines_del"; then
  s+="${GRN}+${lines_add:-0}${RST} ${RED}−${lines_del:-0}${RST}"
fi
if isnum "$cost"; then
  [ -n "$s" ] && s+=" "
  s+="${DIM}\$$(printf '%.2f' "$cost")${RST}"
fi
if isnum "$dur_ms"; then
  mins=$(( ${dur_ms%.*} / 60000 ))
  if ((mins >= 60)); then d="$((mins / 60))h$((mins % 60))m"; else d="${mins}m"; fi
  [ -n "$s" ] && s+=" "
  s+="${DIM}(${d})${RST}"
fi
if [ -n "$sid" ]; then
  [ -n "$s" ] && s+=" "
  s+="${DIM}#${sid:0:8}${RST}"
fi
[ -n "$s" ] && parts+=("$s")

# --- model / effort ---
if [ -n "$model" ]; then
  m="${BOLD}${model}${RST}"
  if [ -n "$effort" ]; then
    case "$effort" in
      low)       EC=$DIM ;;
      medium)    EC=$GRN ;;
      high)      EC=$YLW ;;
      xhigh|max) EC=$RED ;;
      *)         EC="" ;;
    esac
    m+=" ${EC}${effort}${RST}"
  fi
  parts+=("$m")
fi

# --- subscription limits: 5h and 7-day usage, time until each resets ---
lim=""
for pair in "5h:$rl_5h:$r5_reset" "7d:$rl_7d:$r7_reset"; do
  lbl=${pair%%:*}; rest=${pair#*:}; v=${rest%%:*}; rst=${rest#*:}
  isnum "$v" || continue
  v=$(printf '%.0f' "$v")
  if   ((v >= 80)); then LC=$RED
  elif ((v >= 50)); then LC=$YLW
  else LC=$GRN
  fi
  seg="${DIM}${lbl}${RST} ${LC}${v}%${RST}"
  rst=${rst%.*}
  isnum "$rst" && seg+=" ${DIM}· $(left "$rst")${RST}"
  [ -n "$lim" ] && lim+=" "
  lim+="$seg"
done
[ -n "$lim" ] && parts+=("$lim")

# --- clock (24h) ---
parts+=("${DIM}$(date +%H:%M)${RST}")

# --- autosize: the context bar takes the width left over, capped at 50 cells ---
parts[ctx_idx]=$(ctx_seg 0)
cols=${cols:-${COLUMNS:-120}}
isnum "$cols" || cols=120
bw=$(( cols - $(vislen "$(render)") - 2 ))
((bw > 50)) && bw=50
((bw < 5))  && bw=5
parts[ctx_idx]=$(ctx_seg "$bw")
printf '%s\n' "$(render)"
