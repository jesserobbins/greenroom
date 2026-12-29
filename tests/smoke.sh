#!/usr/bin/env bash
# Smoke test for greenroom.py. Black-box: builds throwaway repos in a temp
# dir, runs the script, asserts behavior. Guards the reliability fixes:
#   1. retrofit works when the parent holds sibling repos (the ~/GitHub case)
#   2. collect classifies private-shaped files at the repo root
#   3. a failed in-place move restores the repo instead of stranding it
#   4. check_plugin_configs matches the old path only at a component boundary
#   5. sync discovers every repo and wires workspace + access + map
#   6. sync merge adds new repos but preserves hand-added customizations
# Run: greenroom/tests/smoke.sh   (exits non-zero on any failure)
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/skills/greenroom/scripts/greenroom.py"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
pass=0
fail() { echo "FAIL: $1"; exit 1; }
ok() { echo "ok: $1"; pass=$((pass + 1)); }

file_mode() {
  # Portable permission bits: BSD stat (macOS) vs GNU stat (Linux).
  # No `|| stat -c` fallback -- GNU stat misparses `-f %Lp` and appends
  # filesystem info, so a comparison against it never failed for the
  # right reason. Detected once from $(uname).
  case "$(uname -s)" in
    Darwin) stat -f %Lp "$1" ;;
    *) stat -c %a "$1" ;;
  esac
}

mkrepo() {
  mkdir -p "$1"
  git -C "$1" init -q                              # portable: `init -b main` needs git >= 2.28
  git -C "$1" symbolic-ref HEAD refs/heads/main    # name the default branch before the first commit
  git -C "$1" config user.email t@t
  git -C "$1" config user.name t
  git -C "$1" config core.excludesfile /dev/null   # hermetic: a user's global ignore (e.g. NOTES.md, which matches notes.md on a case-insensitive Mac volume) must not hide test fixtures
  echo x > "$1/README.md"
  git -C "$1" add -A
  git -C "$1" commit -qm init
}

# --- 1. retrofit with a sibling entry in the parent (regression: bug #1) ---
mkdir -p "$T/gh"
echo other > "$T/gh/sibling-file"
mkrepo "$T/gh/myrepo"
"$SCRIPT" retrofit "$T/gh/myrepo" >/dev/null
[ -d "$T/gh/myrepo/myrepo-public/.git" ] || fail "retrofit did not create myrepo-public"
[ -d "$T/gh/myrepo/myrepo-private/.git" ] || fail "retrofit did not create myrepo-private"
[ -f "$T/gh/sibling-file" ] || fail "retrofit disturbed a sibling entry"
ok "retrofit succeeds with sibling repos in the parent"
pcm="$T/gh/myrepo/myrepo-private/AGENTS.md"
grep -q '## Launch from the wrapper' "$pcm" || fail "private AGENTS.md not flipped to wrapper-launch"
! grep -q 'CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD' "$pcm" || fail "private AGENTS.md still references the env-var task"
ok "private AGENTS.md points launches at the wrapper"

# --- retrofit with NO path argument operates on the current directory ---
mkdir -p "$T/cwdcase"
mkrepo "$T/cwdcase/inrepo"
( cd "$T/cwdcase/inrepo" && "$SCRIPT" retrofit >/dev/null )
[ -d "$T/cwdcase/inrepo/inrepo-public/.git" ] || fail "no-arg retrofit did not wrap the cwd repo"
[ -d "$T/cwdcase/inrepo/inrepo-private/.git" ] || fail "no-arg retrofit did not scaffold the private dir"
ok "retrofit with no path argument operates on the current directory"

# --- new with NO --parent uses the current directory as the wrapper parent ---
mkdir -p "$T/newcwd"
( cd "$T/newcwd" && "$SCRIPT" new noparentproj >/dev/null )
[ -d "$T/newcwd/noparentproj/noparentproj-private/.git" ] || fail "no-parent new did not scaffold under the cwd"
ok "new with no --parent uses the current directory as the wrapper parent"

# --- guard: a non-repo dir is still rejected ---
if "$SCRIPT" retrofit "$T/gh" >/dev/null 2>&1; then
  fail "retrofit accepted a non-repo directory"
fi
ok "retrofit rejects a non-git directory"

# --- 2. collect classifies repo-root files (regression: bug #2) ---
mkdir -p "$T/proj/proj-private"
mkrepo "$T/proj/proj-public"
( cd "$T/proj/proj-public"
  echo a > architecture.md
  echo b > notes.md
  echo c > rfc-001.md
  # suffix-glob basename path: **/*-design.md matches root-level foo-design.md
  echo d > foo-design.md
  echo e > bar.draft.md
  git add -A && git commit -qm docs )
out="$( cd "$T/proj/proj-public" && "$SCRIPT" collect )"
echo "$out" | grep -q "architecture.md" || fail "collect missed root architecture.md"
echo "$out" | grep -q "notes/.*notes.md" || fail "collect missed root notes.md"
echo "$out" | grep -q "rfc-001.md" || fail "collect missed root rfc-001.md"
# L4: suffix-glob basename matches for **/*-design.md and **/*.draft.md
echo "$out" | grep -q "foo-design.md" || fail "collect missed root foo-design.md (suffix-glob **/*-design.md)"
echo "$out" | grep -q "bar.draft.md" || fail "collect missed root bar.draft.md (suffix-glob **/*.draft.md)"
ok "collect classifies repo-root files including suffix-glob basenames"

# --- 3. failed in-place move restores the repo (regression: bug #3) ---
mkdir -p "$T/solo"
mkrepo "$T/solo/repo"
SCRIPT="$SCRIPT" python3 - "$T/solo/repo" <<'PY'
import importlib.util, os, sys, argparse
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
src = sys.argv[1]
orig = Path.rename
def flaky(self, target):
    if str(target).endswith("-public"):
        raise OSError("simulated failure")
    return orig(self, target)
Path.rename = flaky
try:
    pd.cmd_retrofit(argparse.Namespace(path=src, name=None, public_name=None, private_name=None))
except SystemExit:
    pass
Path.rename = orig
PY
[ -d "$T/solo/repo/.git" ] || fail "failed move did not restore the repo"
[ -z "$(find "$T/solo" -name '*.wrap-tmp')" ] || fail "failed move left a temp path"
ok "failed in-place move restores the repo"

# --- in-place wrap from INSIDE the repo warns about the now-stale shell cwd ---
mkdir -p "$T/ipwarn"
mkrepo "$T/ipwarn/inrepo"
# the script prints resolved paths (macOS /var -> /private/var), so resolve here too
RP="$( cd "$T/ipwarn/inrepo" && pwd -P )"
out_ip="$( cd "$T/ipwarn/inrepo" && "$SCRIPT" retrofit 2>&1 )"
echo "$out_ip" | grep -q "may look stale" || fail "in-place wrap from inside the repo did not warn about the stale shell cwd"
echo "$out_ip" | grep -qF "cd $RP" || fail "stale-cwd note did not point at the wrapper to re-sync"
# the new-wrapper branch (retrofit --name X, a different name) also moves the
# repo out from under the shell, so it must warn too when run from inside
mkrepo "$T/elsewarn/myrepo"
RPE="$( cd "$T/elsewarn/myrepo" && pwd -P )"
out_else="$( cd "$T/elsewarn/myrepo" && "$SCRIPT" retrofit --name otherproj 2>&1 )"
echo "$out_else" | grep -q "may look stale" || fail "rename-from-inside (--name) did not warn about the stale shell cwd"
echo "$out_else" | grep -qF "cd $(dirname "$RPE")/otherproj" || fail "rename-from-inside note did not point at the new wrapper"
# a retrofit run with a path arg from OUTSIDE the repo must NOT warn (shell undisturbed)
mkrepo "$T/ext/extrepo"
out_ext="$( cd "$T" && "$SCRIPT" retrofit "$T/ext/extrepo" 2>&1 )"
echo "$out_ext" | grep -q "may look stale" && fail "retrofit with a path arg from outside wrongly warned about a stale cwd"
ok "in-place and rename-from-inside wraps warn about the stale shell cwd; a path-arg wrap from outside does not"

# --- stale-cwd warning fires when the shell is in a SUBDIRECTORY of the wrapped repo
#     (the `src in invoked_cwd.parents` branch), reached via an explicit path arg ---
mkrepo "$T/subcase/subrepo"
mkdir -p "$T/subcase/subrepo/deep/nested"
RPS="$( cd "$T/subcase/subrepo" && pwd -P )"
out_sub="$( cd "$T/subcase/subrepo/deep/nested" && "$SCRIPT" retrofit "$RPS" 2>&1 )"
echo "$out_sub" | grep -q "may look stale" || fail "retrofit from a subdir of the repo did not warn about the stale shell cwd"
ok "stale-cwd warning fires from a subdirectory of the wrapped repo"

# --- the re-sync `cd` (and the gh repo-create --source) are shell-escaped, so a
#     wrapper path with spaces yields a pasteable command (iter-1 codex L) ---
mkrepo "$T/sp ace/has repo"
out_sp="$( cd "$T/sp ace/has repo" && "$SCRIPT" retrofit 2>&1 )"
echo "$out_sp" | grep -q "may look stale" || fail "spaced-path in-place wrap did not warn"
# the cd line must be quoted/escaped so it pastes as one argument, not split on the
# space: shlex.quote wraps a spaced path in single quotes, so the cd target begins
# with a quote (no bare space between `cd ` and the path).
echo "$out_sp" | grep -qE "cd '/.*/sp ace/has repo'" \
  || fail "stale-cwd cd line is not shell-escaped for a path with spaces"
# the gh repo-create offer must escape BOTH the --source path AND the repo spec
# (the repo name `has repo-private` contains a space and would split when pasted)
gh_line="$( echo "$out_sp" | grep 'gh repo create' )"
echo "$gh_line" | grep -qE "source='/.*/sp ace/.*'" \
  || fail "gh repo-create --source is not shell-escaped for a path with spaces"
echo "$gh_line" | grep -qE "gh repo create '[^']*has repo-private'" \
  || fail "gh repo-create repo spec is not shell-escaped (splits on the space when pasted)"
ok "the re-sync cd and gh repo-create (spec + --source) are shell-escaped for paths with spaces"

# --- 4. check_plugin_configs matches only at a path-component boundary (bug #4) ---
# The function scans ~/.claude/{settings.json,plugins/known_marketplaces.json},
# so point HOME at a temp dir and assert /x/foo is NOT matched by /x/foobar.
mkdir -p "$T/cfghome/.claude"
echo '{ "p": "/Users/x/GitHub/foobar" }' > "$T/cfghome/.claude/settings.json"
if ! HOME="$T/cfghome" SCRIPT="$SCRIPT" python3 - <<'PY'
import importlib.util, os
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
cfg = Path(os.environ["HOME"]) / ".claude" / "settings.json"
# superset path must NOT trigger a false positive
assert pd.check_plugin_configs(Path("/Users/x/GitHub/foo")) == [], "matched superset /x/foobar"
# exact path must be flagged
cfg.write_text('{ "p": "/Users/x/GitHub/foo" }')
assert pd.check_plugin_configs(Path("/Users/x/GitHub/foo")) == [cfg], "exact path not flagged"
PY
then
  fail "check_plugin_configs did not match at a component boundary"
fi
ok "check_plugin_configs matches only at path-component boundaries"

