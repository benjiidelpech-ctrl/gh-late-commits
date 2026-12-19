#!/usr/bin/env bash
# Offline test runner for gh-late-commits: a fake gh (test/bin/gh) serves fixtures that this
# file builds, one directory per case. No network, no token. One PASS or FAIL line per check;
# exit 0 only if every check passes. TOOL=path tests another copy of the tool (mutation runs).
set -u
cd "$(dirname "$0")/.."
ROOT=$PWD
TOOL=${TOOL:-$ROOT/gh-late-commits}
export PATH="$ROOT/test/bin:$PATH"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/late-commits-test.XXXXXX")
trap '[ -n "${KEEP:-}" ] || rm -rf "$WORK"' EXIT

npass=0
nfail=0
CASE=""
D=""
OUT=""
RC=""
LOG=""
ESC=$'\x1b'

ok() { npass=$((npass + 1)); echo "PASS $CASE: $1"; }
bad() { nfail=$((nfail + 1)); echo "FAIL $CASE: $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | head -12 | sed 's/^/    /'; }

# ------------------------------------------------------------- fixture builders ---
sha() { printf '%s' "$1" | shasum | cut -c1-40; }
new_case() {
  CASE=$1; D="$WORK/$1"
  mkdir -p "$D/api" "$D/gql"; : >"$D/nodes.jsonl"; : >"$D/log"
  rate 4000 4000
  ARGS=(-R o/r)
}
rate() {
  jq -n --argjson c "$1" --argjson g "$2" \
    '{resources: {core: {remaining: $c, reset: 1797653060}, graphql: {remaining: $g, reset: 1797653228}}}' >"$D/api/rate_limit.json"
}
# node NUM BRANCH OIDNAME TIPNAME|gone|same  (knobs: BASE MERGED HREPO DEFB OPEN CROSS)
node() {
  local tip headref
  case "$4" in
    gone) headref=null ;;
    same) headref=$(jq -n --arg t "$(sha "$3")" --argjson o "${OPEN:-0}" '{target: {oid: $t}, associatedPullRequests: {totalCount: $o}}') ;;
    *) headref=$(jq -n --arg t "$(sha "$4")" --argjson o "${OPEN:-0}" '{target: {oid: $t}, associatedPullRequests: {totalCount: $o}}') ;;
  esac
  jq -nc --argjson n "$1" --arg b "$2" --arg oid "$(sha "$3")" --argjson hr "$headref" \
    --arg base "${BASE:-main}" --arg merged "${MERGED:-2026-12-10T10:00:00Z}" \
    --arg hrepo "${HREPO:-o/r}" --arg defb "${DEFB:-main}" --argjson cross "${CROSS:-false}" '
    {number: $n, url: "https://github.com/o/r/pull/\($n)", mergedAt: $merged, baseRefName: $base,
     headRefName: $b, headRefOid: $oid, isCrossRepository: $cross,
     headRepository: {nameWithOwner: $hrepo, defaultBranchRef: {name: $defb}}, headRef: $hr}' >>"$D/nodes.jsonl"
}
mkprs() { # mkprs [TOTAL]
  jq -s --argjson t "${1:--1}" '{data: {repository: {pullRequests: {totalCount: (if $t < 0 then length else $t end), pageInfo: {hasNextPage: false, endCursor: null}, nodes: .}}}}' "$D/nodes.jsonl" >"$D/gql/prs.json"
}
fx() { printf '%s\n' "$2" >"$D/api/${1//\//__}.json"; } # fx ENDPOINT BODY
fxerr() { printf '%s\n' "$2" >"$D/api/${1//\//__}.err"; }
# cm NAME DATE TITLE [NPARENTS] [AUTHORDATE] [AUTHOR]: one commit as the API returns it
cm() {
  jq -nc --arg s "$(sha "$1")" --arg d "$2" --arg t "$3" --argjson np "${4:-1}" --arg ad "${5:-$2}" --arg an "${6:-Dev One}" '
    {sha: $s, parents: [range(0; $np) | {sha: "0000000000000000000000000000000000000000"}],
     commit: {message: $t, author: {name: $an, date: $ad}, committer: {date: $d}}}'
}
# cmpfx REPO FROM TO STATUS TOTAL COMMIT...
cmpfx() {
  local repo=$1 from=$2 to=$3 st=$4 total=$5; shift 5
  fx "repos/$repo/compare/$from...$to" "$(printf '%s\n' "$@" | jq -s --arg s "$st" --argjson t "$total" '{status: $s, ahead_by: $t, behind_by: 0, total_commits: $t, commits: .}')"
}
commitfx() { # commitfx REPO SHA FILE...
  local repo=$1 s=$2; shift 2
  fx "repos/$repo/commits/$s" "$(printf '%s\n' "$@" | jq -R '{filename: .}' | jq -s '{sha: "x", files: .}')"
}
blobs() { printf '%s\n' "$3" >"$D/gql/blobs__${1%%/*}__${1#*/}__${2//\//__}.json"; } # blobs REPO REV JSON

# The common scenario: PR 10 on feat/x, one late commit L1 touching src/a.txt, content differs on base.
scenario_basic() {
  node 10 feat/x oid10 tip10; mkprs
  cmpfx o/r "$(sha oid10)" "$(sha tip10)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'Fix typo in docs')"
  cmpfx o/r main "$(sha tip10)" ahead 2 "$(cm P1 2026-12-10T09:00:00Z 'PR work')" "$(cm L1 2026-12-10T12:30:00Z 'Fix typo in docs')"
  commitfx o/r "$(sha L1)" src/a.txt
  blobs o/r "$(sha tip10)" '{"src/a.txt":"blob-new"}'
  blobs o/r refs/heads/main '{"src/a.txt":"blob-old"}'
}

# ------------------------------------------------------------------ assertions ---
run() { # run [EXTRA ARGS]: runs the tool on the fixtures of the current case
  LOG="$D/log"; : >"$LOG"
  OUT=$(env FAKE_GH_DIR="$D" FAKE_GH_LOG="$LOG" "$TOOL" "${ARGS[@]}" "$@" 2>&1)
  RC=$?
}
t_rc() { if [ "$RC" = "$1" ]; then ok "exit code $1"; else bad "exit code: want $1, got $RC" "$OUT"; fi; }
t_has() { if printf '%s\n' "$OUT" | grep -qF -- "$1"; then ok "output has: $1"; else bad "output lacks: $1" "$OUT"; fi; }
t_hasnt() { if printf '%s\n' "$OUT" | grep -qF -- "$1"; then bad "output has (unwanted): $1" "$OUT"; else ok "output lacks: $1"; fi; }
t_first() { local l; l=$(printf '%s\n' "$OUT" | head -1); if [ "$l" = "$1" ]; then ok "first line: $1"; else bad "first line: want '$1', got '$l'" "$OUT"; fi; }
t_log_has() { if grep -qF -- "$1" "$LOG"; then ok "request made: $1"; else bad "request not made: $1" "$(cat "$LOG")"; fi; }
t_log_hasnt() { if grep -qF -- "$1" "$LOG"; then bad "request made (unwanted): $1" "$(grep -F -- "$1" "$LOG")"; else ok "no request: $1"; fi; }
t_readonly() { if grep -q '^REFUSED' "$LOG"; then bad "a write request was attempted" "$(grep '^REFUSED' "$LOG")"; else ok "read-only: no write request"; fi; }
t_nosecret_ctrl() { # no control character other than newline in the output
  if printf '%s' "$OUT" | LC_ALL=C grep -q "[$(printf '\001-\011\013-\037\177')]"; then bad "control character in the output" "$(printf '%s' "$OUT" | od -c | head -5)"; else ok "no control character in the output"; fi
}

# =========================================================== rule by rule cases ===

