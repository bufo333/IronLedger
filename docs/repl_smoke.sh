#!/bin/sh
# Drive the REPL through a script and grep for landmarks (Stage 12.18):
# the command verbs both frontends share, plus the print views.
#   docs/repl_smoke.sh zig-out/bin/game [store.db]
# With no store path the script uses a private temporary directory. A given
# path must end in .db and, if it exists, be a regular file: it is
# replaced. The REPL runs under a watchdog (SMOKE_TIMEOUT_S, default 300)
# and must exit with status 0.
set -e
exe="$1"; db="${2:-}"
work=$(mktemp -d "${TMPDIR:-/tmp}/iron-ledger-repl-smoke.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [ -z "$db" ]; then
  db="$work/smoke.db"
else
  case "$db" in *.db) ;; *) echo "refusing store path '$db': it must end in .db" >&2; exit 1 ;; esac
  if [ -L "$db" ] || { [ -e "$db" ] && [ ! -f "$db" ]; }; then
    echo "refusing store path '$db': it exists and is not a regular file" >&2; exit 1
  fi
  rm -f "$db"
fi
# run_repl STORE INPUT OUTPUT: a watchdog kills a hung REPL (macOS has no
# `timeout`); the exit status is checked either way. The watchdog's sleep
# is its own child, killed with it, so none outlives the run.
run_repl() {
  "$exe" --repl --store "$1" < "$2" > "$3" 2>&1 &
  repl=$!
  (
    sleep "${SMOKE_TIMEOUT_S:-300}" &
    nap=$!
    trap 'kill "$nap" 2>/dev/null; exit 0' TERM
    wait "$nap" && kill -9 "$repl" 2>/dev/null
  ) &
  watchdog=$!
  status=0
  wait "$repl" || status=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  if [ "$status" -ne 0 ]; then
    echo "REPL exited with status $status (killed after ${SMOKE_TIMEOUT_S:-300}s if 137)"
    tail -40 "$3"
    exit 1
  fi
}
# The opening, through the last hire. A probe run of it alone, in its own
# private store, prints the ids those hires get, which the main run uses.
printf '%s\n' \
  'start LC quartermaster Erik Kalmar' \
  'newco Alpha' \
  'newlance co:61 air Sky Lance' \
  'wing co:61' \
  'raise hq:1 Bravo' \
  'manning co:61' \
  'readiness' \
  'rating' \
  'summary' \
  'who' \
  'who LC' \
  'who skye' \
  'who nosuchkey' \
  'conflicts' \
  'conflicts x' \
  'news' \
  'news 3' \
  'news x' \
  'news 0' \
  'news 3 4' \
  'sellstock hq:1 ammo_lrm 1' \
  'stockpolicy hq:1 ammo_lrm 4 8' \
  'autoadmit off' \
  'hire mekwarrior Grayson Carlyle' \
  'hire vehicle_crew Ace Pilot' \
  'hire tech_mechanic Local Mech' > "$work/opening"