# --- 4b. plugin command frontmatter is valid YAML (install validation regression) ---
# An unquoted value that starts with `[` (argument-hint: [a] [b]) is a YAML flow
# sequence, so Claude Code rejects the plugin: "did not find expected key".
# Quote every frontmatter value; parse with a YAML 1.1 parser when one is on PATH.
cmd_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../commands" && pwd -P)"
for cf in "$cmd_root"/*.md; do
  sed -n '2,/^---$/p' "$cf" | grep -v '^---$' | grep -vE '^(description|argument-hint): ".*"$' \
    && fail "$(basename "$cf"): a frontmatter value is not a double-quoted string: $(basename "$cf")"
done
if command -v ruby >/dev/null 2>&1; then
  ruby -ryaml -e '
    ok = true
    ARGV.each do |f|
      begin
        YAML.safe_load(File.read(f).split("---")[1])
      rescue => e
        puts "#{File.basename(f)}: #{e.message.lines.first}"; ok = false
      end
    end
    exit(ok ? 0 : 1)' "$cmd_root"/*.md || fail "plugin command frontmatter does not parse as YAML"
fi
ok "plugin command frontmatter is quoted and parses as YAML"

# --- 5. sync wires workspace + access + map for a multi-repo wrapper (feature) ---
mkdir -p "$T/multi"
mkrepo "$T/multi/multi-public"
mkrepo "$T/multi/multi-public-fork"
mkrepo "$T/multi/multi-private"
# Force the workspace on first create so the contents/merge/launcher sub-tests
# below have a file to inspect regardless of whether a VS Code-family editor is
# on PATH (portable on a headless box). Once it exists, an existing
# *.code-workspace is itself a detection signal, so later plain `sync`s refresh it.
"$SCRIPT" sync --wrapper "$T/multi" --workspace >/dev/null
ws="$T/multi/multi.code-workspace"
[ -f "$ws" ] || fail "sync did not write the workspace file"
if ! python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
paths = [f["path"] for f in w["folders"]]
assert paths[0] == "multi-public", f"canonical not first: {paths}"
assert set(paths) == {"multi-public", "multi-public-fork", "multi-private"}, paths
assert w["settings"]["terminal.integrated.cwd"] == "${workspaceFolder:multi-public}/..", w["settings"].get("terminal.integrated.cwd")
assert "workbench.colorCustomizations" in w["settings"]
# launcher runs plain `claude` rooted at the wrapper — no --add-dir, no env var
launcher = w["tasks"]["tasks"][0]
assert launcher["args"] == [], launcher["args"]
assert launcher["options"]["cwd"] == "${workspaceFolder:multi-public}/..", launcher["options"]["cwd"]
assert "env" not in launcher["options"], "env var wiring should be gone"
PY
then
  fail "sync wrote the wrong workspace contents"
fi
# every repo (not just canonical) gets a grant listing its siblings
for r in multi-public multi-public-fork multi-private; do
  sl="$T/multi/$r/.claude/settings.local.json"
  [ -f "$sl" ] || fail "sync did not write settings.local.json in $r"
  grep -q 'settings.local.json' "$T/multi/$r/.git/info/exclude" || fail "settings.local.json not locally excluded in $r"
done
if ! python3 - "$T/multi" <<'PY'
import json, sys, pathlib
wrapper = pathlib.Path(sys.argv[1])
repos = ["multi-public", "multi-public-fork", "multi-private"]
for r in repos:
    d = json.load(open(wrapper / r / ".claude" / "settings.local.json"))
    dirs = set(d["permissions"]["additionalDirectories"])
    expected = {f"../{o}" for o in repos if o != r}
    assert dirs == expected, f"{r}: {dirs} != {expected}"
    assert ".." not in dirs, "should grant enumerated siblings, not the ancestor"
PY
then
  fail "per-repo settings.local.json did not enumerate the correct siblings"
fi
grep -q "workspace map" "$T/multi/README.md" || fail "sync did not write the repo-map README"
grep -q 'cd .* && <your-agent>' "$T/multi/README.md" || fail "README does not lead with the launch primitive"
grep -q '/greenroom:sync\|greenroom.py sync' "$T/multi/README.md" || fail "README references a non-runnable sync command"
grep -q 'Launch your agent here, at the wrapper' "$T/multi/README.md" || fail "README trailing paragraph must point launches at the wrapper, not a sub-repo"
grep -q 'What each tool reads' "$T/multi/README.md" \
  || fail "README map lacks the tool table"
grep -q '### Repos' "$T/multi/README.md" \
  || fail "README map lacks the ### Repos heading before the repo table"
ok "README map carries the tool table"

# --- marker migration: a README with an OLD begin-marker variant (pre-rename,
# embedding the then-current command name) must still be detected and rewritten
# with the current marker, not skipped as "hand-authored" (#2). Detection keys
# off the stable `<!-- greenroom:begin` token, never the renamable command name.
mkdir -p "$T/markmig/markmig-public"; mkrepo "$T/markmig/markmig-public" >/dev/null
printf '# markmig\n\nIntro the user wrote.\n\n<!-- greenroom:begin (auto-generated by `/greenroom-sync`; edits inside are overwritten) -->\nstale map block\n<!-- greenroom:end -->\n\nTrailer the user wrote.\n' > "$T/markmig/README.md"
"$SCRIPT" sync --wrapper "$T/markmig" >/dev/null
grep -q '/greenroom:sync' "$T/markmig/README.md" || fail "sync did not migrate the old begin-marker to the current command name (#2)"
grep -q 'stale map block' "$T/markmig/README.md" && fail "sync left the stale managed block in place (#2)"
grep -q 'Intro the user wrote.' "$T/markmig/README.md" || fail "sync clobbered content before the marker"
grep -q 'Trailer the user wrote.' "$T/markmig/README.md" || fail "sync clobbered content after the marker"
ok "sync migrates an old begin-marker variant and refreshes the managed block (#2)"

# guard: a README with NO greenroom markers is still left alone (don't let the
# stable-token match get so loose it clobbers a hand-authored README).
printf '# handauthored\n\nNo markers here at all.\n' > "$T/markmig/README.md"
"$SCRIPT" sync --wrapper "$T/markmig" >/dev/null
grep -q 'No markers here at all.' "$T/markmig/README.md" || fail "sync clobbered a marker-less hand-authored README"
grep -q 'greenroom:begin' "$T/markmig/README.md" && fail "sync injected a managed block into a marker-less README"
ok "sync leaves a marker-less hand-authored README untouched"

# --- wrapper CLAUDE.md (pointer) and AGENTS.md (content) are generated (feature) ---
cm="$T/multi/CLAUDE.md"
am="$T/multi/AGENTS.md"
[ -f "$cm" ] || fail "sync did not write the wrapper CLAUDE.md"
[ -f "$am" ] || fail "sync did not write the wrapper AGENTS.md"
grep -q 'cd .* && claude' "$am" || fail "wrapper AGENTS.md missing the launch primitive"
grep -qi 'never published\|leak' "$am" || fail "wrapper AGENTS.md missing leak-hygiene orientation"
ok "wrapper AGENTS.md is generated with launch + leak guidance; CLAUDE.md pointer exists"

# wrapper CLAUDE.md is write-if-absent: a re-run must not clobber edits
echo 'SENTINEL-keepme' >> "$T/multi/CLAUDE.md"
"$SCRIPT" sync --wrapper "$T/multi" >/dev/null
grep -q 'SENTINEL-keepme' "$T/multi/CLAUDE.md" || fail "sync clobbered a hand-edited wrapper CLAUDE.md"
ok "wrapper CLAUDE.md is preserved on re-run (write-if-absent)"

ok "sync wires workspace, access, and map for a multi-repo wrapper"

# --- 93. sync REFRESHES a greenroom-authored wrapper AGENTS.md
#          (refresh-if-authored). write_agents_md was write-if-absent, so a
#          wrapper scaffolded by an older greenroom kept that release's
#          orientation text forever: template rewords never reached existing
#          wrappers, and the only remedy on offer ("delete it to regenerate")
#          loses any line the user added. Authored text now refreshes to the
#          current render; hand-edited text is still never touched. ---
refresh_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
mkdir -p "$T/refresh"
"$SCRIPT" new refreshme --init-public --parent "$T/refresh" >/dev/null
wr="$T/refresh/refreshme"
# Fixture: the wrapper as an older release wrote it (superseded generation 002),
# plus the current render to compare against. Both from the shipped templates.
python3 - \
  "$refresh_root/skills/greenroom/templates/legacy/wrapper_AGENTS.002.md" \
  "$refresh_root/skills/greenroom/templates/wrapper_AGENTS.md" \
  "$wr/AGENTS.md" "$T/refresh/expected.md" <<'PY'
import pathlib, sys
legacy, current, target, expected = (pathlib.Path(p) for p in sys.argv[1:5])
subs = {"{{PROJECT_NAME}}": "refreshme", "{{CANONICAL_DIR_NAME}}": "refreshme-public"}

def render(p):
    text = p.read_text()
    for k, v in subs.items():
        text = text.replace(k, v)
    return text

target.write_text(render(legacy))
expected.write_text(render(current))
PY
cmp -s "$wr/AGENTS.md" "$T/refresh/expected.md" \
  && fail "test bug: the superseded-generation fixture already equals the current render"
refresh_out="$("$SCRIPT" sync --wrapper "$wr")"
cmp -s "$wr/AGENTS.md" "$T/refresh/expected.md" \
  || fail "sync did not refresh a greenroom-authored wrapper AGENTS.md to the current template"
case "$refresh_out" in
  *"AGENTS.md:"*"(refreshed)"*) ;;
  *) fail "sync did not report the wrapper AGENTS.md as (refreshed): $refresh_out" ;;
esac
ok "sync refreshes a greenroom-authored wrapper AGENTS.md to the current template"

# the same file, now carrying a line the user added, is hand-edited: leave it.
printf '\n<!-- local note -->\n' >> "$wr/AGENTS.md"
hand_out="$("$SCRIPT" sync --wrapper "$wr")"
grep -q '<!-- local note -->' "$wr/AGENTS.md" \
  || fail "sync clobbered a hand-edited wrapper AGENTS.md"
case "$hand_out" in
  *"AGENTS.md:"*"(exists)"*) ;;
  *) fail "sync did not report a hand-edited wrapper AGENTS.md as (exists): $hand_out" ;;
esac
ok "sync leaves a hand-edited wrapper AGENTS.md untouched"

# --- upgrade: a legacy em-dash window.title is refreshed; a custom one is kept ---
python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
w["settings"]["window.title"] = "multi — ${activeFolderShort}${separator}${rootName}"
json.dump(w, open(sys.argv[1], "w"), indent="\t")
PY
"$SCRIPT" sync --wrapper "$T/multi" >/dev/null
python3 - "$ws" <<'PY' || exit 1
import json, sys
t = json.load(open(sys.argv[1]))["settings"]["window.title"]
assert "—" not in t, f"legacy em-dash window.title was not refreshed: {t!r}"
assert t == "multi: ${activeFolderShort}${separator}${rootName}", t
PY
# a user's custom title must survive
python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
w["settings"]["window.title"] = "my custom title"
json.dump(w, open(sys.argv[1], "w"), indent="\t")
PY
"$SCRIPT" sync --wrapper "$T/multi" >/dev/null
python3 - "$ws" <<'PY' || exit 1
import json, sys
t = json.load(open(sys.argv[1]))["settings"]["window.title"]
assert t == "my custom title", f"custom window.title was clobbered: {t!r}"
PY
ok "sync refreshes a legacy em-dash window.title but keeps a custom one"

# --- 6. sync merge adds a new repo and preserves a hand-added setting (feature) ---
python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
w["settings"]["editor.fontSize"] = 14
json.dump(w, open(sys.argv[1], "w"), indent="\t")
PY
mkrepo "$T/multi/multi-private-fork"
"$SCRIPT" sync --wrapper "$T/multi" >/dev/null
if ! python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
paths = {f["path"] for f in w["folders"]}
assert "multi-private-fork" in paths, f"new repo not added: {paths}"
assert w["settings"].get("editor.fontSize") == 14, "hand-added setting was clobbered"
PY
then
  fail "sync merge dropped a new repo or clobbered a customization"
fi
ok "sync merge adds new repos and preserves customizations"

# --- upgrade path: an existing workspace with a STALE launcher (no --add-dir,
#     plus a user's own task) gets the launcher refreshed, user task preserved ---
python3 - "$ws" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
w["tasks"]["tasks"] = [
    {"label": "Claude Code (multi-public)", "type": "shell", "command": "claude", "args": []},
    {"label": "my own task", "type": "shell", "command": "make test"},
]
json.dump(w, open(sys.argv[1], "w"), indent="\t")
PY
"$SCRIPT" sync --wrapper "$T/multi" >/dev/null
if ! python3 - "$ws" <<'PY'
import json, sys
tasks = json.load(open(sys.argv[1]))["tasks"]["tasks"]
labels = [t["label"] for t in tasks]
assert labels.count("Claude Code (multi-public)") == 1, f"launcher not deduped: {labels}"
assert "my own task" in labels, "user's own task was dropped"
launcher = next(t for t in tasks if t["label"].startswith("Claude Code ("))
assert launcher["args"] == [], f"refreshed launcher should drop --add-dir: {launcher['args']}"
assert launcher["options"]["cwd"].endswith("/.."), "refreshed launcher should root at the wrapper"
PY
then
  fail "sync did not refresh a stale launcher while keeping the user's tasks"
fi
ok "sync refreshes a stale launcher and preserves user tasks"

# --- 7. wrapper auto-detection: finds the project from inside a repo, but NOT
#        a generic clone parent like ~/GitHub (which would grant `..` over it) ---
( cd "$T/multi/multi-public-fork" && "$SCRIPT" sync >/dev/null ) || fail "sync could not detect the wrapper from inside a repo"
# A bare dir of repos with no -private sibling and no .code-workspace must be rejected.
mkdir -p "$T/looseGitHub"
mkrepo "$T/looseGitHub/randomtool"
mkrepo "$T/looseGitHub/another"
if ( cd "$T/looseGitHub/randomtool" && "$SCRIPT" sync >/dev/null 2>&1 ); then
  fail "sync wrongly treated a generic clone parent as a wrapper"
fi
[ -f "$T/looseGitHub/looseGitHub.code-workspace" ] && fail "sync wrote a workspace into a generic clone parent"
ok "wrapper auto-detection finds the project but not a generic clone parent"

# --- 8. agent-agnostic: new writes wrapper + per-repo AGENTS.md, Claude pointer, Gemini adapter ---
mkdir -p "$T/agtest"
"$SCRIPT" new agtest --parent "$T/agtest" >/dev/null
w="$T/agtest/agtest"
[ -f "$w/AGENTS.md" ] || fail "new did not write wrapper AGENTS.md"
[ -f "$w/agtest-private/AGENTS.md" ] || fail "new did not write per-repo private AGENTS.md"
ok "core writes wrapper AGENTS.md and per-repo private AGENTS.md"

for sub in docs/superpowers/specs docs/superpowers/plans; do
  [ -f "$w/agtest-private/$sub/.gitkeep" ] || fail "new did not scaffold $sub/.gitkeep in the private repo"
done
ok "new scaffolds docs/superpowers/{specs,plans} with .gitkeep"

# --- 9. Claude pointer is exactly '@AGENTS.md' ---
cm="$w/CLAUDE.md"
[ -f "$cm" ] || fail "new did not write wrapper CLAUDE.md"
[ "$(cat "$cm")" = "@AGENTS.md" ] || fail "wrapper CLAUDE.md content is not '@AGENTS.md' (got: $(cat "$cm"))"
ok "Claude pointer CLAUDE.md contains exactly '@AGENTS.md'"

grep -q '## What each tool reads' "$w/AGENTS.md" \
  || fail "wrapper AGENTS.md lacks the what-each-tool-reads table"
grep -q '## Commit messages' "$w/AGENTS.md" \
  || fail "wrapper AGENTS.md lacks the commit-message section"
ok "wrapper AGENTS.md carries the tool table and commit-message hint"

grep -q 'docs/superpowers/specs/' "$w/agtest-private/AGENTS.md" || fail "private AGENTS.md does not list docs/superpowers/specs/"
grep -q 'docs/superpowers/plans/' "$w/agtest-private/AGENTS.md" || fail "private AGENTS.md does not list docs/superpowers/plans/"
grep -q 'docs/superpowers/specs/' "$w/agtest-private/README.md" || fail "private README.md does not list docs/superpowers/specs/"
ok "private templates list docs/superpowers/{specs,plans}"

# --- 10. Gemini adapter sets contextFileName = AGENTS.md ---
gf="$w/.gemini/settings.json"
[ -f "$gf" ] || fail "new did not write .gemini/settings.json"
if ! python3 - "$gf" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("context", {}).get("fileName") == "AGENTS.md", f"wrong fileName: {d}"
PY
then
  fail ".gemini/settings.json is not valid JSON or has wrong contextFileName"
fi
ok "Gemini adapter .gemini/settings.json parses as JSON with context.fileName == AGENTS.md"

# --- 11. migration: greenroom-authored CLAUDE.md migrates to AGENTS.md + pointer ---
mkdir -p "$T/mig"
"$SCRIPT" new migtest --parent "$T/mig" >/dev/null
wm="$T/mig/migtest"
# Capture the produced AGENTS.md content, then simulate old layout:
# move AGENTS.md content into CLAUDE.md, remove AGENTS.md.
cp "$wm/AGENTS.md" "$wm/CLAUDE.md"
rm "$wm/AGENTS.md"
# Verify pre-conditions for the test.
[ ! -f "$wm/AGENTS.md" ] || fail "setup error: AGENTS.md should not exist before migration"
[ -f "$wm/CLAUDE.md" ] || fail "setup error: CLAUDE.md should exist before migration"
"$SCRIPT" sync --wrapper "$wm" >/dev/null 2>&1 || true
[ -f "$wm/AGENTS.md" ] || fail "migration: AGENTS.md not created after sync"
[ "$(cat "$wm/CLAUDE.md")" = "@AGENTS.md" ] || fail "migration: CLAUDE.md not replaced with pointer (got: $(cat "$wm/CLAUDE.md"))"
ok "migration: greenroom-authored CLAUDE.md migrates to AGENTS.md + pointer"

# --- 11b. migration recognizes a SUPERSEDED template generation. Test 11 above
#          copies the CURRENT AGENTS.md into CLAUDE.md, so it can only ever
#          prove that today's template matches itself. The wrappers that
#          actually need migrating were written by OLDER greenrooms, whose
#          orientation text has since been reworded. Every such rewording used
#          to silently turn "migrate it" into "warn: looks hand-edited", and no
#          existing test could see it. The fixture below is the v1.0 wrapper
#          text (0.1.0-alpha, commit 1fc24de), inlined rather than read from git
#          history so the assertion survives a shallow clone or a tarball. ---
mkdir -p "$T/migold"
# --init-public so a real -public repo exists: canonical then resolves to
# oldtest-public, which is what the frozen fixture below was rendered with.
"$SCRIPT" new oldtest --init-public --parent "$T/migold" >/dev/null
wo="$T/migold/oldtest"
rm "$wo/AGENTS.md"
cat > "$wo/CLAUDE.md" <<'LEGACY_V1'
# AGENTS.md -- oldtest (wrapper)

This is the **launch home** for the `oldtest` project: a plain directory (not a git repo) that holds the project's repos as subdirectories. Launching your agent here is the supported, canonical way to work on this project.

## How to launch (any editor)

From a terminal:

```bash
cd <this directory> && claude   # or: codex, gemini, ...
```

That is the whole rule. Because this directory is the launch cwd, every child repo below is readable and writable with no extra wiring, session history stays in **one** bucket, and each child repo's own `AGENTS.md` loads automatically the first time you touch its files. VS Code users can instead run the `Claude Code (oldtest-public)` task or open the `*.code-workspace` here. The repo map lives in `README.md` in this directory.

## Where to work

- `oldtest-public/` -- the public code (the published repo). The "stage."
- `*-private/` -- private notes, never published. The "green room."
- Other sibling repos (forks, docs) -- see the README map.

## Leak hygiene (must-know before you touch any repo)

- The `*-private` repo and this wrapper are **never published.** Nothing from them ships.
- Reference public artifacts by GitHub URL (commit SHA / PR number), never by local path. When pasting from private notes into a public PR/commit, strip path references. The path itself is a small leak.
- New design thinking, drafts, and review notes land in `*-private/`, not in the public repo.
LEGACY_V1
"$SCRIPT" sync --wrapper "$wo" >/dev/null 2>&1 || true
[ -f "$wo/AGENTS.md" ] || fail "migration: a superseded-generation CLAUDE.md was not migrated to AGENTS.md"
[ "$(cat "$wo/CLAUDE.md")" = "@AGENTS.md" ] \
  || fail "migration: superseded-generation CLAUDE.md not replaced with pointer (got: $(cat "$wo/CLAUDE.md"))"
ok "migration: a CLAUDE.md from a superseded template generation still migrates"

# --- 11c. drift guard: EVERY historical wrapper_AGENTS.md is still reachable.
#          11b only proves generation 001 migrates. The recurring failure is a
#          future reword that ships without snapshotting the outgoing text --
#          which silently strands every wrapper created by the release being
#          superseded, and no other test would notice. Walk the file's own git
#          history and require each distinct version to be either the current
#          template or a file in templates/legacy/. Skipped (not failed) when
#          history is unavailable, so a shallow clone or tarball still runs. ---
# REPO_ROOT is not set until much later in this file; derive it here rather than
# reorder the script around one test.
drift_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
legacy_dir="$drift_root/skills/greenroom/templates/legacy"
cur_tpl="$drift_root/skills/greenroom/templates/wrapper_AGENTS.md"
if ! git -C "$drift_root" rev-parse --git-dir >/dev/null 2>&1 \
   || [ -f "$(git -C "$drift_root" rev-parse --git-dir)/shallow" ]; then
  ok "drift guard skipped (no full git history available)"
else
  unsnapshotted=""
  # Two sources, unioned. `--follow` reads through renames but is heuristic, and
  # this repo has already moved the skill dir twice -- if it ever loses the
  # trail, the walk would quietly cover fewer commits and PASS. The `--all` glob
  # does not model renames at all, so it still finds the file at any past path.
  # Neither alone fails closed on a future move; together they do.
  for sha in $( { git -C "$drift_root" log --format=%H --follow \
                    -- skills/greenroom/templates/wrapper_AGENTS.md
                  git -C "$drift_root" log --all --format=%H \
                    -- '*wrapper_AGENTS.md'; } | sort -u); do
    blob="$T/blob-$sha.md"
    git -C "$drift_root" show "$sha:skills/greenroom/templates/wrapper_AGENTS.md" \
      > "$blob" 2>/dev/null \
      || git -C "$drift_root" show "$sha:templates/wrapper_AGENTS.md" \
        > "$blob" 2>/dev/null \
      || continue
    [ -s "$blob" ] || continue
    if cmp -s "$blob" "$cur_tpl"; then continue; fi
    found=""
    for snap in "$legacy_dir"/wrapper_AGENTS.*.md; do
      [ -e "$snap" ] || continue
      if cmp -s "$blob" "$snap"; then found=1; break; fi
    done
    [ -n "$found" ] || unsnapshotted="$unsnapshotted $sha"
  done
  [ -z "$unsnapshotted" ] || fail \
    "wrapper_AGENTS.md versions from these commits are in no legacy/ snapshot, so wrappers from those releases can no longer migrate:$unsnapshotted"
  ok "drift guard: every historical wrapper_AGENTS.md is current or snapshotted"
fi

# --- 12. migration: hand-edited CLAUDE.md is left untouched ---
mkdir -p "$T/mig2"
"$SCRIPT" new handtest --parent "$T/mig2" >/dev/null
wh="$T/mig2/handtest"
# Write clearly custom content into CLAUDE.md, remove AGENTS.md.
echo '# my hand edited notes
custom stuff' > "$wh/CLAUDE.md"
rm "$wh/AGENTS.md"
"$SCRIPT" sync --wrapper "$wh" >/dev/null 2>&1 || true
actual="$(cat "$wh/CLAUDE.md")"
if [ "$actual" = "@AGENTS.md" ]; then
  fail "migration: hand-edited CLAUDE.md was replaced with pointer"
fi
if ! echo "$actual" | grep -q 'my hand edited notes'; then
  fail "migration: hand-edited CLAUDE.md content was changed (got: $actual)"
fi
ok "migration: hand-edited CLAUDE.md is left untouched"

# --- 13. --with-private-fork creates the fork, wires it, neutralizes public-side PR text ---
mkdir -p "$T/forktest"
# --workspace so the fork-as-workspace-root assertion below is portable (no PATH probe needed).
out13="$("$SCRIPT" new forkproj --parent "$T/forktest" --init-public --with-private-fork --workspace 2>&1)"
fork_dir="$T/forktest/forkproj/forkproj-private-fork"
[ -d "$fork_dir/.git" ] || fail "--with-private-fork: private-fork dir not created as a git repo"

# remote is 'upstream', no 'origin'
remotes="$(git -C "$fork_dir" remote)"
echo "$remotes" | grep -q 'upstream' || fail "--with-private-fork: private-fork has no 'upstream' remote"
if echo "$remotes" | grep -q 'origin'; then
  fail "--with-private-fork: private-fork should have no 'origin' remote"
fi
ok "--with-private-fork: private-fork cloned with 'upstream' remote and no 'origin'"

# fork is a workspace folder root
wsfork="$T/forktest/forkproj/forkproj.code-workspace"
if ! python3 - "$wsfork" <<'PY'
import json, sys
w = json.load(open(sys.argv[1]))
paths = {f["path"] for f in w["folders"]}
assert "forkproj-private-fork" in paths, f"private-fork not in workspace: {paths}"
PY
then
  fail "--with-private-fork: private-fork not enumerated as a workspace folder root"
fi
ok "--with-private-fork: private-fork appears as workspace folder root"

# fork has a sibling grant (settings.local.json lists the other repos)
sl_fork="$fork_dir/.claude/settings.local.json"
[ -f "$sl_fork" ] || fail "--with-private-fork: private-fork has no settings.local.json"
if ! python3 - "$sl_fork" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
dirs = d["permissions"]["additionalDirectories"]
assert any("forkproj-public" in x for x in dirs), f"sibling public not in grant: {dirs}"
PY
then
  fail "--with-private-fork: private-fork settings.local.json missing sibling grant"
fi
ok "--with-private-fork: private-fork has sibling grant"

# public-side README map has no PR-direction claims
readme_fork="$T/forktest/forkproj/README.md"
if grep -qi 'PRs from here\|PR upstream\|push branches and open PRs\|open PRs from here' "$readme_fork"; then
  fail "README map asserts PR direction (neutralization not applied)"
fi
ok "README map contains no PR-direction claims"

# offer was printed for -private and -private-fork (but script did NOT create any GitHub repo)
echo "$out13" | grep -q 'gh repo create.*forkproj-private\b.*--private' || \
  fail "--with-private-fork: offer does not include forkproj-private"
echo "$out13" | grep -q 'gh repo create.*forkproj-private-fork.*--private' || \
  fail "--with-private-fork: offer does not include forkproj-private-fork"
# public repo must NOT appear in the offer
if echo "$out13" | grep 'gh repo create' | grep -v '\-private' | grep -q 'forkproj'; then
  fail "--with-private-fork: offer wrongly includes public repo"
fi
ok "--with-private-fork: offer printed for -private and -private-fork; public excluded"

# --- 14. collect: apply copies a text file (L1 regression -- binary-safe apply) ---
mkdir -p "$T/applytest/applytest-private"/{docs,notes,drafts,reviews,research}
mkrepo "$T/applytest/applytest-public"
( cd "$T/applytest/applytest-public"
  printf 'hello apply\n' > notes.md
  git add -A && git commit -qm "add notes"
)
"$SCRIPT" collect --public "$T/applytest/applytest-public" \
  --private "$T/applytest/applytest-private" --apply >/dev/null
# notes.md gets date-prefixed; just check something landed in notes/
[ -n "$(ls "$T/applytest/applytest-private/notes/")" ] || fail "collect --apply: notes/ is empty after apply"
grep -rq 'hello apply' "$T/applytest/applytest-private/notes/" || fail "collect --apply: content not preserved in notes/"
ok "collect --apply copies a text file with content intact (L1 binary-safe)"

# --- 15. collect: path-collision disambiguation preserves both files (C4 regression) ---
mkdir -p "$T/colltest/colltest-private"/{docs,notes,drafts,reviews,research}
mkrepo "$T/colltest/colltest-public"
( cd "$T/colltest/colltest-public"
  mkdir -p sub/a sub/b
  printf 'from a\n' > sub/a/notes.md
  printf 'from b\n' > sub/b/notes.md
  git add -A && git commit -qm "two notes"
)
out_coll="$( "$SCRIPT" collect --public "$T/colltest/colltest-public" \
  --private "$T/colltest/colltest-private" )"
# Both source paths must appear in the plan
echo "$out_coll" | grep -q "sub/a/notes.md" || fail "collect collision: sub/a/notes.md missing from plan"
echo "$out_coll" | grep -q "sub/b/notes.md" || fail "collect collision: sub/b/notes.md missing from plan"
# Both must map to distinct target names (disambiguation happened)
"$SCRIPT" collect --public "$T/colltest/colltest-public" \
  --private "$T/colltest/colltest-private" --apply >/dev/null
notes_count="$(ls "$T/colltest/colltest-private/notes/" | wc -l | tr -d ' ')"
[ "$notes_count" -ge 2 ] || fail "collect collision: only $notes_count file(s) in notes/ -- expected 2 (disambiguation failed)"
ok "collect path-collision disambiguation preserves both files (C4)"

# --- 16. _default_branch prefers local main over origin/HEAD (L3 regression) ---
# Create a repo with local main and a misleading origin/HEAD pointing at a different name.
mkdir -p "$T/branchtest"
mkrepo "$T/branchtest/local-repo"
( cd "$T/branchtest/local-repo"
  # Simulate a stale origin/HEAD pointing at nonexistent 'develop'
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop 2>/dev/null || true
)
db_out="$(SCRIPT="$SCRIPT" python3 - "$T/branchtest/local-repo" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
print(pd._default_branch(Path(sys.argv[1])))
PY
)"
[ "$db_out" = "main" ] || fail "_default_branch: expected 'main', got '$db_out' (should prefer local over origin/HEAD)"
ok "_default_branch prefers local main over stale origin/HEAD (L3)"

# --- 17. collect: a-b/foo-design.md AND a/b/foo-design.md both survive (M5 regression boundary) ---
# Prior fix (slash-to-dash prefix rename) produced the same flat name for both;
# one file was silently lost. The fix places each colliding file under a distinct
# stable-hash directory: docs/<shorthash>/foo-design.md.
mkdir -p "$T/m5test/m5test-private"/{docs,notes,drafts,reviews,research}
mkrepo "$T/m5test/m5test-public"
( cd "$T/m5test/m5test-public"
  mkdir -p a-b a/b
  printf 'from a-b dir\n' > a-b/foo-design.md
  printf 'from a/b dir\n' > a/b/foo-design.md
  git add -A && git commit -qm "add colliding design files"
)
"$SCRIPT" collect --public "$T/m5test/m5test-public" \
  --private "$T/m5test/m5test-private" --apply >/dev/null
# Both source paths must land as DISTINCT files (not the same target).
found_ab="$(find "$T/m5test/m5test-private" -type f -name 'foo-design.md' | wc -l | tr -d ' ')"
[ "$found_ab" -ge 2 ] || fail "M5: both a-b/foo-design.md and a/b/foo-design.md must land as distinct files; found $found_ab"
# Content from each source must be present somewhere in the private tree.
grep -rq 'from a-b dir' "$T/m5test/m5test-private" || fail "M5: content from a-b/foo-design.md not found in private"
grep -rq 'from a/b dir' "$T/m5test/m5test-private" || fail "M5: content from a/b/foo-design.md not found in private"
# Both files must land in DISTINCT parent directories (distinct hash dirs).
path_ab="$(find "$T/m5test/m5test-private" -type f -name 'foo-design.md' | sort)"
dir1="$(echo "$path_ab" | head -1 | xargs dirname)"
dir2="$(echo "$path_ab" | tail -1 | xargs dirname)"
[ "$dir1" != "$dir2" ] || fail "M5: both foo-design.md files share the same parent dir ($dir1); collision was not separated"
# The hash dirs themselves must be 16-char hex strings (new strategy, not old nesting).
hash1="$(basename "$dir1")"
hash2="$(basename "$dir2")"
echo "$hash1" | grep -qE '^[0-9a-f]{16}$' || fail "M5: hash dir '$hash1' is not 16-char hex (wrong collision strategy?)"
echo "$hash2" | grep -qE '^[0-9a-f]{16}$' || fail "M5: hash dir '$hash2' is not 16-char hex (wrong collision strategy?)"
[ "$hash1" != "$hash2" ] || fail "M5: both files got the same hash dir ($hash1); hashes must differ for distinct source paths"
# Coexistence of two files with the same name proves no file/dir conflict (the ancestor assertion fired pre-apply).
ok "M5: a-b/foo-design.md and a/b/foo-design.md both survive as distinct files under distinct hash dirs (collision boundary)"

# --- 18. _default_branch uses origin/HEAD default over stray local main (M6 regression boundary) ---
# Repo whose true default is master; a stray local main also exists.
# origin/HEAD points at master -- _default_branch must return master.
mkdir -p "$T/m6test"
( cd "$T/m6test"
  git init -q master-repo
  git -C master-repo config user.email t@t
  git -C master-repo config user.name t
  git -C master-repo config core.excludesfile /dev/null
  # Start on master branch (default for older git).
  git -C master-repo symbolic-ref HEAD refs/heads/master
  echo x > master-repo/README.md
  git -C master-repo add -A
  git -C master-repo commit -qm init
  # Create a stray local main branch.
  git -C master-repo branch main
  # Wire up a bare "origin" so origin/HEAD can point at master.
  git init --bare -q master-origin
  git -C master-repo remote add origin "$T/m6test/master-origin"
  git -C master-repo push -q origin master
  git -C master-origin symbolic-ref HEAD refs/heads/master
  git -C master-repo fetch -q origin
  git -C master-repo remote set-head origin master
)
m6_out="$(SCRIPT="$SCRIPT" python3 - "$T/m6test/master-repo" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
print(pd._default_branch(Path(sys.argv[1])))
PY
)"
[ "$m6_out" = "master" ] || fail "M6: expected 'master', got '$m6_out' (stray local main must not override origin/HEAD)"
ok "M6: _default_branch returns master when origin/HEAD says master, even with stray local main (M6 boundary)"

# --- 19. _default_branch preserves slash-containing branch names (M7 regression boundary) ---
# origin/HEAD points at refs/remotes/origin/release/stable.
# split("/")[-1] would return "stable" (wrong); the fix strips the fixed prefix
# "refs/remotes/origin/" and keeps the full remainder "release/stable".
mkdir -p "$T/m7test"
( cd "$T/m7test"
  git init -q slash-repo
  git -C slash-repo config user.email t@t
  git -C slash-repo config user.name t
  git -C slash-repo config core.excludesfile /dev/null
  git -C slash-repo symbolic-ref HEAD refs/heads/release/stable
  echo x > slash-repo/README.md
  git -C slash-repo add -A
  git -C slash-repo commit -qm init
  # Wire up a bare origin so origin/HEAD can point at release/stable.
  git init --bare -q slash-origin
  git -C slash-repo remote add origin "$T/m7test/slash-origin"
  git -C slash-repo push -q origin 'release/stable'
  git -C slash-origin symbolic-ref HEAD refs/heads/release/stable
  git -C slash-repo fetch -q origin
  git -C slash-repo remote set-head origin release/stable
)
# Assert setup is correct before calling _default_branch -- distinguishes setup failure from logic regression.
m7_setup_ref="$(git -C "$T/m7test/slash-repo" symbolic-ref refs/remotes/origin/HEAD)"
[ "$m7_setup_ref" = "refs/remotes/origin/release/stable" ] \
  || fail "M7 setup: origin/HEAD points at '$m7_setup_ref', expected refs/remotes/origin/release/stable"
m7_out="$(SCRIPT="$SCRIPT" python3 - "$T/m7test/slash-repo" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
print(pd._default_branch(Path(sys.argv[1])))
PY
)"
[ "$m7_out" = "release/stable" ] || fail "M7: expected 'release/stable', got '$m7_out' (slash in branch name must be preserved)"
ok "M7: _default_branch returns full slash-containing branch name release/stable (M7 boundary)"

# --- 20. collect: colliding notes both land dated (M8 regression boundary) ---
# Two notes-bucket files that share the same basename but live in different
# parent dirs, so they collide. The collision branch must apply target_name
# (with YYYY-MM-DD- date prefix) rather than src.name (undated).
# Files land at notes/<shorthash>/YYYY-MM-DD-<name> with distinct hash dirs.
# Use *.private.md suffix so both files classify into the notes bucket.
mkdir -p "$T/m8test/m8test-private"/{docs,notes,drafts,reviews,research}
mkrepo "$T/m8test/m8test-public"
( cd "$T/m8test/m8test-public"
  mkdir -p team-a team-b
  printf 'from team-a\n' > team-a/standup.private.md
  printf 'from team-b\n' > team-b/standup.private.md
  git add -A && git commit -qm "add colliding notes"
)
"$SCRIPT" collect --public "$T/m8test/m8test-public" \
  --private "$T/m8test/m8test-private" --apply >/dev/null
# Both files must exist in notes/ (distinct paths).
notes_files="$(find "$T/m8test/m8test-private/notes" -type f | sort)"
notes_count="$(echo "$notes_files" | wc -l | tr -d ' ')"
[ "$notes_count" -ge 2 ] || fail "M8: expected 2 notes files after collision, found $notes_count"
# Both must carry a YYYY-MM-DD- date prefix in their filename.
while IFS= read -r f; do
  fname="$(basename "$f")"
  echo "$fname" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}-' \
    || fail "M8: colliding note '$fname' is missing the YYYY-MM-DD- date prefix"
done <<< "$notes_files"
# Both must land at distinct hash dirs (notes/<hash>/YYYY-MM-DD-<name>).
ndir1="$(echo "$notes_files" | head -1 | xargs dirname)"
ndir2="$(echo "$notes_files" | tail -1 | xargs dirname)"
[ "$ndir1" != "$ndir2" ] || fail "M8: both colliding notes share the same parent dir ($ndir1); collision was not separated"
nhash1="$(basename "$ndir1")"
nhash2="$(basename "$ndir2")"
echo "$nhash1" | grep -qE '^[0-9a-f]{16}$' || fail "M8: hash dir '$nhash1' is not 16-char hex"
echo "$nhash2" | grep -qE '^[0-9a-f]{16}$' || fail "M8: hash dir '$nhash2' is not 16-char hex"
[ "$nhash1" != "$nhash2" ] || fail "M8: both colliding notes got the same hash dir ($nhash1); hashes must differ"
ok "M8: colliding notes both land dated under distinct hash dirs (M8 boundary)"

# --- 21. a stray non-greenroom .code-workspace must NOT qualify a dir as a wrapper (issue #4) ---
mkdir -p "$T/strayws"
mkrepo "$T/strayws/somerepo"
echo '{"folders":[{"path":"."}]}' > "$T/strayws/chezmoi.code-workspace"   # not greenroom's
( cd "$T/strayws/somerepo" && "$SCRIPT" sync ) >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "sync treated a stray-workspace dir as a wrapper"
[ ! -f "$T/strayws/CLAUDE.md" ] || fail "sync scaffolded CLAUDE.md into a stray-workspace dir"
[ ! -f "$T/strayws/AGENTS.md" ] || fail "sync scaffolded AGENTS.md into a stray-workspace dir"
ok "stray non-greenroom .code-workspace does not qualify a wrapper"

# --- 22. explicit --wrapper at a forbidden root is refused, nothing written (issue #4) ---
fake_home="$T/fakehome"
mkdir -p "$fake_home"
mkrepo "$fake_home/proj"
HOME="$fake_home" "$SCRIPT" sync --wrapper "$fake_home" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "sync --wrapper \$HOME was not refused"
[ ! -f "$fake_home/CLAUDE.md" ] || fail "sync wrote CLAUDE.md into \$HOME"
[ ! -f "$fake_home/AGENTS.md" ] || fail "sync wrote AGENTS.md into \$HOME"
ok "explicit --wrapper at \$HOME is refused and writes nothing"

# --- 23. a greenroom sentinel workspace DOES qualify; sentinel-only wrapper re-syncs cleanly ---
mkdir -p "$T/realwrap"
mkrepo "$T/realwrap/realwrap-public"
mkrepo "$T/realwrap/realwrap-private"
# --workspace forces the sentinel-bearing file so this test is about the sentinel,
# not about whether an editor is on PATH.
( cd "$T/realwrap/realwrap-public" && "$SCRIPT" sync --workspace ) >/dev/null
grep -q '"greenroom"' "$T/realwrap"/*.code-workspace || fail "sync did not stamp the greenroom sentinel"
# Isolate the workspace sentinel as the SOLE signal: drop both the -private sibling
# and the .greenroom marker, so only the sentinel can keep it a wrapper on re-sync.
rm -rf "$T/realwrap/realwrap-private"
rm -f "$T/realwrap/.greenroom"
( cd "$T/realwrap/realwrap-public" && "$SCRIPT" sync --workspace ) >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "sentinel-only wrapper no longer recognized on re-sync"
ok "greenroom sentinel workspace qualifies a wrapper on its own"

# --- 23b. sync adds docs/superpowers/{specs,plans} to an existing private repo (feature) ---
mkdir -p "$T/spwrap"
mkrepo "$T/spwrap/spwrap-public"
mkrepo "$T/spwrap/spwrap-private"
mkdir -p "$T/spwrap/spwrap-private/docs"
echo "keep me" > "$T/spwrap/spwrap-private/docs/existing-design.md"
out="$( cd "$T/spwrap/spwrap-public" && "$SCRIPT" sync )"
for sub in docs/superpowers/specs docs/superpowers/plans; do
  [ -f "$T/spwrap/spwrap-private/$sub/.gitkeep" ] || fail "sync did not add $sub/.gitkeep"
done
grep -q '^keep me$' "$T/spwrap/spwrap-private/docs/existing-design.md" || fail "sync disturbed an existing docs file"
echo "$out" | grep -q 'superpowers: specs/, plans/ (added)' || fail "sync summary lacks the added line (out: $out)"
ok "sync adds docs/superpowers/{specs,plans} to an existing private repo"
# second sync: no change, reported present
# .claude/ and .git/ are pruned: the grants writer rewrites settings.local.json
# (identical, add-only content) on every sync, so the snapshot stays scoped to
# the doc folders and other repo content. It compares content checksums, not
# mtimes, so a rewrite that lands in the same wall-clock second is still caught.
before="$(find "$T/spwrap/spwrap-private" \( -name .git -o -name .claude \) -prune -o -type f -exec cksum {} + | sort)"
out2="$( cd "$T/spwrap/spwrap-public" && "$SCRIPT" sync )"
after="$(find "$T/spwrap/spwrap-private" \( -name .git -o -name .claude \) -prune -o -type f -exec cksum {} + | sort)"
[ "$before" = "$after" ] || fail "second sync rewrote files in the private repo"
echo "$out2" | grep -q 'superpowers: specs/, plans/ (present)' || fail "second sync does not report present (out: $out2)"
ok "sync is idempotent for docs/superpowers and reports present"
# partial: specs/ exists with a file, plans/ missing, specs/.gitkeep missing
mkdir -p "$T/spwrap/spwrap-private/docs/superpowers/specs"
rm -rf "$T/spwrap/spwrap-private/docs/superpowers/plans"
rm -f "$T/spwrap/spwrap-private/docs/superpowers/specs/.gitkeep"
echo "dated" > "$T/spwrap/spwrap-private/docs/superpowers/specs/2026-01-01-x-design.md"
out3="$( cd "$T/spwrap/spwrap-public" && "$SCRIPT" sync )"
[ -f "$T/spwrap/spwrap-private/docs/superpowers/plans/.gitkeep" ] || fail "sync did not restore plans/"
[ -f "$T/spwrap/spwrap-private/docs/superpowers/specs/.gitkeep" ] || fail "sync did not restore a missing specs/.gitkeep"
grep -q '^dated$' "$T/spwrap/spwrap-private/docs/superpowers/specs/2026-01-01-x-design.md" || fail "sync disturbed a spec"
echo "$out3" | grep -q 'superpowers: specs/, plans/ (added)' || fail "partial restore not reported as added (out: $out3)"
ok "sync restores a missing superpowers subdir and .gitkeep without touching specs"
# public-only wrapper: no private repo, no superpowers line, exit 0
mkdir -p "$T/spwrap2"
mkrepo "$T/spwrap2/spwrap2-public"
# --wrapper names it explicitly: with no marker, sentinel, or -private
# sibling, walk-up detection rightly refuses a bare repo parent (test 21/22).
out4="$( cd "$T/spwrap2/spwrap2-public" && "$SCRIPT" sync --wrapper "$T/spwrap2" )" && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "public-only wrapper sync failed (rc $rc)"
echo "$out4" | grep -q 'superpowers' && fail "public-only wrapper printed a superpowers line" || true
ok "sync on a public-only wrapper prints no superpowers line"
# unwritable private repo: warn, exit non-zero
mkdir -p "$T/spwrap3"
mkrepo "$T/spwrap3/spwrap3-public"
mkrepo "$T/spwrap3/spwrap3-private"
chmod a-w "$T/spwrap3/spwrap3-private"
out5="$( cd "$T/spwrap3/spwrap3-public" && "$SCRIPT" sync 2>&1 )" && rc=0 || rc=$?
chmod u+w "$T/spwrap3/spwrap3-private"
[ "$rc" -ne 0 ] || fail "sync succeeded despite an unwritable private repo (out: $out5)"
echo "$out5" | grep -q 'superpowers' || fail "unwritable private repo produced no superpowers warning (out: $out5)"
ok "sync warns and exits non-zero when the private repo cannot take the superpowers folders"
# custom --private-name: the configured private repo (role evidence in its
# AGENTS.md, no -private suffix to reveal it) gets the folders too
mkdir -p "$T/spwrap4"
"$SCRIPT" new demo --parent "$T/spwrap4" --private-name notes >/dev/null
rm -rf "$T/spwrap4/demo/notes/docs/superpowers"
sp4_out="$("$SCRIPT" sync --wrapper "$T/spwrap4/demo" 2>&1)" \
  || fail "spwrap4: custom --private-name sync exited non-zero (out: $sp4_out)"
for sub in docs/superpowers/specs docs/superpowers/plans; do
  [ -f "$T/spwrap4/demo/notes/$sub/.gitkeep" ] || fail "sync did not add $sub/.gitkeep to a custom --private-name repo"
done
echo "$sp4_out" | grep -q 'superpowers: specs/, plans/ (added)' \
  || fail "custom --private-name sync summary lacks the added line (out: $sp4_out)"
ok "sync adds the superpowers folders to a custom --private-name private repo"
# private-canonical wrapper: the canonical IS the configured private repo;
# the src-exclusion in the name-convention lookup must not hide it
mkdir -p "$T/spwrap5"
"$SCRIPT" new demo --parent "$T/spwrap5" >/dev/null
sp5_out="$("$SCRIPT" sync --wrapper "$T/spwrap5/demo" --canonical demo-private 2>&1)" \
  || fail "spwrap5: private-canonical sync exited non-zero (out: $sp5_out)"
echo "$sp5_out" | grep -q 'superpowers: specs/, plans/ (present)' \
  || fail "private-canonical sync lacks the superpowers present line (out: $sp5_out)"
[ -f "$T/spwrap5/demo/demo-private/docs/superpowers/specs/.gitkeep" ] \
  || fail "private-canonical wrapper is missing the superpowers specs folder"
ok "sync reports the superpowers folders in a private-canonical wrapper"
# legacy plain private/ dir: the name-convention fallback gets the folders too
mkdir -p "$T/spwrap6"
mkrepo "$T/spwrap6/x-public"
mkrepo "$T/spwrap6/private"
sp6_out="$("$SCRIPT" sync --wrapper "$T/spwrap6" 2>&1)" \
  || fail "spwrap6: legacy private/ sync exited non-zero (out: $sp6_out)"
for sub in docs/superpowers/specs docs/superpowers/plans; do
  [ -f "$T/spwrap6/private/$sub/.gitkeep" ] || fail "sync did not add $sub/.gitkeep to a legacy private/ dir"
done
echo "$sp6_out" | grep -q 'superpowers: specs/, plans/ (added)' \
  || fail "legacy private/ sync summary lacks the added line (out: $sp6_out)"
ok "sync adds docs/superpowers to a legacy private/ dir"

# --- 24. GREENROOM_ROOT boundary: a wrapper above the boundary is refused ---
mkdir -p "$T/below/proj"
mkrepo "$T/below/proj/proj-public"
mkrepo "$T/below/proj/proj-private"
# boundary at $T/below: the wrapper $T/below/proj is below it -> allowed
GREENROOM_ROOT="$T/below" sh -c "cd '$T/below/proj/proj-public' && '$SCRIPT' sync" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "GREENROOM_ROOT wrongly refused a wrapper below the boundary"
# boundary at $T/below/proj: $T/below/proj IS the boundary -> refused as a wrapper target
GREENROOM_ROOT="$T/below/proj" "$SCRIPT" sync --wrapper "$T/below/proj" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "GREENROOM_ROOT did not refuse its own dir as a wrapper"
ok "GREENROOM_ROOT refuses its own dir and any ancestor as a wrapper"

# --- 25. GREENROOM_ROOT is a valid PARENT (target vs parent split, issue #4 / iter-1 codex M) ---
# The documented workflow: GREENROOM_ROOT="$HOME/GitHub"; new --parent "$HOME/GitHub".
mkdir -p "$T/grroot"
GREENROOM_ROOT="$T/grroot" "$SCRIPT" new demo --parent "$T/grroot" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "new --parent \$GREENROOM_ROOT was refused (boundary should be a valid parent)"
[ -d "$T/grroot/demo/demo-private" ] || fail "new --parent \$GREENROOM_ROOT did not create the wrapper"
# retrofit of a repo directly under the boundary is likewise allowed
mkrepo "$T/grroot/leaf"
GREENROOM_ROOT="$T/grroot" "$SCRIPT" retrofit "$T/grroot/leaf" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "retrofit of a repo directly under \$GREENROOM_ROOT was refused"
[ -d "$T/grroot/leaf/leaf-private/.git" ] || fail "retrofit under \$GREENROOM_ROOT did not scaffold the private repo"
# but the boundary itself is still refused as a scaffold TARGET, and an ancestor as a parent
GREENROOM_ROOT="$T/grroot" "$SCRIPT" new x --parent "$T" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "new --parent above the boundary was allowed (should be refused)"
# retrofit of an ALREADY-WRAPPED repo whose wrapper IS the boundary must be refused
# (wrapper == parent == GREENROOM_ROOT; the final target must clear _is_forbidden_root,
# not just _is_forbidden_parent) (iter-4 codex M, greenroom.py:913)
mkdir -p "$T/atroot"
mkrepo "$T/atroot/atroot-public"                                  # makes $T/atroot look already-wrapped
mkdir -p "$T/atroot/atroot-private"                               # -private sibling => _looks_like_wrapper
GREENROOM_ROOT="$T/atroot" "$SCRIPT" retrofit "$T/atroot/atroot-public" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "retrofit into a wrapper that IS \$GREENROOM_ROOT was allowed (should be refused)"
[ ! -f "$T/atroot/atroot.code-workspace" ] || fail "retrofit scaffolded into the boundary despite refusal"
# and a project created under the boundary can still be synced afterward (not stranded by the walk-stop)
GREENROOM_ROOT="$T/grroot" sh -c "cd '$T/grroot/leaf/leaf-public' && '$SCRIPT' sync" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -eq 0 ] || fail "a wrapper created under \$GREENROOM_ROOT could not be synced afterward"
ok "GREENROOM_ROOT is a valid parent for new/retrofit, still refused as a target and above"

# --- 26. workspace sentinel requires {"wrapper": true}, not just any greenroom key (iter-1 claude-code M/L) ---
mkdir -p "$T/sent"
mkrepo "$T/sent/somerepo"
echo '{"folders":[{"path":"."}],"greenroom":{}}' > "$T/sent/x.code-workspace"     # dict but no wrapper:true
( cd "$T/sent/somerepo" && "$SCRIPT" sync ) >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "an empty greenroom:{} workspace wrongly qualified a wrapper"
echo '{"folders":[{"path":"."}],"greenroom":"yes"}' > "$T/sent/x.code-workspace"  # non-dict value
( cd "$T/sent/somerepo" && "$SCRIPT" sync ) >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "a non-dict greenroom value wrongly qualified a wrapper"
ok "workspace sentinel requires {\"wrapper\": true}, not just any greenroom key"

# --- 27. a non-UTF-8 / undecodable .code-workspace is skipped, not a crash (iter-2 claude-code L) ---
mkdir -p "$T/badenc"
mkrepo "$T/badenc/somerepo"
printf '\xff\xfe\x00bad' > "$T/badenc/x.code-workspace"                            # invalid UTF-8 bytes
( cd "$T/badenc/somerepo" && "$SCRIPT" sync ) >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "an undecodable .code-workspace wrongly qualified a wrapper"
ok "an undecodable .code-workspace is skipped without crashing classification"

# --- 28. skill identity + frontmatter actually parses as YAML.
#         The npx skills CLI derives the install dir and registry slug from the
#         `name:` field, not the repo directory, and parseSkillMd() wraps the YAML
#         parse in try/catch returning null -- so malformed frontmatter makes the
#         skill vanish from the registry with NO error. Assert it parses, rather
#         than asserting one fixed string, so any future breakage is caught. ---
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SKILL_MD="$REPO_ROOT/skills/greenroom/SKILL.md"
[ -f "$SKILL_MD" ] || fail "skills/greenroom/SKILL.md is missing"
# README's manual-install block says `./install.sh`, which needs the exec bit. The
# suite invokes it as `bash install.sh` everywhere, so nothing else would notice.
[ -x "$REPO_ROOT/install.sh" ] || fail "install.sh is not executable, but README tells users to run ./install.sh"
[ ! -f "$REPO_ROOT/SKILL.md" ] || fail "a root SKILL.md exists (whole repo would install as one skill)"
[ ! -e "$REPO_ROOT/skills/greenroom-setup" ] || fail "the old skills/greenroom-setup/ still exists"
python3 - "$SKILL_MD" <<'PY' || fail "SKILL.md frontmatter is not valid, parseable YAML"
import re, sys, pathlib
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.match(r"^---\r?\n(.*?)\r?\n---\r?\n", raw, re.S)
assert m, "no frontmatter block at the very start of the file"
try:
    import yaml
except ImportError:
    # No PyYAML. Do NOT hand-roll a parser -- a strict line check rejects valid
    # YAML (block scalars, nested maps) and would make this test's verdict depend
    # on the developer's Python environment. Assert only what a regex can honestly
    # verify -- a top-level `name: greenroom` line -- and skip the rest.
    assert re.search(r"(?m)^name:[ \t]*greenroom[ \t]*$", m.group(1)), \
        "no top-level `name: greenroom` line in the frontmatter"
    # Keep the one check that needs no parser: an unquoted `: ` inside the
    # description plain scalar is what silently dropped this skill from the
    # registry once. It costs nothing and is a strict subset of the YAML parse, so
    # the degraded path still guards the known failure rather than just passing.
    desc = re.search(r"(?ms)^description:[ \t]*(.*?)(?=\n[a-zA-Z_-]+:|\Z)", m.group(1))
    assert desc, "no description in the frontmatter"
    assert ": " not in desc.group(1) or desc.group(1).lstrip()[:1] in "\"'|>", \
        "description holds an unquoted `: ` -- the YAML parser will drop this skill"
    print("NOTE: PyYAML absent -- checked name: and the description colon rule only")
    sys.exit(0)
data = yaml.safe_load(m.group(1))
assert isinstance(data, dict), "frontmatter is not a mapping"
for field in ("name", "description"):
    assert isinstance(data.get(field), str) and data[field], f"{field} missing or not a string"
assert data["name"] == "greenroom", f"name is {data['name']!r}, expected 'greenroom'"
assert len(data["description"]) <= 1024, "description exceeds the 1024-char spec cap"
PY
ok "SKILL.md frontmatter parses as YAML with name: greenroom"

# --- 29. PAYLOAD SELF-SUFFICIENCY. `npx skills add` copies skills/greenroom/ and
#         nothing else. Copy that directory ALONE into a bare temp dir and drive a
#         full scaffold from it. This is the exact failure mode that shipped before:
#         a SKILL.md documenting a script and templates that were not in the payload. ---
iso="$T/isolated"
mkdir -p "$iso"
cp -R "$REPO_ROOT/skills/greenroom" "$iso/greenroom"
[ -x "$iso/greenroom/scripts/greenroom.py" ] || fail "greenroom.py is not executable in the tracked payload"
mkdir -p "$T/isoparent"
# ...but the scaffold itself is driven through python3 with the exec bit STRIPPED.
# A tarball/zip channel may not preserve it, and SKILL.md's resolver deliberately
# invokes via python3 for that reason -- exercising ./scripts/greenroom.py here
# would make this test depend on the one bit the distribution may drop.
chmod -x "$iso/greenroom/scripts/greenroom.py"
( cd "$iso/greenroom" && python3 ./scripts/greenroom.py new isoproj --init-public --parent "$T/isoparent" ) >/dev/null \
  || fail "the standalone skill payload cannot scaffold a project with no exec bit"
[ -d "$T/isoparent/isoproj/isoproj-public/.git" ] || fail "isolated payload did not init the public repo"
[ -d "$T/isoparent/isoproj/isoproj-private/docs" ] || fail "isolated payload did not create the private buckets"
[ -f "$T/isoparent/isoproj/isoproj-private/AGENTS.md" ] || fail "isolated payload could not render its templates"
[ -f "$T/isoparent/isoproj/.greenroom" ] || fail "isolated payload did not write the .greenroom marker"
# The superseded-template snapshots are payload, not repo housekeeping: without
# them a shipped greenroom silently stops migrating pre-AGENTS.md wrappers and
# calls their CLAUDE.md hand-edited instead. A scaffold still succeeds without
# them, so only an explicit presence check catches a packaging rule that drops
# the directory.
for snap in "$REPO_ROOT"/skills/greenroom/templates/legacy/wrapper_AGENTS.*.md; do
  [ -e "$snap" ] || fail "no superseded-template snapshots are tracked; migration coverage has been lost"
  [ -f "$iso/greenroom/templates/legacy/$(basename "$snap")" ] \
    || fail "the payload is missing superseded template $(basename "$snap"); shipped greenroom cannot migrate wrappers from that release"
done
# SKILL.md routes to `sync` and `collect` too, and to references/*.md. A typo in a
# router link is a dead pointer -- the same "documented but not shipped" bug class. ---
for ref in $(grep -o 'references/[A-Za-z0-9_-]*\.md' "$iso/greenroom/SKILL.md" | sort -u); do
  [ -f "$iso/greenroom/$ref" ] || fail "SKILL.md routes to $ref, which is not in the payload"
done
( cd "$iso/greenroom" && python3 ./scripts/greenroom.py collect --help ) >/dev/null \
  || fail "the isolated payload cannot run the collect subcommand"
( cd "$T/isoparent/isoproj/isoproj-public" && python3 "$iso/greenroom/scripts/greenroom.py" sync ) >/dev/null \
  || fail "the isolated payload cannot sync the wrapper it just scaffolded"
[ -f "$T/isoparent/isoproj/README.md" ] || fail "isolated-payload sync did not write the wrapper repo map"
ok "skills/greenroom/ is self-sufficient: it scaffolds, syncs, and ships every reference it routes to"

# --- 30. context budget. A loaded skill stays resident across turns, and the
#         description sits in the skill listing every session. Both regrow silently
#         unless asserted. ---
# The ceilings carry real headroom on purpose: this guards against silent
# REGROWTH, not against a one-sentence clarification. The file sits near 1,360
# words -- roughly a third of it the path resolver, which has to be pasteable --
# so 1,800 leaves room for an edit without licensing another section. When one
# does trip, move detail into references/ rather than raising the number.
desc_len="$(sed -n 's/^description: //p' "$SKILL_MD" | head -1 | tr -d '\n' | wc -c | tr -d ' ')"
[ "$desc_len" -le 450 ] || fail "description is $desc_len chars (budget: 450) -- trim it"
skill_words="$(wc -w < "$SKILL_MD" | tr -d ' ')"
[ "$skill_words" -le 1800 ] \
  || fail "SKILL.md is $skill_words words (budget: 1800) -- move detail into references/"
ok "context budget holds (description ${desc_len}c, SKILL.md ${skill_words}w)"

# --- 31. no UNCONDITIONAL reliance on plugin-only variables. ${CLAUDE_PLUGIN_ROOT}
#         is defined only by the Claude Code plugin runtime; it is unset under
#         `npx skills add` and under every other harness. The path resolver may
#         probe it, but only with a `:-` default so an unset value degrades to a
#         miss instead of an empty-prefix path. ---
# Matches a PATH BUILT from the variable -- `${CLAUDE_PLUGIN_ROOT}` or a bare
# `$CLAUDE_PLUGIN_ROOT/` -- while leaving prose that merely names it alone. The
# `:-` form is excluded by the `[^:]` after the name.
bare_ref="$(grep -rnE '\$\{CLAUDE_PLUGIN_ROOT[^:]|\$CLAUDE_PLUGIN_ROOT/' "$REPO_ROOT/skills/" || true)"
[ -z "$bare_ref" ] \
  || fail "skills/ builds a path from \${CLAUDE_PLUGIN_ROOT} with no :- default (undefined on a standalone install): $bare_ref"
ok "skill content relies on no plugin-only path variable"

# --- 32. commands stay hollow. They are Claude-Code-only sugar; `npx skills` never
#         reads commands/. Any logic here is logic a skills.sh user cannot reach. ---
skill_name="$(sed -n 's/^name:[[:space:]]*//p' "$SKILL_MD" | head -1 | tr -d '[:space:]')"
for cmd in "$REPO_ROOT"/commands/*.md; do
  lines="$(wc -l < "$cmd" | tr -d ' ')"
  [ "$lines" -le 15 ] || fail "$(basename "$cmd") is $lines lines (hollow-command budget: 15)"
  ! grep -q '```' "$cmd" || fail "$(basename "$cmd") contains a code block (logic belongs in the skill)"
  # Now that the commands are hollow, the skill's NAME is the only thing linking a
  # slash command to any behaviour. This release renamed the skill twice; a third
  # rename would leave /new, /add and /sync invoking nothing, and every other
  # assertion here would still pass. The failure would surface only at use time.
  grep -q "\`$skill_name\` skill" "$cmd" \
    || fail "$(basename "$cmd") does not invoke the \`$skill_name\` skill by name (renamed without updating it?)"
done
ok "slash commands are hollow triggers that name the skill they invoke"

# --- 33. manual install links the skill, and the script + templates come with it ---
mh="$T/manualhome"
mkdir -p "$mh"
HOME="$mh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh failed"
[ -L "$mh/.claude/skills/greenroom" ] || fail "manual install did not create the /greenroom skill link"
[ -f "$mh/.claude/skills/greenroom/SKILL.md" ] || fail "the skill link does not expose a SKILL.md"
[ -e "$mh/.claude/skills/greenroom/scripts/greenroom.py" ] || fail "the skill link does not expose scripts/"
[ -e "$mh/.claude/skills/greenroom/templates/private_AGENTS.md" ] || fail "the skill link does not expose templates/"
[ ! -e "$mh/.claude/skills/greenroom-setup" ] || fail "manual install still creates the old greenroom-setup name"
ok "manual install gives /greenroom with its script and templates attached"

# --- 34. manual install is idempotent: a second run links nothing new and errors nothing ---
out2="$(HOME="$mh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "second install.sh run errored"
echo "$out2" | grep -q "SKIP" && fail "second install.sh run hit an unexpected SKIP: $out2"
# The skill link now lives at the same path an ancient root symlink used, so a
# too-broad migration match would "migrate" the healthy link on every re-run.
echo "$out2" | grep -q "migrated:" && fail "second install.sh run reported a migration that never happened: $out2"
[ -L "$mh/.claude/skills/greenroom" ] || fail "idempotent run dropped the greenroom link"
ok "manual install is idempotent (re-run is clean, no phantom migration)"

# --- 35. migration: the old script-root shim (a real dir of our symlinks, no
#          SKILL.md) sat at exactly the path the renamed skill now claims. Left in
#          place it is not a symlink, so link_one would SKIP it and the install
#          would silently no-op. It must be detected and removed. ---
sh_mig="$T/shimhome"
mkdir -p "$sh_mig/.claude/skills/greenroom"
# The legacy shim pointed at the REPO ROOT's scripts/ and templates/, which moved
# into skills/greenroom/ -- so in a real upgrade these links are dangling. Use the
# real legacy targets, or the test passes on a layout that never shipped.
ln -s "$REPO_ROOT/scripts" "$sh_mig/.claude/skills/greenroom/scripts"
ln -s "$REPO_ROOT/templates" "$sh_mig/.claude/skills/greenroom/templates"
[ ! -e "$sh_mig/.claude/skills/greenroom/scripts" ] || fail "test bug: the legacy shim fixture is not dangling"
ln -s "$REPO_ROOT/skills/greenroom" "$sh_mig/.claude/skills/greenroom-setup"   # old skill name too
HOME="$sh_mig" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored migrating the old shim"
[ -L "$sh_mig/.claude/skills/greenroom" ] || fail "the old shim dir was not replaced by the skill symlink"
[ -f "$sh_mig/.claude/skills/greenroom/SKILL.md" ] || fail "post-migration greenroom link has no SKILL.md"
[ ! -e "$sh_mig/.claude/skills/greenroom-setup" ] || fail "the stale greenroom-setup link survived migration"
ok "the old script-root shim and the greenroom-setup link are migrated away"

# --- 36. migration: an even older installer symlinked this path straight at the
#          repo root, which exposed .claude-plugin/plugin.json. ---
gh_mig="$T/mighome"
mkdir -p "$gh_mig/.claude/skills"
ln -s "$REPO_ROOT" "$gh_mig/.claude/skills/greenroom"            # simulate the old root-symlink layout
HOME="$gh_mig" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored migrating an old root symlink"
[ -f "$gh_mig/.claude/skills/greenroom/SKILL.md" ] || fail "migration did not leave a working skill link"
[ ! -e "$gh_mig/.claude/skills/greenroom/.claude-plugin/plugin.json" ] || fail "migration left the plugin manifest exposed"
ok "an old greenroom->repo-root symlink is migrated to the real skill link"

# --- 37. an UNRELATED symlink the user placed at the skill path is NOT removed,
#          repointed, or written through. Migration skips it on ownership, and
#          link_one must skip it too -- otherwise the link survives migration only
#          to be silently replaced one step later. ---
ug="$T/unrelhome"
mkdir -p "$ug/.claude/skills" "$ug/somewhere-else"
ln -s "$ug/somewhere-else" "$ug/.claude/skills/greenroom"        # user's own symlink, not ours
out4="$(HOME="$ug" bash "$REPO_ROOT/install.sh" 2>&1)" && rc=0 || rc=$?
# An install that installed no skill is a failed install, not a quiet no-op.
[ "$rc" -ne 0 ] || fail "install.sh reported success after installing no skill: $out4"
echo "$out4" | grep -q "installed 0 of 1 skill" || fail "install.sh did not say it installed nothing: $out4"
echo "$out4" | grep -q "re-run install.sh" || fail "install.sh skipped without telling the user how to recover: $out4"
[ ! -e "$ug/somewhere-else/SKILL.md" ] || fail "install.sh wrote THROUGH the unrelated symlink into the user's dir"
# The commands are hollow -- they only invoke the skill. Registering /new, /add,
# /sync against a skill that did not install just moves the failure to use time.
[ ! -e "$ug/.claude/commands/new.md" ] \
  || fail "install.sh registered the hollow commands while the skill they invoke was skipped"
echo "$out4" | grep -q "not linking the commands" || fail "install.sh skipped the commands silently: $out4"
[ -L "$ug/.claude/skills/greenroom" ] || fail "install.sh removed an unrelated user symlink at the skill path"
[ "$(readlink "$ug/.claude/skills/greenroom")" = "$ug/somewhere-else" ] \
  || fail "install.sh repointed an unrelated user symlink at the skill path"
echo "$out4" | grep -q "SKIP skill greenroom" \
  || fail "install.sh did not report skipping the unrelated user symlink: $out4"
ok "an unrelated user symlink at the skill path is left exactly as the user made it"

# --- 38. install.sh never clobbers a real (non-symlink) file the user owns ---
ch="$T/clobberhome"
mkdir -p "$ch/.claude/skills"
echo "do not touch" > "$ch/.claude/skills/greenroom"              # a real file, not our symlink
out3="$(HOME="$ch" bash "$REPO_ROOT/install.sh" 2>&1)" && rc3=0 || rc3=$?
echo "$out3" | grep -q "SKIP skill greenroom" || fail "install.sh did not SKIP a pre-existing real greenroom file"
[ "$rc3" -ne 0 ] || fail "install.sh reported success after skipping the only skill: $out3"
echo "$out3" | grep -q "move or remove" || fail "install.sh skipped without telling the user how to recover: $out3"
[ "$(cat "$ch/.claude/skills/greenroom")" = "do not touch" ] || fail "install.sh clobbered a real user file"
ok "install.sh skips (never clobbers) a real user file at the skill target"

# --- 39. the shim migration removes only the two links we created. A user file
#          dropped into the old shim dir must survive, and the migration must say
#          so rather than `rm -rf`-ing the whole directory. ---
kh="$T/keephome"
mkdir -p "$kh/.claude/skills/greenroom"
ln -s "$REPO_ROOT/skills/greenroom/scripts" "$kh/.claude/skills/greenroom/scripts"
echo "mine" > "$kh/.claude/skills/greenroom/notes.md"
out5="$(HOME="$kh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc5=0 || rc5=$?
[ -f "$kh/.claude/skills/greenroom/notes.md" ] || fail "shim migration destroyed a user file it did not create"
# Decide before mutating: a SKIP that says "leaving it untouched" must be true.
# Tearing out the links first and only then finding rmdir fails leaves the user
# with a broken script fallback AND no skill linked over the surviving directory.
[ -L "$kh/.claude/skills/greenroom/scripts" ] \
  || fail "shim migration removed our links, then aborted claiming it touched nothing"
echo "$out5" | grep -q "SKIP migration" || fail "shim migration removed nothing but stayed silent: $out5"
# The surviving directory then blocks the skill link, so this run installs nothing.
[ "$rc5" -ne 0 ] || fail "install.sh reported success after the surviving shim dir blocked the skill: $out5"
echo "$out5" | grep -q "re-run install.sh" || fail "the blocked migration did not tell the user how to recover: $out5"
ok "the shim migration removes only our links and reports what it left behind"

# --- 40. the shim is ours even when its links merely DANGLE. Delete the old clone,
#          re-clone elsewhere, re-run: points_at_repo can prove nothing, so the
#          migration called the user's own shim foreign, link_one then refused the
#          real directory, and the install exited 1 having done nothing. ---
dsm="$T/dangleshimhome"
mkdir -p "$dsm/.claude/skills/greenroom"
ln -s "$T/deleted-clone/scripts" "$dsm/.claude/skills/greenroom/scripts"
ln -s "$T/deleted-clone/templates" "$dsm/.claude/skills/greenroom/templates"
out9="$(HOME="$dsm" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a shim from a deleted clone: $out9"
[ -L "$dsm/.claude/skills/greenroom" ] || fail "the dangling shim was not replaced by the skill symlink"
[ -f "$dsm/.claude/skills/greenroom/SKILL.md" ] || fail "post-migration greenroom link has no SKILL.md"
echo "$out9" | grep -q "do not recognize" && fail "install.sh called our own dangling shim foreign: $out9"
# Claimed by inference, not proof -- so say what was dropped.
echo "$out9" | grep -q "dead links removed" || fail "install.sh removed dead links without naming them: $out9"
ok "a shim whose clone was deleted is still recognized and migrated"

# --- 41. ...and a shim whose links point into ANOTHER LIVE checkout. Upgrading by
#          cloning greenroom somewhere new while the old clone stays on disk left
#          this one path still hard-failing: unrecognized shim, then SKIP on the
#          real directory, then exit 1, blaming the user for our own layout. ---
osm="$T/othershimhome"
osc="$T/othershimclone"
mkdir -p "$osc/scripts" "$osc/.claude-plugin" "$osm/.claude/skills/greenroom"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$osc/.claude-plugin/plugin.json"
ln -s "$osc/scripts" "$osm/.claude/skills/greenroom/scripts"          # into the OTHER clone
out16="$(HOME="$osm" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a shim into another clone: $out16"
[ -L "$osm/.claude/skills/greenroom" ] || fail "a shim into another live checkout was not migrated"
[ -f "$osm/.claude/skills/greenroom/SKILL.md" ] || fail "post-migration greenroom link has no SKILL.md"
[ -d "$osc/scripts" ] || fail "migration deleted the other checkout's files, not just the link"
echo "$out16" | grep -q "do not recognize" && fail "install.sh called a shim into another checkout foreign: $out16"
ok "a shim pointing into another live checkout is migrated, not called foreign"

# --- 42. a dangling shim entry is claimed by INFERENCE, not proof, so the inference
#          must be narrow and the removal visible. Ours pointed at <clone>/scripts,
#          so the target's basename matches the entry name; a user's own link to an
#          unmounted volume does not, and must survive. ---
fsh="$T/foreignshimhome"
mkdir -p "$fsh/.claude/skills/greenroom"
ln -s "/Volumes/ext-that-is-not-mounted/my-scripts" "$fsh/.claude/skills/greenroom/scripts"
out18="$(HOME="$fsh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc18=0 || rc18=$?
[ -L "$fsh/.claude/skills/greenroom/scripts" ] \
  || fail "install.sh deleted a user's dangling link just because it was named scripts"
[ "$rc18" -ne 0 ] || fail "install.sh reported success while blocked by a foreign shim: $out18"
echo "$out18" | grep -q "do not recognize" || fail "install.sh did not report the unrecognized shim: $out18"
echo "$out18" | grep -q "re-run install.sh" || fail "the unrecognized-shim SKIP gave no way to recover: $out18"
ok "a foreign dangling link at the shim path survives, with a recoverable SKIP"

# --- 43. ...and the same when the user's link is named the OBVIOUS thing. A basename
#          match alone cannot tell `-> /Volumes/ext/scripts` from ours. The old
#          installer always made BOTH links into one clone; that pair is the
#          signature, and a lone dangling entry is not it, however it is named. ---
lsh2="$T/lonescriptshome"
mkdir -p "$lsh2/.claude/skills/greenroom"
ln -s "/Volumes/ext-that-is-not-mounted/scripts" "$lsh2/.claude/skills/greenroom/scripts"
out22="$(HOME="$lsh2" bash "$REPO_ROOT/install.sh" 2>&1)" && rc22=0 || rc22=$?
[ -L "$lsh2/.claude/skills/greenroom/scripts" ] \
  || fail "install.sh deleted a user's dangling link that merely shared our naming"
[ "$rc22" -ne 0 ] || fail "install.sh reported success while blocked: $out22"
ok "an unpaired dangling link is not claimed, even named exactly like ours"

# --- 44. ...and the pair check must survive a SPACE in the clone path. Splitting
#          the parents on whitespace turns one shared parent into several, refuses
#          the pair, and the run exits 1 having done nothing -- for no reason but
#          where the user keeps their code. ---
sph="$T/spacedpathhome"
sp_ck="$T/My Projects/greenroom"
mkdir -p "$sp_ck" "$sph/.claude/skills/greenroom"
ln -s "$sp_ck/scripts" "$sph/.claude/skills/greenroom/scripts"       # both dangling,
ln -s "$sp_ck/templates" "$sph/.claude/skills/greenroom/templates"   # one shared parent
rmdir "$sp_ck" && rmdir "$T/My Projects"                             # the clone is gone
out25="$(HOME="$sph" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a clone path with a space: $out25"
[ -L "$sph/.claude/skills/greenroom" ] || fail "a spaced-path shim was not migrated"
[ -f "$sph/.claude/skills/greenroom/SKILL.md" ] || fail "post-migration greenroom link has no SKILL.md"
ok "the dangling-pair check survives a space in the old clone's path"

# --- 45. ...and survives the two links being SPELLED differently. One absolute, one
#          relative, same directory: comparing raw readlink output calls that two
#          parents, refuses the pair, and aborts an install over a shim that is ours.
sph2="$T/spelledpathhome"
mkdir -p "$sph2/.claude/skills/greenroom"
ln -s "$T/gone-clone/scripts" "$sph2/.claude/skills/greenroom/scripts"          # absolute
( cd "$sph2/.claude/skills/greenroom" && ln -s "../../../../gone-clone/templates" templates )  # relative
out27="$(HOME="$sph2" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on differently-spelled targets: $out27"
[ -L "$sph2/.claude/skills/greenroom" ] || fail "a shim with mixed absolute/relative targets was not migrated"
ok "the dangling-pair check normalizes absolute and relative spellings of one target"

# --- 46. one link PROVEN ours and its sibling merely dangling is still ours. That is
#          a plain in-place upgrade: git cannot remove an old scripts/ that still
#          holds an untracked file, so one link stays live while the other dies.
#          Requiring a dangling PAIR called that "files we did not create". ---
hdh="$T/halfdanglinghome"
mkdir -p "$hdh/.claude/skills/greenroom"
# The real shape: BOTH links were written into one old clone. That clone is still
# on disk and is a greenroom checkout, so `scripts` is proven ours; `templates` was
# deleted from it, so the sibling dangles -- with the SAME parent, which is what
# earns the claim. (The dead sibling needs a vanished target: one merely missing
# under an existing parent still resolves, so points_at_repo proves it and the
# dangling branch is never reached at all.)
hd_ck="$T/halfdanglingclone"
mkdir -p "$hd_ck/scripts" "$hd_ck/.claude-plugin"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$hd_ck/.claude-plugin/plugin.json"
ln -s "$hd_ck/scripts" "$hdh/.claude/skills/greenroom/scripts"        # live, a greenroom checkout
ln -s "$hd_ck/templates" "$hdh/.claude/skills/greenroom/templates"    # same clone, since deleted
[ ! -e "$hdh/.claude/skills/greenroom/templates" ] || fail "test bug: the sibling fixture is not dangling"
out31="$(HOME="$hdh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a half-dangling shim: $out31"
[ -L "$hdh/.claude/skills/greenroom" ] || fail "a half-dangling shim was not migrated"
[ -f "$hdh/.claude/skills/greenroom/SKILL.md" ] || fail "post-migration greenroom link has no SKILL.md"
echo "$out31" | grep -q "we did not create" && fail "install.sh called our own half-dangling shim foreign: $out31"
ok "a shim with one live and one dead link is still recognized as ours"

# --- 47. ...but one link being proven ours does not license deleting a FOREIGN
#          dangling sibling. `templates -> /Volumes/ext/templates` on an unmounted
#          volume is the user's; the dangling claim is inference, not proof, so it
#          must still agree with the parent the proven link points into. ---
fsb="$T/foreignsiblinghome"
mkdir -p "$fsb/.claude/skills/greenroom"
ln -s "$REPO_ROOT/skills/greenroom/scripts" "$fsb/.claude/skills/greenroom/scripts"   # proven ours
ln -s "/Volumes/ext-that-is-not-mounted/templates" "$fsb/.claude/skills/greenroom/templates"
out36="$(HOME="$fsb" bash "$REPO_ROOT/install.sh" 2>&1)" && rc36=0 || rc36=$?
[ -L "$fsb/.claude/skills/greenroom/templates" ] \
  || fail "install.sh deleted a user's dangling link because a SIBLING was proven ours"
[ "$rc36" -ne 0 ] || fail "install.sh reported success while blocked: $out36"
ok "a proven link does not license deleting a foreign dangling sibling"

# --- 48. a CRLF checkout must not read as "no frontmatter". Three ownership
#          decisions rest on the declared name, and rejecting it here makes the run
#          tell the user to remove a working copy of greenroom. ---
crh="$T/crlfhome"
# A REAL payload, then only the SKILL.md swapped for a CRLF one -- a hand-built
# skeleton is not a standalone install and would fail the payload check for
# reasons that have nothing to do with line endings.
mkdir -p "$crh/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$crh/.claude/skills/greenroom"
printf -- '---\r\nname: greenroom\r\ndescription: a CRLF checkout\r\n---\r\n' \
  > "$crh/.claude/skills/greenroom/SKILL.md"
out32="$(HOME="$crh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a CRLF SKILL.md: $out32"
echo "$out32" | grep -q "already a standalone install" \
  || fail "a CRLF checkout was not recognized as a standalone install: $out32"
ok "the declared name is read correctly from a CRLF checkout"

# --- 49. a QUOTED name is valid YAML and the frontmatter parse above accepts it, so
#          returning it with its quotes would fail every ownership compare -- and
#          each one fails toward telling the user to remove a working install. ---
qnh="$T/quotednamehome"
mkdir -p "$qnh/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$qnh/.claude/skills/greenroom"
printf -- '---\nname: "greenroom"\ndescription: a quoted plain scalar\n---\n' \
  > "$qnh/.claude/skills/greenroom/SKILL.md"
out34="$(HOME="$qnh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a quoted name: $out34"
echo "$out34" | grep -q "already a standalone install" \
  || fail "a double-quoted name was not recognized as the declared name: $out34"
# ...and the single-quoted spelling, read straight from the helper
sed -n '/^skill_name_of() {/,/^}/p' "$REPO_ROOT/install.sh" > "$T/skill_name_of.sh"
printf -- "---\nname: 'setup'\n---\n" > "$T/singlequoted.md"
got_name="$( . "$T/skill_name_of.sh"; skill_name_of "$T/singlequoted.md" )"
[ "$got_name" = "setup" ] || fail "skill_name_of returned '$got_name' for a single-quoted name"
ok "the declared name is read through both quoting styles"

# --- 50. resolve_link must not emit a doubled slash for a target directly under /.
#          points_at_repo compares that string against $REPO_DIR, so `//usr` matches
#          nothing and a link that is genuinely ours reads as foreign. Nothing else
#          exercises a root-level target, so the ${dir%/} could be dropped unseen. ---
helper="$T/resolve_link.sh"
sed -n '/^resolve_link() {/,/^}/p' "$REPO_ROOT/install.sh" > "$helper"
[ -s "$helper" ] || fail "could not extract resolve_link from install.sh"
rl_out="$( . "$helper"; ln -sf /usr "$T/rootlink"; resolve_link "$T/rootlink" )" \
  || fail "resolve_link failed on a target directly under /"
[ "$rl_out" = "/usr" ] || fail "resolve_link returned '$rl_out' for a root-level target (expected /usr)"
case "$rl_out" in *//*) fail "resolve_link emitted a doubled slash: $rl_out" ;; esac
rm -f "$T/rootlink"
ok "resolve_link normalizes a target sitting directly under /"

# --- 51. a real scripts/ DIRECTORY at the shim path is not a link we made. Nothing
#          covered this branch, and it printed a bare SKIP followed by exit 1. ---
rdh="$T/realdirshimhome"
mkdir -p "$rdh/.claude/skills/greenroom/scripts"
: > "$rdh/.claude/skills/greenroom/scripts/mine.sh"
out19="$(HOME="$rdh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc19=0 || rc19=$?
[ -f "$rdh/.claude/skills/greenroom/scripts/mine.sh" ] || fail "install.sh destroyed a real user directory"
[ "$rc19" -ne 0 ] || fail "install.sh reported success while blocked by a real directory: $out19"
echo "$out19" | grep -q "do not recognize" || fail "install.sh did not report the unrecognized directory: $out19"
echo "$out19" | grep -q "move what you want to keep" || fail "the unrecognized-dir SKIP gave no remedy: $out19"
ok "a real directory at the shim path is left alone with a recoverable SKIP"

# --- 52. a 0.1.8 user has BOTH artifacts: the shim dir and the greenroom-setup
#          link. When the shim path is blocked the new skill cannot link, so
#          removing the old name first left them with no greenroom skill at all --
#          strictly worse than before the run, and the opposite of every "leaving
#          it untouched" promise. Migration 2 must wait for the link to succeed. ---
bth="$T/bothartifactshome"
bth_ck="$T/bothartifactsclone"
mkdir -p "$bth_ck/skills/greenroom-setup" "$bth_ck/.claude-plugin" \
         "$bth/.claude/skills/greenroom"
printf -- '---\nname: greenroom-setup\ndescription: the retired name\n---\n' \
  > "$bth_ck/skills/greenroom-setup/SKILL.md"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$bth_ck/.claude-plugin/plugin.json"
ln -s "$bth_ck/skills/greenroom-setup" "$bth/.claude/skills/greenroom-setup"   # working /greenroom-setup
echo "mine" > "$bth/.claude/skills/greenroom/notes.md"                          # blocks the shim path
ln -s "$REPO_ROOT/scripts" "$bth/.claude/skills/greenroom/scripts"
out20="$(HOME="$bth" bash "$REPO_ROOT/install.sh" 2>&1)" && rc20=0 || rc20=$?
[ "$rc20" -ne 0 ] || fail "install.sh reported success while the shim path blocked the skill: $out20"
[ -L "$bth/.claude/skills/greenroom-setup" ] \
  || fail "install.sh removed the working greenroom-setup link while failing to install its replacement"
echo "$out20" | grep -q "leaving .* registered" \
  || fail "install.sh left the old name registered without explaining why: $out20"
ok "the retired skill name survives a run that could not install its replacement"

# --- 53. OS noise must not fail the install. A Finder-created .DS_Store in the old
#          shim is invisible to `ls`, and classifying it as "a file we did not
#          create" blocks the migration, then the skill link, then the whole run. ---
dsm2="$T/dsstorehome"
mkdir -p "$dsm2/.claude/skills/greenroom"
ln -s "$REPO_ROOT/scripts" "$dsm2/.claude/skills/greenroom/scripts"
: > "$dsm2/.claude/skills/greenroom/.DS_Store"
out10="$(HOME="$dsm2" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed over a .DS_Store in the shim: $out10"
[ -L "$dsm2/.claude/skills/greenroom" ] || fail "a .DS_Store blocked the shim migration"
ok "OS noise in the old shim does not block the migration"

# --- 54. a noise NAME that is really a DIRECTORY must not kill the run. The scan
#          skips it as noise and the purge cannot rm -f a directory, so rmdir then
#          fails -- and unguarded, set -e would abort before migrations 2 and 3, the
#          summary, and every printed remedy. It must report like any other SKIP. ---
ndh="$T/noisedirhome"
mkdir -p "$ndh/.claude/skills/greenroom/.DS_Store"          # a DIRECTORY with that name
ln -s "$REPO_ROOT/skills/greenroom/scripts" "$ndh/.claude/skills/greenroom/scripts"
out35="$(HOME="$ndh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc35=0 || rc35=$?
[ "$rc35" -ne 0 ] || fail "install.sh reported success while the shim survived: $out35"
echo "$out35" | grep -q "could not empty" || fail "install.sh died instead of reporting the failed rmdir: $out35"
echo "$out35" | grep -q "re-run install.sh" || fail "the failed-rmdir SKIP gave no remedy: $out35"
echo "$out35" | grep -q "^Incomplete\." \
  || fail "install.sh aborted before printing its summary (set -e killed the run): $out35"
[ -d "$ndh/.claude/skills/greenroom/.DS_Store" ] || fail "install.sh removed the directory it could not classify"
# "leaving it untouched" must be true: the decision is made before mutating, so the
# user's old script fallback still works until they clear the directory themselves.
[ -L "$ndh/.claude/skills/greenroom/scripts" ] \
  || fail "install.sh removed our links and only then found it could not finish"
ok "a noise name that is really a directory is reported before anything is touched"

# --- 55. an EMPTY ~/.claude/skills/greenroom (a partially cleaned or interrupted
#          prior install) is unambiguously safe to rmdir, and leaving it blocked
#          the skill link and failed the run. ---
emh="$T/emptydirhome"
mkdir -p "$emh/.claude/skills/greenroom"
out11="$(HOME="$emh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on an empty greenroom dir: $out11"
[ -L "$emh/.claude/skills/greenroom" ] || fail "an empty greenroom dir was not removed and relinked"
ok "an empty greenroom directory is removed rather than treated as foreign"

# --- 56. a shim holding ONLY OS noise -- the links already cleaned up, a .DS_Store
#          left behind -- is the empty case wearing a hat. Classifying it as
#          unrecognized failed the run over a file the user cannot see. ---
noh="$T/noiseonlyhome"
mkdir -p "$noh/.claude/skills/greenroom"
: > "$noh/.claude/skills/greenroom/.DS_Store"
out12="$(HOME="$noh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a noise-only dir: $out12"
[ -L "$noh/.claude/skills/greenroom" ] || fail "a noise-only greenroom dir was not removed and relinked"
ok "a greenroom directory holding only OS noise is removed, like an empty one"

# --- 57. a COPIED greenroom-setup payload (from `npx skills add ...@greenroom-setup`)
#          is not a link we made, so it is not ours to delete -- but left silent the
#          retired name resolves forever, which is what migration 2 exists to stop. ---
cph="$T/copiedsetuphome"
mkdir -p "$cph/.claude/skills/greenroom-setup"
printf -- '---\nname: greenroom-setup\ndescription: a copied install of the retired skill\n---\n' \
  > "$cph/.claude/skills/greenroom-setup/SKILL.md"
out13="$(HOME="$cph" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a copied greenroom-setup: $out13"
[ -f "$cph/.claude/skills/greenroom-setup/SKILL.md" ] || fail "install.sh deleted a copied payload it did not create"
echo "$out13" | grep -q "retired greenroom-setup skill" \
  || fail "install.sh left a copied greenroom-setup registered without a word: $out13"
ok "a copied greenroom-setup install is reported, not silently left or deleted"

# --- 58. a greenroom-setup link REPOINTED by hand at the renamed skills/greenroom
#          matched no branch -- not ours by path, not a legacy name, not dangling,
#          not a copied dir -- so the retired /greenroom-setup kept resolving. Whose
#          checkout the target belongs to is the test, not what it declares. ---
rph="$T/repointedsetuphome"
rp_ck="$T/repointedsetupclone"
mkdir -p "$rp_ck/skills" "$rp_ck/.claude-plugin" "$rph/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$rp_ck/skills/greenroom"      # declares name: greenroom
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$rp_ck/.claude-plugin/plugin.json"
ln -s "$rp_ck/skills/greenroom" "$rph/.claude/skills/greenroom-setup"
HOME="$rph" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a repointed setup link"
[ ! -L "$rph/.claude/skills/greenroom-setup" ] \
  || fail "a greenroom-setup link repointed at skills/greenroom survived, keeping the retired name registered"
[ -f "$rp_ck/skills/greenroom/SKILL.md" ] || fail "migration deleted the other checkout, not just the link"
ok "a greenroom-setup link repointed at the renamed skill is migrated away too"

# --- 59. the ORIGINAL collision: pre-0.1.8 the skill was named `setup`, so
#          `npx skills add` copied it to ~/.claude/skills/setup/, which resolves as
#          /setup forever. Report-only -- and `setup` is the generic name the whole
#          rename was about, so ownership must be proven, not assumed. ---
lgh="$T/legacycopyhome"
mkdir -p "$lgh/.claude/skills/setup" "$lgh/.claude/skills/notes"
# The REAL retired payload, straight from the tag. skills/setup/ shipped SKILL.md
# and nothing else -- scripts/ and templates/ only moved inside the skill dir this
# release -- so a hand-made payload here would test a layout that never existed and
# let an unsatisfiable condition ship. Fall back to the genuine description line
# when tags are absent (a shallow CI checkout), which is what the check keys on.
if git -C "$REPO_ROOT" show 'v0.1.7-alpha:skills/setup/SKILL.md' > "$lgh/.claude/skills/setup/SKILL.md" 2>/dev/null; then
  :
else
  echo "NOTE: v0.1.7-alpha tag absent -- legacy fixture is hand-written, not the real payload"
  printf -- '---\nname: setup\ndescription: Set up the greenroom layout: a top-level directory holding the public code repo beside a private notes repo.\n---\n' \
    > "$lgh/.claude/skills/setup/SKILL.md"
fi
[ -s "$lgh/.claude/skills/setup/SKILL.md" ] || fail "could not build the legacy setup fixture"
[ ! -e "$lgh/.claude/skills/setup/scripts" ] || fail "test bug: the retired payload never shipped scripts/"
# A stranger's `setup` skill that merely MENTIONS greenroom. A loose text match
# would tell them to rm -rf their own skill.
printf -- '---\nname: setup\ndescription: my own setup skill; pairs well with greenroom.\n---\n' \
  > "$lgh/.claude/skills/notes/SKILL.md"
out21="$(HOME="$lgh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a legacy setup copy: $out21"
[ -f "$lgh/.claude/skills/setup/SKILL.md" ] || fail "install.sh deleted a copied payload it did not create"
echo "$out21" | grep -q "original name" || fail "install.sh left /setup resolving to greenroom in silence: $out21"
# ...and an unrelated skill at a generic name is not accused of being ours
echo "$out21" | grep -q "$lgh/.claude/skills/notes" && fail "install.sh claimed an unrelated skill: $out21"
# The stranger's own `setup` skill mentions greenroom but carries no greenroom.py.
# A text match would tell them to rm -rf it; only the payload signature must count.
mnh="$T/mentiononlyhome"
mkdir -p "$mnh/.claude/skills/setup"
printf -- '---\nname: setup\ndescription: my own setup skill; pairs well with greenroom.\n---\n' \
  > "$mnh/.claude/skills/setup/SKILL.md"
out33="$(HOME="$mnh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a stranger's setup skill: $out33"
echo "$out33" | grep -q "$mnh/.claude/skills/setup" \
  && fail "install.sh told a stranger to rm -rf their own setup skill for mentioning greenroom: $out33"
ok "a pre-rename copied /setup is reported; a skill that merely mentions us is not"

# --- 60. the ancient ROOT symlink is ours whether it points at this clone or
#          another. A repo root holds no SKILL.md, so looks_like_ours cannot see
#          it -- without the plugin-manifest tell, a user on the oldest layout who
#          re-cloned elsewhere hit "symlink into somewhere else" and exit 1. ---
orc="$T/oldrootclone"
mkdir -p "$orc/skills" "$orc/.claude-plugin"
cp -R "$REPO_ROOT/skills/greenroom" "$orc/skills/greenroom"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$orc/.claude-plugin/plugin.json"
orh="$T/oldroothome"
mkdir -p "$orh/.claude/skills"
ln -s "$orc" "$orh/.claude/skills/greenroom"                 # root symlink into the OTHER clone
out14="$(HOME="$orh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed on a foreign root symlink: $out14"
[ -f "$orh/.claude/skills/greenroom/SKILL.md" ] || fail "a foreign root symlink was not migrated to the skill link"
[ ! -e "$orh/.claude/skills/greenroom/.claude-plugin/plugin.json" ] \
  || fail "the migrated link still exposes a plugin manifest"
[ -f "$orc/.claude-plugin/plugin.json" ] || fail "migration deleted the other checkout, not just the link"
ok "an old root symlink into another checkout is migrated too"

# --- 61. migration 2 also drops a DANGLING greenroom-setup link. The old clone was
#          deleted, so ownership cannot be proven -- but leaving it keeps the retired
#          skill name registered forever, and link_one already applies exactly this
#          reasoning at the skill path. The two paths must not disagree. ---
dsh="$T/danglesetuphome"
mkdir -p "$dsh/.claude/skills"
ln -s "$T/deleted-clone/skills/greenroom" "$dsh/.claude/skills/greenroom-setup"
HOME="$dsh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a dangling greenroom-setup link"
[ ! -e "$dsh/.claude/skills/greenroom-setup" ] && [ ! -L "$dsh/.claude/skills/greenroom-setup" ] \
  || fail "a dangling greenroom-setup link survived migration, keeping the retired name registered"
ok "a dangling greenroom-setup link is migrated away like any other stale link"

# --- 62. ...but shape-checked, like link_one's claim. A dead link here is ours only
#          if it points at one of the three names this path has ever pointed at;
#          `-> /Volumes/ext/my-notes` is the user's. The comment above migration 2
#          claims parity with link_one, so the code has to actually have it. ---
usl="$T/unmountedsetuphome"
mkdir -p "$usl/.claude/skills"
ln -s "/Volumes/ext-that-is-not-mounted/my-notes" "$usl/.claude/skills/greenroom-setup"
HOME="$usl" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a foreign dangling setup link"
[ -L "$usl/.claude/skills/greenroom-setup" ] \
  || fail "migration 2 removed a dangling link that was never shaped like ours"
ok "a dangling greenroom-setup link of a foreign shape is left alone"

# --- 63. migration 2 also drops a greenroom-setup link into a DIFFERENT checkout
#          that still exists. Keyed to $REPO_DIR alone it was neither ours nor
#          dangling, so after a re-clone the retired skill name stayed registered
#          forever -- the exact failure this migration exists to prevent. ---
osh="$T/oldsetuphome"
old_ck="$T/oldsetupclone"
mkdir -p "$old_ck/skills/greenroom-setup" "$old_ck/.claude-plugin" "$osh/.claude/skills"
printf -- '---\nname: greenroom-setup\ndescription: the retired name\n---\n' \
  > "$old_ck/skills/greenroom-setup/SKILL.md"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$old_ck/.claude-plugin/plugin.json"   # a real checkout has one
ln -s "$old_ck/skills/greenroom-setup" "$osh/.claude/skills/greenroom-setup"
HOME="$osh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a foreign greenroom-setup link"
[ ! -L "$osh/.claude/skills/greenroom-setup" ] \
  || fail "a greenroom-setup link into another checkout survived, keeping the retired name registered"
[ -f "$old_ck/skills/greenroom-setup/SKILL.md" ] || fail "migration deleted the other checkout's files, not just the link"
ok "a greenroom-setup link into another live checkout is migrated away too"

# --- 64. ...including the 0.1.4-0.1.7 shape, where ~/.claude/skills/greenroom-setup
#          pointed at <checkout>/skills/SETUP, declaring `name: setup`. Matching the
#          target's name against the LINK's basename misses it, so the retired name
#          survived a re-clone in silence. ---
lsh="$T/legacysetuphome"
leg_ck="$T/legacysetupclone"
mkdir -p "$leg_ck/skills/setup" "$leg_ck/.claude-plugin" "$lsh/.claude/skills"
printf -- '---\nname: setup\ndescription: the pre-rename skill name\n---\n' \
  > "$leg_ck/skills/setup/SKILL.md"
cp "$REPO_ROOT/.claude-plugin/plugin.json" "$leg_ck/.claude-plugin/plugin.json"
ln -s "$leg_ck/skills/setup" "$lsh/.claude/skills/greenroom-setup"
HOME="$lsh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a legacy setup link"
[ ! -L "$lsh/.claude/skills/greenroom-setup" ] \
  || fail "a greenroom-setup link at the old skills/setup target survived, keeping the retired name registered"
[ -f "$leg_ck/skills/setup/SKILL.md" ] || fail "migration deleted the other checkout's files, not just the link"
ok "the pre-rename skills/setup link shape is migrated away too"

# --- 65. a checkout with NO skills at all is a partial or corrupt clone, not a
#          successful install of nothing. "0 of 0" satisfied `linked -lt found`, so
#          it printed Done., linked the hollow commands, and exited 0. ---
noskills="$T/noskillsclone"
mkdir -p "$noskills/skills" "$noskills/commands"
cp "$REPO_ROOT/install.sh" "$noskills/install.sh"
cp "$REPO_ROOT"/commands/*.md "$noskills/commands/"
nsh="$T/noskillshome"
mkdir -p "$nsh/.claude"
out15="$(HOME="$nsh" bash "$noskills/install.sh" 2>&1)" && rc15=0 || rc15=$?
[ "$rc15" -ne 0 ] || fail "install.sh reported success from a checkout with no skills: $out15"
[ ! -e "$nsh/.claude/commands/new.md" ] \
  || fail "install.sh registered the hollow commands with no skill to invoke"
echo "$out15" | grep -q "found no skills" || fail "install.sh did not name the cause: $out15"
ok "a checkout with no skills fails loudly instead of installing nothing cheerfully"

# --- 66. a COPIED greenroom at the skill path is a standalone install (`npx skills
#          add -g`), not an obstacle. It is a real directory, so link_one SKIPped it
#          and the run exited 1 -- telling a user who installed the README's headline
#          way to remove a perfectly good install of greenroom. ---
cgh="$T/copiedgreenroomhome"
mkdir -p "$cgh/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$cgh/.claude/skills/greenroom"
out17="$(HOME="$cgh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed over a standalone install: $out17"
[ ! -L "$cgh/.claude/skills/greenroom" ] || fail "install.sh replaced a standalone install with its own symlink"
[ -f "$cgh/.claude/skills/greenroom/SKILL.md" ] || fail "install.sh damaged the standalone install"
echo "$out17" | grep -q "already a standalone install" || fail "install.sh did not name what it found: $out17"
echo "$out17" | grep -q "already installed" \
  || fail "the summary reported 'Done. 0 skill(s)' over a working standalone install: $out17"
[ -e "$cgh/.claude/commands/new.md" ] || fail "the commands were withheld even though the skill is present"
ok "a standalone install at the skill path is reported and left alone, not a failure"

# --- 67. ...but a STALE copy is not a working install. A pre-0.2 payload has the
#          right name and no scripts/, so accepting it on the name alone reports
#          success while the hollow commands point at a skill whose script is not
#          there. It must fall through to the SKIP that prints the remedy. ---
sch="$T/stalecopyhome"
mkdir -p "$sch/.claude/skills/greenroom"
cp "$REPO_ROOT/skills/greenroom/SKILL.md" "$sch/.claude/skills/greenroom/SKILL.md"   # no scripts/
out23="$(HOME="$sch" bash "$REPO_ROOT/install.sh" 2>&1)" && rc23=0 || rc23=$?
[ "$rc23" -ne 0 ] || fail "install.sh accepted a payload with no scripts/ as a working install: $out23"
echo "$out23" | grep -q "already a standalone install" \
  && fail "install.sh called a scripts-less copy a standalone install: $out23"
echo "$out23" | grep -q "move or remove" || fail "install.sh gave no remedy for the stale copy: $out23"
ok "a stale copy with no scripts/ is not mistaken for a working standalone install"

# --- 68. the declared name is read from the FRONTMATTER, not from anywhere a
#          `name:` line happens to appear. Three ownership decisions rest on it, and
#          a body line (a YAML example, a table row) claiming `name: greenroom`
#          would make install.sh report someone else's skill as ours and exit 0. ---
imh="$T/impostorhome"
# A COMPLETE payload, so the frontmatter scoping is the only thing standing between
# the impostor and an "already installed" verdict.
mkdir -p "$imh/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$imh/.claude/skills/greenroom"
# No frontmatter at all -- just prose that happens to contain a `name:` line. A
# whole-file scan reads that as the declared name; only a frontmatter-scoped read
# fails closed, which is the safe answer for a file that declares nothing.
printf -- '# Somebody else notes\n\nExample of a skill header:\n\nname: greenroom\n' \
  > "$imh/.claude/skills/greenroom/SKILL.md"
out26="$(HOME="$imh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc26=0 || rc26=$?
echo "$out26" | grep -q "already a standalone install" \
  && fail "a body 'name: greenroom' line was mistaken for the declared name: $out26"
[ "$rc26" -ne 0 ] || fail "install.sh reported success over somebody else's skill: $out26"
ok "the declared name comes from the frontmatter, not from a line in the body"

# --- 69. after a moved clone the COMMAND links dangle with no provable owner, so
#          each is skipped -- correctly, they are generic names. But only skills are
#          counted, so the run printed a green summary while /new, /add and /sync
#          stayed broken. The summary must say so. ---
csh="$T/cmdskiphome"
mkdir -p "$csh/.claude/skills" "$csh/.claude/commands"
# `commands/<name>.md` is the conventional layout for ANYONE's Claude Code command
# collection, so a dangling link of that shape is not provably ours -- a user whose
# ~/dotfiles/claude/commands/new.md moved looks identical. We decline to claim it,
# report the remedy, and let the summary say a command was skipped rather than
# burying it behind a green Done. line. One `rm` for the user beats us deleting
# something they own.
ln -s "$T/moved-clone/commands/new.md" "$csh/.claude/commands/new.md"
out24="$(HOME="$csh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a dangling command link: $out24"
[ "$(readlink "$csh/.claude/commands/new.md")" = "$T/moved-clone/commands/new.md" ] \
  || fail "install.sh claimed a dangling command link it cannot prove is ours"
echo "$out24" | grep -q "skipped -- see the SKIPs above" \
  || fail "the summary buried a skipped command behind a green Done. line: $out24"
[ -L "$csh/.claude/skills/greenroom" ] || fail "the skill itself was not installed"

# The realistic collision: a user's OWN command collection, same conventional
# shape, gone dangling. Nothing distinguishes it from ours, so it must survive.
csh2="$T/cmdskiphome2"
mkdir -p "$csh2/.claude/skills" "$csh2/.claude/commands" "$csh2/dotfiles/claude/commands"
ln -s "$csh2/dotfiles/claude/commands/new.md" "$csh2/.claude/commands/new.md"
rm -rf "$csh2/dotfiles"                                   # they moved their dotfiles
out24b="$(HOME="$csh2" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a user's command link: $out24b"
[ "$(readlink "$csh2/.claude/commands/new.md")" = "$csh2/dotfiles/claude/commands/new.md" ] \
  || fail "install.sh deleted a user's own dangling commands/new.md"
echo "$out24b" | grep -q "cannot prove is ours" || fail "install.sh skipped it without saying why: $out24b"
echo "$out24b" | grep -q "re-run install.sh" || fail "install.sh skipped it without a remedy: $out24b"
ok "a dangling command link is reported, never claimed -- its shape is nobody's proof"

# --- 70. withholding NEW command links when the skill did not install is only half
#          the invariant: a previous successful run may have left ours registered,
#          and if its clone is gone they are broken. Same use-time failure, arrived
#          by another route -- so say so rather than only declining to add more. ---
swh="$T/stalecmdhome"
mkdir -p "$swh/.claude/skills/greenroom" "$swh/.claude/commands"
echo "mine" > "$swh/.claude/skills/greenroom/notes.md"            # blocks the skill link
ln -s "$T/deleted-clone/commands/new.md" "$swh/.claude/commands/new.md"   # from an older run
out28="$(HOME="$swh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc28=0 || rc28=$?
[ "$rc28" -ne 0 ] || fail "install.sh reported success while the skill path was blocked: $out28"
echo "$out28" | grep -q "not linking the commands" || fail "install.sh linked commands with no skill: $out28"
echo "$out28" | grep -q "target no longer exists" \
  || fail "install.sh left a broken /new registered without a word: $out28"
# Ownership is unprovable once the target is gone, and these are generic names, so
# the wording must state the fact rather than order a deletion.
echo "$out28" | grep -q "If it is greenroom" \
  || fail "install.sh told the user to delete a link it cannot prove is ours: $out28"
# The remedy must be the true one. A later successful run does NOT repair this --
# the command loop does not claim dangling links -- so "until this run succeeds"
# would send the user back for a second disappointment.
echo "$out28" | grep -q "rm it and re-run" \
  || fail "install.sh gave a remedy that a successful re-run would not deliver: $out28"
[ -L "$swh/.claude/commands/new.md" ] || fail "install.sh removed a command link mid-repair"
# A failed run must not head its summary "Done."
echo "$out28" | grep -q "^Done\." && fail "install.sh printed Done. on a failed run: $out28"
echo "$out28" | grep -q "^Incomplete\." || fail "install.sh did not head the failed summary Incomplete.: $out28"
ok "already-registered but broken command links are reported with a remedy that works"

# --- 71. ...but a WORKING link at one of those generic names is none of our
#          business, whoever owns it. Warning that /new is about to fail when it
#          works perfectly well is the same misjudgement about user links the rest
#          of this file goes out of its way to avoid. ---
wch="$T/workingcmdhome"
mkdir -p "$wch/.claude/skills/greenroom" "$wch/.claude/commands" "$wch/my-own"
echo "mine" > "$wch/.claude/skills/greenroom/notes.md"            # blocks the skill link
echo "my own command" > "$wch/my-own/new.md"
ln -s "$wch/my-own/new.md" "$wch/.claude/commands/new.md"         # user's own, and it WORKS
out29="$(HOME="$wch" bash "$REPO_ROOT/install.sh" 2>&1)" && rc29=0 || rc29=$?
[ "$rc29" -ne 0 ] || fail "install.sh reported success while the skill path was blocked: $out29"
echo "$out29" | grep -q "target no longer exists" \
  && fail "install.sh called a working user command link broken: $out29"
[ "$(readlink "$wch/.claude/commands/new.md")" = "$wch/my-own/new.md" ] \
  || fail "install.sh touched a working user command link"
ok "a working command link is not reported as broken, whoever owns it"

# --- 72. ...but one of OURS that still resolves is a problem when the skill it
#          invokes is gone: it points at a hollow trigger saying "invoke the
#          greenroom skill". Same use-time failure as a dead link, through a live
#          one. Install cleanly, then block the skill path and re-run. ---
lch="$T/livecmdhome"
mkdir -p "$lch/.claude"
HOME="$lch" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "the clean install failed"
[ -L "$lch/.claude/commands/new.md" ] || fail "the clean install did not register /new"
rm "$lch/.claude/skills/greenroom"
echo "mine" > "$lch/.claude/skills/greenroom"                   # now blocks the skill link
out43="$(HOME="$lch" bash "$REPO_ROOT/install.sh" 2>&1)" && rc43=0 || rc43=$?
[ "$rc43" -ne 0 ] || fail "install.sh reported success while the skill path was blocked: $out43"
echo "$out43" | grep -q "still registered from an earlier run" \
  || fail "install.sh said nothing about /new still pointing at an uninstalled skill: $out43"
[ -L "$lch/.claude/commands/new.md" ] || fail "install.sh removed a command link mid-repair"
ok "a working command link of ours is reported when the skill it invokes is absent"

# --- 73. the payload requirement comes from TRACKED files, not the installer's
#          working tree. A stray __pycache__/ or editor backup in the developer's
#          own clone must not become something a user's standalone install has to
#          have -- that fails a working copy and tells them to remove it. ---
# This block is the only one that writes into the REAL working tree, so the
# cleanup is armed in the trap before the artifact exists -- a `fail` below must
# not leave a __pycache__ behind in the user's repo for later blocks (and later
# runs) to trip over.
JUNK="$REPO_ROOT/skills/greenroom/scripts/__pycache__"
trap 'rm -rf "$T" "$JUNK"' EXIT
mkdir -p "$JUNK" && : > "$JUNK/greenroom.cpython-99.pyc"
sth="$T/strayjunkhome"
mkdir -p "$sth/.claude/skills/greenroom"
# Built from the same source install.sh reads -- `git ls-files`, i.e. the INDEX.
# `git archive HEAD` would omit a file that is staged but not yet committed, which
# install.sh would still require, and the test would fail blaming the __pycache__.
( cd "$REPO_ROOT/skills/greenroom" \
  && git ls-files -z 2>/dev/null | tar -cf - --null -T - 2>/dev/null ) \
  | tar -xf - -C "$sth/.claude/skills/greenroom" 2>/dev/null || true
if [ ! -f "$sth/.claude/skills/greenroom/SKILL.md" ]; then
  echo "NOTE: git ls-files unavailable -- copying the payload wholesale"
  rm -rf "$sth/.claude/skills/greenroom"
  cp -R "$REPO_ROOT/skills/greenroom" "$sth/.claude/skills/greenroom"
fi
rm -rf "$sth/.claude/skills/greenroom/scripts/__pycache__"      # a clean install has none
out44="$(HOME="$sth" bash "$REPO_ROOT/install.sh" 2>&1)" && rc44=0 || rc44=$?
[ "$rc44" -eq 0 ] || fail "install.sh failed over a stray build artifact: $out44"
echo "$out44" | grep -q "already a standalone install" \
  || fail "a stray __pycache__ in the clone made a good standalone install fail: $out44"
rm -rf "$JUNK"
trap 'rm -rf "$T"' EXIT
ok "untracked junk in the installer's clone is not required of the user's install"

# --- 74. a payload with scripts/ but no templates/ is not a working install either:
#          greenroom.py reads templates/ at scaffold time, so accepting it exits 0
#          and defers the failure to the user's first `new`. ---
nth="$T/notemplateshome"
mkdir -p "$nth/.claude/skills/greenroom/scripts"
cp "$REPO_ROOT/skills/greenroom/SKILL.md" "$nth/.claude/skills/greenroom/SKILL.md"
cp "$REPO_ROOT/skills/greenroom/scripts/greenroom.py" "$nth/.claude/skills/greenroom/scripts/"
out30="$(HOME="$nth" bash "$REPO_ROOT/install.sh" 2>&1)" && rc30=0 || rc30=$?
echo "$out30" | grep -q "already a standalone install" \
  && fail "install.sh accepted a payload with no templates/ as a working install: $out30"
[ "$rc30" -ne 0 ] || fail "install.sh reported success over a templates-less payload: $out30"
ok "a payload missing templates/ is not mistaken for a working standalone install"

# --- 75. ...nor one whose templates/ is present but EMPTY. A name-only check passes
#          it, the run exits 0, and the failure waits for the user's first scaffold,
#          which is the deferred failure this check exists to stop. ---
eth="$T/emptytemplateshome"
mkdir -p "$eth/.claude/skills/greenroom/scripts" "$eth/.claude/skills/greenroom/templates" \
         "$eth/.claude/skills/greenroom/references"
cp "$REPO_ROOT/skills/greenroom/SKILL.md" "$eth/.claude/skills/greenroom/SKILL.md"
cp "$REPO_ROOT/skills/greenroom/scripts/greenroom.py" "$eth/.claude/skills/greenroom/scripts/"
: > "$eth/.claude/skills/greenroom/references/layout.md"          # templates/ left empty
out38="$(HOME="$eth" bash "$REPO_ROOT/install.sh" 2>&1)" && rc38=0 || rc38=$?
echo "$out38" | grep -q "already a standalone install" \
  && fail "install.sh accepted an empty templates/ as a working install: $out38"
[ "$rc38" -ne 0 ] || fail "install.sh reported success over an empty payload dir: $out38"
ok "a payload dir that exists but is empty is not a working standalone install"

# --- 76. ...nor one whose scripts/ holds SOMETHING but not greenroom.py. An
#          interrupted copy passes any skeleton check -- name present, directory
#          non-empty -- and then fails at the user's first scaffold. The shipped
#          file names have to be there, not just the shape. ---
wph="$T/wrongpayloadhome"
mkdir -p "$wph/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$wph/.claude/skills/greenroom"
rm "$wph/.claude/skills/greenroom/scripts/greenroom.py"
: > "$wph/.claude/skills/greenroom/scripts/LEFTOVER.md"      # non-empty, wrong contents
out42="$(HOME="$wph" bash "$REPO_ROOT/install.sh" 2>&1)" && rc42=0 || rc42=$?
echo "$out42" | grep -q "already a standalone install" \
  && fail "install.sh accepted a scripts/ without greenroom.py as a working install: $out42"
[ "$rc42" -ne 0 ] || fail "install.sh reported success over a partial payload: $out42"
ok "a payload whose files differ from the shipped ones is not a working install"

# --- 77. the shape `npx skills add` ACTUALLY produces. It does not copy into
#          .claude/skills/<name>: it installs to <root>/.agents/skills/<name> and
#          SYMLINKS .claude/skills/<name> at that. Requiring a real directory missed
#          it entirely, so a working CLI install fell through to link_one as "a
#          symlink into somewhere else" and the run told the user to delete it.
#          Found by running the real CLI, not by review -- every fixture until now
#          built a real directory, so 111 checks could not see it. ---
clih="$T/skillsclihome"
mkdir -p "$clih/.claude/skills" "$clih/.agents/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$clih/.agents/skills/greenroom"
( cd "$clih/.claude/skills" && ln -s ../../.agents/skills/greenroom greenroom )   # as the CLI does
out45="$(HOME="$clih" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed over a skills-CLI install: $out45"
echo "$out45" | grep -q "already a standalone install" \
  || fail "a symlinked skills-CLI install was not recognized: $out45"
[ -L "$clih/.claude/skills/greenroom" ] || fail "install.sh replaced the CLI's symlink"
[ "$(readlink "$clih/.claude/skills/greenroom")" = "../../.agents/skills/greenroom" ] \
  || fail "install.sh repointed the CLI's symlink"
[ -e "$clih/.claude/commands/new.md" ] || fail "the commands were withheld though the skill is present"
ok "a symlinked skills-CLI install is recognized, not mistaken for a foreign link"

# --- 78. ...but a symlink that IS ours still refreshes, and one into another
#          greenroom checkout still repoints. Accepting symlinks as standalone
#          installs must not swallow the two cases that belong to link_one. ---
ownh="$T/ownlinkhome"
mkdir -p "$ownh/.claude"
HOME="$ownh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "the clean install failed"
out46="$(HOME="$ownh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "the idempotent re-run failed: $out46"
echo "$out46" | grep -q "already a standalone install" \
  && fail "our own symlink was mistaken for somebody else's standalone install: $out46"
echo "$out46" | grep -q "linked skill greenroom" || fail "our own symlink was not refreshed: $out46"
ok "a symlink that is ours still refreshes rather than reading as a standalone install"

# --- 79. the two pieces of second-skill future-proofing are unexercised while
#          skills/ holds one directory: the claim-dangling opt-in is gated on the
#          name so a future `skills/notes` cannot seize a user's link, and
#          payload_is_complete derives its entry list from the shipped dir rather
#          than naming greenroom's own. Both would regress silently. Copy the repo,
#          add a second skill with a generic name, and drive install.sh from it. ---
two="$T/twoskills"
mkdir -p "$two"
cp -R "$REPO_ROOT/install.sh" "$REPO_ROOT/skills" "$REPO_ROOT/commands" "$REPO_ROOT/.claude-plugin" "$two/"
mkdir -p "$two/skills/notes/handbook"
printf -- '---\nname: notes\ndescription: a second skill with a deliberately generic name\n---\n' \
  > "$two/skills/notes/SKILL.md"
: > "$two/skills/notes/handbook/index.md"       # its OWN payload, nothing like greenroom's

# (a) a dangling link at the generic name must NOT be claimed
tsh="$T/twoskillshome"
mkdir -p "$tsh/.claude/skills"
ln -s "/Volumes/ext-that-is-not-mounted/notes" "$tsh/.claude/skills/notes"
out39="$(HOME="$tsh" bash "$two/install.sh" 2>&1)" && rc39=0 || rc39=$?
[ -L "$tsh/.claude/skills/notes" ] \
  || fail "install.sh claimed a dangling link at a generic second-skill name"
[ "$(readlink "$tsh/.claude/skills/notes")" = "/Volumes/ext-that-is-not-mounted/notes" ] \
  || fail "install.sh repointed a user's link at a generic second-skill name"
[ "$rc39" -ne 0 ] || fail "install.sh reported success while a skill was skipped: $out39"
[ -L "$tsh/.claude/skills/greenroom" ] || fail "greenroom itself was not linked"
# The commands say "invoke the greenroom skill" and greenroom installed fine, so
# withholding them because a DIFFERENT skill failed punishes the wrong thing --
# and the migration-2 NOTE would claim the new skill could not be installed when
# it plainly was.
[ -e "$tsh/.claude/commands/new.md" ] \
  || fail "install.sh withheld the commands because an unrelated second skill failed"
echo "$out39" | grep -q "not linking the commands" \
  && fail "install.sh said the skill the commands name did not install, but it did: $out39"
ln -s "$REPO_ROOT/skills/greenroom" "$tsh/.claude/skills/greenroom-setup"   # a stale link to migrate
out39b="$(HOME="$tsh" bash "$two/install.sh" 2>&1)" || true
echo "$out39b" | grep -q "leaving $tsh/.claude/skills/greenroom-setup registered" \
  && fail "migration 2 was suppressed by an unrelated second skill's failure: $out39b"
[ ! -e "$tsh/.claude/skills/greenroom-setup" ] \
  || fail "migration 2 did not run even though the skill it migrates installed"

# (b) a standalone install of the SECOND skill is judged on its own payload
tsh2="$T/twoskillshome2"
mkdir -p "$tsh2/.claude/skills"
cp -R "$two/skills/notes" "$tsh2/.claude/skills/notes"
out40="$(HOME="$tsh2" bash "$two/install.sh" 2>&1)" || fail "install.sh failed over a second standalone skill: $out40"
echo "$out40" | grep -q "already a standalone install of the notes skill" \
  || fail "a standalone install of the second skill was judged by greenroom's payload: $out40"
[ ! -L "$tsh2/.claude/skills/notes" ] || fail "install.sh replaced a standalone install of the second skill"
ok "a second skill with a generic name is neither seized nor judged by greenroom's payload"

# --- 80. ownership checks resolve RELATIVE symlink targets. An install whose links
#          were made from inside ~/.claude/skills (so the target is relative) is
#          still ours, and must be migrated rather than mistaken for a user link. ---
rh="$T/relhome"
mkdir -p "$rh/.claude/skills"
# relpath is textual, so compute it from the PHYSICAL dirs -- on macOS $TMPDIR is
# itself under a symlink and a logical relpath would yield a dangling link.
( cd "$rh/.claude/skills" && ln -s "$(python3 -c \
    'import os,sys; print(os.path.relpath(os.path.realpath(sys.argv[1]), os.path.realpath(sys.argv[2])))' \
    "$REPO_ROOT" .)" greenroom )                                    # relative root symlink, still ours
[ -e "$rh/.claude/skills/greenroom/install.sh" ] || fail "test bug: the relative fixture link is dangling"
HOME="$rh" bash "$REPO_ROOT/install.sh" >/dev/null 2>&1 || fail "install.sh errored on a relative-target link"
[ -f "$rh/.claude/skills/greenroom/SKILL.md" ] || fail "a relative-target root symlink was not migrated to the skill link"
[ ! -e "$rh/.claude/skills/greenroom/.claude-plugin/plugin.json" ] \
  || fail "a relative-target root symlink was left exposing the plugin manifest"
ok "ownership checks resolve relative symlink targets, not just absolute ones"

# --- 81. a DANGLING link at the skill path is replaced, not skipped. This is what
#          our own link becomes once the clone is moved or renamed: ownership can no
#          longer be proven, but a dead link helps nobody and a link the user
#          actively uses is not dangling. Skipping here would make a re-run from
#          the relocated clone silently install nothing. ---
dh="$T/danglehome"
mkdir -p "$dh/.claude/skills"
ln -s "$T/moved-away/skills/greenroom" "$dh/.claude/skills/greenroom"   # target never existed
out6="$(HOME="$dh" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a dangling skill link"
[ -f "$dh/.claude/skills/greenroom/SKILL.md" ] || fail "a dangling link at the skill path was not replaced"
echo "$out6" | grep -q "SKIP skill greenroom" && fail "install.sh skipped a dangling link instead of replacing it: $out6"
echo "$out6" | grep -q "dangling" || fail "install.sh replaced a dangling link without saying so: $out6"
ok "a dangling link at the skill path is replaced, with a distinct message"

# --- 82. ...but not a dangling link whose target was never shaped like ours. An
#          unmounted volume must not read as abandoned here either -- the shim
#          entries and the command links both refuse that, and the same failure
#          mode deserves the same answer at all three sites. ---
uvh="$T/unmountedskillhome"
mkdir -p "$uvh/.claude/skills"
# Basename matches the link name, so only the parent-directory half of the shape
# check rejects it -- we only ever wrote <clone>/skills/greenroom.
ln -s "/Volumes/ext-that-is-not-mounted/greenroom" "$uvh/.claude/skills/greenroom"
out37="$(HOME="$uvh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc37=0 || rc37=$?
[ -L "$uvh/.claude/skills/greenroom" ] \
  || fail "install.sh claimed a dangling link whose target was never shaped like ours"
[ "$(readlink "$uvh/.claude/skills/greenroom")" = "/Volumes/ext-that-is-not-mounted/greenroom" ] \
  || fail "install.sh repointed a user's link to an unmounted volume"
[ "$rc37" -ne 0 ] || fail "install.sh reported success while blocked: $out37"
ok "a dangling link to an unmounted volume survives at the skill path too"

# --- 83. the one corner of the dangling matrix that deliberately does NOT self-heal:
#          the ancient ROOT symlink (~/.claude/skills/greenroom -> <clone>) whose
#          clone was then deleted. Migration 1 needs the target to resolve, and the
#          shape check needs `<...>/skills/greenroom`, which a clone root is not.
#          Claiming it would mean claiming any dead link whose basename happens to
#          match -- too broad. Pinned so the asymmetry stays deliberate. ---
drh="$T/danglingroothome"
mkdir -p "$drh/.claude/skills"
ln -s "$T/deleted-old-clone/greenroom" "$drh/.claude/skills/greenroom"   # a clone ROOT, now gone
out41="$(HOME="$drh" bash "$REPO_ROOT/install.sh" 2>&1)" && rc41=0 || rc41=$?
[ "$rc41" -ne 0 ] || fail "install.sh reported success while the old root symlink blocked it: $out41"
[ -L "$drh/.claude/skills/greenroom" ] || fail "install.sh claimed a dangling clone-root link"
echo "$out41" | grep -q "cannot prove is ours" || fail "install.sh did not say why it declined: $out41"
echo "$out41" | grep -q "re-run install.sh" || fail "the declined root symlink came with no remedy: $out41"
ok "a dangling ancient root symlink is declined with a remedy, not claimed"

# --- 84. ...but NOT at a command path. new.md/add.md/sync.md are generic names a
#          user may have bound to their own repo, and a target on an unmounted
#          volume or a moved clone reads as dangling too. The claim only holds for
#          a path named for us. ---
dch="$T/danglecmdhome"
mkdir -p "$dch/.claude/skills" "$dch/.claude/commands"
ln -s "$T/unmounted-volume/my-new.md" "$dch/.claude/commands/new.md"    # user's own, target away
out8="$(HOME="$dch" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh errored on a dangling command link"
[ "$(readlink "$dch/.claude/commands/new.md")" = "$T/unmounted-volume/my-new.md" ] \
  || fail "install.sh claimed a dangling link at a generic command name"
echo "$out8" | grep -q "SKIP command new.md" || fail "install.sh did not report skipping the dangling command link: $out8"
[ -L "$dch/.claude/skills/greenroom" ] || fail "the skill itself was not installed"
ok "a dangling link at a generic command name is left alone, unlike the skill path"

# --- 85. re-cloning greenroom somewhere new and re-installing is a normal upgrade
#          path. The old clone is still on disk, so the link is neither ours-by-
#          $REPO_DIR nor dangling -- keying ownership to $REPO_DIR alone turned that
#          into a hard failure that installed nothing. ---
rc_old="$T/oldclone"
mkdir -p "$rc_old"
cp -R "$REPO_ROOT/skills" "$REPO_ROOT/commands" "$REPO_ROOT/.claude-plugin" "$rc_old/"
rch="$T/reclonehome"
mkdir -p "$rch/.claude/skills" "$rch/.claude/commands"
ln -s "$rc_old/skills/greenroom" "$rch/.claude/skills/greenroom"       # link from the OTHER clone
ln -s "$rc_old/commands/new.md" "$rch/.claude/commands/new.md"
out7="$(HOME="$rch" bash "$REPO_ROOT/install.sh" 2>&1)" || fail "install.sh failed re-installing from a new clone: $out7"
[ "$(readlink "$rch/.claude/skills/greenroom")" = "$REPO_ROOT/skills/greenroom" ] \
  || fail "the skill link was not repointed at the current clone"
[ "$(readlink "$rch/.claude/commands/new.md")" = "$REPO_ROOT/commands/new.md" ] \
  || fail "the command link was not repointed at the current clone"
echo "$out7" | grep -q "repointed" || fail "install.sh repointed silently: $out7"
echo "$out7" | grep -q "SKIP skill greenroom" && fail "install.sh treated another greenroom clone as a user symlink: $out7"
ok "re-installing from a second clone repoints the links instead of hard-failing"

# --- 86. the SKILL.md path resolver actually resolves. It is the ONLY thing that
#          tells an agent where greenroom.py lives now that the commands are hollow,
#          and it is prose -- nothing else would catch it drifting out of sync with
#          the install shapes we ship. Extract the snippet and run it for each. ---
resolver="$T/resolver.sh"
python3 - "$SKILL_MD" "$resolver" <<'PY' || fail "could not extract the resolver snippet from SKILL.md"
import re, sys, pathlib
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
blocks = [b for b in re.findall(r"```bash\n(.*?)```", raw, re.S) if "greenroom.py" in b]
assert len(blocks) == 1, f"expected exactly one bash block resolving greenroom.py, found {len(blocks)}"
# Anchor on the guard, which is the block's real last line. The invocation lives
# OUTSIDE the fence on purpose -- an agent is told to paste this block verbatim, so
# it must not contain a placeholder line that would run as a command.
marker = '[ -n "$greenroom" ] ||'
assert marker in blocks[0], f"the resolver block no longer ends with the {marker!r} guard; update this extractor"
assert "<subcommand>" not in blocks[0], \
    "the resolver block contains a placeholder line, but agents are told to paste it verbatim"
body = blocks[0] + '\necho "$greenroom"\n'
pathlib.Path(sys.argv[2]).write_text(body, encoding="utf-8")
PY
# shape 1: project-local `npx skills add` (no -g) -- the headline install path
proj="$T/resolveproj"
mkdir -p "$proj/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$proj/.claude/skills/greenroom"
got="$( cd "$proj" && HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed on a project-local skills.sh install"
[ "$got" = "$proj/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "resolver picked $got for a project-local install"
# ...and from a SUBDIRECTORY. SKILL.md sends the agent into <project>-public for
# collect and into the repo to wrap for retrofit, so a literal $PWD tier with no
# walk-up would silently fall through to a stale global copy.
mkdir -p "$proj/sub/deeper"
git -C "$proj" init -q                    # a real project has a boundary marker
got="$( cd "$proj/sub/deeper" && HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed from a subdirectory of a project-local install"
[ "$got" = "$proj/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "resolver did not walk up to the project-local install from a subdirectory (picked $got)"
# shape 0: $CLAUDE_PLUGIN_ROOT set, as the plugin runtime does. Every other shape
#          clears it, so without this the first tier -- and the `skills/greenroom`
#          sub-path it appends -- would ship unvalidated. It must outrank a
#          project-local copy and a cached one.
pr="$T/pluginroot"
mkdir -p "$pr/root/skills" "$pr/home/src/myproj/.claude/skills" \
         "$pr/home/.claude/plugins/cache/jesserobbins/greenroom/9.9.9/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$pr/root/skills/greenroom"
cp -R "$REPO_ROOT/skills/greenroom" "$pr/home/src/myproj/.claude/skills/greenroom"
cp -R "$REPO_ROOT/skills/greenroom" "$pr/home/.claude/plugins/cache/jesserobbins/greenroom/9.9.9/skills/greenroom"
got="$( cd "$pr/home/src/myproj" && HOME="$pr/home" CLAUDE_PLUGIN_ROOT="$pr/root" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed with CLAUDE_PLUGIN_ROOT set"
[ "$got" = "$pr/root/skills/greenroom/scripts/greenroom.py" ] \
  || fail "resolver did not honour CLAUDE_PLUGIN_ROOT (picked $got)"

# shape 1b: a project-local install AND a global one, with the project under $HOME
#           as real projects are. The project must win -- and the walk-up must not
#           mistake $HOME's own .claude/skills for the project tier.
both="$T/resolveboth"
mkdir -p "$both/src/myproj/.claude/skills" "$both/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$both/src/myproj/.claude/skills/greenroom"
cp -R "$REPO_ROOT/skills/greenroom" "$both/.claude/skills/greenroom"
got="$( cd "$both/src/myproj" && HOME="$both" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed with a project-local and a global install"
[ "$got" = "$both/src/myproj/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "the global install beat the project-local one (picked $got)"

# shape 1c: the walk-up stops at the project boundary. An unrelated ancestor that
#           happens to hold .claude/skills/greenroom (a parent workspace, a
#           ~/GitHub/.claude) must NOT outrank a newer plugin cache.
anc="$T/resolveancestor"
mkdir -p "$anc/GitHub/.claude/skills" "$anc/GitHub/myproj/src" \
         "$anc/.claude/plugins/cache/jesserobbins/greenroom/9.9.9/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$anc/GitHub/.claude/skills/greenroom"
cp -R "$REPO_ROOT/skills/greenroom" "$anc/.claude/plugins/cache/jesserobbins/greenroom/9.9.9/skills/greenroom"
git -C "$anc/GitHub/myproj" init -q                       # the project boundary
# ...and the same with NO boundary marker anywhere on the way up, which is the
# state `new <name>` runs in ("from the intended parent dir"). Without requiring a
# project root, the walk sails past ~/GitHub and takes the stale copy.
mkdir -p "$anc/GitHub/newproj-parent"
got="$( cd "$anc/GitHub/newproj-parent" && HOME="$anc" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed from an unmarked parent dir"
case "$got" in
  */plugins/cache/*) ;;
  *) fail "an unrelated ancestor won from an unmarked cwd chain (picked $got)" ;;
esac
got="$( cd "$anc/GitHub/myproj/src" && HOME="$anc" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed below an unrelated ancestor install"
case "$got" in
  */plugins/cache/*) ;;
  *) fail "an unrelated ancestor's .claude/skills outranked the plugin cache (picked $got)" ;;
esac
# ...but a greenroom WRAPPER sits one level above its repos, so the walk crosses it
wrp="$T/resolvewrapper"
mkdir -p "$wrp/home/src/proj/proj-public" "$wrp/home/src/proj/.claude/skills"
: > "$wrp/home/src/proj/.greenroom"
git -C "$wrp/home/src/proj/proj-public" init -q
cp -R "$REPO_ROOT/skills/greenroom" "$wrp/home/src/proj/.claude/skills/greenroom"
got="$( cd "$wrp/home/src/proj/proj-public" && HOME="$wrp/home" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed inside a greenroom wrapper"
[ "$got" = "$wrp/home/src/proj/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "the walk-up stopped at the repo and missed the wrapper-level install (picked $got)"

# shape 2: global install at ~/.claude/skills
gh_res="$T/resolveglobal"
mkdir -p "$gh_res/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$gh_res/.claude/skills/greenroom"
# cwd must sit UNDER $HOME, as a real project does -- $HOME is an ancestor of
# almost every cwd, and that is exactly what makes the tier ordering delicate.
mkdir -p "$gh_res/src/proj"
got="$( cd "$gh_res/src/proj" && HOME="$gh_res" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed on a global install"
[ "$got" = "$gh_res/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "resolver picked $got for a global install"
# shape 3: plugin cache with several versions -- the NEWEST must win, not the
#          lexically first (0.1.10 sorts before 0.2.0 without sort -V)
pc="$T/resolvecache"
mkdir -p "$pc/src/proj"
for v in 0.1.10 0.2.0 0.1.9; do
  mkdir -p "$pc/.claude/plugins/cache/jesserobbins/greenroom/$v/skills"
  cp -R "$REPO_ROOT/skills/greenroom" "$pc/.claude/plugins/cache/jesserobbins/greenroom/$v/skills/greenroom"
done
got="$( cd "$pc/src/proj" && HOME="$pc" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed on a plugin-cache install"
case "$got" in
  */greenroom/0.2.0/skills/greenroom/scripts/greenroom.py) ;;
  *) fail "resolver picked $got from the plugin cache; expected the newest version (0.2.0)" ;;
