# The stand-in agy's picker for a call of several questions (`?quiz`; scripts/fake-agy/agy sources this file).
# Word for word clothod's AGY_QUIZ (crates/clothod/tests/e2e.rs), as the Mac's AgentAnswerDaemonTests has it:
# agy 1.5.27's question picker, with its state. POSIX sh. `?quiz [kitty] [paste] <spec...>`: one question per
# spec, `s<n>` (single-select) or `m<n>` (multi-select) with n options. A digit selects its line on a
# single-select page and toggles its box on a multi-select one, Enter submits, and every read is appended to
# agy.keys. The last question's answer ends it, with what agy would report in agy.result (`A1: 1`, `A2: 2, 3`).
# Two changes, each marked below: `quiz` draws its page again whenever the Pane changes size (as `pick` does), and
# it notes `quiz <n>` in agy.log whenever question n is drawn, then `quiz done` or `quiz keys`, for the UI tests.
d=/tmp/cki-ios-agy
# What turns the picker's one-column stand-ins `^ _ < = ~ # +` into `↑ ↓ ← → · ✓ ─`, so a line is cut to the
# Pane's width by its columns (clothod's `qsed`, the Mac's `quizSed`).
qsed='s/\^/↑/g;s/_/↓/g;s/</←/g;s/=/→/g;s/~/·/g;s/#/✓/g;s/+/─/g'
quiz_toggle() { eval "c=\$qc_${qi}_$1"; eval "qc_${qi}_$1=$((1 - c))"; }
quiz_checked() {
  v=; j=1
  while [ $j -le $n ]; do eval "c=\$qc_${qi}_$j"; [ $c = 1 ] && v="${v:+$v, }$j"; j=$((j + 1)); done
}
quiz_land() {
  hl=1; wi=0
  eval "k=\$qk_$qi a=\$qa_$qi"
  if [ $k = s ]; then case "$a" in [1-9]) hl=$a;; esac; fi
}
quiz_advance() { if [ $qi -ge $qN ]; then qend=done; else qi=$((qi + 1)); quiz_land; fi; }
quiz_esc() {
  if [ $wi = 1 ]; then wi=0; return; fi
  eval "qa_$qi='User Skipped'"; quiz_advance
}
quiz_next() {
  [ $wi = 0 ] && [ $qi -lt $qN ] || return 0
  eval "a=\$qa_$qi"; [ -n "$a" ] || eval "qa_$qi='User Skipped'"
  qi=$((qi + 1)); quiz_land
}
quiz_back() { [ $wi = 0 ] && [ $qi -gt 1 ] || return 0; qi=$((qi - 1)); quiz_land; }
quiz_move() {
  [ $wi = 0 ] || return 0
  eval "n=\$qn_$qi"; hl=$((hl + $1))
  [ $hl -lt 1 ] && hl=1; [ $hl -gt $((n + 1)) ] && hl=$((n + 1)); return 0
}
quiz_type() { printf "\\$(printf %03o 0x$1)" >> "$d/agy.wtext"; }
quiz_enter() {
  eval "k=\$qk_$qi n=\$qn_$qi"
  if [ $wi = 1 ]; then
    t=$(cat "$d/agy.wtext"); [ -n "$t" ] || return 0
    v=; [ $k = m ] && quiz_checked
    v="${v:+$v, }text $t"; eval "qa_$qi=\$v"; quiz_advance
  elif [ $hl -gt $n ]; then wi=1; : > "$d/agy.wtext"
  elif [ $k = m ]; then quiz_checked; eval "qa_$qi=\$v"; quiz_advance
  else eval "qa_$qi=$hl"; quiz_advance
  fi
}
quiz_key() {
  if [ $wi = 1 ]; then quiz_type $1; return; fi
  eval "k=\$qk_$qi n=\$qn_$qi"
  case "$1" in
    3[1-9]) dg=${1#3}
      if [ $dg -le $n ]; then
        if [ $k = m ]; then quiz_toggle $dg; hl=$dg; else eval "qa_$qi=$dg"; quiz_advance; fi
      elif [ $dg -eq $((n + 1)) ]; then hl=$dg; wi=1; : > "$d/agy.wtext"
      fi;;
    20) if [ $k = m ] && [ $hl -le $n ]; then quiz_toggle $hl; fi;;
  esac
}
quiz_bytes() {
  while [ $# -gt 0 ] && [ -z "$qend" ]; do
    case "$1" in
      18) qend=keys;;
      1b)
        if [ "${2-}" = 5b ]; then
          case "${3-} ${4-} ${5-} ${6-}" in
            "32 37 75 "*) shift 5; quiz_esc;;
            "41 "*) shift 3; quiz_move -1;;
            "42 "*) shift 3; quiz_move 1;;
            "43 "*) shift 3; quiz_next;;
            "44 "*) shift 3; quiz_back;;
            "32 30 30 7e") shift 6
              while [ $# -gt 0 ]; do
                if [ "$1 ${2-} ${3-} ${4-} ${5-} ${6-}" = "1b 5b 32 30 31 7e" ]; then shift 6; break; fi
                [ $wi = 1 ] && quiz_type $1
                shift
              done;;
            *) shift 2;;
          esac
        else shift; quiz_esc
        fi;;
      0d) shift; quiz_enter;;
      *) qb=$1; shift; quiz_key $qb;;
    esac
  done
}
quiz_draw() {
  set -- $(stty size 2>/dev/null); cols=${2:-${COLUMNS:-80}}
  eval "k=\$qk_$qi n=\$qn_$qi a=\$qa_$qi"
  last=; [ $qN -gt 1 ] && [ $qi = $qN ] && last=' All'
  {
    j=1; while [ $j -le $qN ]; do echo "? Q$j"; j=$((j + 1)); done
    printf '\nQuestion\n++++++++\n\n'
    echo "Question $qi/$qN: Q$qi"; echo
    j=1
    while [ $j -le $n ]; do
      m=' '; [ $j = $hl ] && m='>'
      b=
      if [ $k = m ]; then eval "c=\$qc_${qi}_$j"; b='[ ] '; [ $c = 1 ] && b='[x] '
      elif [ "$a" = $j ]; then b='# '
      fi
      echo "$m $j. ${b}Option $j"
      j=$((j + 1))
    done
    m=' '; [ $hl -gt $n ] && m='>'
    echo "$m $((n + 1)). Write-in..."; echo
    if [ $wi = 1 ]; then
      echo "  Your answer: $(cat "$d/agy.wtext")"; printf '\n\n\n\n'
      f="  enter Submit$last ~ esc Back"
    else
      f='  ^/_ Navigate'
      [ $qi -gt 1 ] && f="$f ~ < Back"
      [ $qi -lt $qN ] && f="$f ~ = Next"
      e=Select; [ -n "$last" ] && e="Submit$last"
      if [ $k = m ]; then f="$f ~ space Toggle"; e="Submit$last"; fi
      [ $hl -gt $n ] && e=Write-in
      f="$f ~ enter $e ~ esc Skip"
    fi
    echo "$f" | cut -c1-$cols
    echo 'esc to cancel                                    Gemini 3.1 Pro ~ low' | cut -c1-$cols
  } | sed "$qsed" > "$d/agy.screen"
  printf '\033[2J\033[H'; cat "$d/agy.screen"
}
# Not in clothod's: `quiz <n>` in agy.log each time question n is drawn after another was (or none). `note` is
# the stand-in's own (scripts/fake-agy/agy).
quiz_noted() { [ "$qi" = "$qnoted" ] || { qnoted=$qi; note "quiz $qi"; }; }
quiz() {
  # Not in clothod's: a read comes back empty after half a second (`min 0 time 5`), to look at the Pane's size
  # again and draw the page anew when it changed, as `pick` does, so putting the keyboard away leaves the whole
  # page on the Pane's screen. So an empty read is not the end; the loop ends with the terminal (`stty size`
  # fails), as `pick`'s does.
  was=$(stty -g); stty raw -echo opost onlcr min 0 time 5
  qN=0; qi=1; qend=; qslow=; qnoted=
  for f; do
    case "$f" in
      slow) qslow=0.4;;
      kitty) printf '\033[>5u';;
      paste) printf '\033[?2004h';;
      [sm][1-9]) qN=$((qN + 1)); eval "qk_$qN=${f%?} qn_$qN=${f#?} qa_$qN="
        j=1; while [ $j -le 9 ]; do eval "qc_${qN}_$j=0"; j=$((j + 1)); done;;
    esac
  done
  : > "$d/agy.wtext"; quiz_land; size=$(stty size 2>/dev/null); quiz_draw; quiz_noted
  while [ -z "$qend" ] && now=$(stty size 2>/dev/null); do
    if [ "$now" != "$size" ]; then size=$now; quiz_draw; fi
    dd bs=4096 count=1 2>/dev/null > "$d/agy.chunk"
    [ -s "$d/agy.chunk" ] || continue
    cat "$d/agy.chunk" >> "$d/agy.keys"
    echo $(wc -c < "$d/agy.chunk") >> "$d/agy.reads"
    quiz_bytes $(od -An -tx1 -v "$d/agy.chunk")
    [ -z "$qslow" ] || sleep $qslow
    [ -n "$qend" ] || { quiz_draw; quiz_noted; }
  done
  stty "$was"; printf '\033[<u\033[?2004l\033[2J\033[H'
  if [ "$qend" = done ]; then
    j=1; while [ $j -le $qN ]; do eval "a=\$qa_$j"; echo "A$j: $a"; j=$((j + 1)); done > "$d/agy.result"
    echo agy-quiz-done
    note "quiz done"
  else
    echo agy-keys-done-quiz
    note "quiz keys"
  fi
}