# --- algorithm 1-3: a late commit on a surviving branch is reported
new_case late_commit
scenario_basic; run
t_first "LATE COMMITS: 1 branch"; t_rc 1; t_readonly
t_has "BRANCH feat/x  (PR #10 https://github.com/o/r/pull/10)"
t_has "merged        2026-12-10T10:00:00Z into main"
t_has "first late    2026-12-10T12:30:00Z, 2h30m0s after the merge"
t_has "$(sha L1 | cut -c1-10)  Fix typo in docs  [Dev One, 2026-12-10T12:30:00Z]"
t_has "files         1 touched: src/a.txt"
t_has "1 of 1 touched file(s) have different content on main"
t_has "git fetch origin main feat/x && git switch -c <new> origin/main && git cherry-pick $(sha L1 | cut -c1-10)"
t_has "committer date of each commit, not the time of the push"
t_has "A change copied by hand and edited afterwards"
t_hasnt "lost"
t_has "scope        checked 1 of 1 merged PRs"
t_has "cost         "
t_log_has "GET repos/o/r/compare/$(sha oid10)...$(sha tip10)"
t_log_has "GET repos/o/r/compare/main...$(sha tip10)"

# --- nothing: branches deleted or unchanged
new_case none_found
node 1 a oid1 gone; node 2 b oid2 same; node 3 c oid3 gone; mkprs; run
t_first "NONE FOUND in the 3 merged PRs checked"; t_rc 0
t_has "3 merged PRs whose branch is deleted or still at the merged head"
t_log_hasnt "compare"

# --- merged PR whose branch was deleted at merge then recreated by a late push: headRef carries the NEW tip
new_case deleted_then_recreated
scenario_basic; run
t_rc 1; t_has "feat/x"
# (a deleted branch is headRef=null, see none_found; a recreated one is read by name: the fixture shape is the one the real API returns)

# --- the bound is shown, and the list is read in pages
new_case limit_bound
for i in 1 2 3 4 5; do node "$i" "b$i" "oid$i" gone; done; mkprs 4312
ARGS=(-R o/r --limit 3); run
t_first "NONE FOUND in the 3 merged PRs checked"; t_has "checked 3 of 4312 merged PRs"; t_log_has "GRAPHQL prs first=3"
new_case pagination
for i in $(seq 1 130); do node "$i" "b$i" "oid$i" gone; done; mkprs
ARGS=(-R o/r --limit 120); run
t_first "NONE FOUND in the 120 merged PRs checked"; t_has "checked 120 of 130 merged PRs"; t_log_has "GRAPHQL prs first=100 after="; t_log_has "first=20 after=c100"; t_log_hasnt "after=c120"; t_has "(--limit 120)"
new_case default_limit
for i in $(seq 1 130); do node "$i" "b$i" "oid$i" gone; done; mkprs
run; t_has "checked 100 of 130 merged PRs"; t_has "(--limit 100)"

# --- rule 2: only the most recent merged PR per branch; a branch shared by 4 PRs gives one signal at most
new_case shared_branch
node 101 shared/x oid101 tip; MERGED=2026-12-05T10:00:00Z node 102 shared/x oid102 tip
MERGED=2026-12-06T10:00:00Z node 103 shared/x oid103 tip; MERGED=2026-12-08T10:00:00Z node 104 shared/x oid104 tip; mkprs
cmpfx o/r "$(sha oid101)" "$(sha tip)" ahead 1 "$(cm L1 2026-12-11T12:30:00Z 'late')"
cmpfx o/r main "$(sha tip)" ahead 1 "$(cm L1 2026-12-11T12:30:00Z 'late')"
commitfx o/r "$(sha L1)" f.txt
blobs o/r "$(sha tip)" '{"f.txt":"n"}'; blobs o/r refs/heads/main '{"f.txt":"o"}'; run
t_first "LATE COMMITS: 1 branch"; t_has "PR #101"; t_hasnt "PR #102 "; t_hasnt "PR #103 "
t_has "3 PRs whose branch also carries a more recent merged PR"
t_log_has "compare/$(sha oid101)...$(sha tip)"; t_log_hasnt "compare/$(sha oid102)"; t_log_hasnt "compare/$(sha oid103)"
new_case shared_branch_latest_is_tip
MERGED=2026-12-05T10:00:00Z node 201 shared/y oid201 tipy; MERGED=2026-12-08T10:00:00Z node 202 shared/y tipy same; mkprs; run
t_first "NONE FOUND in the 2 merged PRs checked"; t_log_hasnt "compare"
new_case identical_tip_costs_one_request
node 5 same/t oid5 tip5; mkprs
cmpfx o/r "$(sha oid5)" "$(sha tip5)" identical 0; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_log_hasnt "compare/main..."; t_has "1 REST + 1 GraphQL requests"
new_case same_name_other_fork
node 301 same/n oid301 t301; HREPO=fork/r CROSS=true node 302 same/n oid302 t302; mkprs
cmpfx o/r "$(sha oid301)" "$(sha t301)" identical 0
cmpfx fork/r "$(sha oid302)" "$(sha t302)" identical 0; run
t_log_has "repos/o/r/compare/$(sha oid301)"; t_log_has "repos/fork/r/compare/$(sha oid302)"

# --- rule 2: branches with an open PR are set aside and counted (six of them: none reported)
new_case open_prs
for i in 1 2 3 4 5 6; do OPEN=1 node "$i" "wip/$i" "oid$i" "tip$i"; done; mkprs; run
t_first "NONE FOUND in the 6 merged PRs checked"; t_rc 0
t_has "6 branches with an open pull request"; t_log_hasnt "compare"
new_case open_pr_one
OPEN=1 node 1 wip/1 oid1 tip1; mkprs; run; t_has "1 branch with an open pull request"

# --- rule 3: only merge commits after the merge (no file): not reported
new_case merge_commit_only
node 20 mdrxy/release oid20 tip20; mkprs
cmpfx o/r "$(sha oid20)" "$(sha tip20)" ahead 1 "$(cm M1 2026-12-10T10:00:10Z 'Merge branch main into release' 2)"
cmpfx o/r main "$(sha tip20)" ahead 1 "$(cm M1 2026-12-10T10:00:10Z 'Merge branch main into release' 2)"; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_rc 0; t_has "no commit that is both new and not on base"; t_log_hasnt "commits/"
# --- rule 3: a commit after the merge that is already on base (merged elsewhere) is not late
new_case late_but_on_base
node 21 f/z oid21 tip21; mkprs
cmpfx o/r "$(sha oid21)" "$(sha tip21)" ahead 1 "$(cm L9 2026-12-10T12:00:00Z 'already merged elsewhere')"
cmpfx o/r main "$(sha tip21)" identical 0; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_has "no commit that is both new and not on base"

# --- rule 4: same content on base: "already on base", counted, not reported
new_case already_on_base
scenario_basic; blobs o/r refs/heads/main '{"src/a.txt":"blob-new"}'; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_rc 0
t_has "1 branch with commits not on base whose file content is already on base"
t_hasnt "BRANCH"
new_case already_on_base_deleted_file
scenario_basic; blobs o/r "$(sha tip10)" '{}'; blobs o/r refs/heads/main '{}'; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_has "already on base"
new_case differs_when_only_one_file_differs
scenario_basic; commitfx o/r "$(sha L1)" src/a.txt src/b.txt
blobs o/r "$(sha tip10)" '{"src/a.txt":"same","src/b.txt":"new"}'; blobs o/r refs/heads/main '{"src/a.txt":"same","src/b.txt":"old"}'; run
t_first "LATE COMMITS: 1 branch"; t_has "1 of 2 touched file(s) have different content on main"
new_case file_absent_on_base
scenario_basic; blobs o/r "$(sha tip10)" '{"src/a.txt":"x"}'; blobs o/r refs/heads/main '{}'; run
t_first "LATE COMMITS: 1 branch"
new_case renamed_file_old_path_counts
scenario_basic
fx "repos/o/r/commits/$(sha L1)" '{"sha":"x","files":[{"filename":"new/a.txt","previous_filename":"old/a.txt","status":"renamed"}]}'
blobs o/r "$(sha tip10)" '{"new/a.txt":"same"}'; blobs o/r refs/heads/main '{"new/a.txt":"same","old/a.txt":"still-here"}'; run
t_first "LATE COMMITS: 1 branch"; t_has "old/a.txt"
new_case empty_late_commit
scenario_basic; fx "repos/o/r/commits/$(sha L1)" '{"sha":"x","files":[]}'; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_has "whose late commits touch no file"

