# gh-late-commits

A pull request is merged. Later, someone (often a coding agent) pushes one more commit to its
branch. The push succeeds, but that commit is in no pull request and never reaches the base
branch. Nobody is told.

`gh late-commits` looks at the most recently updated merged pull requests of a repository and
lists the branches that received commits after the merge and are not on the base branch, with a
command to restart from them. It is read-only.

`NONE FOUND` is a normal result, not a failure. It covers only the merged pull requests the `scope`
line says were checked, and the tool never claims more than it read.

## Install

```
gh extension install benjiidelpech-ctrl/gh-late-commits
```

Requires only the `gh` CLI, authenticated, with read access to the repository, and `jq`.

## Usage

```
gh late-commits [-R owner/repo] [--limit N] [--json] [--version] [--help]
```

- `-R owner/repo`, `--repo owner/repo`: the repository to examine. You can paste an address instead:
  `https://github.com/owner/repo` (also `http://`, `www.github.com`, `github.com/owner/repo`), with
  or without `.git`, a trailing slash or a tail such as `/pulls`, `?tab=x` or `#readme`, and the SSH
  form `git@github.com:owner/repo[.git]`. The output is the same as with `-R owner/repo`. Only
  github.com is read: any other host, user, port or credentials in the address is refused, and so is
  a value with a control character (a newline included) or anything that is not an owner and a
  repository name. A refused value gives exit 64 before any request is made. If `GH_HOST` points to
  another host, a github.com address is refused. Without `-R`, the repository of the current
  directory is used (read with `gh repo view`), and the tool stops with exit 64 if there is none.
- `--limit N`: how many merged pull requests to examine, most recently updated first (default 100,
  at most 2000). The bound is always printed, for example `checked 100 of 4312 merged PRs`.
- `--json`: one JSON object with the same information. A value that could not be read is `null`
  (for example `checked`, `total_merged` and `rest_rate_limit_left` when the call failed), never `0`.

## Example

This is an example on a fictional repository, produced by the test suite from a fixture
(`test/example.out`). It is not a real report.

```
LATE COMMITS: 1 branch
repository   example/shop
scope        checked 1 of 1800 merged PRs, most recently updated first (--limit 100)
cost         4 REST + 3 GraphQL requests, REST rate limit left: 4727

BRANCH fix/pricing-typo  (PR #214 https://github.com/example/shop/pull/214)
  merged        2026-03-04T14:55:30Z into main
  first late    2026-03-04T15:12:09Z, 16m39s after the merge
  commits       2 late commits, not on main
    07460df105  Fix rounding in price display  [Ada Example, 2026-03-04T15:12:09Z]
    16d509a714  Add test for rounding  [Ada Example, 2026-03-04T15:20:41Z]
  files         2 touched: src/price.js, test/price.test.js
  on base       2 of 2 touched file(s) have different content on main
  verify        each late commit above must appear in the output of both commands (merged head...tip, then main...tip):
    gh api 'repos/example/shop/compare/190d61baaad0f41d611345d39ce9af080c5006a1...7f262a98f7796e93637664fb3edf73955bcef198?per_page=100' --jq '.status, .ahead_by, (.commits[] | "\(.sha[0:10])  \(.commit.committer.date)  \(.commit.message | split("\n")[0])")'
    gh api 'repos/example/shop/compare/main...7f262a98f7796e93637664fb3edf73955bcef198?per_page=100' --jq '.status, .ahead_by, (.commits[] | "\(.sha[0:10])  \(.commit.committer.date)  \(.commit.message | split("\n")[0])")'
  restart       git fetch origin main fix/pricing-typo && git switch -c <new> origin/main && git cherry-pick 07460df105 16d509a714

note: dates are the committer date of each commit, not the time of the push.
note: "on base" compares file content only. A change copied by hand and edited afterwards gives the same signal, so check before acting.
```

Each reported branch has a `verify` line with two read-only `gh api` commands. Run them to check the
finding yourself: each late commit must appear in the output of both (the commits after the merged
head, and the commits of the tip that are not on the base branch). The first list can hold more
commits than the report, for example rewritten copies of the pull request's own commits. In `--json`: `found[].verify`.