printf '%s\n' 'quit' | cat "$work/opening" - > "$work/probe-input"
run_repl "$work/probe.db" "$work/probe-input" "$work/probe-output"
# hired_id NAME: the id the probe's one `hired #N: NAME (` line gives.
hired_id() {
  ids=$(grep -o "hired #[0-9][0-9]*: $1 (" "$work/probe-output" | cut -d'#' -f2 | cut -d: -f1)
  case "$ids" in
    '' | *[!0-9]*)
      echo "MISSING: one hired id for $1 in the probe run" >&2
      tail -40 "$work/probe-output" >&2
      exit 1 ;;
  esac
  echo "$ids"
}
crew_id=$(hired_id 'Ace Pilot') || exit 1
tech_id=$(hired_id 'Local Mech') || exit 1
cp "$work/opening" "$work/input"
printf '%s\n' \
  'fabricate comp_arm 1' \
  'strip 195' \
  'roe co:61 cautious' \
  'loan 500000' \
  'artillery' \
  'loan 1500000 36' \
  'transfer outfit hq:1 1900000' \
  'day 4 force' \
  'next 1' \
  'next 1 trailing' \
  'offers' \
  'buyarty 1 hq:1' \
  'artillery' \
  'artillery 1' \
  'attacharty 1 co:61' \
  "seat 1 commander $crew_id" \
  'detacharty 1' \
  'seat 1 gunner clear' \
  'artytech 1 1' \
  "artytech 1 $tech_id" \
  'artytech 1 clear' \
  'reloadarty 1 badname' \
  "artytech 1 $tech_id" \
  'reloadarty 1 long_tom' \
  'artytech 1 clear' \
  'repairarty badid' \
  'repairarty 1' \
  'shiparty 1 hq:1' \
  'shiparty 1 co:61' \
  'shiparty 1' \
  'sellarty 1' \
  'found connaught Forward Base' \
  'newco Bravo' \
  'candidates 7' \
  'who 7' \
  'who 99999' \
  'accept 7 61' \
  'day 3 force' \
  'inbox' \
  'resolve 999 1' \
  'battles' \
  'battles 999' \
  'read 999' \
  'help' \
  'load 999' \
  'briefing 999' \
  'confirm 999' \
  'rush 999' \
  'sell 195 4' \
  'xfer hull 195 co:61' \
  'autoadmit maybe' \
  'commit 999 999 break_enemy' \
  'commit 999 999 notanintent' \
  'tempo 7 1 advance' \
  'tempo 999 999 notaposture' \
  'intervene 7 1 emergency_recon' \
  'intervene 999 999 notakind' \
  'mech 195' \
  'mech 999' \
  'artillery' \
  'artillery 999 trailing' \
  'artillery 999' \
  'seat 999 badname 1' \
  'seat 999 commander 1' \
  'day 23 force' \
  'inbox' \
  'resolve 1 3' \
  'log 3' \
  'day 7 force' \
  'recall co:61' \
  'day 28 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'day 30 force' \
  'offers' \
  'candidates 106' \
  'accept 106 61' \
  'day 28 force' \
  'offers' \
  'day 30 force' \
  'day 30 force' \
  'day 5 force' \
  'day 1 force' \
  'battle 106' \
  'battle 106 pursue' \
  'battle 106 reserve' \
  'commit 106 4 secure_objective' \
  'task 106 4 63 reserve' \
  'battle 106 engage' \
  'sell 195' \
  'battle 106 reserve' \
  'battle 106 call recon' \
  'battle 106 call air' \
  'battle 106 call recon' \
  'battle 106' \
  'battle 106 roe hold' \
  'battle 106 on' \
  'battle 106 consolidate' \
  'battle 106 withdraw' \
  'conflicts' \
  'save' \
  'quit' >> "$work/input"