# --- rule 5: rewritten tip (force-push, reset)
new_case force_push_copy_only
node 30 fp/a oid30 tip30; mkprs
cmpfx o/r "$(sha oid30)" "$(sha tip30)" diverged 1 "$(cm R1 2026-12-10T13:00:00Z 'PR work' 1 2026-12-10T09:00:00Z)"
cmpfx o/r main "$(sha tip30)" ahead 1 "$(cm R1 2026-12-10T13:00:00Z 'PR work' 1 2026-12-10T09:00:00Z)"
fx repos/o/r/pulls/30/commits "[$(cm P1 2026-12-10T09:30:00Z 'PR work' 1 2026-12-10T09:00:00Z)]"; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_rc 0; t_has "rewritten after the merge (force-push or reset)"; t_hasnt "BRANCH"
new_case force_push_with_new_commit
node 31 fp/b oid31 tip31; mkprs
cmpfx o/r "$(sha oid31)" "$(sha tip31)" diverged 2 "$(cm R1 2026-12-10T13:00:00Z 'PR work' 1 2026-12-10T09:00:00Z)" "$(cm N1 2026-12-10T14:00:00Z 'brand new commit')"
cmpfx o/r main "$(sha tip31)" ahead 2 "$(cm R1 2026-12-10T13:00:00Z 'PR work' 1 2026-12-10T09:00:00Z)" "$(cm N1 2026-12-10T14:00:00Z 'brand new commit')"
fx repos/o/r/pulls/31/commits "[$(cm P1 2026-12-10T09:30:00Z 'PR work' 1 2026-12-10T09:00:00Z)]"
commitfx o/r "$(sha N1)" n.txt; blobs o/r "$(sha tip31)" '{"n.txt":"1"}'; blobs o/r refs/heads/main '{}'; run
t_first "LATE COMMITS: 1 branch"; t_has "brand new commit"; t_hasnt "PR work  ["; t_has "the branch was rewritten after the merge"; t_has "1 late commit, not on main"
new_case branch_reset_behind
node 32 fp/c oid32 tip32; mkprs
cmpfx o/r "$(sha oid32)" "$(sha tip32)" behind 0; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_has "rewritten after the merge"
new_case rewritten_pr_commits_unreadable
node 33 fp/d oid33 tip33; mkprs
cmpfx o/r "$(sha oid33)" "$(sha tip33)" diverged 1 "$(cm R1 2026-12-10T13:00:00Z 'x')"
cmpfx o/r main "$(sha tip33)" ahead 1 "$(cm R1 2026-12-10T13:00:00Z 'x')"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_has "cannot read the commits of the pull request"
new_case unrelated_history_name_reused
node 34 reused/n oid34 tip34; mkprs
fxerr "repos/o/r/compare/$(sha oid34)...$(sha tip34)" "gh: No common ancestor between $(sha oid34) and $(sha tip34). (HTTP 404)"; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_rc 0; t_has "unrelated history (name reused)"

# --- the head branch is the default branch of its repository (a fork's master): set aside
new_case fork_default_branch
HREPO=someone/fork CROSS=true DEFB=master BASE=master node 12345 master oidf tipf; mkprs; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_has "the default branch of its repository"; t_log_hasnt "compare"
new_case fork_branch_flagged
HREPO=someone/fork CROSS=true node 41 fix/it oid41 tip41; mkprs
cmpfx someone/fork "$(sha oid41)" "$(sha tip41)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on fork')"
cmpfx o/r main "$(sha tip41)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on fork')"
commitfx someone/fork "$(sha L1)" a.txt
blobs someone/fork "$(sha tip41)" '{"a.txt":"n"}'; blobs o/r refs/heads/main '{"a.txt":"o"}'; run
t_first "LATE COMMITS: 1 branch"; t_has "git fetch origin main && git fetch https://github.com/someone/fork.git fix/it && git switch -c <new> origin/main"

# --- rule 6: API limits: truncated lists are never concluded
new_case compare_truncated
node 50 big/a oid50 tip50; mkprs
fx "repos/o/r/compare/$(sha oid50)...$(sha tip50)" "$(jq -nc --argjson c "$(cm Z 2026-12-10T12:00:00Z z)" '{status: "ahead", total_commits: 700, commits: [range(0; 100) | $c]}')"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_has "the API lists only 500 of 700 commits after the merged head"; t_hasnt "BRANCH"
new_case compare_paged_ok
node 51 big/b oid51 tip51; mkprs
mk() { local f=$1 s i; shift; jq -nc --argjson t "$1" --argjson k "$2" --argjson b "$3" '{status: "ahead", total_commits: $t, commits: [range($b; $b + $k) | {sha: "\(. + 1000)", parents: [{}], commit: {message: "c", author: {name: "n", date: "2026-12-10T12:00:00Z"}, committer: {date: "2026-12-10T12:00:00Z"}}}]}' >"$f"; }
mk "$D/api/repos__o__r__compare__$(sha oid51)...$(sha tip51).p1.json" 130 100 0
mk "$D/api/repos__o__r__compare__$(sha oid51)...$(sha tip51).p2.json" 130 30 100
cmpfx o/r main "$(sha tip51)" ahead 0; run
t_first "NONE FOUND in the 1 merged PRs checked"; t_log_has "page=2"
new_case base_compare_truncated
scenario_basic
fx "repos/o/r/compare/main...$(sha tip10)" "$(jq -nc --argjson c "$(cm Z 2026-12-10T12:00:00Z z)" '{status: "ahead", total_commits: 900, commits: [range(0; 100) | $c]}')"; run
t_rc 2; t_has "commits of the branch that are not on main"
new_case commit_files_truncated
scenario_basic
fx "repos/o/r/commits/$(sha L1)" "$(jq -nc '{sha: "x", files: [range(0; 300) | {filename: "f\(.)"}]}')"; run
t_rc 2; t_has "300 files or more"
new_case too_many_late_commits
node 52 many/a oid52 tip52; mkprs
lc=(); for i in $(seq 1 21); do lc+=("$(cm "L$i" 2026-12-10T12:00:00Z "c$i")"); done
cmpfx o/r "$(sha oid52)" "$(sha tip52)" ahead 21 "${lc[@]}"; cmpfx o/r main "$(sha tip52)" ahead 21 "${lc[@]}"; run
t_rc 2; t_has "21 late commits: more than the 20"
new_case filename_with_control_char
scenario_basic; fx "repos/o/r/commits/$(sha L1)" '{"sha":"x","files":[{"filename":"a\nb.txt"}]}'; run
t_rc 2; t_has "control character"

# --- report: commits capped at 5 then "+N more"; files capped at 8
new_case many_commits_and_files
node 60 big/c oid60 tip60; mkprs
lc=(); for i in $(seq 1 7); do lc+=("$(cm "L$i" "2026-12-10T1$i:00:00Z" "title $i")"); done
cmpfx o/r "$(sha oid60)" "$(sha tip60)" ahead 7 "${lc[@]}"; cmpfx o/r main "$(sha tip60)" ahead 7 "${lc[@]}"
for i in $(seq 1 7); do commitfx o/r "$(sha "L$i")" "dir/f$i.txt" "dir/g$i.txt"; done
blobs o/r "$(sha tip60)" "$(jq -nc '[range(1;8)|("dir/f\(.).txt","dir/g\(.).txt")|{key:.,value:"n"}]|from_entries')"
blobs o/r refs/heads/main "$(jq -nc '[range(1;8)|("dir/f\(.).txt","dir/g\(.).txt")|{key:.,value:"o"}]|from_entries')"; run
t_has "7 late commits, not on main"; t_has "title 5"; t_hasnt "title 6"; t_has "+2 more"; t_has "14 touched"; t_has "(+6 more)"
t_has "git cherry-pick $(sha L1 | cut -c1-10) $(sha L2 | cut -c1-10)"; t_has "$(sha L7 | cut -c1-10)"
new_case blob_query_batches
node 61 big/d oid61 tip61; mkprs
lc=("$(cm L1 2026-12-10T12:00:00Z c)"); cmpfx o/r "$(sha oid61)" "$(sha tip61)" ahead 1 "${lc[@]}"; cmpfx o/r main "$(sha tip61)" ahead 1 "${lc[@]}"
fx "repos/o/r/commits/$(sha L1)" "$(jq -nc '{sha: "x", files: [range(0; 90) | {filename: "d/f\(.).txt"}]}')"
blobs o/r "$(sha tip61)" "$(jq -nc '[range(0;90)|{key:"d/f\(.).txt",value:"n"}]|from_entries')"
blobs o/r refs/heads/main "$(jq -nc '[range(0;90)|{key:"d/f\(.).txt",value:(if . == 89 then "o" else "n" end)}]|from_entries')"; run
t_first "LATE COMMITS: 1 branch"; t_has "1 of 90 touched file(s) have different content"; t_has "90 touched"

