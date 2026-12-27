#!/bin/sh
# gate-helper.sh: deterministic helper for the /gate skill.
#
# Never changes the repository: read-only git commands only (hash-object runs
# without -w, so nothing goes into the object store). Writes plain files under
# <git-dir>/agent-review/, ~/.agent-review/profiles/ and the relay directory
# the user names. Output is KEY=VALUE lines.
#
# Nothing has to be committed: the default range covers the commits since the
# last pass plus the uncommitted changes in the work tree (TARGET=WORKTREE), and
# fixes are checked in the work tree against a snapshot of the state the
# handoff was written for.
#
# Subcommands:
#   range [COMMIT | A..B]            review range and mode; in fix_check mode also writes the fix diff
#                                    and lists the files that earlier rounds' fixes changed too
#   changed-lines BASE TARGET        changed line ranges on the TARGET side (file<TAB>start<TAB>end);
#                                    TARGET may be WORKTREE
#   in-changed BASE TARGET FILE:LINE ...   is each location inside a changed hunk? (pre-check)
#   save-state                       keep the work tree state taken by range/relay as the state the
#                                    handoff was written for, and archive that handoff (run it when the
#                                    result is needs_fix, after writing last.json and the handoff)
#   mark-pass FROM TARGET            record a pass: the commits FROM..TARGET; with TARGET=WORKTREE the
#                                    uncommitted state instead, recognised once it has been committed
#   status                           last result, whether HEAD and the work tree passed, the next mode
#   export COMMIT DIR                extract a commit with git archive (for verification)
#   report-path TIER                 new report path plus the other record files
#   paths                            print the paths in use
#   profile-init                     create the project profile from the template if missing
#   relay DIR [COMMIT | A..B]        relay directory: its task, the state of each doc, the next step
#   relay-init DIR TIER yes|no|skip [COMMIT | A..B]
#                                    create DIR/task.md; security review: yes, no, or skip (needed, skipped)
#   relay-seal DIR ROLE [SRC]        seal DIR/ROLE.md (reviewer, security-reviewer, refuter, report);
#                                    with SRC, copy SRC there first (used for the reports)
set -u
# Git for Windows: when usr/bin/sh.exe is started directly (e.g. from PowerShell),
# awk/sed/grep are not on PATH yet. Appending keeps any user-installed tools first.
PATH="${PATH:+$PATH:}/usr/bin:/bin"; export PATH
# Keep the read-only commands from refreshing the index on the side.
GIT_OPTIONAL_LOCKS=0; export GIT_OPTIONAL_LOCKS

die() { printf 'ERROR=%s\n' "$*"; exit 2; }
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
gitq() { git -c core.quotePath=false -c diff.noprefix=false -c diff.mnemonicPrefix=false -c diff.relative=false "$@"; }

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not inside a git work tree"

TOP=$(git rev-parse --show-toplevel)
GIT_DIR_ABS=$(git rev-parse --absolute-git-dir)
STATE_DIR="$GIT_DIR_ABS/agent-review"
PASSED="$STATE_DIR/passed"
LAST="$STATE_DIR/last.json"
CURRENT="$STATE_DIR/current"        # work tree state taken by the last range / relay run
REVIEWED="$STATE_DIR/reviewed"      # work tree state the open handoff was written for
STATES="$STATE_DIR/passed-states"   # passed states that held uncommitted changes
HANDOFF="$STATE_DIR/handoff.md"
FIX_DIFF="$STATE_DIR/fix.diff"
ROUNDS="$STATE_DIR/rounds"          # every round of the open fix loop: rN-handoff.md, rN-fix.diff
REPO_NAME=$(basename "$TOP")
PROFILE="${AGENT_REVIEW_HOME:-$HOME/.agent-review}/profiles/$REPO_NAME.yml"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SKILL_DIR=$(dirname -- "$SCRIPT_DIR")
# Read stdin: Git for Windows gets "/dev/null" as "nul" and resolves it inside a subdirectory.
EMPTY_TREE=$(git hash-object -t tree --stdin </dev/null)
TAB=$(printf '\t')
FIX_WRITTEN=no
STATE_SAME=""

gitw() { gitq -C "$TOP" "$@"; }   # git at the top of the work tree: paths relative to the top

need_head() { git rev-parse -q --verify HEAD >/dev/null 2>&1 || die "the repository has no commits yet"; }

json_get() {  # json_get KEY: string or number value from last.json (one key per line)
  [ -f "$LAST" ] || return 0
  tr -d '\r' < "$LAST" | sed -n \
    -e "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" -e t \
    -e "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1
}

is_merge() {
  n=$(git rev-list --parents -n 1 "$1" | wc -w)
  [ $((n + 0)) -gt 2 ]
}

patch_id() {  # patch-id of a commit; "-" for merges and empty commits
  if is_merge "$1"; then echo "-"; return 0; fi
  pid=$(git show --no-color --no-ext-diff --pretty=format: "$1" | git patch-id --stable | awk 'NR == 1 { print $1 }')
  echo "${pid:--}"
}

passed_sha() { [ -f "$PASSED" ] && grep -q "^$1 " "$PASSED"; }
passed_pid() { [ "$1" != "-" ] && [ -f "$PASSED" ] && grep -q " $1\$" "$PASSED"; }

fork_point() {  # fork point of HEAD and the upstream (or the remote default branch); empty if none
  for ref in '@{upstream}' 'refs/remotes/origin/HEAD'; do
    if git rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1; then
      mb=$(git merge-base HEAD "$ref" 2>/dev/null) || mb=""
      if [ -n "$mb" ]; then echo "$mb"; return 0; fi
    fi
  done
  return 0
}

parent_or_empty() { git rev-parse -q --verify "$1^1" 2>/dev/null || echo "$EMPTY_TREE"; }

line_count() { awk 'END { print NR }' "$1"; }  # lines in a file; a last line without a newline counts