run_repl "$db" "$work/input" "$work/output"
out=$(cat "$work/output")
check() { echo "$out" | grep -q -- "$1" || { echo "MISSING: $1"; echo "$out" | tail -40; exit 1; }; }
# The main run hired the people the probe named.
check "hired #$crew_id: Ace Pilot ("
check "hired #$tech_id: Local Mech ("
check 'no air wing slot'
check 'that HQ has no free company slot'
check 'role .*have  need'
check 'banked XP'
check 'Dragoons rating'
check 'RATING BY YEAR'
check 'done.'
check 'hired #'
# 12G.1: the inbox prints event ids and `resolve` takes one, so an id that
# is not in the queue is refused instead of hitting whatever sits in row 999.
check 'inbox'
check 'no pending decision'
# 12G.4: engagements are kept as records the screens read; an id that is
# not on record is refused rather than printing someone else's battle.
check 'AFTER-ACTION REPORTS\|no engagements on record'
check 'no engagement on record with that id'
# 12G.5: `read` clears the after-action that holds the turn; a bad id is refused.
check 'no engagement on record with that id'
check 'fabricate'
# A campaign id with no campaign row is refused, not loaded blank.
check 'load failed: no saved campaign has that id'
# Battle orders need an engagement in view; an unknown contract is refused.
check 'no engagement on that contract is close enough to give orders for'
check 'no contract has that id'
# A leftover token or a word outside the choices is refused with the usage.
check 'those arguments do not fit the verb — usage: sell <unit>'
check 'those arguments do not fit the verb — usage: xfer unit|person'
check 'those arguments do not fit the verb — usage: autoadmit'
# P4d: commit requires an intent; an unknown intent is refused with the usage.
check 'usage: commit'
# P4f: tempo verb exercises and its refusal path (bad posture string is BadArguments).
check 'usage: tempo'
# P4g: intervene verb exercises and its refusal path (bad kind string is BadArguments).
check 'usage: intervene'
check 'stripped for parts'
check 'drew 500,000 c-bills over 12 months'
check 'under contract:'
check 'readiest co.'
check 'skull'
check 'advanced 3 day'
# `next 1` advances one day to its cap; a trailing token is refused with the usage.
check 'advance limit reached'
check 'those arguments do not fit the verb — usage: next'
# P3c.6: mech <unit id> prints the lifecycle summary; unknown id prints the usage line.
check 'engagements'
check 'usage: mech'
check 'saved campaign'
# P2i: artillery REPL surface — list, bad seat name, unknown formation id, trailing token.
check 'no artillery formations'
check 'usage: seat'
check 'no artillery formation has that id'
check 'usage: artillery'
# P2i artillery arc: nine verbs exercised with funded HQ
check 'Mobile Long Tom'
check 'bought Mobile Long Tom #'
check 'attached to'
check 'seated'
check 'detached to HQ pool'
check 'seat cleared'
check 'tech cleared'
check 'lacks the artillery seat'
check 'usage: reloadarty'
check 'not enough of that part in stock'
check 'usage: repairarty'
check 'refused: the artillery carrier needs'
check 'required home HQ pool'
# Field freight to a company at home is refused with its remedy; the verb
# names both destinations.
check 'that company is home — attach the carrier at its home HQ instead'
check 'usage: shiparty <formation-id> hq:N|co:N'
check '#1 sold'
# P5b.1: a due engagement holds the turn and is fought in phases through
# `battle`: an order not legal at the pause and any other command under the
# battle lock are refused; the AAR names each phase and its order.
check 'an engagement waits on your orders'
check 'battle 106 engage'
check 'refused: that order cannot be given at this point of the battle'
check 'engage: contact fought — the battle pauses for orders'
check 'refused: a battle is being fought'
check 'ROE hold for the next phase — the odds are recomputed'
check 'press on: decisive fought'
check 'the battle is over — after-action #'
check 'AAR\]   contact — engage: margin'
# P5b.2: at the contact pause the reserve is committed and recon called on
# the contract's committed depot raid; air cover without a fighter (or in
# weather that grounds one), recon a second time, and a lever before contact
# are refused; the AAR names each lever.
check 'battle 106 reserve  *commit the reserve'
check 'commit the reserve for the decisive phase — the odds are recomputed'
check 'call emergency recon for the decisive phase — the odds are recomputed'
check 'refused: the intervention gate is not met\|refused: the weather has grounded the fighters'
check 'refused: that intervention has already been applied to this operation'
check 'levers: decisive roll +4 · 1 command capacity spent · the reserve is committed'
check 'AAR\]   contact pause — commit the reserve: decisive roll +2'
check 'AAR\]   contact pause — call emergency recon: 1 capacity, decisive roll +2'
# P5c: on the 1st the garrison arc's contract raises a situation in the
# inbox instead of rolling the monthly deck; `resolve` answers it by id and
# the log names the owner, the answer and its cost.
check '\[1\] situation Alpha'
check '(Black Market Contact) offers crates of munitions'
check '3: Send them away   \[morale -2\]   nothing changes hands (default)'
check '\[situation\] .* (Black Market Contact): chose "Send them away" — morale -2 · nothing changes hands'
# P5d.1a, P5d.1d: `who` lists the leaders, a faction's leader, then its
# heirs, family and officials, then its governors, and a world's governor;
# a 3025 start seats the setting's figures under their own titles beside
# generic governors. An unknown key is refused with the usage.
check 'Coordinator of the Draconis Combine'
check 'Archon of the Lyran Commonwealth  Katrina Steiner  LC '
check 'Archon-Designate  Melissa Steiner  LC '
check 'Governor of '
check 'Steward of Skye'
check 'those arguments do not fit the verb — usage: who'
# `who <contract id>` names the governor of the offer's world and its
# employer's and enemy's leaders; an id no contract has is refused.
check 'world  *#[0-9]*  [A-Z]'
check 'employer  #[0-9]*  [A-Z]'
check 'could not show that: no contract has that id'
# `who <world>` and `who <contract id>` print each personage's relations
# under its row: Skye's governor owes fealty to the Lyran leader, and a
# contract's leader seat counts its governors' fealty.
check '^      liege  Archon of the Lyran Commonwealth  .*  loyalty [0-9]'
check '^      fealty of [0-9]* governor'
# No `who` step says where anyone comes from (docs/p5d-conflict-world-design.md
# §F): the output of each, between its prompt and the next, holds none of
# these words. Input line N is the Nth command, whose output follows the
# Nth prompt.
who_steps=$(grep -n '^who' "$work/input" | cut -d: -f1 | tr '\n' ' ')
awk -v steps="$who_steps" '
  BEGIN { n = split(steps, s, " "); for (i = 1; i <= n; i++) want[s[i]] = 1; c = 0 }
  { line = $0; while (substr(line, 1, 2) == "> ") { c++; line = substr(line, 3) } if (c in want) print line }