# --- delays: a commit dated before the merge time (committed earlier, pushed after)
new_case commit_dated_before_merge
scenario_basic
cmpfx o/r "$(sha oid10)" "$(sha tip10)" ahead 1 "$(cm L1 2026-12-10T09:55:00Z 'old local commit')"
cmpfx o/r main "$(sha tip10)" ahead 1 "$(cm L1 2026-12-10T09:55:00Z 'old local commit')"; run
t_has "5m0s BEFORE the merge time"

# =============================================================== errors, never 0/1 ===
new_case quota_exhausted
scenario_basic; rate 3 4000; run
t_rc 2; t_has "UNREADABLE: rate limit exhausted (REST left 3, GraphQL left 4000; resets 2026-12-"; t_log_hasnt "GRAPHQL"
new_case quota_graphql_exhausted
scenario_basic; rate 4000 1; run
t_rc 2; t_has "rate limit exhausted"
new_case quota_runs_out_midway
for i in 1 2 3 4 5 6 7 8 9 10; do node "$i" "q$i" "oid$i" "tip$i"; cmpfx o/r "$(sha "oid$i")" "$(sha "tip$i")" identical 0; done; mkprs
rate 12 4000; run
t_rc 2; t_has "UNREADABLE: "; t_has "not checked: the request budget ran out"; t_has "rate limit: the request budget ran out"
new_case quota_hit_by_the_api
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: API rate limit exceeded for user (HTTP 403)"; run
t_rc 2; t_has "rate limit: the request budget ran out"
new_case quota_hit_429
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Too Many Requests, rate limit (HTTP 429)"; run
t_rc 2
new_case rate_limit_unreadable
scenario_basic; printf '{"resources":' >"$D/api/rate_limit.json"; run
t_rc 2; t_first "UNREADABLE: unreadable rate limit response"
new_case rate_limit_call_fails
scenario_basic; fxerr rate_limit "gh: Bad credentials (HTTP 401)"; run
t_rc 2; t_has "cannot read the rate limit"; t_has "401"
new_case repo_404
printf 'gh: Could not resolve to a Repository with the name o/r. (HTTP 404)\n' >"$D/gql/prs.err"; run
t_rc 2; t_has "UNREADABLE: cannot list merged pull requests of o/r"; t_has "Could not resolve"
new_case repo_null_in_200
printf '{"data":{"repository":null}}\n' >"$D/gql/prs.raw.json"; run
t_rc 2; t_has "cannot list merged pull requests"
new_case graphql_500
printf 'gh: Server Error (HTTP 500)\n' >"$D/gql/prs.err"; run
t_rc 2; t_has "HTTP 500"
new_case network_down
printf 'error connecting to api.github.com\n' >"$D/gql/prs.err"; run
t_rc 2; t_has "error connecting to api.github.com"; t_has "status error"
new_case graphql_errors_array
printf '{"data":{"repository":null},"errors":[{"message":"Something went wrong"}]}\n' >"$D/gql/prs.raw.json"; run
t_rc 2; t_has "Something went wrong"
new_case list_truncated
printf '{"data":{"repository":{"pullRequests":{"totalCount":3,"nodes":[{"number":1,"url"' >"$D/gql/prs.raw.json"; run
t_rc 2; t_has "UNREADABLE: cannot list merged pull requests of o/r (unreadable or truncated response"
new_case list_node_incomplete
printf '{"data":{"repository":{"pullRequests":{"totalCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"number":1}]}}}}\n' >"$D/gql/prs.raw.json"; run
t_rc 2; t_has "incomplete"
new_case compare_500
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Server Error (HTTP 500)"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_has "HTTP 500"
new_case compare_404_is_not_unrelated
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Not Found (HTTP 404)"; run
t_rc 2; t_has "HTTP 404"
new_case compare_network_down
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "error connecting to api.github.com"; run
t_rc 2; t_has "error connecting"
new_case compare_response_truncated
scenario_basic; printf '{"status":"ahead","total_commits":1,"comm' >"$D/api/repos__o__r__compare__$(sha oid10)...$(sha tip10).json"; run
t_rc 2; t_has "unreadable or truncated response"
new_case compare_response_without_commits
scenario_basic; fx "repos/o/r/compare/$(sha oid10)...$(sha tip10)" '{"status":"ahead","total_commits":1}'; run
t_rc 2
new_case base_compare_500
scenario_basic; fxerr "repos/o/r/compare/main...$(sha tip10)" "gh: Server Error (HTTP 500)"; run
t_rc 2
new_case commit_500
scenario_basic; fxerr "repos/o/r/commits/$(sha L1)" "gh: Server Error (HTTP 500)"; run
t_rc 2; t_has "could not be read"
new_case commit_response_truncated
scenario_basic; printf '{"sha":"x","files":[{"filena' >"$D/api/repos__o__r__commits__$(sha L1).json"; run
t_rc 2
new_case blobs_500
scenario_basic; printf 'gh: Server Error (HTTP 500)\n' >"$D/gql/blobs.err"; run
t_rc 2; t_has "file contents could not be compared"
new_case blobs_truncated
scenario_basic; printf '{"data":{"repository":{"a0":' >"$D/gql/blobs.raw.json"; run
t_rc 2
new_case blobs_missing_alias
scenario_basic; printf '{"data":{"repository":{}}}\n' >"$D/gql/blobs.raw.json"; run
t_rc 2
new_case blobs_graphql_error
scenario_basic; printf '{"data":{"repository":null},"errors":[{"message":"Could not resolve to a Repository"}]}\n' >"$D/gql/blobs.raw.json"; run
t_rc 2
new_case found_then_api_error_is_never_1
scenario_basic
node 11 other/b oid11 tip11; mkprs
fxerr "repos/o/r/compare/$(sha oid11)...$(sha tip11)" "gh: Server Error (HTTP 500)"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked (late commits already found on 1 branch; see below)"; t_has "BRANCH feat/x"
new_case no_merged_pr
mkprs; run
t_first "NONE FOUND in the 0 merged PRs checked"; t_rc 0; t_has "this repository has no merged pull request"; t_has "checked 0 of 0 merged PRs"

# ===================================================================== usage ===
new_case usage
ARGS=(); for bad in "--nope" "-x" "--limit" "--limit 0" "--limit abc" "--limit 2001" "--limit -3" "--limit 1.5" "--limit 99999999" "--limit=" "extra" "-R" "-R nodash" "-R a/b/c" "-R a/" "-R /b" "-R a;b/c"; do
  OUT=$(env FAKE_GH_DIR="$D" FAKE_GH_LOG="$D/log" "$TOOL" $bad 2>&1); RC=$?
  if [ "$RC" = 64 ] && [ -z "$(grep -c verdict <<<"$OUT" | grep -v '^0$')" ]; then ok "invalid usage '$bad' gives 64"; else bad "invalid usage '$bad': want 64, got $RC" "$OUT"; fi
done
ARGS=(-R o/r)
OUT=$(env FAKE_GH_DIR="$D" "$TOOL" --help 2>&1); RC=$?; t_rc 0; t_has "Usage: gh late-commits [-R owner/repo] [--limit N] [--json]"; t_has "Exit codes: 0 none found, 1 found, 2 unreadable or incomplete, 64 invalid usage."
OUT=$(env FAKE_GH_DIR="$D" "$TOOL" --version 2>&1); RC=$?; t_rc 0; t_has "gh-late-commits 0."
new_case default_repo_from_gh
scenario_basic; echo o/r >"$D/repo"; ARGS=(); run
t_first "LATE COMMITS: 1 branch"
new_case no_repo_here
rm -f "$D/repo"; ARGS=(); run
t_rc 64; t_has "cannot determine the repository"
new_case repo_equals_form
scenario_basic; ARGS=(--repo=o/r --limit=10); run
t_first "LATE COMMITS: 1 branch"