hunk_ranges() {  # a -U0 diff on stdin -> file<TAB>start<TAB>end of each hunk on the new side
  awk '
    /^\+\+\+ / { f = substr($0, 5); sub(/\t$/, "", f); sub(/^b\//, "", f); next }
    /^@@ / {
      split($3, p, ",")
      s = substr(p[1], 2) + 0
      n = (p[2] == "") ? 1 : p[2] + 0
      if (n > 0 && f != "/dev/null") printf "%s\t%d\t%d\n", f, s, s + n - 1
    }'
}

# ---- work tree states -------------------------------------------------------
# A state file describes the work tree: "ref=<commit>" plus one line per path whose
# content differs from that commit, "S<TAB>BLOB<TAB>PATH" (S: M, A or D; BLOB: the
# blob id `git add` would store, computed without writing it; "-" for D), sorted
# by path. Untracked files count (as A); ignored files do not. A snapshot directory
# holds a state file and, under files/, a copy of every M/A path, so a later fix
# diff can show what changed even though nothing was committed.

untracked() { gitw ls-files -z --others --exclude-standard | tr '\0' '\n'; }

wt_dirty() {  # does the work tree differ from HEAD? (untracked files count)
  ! gitw diff --quiet HEAD -- 2>/dev/null || [ -n "$(untracked | head -n 1)" ]
}

state_lines() {  # state_lines REF: the state lines of the work tree against REF
  mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
  sl_tmp="$STATE_DIR/lines.$$"
  {
    gitw diff --no-renames --no-ext-diff --name-status -z "$1" -- | tr '\0' '\n' |
      awk 'NR % 2 { s = substr($0, 1, 1); next } { print s "\t" $0 }'
    untracked | sed "s/^/A$TAB/"
  } | awk -F '\t' '
    { s = $1; if (s == "T") s = "M"; p = substr($0, 3)
      if (p in st) { if (st[p] != s) s = "M" } else order[++n] = p   # deleted from the index, still on disk
      st[p] = s }
    END { for (i = 1; i <= n; i++) print st[order[i]] "\t" order[i] }' > "$sl_tmp.list"
  awk -F '\t' '$1 != "D" { print substr($0, 3) }' "$sl_tmp.list" > "$sl_tmp.paths"
  if ! (cd "$TOP" && git hash-object --stdin-paths < "$sl_tmp.paths") > "$sl_tmp.ids" 2>/dev/null; then
    # one at a time, so a path that cannot be hashed (a submodule, say) just gets "?"
    while IFS= read -r p; do
      (cd "$TOP" && git hash-object -- "$p" 2>/dev/null) || echo '?'
    done < "$sl_tmp.paths" > "$sl_tmp.ids"
  fi
  awk -F '\t' -v ids="$sl_tmp.ids" '
    $1 == "D" { print "D\t-\t" substr($0, 3); next }
    { if ((getline id < ids) <= 0) id = "?"; print $1 "\t" id "\t" substr($0, 3) }' "$sl_tmp.list" |
    LC_ALL=C sort -t "$TAB" -k3
  rm -f "$sl_tmp.list" "$sl_tmp.paths" "$sl_tmp.ids"
}

content_id() {  # content_id BASE: id of the content change from BASE to the work tree (relay tasks pin it)
  state_lines "$1" | git hash-object --stdin
}

st_get() { sed -n "s/^$2=//p" "$1" | head -n 1; }   # st_get FILE KEY
st_lines() { grep "^[MAD]$TAB" "$1" || :; }          # the path lines of a state file

take_snapshot() {  # take_snapshot DIR: the work tree against HEAD, into DIR/state and DIR/files/
  ts_new="$1.new.$$"
  rm -rf "$ts_new"
  mkdir -p "$ts_new/files" || die "cannot create $ts_new"
  ts_ref=$(git rev-parse HEAD)
  { echo "ref=$ts_ref"; state_lines "$ts_ref"; } > "$ts_new/state" || die "cannot write $ts_new/state"
  grep "^[MA]$TAB" "$ts_new/state" | cut -f3- | while IFS= read -r p; do
    case "$p" in */*) mkdir -p "$ts_new/files/${p%/*}" ;; esac
    cp -p -- "$TOP/$p" "$ts_new/files/$p" 2>/dev/null || :
  done
  rm -rf "$1" && mv "$ts_new" "$1" || die "cannot write $1"
}

warn_if_moved() {  # warn when the work tree no longer matches the state taken at the start of this run
  wm_ref=$(st_get "$CURRENT/state" ref)
  if [ "$wm_ref" != "$(git rev-parse HEAD)" ] || [ "$(state_lines "$wm_ref")" != "$(st_lines "$CURRENT/state")" ]; then
    echo "WARNING=the work tree changed during this run; the state taken when the run started is used"
  fi
}

rv_ref() {  # the commit the reviewed state is described against
  if [ -f "$REVIEWED/state" ]; then st_get "$REVIEWED/state" ref; return 0; fi
  # records from before snapshots existed: the reviewed target commit, nothing uncommitted
  rr_t=$(json_get target)
  case "$rr_t" in ''|WORKTREE) ;; *) echo "$rr_t" ;; esac
}
rv_lines() { if [ -f "$REVIEWED/state" ]; then st_lines "$REVIEWED/state"; fi; }

fix_seen() {  # has the work tree changed since the reviewed state?
  fs_ref=$(rv_ref)
  [ -n "$fs_ref" ] || die "the open fix has no reviewed state; run /gate with an explicit range to start over"
  git rev-parse -q --verify "$fs_ref^{commit}" >/dev/null 2>&1 || die "commit $fs_ref of the reviewed state not found"
  [ "$(state_lines "$fs_ref")" != "$(rv_lines)" ]
}

write_fix_diff() {  # write_fix_diff OUT: diff from the reviewed state to the work tree; sets FIX_FILES FIX_LINES
  fd_tmp="$STATE_DIR/fixdiff.$$"
  rm -rf "$fd_tmp"
  mkdir -p "$fd_tmp/a" "$fd_tmp/b" || die "cannot create $fd_tmp"
  fd_ref=$(rv_ref)
  rv_lines > "$fd_tmp/old"
  state_lines "$fd_ref" > "$fd_tmp/cur"
  # Paths whose content differs, with where the old side comes from:
  # M/A the snapshot copy; D or N nothing; R the version in the reviewed commit.
  # (The old lines are read in BEGIN: the FNR == NR idiom breaks when that file is empty.)
  awk -F '\t' -v oldf="$fd_tmp/old" '
    BEGIN { while ((getline line < oldf) > 0) { split(line, f, "\t"); old[f[3]] = f[1] "\t" f[2]; os[f[3]] = f[1] } }
    { cur[$3] = $1 "\t" $2; cs[$3] = $1 }
    END {
      for (p in old) if (!(p in cur) || cur[p] != old[p]) print os[p] "\t" p
      for (p in cur) if (!(p in old)) print (cs[p] == "A" ? "N" : "R") "\t" p
    }' "$fd_tmp/cur" | LC_ALL=C sort -t "$TAB" -k2 > "$fd_tmp/list"
  : > "$1.tmp" || die "cannot write $1"
  FIX_FILES=0
  while IFS="$TAB" read -r k p; do
    a=/dev/null; b=/dev/null
    case "$p" in */*) mkdir -p "$fd_tmp/a/${p%/*}" "$fd_tmp/b/${p%/*}" ;; esac
    case "$k" in
      M|A) if [ -f "$REVIEWED/files/$p" ] && cp "$REVIEWED/files/$p" "$fd_tmp/a/$p"; then a="a/$p"; fi ;;
      R) if gitw cat-file --filters "$fd_ref:$p" > "$fd_tmp/a/$p" 2>/dev/null; then a="a/$p"; fi ;;
    esac
    if [ -f "$TOP/$p" ] && cp "$TOP/$p" "$fd_tmp/b/$p"; then b="b/$p"; fi
    if [ "$a" = /dev/null ] && [ "$b" = /dev/null ]; then continue; fi
    (cd "$fd_tmp" && git -c core.quotePath=false diff --no-index --no-prefix --no-color --no-ext-diff -- "$a" "$b") > "$fd_tmp/one" 2>/dev/null
    if [ -s "$fd_tmp/one" ]; then
      P=$p awk 'NR == 1 { print "diff --git a/" ENVIRON["P"] " b/" ENVIRON["P"]; next } { print }' "$fd_tmp/one" >> "$1.tmp"
      FIX_FILES=$((FIX_FILES + 1))
    fi
  done < "$fd_tmp/list"
  FIX_LINES=$(awk '/^diff --git / { h = 0; next } /^@@/ { h = 1; next } h && /^[-+]/ { c++ } END { print c + 0 }' "$1.tmp")
  mv -f "$1.tmp" "$1" || die "cannot write $1"
  rm -rf "$fd_tmp"
  FIX_WRITTEN=yes
}

# ---- fix rounds ---------------------------------------------------------------
# Round N is handoff N plus the fix made for it. Keeping every round lets the next
# check see whether the same place keeps being patched.

open_round() {  # the round last.json is at; 1 when it does not say
  or_n=$(json_get round)
  case "$or_n" in ''|0|*[!0-9]*) or_n=1 ;; esac
  echo "$or_n"
}

