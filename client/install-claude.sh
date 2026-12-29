#!/usr/bin/env bash
# Set up (or update) agent-pool for Claude Code on a client machine.
#
#   client/install-claude.sh --project DIR [--dry-run] [--no-ap]   one repo
#   client/install-claude.sh --user        [--dry-run] [--no-ap]   all repos (~/.claude)
#
# Installs, from this agent-pool checkout:
#   - the remote-worker subagent      --project: DIR/.claude/agents/remote-worker.md
#                                     --user:    ~/.claude/agents/remote-worker.md
#   - the agent-pool CLAUDE.md block  --project: DIR/CLAUDE.md (or DIR/.claude/CLAUDE.md if only that exists)
#                                     --user:    ~/.claude/CLAUDE.md
#   - permissions for `ap`            --project: DIR/.claude/settings.local.json (personal, git-ignored)
#                                     --user:    ~/.claude/settings.json
#   - the `ap` client                 ~/.local/bin/ap or ~/bin/ap (whichever is on PATH)
# Safe to rerun: existing content is kept, managed parts are updated, nothing is duplicated.
# --dry-run shows what would change. Run `git -C <agent-pool> pull` first to get updates.
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
die() { echo "install-claude: $*" >&2; exit 2; }

mode="" dir="" dry=false want_ap=true
while (($#)); do case $1 in
  --project) mode=project; dir=$2; shift 2;;
  --user) mode=user; shift;;
  --dry-run) dry=true; shift;;
  --no-ap) want_ap=false; shift;;
  -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
  *) die "unknown option $1 (see --help)";;
esac; done
[[ -n "$mode" ]] || die "pass --project DIR or --user"

rev=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
changes=0
note() { echo "$*"; }

# Install FILE content as TARGET if different (dry run: show diff).
put() {
  local src=$1 target=$2 label=$3 mode_bits=${4:-644}
  if [[ -f "$target" ]] && cmp -s "$src" "$target"; then note "$label: up to date ($target)"; return; fi
  changes=1
  if $dry; then
    note "$label: would $( [[ -f "$target" ]] && echo update || echo create ) $target"
    if [[ -f "$target" ]]; then diff -u --label "$target (current)" --label "$target (new)" "$target" "$src" || true; fi
    return
  fi
  mkdir -p "$(dirname "$target")"
  cp "$src" "$target"; chmod "$mode_bits" "$target"
  note "$label: installed $target"
}

if [[ $mode == project ]]; then
  [[ -d "$dir" ]] || die "no such directory: $dir"
  dir=$(cd "$dir" && pwd)
  [[ "$dir" != "$ROOT" ]] || die "that's the agent-pool repo itself; pass the project you want to use it in"
  agents_dir="$dir/.claude/agents"
  settings_target="$dir/.claude/settings.local.json"
  md_target="$dir/CLAUDE.md"
  [[ ! -f "$dir/CLAUDE.md" && -f "$dir/.claude/CLAUDE.md" ]] && md_target="$dir/.claude/CLAUDE.md"
else
  agents_dir="$HOME/.claude/agents"
  settings_target="$HOME/.claude/settings.json"
  md_target="$HOME/.claude/CLAUDE.md"
fi

# 1. Subagent, stamped with the agent-pool revision it came from.
{ cat "$ROOT/client/claude/agents/remote-worker.md"
  echo
  echo "<!-- installed by agent-pool/client/install-claude.sh from agent-pool $rev; rerun it to update -->"
} > "$work/remote-worker.md"
# Ignore only the stamp line when deciding whether an update is needed.
if [[ -f "$agents_dir/remote-worker.md" ]] && \
   cmp -s <(grep -v '^<!-- installed by agent-pool' "$agents_dir/remote-worker.md") \
          <(grep -v '^<!-- installed by agent-pool' "$work/remote-worker.md"); then
  note "subagent: up to date ($agents_dir/remote-worker.md)"
else
  put "$work/remote-worker.md" "$agents_dir/remote-worker.md" "subagent"
fi

