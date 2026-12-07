#!/bin/bash
# The live checklist of the Crew console, on a Dev build, against a stub kit. It never touches the real Crew.
#
#   export CREW_HOME="$HOME/.cache/crew-console-live"   # any new or empty folder, never ~/.crew
#   bash Scripts/crew-console-live.sh [setup | hashes | all]
#
# setup   makes the stub kit, a project with a pinned crew.json and a login folder under $CREW_HOME.
# hashes  prints the sha256 of the real ~/.crew/STOP, the real events file, the typing-sucks crew.json and ledger,
#         and of the typing-sucks task folder names.
# all     (the default) hashes, setup, the checklist, a wait for Enter, and the hashes again. The two sets
#         of hashes must match: this run changed nothing real.
#
# Run it from Terminal, not from a Claude Code session. The kit refuses a person-only call (crew autonomy,
# crew config set) when a claude process is an ancestor, and the stub copies that rule.
#
# The app reads CREW_HOME from its own environment (CrewAgents.defaultHome) and starts `$CREW_HOME/bin/crew`
# (CrewRuns.shim), so the stub needs no variable passed to it: it finds its own folder from $0. The stub text
# holds the kit path "kit/0.2.0/bin/crew", so the app reads kit 0.2.0 (CrewRuns.kitVersion).
set -eu

real_home="${REAL_CREW_HOME:-$HOME/.crew}"
typing_sucks="${TYPING_SUCKS_DIR:-$HOME/code/typing-sucks}"
mode="${1:-all}"

die() { echo "crew-console-live: $*" >&2; exit 1; }