handoff_file() {  # the handoff last.json names, or the default one
  hf_f=$(json_get handoff)
  if [ -n "$hf_f" ] && [ -f "$hf_f" ]; then printf '%s\n' "$hf_f"; else printf '%s\n' "$HANDOFF"; fi
}

text_id() { tr -d '\r' < "$1" | git hash-object --stdin; }   # content id that ignores CR line ends

handoff_revised() {  # is the open round already archived and not checked yet?
  hr_n=$(open_round)
  [ "$(json_get result)" = needs_fix ] && [ -f "$REVIEWED/state" ] &&
    [ -f "$ROUNDS/r$hr_n-handoff.md" ] && [ ! -f "$ROUNDS/r$hr_n-fix.diff" ]
}

keep_handoff() {  # archive the handoff that was just written; round 1 starts a new fix loop
  if [ "$(json_get result)" != needs_fix ]; then
    echo "WARNING=last.json does not say needs_fix, so the handoff was not archived; write last.json first, then run save-state again"
    return 0
  fi
  kh_n=$(open_round)
  kh_f=$(handoff_file)
  if [ ! -f "$kh_f" ]; then
    echo "WARNING=no handoff at $(native "$kh_f"), so round $kh_n was not archived; write it, then run save-state again"
    return 0
  fi
  if [ "$ROUNDS/r$kh_n-fix.diff" -nt "$LAST" ]; then
    # last.json still names the round that was just checked: archiving now would overwrite its handoff
    echo "WARNING=round $kh_n has been checked since last.json was written, so the new handoff was not archived; set result and round in last.json first, then run save-state again"
    return 0
  fi
  if [ "$kh_n" = 1 ]; then rm -rf "$ROUNDS"; fi
  mkdir -p "$ROUNDS" || die "cannot create $ROUNDS"
  cp "$kh_f" "$ROUNDS/r$kh_n-handoff.md" || die "cannot write $ROUNDS/r$kh_n-handoff.md"
  echo "ROUND=$kh_n"
  echo "HANDOFF_SAVED=$(native "$ROUNDS/r$kh_n-handoff.md")"
}

keep_fix_diff() {  # archive the fix diff of the open round
  kd_n=$(open_round)
  mkdir -p "$ROUNDS" || die "cannot create $ROUNDS"
  cp "$FIX_DIFF" "$ROUNDS/r$kd_n-fix.diff" || die "cannot write $ROUNDS/r$kd_n-fix.diff"
  # a loop started by an older version of this script has no archived handoff yet
  kd_f=$(handoff_file)
  if [ ! -f "$ROUNDS/r$kd_n-handoff.md" ] && [ -f "$kd_f" ]; then cp "$kd_f" "$ROUNDS/r$kd_n-handoff.md"; fi
}

diff_files() {  # the paths in a fix diff; each header is "diff --git a/PATH b/PATH" with the same PATH twice
  LC_ALL=C awk '/^diff --git a\// { print substr($0, 14, (length($0) - 16) / 2) }' "$1"
}

repeat_files() {  # repeat_files N: files round N's fix changed that earlier fixes changed too: PATH<TAB>ROUNDS
  rf_i=1
  while [ "$rf_i" -le "$1" ]; do
    if [ -f "$ROUNDS/r$rf_i-fix.diff" ]; then diff_files "$ROUNDS/r$rf_i-fix.diff" | sed "s/^/$rf_i$TAB/"; fi
    rf_i=$((rf_i + 1))
  done | LC_ALL=C awk -F '\t' -v now="$1" '
    { p = substr($0, length($1) + 2)
      if (p in seen) seen[p] = seen[p] "," $1; else seen[p] = $1
      if ($1 == now) cur[p] = 1; else old[p] = 1 }
    END { for (p in cur) if (p in old) print p "\t" seen[p] }' | LC_ALL=C sort
}

commit_lines() {  # commit_lines REF COMMIT: the state lines of COMMIT's tree against REF
  gitq diff --raw --no-abbrev --no-renames --no-ext-diff -z "$1" "$2" -- | tr '\0' '\n' | awk '
    NR % 2 { split($0, f, " "); s = substr(f[5], 1, 1); id = f[4]; next }
    { if (s == "T") s = "M"; print s "\t" (s == "D" ? "-" : id) "\t" $0 }' | LC_ALL=C sort -t "$TAB" -k3
}

state_names() { if [ -d "$STATES" ]; then ls -t "$STATES" 2>/dev/null | head -n 10; fi; }  # newest first

match_commit_state() {  # match_commit_state COMMIT: the passed state whose content is COMMIT's tree
  for mc_n in $(state_names); do
    mc_f="$STATES/$mc_n"; [ -f "$mc_f" ] || continue
    mc_r=$(st_get "$mc_f" ref)
    git rev-parse -q --verify "$mc_r^{commit}" >/dev/null 2>&1 || continue
    if [ "$(commit_lines "$mc_r" "$1")" = "$(st_lines "$mc_f")" ]; then echo "$mc_f"; return 0; fi
  done
  return 1
}

match_worktree_state() {  # the passed state whose content is the work tree
  for mw_n in $(state_names); do
    mw_f="$STATES/$mw_n"; [ -f "$mw_f" ] || continue
    mw_r=$(st_get "$mw_f" ref)
    git rev-parse -q --verify "$mw_r^{commit}" >/dev/null 2>&1 || continue
    if [ "$(state_lines "$mw_r")" = "$(st_lines "$mw_f")" ]; then echo "$mw_f"; return 0; fi
  done
  return 1
}

# ---- range ------------------------------------------------------------------

compute_range() {  # sets MODE BASE TARGET PASS_FROM HEAD_SHA DIRTY WT MATCHED_COMMIT MATCHED_STATE
  arg=${1:-}
  HEAD_SHA=$(git rev-parse HEAD)
  MODE=full; WT=no; MATCHED_COMMIT=""; MATCHED_STATE=""
  if wt_dirty; then DIRTY=yes; else DIRTY=no; fi
  if [ -z "$arg" ] && [ "$(json_get result)" = "needs_fix" ]; then
    BASE=$(json_get base)
    [ -n "$BASE" ] || die "last.json has no base"
    PASS_FROM=$(json_get pass_from)
    [ -n "$PASS_FROM" ] || PASS_FROM=$BASE
    if [ "$DIRTY" = yes ]; then TARGET=WORKTREE; WT=yes; else TARGET=$HEAD_SHA; fi
    if fix_seen; then MODE=fix_check; else MODE=fix_pending; fi
    return 0
  fi
  if [ -n "$arg" ]; then
    case "$arg" in
      *..*)
        BASE=$(git rev-parse -q --verify "${arg%%..*}^{commit}" 2>/dev/null) || die "bad range start: ${arg%%..*}"
        TARGET=$(git rev-parse -q --verify "${arg#*..}^{commit}" 2>/dev/null) || die "bad range end: ${arg#*..}" ;;
      *)
        TARGET=$(git rev-parse -q --verify "$arg^{commit}" 2>/dev/null) || die "bad commit: $arg"
        BASE=$(parent_or_empty "$TARGET") ;;
    esac
    PASS_FROM=$BASE
    return 0
  fi
  TARGET=$HEAD_SHA
  if [ "$DIRTY" = yes ]; then
    if MATCHED_STATE=$(match_worktree_state); then
      # these uncommitted changes passed already and nothing moved since
      MODE=already_passed; TARGET=WORKTREE; WT=yes; BASE=$HEAD_SHA; PASS_FROM=$HEAD_SHA
      return 0
    fi
    TARGET=WORKTREE; WT=yes
  fi
  BASE=""; n=0
  for c in $(git rev-list --first-parent -n 500 HEAD); do
    if passed_sha "$c"; then BASE=$c; break; fi
    # a passed uncommitted state that has been committed since
    if [ "$n" -lt 20 ] && MATCHED_STATE=$(match_commit_state "$c"); then BASE=$c; MATCHED_COMMIT=$c; break; fi
    n=$((n + 1))
  done
  if [ -n "$BASE" ]; then
    PASS_FROM=$BASE
    if [ "$BASE" = "$HEAD_SHA" ] && [ "$WT" = no ]; then MODE=already_passed; fi
    return 0
  fi
  fork=$(fork_point)
  if [ -n "$fork" ] && [ "$fork" != "$HEAD_SHA" ]; then
    # After a rebase the commit ids change; commits whose patch-id already passed need no new review.
    BASE=$fork
    all_known=1
    for c in $(git rev-list --reverse "$fork..HEAD"); do
      if passed_pid "$(patch_id "$c")"; then BASE=$c; else all_known=0; break; fi
    done
    if [ "$all_known" = 1 ]; then
      # every commit is known: review only the uncommitted changes, or just verify again
      if [ "$WT" = yes ]; then BASE=$HEAD_SHA; PASS_FROM=$fork; return 0; fi
      BASE=$fork; MODE=verify_only
    fi
  elif [ -n "$fork" ] && [ "$WT" = yes ]; then
    BASE=$HEAD_SHA   # nothing committed beyond the upstream: only the uncommitted changes
  else
    BASE=$(parent_or_empty "$HEAD_SHA")
  fi
  PASS_FROM=$BASE
}