' "$work/output" > "$work/who"
[ -s "$work/who" ] || { echo "MISSING: who step output"; exit 1; }
if grep -n -i -w -E 'procedural|generated|generator|authored|author|canon|sarna|project character|provenance|source|fictional|invented|real' "$work/who"; then
  echo "FOUND: an origin word in a who step's output"; exit 1
fi
# P5d.1e, P5d.1f: `conflicts` lists the standing needs with positions
# posted and the discovered conflicts, with the side the outfit holds; a
# trailing token is refused.
check 'Border watch on Menkent  Lyran Commonwealth standing  a standing need  [0-9]* posted'
check 'Border grab on Gienah  Free Worlds League against Lyran Commonwealth  .*you: aggressor'
check 'usage: conflicts'
# P5d.1g: `news` and `news 3` print the newest items heard within reach, on
# day 0 none; a count that is not a positive number, or a second one, is
# refused.
[ "$(echo "$out" | grep -c -- 'no news within reach.')" = 2 ] || { echo "MISSING: news and news 3 on day 0"; echo "$out" | tail -40; exit 1; }
[ "$(echo "$out" | grep -c -- 'usage: news \[count\]')" = 3 ] || { echo "MISSING: three news usage refusals"; echo "$out" | tail -40; exit 1; }
# P5d.1f, P5d.1k: every offer says why it exists, which side it serves, when
# the company must be on station, when it closes and the merc companies known
# on the other side.
check '#106 why Sana Mbeki (Governor of Connaught) covets Gienah and moves to take it from Chen Halloran (Governor of Gienah).  ·  aggressor side  ·  on station d358 (52 days)  ·  closes d338 (32 days)  ·  against no merc company on the other side'
check 'closes the 1st'
# P5d.1f: a position past its close day is refused. Daily play retires an
# offer the day after it closes, so a second campaign in its own private
# store is saved with a raid on its board, that raid's close day is moved
# to yesterday in the store (a state the loader accepts), and the reloaded
# campaign's `accept` of it is refused before any market refresh.
closed_db="$work/closed.db"
printf '%s\n' \
  'start LC quartermaster Erik Kalmar' \
  'newco Alpha' \
  'day 306 force' \
  'save' \
  'quit' > "$work/closed-setup"
run_repl "$closed_db" "$work/closed-setup" "$work/closed-setup-output"
closed_id=$(python3 - "$closed_db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
cid, today = db.execute("SELECT cid, value FROM meta WHERE key = 'day_index'").fetchone()
row = db.execute("SELECT id FROM contract WHERE cid = ? AND is_offer = 1 AND offer_hq = 1 AND close_day IS NOT NULL ORDER BY ord LIMIT 1", (cid,)).fetchone()
if row is None:
    sys.exit("no raid on the board to close")
db.execute("UPDATE contract SET close_day = ? WHERE cid = ? AND is_offer = 1 AND id = ?", (today - 1, cid, row[0]))
db.commit()
print(row[0])
PY
) || { echo "MISSING: a raid on the closed-offer campaign's board"; exit 1; }
printf '%s\n' \
  'load 1' \
  "accept $closed_id 61" \
  'quit' > "$work/closed-input"