# =============================================================== --json ===
new_case json_found
scenario_basic; ARGS=(-R o/r --json); run
t_rc 1
if printf '%s' "$OUT" | jq -e '.verdict == "LATE_COMMITS" and .exit_code == 1 and .repo == "o/r" and .checked == 1 and (.found | length) == 1 and .found[0].branch == "feat/x" and .found[0].commits[0].title == "Fix typo in docs" and .found[0].delay_seconds == 9000 and (.found[0].restart | startswith("git fetch")) and (.api_calls.rest > 0) and (.not_verified | length) == 0 and .set_aside.branch_deleted_or_unchanged == 0' >/dev/null 2>&1; then ok "valid --json with the expected fields"; else bad "--json is invalid or lacks fields" "$OUT"; fi
new_case json_none
node 1 a oid1 gone; mkprs; ARGS=(-R o/r --json); run
t_rc 0; if printf '%s' "$OUT" | jq -e '.verdict == "NONE_FOUND" and .exit_code == 0 and (.found | length) == 0 and .set_aside.branch_deleted_or_unchanged == 1' >/dev/null 2>&1; then ok "valid --json, nothing found"; else bad "--json (none) wrong" "$OUT"; fi
new_case json_unreadable
printf 'gh: Server Error (HTTP 500)\n' >"$D/gql/prs.err"; ARGS=(-R o/r --json); run
t_rc 2; if printf '%s' "$OUT" | jq -e '.verdict == "UNREADABLE" and .exit_code == 2 and (.not_verified | length) == 1' >/dev/null 2>&1; then ok "valid --json, unreadable"; else bad "--json (unreadable) wrong" "$OUT"; fi
new_case json_partial_never_1
scenario_basic; node 11 other/b oid11 tip11; mkprs; fxerr "repos/o/r/compare/$(sha oid11)...$(sha tip11)" "gh: Server Error (HTTP 500)"; ARGS=(-R o/r --json); run
t_rc 2; if printf '%s' "$OUT" | jq -e '.verdict == "UNREADABLE" and .exit_code == 2 and (.found | length) == 1 and (.not_verified | length) == 1' >/dev/null 2>&1; then ok "--json: found and incomplete is still 2"; else bad "--json (partial) wrong" "$OUT"; fi

# ================================================== hostile text from the repository ===
new_case hostile_text
scenario_basic
title=$'Fix \x1b[31mred\x1b[0m \x9b2J \x1b]0;pwned\x07 \u202eevil\t$(touch /tmp/pwned-late-commits);`id`"\x27 <b>é世</b>'
cmpfx o/r "$(sha oid10)" "$(sha tip10)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z "$title" 1 2026-12-10T12:30:00Z $'Evil\x1b[2J Name')"
cmpfx o/r main "$(sha tip10)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z "$title" 1 2026-12-10T12:30:00Z $'Evil\x1b[2J Name')"
fx "repos/o/r/commits/$(sha L1)" "$(jq -nc --arg f 'weird/a b$(x).txt' '{sha: "x", files: [{filename: $f}]}')"
blobs o/r "$(sha tip10)" "$(jq -nc --arg f 'weird/a b$(x).txt' '{($f): "n"}')"; blobs o/r refs/heads/main '{}'
run; t_first "LATE COMMITS: 1 branch"; t_nosecret_ctrl
t_has 'red?[0m'; t_has '$(touch /tmp/pwned-late-commits);`id`"'; t_has "é世"; t_has "[Evil?[2J Name"
if [ -e /tmp/pwned-late-commits ]; then bad "the title was executed"; else ok "title not executed"; fi
ARGS=(-R o/r --json); run
if printf '%s' "$OUT" | LC_ALL=C grep -q "$ESC"; then bad "escape in --json output"; else ok "no escape sequence in --json output"; fi
new_case hostile_branch_name
HREPO=o/r node 70 'a;b$c`d' oid70 tip70; mkprs
cmpfx o/r "$(sha oid70)" "$(sha tip70)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"; cmpfx o/r main "$(sha tip70)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"
commitfx o/r "$(sha L1)" a.txt; blobs o/r "$(sha tip70)" '{"a.txt":"n"}'; blobs o/r refs/heads/main '{}'; run
t_first "LATE COMMITS: 1 branch"
t_has "git fetch origin main 'a;b\$c\`d'"
cmdline=$(printf '%s\n' "$OUT" | sed -n 's/^  restart       //p'); if bash -n <(printf '%s\n' "$cmdline") 2>/dev/null; then ok "restart line is valid shell"; else bad "restart line is not valid shell" "$cmdline"; fi
new_case branch_names_with_control_chars
node 71 $'bad\x1b[2Jname' oid71 tip71; mkprs
cmpfx o/r "$(sha oid71)" "$(sha tip71)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"; cmpfx o/r main "$(sha tip71)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"
commitfx o/r "$(sha L1)" a.txt; blobs o/r "$(sha tip71)" '{"a.txt":"n"}'; blobs o/r refs/heads/main '{}'; run
t_nosecret_ctrl; t_has "bad?[2Jname"