commit_list() {  # one line per commit in BASE..TARGET (just TARGET for a root commit)
  cl_to=$TARGET
  if [ "$cl_to" = WORKTREE ]; then cl_to=$HEAD_SHA; fi
  if [ "$BASE" = "$EMPTY_TREE" ]; then
    git log --oneline --no-decorate -n 1 "$cl_to"
  else
    git log --oneline --no-decorate -n 50 "$BASE..$cl_to"
  fi
}

wt_numstat() {  # wt_numstat BASE: FILES= and LINES= of BASE -> work tree, untracked files included
  {
    gitw diff --numstat --no-ext-diff "$1" --
    untracked | while IFS= read -r u; do
      if [ -f "$TOP/$u" ]; then printf '%s\t0\t%s\n' "$(line_count "$TOP/$u")" "$u"; fi
    done
  } | awk -F '\t' '{ f++; if ($1 != "-") l += $1 + $2 } END { printf "FILES=%d\nLINES=%d\n", f, l }'
}

promote() {  # a commit matched a passed state: record it, and the commits the pass covered, as passed
  pr_from=$(st_get "$MATCHED_STATE" pass_from)
  if [ -z "$pr_from" ] || { [ "$pr_from" != "$EMPTY_TREE" ] && ! git rev-parse -q --verify "$pr_from^{commit}" >/dev/null 2>&1; }; then
    pr_from=$(parent_or_empty "$MATCHED_COMMIT")
  fi
  mark_commits "$pr_from" "$MATCHED_COMMIT"
  echo "PROMOTED=$MATCHED_COMMIT"
}

cmd_range() {
  need_head
  compute_range "${1:-}"
  if [ -n "$MATCHED_COMMIT" ]; then promote; fi
  take_snapshot "$CURRENT"
  if [ "$MODE" = fix_check ]; then write_fix_diff "$FIX_DIFF"; keep_fix_diff; fi
  print_range
}

print_range() {  # prints the variables set by compute_range or relay_use_task
  if [ "$TARGET" = WORKTREE ] || { [ "$TARGET" = "$HEAD_SHA" ] && [ "$DIRTY" = no ]; }; then read_from=worktree; else read_from=git-show; fi
  echo "MODE=$MODE"
  echo "BASE=$BASE"
  echo "TARGET=$TARGET"
  echo "PASS_FROM=$PASS_FROM"
  echo "HEAD=$HEAD_SHA"
  echo "WORKTREE=$WT"
  echo "READ_FROM=$read_from"
  if [ "$DIRTY" = no ]; then echo "WORKTREE_CLEAN=yes"; else echo "WORKTREE_CLEAN=no"; fi
  case "$MODE" in
    fix_check|fix_pending)
      pr_round=$(open_round)
      echo "ROUND=$pr_round"
      echo "PLAN=$(json_get plan)"
      echo "LAST_TIER=$(json_get tier)"
      pr_h=$(json_get handoff)
      echo "HANDOFF=${pr_h:-$(native "$HANDOFF")}"
      pr_saved="$ROUNDS/r$pr_round-handoff.md"
      pr_f=$(handoff_file)
      if [ -f "$pr_saved" ] && [ -f "$pr_f" ]; then
        # the fix session may only fill in the last section of the handoff
        echo "HANDOFF_SAVED=$(native "$pr_saved")"
        if [ "$(text_id "$pr_f")" = "$(text_id "$pr_saved")" ]; then echo "HANDOFF_CHANGED=no"; else echo "HANDOFF_CHANGED=yes"; fi
      fi
      echo "LAST_REPORT=$(json_get report)"
      echo "RELAY=$(json_get relay)"
      if [ "$FIX_WRITTEN" = yes ]; then
        echo "FIX_DIFF=$(native "$FIX_DIFF")"
        echo "FIX_FILES=$FIX_FILES"
        echo "FIX_LINES=$FIX_LINES"
        # the code before this fix: a file kept in OLD_FILES, otherwise the version in OLD_REF
        echo "OLD_REF=$(rv_ref)"
        if [ -d "$REVIEWED/files" ]; then echo "OLD_FILES=$(native "$REVIEWED/files")"; else echo "OLD_FILES="; fi
        echo "ROUNDS_DIR=$(native "$ROUNDS")"
        echo "REPEAT_FILES<<EOF"
        repeat_files "$pr_round"
        echo "EOF"
      fi ;;
    *)
      pr_to=$TARGET
      if [ "$pr_to" = WORKTREE ]; then pr_to=$HEAD_SHA; fi
      if [ "$BASE" = "$EMPTY_TREE" ]; then commits=1; else commits=$(git rev-list --count "$BASE..$pr_to" 2>/dev/null || echo 0); fi
      echo "COMMITS=$commits"
      if [ "$WT" = yes ]; then
        wt_numstat "$BASE"
        untracked > "$STATE_DIR/untracked.$$"
        echo "UNTRACKED=$(line_count "$STATE_DIR/untracked.$$")"
        echo "UNTRACKED_LIST<<EOF"
        cat "$STATE_DIR/untracked.$$"
        echo "EOF"
        rm -f "$STATE_DIR/untracked.$$"
      else
        gitq diff --numstat --no-ext-diff "$BASE" "$TARGET" | awk -F '\t' '{ f++; if ($1 != "-") l += $1 + $2 } END { printf "FILES=%d\nLINES=%d\n", f, l }'
      fi
      echo "COMMIT_LIST<<EOF"
      commit_list
      echo "EOF" ;;
  esac
  echo "STATE_DIR=$(native "$STATE_DIR")"
  echo "PROFILE=$(native "$PROFILE")"
  if [ -f "$PROFILE" ]; then echo "PROFILE_EXISTS=yes"; else echo "PROFILE_EXISTS=no"; fi
}