esac
# shape 3a: TWO marketplace owners cached. sort -V over the whole path compares
#           the owner segment first, so a lexically-later owner would win with an
#           older version -- the same bug one path component earlier.
mkdir -p "$pc/.claude/plugins/cache/zzz-owner/greenroom/0.1.0/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$pc/.claude/plugins/cache/zzz-owner/greenroom/0.1.0/skills/greenroom"
got="$( cd "$pc/src/proj" && HOME="$pc" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed with two cached marketplace owners"
case "$got" in
  */greenroom/0.2.0/skills/greenroom/scripts/greenroom.py) ;;
  *) fail "a second cached owner outranked the newer version (picked $got)" ;;
esac
# shape 3b: cache AND a global ~/.claude/skills copy present. $CLAUDE_PLUGIN_ROOT
#           is not exported into Bash-tool shells, so the cache IS the plugin path
#           -- a leftover manual clone must not shadow it.
mkdir -p "$pc/.claude/skills"
cp -R "$REPO_ROOT/skills/greenroom" "$pc/.claude/skills/greenroom"
got="$( cd "$pc/src/proj" && HOME="$pc" CLAUDE_PLUGIN_ROOT="" bash "$resolver" )" \
  || fail "the SKILL.md resolver failed with both a cache and a global install present"
