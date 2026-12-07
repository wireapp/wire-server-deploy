#!/usr/bin/env bash
# Prints a markdown report if the setup_nodes.yml run in the given log needed a
# rescue block (PLAY RECAP with rescued>0), e.g. the private-IP self-heal.
# Exits 1 (no output) when nothing was rescued or the log does not exist.
#
# Usage: report_setup_nodes_rescue.sh <setup_nodes.log> [run url]

set -euo pipefail

log="${1:?usage: $0 <setup_nodes.log> [run url]}"
run_url="${2:-}"

[[ -f "$log" ]] || exit 1
grep -qE 'rescued=[1-9]' "$log" || exit 1

# keep the comment well below GitHub's 65536 character limit
max_chars=50000

echo "### setup_nodes.yml needed a rescue"
echo
if [[ -n "$run_url" ]]; then
  echo "Run: $run_url"
  echo
fi
echo "The private-IP self-heal (or another rescue block) in \`setup_nodes.yml\` was triggered. Recap and rescue output below."
echo
echo '```'
grep -E 'rescued=' "$log"
echo '```'
echo
echo '<details><summary>Rescue output</summary>'
echo
echo '```'
# everything from the first rescue task up to the next play
awk '/^TASK \[Collect private network diagnostics\]/ {p=1} /^PLAY \[/ && p {exit} p' "$log" | head -c "$max_chars"
echo '```'
echo
echo '</details>'