cmd_changed_lines() {
  [ $# -ge 2 ] || die "usage: changed-lines BASE TARGET"
  if [ "$2" = WORKTREE ]; then
    gitw diff -U0 --no-color --no-ext-diff "$1" -- | hunk_ranges
    untracked | while IFS= read -r u; do
      [ -f "$TOP/$u" ] || continue
      cl_n=$(line_count "$TOP/$u")
      if [ "$cl_n" -gt 0 ]; then printf '%s\t1\t%d\n' "$u" "$cl_n"; fi
    done
  else
    gitq diff -U0 --no-color --no-ext-diff "$1" "$2" | hunk_ranges
  fi
}

cmd_in_changed() {
  [ $# -ge 3 ] || die "usage: in-changed BASE TARGET FILE:LINE ..."
  base=$1; target=$2; shift 2
  hunks=$(cmd_changed_lines "$base" "$target")
  top_native=$(native "$TOP")
  for item in "$@"; do
    spec=$(printf '%s' "$item" | tr '\\' '/')
    file=${spec%:*}; line=${spec##*:}; line=${line%%-*}
    file=${file#"$top_native"/}; file=${file#"$TOP"/}; file=${file#./}
    case "$line" in ''|*[!0-9]*) printf '%s\tinvalid\n' "$item"; continue ;; esac
    if printf '%s\n' "$hunks" | awk -F '\t' -v f="$file" -v l="$line" '$1 == f && l + 0 >= $2 + 0 && l + 0 <= $3 + 0 { found = 1 } END { exit found ? 0 : 1 }'; then
      printf '%s\tchanged\n' "$item"
    else
      printf '%s\tunchanged\n' "$item"
    fi
  done
}

cmd_save_state() {
  need_head
  if [ -f "$CURRENT/state" ]; then
    warn_if_moved
  elif ! handoff_revised; then
    take_snapshot "$CURRENT"
  fi
  # A revised handoff keeps the state its round started from: a new one would hide
  # whatever has been changed since from the next fix diff.
  if [ -f "$CURRENT/state" ]; then
    rm -rf "$REVIEWED" && mv "$CURRENT" "$REVIEWED" || die "cannot write $REVIEWED"
  fi
  echo "REVIEWED=$(native "$REVIEWED")"
  echo "UNCOMMITTED_FILES=$(st_lines "$REVIEWED/state" | awk 'END { print NR }')"
  keep_handoff
}

mark_commits() {  # mark_commits FROM TARGET: record the commits FROM..TARGET as passed; sets MARKED
  mk_target=$(git rev-parse -q --verify "$2^{commit}" 2>/dev/null) || die "bad target: $2"
  mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
  if [ "$1" = "$EMPTY_TREE" ]; then
    mk_list=$mk_target
  else
    mk_list=$(git rev-list "$1..$mk_target" 2>/dev/null) || die "bad range: $1..$mk_target"
  fi
  [ -n "$mk_list" ] || mk_list=$mk_target
  MARKED=0
  for c in $mk_list; do
    if passed_sha "$c"; then continue; fi
    printf '%s %s\n' "$c" "$(patch_id "$c")" >> "$PASSED"
    MARKED=$((MARKED + 1))
  done
}

cmd_mark_pass() {
  [ $# -ge 2 ] || die "usage: mark-pass FROM TARGET"
  need_head
  if [ "$2" = WORKTREE ]; then
    # HEAD alone did not pass, so no commit is marked: the state is kept until it gets committed
    if [ -f "$CURRENT/state" ]; then warn_if_moved; else take_snapshot "$CURRENT"; fi
    mkdir -p "$STATES" || die "cannot create $STATES"
    mp_ref=$(st_get "$CURRENT/state" ref)
    mp_id=$({ echo "ref=$mp_ref"; st_lines "$CURRENT/state"; } | git hash-object --stdin)
    { echo "ref=$mp_ref"; echo "pass_from=$1"; st_lines "$CURRENT/state"; } > "$STATES/$mp_id" || die "cannot write $STATES/$mp_id"
    ls -t "$STATES" | sed -n '11,$p' | while IFS= read -r f; do rm -f "$STATES/$f"; done
    echo "MARKED=0"
    echo "STATE_PASSED=$mp_id"
    echo "PASSED_FILE=$(native "$STATES/$mp_id")"
    return 0
  fi
  mark_commits "$1" "$2"
  echo "MARKED=$MARKED"
  echo "PASSED_FILE=$(native "$PASSED")"
}

cmd_status() {
  need_head
  HEAD_SHA=$(git rev-parse HEAD)
  echo "HEAD=$HEAD_SHA"
  r=$(json_get result)
  echo "LAST_RESULT=${r:-none}"
  echo "LAST_MODE=$(json_get mode)"
  echo "LAST_ROUND=$(json_get round)"
  echo "LAST_PLAN=$(json_get plan)"
  echo "LAST_TARGET=$(json_get target)"
  echo "LAST_REPORT=$(json_get report)"
  if [ "$r" = needs_fix ]; then st_h=$(json_get handoff); echo "HANDOFF=${st_h:-$(native "$HANDOFF")}"; fi
  compute_range ""
  if passed_sha "$HEAD_SHA" || [ "$MATCHED_COMMIT" = "$HEAD_SHA" ]; then echo "HEAD_PASSED=yes"; else echo "HEAD_PASSED=no"; fi
  if [ "$DIRTY" = no ]; then
    echo "WORKTREE_CLEAN=yes"
  else
    echo "WORKTREE_CLEAN=no"
    if [ "$MODE" = already_passed ]; then echo "WORKTREE_PASSED=yes"; else echo "WORKTREE_PASSED=no"; fi
  fi
  echo "NEXT_MODE=$MODE"
  case "$MODE" in
    fix_check|fix_pending) ;;
    already_passed) echo "UNREVIEWED_COMMITS=0" ;;
    *) if [ "$BASE" = "$EMPTY_TREE" ]; then n=1; else n=$(git rev-list --count "$BASE..$HEAD_SHA" 2>/dev/null || echo 0); fi
       echo "UNREVIEWED_COMMITS=$n" ;;
  esac
  if git rev-parse -q --verify '@{upstream}' >/dev/null 2>&1; then
    echo "UNPUSHED_COMMITS=$(git rev-list --count '@{upstream}..HEAD')"
  else
    echo "UNPUSHED_COMMITS=unknown"
  fi
}

cmd_export() {
  [ $# -ge 2 ] || die "usage: export COMMIT DIR"
  git rev-parse -q --verify "$1^{commit}" >/dev/null 2>&1 || die "bad commit: $1"
  mkdir -p "$2" || die "cannot create $2"
  git archive --format=tar "$1" | tar -xf - -C "$2" || die "export failed"
  echo "EXPORTED_TO=$(native "$2")"
}

cmd_report_path() {
  tier=${1:-T1}
  mkdir -p "$STATE_DIR/reports" || die "cannot create $STATE_DIR/reports"
  echo "REPORT=$(native "$STATE_DIR/reports/$(date +%Y%m%d-%H%M%S)-$tier.md")"
  echo "LAST_JSON=$(native "$LAST")"
  echo "HANDOFF=$(native "$HANDOFF")"
  echo "BACKLOG=$(native "$STATE_DIR/backlog.md")"
  echo "LOG=$(native "$STATE_DIR/log.jsonl")"
  echo "NOW=$(date +%Y-%m-%dT%H:%M:%S%z)"
}

cmd_paths() {
  echo "REPO_ROOT=$(native "$TOP")"
  echo "STATE_DIR=$(native "$STATE_DIR")"
  echo "REVIEWED=$(native "$REVIEWED")"
  echo "HANDOFF=$(native "$HANDOFF")"
  echo "FIX_DIFF=$(native "$FIX_DIFF")"
  echo "ROUNDS_DIR=$(native "$ROUNDS")"
  echo "PROFILE=$(native "$PROFILE")"
  if [ -f "$PROFILE" ]; then echo "PROFILE_EXISTS=yes"; else echo "PROFILE_EXISTS=no"; fi
  echo "SKILL_DIR=$(native "$SKILL_DIR")"
}

cmd_profile_init() {
  if [ -f "$PROFILE" ]; then
    echo "PROFILE_CREATED=no"
  else
    mkdir -p "$(dirname "$PROFILE")" || die "cannot create $(dirname "$PROFILE")"
    cp "$SKILL_DIR/templates/review-profile.example.yml" "$PROFILE" || die "cannot create $PROFILE"
    echo "PROFILE_CREATED=yes"
  fi
  echo "PROFILE=$(native "$PROFILE")"
}

# ---- relay directory --------------------------------------------------------
# Lets each review role run in a different tool or session. Files in the directory:
#   task.md                range, tier, security flag, intent       (relay-init)
#   reviewer.md, security-reviewer.md, refuter.md   role results    (relay-seal)
#   report.md              copy of the latest report; every fix check round reseals it
# A task may cover uncommitted changes (target: WORKTREE): its "state" pins their
# content, and no role doc can be sealed once the work tree has moved away from it.
# Every file starts with a front matter block: "---", "key: value" lines, "---".
# relay-seal writes the keys below and keeps the others (harness, model, ...).
# A doc's inputs are the docs it was built from, as NAME@<hash of their body>,
# so a doc whose inputs changed later shows up as stale.
SEAL_KEYS='^(gate-relay|role|mode|base|target|inputs|result|sealed)$'
BOM=$(printf '\357\273\277')

short() { printf '%.7s' "$1"; }

abs_path() {  # absolute POSIX path; accepts C:\x, C:/x, ~/x and relative paths
  p=$(printf '%s' "$1" | tr '\\' '/')
  case "$p" in '~') p=$HOME ;; '~/'*) p="$HOME/${p#??}" ;; esac
  if command -v cygpath >/dev/null 2>&1; then p=$(cygpath -u "$p"); fi
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  while [ "$p" != / ] && [ "${p%/}" != "$p" ]; do p=${p%/}; done
  printf '%s\n' "$p"
}