# ============================ the restart command, run for real on a throwaway git repo ===
new_case restart_command_real_git
G="$WORK/git"; mkdir -p "$G"; export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
BR='late;x$y'
{
  git init -q --bare -b main "$G/origin.git"
  git clone -q "$G/origin.git" "$G/w" 2>/dev/null
  cd "$G/w" || exit 1
  git checkout -q -b main 2>/dev/null; echo one >a.txt; git add a.txt; git commit -q -m c0; git push -q origin main
  git checkout -q -b "$BR"; echo two >a.txt; git add a.txt; GIT_COMMITTER_DATE="2026-12-10T09:00:00Z" git commit -q -m "pr work"; PR_HEAD=$(git rev-parse HEAD); git push -q origin "$BR"
  git checkout -q main; echo two >a.txt; git add a.txt; git commit -q -m "squash of the pr"; git push -q origin main
  git checkout -q "$BR"; echo late >b.txt; git add b.txt; GIT_COMMITTER_DATE="2026-12-10T12:00:00Z" git commit -q -m "late one"; L1=$(git rev-parse HEAD)
  echo three >a.txt; git add a.txt; GIT_COMMITTER_DATE="2026-12-10T12:05:00Z" git commit -q -m "late two"; L2=$(git rev-parse HEAD)
  git push -q origin "$BR"
} >/dev/null 2>&1
cd "$ROOT" || exit 1
TIP=$(git -C "$G/w" rev-parse "$BR"); PRH=$(git -C "$G/w" rev-parse "$BR~2")
mkc() { jq -nc --arg s "$1" --arg d "$2" --arg m "$3" '{sha: $s, parents: [{sha: "p"}], commit: {message: $m, author: {name: "t", date: $d}, committer: {date: $d}}}'; }
c1=$(mkc "$L1" 2026-12-10T12:00:00Z "late one"); c2=$(mkc "$L2" 2026-12-10T12:05:00Z "late two")
HREPO=o/r node 80 "$BR" x x; jq -c --arg o "$PRH" --arg t "$TIP" '.headRefOid = $o | .headRef = {target: {oid: $t}, associatedPullRequests: {totalCount: 0}}' "$D/nodes.jsonl" >"$D/n2" && mv "$D/n2" "$D/nodes.jsonl"; mkprs
cmpfx o/r "$PRH" "$TIP" ahead 2 "$c1" "$c2"
cmpfx o/r main "$TIP" ahead 3 "$(mkc "$PRH" 2026-12-10T09:00:00Z "pr work")" "$c1" "$c2"
commitfx o/r "$L1" b.txt; commitfx o/r "$L2" a.txt
blobs o/r "$TIP" '{"b.txt":"nb","a.txt":"na"}'; blobs o/r refs/heads/main '{"a.txt":"oa"}'
run
t_first "LATE COMMITS: 1 branch"
cmdline=$(printf '%s\n' "$OUT" | sed -n 's/^  restart       //p'); cmdline=${cmdline//<new>/rescue}
rm -rf "$G/c"; git clone -q "$G/origin.git" "$G/c" 2>/dev/null
if (cd "$G/c" && bash -c "$cmdline") >"$G/restart.log" 2>&1; then ok "the printed restart command runs on a real repository"; else bad "restart command failed" "$(cat "$G/restart.log")"; fi
if [ "$(git -C "$G/c" rev-parse --abbrev-ref HEAD)" = rescue ] && [ "$(git -C "$G/c" log --format=%s -2 | tr '\n' ,)" = "late two,late one," ] && [ "$(cat "$G/c/b.txt" 2>/dev/null)" = late ] && [ "$(cat "$G/c/a.txt")" = three ]; then ok "the late commits are on a new branch cut from origin/main"; else bad "restart result is wrong" "$(git -C "$G/c" log --oneline --all | head)"; fi
if [ "$(git -C "$G/c" merge-base rescue origin/main)" = "$(git -C "$G/c" rev-parse origin/main)" ]; then ok "the new branch starts at origin/main"; else bad "the new branch does not start at origin/main"; fi

# ====================================================== the README example ===
new_case example
HREPO=example/shop node 214 fix/pricing-typo oidx tipx; mkprs
cmpfx o/r "$(sha oidx)" "$(sha tipx)" ahead 2 "$(cm E1 2026-03-04T15:12:09Z 'Fix rounding in price display' 1 2026-03-04T15:10:00Z 'Ada Example')" "$(cm E2 2026-03-04T15:20:41Z 'Add test for rounding' 1 2026-03-04T15:19:00Z 'Ada Example')"
cmpfx o/r main "$(sha tipx)" ahead 3 "$(cm E0 2026-03-04T10:00:00Z 'Initial work' 1 2026-03-04T10:00:00Z 'Ada Example')" "$(cm E1 2026-03-04T15:12:09Z 'Fix rounding in price display' 1 2026-03-04T15:10:00Z 'Ada Example')" "$(cm E2 2026-03-04T15:20:41Z 'Add test for rounding' 1 2026-03-04T15:19:00Z 'Ada Example')"
commitfx o/r "$(sha E1)" src/price.js; commitfx o/r "$(sha E2)" test/price.test.js src/price.js
blobs o/r "$(sha tipx)" '{"src/price.js":"b2","test/price.test.js":"t1"}'; blobs o/r refs/heads/main '{"src/price.js":"b1"}'
sed -i.bak 's/"fix\/pricing-typo"/"fix\/pricing-typo"/' "$D/nodes.jsonl" 2>/dev/null; rm -f "$D/nodes.jsonl.bak"
jq -c '.mergedAt = "2026-03-04T14:55:30Z" | .url = "https://github.com/example/shop/pull/214"' "$D/nodes.jsonl" >"$D/n2" && mv "$D/n2" "$D/nodes.jsonl"; mkprs 1800
ARGS=(-R example/shop --limit 100)
# the example repository is example/shop, not o/r: rename the fixtures
for f in "$D"/api/repos__o__r__* ; do mv "$f" "${f/repos__o__r__/repos__example__shop__}"; done
for f in "$D"/gql/blobs__o__r__* ; do mv "$f" "${f/blobs__o__r__/blobs__example__shop__}"; done
rate 4731 4000; run
[ "${UPDATE_EXAMPLE:-}" = 1 ] && printf '%s\n' "$OUT" >test/example.out
if [ "$OUT" = "$(cat test/example.out)" ]; then ok "the example output equals test/example.out"; else bad "example output changed (update test/example.out and the README)" "$(diff <(printf '%s\n' "$OUT") test/example.out)"; fi
if [ -f README.md ] && python3 -c 'import sys; r=open("README.md").read(); e=open("test/example.out").read().rstrip("\n"); sys.exit(0 if e in r else 1)'; then ok "the README contains the tested example"; else bad "the README does not contain test/example.out"; fi

# ============================================== 0.1.1: values that were not read ===
t_json() { if printf '%s' "$OUT" | jq -e "$1" >/dev/null 2>&1; then ok "json: $2"; else bad "json lacks: $2" "$OUT"; fi; }
# d2check LEFT: the fixtures are built; a value that was not read is never printed as a number.
# LEFT is "null" when the rate limit itself could not be read, "number" otherwise.
d2check() {
  local save=("${ARGS[@]}")
  run
  t_rc 2; t_has "scope        merged pull requests not read (--limit 100)"
  t_hasnt "checked 0 of 0"; t_hasnt "of 0 merged"; t_hasnt "checked not read"
  if [ "$1" = null ]; then t_has "REST rate limit left: not read"; t_hasnt "left: 0"; else t_hasnt "left: not read"; t_hasnt "left: 0"; fi
  ARGS=("${save[@]}" --json); run
  t_rc 2; t_json '.total_merged == null and .checked == null' "total and checked are null"
  if [ "$1" = null ]; then t_json '.api_calls.rest_rate_limit_left == null' "quota is null"; else t_json '(.api_calls.rest_rate_limit_left | type) == "number"' "quota is a number"; fi
  ARGS=("${save[@]}")
}
new_case d2_bad_token
scenario_basic; fxerr rate_limit "gh: Bad credentials (HTTP 401)"; d2check null
new_case d2_rate_limit_unreadable
scenario_basic; printf '{"resources":' >"$D/api/rate_limit.json"; d2check null
new_case d2_quota_exhausted_before_first_read
scenario_basic; rate 3 4000; d2check number; t_has "REST rate limit left: 3"
new_case d2_repo_not_found
printf 'gh: Could not resolve to a Repository with the name o/r. (HTTP 404)\n' >"$D/gql/prs.err"; d2check number
new_case d2_network_down
printf 'error connecting to api.github.com\n' >"$D/gql/prs.err"; d2check number
new_case d2_unreadable_response
printf '{"data":{"repository":{"pullRequests":{"totalCount":3,"nodes":[{"number":1,"url"' >"$D/gql/prs.raw.json"; d2check number
new_case d2_graphql_errors
printf '{"data":{"repository":null},"errors":[{"message":"Something went wrong"}]}\n' >"$D/gql/prs.raw.json"; d2check number
new_case d2_graphql_quota
printf 'gh: API rate limit exceeded (HTTP 403)\n' >"$D/gql/prs.err"; d2check number
new_case d2_values_read_stay_numbers
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Server Error (HTTP 500)"; run
t_rc 2; t_has "checked 1 of 1 merged PRs"; t_has "REST rate limit left: 3999"

# ======================================== 0.1.1: a command to check each finding ===
new_case verify_commands
scenario_basic; run
t_has "verify        "
t_has "gh api 'repos/o/r/compare/$(sha oid10)...$(sha tip10)?per_page=100' --jq"
t_has "gh api 'repos/o/r/compare/main...$(sha tip10)?per_page=100' --jq"
vlines=$(printf '%s\n' "$OUT" | sed -n 's/^    \(gh api .*\)$/\1/p')
if [ "$(printf '%s\n' "$vlines" | grep -c .)" = 2 ]; then ok "two verify commands are printed"; else bad "expected two verify commands" "$vlines"; fi
while IFS= read -r vl; do
  vout=$(PATH="$ROOT/test/bin:$PATH" FAKE_GH_DIR="$D" FAKE_GH_LOG="$D/log2" bash -c "$vl" 2>&1)
  if printf '%s\n' "$vout" | grep -qF "$(sha L1 | cut -c1-10)" && printf '%s\n' "$vout" | grep -qF "Fix typo in docs"; then ok "the printed command shows the late commit: ${vl:0:40}..."; else bad "the printed command does not show the late commit" "$vout"; fi
done <<<"$vlines"
ARGS=(-R o/r --json); run
t_json '(.found[0].verify | length) == 2 and (.found[0].verify | all(startswith("gh api ")))' "--json carries the two verify commands"
new_case verify_hostile_base_name
BASE='re l#1?x+y' node 95 feat/h oid95 tip95; mkprs
cmpfx o/r "$(sha oid95)" "$(sha tip95)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on odd base')"
cmpfx o/r 're%20l%231%3Fx%2By' "$(sha tip95)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on odd base')"
commitfx o/r "$(sha L1)" a.txt; blobs o/r "$(sha tip95)" '{"a.txt":"n"}'; blobs o/r 'refs/heads/re l#1?x+y' '{"a.txt":"o"}'; run
t_first "LATE COMMITS: 1 branch"; t_rc 1
t_log_has "GET repos/o/r/compare/re%20l%231%3Fx%2By...$(sha tip95)"
vlines=$(printf '%s\n' "$OUT" | sed -n 's/^    \(gh api .*\)$/\1/p')
while IFS= read -r vl; do
  if bash -n <(printf '%s\n' "$vl") 2>/dev/null; then ok "verify line is valid shell"; else bad "verify line is not valid shell" "$vl"; fi
  vout=$(PATH="$ROOT/test/bin:$PATH" FAKE_GH_DIR="$D" FAKE_GH_LOG="$D/log2" bash -c "$vl" 2>&1)
  if printf '%s\n' "$vout" | grep -qF "late on odd base"; then ok "verify command with an odd base name returns the late commit"; else bad "verify command with an odd base name failed" "$vout"; fi
done <<<"$vlines"

# ===================================== 0.1.1: a deleted base branch (stacked PR) ===
new_case base_deleted_is_named
BASE=stack/parent node 110 feat/s oid110 tip110; mkprs
cmpfx o/r "$(sha oid110)" "$(sha tip110)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late')"
fxerr repos/o/r/branches/stack/parent "gh: Branch not found (HTTP 404)"; run
t_rc 2; t_first "UNREADABLE: 1 merged PR not examined: its base branch no longer exists (see below)"
t_has "set aside (not reported)"; t_has "1 branch not examined because its base branch no longer exists: feat/s (PR #110, base stack/parent)"
t_log_has "GET repos/o/r/branches/stack/parent"
ARGS=(-R o/r --json); run
t_json '.verdict == "UNREADABLE" and .set_aside.base_deleted == 1 and .set_aside_named.base_deleted[0].branch == "feat/s" and .set_aside_named.base_deleted[0].pr == 110' "--json names the PR whose base is gone"
new_case base_deleted_next_to_a_finding
scenario_basic; BASE=stack/parent node 111 feat/t oid111 tip111; mkprs
cmpfx o/r "$(sha oid111)" "$(sha tip111)" ahead 1 "$(cm L2 2026-12-10T12:30:00Z 'late 2')"
fxerr repos/o/r/branches/stack/parent "gh: Branch not found (HTTP 404)"; run
t_rc 1; t_first "LATE COMMITS: 1 branch"; t_has "BRANCH feat/x"; t_has "feat/t (PR #111, base stack/parent)"
new_case base_404_but_base_exists
scenario_basic; fx "repos/o/r/branches/main" '{"name":"main"}'
fxerr "repos/o/r/compare/main...$(sha tip10)" "gh: Not Found (HTTP 404)"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_has "HTTP 404"; t_hasnt "no longer exists"
new_case base_branch_lookup_fails
scenario_basic; fxerr "repos/o/r/compare/main...$(sha tip10)" "gh: Not Found (HTTP 404)"; fxerr repos/o/r/branches/main "gh: Server Error (HTTP 500)"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_hasnt "no longer exists"

# ================================================ 0.1.1: set aside branches are named ===
new_case set_aside_named_already_on_base
scenario_basic; blobs o/r refs/heads/main '{"src/a.txt":"blob-new"}'; run
t_has "with commits not on base whose file content is already on base: feat/x (PR #10)"
ARGS=(-R o/r --json); run
t_json '.set_aside_named.already_on_base == [{"pr": 10, "branch": "feat/x"}]' "--json names the branch already on base"
new_case set_aside_named_bounded
for i in 1 2 3 4 5 6 7; do OPEN=1 node "$i" "wip/$i" "oid$i" "tip$i"; done; mkprs; run
t_has "7 branches with an open pull request (new commits are expected there): wip/1 (PR #1), wip/2 (PR #2), wip/3 (PR #3), wip/4 (PR #4), wip/5 (PR #5) (+2 more)"
t_hasnt "wip/6"
ARGS=(-R o/r --json); run
t_json '(.set_aside_named.open_pr | length) == 7' "--json lists every branch"
new_case set_aside_named_default_branch
HREPO=someone/fork CROSS=true DEFB=master BASE=master node 12345 master oidf tipf; mkprs; run
t_has "(e.g. the main branch of a fork): master (PR #12345)"
new_case set_aside_named_unrelated_and_rewritten
node 34 reused/n oid34 tip34; node 35 fp/z oid35 tip35; mkprs
fxerr "repos/o/r/compare/$(sha oid34)...$(sha tip34)" "gh: No common ancestor between $(sha oid34) and $(sha tip34). (HTTP 404)"
cmpfx o/r "$(sha oid35)" "$(sha tip35)" behind 0; run
t_has "now points to unrelated history (name reused): reused/n (PR #34)"; t_has "rewritten after the merge (force-push or reset): only rewritten copies of the PR commits, no new commit: fp/z (PR #35)"

# ======================================= 0.1.1: tests for the three surviving mutants ===
new_case encoded_hash_in_base_name
BASE='rel#1' node 96 feat/r oid96 tip96; mkprs
cmpfx o/r "$(sha oid96)" "$(sha tip96)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"
cmpfx o/r 'rel%231' "$(sha tip96)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z late)"
commitfx o/r "$(sha L1)" a.txt; blobs o/r "$(sha tip96)" '{"a.txt":"n"}'; blobs o/r 'refs/heads/rel#1' '{"a.txt":"o"}'; run
t_first "LATE COMMITS: 1 branch"; t_rc 1; t_log_has "GET repos/o/r/compare/rel%231...$(sha tip96)"; t_log_hasnt "compare/rel#1"
new_case pr_with_100_commits_is_not_concluded
node 90 pr/big oid90 tip90; mkprs
cmpfx o/r "$(sha oid90)" "$(sha tip90)" diverged 1 "$(cm N1 2026-12-10T14:00:00Z 'brand new work')"
cmpfx o/r main "$(sha tip90)" ahead 1 "$(cm N1 2026-12-10T14:00:00Z 'brand new work')"
fx repos/o/r/pulls/90/commits "$(jq -nc '[range(0; 100) | {commit: {author: {date: "2026-12-09T09:00:00Z"}, message: "pr commit \(.)"}}]')"
commitfx o/r "$(sha N1)" n.txt; blobs o/r "$(sha tip90)" '{"n.txt":"1"}'; blobs o/r refs/heads/main '{}'; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_has "the pull request has 100 or more commits: rewritten copies cannot be told from new commits"; t_hasnt "BRANCH"
new_case pr_with_99_commits_is_concluded
node 91 pr/mid oid91 tip91; mkprs
cmpfx o/r "$(sha oid91)" "$(sha tip91)" diverged 1 "$(cm N1 2026-12-10T14:00:00Z 'brand new work')"
cmpfx o/r main "$(sha tip91)" ahead 1 "$(cm N1 2026-12-10T14:00:00Z 'brand new work')"
fx repos/o/r/pulls/91/commits "$(jq -nc '[range(0; 99) | {commit: {author: {date: "2026-12-09T09:00:00Z"}, message: "pr commit \(.)"}}]')"
commitfx o/r "$(sha N1)" n.txt; blobs o/r "$(sha tip91)" '{"n.txt":"1"}'; blobs o/r refs/heads/main '{}'; run
t_rc 1; t_first "LATE COMMITS: 1 branch"
new_case http_429_is_a_quota_stop
scenario_basic; node 11 other/b oid11 tip11; mkprs
fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Too Many Requests, rate limit (HTTP 429)"; run
t_rc 2; t_has "rate limit: the request budget ran out"; t_has "PR #11 (other/b): not checked: the request budget ran out"; t_has "(HTTP quota:"; t_hasnt "(HTTP 429:"
new_case http_429_without_rate_limit_text_is_an_error
scenario_basic; fxerr "repos/o/r/compare/$(sha oid10)...$(sha tip10)" "gh: Too many requests (HTTP 429)"; run
t_rc 2; t_has "HTTP 429"; t_hasnt "rate limit: the request budget ran out"

new_case version
OUT=$(env FAKE_GH_DIR="$D" "$TOOL" --version 2>&1); RC=$?; t_rc 0; t_first "gh-late-commits 0.1.2"

# ===================================== 0.1.2: a pasted GitHub address for -R =====
# Same output as -R o/r; a value that is not an owner and a repository name is refused
# (exit 64, nothing sent to the API).
new_case address_reference
scenario_basic; ARGS=(-R o/r); run; REF_OUT="$OUT"; REF_RC="$RC"
t_rc 1
addr_ok() { # addr_ok VALUE
  ARGS=(-R "$1"); run
  if [ "$OUT" = "$REF_OUT" ] && [ "$RC" = "$REF_RC" ]; then ok "-R accepted as o/r: $(printf '%q' "$1")"; else bad "-R $(printf '%q' "$1") differs from -R o/r (rc $RC)" "$OUT"; fi
}
addr_bad() { # addr_bad VALUE: refused with 64, a clear message, not a single request
  ARGS=(-R "$1"); run
  if [ "$RC" = 64 ] && printf '%s\n' "$OUT" | grep -qE 'repository must be|is not supported' && [ ! -s "$LOG" ]; then ok "-R refused before any request: $(printf '%q' "$1")"; else bad "-R $(printf '%q' "$1"): want rc 64, message, no request; got rc $RC, log $(wc -c <"$LOG") bytes" "$OUT"; fi
}
new_case address_forms
scenario_basic; REF_OUT=$(env FAKE_GH_DIR="$D" FAKE_GH_LOG="$D/log" "$TOOL" -R o/r 2>&1)
for a in o/r https://github.com/o/r https://github.com/o/r.git https://github.com/o/r/ https://github.com/o/r/actions \
  https://github.com/o/r/pulls 'https://github.com/o/r?tab=x' 'https://github.com/o/r#readme' 'https://github.com/o/r.git?x=1#y' \
  https://www.github.com/o/r github.com/o/r HTTPS://GitHub.com/o/r http://github.com/o/r git@github.com:o/r git@github.com:o/r.git \
  'github.com/o/r?tab=x'; do addr_ok "$a"; done
new_case address_underscore_owner
node 10 feat/x oid10 tip10; mkprs
for a in mona-cat_octo/r https://github.com/mona-cat_octo/r git@github.com:mona-cat_octo/r.git; do
  ARGS=(-R "$a"); run
  if printf '%s\n' "$OUT" | grep -qF 'repository   mona-cat_octo/r'; then ok "owner with an underscore accepted: $a"; else bad "owner with an underscore refused: $a (rc $RC)" "$OUT"; fi
done
new_case address_refused
scenario_basic
addr_bad $'o/r\nx'
addr_bad $'o/r\n'
addr_bad $'o\n/r'
addr_bad $'o/r\ty'
CASE=address_refused; ARGS=(-R $'o/r\nx'); run; if [ "$(printf "%s\n" "$OUT" | wc -l)" -eq 1 ]; then ok "the refusal message stays on one line"; else bad "the refusal message spans several lines" "$OUT"; fi
addr_bad $'o/r\x1b[31m'
addr_bad $'https://github.com/o/r\nx'
addr_bad $'git@github.com:o/r\nx'
addr_bad $'o/r\rx'
addr_bad $'o/r\x7f'
addr_bad 'o/..'
addr_bad 'https://github.com/o/..'
addr_bad 'https://github.com/o/../x'
addr_bad 'o/.'
addr_bad 'o/r/extra'
addr_bad 'o/'
addr_bad '/r'
addr_bad 'o'
addr_bad 'o/r name'
addr_bad 'https://gitlab.com/o/r'
addr_bad 'https://github.com.evil.example/o/r'
addr_bad 'https://user:pw@github.com/o/r'
addr_bad 'https://github.com:8443/o/r'
addr_bad 'git@gitlab.com:o/r'
addr_bad 'x@github.com:o/r'
addr_bad 'git@github.com:o/r/extra'
addr_bad 'git@github.com:o'
addr_bad 'ssh://git@github.com/o/r'
addr_bad 'ftp://github.com/o/r'
addr_bad 'github.com/o'
addr_bad 'https://github.com/'
addr_bad 'https://github.com/o'
addr_bad 'example.org/o/r'
addr_bad 'o/r%20x'
new_case address_other_host
scenario_basic; LOG="$D/log"; : >"$LOG"
OUT=$(GH_HOST=ghe.example.com env FAKE_GH_DIR="$D" FAKE_GH_LOG="$LOG" "$TOOL" -R https://github.com/o/r 2>&1); RC=$?
if [ "$RC" = 64 ] && printf '%s\n' "$OUT" | grep -q 'GH_HOST' && [ ! -s "$LOG" ]; then ok "a github.com address with GH_HOST set to another host is refused, no request"; else bad "github.com address with another GH_HOST: rc $RC" "$OUT"; fi

# ===================================== 0.1.2: the small defects of 0.1.1 =====
new_case base_deleted_alone_is_not_clean
BASE=stack/parent node 110 feat/s oid110 tip110; mkprs
cmpfx o/r "$(sha oid110)" "$(sha tip110)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late')"
fxerr repos/o/r/branches/stack/parent "gh: Branch not found (HTTP 404)"; run
t_rc 2; t_first "UNREADABLE: 1 merged PR not examined: its base branch no longer exists (see below)"
t_has "1 branch not examined because its base branch no longer exists: feat/s (PR #110, base stack/parent)"
ARGS=(-R o/r --json); run
t_json '.verdict == "UNREADABLE" and .exit_code == 2 and .set_aside.base_deleted == 1' "--json says UNREADABLE for a base that is gone"
new_case base_404_other_cause_is_not_a_deleted_base
scenario_basic
fxerr "repos/o/r/compare/main...$(sha tip10)" "gh: Not Found (HTTP 404)"; fxerr repos/o/r/branches/main "gh: Not Found (HTTP 404)"; run
t_rc 2; t_first "UNREADABLE: 1 candidate(s) could not be checked"; t_hasnt "no longer exists"
new_case verify_reads_the_fork
HREPO=someone/fork CROSS=true node 41 fix/it oid41 tip41; mkprs
cmpfx someone/fork "$(sha oid41)" "$(sha tip41)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on fork')"
cmpfx o/r main "$(sha tip41)" ahead 1 "$(cm L1 2026-12-10T12:30:00Z 'late on fork')"
commitfx someone/fork "$(sha L1)" a.txt
blobs someone/fork "$(sha tip41)" '{"a.txt":"n"}'; blobs o/r refs/heads/main '{"a.txt":"o"}'; run
t_has "repos/someone/fork/compare/$(sha oid41)...$(sha tip41)"
t_has "repos/o/r/compare/main...$(sha tip41)"
vlines=$(printf '%s\n' "$OUT" | sed -n 's/^    \(gh api .*\)$/\1/p'); nv=0
while IFS= read -r vl; do
  nv=$((nv + 1))
  vout=$(PATH="$ROOT/test/bin:$PATH" FAKE_GH_DIR="$D" FAKE_GH_LOG="$D/log2" bash -c "$vl" 2>&1)
  if printf '%s\n' "$vout" | grep -qF "late on fork"; then ok "verify command $nv of a fork PR returns the late commit"; else bad "verify command $nv of a fork PR failed" "$vout"; fi
done <<<"$vlines"
new_case singular_pr_wording
HREPO=someone/fork CROSS=true DEFB=master BASE=master node 12345 master oidf tipf; mkprs; run
t_hasnt "1 PRs"; t_has "1 PR whose head branch is the default branch"
new_case singular_unchanged_wording
node 1 gone/a oid1 gone; mkprs; run
t_hasnt "1 merged PRs whose"; t_has "1 merged PR whose branch is deleted"

# ======================================================= read-only on the whole run ===
new_case readonly_everywhere
scenario_basic; run; t_readonly
if grep -nE 'gh api (-X|--method)|--method|-X (POST|PUT|PATCH|DELETE)|mutation' "$TOOL" >/dev/null; then bad "the tool source contains a write-looking call"; else ok "the tool source has no write-looking call"; fi
if grep -nE '(^|[ ;|(])(curl|wget|nc) ' "$TOOL" >/dev/null; then bad "the tool source talks to the network without gh"; else ok "the tool only talks through gh"; fi

if [ $((npass + nfail)) -eq 0 ]; then echo "BLOCKED: no check ran" >&2; exit 2; fi
echo "$npass passed, $nfail failed"
[ "$nfail" -eq 0 ]