case "$got" in
  */plugins/cache/*) ;;
  *) fail "a global ~/.claude/skills copy shadowed the plugin cache (picked $got)" ;;
esac
# a payload that lost its exec bit in transit must still resolve
chmod -x "$proj/.claude/skills/greenroom/scripts/greenroom.py"
( cd "$proj" && HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash "$resolver" ) >/dev/null \
  || fail "the SKILL.md resolver failed on a payload with no exec bit"
# The block is offered for pasting into an arbitrary shell, and SKILL.md justifies
# the cache pipeline's `|| true` by naming `set -e -o pipefail` specifically -- so
# run it that way at least once, with an empty $HOME so the cache glob misses.
( cd "$T/emptyhome" 2>/dev/null || mkdir -p "$T/emptyhome" && cd "$T/emptyhome"
  HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash -eo pipefail "$resolver" ) >/dev/null 2>&1 \
  && fail "the resolver under set -eo pipefail reported success with nothing installed"
got="$( cd "$proj/sub/deeper" && HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash -eo pipefail "$resolver" )" \
  || fail "the resolver aborted under set -eo pipefail (an unguarded failing command?)"
[ "$got" = "$proj/.claude/skills/greenroom/scripts/greenroom.py" ] \
  || fail "the resolver picked $got under set -eo pipefail"

# and it must fail loudly, not run `python3 ""`, when nothing is installed
( cd "$T/emptyhome" 2>/dev/null || mkdir -p "$T/emptyhome" && cd "$T/emptyhome"
  HOME="$T/emptyhome" CLAUDE_PLUGIN_ROOT="" bash "$resolver" ) >/dev/null 2>&1 \
  && fail "the SKILL.md resolver reported success with no greenroom installed anywhere"
ok "the SKILL.md path resolver finds the script in every install shape we ship"

# --- 87. new/retrofit write a .greenroom marker; sync adds it to a marker-less wrapper ---
mkdir -p "$T/mark"
"$SCRIPT" new markproj --parent "$T/mark" >/dev/null
gm="$T/mark/markproj/.greenroom"
[ -f "$gm" ] || fail "new did not write the .greenroom marker"
python3 - "$gm" <<'PY' || fail ".greenroom is not {\"schema\": <int>}"
import json, sys
d = json.load(open(sys.argv[1]))
assert isinstance(d.get("schema"), int), d
assert "folders" not in d and "repos" not in d and "canonical" not in d, "marker must be minimal"
PY
ok "new writes a minimal .greenroom marker"

# sync adds .greenroom to a pre-marker wrapper (simulate by deleting it).
# `new` with no --init-public/--clone leaves the public dir uncreated, so detect
# the wrapper from the always-present private repo instead.
rm -f "$gm"
( cd "$T/mark/markproj/markproj-private" && "$SCRIPT" sync ) >/dev/null
[ -f "$gm" ] || fail "sync did not add .greenroom to a marker-less wrapper"
ok "sync adds .greenroom to a wrapper that lacks it"

# --- 88. a stray .greenroom in a forbidden dir does NOT make it a wrapper (walk-up guard) ---
fhm="$T/markforbid"
mkdir -p "$fhm"
mkrepo "$fhm/repo-public"
mkrepo "$fhm/repo-private"
echo '{"schema": 1}' > "$fhm/.greenroom"
# point HOME at the forbidden dir so _is_forbidden_root($HOME) fires on the walk-up
HOME="$fhm" sh -c "cd '$fhm/repo-public' && '$SCRIPT' sync" >/dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" -ne 0 ] || fail "a stray .greenroom in \$HOME wrongly qualified it as a wrapper"
[ ! -f "$fhm/CLAUDE.md" ] || fail "sync scaffolded into a forbidden dir carrying a stray .greenroom"
ok "a stray .greenroom in a forbidden dir is not treated as a wrapper (walk-up guard)"

# --- 89. workspace is skipped when no VS Code signal; --workspace / --no-workspace override ---
# GREENROOM_TEST_NO_EDITOR makes the PATH probe find nothing, so detection falls to
# .vscode/ and *.code-workspace presence only (deterministic regardless of the dev box).
mkdir -p "$T/nows"
GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" new nowsproj --parent "$T/nows" --init-public >/dev/null
nws="$T/nows/nowsproj/nowsproj.code-workspace"
[ ! -f "$nws" ] || fail "workspace was written despite no VS Code signal"
[ -f "$T/nows/nowsproj/.greenroom" ] || fail "marker missing — wrapper identity must not depend on the workspace"
# iter-1 codex L: the generated README of a no-workspace wrapper must not give an
# unconditional "Open it through <project>.code-workspace" instruction for a file
# that was never written. It leads with wrapper-launch and mentions the workspace
# only as conditional ("if ... present"/"if ... exists").
nows_readme="$T/nows/nowsproj/README.md"
grep -q 'cd nowsproj && <your-agent>' "$nows_readme" || fail "no-workspace README does not lead with wrapper-launch"
# Negative pin: the old unconditional "Open it through <ws>" phrasing must be gone.
grep -qE 'Open it through `nowsproj.code-workspace`' "$nows_readme" \
  && fail "no-workspace README unconditionally tells the user to open a workspace file that was not written"
# Positive property: the workspace must be mentioned conditionally, so the test
# also fails if the wording regresses to a differently-phrased unconditional open.
grep -q 'is present' "$nows_readme" || fail "no-workspace README dropped the conditional ('if present') framing around the workspace file"
ok "a no-workspace wrapper's README leads with wrapper-launch and frames the workspace conditionally"

ok "workspace skipped when no VS Code family is detected (identity via .greenroom)"

# --workspace forces the file even with no editor detected
( cd "$T/nows/nowsproj/nowsproj-public" && GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --workspace ) >/dev/null
[ -f "$nws" ] || fail "--workspace did not force the workspace file"
ok "--workspace forces the workspace file regardless of detection"

# --no-workspace runs cleanly and does not delete an existing workspace file
# (the file here was greenroom-authored by the preceding --workspace sync; the point
# is that --no-workspace means "skip writing", never "remove an existing file").
( cd "$T/nows/nowsproj/nowsproj-public" && GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --no-workspace ) >/dev/null
[ -f "$nws" ] || fail "--no-workspace deleted an existing workspace file (it should only skip writing)"
ok "--no-workspace runs cleanly and leaves an existing workspace untouched"

# --- 90. detection writes the workspace when a .vscode/ dir exists (binary absent) ---
mkdir -p "$T/vscode"
GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" new vscodeproj --parent "$T/vscode" --init-public >/dev/null
vws="$T/vscode/vscodeproj/vscodeproj.code-workspace"
[ ! -f "$vws" ] || fail "setup: workspace should have been skipped before .vscode/ existed"
mkdir -p "$T/vscode/vscodeproj/.vscode"
( cd "$T/vscode/vscodeproj/vscodeproj-public" && GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync ) >/dev/null
[ -f "$vws" ] || fail "a present .vscode/ dir did not trigger the workspace write"
ok "detection writes the workspace when .vscode/ exists even with no family binary"

# --- 91. the block numbers themselves are unique and sequential. Inserting a test
#          mid-file has collided the numbering twice now; duplicate identifiers make
#          a failure ambiguous to triage, and nothing else notices. ---
nums="$(grep -o '^# --- [0-9]*\.' "${BASH_SOURCE[0]}" | grep -o '[0-9]*')"
dupes="$(printf '%s\n' "$nums" | sort -n | uniq -d | tr '\n' ' ')"
[ -z "$(echo "$dupes" | tr -d ' ')" ] || fail "duplicate test block numbers: $dupes"
expected="$(seq 1 "$(printf '%s\n' "$nums" | wc -l | tr -d ' ')")"
[ "$(printf '%s\n' "$nums" | sort -n | tr '\n' ' ')" = "$(printf '%s\n' "$expected" | tr '\n' ' ')" ] \
  || fail "test block numbers are not a gapless 1..N sequence"
ok "test block numbers are unique and sequential"

# --- 92. every `## [x.y.z]` changelog heading has its reference-link definition.
#          Without one the heading renders with literal brackets on GitHub, which
#          is invisible in the diff and only shows up on the released page. ---
missing=""
while IFS= read -r v; do
  grep -q "^\[$v\]:" "$REPO_ROOT/CHANGELOG.md" || missing="$missing $v"
done < <(grep -o '^## \[[0-9][^]]*\]' "$REPO_ROOT/CHANGELOG.md" | sed 's/^## \[//; s/\]$//')
[ -z "$missing" ] || fail "changelog versions with no reference-link definition:$missing"
# The shipped version must match the newest heading. The resolver's plugin-cache
# tier now sorts on the cached VERSION directory, so a plugin.json drifting behind
# the changelog quietly changes which cached copy wins -- invisible in a diff.
newest_heading="$(grep -o '^## \[[0-9][^]]*\]' "$REPO_ROOT/CHANGELOG.md" | head -1 | sed 's/^## \[//; s/\]$//')"
manifest_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
  "$REPO_ROOT/.claude-plugin/plugin.json" | head -1)"
[ "$newest_heading" = "$manifest_version" ] \
  || fail "plugin.json version is $manifest_version but the newest changelog heading is $newest_heading"
ok "every released changelog heading has its link definition, and matches plugin.json"

# --- 94. sync refreshes a wrapper AGENTS.md rendered with a STALE canonical.
#          A wrapper scaffolded before its public repo existed was rendered
#          with canonical = repos[0] (the private repo). When the public repo
#          later appears, choose_canonical moves to it -- and matching only the
#          current canonical's render reclassified the authored file as
#          hand-edited, leaving stale text that named the wrong canonical. ---
mkdir -p "$T/canon"
"$SCRIPT" new demotest --parent "$T/canon" >/dev/null
wc="$T/canon/demotest"
grep -q 'demotest-private' "$wc/AGENTS.md" \
  || fail "canon setup: new without --init-public did not render the private repo as canonical"
mkrepo "$wc/demotest-public"
canon_out="$("$SCRIPT" sync --wrapper "$wc")"
echo "$canon_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "canon: sync did not refresh the AGENTS.md rendered with the stale canonical (out: $canon_out)"
grep -q 'demotest-public' "$wc/AGENTS.md" \
  || fail "canon: refreshed AGENTS.md still names the old canonical"
ok "sync refreshes an authored AGENTS.md whose canonical moved after the public repo appeared"

# Same scenario, hand-edited file: still untouched.
mkdir -p "$T/canon2"
"$SCRIPT" new demotest2 --parent "$T/canon2" >/dev/null
wc2="$T/canon2/demotest2"
printf '# my own agent notes\n' > "$wc2/AGENTS.md"
mkrepo "$wc2/demotest2-public"
"$SCRIPT" sync --wrapper "$wc2" >/dev/null
[ "$(cat "$wc2/AGENTS.md")" = "# my own agent notes" ] \
  || fail "canon: sync clobbered a hand-edited AGENTS.md after the canonical moved"
ok "sync still leaves a hand-edited AGENTS.md alone when the canonical moved"

# --- 95. an unreadable AGENTS.md is skipped with a warning, and an
#          already-current AGENTS.md is not rewritten. Root ignores file
#          permissions, so the chmod leg only means something as a normal
#          user; run it anyway when it can work, and always exercise the
#          no-rewrite fast path. ---
mkdir -p "$T/unread"
"$SCRIPT" new unreadtest --parent "$T/unread" >/dev/null
wu="$T/unread/unreadtest"
if [ "$(id -u)" != 0 ]; then
  cp "$wu/AGENTS.md" "$T/unread/agents.bak"
  chmod 000 "$wu/AGENTS.md"
  unread_out="$(GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --wrapper "$wu" 2>&1)" \
    || fail "unread: sync exited non-zero on an unreadable AGENTS.md (out: $unread_out)"
  chmod 644 "$wu/AGENTS.md"
  cmp -s "$wu/AGENTS.md" "$T/unread/agents.bak" \
    || fail "unread: sync modified an unreadable AGENTS.md"
  echo "$unread_out" | grep -q "skipped (unreadable)" \
    || fail "unread: sync did not report the unreadable skip (out: $unread_out)"
  ok "sync skips an unreadable wrapper AGENTS.md with a warning and exits 0"
else
  ok "(root) unreadable-AGENTS.md skip not testable; fast path still checked below"
fi
cp "$wu/AGENTS.md" "$T/unread/agents.before"
# Byte equality alone would pass even if sync rewrote identical bytes. Pin the
# mtime to an old timestamp and require it unchanged too, proving the file was
# not rewritten. stat: darwin uses -f %m, GNU coreutils -c %Y.
touch -t 202001010000 "$wu/AGENTS.md"
agents_mtime="$(stat -f %m "$wu/AGENTS.md" 2>/dev/null || stat -c %Y "$wu/AGENTS.md")"
second_out="$(GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --wrapper "$wu" 2>&1)" \
  || fail "current: second sync exited non-zero (out: $second_out)"
cmp -s "$wu/AGENTS.md" "$T/unread/agents.before" \
  || fail "current: second sync rewrote an already-current AGENTS.md"
[ "$(stat -f %m "$wu/AGENTS.md" 2>/dev/null || stat -c %Y "$wu/AGENTS.md")" = "$agents_mtime" ] \
  || fail "current: second sync rewrote (mtime changed on) an already-current AGENTS.md"
echo "$second_out" | grep -q "AGENTS.md.*(current)" \
  || fail "current: second sync did not report the already-current state (out: $second_out)"
ok "sync reports (current) and does not rewrite an already-current AGENTS.md"

# --- 96. plain sync keeps the wrapper's CONFIGURED public name as canonical.
#          A wrapper scaffolded with --public-name source renders AGENTS.md
#          naming `source` as canonical. A later plain sync re-derived the
#          canonical from the bare directory listing (choose_canonical with no
#          known_public), picked the first repo alphabetically, and REFRESHED
#          the file down to that name -- un-publishing the configured public
#          repo. The authored file greenroom is about to rewrite is itself
#          evidence of the configuration; sync must keep it unless --canonical
#          overrides it or a real *-public repo appears to promote to. ---
mkdir -p "$T/pubname"
"$SCRIPT" new demo --parent "$T/pubname" --init-public --public-name source >/dev/null
wp="$T/pubname/demo"
grep -q '`source/`' "$wp/AGENTS.md" \
  || fail "pubname setup: AGENTS.md does not name source as canonical"
pubname_out="$("$SCRIPT" sync --wrapper "$wp" 2>&1)"
echo "$pubname_out" | grep -q "AGENTS.md.*(exists)" \
  && fail "pubname: plain sync reclassified the authored AGENTS.md as hand-edited (out: $pubname_out)"
grep -q '`source/`' "$wp/AGENTS.md" \
  || fail "pubname: plain sync downgraded the configured public name (out: $pubname_out)"
echo "$pubname_out" | grep -q "AGENTS.md.*(current)" \
  || fail "pubname: sync with the configured canonical did not report (current) (out: $pubname_out)"
ok "plain sync keeps a configured custom public name as canonical"

# --- 97. sync recovers an authored AGENTS.md whose canonical repo NO LONGER
#          exists under its rendered name. A wrapper scaffolded with
#          --private-name private (no public repo) renders AGENTS.md naming
#          `private`. After the user renames private/ to demo-private/ and
#          adds demo-public/, `private` is in no candidate set built from the
#          directory listing, so the file matched no render and sync reported
#          (exists) with stale text persisting. The file's own "Where to
#          work" line records the render-time canonical; sync must match on
#          it and refresh to the current selection (demo-public, the new
#          public repo). A hand-edited file still never matches (whole-file
#          match), so nothing new gets clobbered. ---
mkdir -p "$T/vanish"
"$SCRIPT" new demo --parent "$T/vanish" --private-name private >/dev/null
wv="$T/vanish/demo"
grep -q '`private/`' "$wv/AGENTS.md" \
  || fail "vanish setup: AGENTS.md does not name the private repo as canonical"
mv "$wv/private" "$wv/demo-private"
mkrepo "$wv/demo-public"
vanish_out="$("$SCRIPT" sync --wrapper "$wv" 2>&1)"
echo "$vanish_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "vanish: sync did not refresh an AGENTS.md whose canonical repo was renamed away (out: $vanish_out)"
grep -q '`demo-public/`' "$wv/AGENTS.md" \
  || fail "vanish: refreshed AGENTS.md does not name the new public repo as canonical"
ok "sync recovers an authored AGENTS.md whose canonical repo was renamed away"

# --- 98. migration survives a canonical that moved between render and sync.
#          A wrapper scaffolded without a public repo renders AGENTS.md (and
#          the legacy CLAUDE.md layout) with the PRIVATE repo as canonical.
#          Migration matched only that single canonical's renders, so once the
#          public repo appeared and moved the canonical, the legacy CLAUDE.md
#          matched nothing, sync falsely warned "hand-edited" and skipped --
#          then write_agents_md created a fresh AGENTS.md, the pointer never
#          replaced CLAUDE.md, and agents_path.exists() blocked every future
#          migration. Match on the widened candidate set (including the
#          file-derived canonical) and write the CURRENT render. ---
mkdir -p "$T/migpub"
"$SCRIPT" new migpubtest --parent "$T/migpub" >/dev/null
wmp="$T/migpub/migpubtest"
grep -q '`migpubtest-private/`' "$wmp/AGENTS.md" \
  || fail "migpub setup: AGENTS.md does not name the private repo as canonical"
mv "$wmp/AGENTS.md" "$wmp/CLAUDE.md"   # simulate the legacy layout, private-canonical render
mkrepo "$wmp/migpubtest-public"
"$SCRIPT" sync --wrapper "$wmp" >/dev/null 2>&1 || true
[ -f "$wmp/AGENTS.md" ] || fail "migpub: legacy CLAUDE.md was not migrated after the canonical moved"
[ "$(cat "$wmp/CLAUDE.md")" = "@AGENTS.md" ] \
  || fail "migpub: CLAUDE.md not replaced with pointer (got: $(cat "$wmp/CLAUDE.md"))"
grep -q '`migpubtest-public/`' "$wmp/AGENTS.md" \
  || fail "migpub: migrated AGENTS.md does not name the public repo as canonical"
ok "migration migrates a legacy CLAUDE.md rendered with a since-moved canonical"

# --- 99. the AGENTS.md write is atomic: temp file in the wrapper dir, then
#          os.replace. A plain write_text truncates the destination before
#          writing, so a crash mid-write leaves empty/partial content that the
#          next sync classifies as hand-edited. Hard to fault-inject in bash,
#          so assert the mechanism instead: after a refresh (and after a
#          fresh create), no .tmp residue remains in the wrapper. ---
mkdir -p "$T/atomic"
"$SCRIPT" new atomictest --parent "$T/atomic" >/dev/null
wa="$T/atomic/atomictest"
[ -z "$(find "$wa" -maxdepth 1 -name '*.tmp')" ] \
  || fail "atomic: create left a temp file behind"
mkrepo "$wa/atomictest-public"
"$SCRIPT" sync --wrapper "$wa" >/dev/null 2>&1
grep -q '`atomictest-public/`' "$wa/AGENTS.md" \
  || fail "atomic setup: sync did not refresh the AGENTS.md"
[ -z "$(find "$wa" -maxdepth 1 -name '*.tmp')" ] \
  || fail "atomic: refresh left a temp file behind"
ok "AGENTS.md writes are atomic and leave no temp-file residue"

# The suite already fault-injects via python imports (block 3), so assert the
# mechanism directly too: a refresh whose os.replace fails leaves the original
# file's content intact and no temp residue.
SCRIPT="$SCRIPT" python3 - "$wa" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
wrapper = Path(sys.argv[1])
path = wrapper / "AGENTS.md"
before = path.read_text()
orig = os.replace
def flaky(src, dst):
    raise OSError("simulated crash mid-replace")
os.replace = flaky
try:
    _, state = pd.write_agents_md(
        wrapper, "atomictest", ["atomictest-private", "atomictest-public"],
        "atomictest-private")  # a different canonical forces the refresh write
finally:
    os.replace = orig
assert state == "skipped (unwritable)", f"expected skipped (unwritable), got {state!r}"
assert path.read_text() == before, "failed replace did not leave the original intact"
assert [p.name for p in wrapper.iterdir() if p.name.endswith(".tmp")] == [], \
    "failed replace left a temp file behind"
print("ok")
PY
ok "a failed AGENTS.md replace leaves the original file intact with no temp residue"

# Same fault-injection style for the WRITABILITY PROBE itself: an OSError
# that is not a PermissionError -- errno EROFS, as from a read-only bind
# mount -- must route through the same "skipped (unwritable)" path instead
# of escaping as a traceback. The probe opens for append; only that call
# faults, so the earlier evidence read_text is untouched.
SCRIPT="$SCRIPT" python3 - "$wa" <<'PY'
import builtins, errno, importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
wrapper = Path(sys.argv[1])
path = wrapper / "AGENTS.md"
before = path.read_text()
orig_open = builtins.open
def rofs_probe(file, mode="r", *a, **kw):
    if mode.startswith("a") and Path(file) == path:
        raise OSError(errno.EROFS, "Read-only file system", str(file))
    return orig_open(file, mode, *a, **kw)
builtins.open = rofs_probe
try:
    _, state = pd.write_agents_md(
        wrapper, "atomictest", ["atomictest-private", "atomictest-public"],
        "atomictest-private")  # a different canonical forces the refresh write
finally:
    builtins.open = orig_open
assert state == "skipped (unwritable)", f"expected skipped (unwritable), got {state!r}"
assert path.read_text() == before, "the EROFS probe disturbed the original file"
print("ok")
PY
ok "an EROFS (read-only mount) probe failure skips the file instead of crashing"

# --- 100. the atomic write's staging file is UNIQUELY named (mkstemp), so a
#          user's own AGENTS.md.tmp -- a draft or backup sitting next to the
#          real file -- is never mistaken for staging space. The old fixed
#          `AGENTS.md.tmp` staging name got truncated and renamed over
#          AGENTS.md, destroying the user's file and the original with it.
#          Also assert a fresh create leaves no residue beyond the user's own
#          file. ---
mkdir -p "$T/tmpcol"
"$SCRIPT" new tmpcoltest --parent "$T/tmpcol" >/dev/null
wtc="$T/tmpcol/tmpcoltest"
printf 'my own draft\n' > "$wtc/AGENTS.md.tmp"
SCRIPT="$SCRIPT" python3 - "$wtc" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("pd", os.environ["SCRIPT"])
pd = importlib.util.module_from_spec(spec); spec.loader.exec_module(pd)
wrapper = Path(sys.argv[1])
path = wrapper / "AGENTS.md"
sentinel = (wrapper / "AGENTS.md.tmp").read_text()
# A different canonical forces the refresh write.
_, state = pd.write_agents_md(
    wrapper, "tmpcoltest", ["tmpcoltest-private", "tmpcoltest-public"],
    "tmpcoltest-public")
assert state == "refreshed", f"expected refreshed, got {state!r}"
assert "tmpcoltest-public" in path.read_text(), "refresh did not land"
assert (wrapper / "AGENTS.md.tmp").read_text() == sentinel, \
    "the user's own AGENTS.md.tmp was clobbered by the atomic write"
residue = [p.name for p in wrapper.iterdir() if p.name.endswith(".tmp")]
assert residue == ["AGENTS.md.tmp"], f"unexpected temp residue: {residue}"

# Create leg: same sentinel, no existing AGENTS.md -- a fresh create must
# leave the sentinel alone and no staging residue behind.
path.unlink()
_, state = pd.write_agents_md(
    wrapper, "tmpcoltest", ["tmpcoltest-private", "tmpcoltest-public"],
    "tmpcoltest-public")
assert state == "created", f"expected created, got {state!r}"
assert "tmpcoltest-public" in path.read_text(), "create did not land"
assert (wrapper / "AGENTS.md.tmp").read_text() == sentinel, \
    "the user's own AGENTS.md.tmp was clobbered by the create"
residue = [p.name for p in wrapper.iterdir() if p.name.endswith(".tmp")]
assert residue == ["AGENTS.md.tmp"], f"unexpected temp residue: {residue}"
print("ok")
PY
ok "a user's own AGENTS.md.tmp survives an atomic write untouched, with no staging residue"

# --- 101. an UNWRITABLE AGENTS.md is skipped, not replaced: os.replace
#          succeeds even when the destination file itself is mode 0444 (only
#          the directory needs write permission), so the old write path
#          silently clobbered a read-only file. Probe writability by opening
#          for append (fails without truncating), and carry the original's
#          permission bits onto the replacement so a 0600 file stays 0600
#          after a refresh. Root ignores these bits; run only as a normal
#          user (same gate as block 95). ---
mkdir -p "$T/perm"
"$SCRIPT" new permtest --parent "$T/perm" >/dev/null
wperm="$T/perm/permtest"
if [ "$(id -u)" != 0 ]; then
  cp "$wperm/AGENTS.md" "$T/perm/agents.bak"
  chmod 0444 "$wperm/AGENTS.md"
  mkrepo "$wperm/permtest-public"   # a public repo forces the refresh write
  perm_out="$("$SCRIPT" sync --wrapper "$wperm" 2>&1)" \
    || fail "perm: sync exited non-zero on an unwritable AGENTS.md (out: $perm_out)"
  echo "$perm_out" | grep -q "skipped (unwritable)" \
    || fail "perm: sync did not report the unwritable skip (out: $perm_out)"
  cmp -s "$wperm/AGENTS.md" "$T/perm/agents.bak" \
    || fail "perm: sync modified an unwritable AGENTS.md"
  [ "$(file_mode "$wperm/AGENTS.md")" = "444" ] \
    || fail "perm: sync changed the mode of an unwritable AGENTS.md"
  chmod 644 "$wperm/AGENTS.md"
  ok "sync skips an unwritable AGENTS.md, leaving content and mode untouched"

  # Mode carryover: a writable-but-restricted 0600 authored file refreshes
  # and keeps its 0600 mode instead of inheriting the umask default.
  chmod 600 "$wperm/AGENTS.md"
  perm2_out="$("$SCRIPT" sync --wrapper "$wperm" 2>&1)" \
    || fail "perm: sync exited non-zero refreshing a 0600 AGENTS.md (out: $perm2_out)"
  echo "$perm2_out" | grep -q "AGENTS.md.*(refreshed)" \
    || fail "perm: sync did not refresh the 0600 AGENTS.md (out: $perm2_out)"
  [ "$(file_mode "$wperm/AGENTS.md")" = "600" ] \
    || fail "perm: refresh did not carry the 0600 mode over to the replacement"
  chmod 644 "$wperm/AGENTS.md"
  ok "a refreshed AGENTS.md carries the original file's permission bits"
else
  ok "(root) unwritable-skip and mode-carryover not testable; skipped"
fi

# --- 102. in a legacy layout (only CLAUDE.md exists), sync reads CLAUDE.md
#          as a second evidence source for the configured canonical. Plain
#          sync used to read only AGENTS.md, fell back to choose_canonical
#          (first repo alphabetically), and the migration then rewrote the
#          render with that WRONG canonical -- the configured name was
#          unrecoverable afterward. With the custom `--public-name source`
#          still a repo here, the migrated AGENTS.md must name `source/`. ---
mkdir -p "$T/clev"
"$SCRIPT" new demo --parent "$T/clev" --init-public --public-name source >/dev/null
wcl="$T/clev/demo"
grep -q '`source/`' "$wcl/AGENTS.md" \
  || fail "clev setup: AGENTS.md does not name source as canonical"
mv "$wcl/AGENTS.md" "$wcl/CLAUDE.md"   # legacy layout: the authored render IS the CLAUDE.md
clev_out="$("$SCRIPT" sync --wrapper "$wcl" 2>&1)" \
  || fail "clev: sync exited non-zero in a legacy layout (out: $clev_out)"
[ -f "$wcl/AGENTS.md" ] || fail "clev: legacy CLAUDE.md was not migrated"
[ "$(cat "$wcl/CLAUDE.md")" = "@AGENTS.md" ] \
  || fail "clev: CLAUDE.md not replaced with pointer (got: $(cat "$wcl/CLAUDE.md"))"
grep -q '`source/`' "$wcl/AGENTS.md" \
  || fail "clev: migrated AGENTS.md lost the configured canonical (out: $clev_out)"
ok "a legacy CLAUDE.md render carries the configured canonical through migration"

# --- 103. a PROVISIONAL private canonical is promoted once a real repo
#          appears. `new demo --public-name code` with no public repo yet
#          renders AGENTS.md naming `demo-private` as canonical. When `code/`
#          later appears, plain sync kept `demo-private` labeled "the
#          published repo" forever: there is no `*-public` repo for the
#          promotion branch to find (the name has no suffix), and the file's
#          own canonical still exists so the keep branch returned it. A
#          `-private` canonical is always provisional -- adopt the non-private
#          repo (public > public-fork > other). `--canonical` still wins, and
#          a wrapper whose canonical is a genuine public repo stays put. ---
mkdir -p "$T/prov"
"$SCRIPT" new demo --parent "$T/prov" --public-name code >/dev/null
wpr="$T/prov/demo"
grep -q '`demo-private/`' "$wpr/AGENTS.md" \
  || fail "prov setup: AGENTS.md does not render the provisional private canonical"
mkrepo "$wpr/code"
prov_out="$("$SCRIPT" sync --wrapper "$wpr" 2>&1)" \
  || fail "prov: sync exited non-zero (out: $prov_out)"
echo "$prov_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "prov: sync did not refresh the provisional render (out: $prov_out)"
grep -q '`code/`' "$wpr/AGENTS.md" \
  || fail "prov: sync kept demo-private as the published repo (out: $prov_out)"
ok "sync promotes a provisional private canonical to the public repo that appeared"

# Regression: a genuine public canonical is never bumped off by the
# provisional rule.
mkdir -p "$T/prov2"
"$SCRIPT" new demo2 --parent "$T/prov2" --init-public >/dev/null
wpr2="$T/prov2/demo2"
grep -q '`demo2-public/`' "$wpr2/AGENTS.md" \
  || fail "prov2 setup: AGENTS.md does not name demo2-public as canonical"
prov2_out="$("$SCRIPT" sync --wrapper "$wpr2" 2>&1)" \
  || fail "prov2: sync exited non-zero (out: $prov2_out)"
echo "$prov2_out" | grep -q "AGENTS.md.*(current)" \
  || fail "prov2: sync disturbed a genuine public canonical (out: $prov2_out)"
grep -q '`demo2-public/`' "$wpr2/AGENTS.md" \
  || fail "prov2: sync moved off a genuine public canonical"
ok "a genuine public canonical stays put under the provisional rule"

# --- 104. the render-time canonical is extracted even when it is NOT a
#          lowercase-hyphen name. _canonical_names_in captured
#          [a-z0-9-]+ only, so a custom `--private-name` with uppercase or
#          punctuation rendered a canonical line the regex never matched:
#          after the repo was renamed away, the file still matched no
#          candidate and stayed stale behind (exists). Match anything except
#          a backtick and a slash -- whole-file matching against authored
#          renders keeps that safe. ---
mkdir -p "$T/widename"
"$SCRIPT" new demo --parent "$T/widename" --private-name Private_Notes >/dev/null
wwd="$T/widename/demo"
grep -q '`Private_Notes/`' "$wwd/AGENTS.md" \
  || fail "widename setup: AGENTS.md does not name the mixed-case private repo"
mv "$wwd/Private_Notes" "$wwd/demo-private"
mkrepo "$wwd/demo-public"
wide_out="$("$SCRIPT" sync --wrapper "$wwd" 2>&1)" \
  || fail "widename: sync exited non-zero (out: $wide_out)"
echo "$wide_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "widename: sync did not refresh the stale mixed-case render (out: $wide_out)"
grep -q '`demo-public/`' "$wwd/AGENTS.md" \
  || fail "widename: refreshed AGENTS.md does not name demo-public as canonical"
ok "a non-lowercase render-time canonical is still recovered by sync"

# --- 105. a docs/fork sibling never steals the canonical from a
#          private-only wrapper. Promotion used to fire on ANY non-private
#          sibling once the file's canonical ended in `-private`, so a
#          `demo-docs` fork dropped beside a private-only wrapper was
#          adopted as "the published repo". The DEFAULT private name is
#          used on purpose: with a custom `--private-name notes` the old
#          suffix-based catch-all never fired and the test passed without
#          isolating the regression. No configured public repo, no
#          promotion. ---
mkdir -p "$T/nosteal"
"$SCRIPT" new demo --parent "$T/nosteal" >/dev/null
wns="$T/nosteal/demo"
grep -q '^- `demo-private/` -- the public code' "$wns/AGENTS.md" \
  || fail "nosteal setup: AGENTS.md does not name the default private repo as canonical"
mkrepo "$wns/demo-docs"
ns_out="$("$SCRIPT" sync --wrapper "$wns" 2>&1)" \
  || fail "nosteal: sync exited non-zero (out: $ns_out)"
grep -q '^- `demo-private/` -- the public code' "$wns/AGENTS.md" \
  || fail "nosteal: a demo-docs sibling stole the canonical (out: $ns_out)"
ok "a docs sibling never steals the canonical from a private-only wrapper"

# --- 106. the CONFIGURED public repo appearing later still promotes, even
#          under a custom --private-name. Both names are custom and the
#          public repo has no `-public` suffix on purpose: `--public-name
#          code` means adding a `code/` repo is promoted ONLY by
#          configured-role evidence (the private scaffold's recorded
#          public name) -- the old suffix-based code preferred any
#          `*-public` repo and would never have adopted `code`. ---
mkdir -p "$T/laterpub"
"$SCRIPT" new demo --parent "$T/laterpub" --private-name notes --public-name code >/dev/null
wlp="$T/laterpub/demo"
grep -q '^- `notes/` -- the public code' "$wlp/AGENTS.md" \
  || fail "laterpub setup: AGENTS.md does not name the custom private repo as canonical"
mkrepo "$wlp/code"
lp_out="$("$SCRIPT" sync --wrapper "$wlp" 2>&1)" \
  || fail "laterpub: sync exited non-zero (out: $lp_out)"
echo "$lp_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "laterpub: sync did not refresh when the configured public appeared (out: $lp_out)"
grep -q '^- `code/` -- the public code' "$wlp/AGENTS.md" \
  || fail "laterpub: the configured public repo 'code' was never promoted (out: $lp_out)"
ok "the configured public repo promotes by role evidence, not by suffix"

# --- 107. a public repo literally named `release-private` is never
#          misclassified as provisional and demoted. The suffix test read
#          any `-private` canonical as provisional and handed the canonical
#          to the first non-private sibling. Role evidence -- this repo's
#          own AGENTS.md is a wrapper render, not a private scaffold --
#          keeps it in place. ---
mkdir -p "$T/relpriv"
mkrepo "$T/relpriv/release-private"
mkrepo "$T/relpriv/release-docs"
wrp="$T/relpriv"
rp_out="$("$SCRIPT" sync --wrapper "$wrp" --canonical release-private 2>&1)" \
  || fail "relpriv setup: explicit sync exited non-zero (out: $rp_out)"
grep -q '^- `release-private/` -- the public code' "$wrp/AGENTS.md" \
  || fail "relpriv setup: explicit canonical not recorded"
rp_out="$("$SCRIPT" sync --wrapper "$wrp" 2>&1)" \
  || fail "relpriv: plain sync exited non-zero (out: $rp_out)"
grep -q '^- `release-private/` -- the public code' "$wrp/AGENTS.md" \
  || fail "relpriv: a public repo named release-private was demoted (out: $rp_out)"
ok "a public repo named release-private is never demoted"

# --- 108. an explicit --canonical keeps winning on later plain syncs.
#          The catch-all used to steal the canonical away from the
#          recorded render as soon as any non-private sibling appeared. ---
mkdir -p "$T/explcanon"
"$SCRIPT" new demo --parent "$T/explcanon" >/dev/null
wec="$T/explcanon/demo"
ec_out="$("$SCRIPT" sync --wrapper "$wec" --canonical demo-private 2>&1)" \
  || fail "explcanon setup: explicit sync exited non-zero (out: $ec_out)"
grep -q '^- `demo-private/` -- the public code' "$wec/AGENTS.md" \
  || fail "explcanon setup: explicit canonical not recorded"
mkrepo "$wec/demo-docs"
ec_out="$("$SCRIPT" sync --wrapper "$wec" 2>&1)" \
  || fail "explcanon: plain sync exited non-zero (out: $ec_out)"
grep -q '^- `demo-private/` -- the public code' "$wec/AGENTS.md" \
  || fail "explcanon: the explicit canonical did not survive a plain sync (out: $ec_out)"
ok "an explicit --canonical survives later plain syncs"

# --- 109. a failed FRESH create (no existing AGENTS.md) leaves no staging
#          residue in the wrapper, even when the process cwd is outside it.
#          The cleanup used to unlink a bare basename, which resolved
#          against the cwd: a sync run from another directory left a stray
#          .AGENTS.md.<hex>.tmp behind on a failed os.replace. Inject the
#          failure directly and assert from a cwd OUTSIDE the wrapper. ---
nfx="$T/nofault"
mkdir -p "$nfx/wrapper" "$nfx/cwd"
( cd "$nfx/cwd" && SCRIPT="$SCRIPT" python3 - "$nfx/wrapper" <<'PY' ) \
  || fail "nofault: fault-injected fresh create did not clean its staging file"
import importlib.util, os, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("gr", os.environ["SCRIPT"])
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)

wrapper = Path(sys.argv[1])
real_replace = os.replace


def boom(src, dst):
    raise OSError("injected os.replace failure")


os.replace = boom
try:
    gr._write_text_atomic(wrapper / "AGENTS.md", "# AGENTS.md\n")
except OSError:
    pass
else:
    os.replace = real_replace
    sys.exit("injected os.replace failure did not raise")
os.replace = real_replace
residue = [n for n in os.listdir(wrapper) if n.endswith(".tmp")]
assert not residue, f"staging residue left in the wrapper: {residue}"
PY
[ -z "$(ls -A "$nfx/wrapper")" ] || fail "nofault: wrapper is not empty after the failed create"
ok "a failed fresh create leaves no .tmp residue when cwd is outside the wrapper"

# --- 110. the private-scaffold role matchers recognize BOTH shipped
#          generations of the template. The 0.2.0-alpha template
#          (38ae599) self-sentence reads "Launching directly inside `Z/`
#          fragments session history into a separate bucket..."; the
#          current one reads "A launch inside `Z/` puts session history
#          in a separate bucket...". Private scaffolds are never
#          rewritten by sync, so the older wording must still resolve.
#          The fixture below carries the legacy sentences verbatim. ---
mkdir -p "$T/legrole/demo-private"
cat > "$T/legrole/demo-private/AGENTS.md" <<'EOF'
# AGENTS.md

## What this repo is

Private notes for the `demo` project. The public code repo is the sibling directory `../demo-public/`. (Not yet pushed to GitHub.)

## Launch from the wrapper, not from here

Launching directly inside `demo-private/` fragments session history into a separate bucket and breaks continuity with the rest of the project. If you notice the session is rooted here, flag it and relaunch at the wrapper instead of proceeding.
EOF
SCRIPT="$SCRIPT" python3 - "$T/legrole" <<'PY' || fail "legrole: legacy scaffold wording did not resolve"
import importlib.util, os, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("gr", os.environ["SCRIPT"])
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)

wrapper = Path(sys.argv[1])
assert gr._configured_roles(wrapper, ["demo-private"], "demo") == (
    "demo-private", "demo-public"), "legacy self-sentence must resolve"

subs = {
    "{{PROJECT_NAME}}": "demo",
    "{{PUBLIC_DIR_NAME}}": "demo-public",
    "{{PRIVATE_DIR_NAME}}": "demo-private",
    "{{REPO_LINK}}": "(Not yet pushed to GitHub.)",
}
cur = wrapper / "demo-private"
cur.mkdir(exist_ok=True)
(cur / "AGENTS.md").write_text(gr.render_template("private_AGENTS.md", subs))
assert gr._configured_roles(wrapper, ["demo-private"], "demo") == (
    "demo-private", "demo-public"), "current scaffold render must still resolve"

(cur / "AGENTS.md").write_text(
    gr.render_template("private_AGENTS.md", subs).replace(
        "inside `demo-private/`", "inside `demo-public/`"))
assert gr._configured_roles(wrapper, ["demo-private"], "demo") == (
    None, None), "a scaffold naming another dir as self must carry no role evidence"
PY
ok "private role matching covers both shipped scaffold generations"

# --- 111. an explicit --canonical that names the scaffold-default private
#          repo survives a later plain sync even after the configured
#          public repo appears. The render it produces is byte-identical
#          to the scaffold default, so the render alone cannot carry the
#          choice; sync records it as `canonical_explicit` in the
#          .greenroom marker and _sync_canonical honors it. The same
#          setup WITHOUT the explicit pass still promotes (the
#          scaffold-default behavior must not regress). ---
mkdir -p "$T/explkeep"
"$SCRIPT" new demo --parent "$T/explkeep" >/dev/null
wek="$T/explkeep/demo"
grep -q '^- `demo-private/` -- the public code' "$wek/AGENTS.md" \
  || fail "explkeep setup: AGENTS.md does not name the scaffold-default private canonical"
ek_out="$("$SCRIPT" sync --wrapper "$wek" --canonical demo-private 2>&1)" \
  || fail "explkeep setup: explicit sync exited non-zero (out: $ek_out)"
SCRIPT="$SCRIPT" python3 - "$wek" <<'PY' || fail "explkeep: explicit choice not recorded in the marker"
import importlib.util, json, os, sys

spec = importlib.util.spec_from_file_location("gr", os.environ["SCRIPT"])
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)
marker = json.load(open(sys.argv[1] + "/.greenroom"))
assert marker.get("canonical_explicit") == "demo-private", marker
PY
mkrepo "$wek/demo-public"
ek_out="$("$SCRIPT" sync --wrapper "$wek" 2>&1)" \
  || fail "explkeep: plain sync exited non-zero (out: $ek_out)"
grep -q '^- `demo-private/` -- the public code' "$wek/AGENTS.md" \
  || fail "explkeep: plain sync promoted over the explicit private canonical (out: $ek_out)"
ok "an explicit private canonical survives the configured public repo appearing"

# the same setup with NO explicit pass still promotes the appearing public
# repo -- the scaffold-default rule must survive the marker change.
mkdir -p "$T/defkeep"
"$SCRIPT" new demo2 --parent "$T/defkeep" >/dev/null
wdk="$T/defkeep/demo2"
mkrepo "$wdk/demo2-public"
dk_out="$("$SCRIPT" sync --wrapper "$wdk" 2>&1)" \
  || fail "defkeep: plain sync exited non-zero (out: $dk_out)"
echo "$dk_out" | grep -q "AGENTS.md.*(refreshed)" \
  || fail "defkeep: sync did not refresh the scaffold-default render (out: $dk_out)"
grep -q '^- `demo2-public/` -- the public code' "$wdk/AGENTS.md" \
  || fail "defkeep: the scaffold-default private canonical was not promoted (out: $dk_out)"
SCRIPT="$SCRIPT" python3 - "$wdk" <<'PY' || fail "defkeep: plain sync recorded an explicit choice"
import json, sys
marker = json.load(open(sys.argv[1] + "/.greenroom"))
assert "canonical_explicit" not in marker, marker
PY
ok "the scaffold-default private canonical still promotes when the public appears"

# --- 112. retrofit honors a recorded explicit canonical instead of
#          flipping the rendered pointers back to the public repo. ---
mkdir -p "$T/explretro"
"$SCRIPT" new demo --parent "$T/explretro" >/dev/null
wer="$T/explretro/demo"
er_out="$("$SCRIPT" sync --wrapper "$wer" --canonical demo-private 2>&1)" \
  || fail "explretro setup: explicit sync exited non-zero (out: $er_out)"
grep -q '^- `demo-private/` -- the public code' "$wer/AGENTS.md" \
  || fail "explretro setup: explicit canonical not rendered"
mkrepo "$wer/demo-public"
er_out="$("$SCRIPT" retrofit "$wer/demo-public" 2>&1)" \
  || fail "explretro: retrofit exited non-zero (out: $er_out)"
grep -q '^- `demo-private/` -- the public code' "$wer/AGENTS.md" \
  || fail "explretro: retrofit flipped the canonical back to the public repo (out: $er_out)"
er_out="$("$SCRIPT" sync --wrapper "$wer" 2>&1)" \
  || fail "explretro: plain sync exited non-zero (out: $er_out)"
grep -q '^- `demo-private/` -- the public code' "$wer/AGENTS.md" \
  || fail "explretro: the canonical flip-flopped after retrofit (out: $er_out)"
ok "retrofit honors a recorded explicit canonical"

# --- 113. an empty --canonical (e.g. an unset shell variable) does not
#          erase a recorded explicit choice. ---
mkdir -p "$T/emptycanon"
"$SCRIPT" new demo --parent "$T/emptycanon" >/dev/null
wec="$T/emptycanon/demo"
ec_out="$("$SCRIPT" sync --wrapper "$wec" --canonical demo-private 2>&1)" \
  || fail "emptycanon setup: explicit sync exited non-zero (out: $ec_out)"
ec_out="$("$SCRIPT" sync --wrapper "$wec" --canonical "" 2>&1)" \
  || fail "emptycanon: empty-canonical sync exited non-zero (out: $ec_out)"
SCRIPT="$SCRIPT" python3 - "$wec" <<'PY' || fail "emptycanon: the empty --canonical erased the recorded choice"
import json, sys
marker = json.load(open(sys.argv[1] + "/.greenroom"))
assert marker.get("canonical_explicit") == "demo-private", marker
PY
ok "an empty --canonical leaves the recorded choice alone"

# --- 114. a marker update that cannot be written warns that an explicit
#          --canonical choice will not persist, leaves the recorded marker
#          byte-identical, and leaves no staging residue in the wrapper.
#          The write is forced to fail by making the wrapper DIRECTORY
#          non-writable (chmod 555): the marker file itself stays writable,
#          so only the atomic staging/replace step can fail. Permissions
#          are restored so later cleanup still works. Root bypasses these
#          bits; run only as a normal user (same gate as block 101). ---
mkdir -p "$T/markfail"
"$SCRIPT" new demo --parent "$T/markfail" >/dev/null
wmf="$T/markfail/demo"
mf_out="$("$SCRIPT" sync --wrapper "$wmf" --canonical demo-private 2>&1)" \
  || fail "markfail setup: explicit sync exited non-zero (out: $mf_out)"
mf_before="$(cat "$wmf/.greenroom")"
mkrepo "$wmf/demo-public"
if [ "$(id -u)" != 0 ]; then
  chmod 555 "$wmf"
  mf_out="$(GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --wrapper "$wmf" --canonical demo-public 2>&1)" \
    || { chmod 755 "$wmf"; fail "markfail: sync exited non-zero on the unwritable wrapper (out: $mf_out)"; }
  chmod 755 "$wmf"
  echo "$mf_out" | grep -q "an explicit --canonical choice will not persist to later syncs" \
    || fail "markfail: the failed marker write did not warn about the lost explicit choice (out: $mf_out)"
  [ "$(cat "$wmf/.greenroom")" = "$mf_before" ] \
    || fail "markfail: the failed marker write altered the existing marker"
  [ -z "$(find "$wmf" -maxdepth 1 -name '.*.tmp')" ] \
    || fail "markfail: a staging .tmp file was left in the wrapper"
  ok "a failed marker update warns the explicit choice will not persist and leaves the marker intact"
else
  ok "(root) unwritable-wrapper marker failure not testable; skipped"
fi

# --- 115. a read-only (0444) marker is not overwritten by an explicit
#          --canonical sync. os.replace ignores the destination file's own
#          mode when the directory is writable, so the same writability
#          probe write_agents_md applies to AGENTS.md must guard the
#          marker too. Root ignores these bits; run only as a normal
#          user (same gate as block 101). ---
mkdir -p "$T/romark"
"$SCRIPT" new demo --parent "$T/romark" >/dev/null
wrm="$T/romark/demo"
rm_out="$("$SCRIPT" sync --wrapper "$wrm" --canonical demo-private 2>&1)" \
  || fail "romark setup: explicit sync exited non-zero (out: $rm_out)"
rm_before="$(cat "$wrm/.greenroom")"
mkrepo "$wrm/demo-public"
if [ "$(id -u)" != 0 ]; then
  chmod 0444 "$wrm/.greenroom"
  rm_out="$("$SCRIPT" sync --wrapper "$wrm" --canonical demo-public 2>&1)" \
    || fail "romark: sync exited non-zero on the read-only marker (out: $rm_out)"
  echo "$rm_out" | grep -q "an explicit --canonical choice will not persist to later syncs" \
    || fail "romark: the read-only marker did not warn about the lost explicit choice (out: $rm_out)"
  echo "$rm_out" | grep -q "later plain syncs will keep using 'demo-private'" \
    || fail "romark: the warning did not name the retained explicit choice (out: $rm_out)"
  [ "$(cat "$wrm/.greenroom")" = "$rm_before" ] \
    || fail "romark: the read-only marker was overwritten"
  [ "$(file_mode "$wrm/.greenroom")" = "444" ] \
    || fail "romark: sync changed the mode of the read-only marker"
  # The recorded choice still wins: a later PLAIN sync (no --canonical)
  # renders the recorded canonical and, because the marker write path has
  # nothing to change, fires no persistence warning either.
  rm_out="$(GREENROOM_TEST_NO_EDITOR=1 "$SCRIPT" sync --wrapper "$wrm" 2>&1)" \
    || fail "romark: plain sync exited non-zero on the read-only marker (out: $rm_out)"
  grep -q '^- `demo-private/` -- the public code' "$wrm/AGENTS.md" \
    || fail "romark: plain sync did not keep rendering the recorded canonical (out: $rm_out)"
  echo "$rm_out" | grep -q "will not persist" \
    && fail "romark: plain sync warned about persistence on a read-only marker (out: $rm_out)"
  chmod 644 "$wrm/.greenroom"
  ok "a read-only marker is probed and left untouched instead of overwritten"
  ok "a plain sync after the failed write still renders the recorded canonical"
else
  ok "(root) read-only-marker skip not testable; skipped"
fi

# --- 116. a marker that ALREADY records the requested --canonical makes
#          the explicit sync a no-op on the marker: no write is attempted,
#          so a read-only marker gets no spurious "will not persist"
#          warning for a choice that IS already in effect. Root ignores
#          these bits; run only as a normal user (same gate as block 101). ---
mkdir -p "$T/samemark"
"$SCRIPT" new demo --parent "$T/samemark" >/dev/null
wsm="$T/samemark/demo"
sm_out="$("$SCRIPT" sync --wrapper "$wsm" --canonical demo-private 2>&1)" \
  || fail "samemark setup: explicit sync exited non-zero (out: $sm_out)"
sm_before="$(cat "$wsm/.greenroom")"
if [ "$(id -u)" != 0 ]; then
  chmod 0444 "$wsm/.greenroom"
  sm_out="$("$SCRIPT" sync --wrapper "$wsm" --canonical demo-private 2>&1)" \
    || fail "samemark: sync exited non-zero with the choice already recorded (out: $sm_out)"
  echo "$sm_out" | grep -q "will not persist" \
    && fail "samemark: an already-recorded choice still warned it would not persist (out: $sm_out)"
  [ "$(cat "$wsm/.greenroom")" = "$sm_before" ] \
    || fail "samemark: the satisfied marker was rewritten"
  [ "$(file_mode "$wsm/.greenroom")" = "444" ] \
    || fail "samemark: sync changed the mode of the read-only marker"
  chmod 644 "$wsm/.greenroom"
  ok "a sync whose choice is already recorded does not warn or rewrite the marker"
else
  ok "(root) already-recorded marker skip not testable; skipped"
fi

# --- 117. a degenerate marker (invalid JSON) warns that an explicit
#          --canonical choice will not persist: like the unwritable
#          marker, this path skips recording the choice. The marker is
#          left untouched. ---
mkdir -p "$T/badmark"
"$SCRIPT" new demo --parent "$T/badmark" >/dev/null
wbm="$T/badmark/demo"
printf 'not json' > "$wbm/.greenroom"
bm_out="$("$SCRIPT" sync --wrapper "$wbm" --canonical demo-private 2>&1)" \
  || fail "badmark: sync exited non-zero on an invalid marker (out: $bm_out)"
echo "$bm_out" | grep -q "an explicit --canonical choice will not persist to later syncs" \
  || fail "badmark: the invalid marker did not warn the choice will not persist (out: $bm_out)"
[ "$(cat "$wbm/.greenroom")" = "not json" ] \
  || fail "badmark: the invalid marker was rewritten"
ok "a degenerate marker warns the explicit choice will not persist"

echo "all $pass checks passed"