# The fm_* readers ignore a UTF-8 BOM and CR line ends.
fm_has() {  # does FILE start with a front matter block?
  awk -v bom="$BOM" '
    { sub(/\r$/, "") }
    NR == 1 && bom != "" && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    NR == 1 { found = ($0 == "---"); exit }
    END { exit !found }' "$1"
}

fm_closed() {  # false when FILE opens a front matter block that never closes
  awk -v bom="$BOM" '
    { sub(/\r$/, "") }
    NR == 1 && bom != "" && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    NR == 1 { if ($0 != "---") exit; open = 1; next }
    $0 == "---" { open = 0; exit }
    END { exit open }' "$1"
}

fm_get() {  # fm_get FILE KEY: the value of a top-level KEY in the front matter
  awk -v k="$2" -v bom="$BOM" -v q="'" '
    { sub(/\r$/, "") }
    NR == 1 && bom != "" && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    /^[^ \t]/ {
      i = index($0, ":"); if (i == 0) next
      key = substr($0, 1, i - 1); sub(/[ \t]+$/, "", key)
      if (key != k) next
      v = substr($0, i + 1); gsub(/^[ \t]+|[ \t]+$/, "", v)
      f = substr(v, 1, 1)
      if (length(v) >= 2 && (f == "\"" || f == q) && substr(v, length(v), 1) == f) v = substr(v, 2, length(v) - 2)
      print v; exit
    }' "$1"
}

fm_extra() {  # the front matter lines relay-seal keeps (everything but SEAL_KEYS)
  awk -v bom="$BOM" -v keys="$SEAL_KEYS" '
    { sub(/\r$/, "") }
    NR == 1 && bom != "" && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    /^[ \t]*$/ { next }
    /^[^ \t]/ { i = index($0, ":"); key = i ? substr($0, 1, i - 1) : $0; sub(/[ \t]+$/, "", key); drop = (key ~ keys) }
    !drop { print }' "$1"
}

fm_body() {  # the text after the front matter (the whole file when there is none)
  awk -v bom="$BOM" '
    { sub(/\r$/, "") }
    NR == 1 && bom != "" && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    NR == 1 && $0 == "---" { fm = 1; next }
    fm { if ($0 == "---") fm = 0; next }
    { print }' "$1"
}

body_id() { fm_body "$1" | git hash-object --stdin | cut -c1-12; }

count_candidates() {  # [Important] / [Nit] / [Pre-existing] lines in a review doc
  fm_body "$1" | grep -cE '^[[:space:]>*-]*([0-9]+[.)][[:space:]]*)?\[(Important|Nit|Pre-existing)\]'
}