# The guard comes first: nothing is written until CREW_HOME is a folder of this script's own.
[ -n "${CREW_HOME:-}" ] || die "CREW_HOME is not set. Export a new folder, for example \$HOME/.cache/crew-console-live."
case "$CREW_HOME" in /*) ;; *) die "CREW_HOME must be an absolute path." ;; esac
[ "${CREW_HOME%/}" != "${real_home%/}" ] || die "CREW_HOME is the real Crew home ($real_home). Use a scratch folder."
mkdir -p "$CREW_HOME"
home_phys="$(cd "$CREW_HOME" && pwd -P)"
real_phys="$(cd "$real_home" 2>/dev/null && pwd -P || echo "$real_home")"
[ "$home_phys" != "$real_phys" ] || die "CREW_HOME is the real Crew home ($real_phys). Use a scratch folder."
[ "$home_phys" != "$HOME" ] && [ "$home_phys" != "/" ] || die "CREW_HOME is too broad: $home_phys."
if [ -n "$(ls -A "$home_phys")" ] && [ ! -f "$home_phys/.crew-console-live" ]; then
  die "$home_phys has files that this script did not make. Use a new or empty folder."
fi

live="$home_phys/live"
project="$live/project"
login="$live/login"

hash_of() { if [ -e "$1" ]; then shasum -a 256 "$1" | cut -d' ' -f1; else echo "absent"; fi; }

hashes() {
  echo "== sha256 of the real files ($1) =="
  echo "STOP        $(hash_of "$real_home/STOP")"
  echo "events      $(hash_of "$real_home/events.jsonl")"
  echo "crew.json   $(hash_of "$typing_sucks/.crew/crew.json")"
  echo "ledger      $(hash_of "$typing_sucks/.crew/ledger.jsonl")"
  echo "tasks       $(ls -1 "$typing_sucks/.crew/tasks" 2>/dev/null | shasum -a 256 | cut -d' ' -f1)"
}

setup() {
  touch "$home_phys/.crew-console-live"
  mkdir -p "$home_phys/bin" "$home_phys/state" "$project/.crew/tasks" "$login"
  : > "$home_phys/events.jsonl"
  cat > "$project/.crew/crew.json" <<EOF
{"version":1,"lead":"lead","budget":{"account":"live","config_dir":"$login"},"agents":[
{"id":"lead","role":"lead","name":"Atlas"},{"id":"pm","role":"pm","name":"Maya"},
{"id":"qa","role":"qa","name":"Quinn"},{"id":"c-input","role":"component","name":"Tapper"}]}
EOF
  git -C "$project" init -q 2>/dev/null || true
  cat > "$home_phys/bin/crew" <<'STUB'
#!/bin/sh
# A stand-in for the crew shim. The real shim execs "$HOME/.crew/kit/0.2.0/bin/crew". This line names that path
# so the app reads kit 0.2.0. It answers the commands the console calls and exits 2 for the rest.
here=$(cd "$(dirname "$0")/.." && pwd -P)
state="$here/state"
now() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }
event() { # name agent
  printf '{"v":1,"ts":"%s","src":"claude","event":"%s","session":"live","agent":"%s","project":"%s","tool":null,"kind":%s,"note":null,"agents":[]}\n' \
    "$(now)" "$1" "$2" "$(pwd -P)" "${3:-null}" >> "$here/events.jsonl"
}
tool() { event tool.start "$1" "\"$2\""; }   # agent kind
row() { printf '%s\n' "$1" >> "$(pwd -P)/.crew/ledger.jsonl"; }
level=$(cat "$state/level" 2>/dev/null || echo L2)
cap=$(cat "$state/cap" 2>/dev/null || echo 3.0)
person() { [ -t 0 ] || { echo "crew: crew $1 needs a person at a terminal" >&2; exit 2; }; }

cmd=${1:-}; [ $# -gt 0 ] && shift
case "$cmd" in
  budget)
    cat <<EOF
{
  "account": "live", "level": "$level", "configured_level": "$level",
  "stop": {"project": false, "global": false},
  "windows": {
    "five_hour": {"used_pct": 38, "limit_pct": 90, "unknown": false, "age_s": 60},
    "seven_day": {"used_pct": 12, "limit_pct": 80, "unknown": false, "age_s": 60}
  },
  "today": {"spent_usd": 1.24, "cap_usd": 25}
}
EOF
    ;;
  config)
    if [ "${1:-}" = get ]; then
      echo "{\"v\":1,\"task_cap_usd\":{\"value\":$cap,\"min\":1.05,\"max\":25.0},\"in_flight\":false}"
    elif [ "${1:-}" = set ] && [ "${2:-}" = task_cap_usd ]; then
      person "config set"; echo "$3" > "$state/cap"
      echo "{\"ok\":true,\"key\":\"task_cap_usd\",\"old\":$cap,\"new\":$3}"
    else exit 2; fi ;;
  autonomy)
    person autonomy; echo "$1" > "$state/level"; echo "crew: autonomy $level -> $1" ;;
  resume)
    person resume; rm -f "$here/STOP"; echo "crew: STOP cleared" ;;
  run)
    file=""; task_id=""; approved=0; dry=0; model=opus; effort=high; capusd=2.00
    while [ $# -gt 0 ]; do
      case "$1" in
        --file) file=$2; shift ;;
        --task-id) task_id=$2; shift ;;
        --approved) approved=1 ;;
        --dry-run) dry=1 ;;
        --model) model=$2; shift ;;
        --effort) effort=$2; shift ;;
        --max-usd) capusd=0.70 ;;
      esac
      shift
    done
    # A run writes a ledger row and a task folder into the folder it starts in. Refuse any folder but the live project.
    case "$(pwd -P)" in "$here/live/"*) ;; *) echo "crew: the stub runs only inside $here/live" >&2; exit 2 ;; esac
    if [ "$dry" = 1 ]; then
      echo "[\"/u/.local/bin/claude\", \"-p\", \"--max-budget-usd\", \"$capusd\", \"--model\", \"$model\", \"--effort\", \"$effort\"]"
      echo "[crew] task_id=t-live run_id=r-live level=$level cap_usd=$capusd approved=false purpose=task"
      exit 0
    fi
    [ -n "$file" ] || exit 2
    [ -e "$here/STOP" ] && { echo "crew: STOP file is set" >&2; exit 4; }
    # The first word of the task picks the scenario: "plan" stops at a question, anything else finishes.
    word=$(head -c 40 "$file" | tr -s ' \n' '  ' | cut -d' ' -f1 | tr 'A-Z' 'a-z')
    id=${task_id:-t-live-$(date -u +%H%M%S)}
    run="r-$(date -u +%H%M%S)"
    row "{\"t\":\"reserve\",\"v\":1,\"ts\":\"$(now)\",\"run_id\":\"$run\",\"task_id\":\"$id\",\"agent\":\"lead\",\"cap_usd\":2.0}"
    event run.start lead; sleep 1; event prompt lead; sleep 2
    if [ "$word" = plan ] && [ "$approved" = 0 ]; then
      mkdir -p ".crew/tasks/$id"
      printf '## Goal\nA scripted plan.\n\n## Open question\nShould the stub go on?\n\n## Steps\n1. Edit.\n' > ".crew/tasks/$id/plan.md"
      event turn.end lead
      row "{\"t\":\"run\",\"v\":1,\"ts\":\"$(now)\",\"run_id\":\"$run\",\"task_id\":\"$id\",\"purpose\":\"task\",\"agent\":\"lead\",\"cost_usd\":0.2,\"duration_ms\":3000,\"crew_result\":\"needs_approval\",\"outcome\":\"ok\",\"exit_code\":0}"
      echo "The plan is ready."
      echo "{\"crew_result\": \"needs_approval\", \"task_id\": \"$id\"}"
      exit 0
    fi
    tool c-input edit; sleep 2; tool c-input edit; sleep 2
    event huddle.start lead; sleep 3; tool c-input test; sleep 4; event turn.end lead
    row "{\"t\":\"run\",\"v\":1,\"ts\":\"$(now)\",\"run_id\":\"$run\",\"task_id\":\"$id\",\"purpose\":\"task\",\"agent\":\"lead\",\"model\":\"$model\",\"effort\":\"$effort\",\"cost_usd\":0.45,\"duration_ms\":12000,\"crew_result\":\"changed\",\"outcome\":\"ok\",\"exit_code\":0}"
    echo "Done. The stub changed nothing."
    echo "{\"crew_result\": \"changed\", \"task_id\": \"$id\"}" ;;
  *) echo "crew: the stub has no command '$cmd'" >&2; exit 2 ;;
esac
STUB
  chmod 755 "$home_phys/bin/crew"
  echo "== stub kit =="
  echo "CREW_HOME  $home_phys"
  echo "project    $project   (crew.json pins $login)"
}

checklist() {
  cat <<EOF

Launch the Dev build from THIS Terminal (not from Claude Code), with the same CREW_HOME:

  CREW_HOME="$home_phys" "/Applications/Typing.sucks Dev.app/Contents/MacOS/WhisperMaster"

In the app: Coding, project menu, Add folder, choose
  $project
(Add folder saves that path in the Dev build's own list.) Do not pick the real typing-sucks project: the stub
refuses to run outside that folder. Then check:

  1. The header chip says "Runs as login". Edit $project/.crew/crew.json: remove the budget.config_dir line.
     Within 2 s the chip says "Login not pinned", the task box locks and offers a Copy button. Put the line back: it clears.
  2. Write a STOP the app did not make:  printf 'stopped %s account-pin\n' "\$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" > "$home_phys/STOP"
     The Stage shows one mono line and "Copy resume command", and no Resume button. The task box says to resume in a terminal.
  3. Paste the copied command in Terminal. The stub clears the STOP and the page unlocks.
  4. Press "Stop all runs" in Limits. The Stage shows Resume. Click it: the STOP goes. Press Stop again. Before you
     click Resume, overwrite the STOP file with the command of step 2. Then click Resume: the file must stay.
  5. Send "Fix the chord" and watch it work (about 15 s). Send "Plan the change" for a plan that waits.
  6. Later PRs: the elapsed timer counts, marks appear while the run works, Reduce Motion draws them still, focus holds
     at 1100, 800 and 600 pt, and Command-Return approves from the note field only.

Press Enter here when you are done. The script then checks that the real files did not change.
EOF
}

ancestor_is_claude() {
  pid=$$
  for _ in $(seq 1 40); do
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$pid" ] && [ "$pid" -gt 1 ] || return 1
    case "$(ps -o comm= -p "$pid" 2>/dev/null)" in *claude*) return 0 ;; esac
  done
  return 1
}

case "$mode" in
  setup) setup ;;
  hashes) hashes now ;;
  all)
    ancestor_is_claude && die "a claude process is an ancestor. Run this script from Terminal."
    hashes before | tee "$home_phys/.hashes-before" >/dev/null
    cat "$home_phys/.hashes-before"
    setup
    checklist
    read -r _
    hashes after > "$home_phys/.hashes-after"
    cat "$home_phys/.hashes-after"
    if [ "$(tail -n +2 "$home_phys/.hashes-before")" = "$(tail -n +2 "$home_phys/.hashes-after")" ]; then
      echo "The real files did not change."
    else
      echo "A real file changed during the run. Look at it before you go on." >&2; exit 1
    fi ;;
  *) die "unknown mode '$mode'. Use setup, hashes or all." ;;
esac