run_repl "$closed_db" "$work/closed-input" "$work/closed-output"
out=$(cat "$work/closed-output")
check 'loaded campaign \[1\]'
check 'refused: that position has closed — no company of its board can reach the world in time'
# P5d.1o: an offer an NPC bid filled says who filled it, at what pay and
# why, and is refused. A campaign in its own private store is saved with an
# offer on its board whose side an NPC contract holds for the same station
# day; that offer is marked filled by it on price in the store (a state the
# loader accepts), and the reloaded campaign's `offers` and `accept` show and
# refuse it.
filled_db="$work/filled.db"
printf '%s\n' \
  'start LC quartermaster Erik Kalmar' \
  'newco Alpha' \
  'day 60 force' \
  'save' \
  'quit' > "$work/filled-setup"
run_repl "$filled_db" "$work/filled-setup" "$work/filled-setup-output"
filled_id=$(python3 - "$filled_db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
cid, today = db.execute("SELECT cid, value FROM meta WHERE key = 'day_index'").fetchone()
row = db.execute(
    "SELECT o.id, n.id FROM contract o JOIN contract n ON n.cid = o.cid AND n.is_offer = 0 AND n.conflict_id = o.conflict_id AND n.side = o.side AND n.on_station_by = o.on_station_by"
    " WHERE o.cid = ? AND o.is_offer = 1 AND o.offer_hq = 1 AND n.company IN (SELECT force_id FROM merc_company_force WHERE cid = ?) AND n.arrive_day - n.transit_days <= ?"
    " ORDER BY o.ord LIMIT 1", (cid, cid, today)).fetchone()
if row is None:
    sys.exit("no offer whose side an NPC contract holds")
db.execute("UPDATE contract SET filled_by = ?, fill_cause = 'price' WHERE cid = ? AND is_offer = 1 AND id = ?", (row[1], cid, row[0]))
db.commit()
print(row[0])
PY
) || { echo "MISSING: an offer whose side an NPC contract holds on the filled-offer campaign's board"; exit 1; }
printf '%s\n' \
  'load 1' \
  'offers' \
  "accept $filled_id 61" \
  'quit' > "$work/filled-input"
run_repl "$filled_db" "$work/filled-input" "$work/filled-output"
out=$(cat "$work/filled-output")
check 'loaded campaign \[1\]'
check "#$filled_id why .*  ·  filled by .* at .*/mo — lower price"
check 'refused: that position has been filled by another company'
# P5d.1f: holding one side of a conflict refuses the other side to another
# company. Another campaign in its own private store holds a company on each
# of two HQs and is saved on a day both sides of one conflict are posted, a
# side on each board; the company of the first board takes its side and the
# other company is refused the other.
sides_db="$work/sides.db"
printf '%s\n' \
  'start LC quartermaster Erik Kalmar' \
  'newco Alpha' \
  'found connaught Forward Base' \
  'newco Bravo' \
  'day 320 force' \
  'save' \
  'quit' > "$work/sides-setup"
run_repl "$sides_db" "$work/sides-setup" "$work/sides-setup-output"
sides=$(python3 - "$sides_db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
(cid,) = db.execute("SELECT cid FROM meta WHERE key = 'day_index'").fetchone()
home = dict(db.execute("SELECT supplying_hq, id FROM force WHERE cid = ? AND echelon = 'company' AND id NOT IN (SELECT force_id FROM merc_company_force WHERE cid = ?)", (cid, cid)).fetchall())
offers = db.execute("SELECT id, offer_hq, conflict_id, side FROM contract WHERE cid = ? AND is_offer = 1 AND conflict_id IS NOT NULL ORDER BY ord", (cid,)).fetchall()
for taken in offers:
    for refused in offers:
        if taken[2] == refused[2] and taken[3] != refused[3] and taken[1] != refused[1] and taken[1] in home and refused[1] in home:
            print(taken[0], home[taken[1]], refused[0], home[refused[1]])
            sys.exit(0)
sys.exit("no conflict with a side on each company's board")
PY
) || { echo "MISSING: both sides of a conflict on the two companies' boards"; exit 1; }
set -- $sides
printf '%s\n' \
  'load 1' \
  "accept $1 $2" \
  "accept $3 $4" \
  'quit' > "$work/sides-input"
run_repl "$sides_db" "$work/sides-input" "$work/sides-output"
out=$(cat "$work/sides-output")
check 'under contract:'
check 'refused: the outfit already holds a position on the other side of that conflict'
echo "REPL SMOKE OK"