# 2. CLAUDE.md block + permissions (additive, idempotent). The JSON merge needs jq or Python 3;
# without either, the CLAUDE.md block is still installed and the permissions are listed.
merge() {
  local out a=("$@"); $dry && a+=(--dry-run)
  out=$("$ROOT/bin/merge-claude-config" "${a[@]}") || return 1
  echo "$out" | grep -v '^(dry run' || true
  if grep -qE 'would change|updated|created' <<<"$out"; then changes=1; fi
}
md_args=(--claude-md "$ROOT/client/claude/CLAUDE.md.snippet" --claude-md-target "$md_target")
if ! merge --settings "$ROOT/client/claude/settings.snippet.json" --settings-target "$settings_target" "${md_args[@]}" 2>"$work/err"; then
  cat "$work/err" >&2
  if grep -q "needs jq or Python 3" "$work/err"; then
    merge "${md_args[@]}"
    changes=1
    note "settings: neither jq nor Python 3 found. Add these to \"permissions\".\"allow\" in $settings_target by hand"
    note "          (or run: winget install jqlang.jq, then rerun this script):"
    jq_free=$(grep -o '"Bash([^"]*)"' "$ROOT/client/claude/settings.snippet.json" | paste -sd, -)
    note "          [${jq_free}]"
  else
    die "merge-claude-config failed"
  fi
fi

# Keep the personal project settings out of git.
if [[ $mode == project ]] && git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
  if ! git -C "$dir" check-ignore -q .claude/settings.local.json; then
    changes=1
    excl="$(git -C "$dir" rev-parse --git-path info/exclude)"
    [[ "$excl" = /* ]] || excl="$dir/$excl"
    if $dry; then note "git: would add .claude/settings.local.json to $excl"
    else mkdir -p "$(dirname "$excl")"; echo ".claude/settings.local.json" >> "$excl"; note "git: ignoring .claude/settings.local.json (via $excl)"; fi
  fi
fi

# 3. The ap client.
if $want_ap; then
  bin=""
  for d in "$HOME/.local/bin" "$HOME/bin"; do
    case ":$PATH:" in *":$d:"*) bin=$d; break;; esac
  done
  [[ -n "$bin" ]] || bin="$HOME/bin"
  put "$ROOT/client/ap" "$bin/ap" "ap" 755
  # Built-in flow templates (`ap flow start feature-flow`): an installed ap has no examples/ next to it.
  tdir="${XDG_DATA_HOME:-$HOME/.local/share}/agent-pool/templates"
  for t in "$ROOT"/examples/*.yaml; do put "$t" "$tdir/$(basename "$t")" "flow template"; done
  for t in "$ROOT"/examples/briefs/*; do put "$t" "$tdir/briefs/$(basename "$t")" "flow template file"; done   # brief_file: briefs/...
  # What `ap start --local` needs (sandboxes on this computer).
  ldir="${XDG_DATA_HOME:-$HOME/.local/share}/agent-pool/local"
  for t in "$ROOT"/client/local/* "$ROOT"/worker/bootstrap.sh "$ROOT"/worker/git-guard.sh; do put "$t" "$ldir/$(basename "$t")" "local sandboxes"; done
  # The kit of agy sandboxes; sbx builds it from this folder.
  for t in "$ROOT"/kits/antigravity-mixin/*; do
    [[ ! -f "$t" ]] || put "$t" "$(dirname "$ldir")/kits/antigravity-mixin/$(basename "$t")" "agy kit"
  done
  case ":$PATH:" in *":$bin:"*) ;; *) note "ap: NOTE $bin is not on your PATH; add it (e.g. in ~/.bashrc) or open a new shell";; esac
fi

echo
if $dry; then
  (( changes )) && echo "(dry run: nothing written)" || echo "(dry run: everything is up to date)"
else
  echo "agent-pool $rev: setup ${mode} done."
  echo "Check the connection: ap capacity   (Windows: see README 'Windows clients' if it fails)"
  echo "Restart Claude Code (or start a new session) so it loads the subagent."
fi