A value that could not be read is printed as `not read`, never as a number.

The first line is the verdict: `LATE COMMITS: N branches`, `NONE FOUND in the N merged PRs checked`
or `UNREADABLE`. Dates are the committer date of each commit, not the time of the push: a commit
made earlier and pushed later shows its earlier date.

## What it does

1. Lists the merged pull requests (GraphQL) with their head branch and the commit the branch had
   when it was merged.
2. Keeps a branch only if it still exists and its tip differs from that commit. When several
   merged pull requests share one branch, only the most recent is examined. Branches with an open
   pull request are counted and set aside, as is a head branch that is the default branch of its
   repository (the main branch of a fork).
   Branches set aside for another reason are listed under `set aside (not reported)` with their pull
   request number: up to 5 names per reason, then the number remaining (all of them in `--json`,
   under `set_aside_named`).
3. For each candidate, compares the merged head to the tip, and the base branch to the tip. A late
   commit is in both lists and is not a merge commit. None means nothing to report.
4. For the files touched by the late commits, compares the content at the tip with the content on
   the base branch. Identical everywhere: counted as "already on base", not reported.
5. A branch rewritten after the merge (force-push, or reset onto the base after a squash merge) is
   handled by dropping the commits that are copies of the pull request's own commits. If nothing
   else remains, it is not reported.

The tool never says a change is "lost". It says the commits are not on the base branch and the file
content differs.

## What the tool does not see

- A change copied by hand to the base branch and edited afterwards looks the same as a lost one:
  the commit is not on base and the content differs. Check before acting.
- It cannot tell a branch recreated by an automation (a bot that reuses the same branch name for
  every run) from a real late push. Both look like new commits on a branch whose name matches a
  merged pull request. The output shows author and commit date so you can judge. When the new
  history shares no ancestor with the merged pull request, the branch is set aside as "name reused".
- A branch deleted at merge and recreated by a later push is found, because the branch is looked up
  by name. That case is rare.
- Branches of merged pull requests older than the `--limit` window are not examined. A branch that
  was deleted after the late push is gone and cannot be seen.
- Reading limits: for each comparison the tool reads at most 5 pages of 100 commits. If a list is
  longer, the branch is reported as not verified and the verdict is `UNREADABLE` (exit 2): it does
  not conclude on a truncated list. It also reads the files of at most 20 late commits, and refuses
  to conclude when a commit touches 300 files or more, or a file name contains a control character.
- A pull request whose base branch no longer exists (typical of stacked pull requests) cannot be
  compared with its base. The tool checks that the base branch is really gone (and not another
  404), then does not examine that pull request: it is named under `set aside`. If nothing else is
  found, the verdict is `UNREADABLE` (exit 2, `K merged PRs not examined: their base branch no longer
  exists`), because those pull requests were not checked; if late commits are found elsewhere, the
  verdict stays `LATE COMMITS` (exit 1). It does not guess another base.
- Commits that are only on a fork's branch are read through the fork; if the fork is private or
  deleted the branch is reported as not verified.

## Exit codes

| code | meaning |
|---|---|
| 0 | nothing found |
| 1 | late commits found, and everything could be read |
| 2 | unreadable or incomplete: an API error, a rate limit, a truncated list, or a pull request not examined because its base branch is gone (when nothing was found elsewhere). Branches already found are still printed |
| 64 | invalid usage |

An API error never gives 0 or 1.

## Privacy

No telemetry and no cache is kept. The tool creates a temporary directory for its working files and
removes it when it exits. The only network traffic is the GitHub API, through your
own `gh`, with read requests only. Text taken from the repository (titles, names) has control
characters removed before printing.

## Tests

```
bash test/run.sh
```

Offline: a fake `gh` and fixtures, one case per rule, plus a case that runs the printed restart
command on a real throwaway git repository.

## Feedback

Bugs, false signals and ideas: https://github.com/benjiidelpech-ctrl/gh-late-commits/issues

## More

Other small tools from the same family: https://runtally-tools.bdelpech.chatgpt.site/?via=cc-gh-late-commits