inputs_of() {  # inputs_of NAME ID ...: "NAME@ID" for every non-empty ID
  io_out=""
  while [ $# -ge 2 ]; do
    if [ -n "$2" ]; then io_out="$io_out $1@$2"; fi
    shift 2
  done
  printf '%s\n' "${io_out# }"
}

canon() {  # one spelling per location, for comparing paths
  # Git for Windows mounts some folders twice (e.g. /tmp and /c/Users/.../Temp), so compare
  # the Windows form, case-folded.
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$(abs_path "$1")" | tr 'A-Z' 'a-z'; else abs_path "$1"; fi
}

in_worktree() {  # in_worktree PATH: inside the work tree, and not inside the git dir?
  iw_p=$(canon "$1"); iw_top=$(canon "$TOP"); iw_git=$(canon "$GIT_DIR_ABS")
  case "$iw_p/" in "$iw_git"/*) return 1 ;; "$iw_top"/*) return 0 ;; esac
  return 1
}

relay_load() {  # relay_load DIR: sets RD, TASK_FILE, TASK (missing | incomplete | ready) and T_*
  RD=$(abs_path "$1")
  if [ -e "$RD" ] && [ ! -d "$RD" ]; then die "$(native "$RD") is not a directory"; fi
  TASK_FILE="$RD/task.md"
  T_MODE=""; T_BASE=""; T_TARGET=""; T_PASS_FROM=""; T_TIER=""; T_SECURITY=""; T_STATE=""
  if [ ! -f "$TASK_FILE" ]; then TASK=missing; return 0; fi
  fm_closed "$TASK_FILE" || die "the front matter of $(native "$TASK_FILE") is not closed"
  if [ "$(fm_get "$TASK_FILE" gate-relay)" != 1 ] || [ "$(fm_get "$TASK_FILE" role)" != task ]; then
    die "$(native "$TASK_FILE") is not a /gate relay task"
  fi
  T_MODE=$(fm_get "$TASK_FILE" mode)
  T_BASE=$(fm_get "$TASK_FILE" base)
  T_TARGET=$(fm_get "$TASK_FILE" target)
  T_PASS_FROM=$(fm_get "$TASK_FILE" pass_from)
  T_TIER=$(fm_get "$TASK_FILE" tier)
  T_SECURITY=$(fm_get "$TASK_FILE" security)
  T_STATE=$(fm_get "$TASK_FILE" state)
  [ "$T_MODE" = full ] || die "bad mode in $(native "$TASK_FILE"): $T_MODE (a relay task is a full review)"
  if [ -z "$T_BASE" ] || [ -z "$T_TARGET" ]; then die "$(native "$TASK_FILE") has no base or target"; fi
  [ -n "$T_PASS_FROM" ] || T_PASS_FROM=$T_BASE
  for rl_c in "$T_TARGET" "$T_BASE" "$T_PASS_FROM"; do
    if [ "$rl_c" != "$EMPTY_TREE" ] && [ "$rl_c" != WORKTREE ] && ! git rev-parse -q --verify "$rl_c^{commit}" >/dev/null 2>&1; then
      die "commit $rl_c from $(native "$TASK_FILE") is not in this repository (wrong repository, or fetch it first)"
    fi
  done
  if [ "$T_TARGET" = WORKTREE ] && [ -z "$T_STATE" ]; then die "$(native "$TASK_FILE") covers uncommitted changes but has no state"; fi
  TASK=ready
  case "$T_TIER" in T0|T1|T2|T3) ;; *) TASK=incomplete ;; esac
  case "$T_SECURITY" in yes|no|skipped) ;; *) TASK=incomplete ;; esac
  if fm_body "$TASK_FILE" | grep -qE 'TODO-(INTENT|TIER-REASON)'; then TASK=incomplete; fi
}

relay_use_task() {  # relay_use_task [COMMIT | A..B]: take the range from task.md; an argument must agree
  if [ -n "${1:-}" ]; then
    compute_range "$1"
    if [ "$BASE" != "$T_BASE" ] || [ "$TARGET" != "$T_TARGET" ]; then
      die "$(native "$TASK_FILE") is for $(short "$T_BASE")..$(short "$T_TARGET"), not $1; use another directory for another range"
    fi
  fi
  HEAD_SHA=$(git rev-parse HEAD)
  if wt_dirty; then DIRTY=yes; else DIRTY=no; fi
  MODE=$T_MODE; BASE=$T_BASE; TARGET=$T_TARGET; PASS_FROM=$T_PASS_FROM
  STATE_SAME=""
  if [ "$TARGET" = WORKTREE ]; then
    WT=yes
    if [ "$(content_id "$BASE")" = "$T_STATE" ]; then STATE_SAME=yes; else STATE_SAME=no; fi
  else
    WT=no
  fi
}

doc_state() {  # doc_state NAME: missing | done | invalid:<reason>, judged from the file alone
  ds_f="$RD/$1.md"
  if [ ! -f "$ds_f" ]; then echo missing; return 0; fi
  if ! fm_closed "$ds_f"; then echo "invalid:the front matter is not closed"; return 0; fi
  if [ "$(fm_get "$ds_f" gate-relay)" != 1 ]; then echo "invalid:not sealed, run relay-seal"; return 0; fi
  if [ "$(fm_get "$ds_f" role)" != "$1" ]; then echo "invalid:its role is not $1"; return 0; fi
  if [ "$(fm_get "$ds_f" base)" != "$T_BASE" ] || [ "$(fm_get "$ds_f" target)" != "$T_TARGET" ]; then
    echo "invalid:it is for another range than task.md"; return 0
  fi
  echo done
}

relay_scan() {  # sets S_REV S_SEC S_REF S_REP, IN_REFUTER, IN_REPORT, CANDS
  S_REV=$(doc_state reviewer)
  S_SEC=$(doc_state security-reviewer)
  ID_REV=""; ID_SEC=""; ID_REF=""
  if [ "$S_REV" = done ]; then ID_REV=$(body_id "$RD/reviewer.md"); fi
  if [ "$S_SEC" = done ]; then ID_SEC=$(body_id "$RD/security-reviewer.md"); fi
  IN_REFUTER=$(inputs_of reviewer "$ID_REV" security-reviewer "$ID_SEC")
  S_REF=$(doc_state refuter)
  if [ "$S_REF" = done ]; then
    if [ "$(fm_get "$RD/refuter.md" inputs)" = "$IN_REFUTER" ]; then ID_REF=$(body_id "$RD/refuter.md"); else S_REF=stale; fi
  fi
  IN_REPORT=$(inputs_of reviewer "$ID_REV" security-reviewer "$ID_SEC" refuter "$ID_REF")
  S_REP=$(doc_state report)
  if [ "$S_REP" = done ] && [ "$(fm_get "$RD/report.md" inputs)" != "$IN_REPORT" ]; then S_REP=stale; fi
  CANDS=0
  if [ "$S_REV" = done ]; then CANDS=$((CANDS + $(count_candidates "$RD/reviewer.md"))); fi
  if [ "$S_SEC" = done ]; then CANDS=$((CANDS + $(count_candidates "$RD/security-reviewer.md"))); fi
}

relay_next() {  # the suggested next step, from relay_scan
  if [ "$TASK" = incomplete ]; then echo task; return 0; fi
  if [ "$S_REP" = done ]; then
    # the review is finished; a needs_fix report moves on to the fix loop
    if [ "$(fm_get "$RD/report.md" result)" = needs_fix ]; then echo fix; else echo done; fi
    return 0
  fi
  if [ "$T_TARGET" = WORKTREE ] && [ "$STATE_SAME" != yes ]; then echo changed; return 0; fi
  if [ "$T_TIER" != T0 ]; then
    if [ "$S_REV" != done ]; then echo reviewer; return 0; fi
    # only a security review the task requires blocks the next step; skipped ones do not
    if [ "$T_SECURITY" = yes ] && [ "$S_SEC" != done ]; then echo security-reviewer; return 0; fi
  fi
  if [ "$CANDS" -gt 0 ] && [ "$S_REF" != done ]; then echo refuter; return 0; fi
  echo finish
}

print_doc() {  # print_doc KEY STATE
  echo "DOC_$1=${2%%:*}"
  case "$2" in invalid:*) echo "DOC_$1_NOTE=${2#invalid:}" ;; esac
}

print_relay() {
  echo "RELAY_DIR=$(native "$RD")"
  echo "TASK=$TASK"
  echo "TASK_FILE=$(native "$TASK_FILE")"
  if in_worktree "$RD"; then echo "WARNING=the relay directory is inside the work tree; keep its files out of your commits"; fi
  if [ "$TASK" = missing ]; then
    case "$MODE" in full) echo "NEXT=init" ;; fix_check|fix_pending) echo "NEXT=fix" ;; *) echo "NEXT=none" ;; esac
    return 0
  fi
  echo "TIER=$T_TIER"
  echo "SECURITY=$T_SECURITY"
  if [ "$T_TARGET" = WORKTREE ]; then
    if [ "$STATE_SAME" = yes ]; then echo "STATE=same"; else echo "STATE=changed"; fi
  fi
  relay_scan
  print_doc REVIEWER "$S_REV"
  print_doc SECURITY_REVIEWER "$S_SEC"
  print_doc REFUTER "$S_REF"
  print_doc REPORT "$S_REP"
  case "$S_REP" in done|stale) echo "REPORT_RESULT=$(fm_get "$RD/report.md" result)" ;; esac
  echo "CANDIDATES=$CANDS"
  echo "NEXT=$(relay_next)"
}

cmd_relay() {
  [ $# -ge 1 ] || die "usage: relay DIR [COMMIT | A..B]"
  need_head
  relay_load "$1"
  if [ "$TASK" = missing ]; then compute_range "${2:-}"; else relay_use_task "${2:-}"; fi
  take_snapshot "$CURRENT"
  print_range
  print_relay
}

cmd_relay_init() {
  [ $# -ge 3 ] || die "usage: relay-init DIR TIER yes|no|skip [COMMIT | A..B]"
  need_head
  ri_tier=$2
  case "$ri_tier" in T0|T1|T2|T3) ;; *) die "bad tier: $ri_tier (use T0, T1, T2 or T3)" ;; esac
  case "$3" in
    yes|no) ri_sec=$3 ;;
    skip|skipped) ri_sec=skipped ;;
    *) die "bad security flag: $3 (use yes, no or skip)" ;;
  esac
  # T3 always needs a security review; only an explicit skip leaves it out
  if [ "$ri_tier" = T3 ] && [ "$ri_sec" = no ]; then ri_sec=yes; fi
  relay_load "$1"
  [ "$TASK" = missing ] || die "$(native "$TASK_FILE") already exists; read it with relay"
  compute_range "${4:-}"
  case "$MODE" in
    full) ;;
    fix_check|fix_pending) die "a fix is still open (last result needs_fix): check it with /gate first, or give an explicit range" ;;
    *) die "nothing to review: MODE=$MODE" ;;
  esac
  ri_state=""
  if [ "$TARGET" = WORKTREE ]; then
    # files in the relay directory would show up as uncommitted changes and move the state
    if in_worktree "$RD" && ! gitw check-ignore -q -- "$(native "$RD")/task.md" 2>/dev/null; then
      die "$(native "$RD") is inside the work tree and the range covers uncommitted changes; use a directory outside the work tree"
    fi
    ri_state=$(content_id "$BASE")
  fi
  mkdir -p "$RD" || die "cannot create $(native "$RD")"
  ( set -C
    {
      echo '---'
      echo 'gate-relay: 1'
      echo 'role: task'
      echo "repo: $REPO_NAME"
      echo "mode: $MODE"
      echo "base: $BASE"
      echo "target: $TARGET"
      if [ "$TARGET" = WORKTREE ]; then
        echo "head: $HEAD_SHA"
        echo "state: $ri_state"
      fi
      echo "pass_from: $PASS_FROM"
      echo "tier: $ri_tier"
      echo "security: $ri_sec"
      echo "created: $(date +%Y-%m-%dT%H:%M:%S%z)"
      echo '---'
      echo
      echo '# /gate 接力任务'
      echo
      echo '范围、档位（tier）和是否需要安全审查（security：yes 需要，no 不需要，skipped 需要但用户跳过）以上面的文件头为准。'
      if [ "$TARGET" = WORKTREE ]; then
        echo 'target 是 WORKTREE：范围包含工作区里未提交的改动，state 是这份内容的指纹。工作区变了之后就不能再接着跑角色，需要换一个新的接力目录。'
      fi
      echo
      echo '## 提交'
      echo
      ri_commits=$(commit_list)
      if [ -n "$ri_commits" ]; then printf '%s\n' "$ri_commits" | sed 's/^/- /'; else echo '（没有新提交）'; fi
      if [ "$TARGET" = WORKTREE ]; then
        echo
        echo '## 未提交的改动'
        echo
        state_lines "$HEAD_SHA" | awk -F '\t' '{ print "- " $1 " " $3 }'
      fi
      echo
      echo '## 意图'
      echo
      echo 'TODO-INTENT'
      echo
      echo '## 判档理由'
      echo
      echo 'TODO-TIER-REASON'
    } > "$TASK_FILE"
  ) 2>/dev/null || die "cannot create $(native "$TASK_FILE")"
  relay_load "$1"
  relay_use_task ""
  take_snapshot "$CURRENT"
  print_range
  print_relay
}

cmd_relay_seal() {
  [ $# -ge 2 ] || die "usage: relay-seal DIR ROLE [SRC]"
  need_head
  relay_load "$1"
  case "$TASK" in
    missing) die "no task.md in $(native "$RD"); create it with relay-init" ;;
    incomplete) die "$(native "$TASK_FILE") is incomplete: fill in tier, security, TODO-INTENT and TODO-TIER-REASON" ;;
  esac
  rs_role=$2
  case "$rs_role" in
    reviewer|security-reviewer|refuter)
      if [ "$T_TARGET" = WORKTREE ] && [ "$(content_id "$T_BASE")" != "$T_STATE" ]; then
        die "the work tree changed since $(native "$TASK_FILE") was created; start over in a new relay directory"
      fi ;;
    report) ;;
    *) die "unknown role: $rs_role (use reviewer, security-reviewer, refuter or report)" ;;
  esac
  rs_doc="$RD/$rs_role.md"
  rs_src=$rs_doc
  if [ $# -ge 3 ]; then rs_src=$(abs_path "$3"); fi
  [ -f "$rs_src" ] || die "missing $(native "$rs_src")"
  fm_closed "$rs_src" || die "the front matter of $(native "$rs_src") is not closed"
  relay_scan
  rs_mark=""; rs_inputs=""; rs_result=""
  case "$rs_role" in
    reviewer|security-reviewer) rs_mark='候选' ;;
    refuter)
      rs_mark='复核'
      [ -n "$IN_REFUTER" ] || die "there is no sealed reviewer.md or security-reviewer.md to refute"
      rs_inputs=$IN_REFUTER ;;
    report)
      rs_inputs=$IN_REPORT
      rs_result=$(fm_body "$rs_src" | awk 'NF { print; exit }' | grep -oE 'needs_decision|needs_fix|verify_failed|pass' | head -n 1)
      [ -n "$rs_result" ] || die "the first line of the report must give the result: pass, needs_fix, needs_decision or verify_failed"
      if [ "$rs_result" != verify_failed ] && [ "$CANDS" -gt 0 ] && [ "$S_REF" != done ]; then
        die "refuter.md is ${S_REF%%:*}: refute the candidates before sealing the report"
      fi ;;
  esac
  if [ -n "$rs_mark" ] && ! fm_body "$rs_src" | grep -qE "^[[:space:]>*_-]*$rs_mark[*_]*[[:space:]]*(:|：)"; then
    die "$(native "$rs_src") has no line starting with $rs_mark：; paste the role's whole final message"
  fi
  rs_tmp="$rs_doc.tmp$$"
  if {
    echo '---'
    echo 'gate-relay: 1'
    echo "role: $rs_role"
    echo "mode: $T_MODE"
    echo "base: $T_BASE"
    echo "target: $T_TARGET"
    case "$rs_role" in refuter|report) echo "inputs:${rs_inputs:+ $rs_inputs}" ;; esac
    if [ -n "$rs_result" ]; then echo "result: $rs_result"; fi
    echo "sealed: $(date +%Y-%m-%dT%H:%M:%S%z)"
    fm_extra "$rs_src"
    echo '---'
    fm_has "$rs_src" || echo
    fm_body "$rs_src"
  } > "$rs_tmp" && mv -f "$rs_tmp" "$rs_doc"; then :; else
    rm -f "$rs_tmp"
    die "cannot write $(native "$rs_doc")"
  fi
  echo "SEALED=$(native "$rs_doc")"
  echo "ID=$(body_id "$rs_doc")"
  if [ -n "$rs_inputs" ]; then echo "INPUTS=$rs_inputs"; fi
  if [ -n "$rs_result" ]; then echo "RESULT=$rs_result"; fi
  relay_scan
  if [ "$T_TARGET" = WORKTREE ]; then
    if [ "$(content_id "$T_BASE")" = "$T_STATE" ]; then STATE_SAME=yes; else STATE_SAME=no; fi
  fi
  echo "NEXT=$(relay_next)"
}

cmd=${1:-}
if [ $# -gt 0 ]; then shift; fi
case "$cmd" in
  range) cmd_range "$@" ;;
  changed-lines) cmd_changed_lines "$@" ;;
  in-changed) cmd_in_changed "$@" ;;
  save-state) cmd_save_state ;;
  mark-pass) cmd_mark_pass "$@" ;;
  status) cmd_status ;;
  export) cmd_export "$@" ;;
  report-path) cmd_report_path "$@" ;;
  paths) cmd_paths ;;
  profile-init) cmd_profile_init ;;
  relay) cmd_relay "$@" ;;
  relay-init) cmd_relay_init "$@" ;;
  relay-seal) cmd_relay_seal "$@" ;;
  *) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 2 ;;
esac
