# Roadmap — staged build-out

Each stage ends with: `zig build test` green, a runnable CLI demo of the new
capability, and updated docs. Stages are ordered so something is *playable*
early (a single company on a garrison contract) and the extensions (multi-
company, HQ network) land on a proven core.

Open work (the unshipped ☐/◐ items below and the code-quality deliverables)
is tracked, in order, in `TODO.md`; this file keeps the design of each stage.

## Stage 0 — Scaffolding ✅
Project skeleton, module layout, typed IDs, money/date/RNG primitives,
architecture docs, SQLite schema draft.

## Stage 1 — Time & state core ✅
`GameState`, campaign clock, the daily tick pipeline (empty phases), command
tagged-union + dispatcher, event queue, deterministic RNG streams,
golden-master test harness (seed + commands → state hash), CLI REPL
(`zig build run -- --repl`).

## Stage 2 — Personnel & payroll ✅
Person entity, skills/XP/experience levels, roles, CamOps salary table,
hiring/firing/recruiting commands, name+person generators (AtB 2d6
experience rolls), XP progression machinery (`spendXpToImprove`, doubling
costs — the Stage 8 training system gates it by HQ), monthly service XP,
per-category P&L summaries (`finance.summarize`). Demo: generate 30 people,
run 3 months, print P&L.

## Stage 3 — Units, forces & company generation ✅
Chassis catalog (curated 3025 set in `data/chassis.zon`, comptime-imported),
Unit instantiation with structure + loadout part slots, TO&E tree in
GameState (company→lances, crew assignment kept consistent across unit/
force/person), the **AtB-style company generator** (`new_company` command:
3 line lances via RAT weight-class rolls + a Recon Lance of ≤40t scouts,
plus an attached **Omega Company** support echelon — salvage, MASH w/
medics, logistics, and security lances — and the tech/mechanic/medical/
admin tail), hull upkeep billed monthly, and player identity (rename
outfit/force, emblem bytes). Demo: `newco` in the REPL stands up the full
starter force.

## Stage 4 — Contracts, finances & the starter ring ✅
**Character creation** (`create_commander`): origin faction places the
starter regional HQ on a weighted-random world in the commander's space;
profession grants one 2% edge (quartermaster/paymaster/chief_engineer/
line_officer — freight, payroll, repair, fatigue recovery). Minimal star
map (`data/planets.zon`, 27 worlds, all five houses), influence-ring
contract market with beachhead premiums & hardship pay, offers priced off
average operating cost per combat company × market margin × employer/reputation
multipliers, contract lifecycle (accept → transit → active → completed,
monthly payments net of the 25% advance, transit freight with employer
transport share), reputation gain on completion, loans with monthly
service. Demo: garrison contract run to profit; REPL: `start`, `offers`,
`accept`, `loan`, `hqs`. (Deferred to Stage 7: battle-loss comp, score-based
completion outcomes.)

## Stage 5 — Maintenance, parts & acquisition ✅
Part catalog (`data/parts.zon`, every loadout key resolves — tested),
weekly maintenance checks (tech pool coverage, TN from quality + deployment,
quality drift both ways, snake-eyes part breakage), weekly repair pass with
the field-vs-depot split (destroyed parts consume spares; structural work
only at home with a capable mek bay), acquisition orders (logistics-admin
roll vs. rarity, industry-eased, delivery ETAs; **structural-parts
guarantee** at 1.5×/7 days), site-market board at the HQ (rarity-rolled unit
& part listings, `shop`/`buy`), cold storage (`mothball`/`reactivate`,
20% upkeep, quality-scaled wake-up time), supply consumption on deployment
(provisions per head + ammo, local prices beyond the ring), and offers now
priced off true ops cost incl. maintenance. Attrition on garrison duty is
real: quality slides on long deployments unless your techs are better than
your contracts are long. Chief-engineer 2% now live on all repair costs.

## Stage 6 — Contract events & decisions ✅
**Turn-based restructure**: time moves only via end-turn; nothing blocks an
advance. Decision events land in the **inbox** with a 7-day deadline and a
cautious default that applies automatically (and is logged) if unanswered.
Per-contract-class event decks (garrison: pirate raids, disease, civil
disturbance, supply failures, caches, off-contract requests; combat:
betrayal, interdiction, heavy fighting, intel, salvage, militia offers)
rolled monthly per active contract; typed effects (cash, reputation, morale,
fatigue, XP, contract score, unit damage, parts windfalls) applied to real
state; campaign log. REPL: `inbox`, `resolve`, `log`. Garrison gameplay is
now complete.

## Stage 7 — Battle autoresolution ✅
`sim/battle.zig`: combat-class contracts schedule engagements (~2/month);
each resolves from campaign state — per-lance element power (BV × crew
skill × condition × quality) with campaign modifiers (spares on hand,
beachhead provisions strain, fatigue, morale, recon lance, and the support
echelon: MASH turns KIA rolls survivable, mess softens post-defeat morale,
security takes ransom-worthy prisoners, salvage lance strips 25% more).
Opposed 2d6 + power-ratio bonus → outcome bands; damage lands on armor and
real part slots (feeding Stage 5 repair), pilots wound/die, **salvage only
if you held the field**, battle-loss comp per terms, XP to engaged pilots,
and score accumulates into completion outcomes (reputation scales with
score; ≤ −5 fails the contract outright). Two-line AARs in the campaign log
name the causes. Demo: beachhead objective raid vs. house regulars.

## Stage 8 — Medical, morale, training & rotation ✅
`sim/medical.zig`: wounds triaged and healed on doctor/facility timelines
(1 doctor per 25 patients; MASH speeds field recovery, the home hospital
beats both; understaffed infirmaries run 1.5× slower). The **rotation
loop** (ARCH §9.7): completed tours bank fatigue scaled by length, battles
fought and casualties — compounding per contract since last rotation;
fatigue decays only at home (mess-boosted, line-officer +2% live), morale
grinds down in the field past fatigue 60 and drifts up with rest; a rested
undeployed company resets its rotation debt (logged). Skill training:
`train` command gated on a regional/brigade HQ training ground and
non-deployment, validated up front, 30-day programs completing via the tick
(XP spent on completion). Per-company **readiness report** (`readiness`)
beside the P&L. (Deferred: per-location injuries — schema is ready.)

Stage 9 is split into 9A–9E after the pre-Stage-9 oversight audit
(2026-09-03): drillable logs, decentralized treasuries, physical supply
depth, HQ operations queues, network/TO&E tools, and formal contract
control. Together they are the game's thesis stages.

## Stage 9A — Treasuries, ledgers & the structured log ✅
Structured log entries (`LogEntry{day, category, company, hq, contract,
text}`) replacing the flat strings — filterable in the REPL (`log battles`,
`log company 1`, ...). Decentralized treasuries: `Hq.funds` + live
`force.local_funds`; spending resolves by location (field purchases draw
company local funds — the "treasury cannot teleport" rule enforced; HQ
construction/markets draw HQ funds). `Transaction.hq` tag; per-company AND
per-HQ P&L (`pnl <entity>`) and browsable ledgers (`ledger <entity>`).
Money movement: `transfer` command creating couriered transfers with
map-distance ETAs (min 3 days), arrival events; **standing policies**
(`policy <entity> topup <floor> <cap>`) executed automatically on payday
through the same delayed couriers.

## Stage 9B — Supplies & munitions ✅
Per-munition ammo as family pools (`ammo_ac5/ac20/lrm/srm/mg` stock items;
energy weapons need none) plus `provisions`/`medical_supplies`; stocks held
per site (each HQ, each deployed company). Consumption: provisions daily by
headcount, medical per wound, **ammo expended per battle by engaged weapon
slots** — itemized in AARs; an empty family pool silences that weapon
family in the power model. Resupply: `order` extended to munitions &
supplies, destination-aware, with delivery log/inbox events; contract
`overhead_pct` becomes monthly employer supply deliveries (with events).
**Physical storage**: every item has `pallet_tons`; HQ capacity =
f(warehouse level) — the reason to expand warehouses; deployed field stock
capped by the logistics lance's truck tonnage; overflowing orders refused
with the shortfall named; shipment tonnage consumes route throughput.
Reports: `supplies` (per-site stocks, tons used/capacity, burn, days left),
`demand` (parts needed from damage: on hand / on order / shortfall).

## Stage 9C — HQ operations: bays, construction queues, components ✅
(Also: the back office made real — starter HQ staff recruited and posted;
command admins shorten paperwork, logistics admins work acquisition rolls
and shave lead times, transport admins cut freight, HR staff + hiring hall
improve recruit rolls, training length, and home morale.) Mek bay occupancy (level × 2 slots): depot repairs, reactivations,
fabrication (and later refits) become queued jobs holding a bay for a day
range; `bays <hq>` view. Construction queues: `build`/`upgrade` commands →
paperwork (admin-scaled `paperworkDays`) then construction, paid from HQ
funds, permanently raising `staffRequired`; `projects <hq>` view.
**Structural components** replace generic structure: `comp_arm/leg/torso/
head/ct`, matched to slot locations — bought (market, rarity-gated,
cheaper) or fabricated (regional-HQ guarantee, ×1.5, occupies a bay).

## Stage 9C.2 — Assignments, tech time, medbay & the end-turn checklist ✅
(Added 2026-09-03 from the personnel audit; precedes 9D because transfers
need real assignments underneath.)
- **Crew & tech slots per unit**, MekHQ-style: a mek needs a pilot AND an
  assigned mek tech; a vehicle a driver AND a mechanic; an aerofighter a
  pilot AND an aero tech; infantry a leader; MASH/cargo trucks a driver and
  a mechanic. **No assigned tech → no maintenance roll, no repairs, no
  reloads** for that hull; no pilot → it doesn't fight. Company generation
  fills slots; `assign`/`unassign`/`assign auto` manage them afterward.
- **Tech time is a budget**: each tech has weekly hours; every assigned
  hull costs maintenance hours by weight class (astech teams multiply a
  tech's throughput; short teams halve it); field repairs and armor
  patching cost additional hours, and reloading needs an assigned tech but
  no hours; bay jobs draw on the HQ's techs. Work the week's hours cannot
  cover waits for the next weekly pass, and missed maintenance rolls with
  the uncovered penalty. Techs pulled for training or wounded leave their hulls uncovered
  until swapped.
- **Roster reviews**: `roster co:<id>` lists every hull with pilot/tech and
  every open slot; `roster hq:<id>` lists posted staff vs. required and the
  unassigned pool; hire/fire/train/leave/assign from the same view.
- **Hiring halls**: candidates appear weekly at each HQ (count/quality by
  hiring-hall level + HR staff), with asking bonuses; `hire <candidate>`
  replaces instant recruiting (kept as a debug command).
- **Tech injuries**: weekly maintenance and large repairs (depot/bay jobs)
  roll for accidents; severity scales with job size. A wounded tech is
  swapped for a free one automatically (logged, surfaced in the checklist).
- **Medbay**: beds = hospital level × 10 (+4 per MASH truck in the field);
  `medbay` lists patients, days remaining, doctor and bed coverage; over
  capacity, low-priority patients' timers pause — `triage <person> high`
  puts someone at the front. `leave <person> <days>` sends the healthy but
  exhausted to R&R (double fatigue decay, unavailable).
- **End-turn checklist**: `day` first runs `turnWarnings` — unanswered
  decisions near deadline, hulls with open pilot/tech slots, understaffed
  HQs, hungry or dry companies, overdrawn treasuries, idle bays with demand,
  untriaged wounded — and refuses to advance until acknowledged (`day
  force`). The TUI will render the same list as a modal.

## Stage 9C.3 — Market dynamics & damaged hulls ✅
(Added 2026-09-03.)
- **Hiring halls churn daily**: each turn rolls arrivals and departures on
  every board (people move fast — days, not weeks); the weekly refresh
  becomes a daily trickle with a 2d6 "who walked in / who left" roll scaled
  by hiring-hall level and HR staff.
- **Hull listings persist**: meks, aerofighters, and dropships stay on a
  system's board until bought or until they age out (2–4 months, rolled at
  listing), then vanish — other buyers exist — and new hulls arrive on the
  monthly refresh. Listings carry `listed_day`/`expires_day` (schema has
  them); refresh no longer wipes the board.
- **Staples vs. rare slots**: weapons, armor, and every munition family are
  always on the board (staples, priced by industry); a few **rare slots**
  per board roll for uncommon/rare items — structural components (legs,
  heads, torsos), heavy weapons, jump jets, engines. No guarantee they're
  there when needed: the fallback is fabrication at a regional HQ (more
  cost, bay time) before the bay can install.
- **Condition-priced hulls**: a listed mek carries a rolled condition —
  armor %, quality grade, damaged/destroyed slots, missing structural
  components — and its price reflects loadout value and condition: a
  brand-new fully loaded hull at a premium, a burned-out wreck missing a
  leg and its weapons for a fraction. Buying a wreck creates the unit in
  that state; the player repairs it with parts on hand, fabricates missing
  components, and buys weapons/heat sinks/jump jets/engine parts to bring
  it to a working hull — through the normal repair/bay pipeline.

## Stage 9D — Multi-company, the network & TO&E tools ✅
`assign <company> <hq>` (supplying_hq live; capacity slots enforced via
`hq.capacity()`); supply-line routes live (Hop/route math from
`logistics.zig`: multi-hop via intermediary HQs, tons/week throughput);
founding HQs — beachhead → field HQ → regional upgrade via 9C projects;
second regional HQ playable end-to-end; `transfer_unit`/`transfer_person`
between forces (instant when co-located at home, shipment with ETA
otherwise); dropship/jumpship ownership vs. charter.

## Stage 9E — Contract objectives, lifecycle control & breach ✅
Victory model: duration objectives (garrison-class) vs. enemy-attrition
objectives (combat-class) with `enemy_pool_bv` rolled at acceptance and
depleted across battles; **victory points** from score + pool destruction;
attrition contracts complete early when the pool breaks. Commands:
`complete` (close out when objectives met), `recall` (early return →
breach), redeploy (`accept` from the field, transit from current system).
**Combat-ineffectiveness**: fieldable BV under 50% of committed force opens
a grace window to buy local replacements with company local funds; expired
unfilled → contract failed with the **full breach clause**: pro-rated
advance clawback, forfeit remaining payments, reputation −2, and employer-
faction cooling (~12 months of worse offers from them).

## Stage 10 — MekLab & refits (rules-aware) ✅
Built: `domain/meklab.zig` (engine table, fixed mass, per-location crits with
implicit jump jets/heat sinks, validator naming the rule, CamOps class
A–D, tech hours), chassis/parts construction facts in the data files (every
canonical design validates legal), refit plans as staged edits →
`refit_commit` (legal fit, class ≤ bay ceiling, parts on the shelf, hull at
home) → bay job → mounts change and removed parts return to stock;
persisted; REPL `lab`/`refit`. The remaining original-spec depth is Product
completion P3: data-driven per-location crit capacity and location rules, and
persistent custom variants (loadout only). For context, the complete original
target is:
- **Chassis data grows** (`data/chassis.zon`): engine rating & weight, gyro,
  cockpit, internal structure weight, heat sinks (min 10, engine-integral
  count), jump jets, armor tonnage; and **per-location crit slots** (head 6,
  center torso 12, side torsos 12, arms 12 less actuators, legs 6 less
  actuators) with fixed occupants. **Free tonnage** and **free crits per
  location** derive from that — the "how much it can hold and where".
- **Parts data grows** (`data/parts.zon`): every mountable item gets
  tonnage, crit slots, mount type (energy / ballistic / missile /
  equipment), heat, and a location rule (jump jets torso/legs, ammo
  anywhere, CASE side torso, etc.).
- **Validation**: a target loadout is legal iff total weight ≤ tonnage,
  each location's crits ≤ capacity, heat sinks ≥ 10, ammo present for
  every ammo weapon, and location rules hold. Illegal fits are refused
  with the violated rule named. Multi-crit weapons may split across
  adjacent locations only where the rules allow.
- **Refits**: loadout diff → parts to remove/install, tech hours, and the
  CamOps refit class (A–D) from what moved; facility ceiling
  (`refitClassCeiling`) gates it; the job occupies a 9C bay; custom
  variants are saved to the campaign (`custom_chassis`) and appear as
  buildable/orderable designs thereafter. Damaged hulls bought off the
  market (9C.3) are completed through the same screen: what's missing,
  what's on hand, what to fabricate or buy.

## Stage 11 — SQLite persistence ✅
`src/persist/`: hand-bound SQLite (system library, no translate-c), and a
**save store** holding many campaigns in one file — every table keyed by
campaign id, a `campaign` registry (name, commander, date, save sequence),
`save`/`load`/`delete`/`list`. Full GameState mapping (people & skills,
units & slots, forces & orderings, stocks at every site, HQs/facilities/
projects, contracts & offers, ledger, loans, couriers, policies, bay jobs,
candidates, links, transfers, faction cooling, listings, orders, the
structured log, pending decisions rebuilt from their decks, RNG streams).
Golden test: save → load → identical hash, and both worlds evolve
identically afterwards. REPL: `save`, `campaigns`, `load <id>`,
`delete <id>`, `new`; `--store <path>` (default `campaigns.db`).
(Deferred: schema migrations — `schema_version` is recorded per campaign.)

## Stage 12 — TUI frontend ✅
`docs/tui.md` (architecture) and `docs/tui-mockup.html` (200×50 mockups,
generated by `docs/tui_mockup_gen.py`) came first. Built so far
(`zig build run -- --tui`):
- ✅ 12.1 `sim/queries.zig` — display-ready views shared by CLI and TUI.
- ✅ 12.2 terminal layer (`tui/term.zig`: raw mode, alt screen, keys,
  resize) + cell buffer and panes (`tui/screen.zig`), semantic styles.
- ✅ 12.3 lobby: players table (schema v2), Welcome, four-step wizard
  (commander → outfit & preset emblem → generated company → review),
  typed-name delete, quit-to-welcome with save/discard.
- ✅ 12.4 Desk (checklist/inbox/companies/log/HQs), Contracts (board with
  accept, active with complete/recall, contract log), Ledger (treasuries,
  P&L two periods, transactions), end-turn modal, decision modal, `:`
  command line running the CLI verbs.
- ✅ 12.5 (first cut) Forces (TO&E tree, hull detail, unassigned pool),
  Supply (sites), HQ (facilities, projects, back office, bays, hall).
- ✅ 12.6 Map screen (star map from `data/planets.zon`, influence rings and
  beachhead bands, offers and companies pinned, world/reach panes, found
  HQ here) and Lab screen (budget, crits, mounts with remove/install/clear/
  commit, rules verdict); hiring hall pane with a role filter (`f`/`F`,
  CLI `hall [filter]`).
- ✅ 12.7 emblem: PNG decoder (`tui/png.zig`), picture import in the
  wizard from `.`, `logos/`, `docs/logos/` (stored with the campaign as
  the force's emblem blob), half-block truecolour/256-colour rendering,
  kitty graphics protocol probe + transmit-once/place-per-frame (Ghostty,
  kitty, WezTerm, Konsole); Desk pane, review, wizard preview and the
  tab-bar corner mark. ✅ iTerm2 inline images and the cell editor
  (12.14); ✅ back-office sizing in the wizard (the pane takes the bottom
  band on narrow terminals so +/- are never blind; the review step sums
  the headcount and payroll).
- ✅ 12.8 Personnel screen (F9): everyone on the payroll with status,
  assignment and location, role-group filter, full record (skills with
  XP costs, training, leave, pay), open-seat picker, train / post /
  transfer / leave / fire; in-game emblem change (`e` on the Desk or
  `:emblem`: presets or a PNG from the logo dirs, applied to every
  company and saved with the campaign).
- ✅ 12.9 command-line Tab completion (verbs, then sites, facilities,
  roles, skills, parts, worlds); size tiers with 80×24 degradation
  (side panes drop below 120 columns; hull and record open as modals;
  compact status strip); `--ascii` glyph fallback; wizard back-office
  sizing (hire/release admins per desk with payroll and treasury shown).
- ✅ 12.10 Money and medbay in the player's hands: wounded only heal once
  admitted (`admit`; a blocking checklist item); loans at 12%/yr simple
  interest with a credit line (half of liquidation value + a floor) and
  early repayment (`repay`); liquidation — `sell` hulls (half value ×
  condition), `sellhq` (40% of build cost), `disband` a company; a
  negative outfit treasury holds the turn (Error.Insolvent) and going past
  every loan and sale is bankruptcy = game over (persisted). F10 Market
  screen: site boards (buy hulls/parts/ammo), order catalog, fabrication
  of `comp_*` parts, and a demand pane that orders the shortfall from
  damaged slots. Personnel header row pinned. Store schema v3.
- ✅ 12.11 Tuning and texture from play: maintenance accidents cut to
  ≈0.5% per hull-week (snake-eyes and a second roll); pilot wounds on hard
  hits (8+ then 2d6 ≥ 8, 11+ always, MASH softens both); a weekly event
  deck per active contract (night raid, smuggler, inspection, festival,
  exercise, press, ambush warning, weather, cache, prisoner exchange,
  field promotion) on top of the monthly one; lance roles (`set_role`,
  Forces `o`): defense +10% on garrison work, scouting = recon, training
  held out of battle and drilling for XP at home; salvage capacity from
  SVT-1 trucks shown on the contract screen; `depot` command.
- ✅ 12.12 The game has a name — **IRON LEDGER** — and a title screen
  (`tui/splash.zig`: block-letter name, tagline, an ASCII BattleMech; five
  seconds or any key; `--no-splash`). Soundtrack (`tui/music.zig`): the
  tracks in `data/music/` play in a loop through the system player
  (`afplay` on macOS; `mpv`/`ffplay`/`aplay` elsewhere) as a child process;
  `M` toggles, `s` on the welcome screen opens Settings (music on/off,
  volume, next track; persisted in the store's `setting` table);
  `--no-music`.
- ✅ 12.13 Less busywork (play feedback, 2026-09-04): **keep-stocked
  lines** per HQ and part (`set_stock_policy` / `:stockpolicy hq:N part
  min [target]`, `K` on a Supply HQ row or a Market catalogue row) —
  checked daily, under min → order (components: fabricate when the HQ has
  a bay) up to target, one order in flight, a failed sourcing roll waits a
  week; listed under the HQ's stock and in the Ledger. **Auto-admit**
  (`set_auto_admit`, Settings `a`, `:autoadmit on|off`): the medbay admits
  casualties each morning and the untreated-wounded warning no longer
  blocks the turn. **Damage at a glance**: TO&E rows carry `struct
  lt,ra` (depot work, red) and `gear N` (field work, amber); the cursor on
  a company or lance shows a DAMAGE pane — every damaged hull, which
  component each location needs, and a need / at home / coming / short
  table for the home warehouse, with `b` fabricating the shortest line so
  the depot can start the day the company lands. Ammo expenditure halved
  (`battle.mounts_per_ammo_ton` 3 → 6; resupply sizing follows).
  **Selling stock** (`sell_stock` / `:sellstock hq:N part qty`, `$` on a
  Supply HQ row): resale at `market.stock_resale_bp` (components
  `component_resale_bp`) into the HQ treasury, refused under a
  keep-stocked minimum; warehouse stock now counts in liquidation value.
  **Contract history** (`queries.contractHistory`): a HISTORY pane on
  F4 lists every completed, breached or failed contract with employer,
  world, outcome, days served, VP and pay received; the contract log
  follows the cursor there too. The Map marks worked worlds (`=`) and the
  world detail says an HQ can be founded there.
  **Clearing policies**: `set_policy` with a zero floor or cap removes
  the line (Ledger `x` clears the selected treasury's cash policy, or a
  company's resupply policy); keep-stocked lines moved off the Ledger to
  a KEEP STOCKED pane on the Market (Enter edits, `x` removes).
  **Map zoom**: `+`/`-` step the star map ×1 (fit all) → ×2 → ×4 → ×8,
  centred on the cursor world so panning is moving the cursor; the legend
  counts worlds off screen.
  **Field plan** (`sim/field_supply.zig`, play feedback: "companies
  always out of supplies or ammo"): one plan per deployed company sizes
  every line — provisions from headcount × (transit + safety days, +14
  to top up), medical, armor from hull count, each munition family from
  its mounts × battles fought during the transit — with truck shares
  (ammo 40%, armor 10%, medical 5%, provisions the rest) so ammo cannot
  crowd the food out. The load-out at acceptance and the resupply policy
  both follow it; a line ships when on hand + inbound < floor, at most
  once a week per line; `supplypolicy co:N days [max_tons] [battles]`
  (0 days removes). The Supply stock table shows the plan; a 150-day
  regression on a 24-day line stays fed and armed.
  `trim_stock` / Supply `R` / `:trim co:N` returns anything over a
  line's target — and consumables the plan has no line for — to the home
  HQ on the empty convoys (free, map transit); weapon/equipment spares stay.
  **Raising a company by hand** (play feedback: "it should not just
  autogen a full company out of thin air"): `raise_company` makes an
  empty skeleton at an HQ with a free slot (the HQ's lance cap in line
  lances, an empty Omega Company); the Forces `+` wizard fills it —
  `queries.raiseCandidates` merges the unassigned pool, mothballed hulls
  and mek listings from every board (condition, ≈repair bill, delivery
  days; pass hides a listing), `buy_hull_for` buys into a lance (on hand
  at the home board, otherwise a unit transfer over the map transit),
  the support train buys staple trucks/rigs/ambulances/platoons (SEC-PLT
  joined the staple lines), and `queries.manning` lists have/need/open
  per role at the starter generator's ratios with `crew_company` hiring
  from the halls on request. Short boards leave lances open. The starter
  company at campaign creation still uses `company_gen`.
  **Support train in reserve**: event wear (`damage_random_units`) lands
  only on line-lance hulls; a new `damage_convoy_units` effect hits the
  support vehicles, used when a warned convoy ambush is ignored.
- ✅ 12.15 Air companies and transports (doc-vs-code audit, 2026-09-04:
  the capacity math existed, nothing used it). Five TRO:3025 aerofighters
  and six DropShips/JumpShips in `data/chassis.zon` (bays, collars, cargo);
  `raise_air_company` (Forces `w`, `:wing co:N`) stands up an Air Wing in
  the home HQ's air slot (spaceport ≥ 3), `new_lance` takes a kind
  (`:newlance co:N [air|mash|mess|salvage|security|transport] <name>`):
  air lances under the wing (max 3), support lances gated by
  `Hq.supportLanceAllowed` and the new `support_lances` cap (four staples,
  +1 mess hall ≥ 2, +1 hospital or warehouse ≥ 3). Hull kinds are enforced
  (fighters in air lances, meks in line lances, ships in berths). Ships
  are bought off the transport slot on spaceport ≥ 2 boards (fighter /
  dropship ≥ 3 / jumpship ≥ 4 + comms 3, at `market.transport_price_bp`)
  into a berth (`Unit.berth_hq`, `dropship_berths`/`jumpship_berths`
  enforced); crewed by a `dropship_crew`/`jumpship_crew` from the halls.
  A crewed berthed dropship lifts the company at acceptance
  (`commands.planLift`): the carried share pays half the charter (collar
  only), none with an owned jumpship (`logistics.transitFreightBp`); the
  ships sail with the company and return to their berths with it. Level-3
  supply links require a crewed jumpship at one end, cost no monthly
  upkeep and cut hop freight. Battle air cover needs a ready, piloted
  fighter. HQ screen shows berths and air/support capacity. Store v6.
- ✅ 12.16 Per-location injuries and the readiness screen (the Stage 8
  deferral). `person.Injury` is real: `medical.inflict` rolls a location
  (2d6, MekHQ `InjuryUtil` collapsed: head and internal on the extremes,
  limbs in the middle; bay accidents never hit the head) and a severity —
  battle hits 8–9 light, 10–11 serious, 12 crippling; tech accidents from
  the job size — and a crippling head/internal wound is permanent on 2d6 ≤
  4. Triage gives every open injury its own closing day (serious ×1.5,
  crippling ×2); the person returns when the last closes; permanent
  injuries stay on the record and cost a skill point in the cockpit
  (`permanentPenalty`, applied in battle). Wounds without a record (older
  saves, event effects) get one at triage. **Readiness** is a query
  (`queries.readiness`/`readinessLines`: heads, fatigue, morale, wounded,
  permanent, training, banked XP, hulls, depot, quality, rotation): CLI
  `readiness`, Forces `r` swaps the DAMAGE pane for READINESS on a company
  row, `:readiness` opens every company as a modal; the person record
  lists injuries. Store v7 (`injury` table).
- ✅ 12.17 Data debt paid. `data/tables/` is real: **`tuning.zon`** (typed
  against `domain/tuning.zig` `Tuning` at comptime — a misspelled knob is a
  build error) holds every balance number the sim reads: HQ influence,
  paperwork, upgrade costs, warehouse tons, upkeep, founding funds;
  logistics jump/recharge/burn days, hop multipliers, throughput, local
  purchase valve, collar charter, freight per LY; network capacity, upkeep,
  link cost; market band, slots, fabrication, resale, transport pricing,
  staple pricing, beachhead/cooling pay, margin, hall roll, procurement
  markup, rarity targets; medical training/heal/beds/permanent target;
  person hours, XP cost base, fatigue; hull carry costs, cold storage,
  reactivation, sale, truck tons; battle cadence, ammo per ton (one source
  now — the `field_supply` duplicate is gone), silence penalty, defense
  bonus, salvage haul; field-supply shares; loan rate, credit line,
  hardship, field markup; bay slots, depot and build days, tier upgrade,
  refit labor; grace/cooling/decision windows; starter stock; commander
  edge. Formulas stayed where they were; a golden-hash test (seed 5, 60
  days) proved the move behaviour-neutral and was then dropped.
  **`meklab.zon`**: the full TechManual Master Engine Table (rating 10–400
  by 5, no more interpolation) and Internal Structure Table (20–100 t);
  the lab now refuses armor over twice the structure (`maxArmorPoints`).
  **`names.zon`**: the name tables left `person_gen.zig`. **Schema
  migrations**: `store.zig` carries a `migrations` list (v2…v6, column-
  guarded), stamps the store's `schema_version` setting, refuses a store
  or save newer than the game, and `upgradeCampaign` fixes data on load
  (v7: wounded people without an injury record get one). A v5 fixture test
  opens, migrates, loads and backfills.
- ✅ 12.18 CLI parity. One parser for both frontends: `src/sim/cli.zig`
  (`parseCommand`, `verbs`, `usage`, `errorText`, `parseSite`), moved out
  of the TUI and taught the REPL's forms (`start`, `hire <role> <first>
  <last>`, `accept <offer#> <N|co:N>`, `loan <amount> [months]`,
  `fabricate [hq:N] <comp> [qty]` defaulting to the outfit's seat, `leave
  <person> [days]`). The REPL's thirty inline command branches became one
  tail through the parser plus `printResult`; it gained every stage
  12.10–12.13 verb (`raise`, `crew`, `sell`, `sellhq`, `disband`, `repay`,
  `admit`, `trim`, `supplypolicy`, `stockpolicy`, `sellstock`,
  `autoadmit`, `role`, `move`, `depot`, `newlance` kinds, `wing`) and
  `manning co:N`; `help` prints every verb with its usage; inbox options
  are numbered from 1 like the TUI. A table test asserts every listed verb
  has a parser branch. `docs/repl_smoke.sh` scripts the REPL end to end;
  the TUI smoke exercises the shared verbs too.
- ✅ 12.19 Play-tuning pass, first cut. A hands-off scripted year through
  the REPL (a 12-mek company on a 9-month beachhead security contract, no
  player input) exposed defaults, not formulas: the company starved for
  310 days with no resupply policy and no local funds, morale fell to 5,
  and the HQ treasury went negative on depot repairs with nothing topping
  it up. Defaults now set at acceptance unless the player already did
  (`deploymentDefaults`): a resupply policy on the field plan
  (`default_min_days`), 10% of the advance handed over as local operating
  funds (`field_float_bp`), and a standing top-up (`field_policy_floor`/
  `cap`); at campaign creation the starter HQ gets a top-up policy and a
  keep-stocked provisions line. All clearable with a zero. The same year
  now runs hungry 11 days in total, morale 36–50, contract months net
  +120k to +620k, and the HQ holds its float. A quiet six-month garrison
  had 8 of 32 hulls waiting on the depot: maintenance snake-eyes picked
  any slot and half a mek's slots are structure — neglect now breaks gear
  only (structure is battle damage), and that garrison ends at 0 depot. A
  raid closed at −8 VP still "raised" reputation: a tour in the red now
  earns none (−25 VP costs one).
- ✅ 12.20 Hangar and turnover. **The hangar as a portfolio** (GAMEPLAY
  "ranks meks by what they cost against what they contribute"):
  `queries.hangar` scores every hull by monthly bill per point of
  contribution (chassis BV × condition, zero without a fit pilot or in cold
  storage, transports and the support train count as one) and lists the
  worst value first with the reason (no pilot, depot, wreck, cold storage);
  CLI `units`, Forces view `[ ]` "hangar: cost vs contribution".
  **Turnover** (AtB retirement/defection, abstracted): on payday everyone
  with a year on the books who is restless — morale under 30 or fatigue
  over 70 — rolls 2d6 against a target that climbs per complaint; a miss
  is notice handed in (five years' service retires instead), seats are
  vacated and the checklist shows the hole. The checklist warns who is
  restless beforehand as a Desk/People advisory without prompting an end
  turn. Knobs in `tuning.person`.
- ✅ 12.21 Faction standing. `GameState.faction_standing` (−100…100 per
  house, persisted in `faction_standing`, store v8): a completed tour
  earns the employer +5 (+VP/10, +2 on a beachhead) and costs the house
  you fought −3; a breach costs the employer −20 on top of cooling; it
  drifts one point toward neutral each payday. Effects: offer pay ×(1 ±
  25 bp per point), and a house at −40 or below shuns you (half its
  offers, like cooling). Shown under HISTORY on the Contracts screen and
  by CLI `contracts`, logged as `[standing]` lines. Knobs in
  `tuning.contract`.
- ✅ 12.22 Events on the standing hook. Two new `Effect`s —
  `employer_standing` and `field_stock` (munitions landed in the trucks,
  capped by their room) — and two decisions: **black-market contact**
  (combat weekly deck): buy a load of LRM/SRM reloads off the books for
  local funds at −2 employer standing and −1 reputation, tip off the
  provost for +3, or decline; **salvage dispute** (combat monthly deck):
  hand the disputed hulls over (−100k, +3), split (−50k, +1), or stand on
  the contract (−4, score −1). Decision tags show the standing swing.
- ✅ 12.23 Detailed AARs and physical salvage (play feedback, 2026-09-04).
  Every engagement logs one line per hit — hull, armor before→after, the
  slot damaged or destroyed, DESTROYED, and the crew result with the wound
  (`Dana Petrov wounded (serious torso)`, KIA) — plus expenditure per
  munition family *and what is left in the trucks*, and an itemized
  salvage line. **Salvage is things, not money**: your share of the BV
  hauled off a held field (`salvage_bv_per_truck`, salvage-lance bonus)
  becomes wrecks first — an enemy hull off the RAT that fits the claim,
  created shot-up with guns destroyed and a limb or torso missing, shipped
  to the home HQ pool with the map transit (`unit_transfers` to `.none`)
  to strip, rebuild through the depot, or sell — then structural
  components, weapons and armor tons crated home. No salvage cash is
  posted any more. `log contract:<id>` (CLI) and the HISTORY pane's log
  follow give every past contract's AARs.
- ✅ 12.24 Meaningful events (play feedback: "too many festivals and
  meaningless events"). Same number of events, different split. **The
  inbox rule**: an event is a dice roll logged with its 2d6 and its
  result ("(2d6 = 11) A quiet week spent on live-fire drills — XP +1 all,
  fatigue +3") unless it meaningfully moves money or breaks hulls — cash,
  supply losses, salvage and stock windfalls, damage — and those are
  decisions: pirate and night raids (sortie/stand-to vs. trust the
  pickets), convoy losses and interdiction (buy, pay smugglers, or
  ration), caches and battlefield salvage (crate home vs. strip now),
  bonus payments (bank vs. share). Festivals, inspections, press, drills,
  intel and promotions resolve on their own. A test enforces the rule over
  every deck; `weekly_event_chance_bp` stays a knob. Damaged hulls in cold
  storage or the unassigned pool no longer count as depot backlog at turn
  end. Turnover waits for the tour to end (nobody resigns mid-contract).
  Bug fix: money couriered back to the outfit counts toward solvency, so
  the turn can end while it is on the road.
- ✅ 12.25 Notice, not disappearance (play feedback: "I didn't even know
  employees could quit"). A failed turnover roll now queues an inbox
  decision naming the person (role, experience, pay, morale, fatigue):
  a permanent raise (+25%), a retention bonus (three months' pay, once),
  let them go and hire a replacement in the same role from the hall if
  one is listed, or let them go (the cautious default). `Event.person`
  and four personnel effects; store v9 (`pending_event.person`). The
  Desk and People still mark who is restless before payday without pausing
  an end turn.
- ✅ 12.26 Seats on pool hulls (play feedback). The seat picker (People
  `a`) lists unassigned hulls; `assign <unit> <person>` needs no slot
  word — the person's role picks the pilot seat or the tech slot
  (`Slot.any`; `unassign <unit>` clears both); Forces `a` says so. A pool
  hull sits at the outfit's seat, so only a person whose company is home
  there (or who has no company) can take its seat (`PersonAway`).
- ✅ 12.27 Where the refit went (play feedback). The Lab's plan pane
  says what a committed plan became: in the bay at which HQ with days
  left, or queued with how many jobs ahead and how many slots, pointing
  at the HQ screen's bays list; a committed plan with no bay job is
  flagged as an orphan and `c` clears it, returning its parts to the
  warehouse. The Lab's commit message no longer masks a refusal.
- ✅ 12.28 Orders that fail say so (play feedback: "they never arrive"). A
  failed acquisition roll used to be recorded with no destination and the
  screen still said "ordered". Now `Result.sourced` reports it, the
  Market demand pane says "logistics could not source X — retry after the
  refresh", the failed record keeps its destination, is logged with the
  roll against the rarity target, and clears after two weeks. The demand
  pane fabricates structural components straight away when the HQ has a
  bay (the ARCH §9.8 guarantee) instead of rolling for them.
- ✅ 12.29 The contract verdict, spelled out (play feedback: "+20 VP, did
  I succeed or fail?"). `Contract.grade`: outstanding ≥ 50 VP (+3 rep),
  strong ≥ 25 (+2), satisfactory ≥ 0 (+1), poor < 0 (0). Failure is
  separate and was always the score: −5 or worse at end of term is a
  breach on performance (`Contract.fail_score`). The active contract pane
  shows the verdict so far and the breach line, the completion log names
  the grade and the reputation delta, and the HISTORY pane has a verdict
  column.
- ✅ 12.30 Garrison duty is nearly home (play feedback: two-year garrisons
  left everyone exhausted and ready to quit). On garrison-class contracts
  fatigue now recovers weekly in the field at 60% of the home rate
  (`garrison_rest_bp`; a crewed mess lance stands in for the mess hall)
  and morale drifts back toward content while people are rested; the
  tour's banked fatigue counts months ÷ 3 (`garrison_tour_months_divisor`).
  Combat-class tours are unchanged: no rest in a laager.
- ✅ 12B.10 The hall never runs dry (play feedback). Every HQ with a
  hiring hall keeps a floor of candidates per role — combat crews and
  techs two deep, everyone else one — topped up on the daily churn
  (`hall_floor`, `hall_floor_combat`), so a resignation can always be
  replaced the same week.
- ✅ 12B.11 Medics matter, and the manning table is a pane (play
  feedback). Each medic carries five patients toward the doctor ratio
  (`patients_per_medic`) and adds a field bed — one per medic staffing a
  MASH truck up to doubling it, one per two medics as an aid station
  without trucks. Forces `r` now cycles DAMAGE → READINESS → MANNING; the
  manning table lists every role's have/need/open per company, and the
  end-turn checklist warns when astechs, doctors, medics or the office
  run short (pilots and techs were already covered by the open-seat line).
- ✅ 12B.12 People `/` filter gains **unassigned** (play feedback): nobody's
  pilot or tech, no HQ posting, no company — exactly the rows whose
  assignment column reads "unassigned". Sits between `other` and
  `wounded` in the cycle.
- ✅ 12B.13 Crewing to complement (play feedback: "I can't take 100 turns
  to fill the roles"). `crew co:N` / Forces `c` / the wizard's `a` now fill
  the whole manning table: astechs and medics are hired to complement on
  the spot with no market and no signing bonus (MekHQ treats both as
  pools), every other short role is taken from the halls while candidates
  last, and the result says how many lines are still open. The halls draw
  one walk-in per hall level a day (a boxcars day adds one), half of them
  in whatever trade the companies supplied there are shortest of, and the
  combat/tech floor is three deep.
- ✅ 12B.14 Turnover odds eased (play feedback): 2d6 kept, target 5 → 3,
  so one restless flag fires on a 3 or less (8.3% a month) and both on a
  4 or less (16.7%) instead of 28% and 42%.
- ✅ 12.14 iTerm2 inline images (OSC 1337, detected from `LC_TERMINAL` /
  `TERM_PROGRAM`; the picture is re-sent with every frame it shows in,
  as iTerm2 keeps no image store) and the emblem cell editor: the `e`
  picker's last row opens a 3 × 8 canvas — type to paint and step, arrows
  move, Space blanks, Backspace steps back, `u` undoes everything since
  it opened, Enter saves the crest with the campaign ("ART1" bytes on the
  company), Esc cancels. Settings names the graphics path.
(CLI remains as the scripting/debug interface.)

## Stage 12B — Rulebook depth (planned 2026-09-05) ✅

Closing the gaps against MekHQ, AtB and Campaign Operations that a
playthrough exposed. Order: the contract terms first (they change the
Contracts screen every game), then personnel, then data breadth, then the
map. Each item ends green with a ROADMAP tick, as before.

- ✅ 12B.1 **Command rights that matter** (AtB/CamOps). `Terms.command_rights`
  already rolls independent / liaison / house / integrated; wire it in:
  battle cadence (integrated and house employers pick more fights:
  `gap_base_days` −2/−1; independent picks fewer, +2), salvage share (the
  employer's liaison claims a cut: integrated ×0.5, house ×0.75, liaison
  ×0.9, independent full), lance-role freedom (integrated forbids the
  `training` role and overrides a `scouting` lance into `fighting` on
  combat work), score weight (integrated employers grade harder: defeats
  −2), and pay (integrated +10%, independent −5%, priced at offer time).
  Offer and active rows show the rights and their effects; the AAR names
  the liaison's salvage cut. Knobs in `tuning.contract.rights`.
- ✅ 12B.2 **Salvage exchange** (CamOps). When `salvage_exchange` is set the
  employer keeps every wreck and part and pays the claim in cash at
  `salvage_exchange_bp` (60%) of catalogue value — posted to the company's
  local funds with an AAR line. Offers say "salvage exchange" and the
  history verdict notes cash-for-salvage tours. Rolled on ~1 in 6 offers.
- ✅ 12B.3 **Contract negotiation** (CamOps negotiation). `negotiate
  <offer#> <term>` — one round per offer, 2d6 + reputation/10 + the best
  posted admin_command's skill against a target by employer standing
  (favoured houses bargain easier): success improves the chosen term one
  step (advance 25→50%, salvage +10, transport +20, support +25, or
  command rights one step toward independent); failure hardens the offer
  (pay −5%) or, on a 2, withdraws it. Contracts screen `b` (bargain) opens a term
  picker; the offer row shows "negotiated" and what changed. Persisted
  (`negotiated` flag on the offer, store bump).
- ✅ 12B.4 **Ranks** (MekHQ `personnel/ranks`; CamOps mercenary table).
  `data/tables/ranks.zon`: a mercenary rank ladder (Recruit → Private →
  Corporal → Sergeant → Lieutenant → Captain → Major → Colonel) with pay
  multipliers (CamOps officer pay) and slots: the commander is Colonel,
  company commanders Captain, lance leaders Lieutenant, everyone else by
  experience (green Private, regular Corporal, veteran Sergeant, elite
  Master Sergeant). `Person.rank`, `promote <person> <rank>` (and an
  automatic promotion when a seat opens), rank shown on rosters, AARs and
  the record. Store bump (`person.rank`).
- ✅ 12B.5 **Kill records and awards** (MekHQ kills + awards). Each
  engagement credits the enemy BV destroyed to engaged pilots weighted by
  their hull's BV and skill; a pilot's record keeps kills (BV and count),
  battles, and a per-contract line. Awards from `data/tables/awards.zon`
  earned automatically at thresholds (first kill, 10 kills, 25 battles,
  wounded in action, a tour with an outstanding verdict, long service)
  with a small morale bump and a log line; shown on the record and the
  roster. Store bump (`kill`/`award` tables).
- ✅ 12B.6 **Special pilot abilities and Edge** (AtB SPAs, abridged).
  `data/tables/abilities.zon`: eight SPAs a pilot can buy with XP at a
  training ground (Gunnery/Piloting specialist, Dodge, Tactical Genius,
  Toughness, Iron Man, Cool Under Fire, Lucky Edge). Each is one modifier
  the autoresolve already understands (gunnery/piloting points, wound
  survival, morale resistance, one re-roll per contract for Edge). `train
  <person> ability <key>`; shown on the record. Store bump.
- ✅ 12B.7 **Prisoners as people** (MekHQ prisoners). A held field with a
  security lance captures enemy crew as `Person` rows with `status = .pow`
  (generated from the enemy faction, experience by enemy quality), held at
  the company and moved home with it. They eat provisions, and the inbox
  offers ransom (by experience), release (standing with their house +2),
  or recruitment after a loyalty roll (a mekwarrior for your seats,
  morale −2 for the company). The flat 50k ransom goes away. Store: POW
  rows are people; a `captor` field.
- ✅ 12B.8 **Catalogue breadth** (TRO:3025 and 3026, re-encoded by hand,
  approximate BV/cost flagged // TUNE). Meks: the rest of the 3025 set —
  Wasp, Stinger, Valkyrie, Urbanmech, Spider, Firestarter, Javelin,
  Hermes II, Cicada, Whitworth, Vindicator, Clint, Hunchback, Blackjack,
  Centurion, Enforcer, Trebuchet, Dervish, Wolverine variants, Crab,
  Ostroc, Ostsol, Dragon, Quickdraw, JagerMech, Grasshopper, Orion,
  Crusader, Black Knight, Guillotine, Flashman, Zeus, Stalker, Cyclops,
  Banshee, Victor, Charger, Goliath, Longbow, plus common variants
  (~45 designs). Vehicles (TRO:3026, Lab-less): Scorpion, Vedette, Hetzer,
  Manticore, Demolisher, Schrek, LRM/SRM carriers, Ontos, Pegasus, Saracen
  — as line-lance vehicles with `vehicle` kind crewed by vehicle_crew /
  tech_mechanic, and a vehicle lance kind. Fighters: Thrush, Seydlitz,
  Lightning, Eagle, Riever, Chippewa. RAT weights per house and weight
  class in `data/tables/rat.zon` (AtB) so Lyran companies field Zeuses and
  Combine ones Dragons.
- ✅ 12B.9 **The full star map and factions** (234 systems in this cut) (MegaMek `planets.xml` is
  GPL data; we re-encode). `data/planets.zon` grows to the curated 3025 Inner
  Sphere catalogue: every house capital, regional
  capitals, the mercenary hubs, the border worlds that appear in the
  sourcebooks, and the near Periphery (Taurian Concordat, Magistracy of
  Canopus, Outworlds Alliance, Circinus, Marian Hegemony, Oberon) as
  factions with their own keys, colours and enemy tables; coordinates in
  SUCS-style LY from Terra, approximate and flagged. `data/tables/
  factions.zon`: name, colour, capital, foes, pay multiplier, hiring-hall
  presence. Map screen: `c` cycles colouring — by faction (house colours,
  border worlds outlined), by industry, by your standing (green to red),
  by contract activity; a legend pane; the world detail names the faction,
  the capital distance and the standing. Contract generation uses factions'
  foe tables; company generation's RAT uses the home faction. The current
  catalogue remains small enough for deterministic linear scans.

## Stage 12C — Careers, rating & depth (planned 2026-09-05) ✅

Everything left on the table after 12B, ordered so each block builds on
the one before: the personnel economy first (it settles the turnover
question for good), then the rating that drives the contract board, then
the campaign's memory, then combat variety, then the maintenance section
we skipped, then era/data plumbing, then the terminal cosmetics. Every
item: tests green, both smokes, ROADMAP tick, one commit.

### Block A — Personnel economy (CamOps fatigue, AtB shares & retention)

- ✅ 12C.1 **Fatigue penalties** (CamOps Fatigue rules, MekHQ `Fatigue` option).
  Bands on `Person.fatigue`: fresh, tired from 30 (+1 to gunnery and
  piloting in `battle.playerSide`), exhausted from 70 (+2, the turnover
  line), spent from 85 (+3 and unfit: the auto-assigner seats a fresher
  pilot when one is free and the checklist warns about spent pilots still
  seated). READINESS shows tired/spent counts; a person's record names
  the band and its cost. Knobs `fatigue_tired`, `exhausted_fatigue`,
  `fatigue_spent`. The company-average fatigue power modifier in
  autoresolve stays as the logistics-level effect.
- ✅ 12C.2 **Departure payout** (MekHQ retirement bonus / AtB "retirement
  payment"). Leaving owes one month's salary per full year served
  (`severance_months_per_year`, capped at `severance_cap_months` = 12),
  posted to the outfit as payroll "severance" / "retirement payout"; a
  plain `fire` pays `fire_severance_bp` (half) and now vacates the seat;
  disbanding a company pays everyone out. One `personnel.depart` does
  every exit. The notice inbox line and the fire modal both price it.
- ✅ 12C.3 **Shares** (AtB shares system). `Person.shares` refreshed each
  payday: a founder (on the books day 0) holds 2, every combat/tech hand 1
  after a year, +1 per rank above sergeant. `shares <pct>` (Settings shows
  it; default 30%) is the share of a contract's profit (its net, floored
  at zero, ARCHITECTURE §11) paid out pro rata to every shareholder at
  completion as payroll "profit shares" (+3 morale, log line with the
  split). Three shares cancel a restless flag;
  shareholders take half severance. Record shows the stake. Schema v15.
- ✅ 12C.4 **Ages and career arcs** (MekHQ `birthday`, AtB age-based
  retirement). `Person.born_day` (days relative to campaign start, null
  for bare test hires); the generator rolls an age by trade and
  experience (cockpits 19–48 by band, techs 20–50, desks 25–55, doctors
  30–60, astechs/medics 18–40). From `age_old` (50) the payday turnover
  roll carries an extra restless flag; at `age_retire` (65) they retire
  on the next payday at home with their payout; under `age_young` (25)
  XP awards are ×`xp_young_bp` (1.2, rounded up). Hall rows show age; the
  record names the age and what it means. Schema v16 with a birthday
  backfill for older saves.
- ✅ 12C.5 **Loyalty** (AtB founder/loyalty modifiers). Founders never roll
  turnover while morale ≥ `founder_morale_floor` (20); each modifier in
  play cancels a restless flag: founder, `veteran_tours` (5) served, a
  raise or bonus accepted within `raise_loyalty_days` (a year), an award
  within `award_loyalty_days` (six months). The notice log line and the
  inbox row name the modifiers in play ("despite: founder, veteran"); the
  record has a loyalty line. Schema v17 (`last_raise_day`,
  `last_award_day`).

### Block B — Unit rating & the board (AtB/CamOps Dragoons rating)

- ✅ 12C.6 **Dragoons rating** (CamOps "Mercenary Rating", MekHQ
  `UnitRating`). `queries.rating`: experience (average combat skill,
  0–40), command (desks staffed + officers, 0–20), combat record
  (contract outcomes by grade, breaches and failures, plus the event
  reputation, ±40), transport (own lift share, +10 own jumpship),
  support (tech/astech/medical posts filled, 0–20), finances (debt
  against payroll, overdrawn −20). Letters F/D/C/B/A/A* at
  `tuning.rating` thresholds. Desk checklist title and the Contracts
  notes line carry it; `rating` REPL verb prints the parts.
- ✅ 12C.7 **Rating drives the board**: offers on the board = letter index
  (F 0 … A* 5) + comms, never under one; an F-rated outfit hears only
  from periphery and pirate employers and is never handed a planetary
  assault; pay multiplier by letter (`pay_bp_f` 0.8 … `pay_bp_a_star`
  1.3) replaces the old reputation multiplier; the negotiation edge is
  the letter index − 2 (F −2 … A* +3); an A-rated outfit adds one to
  the hall's recruit roll. A fresh outfit starts C: the combat record
  carries `record_unproven` (−15) until the first contract closes, and
  the letter thresholds are D 0 / C 30 / B 60 / A 90 / A* 120.
- ✅ 12C.8 **Campaign summary** (`:summary` modal, REPL `summary`):
  contracts by grade and outcome with C-bills earned from employers,
  battles won/drawn/lost, kills credited and enemy BV destroyed, hulls
  lost and salvaged, people KIA, money in/out with the five biggest
  expense categories, people on the books/hired/KIA/resigned/retired,
  hulls bought/salvaged/lost, and the Dragoons rating every New Year's
  Day. `GameState.stats` counters (battle outcomes, losses, wrecks, KIA,
  enemy BV) ride in the meta ints; `rating_snapshot` table. Schema v18.

### Block C — Combat variety (AtB scenario types)

- ✅ 12C.9 **Scenario types** (AtB scenario table, `data/tables/scenarios.zon`
  + `domain/scenario.zig`): stand-up fight, hold the line, breakthrough,
  ambush, convoy escort, base defence, recon in force, extraction — a d6
  table per contract kind. Each scales the enemy (`enemy_bp`), tilts the
  engagement roll (`roll_mod`, an ambush −2) with a scouting lance giving
  some back (`scout_bonus`), sets the salvage share of a held field
  (raids strip nothing), weights the contract score (`score_mult` 2 for
  breakthroughs, base defence and extractions) and, for convoy escorts,
  puts the support train in the line of fire on a defeat. The AAR header
  names the scenario and its shift.
- ✅ 12C.10 **Terrain and weather** (`data/tables/terrain.zon` +
  `domain/terrain.zig`): every world has a terrain class (plains, hills,
  forest, urban, badlands, jungle, tundra — named in `planets.zon` for
  the famous worlds, a stable pick from the key for the rest) and every
  battle rolls 2d6 weather (clear, rain, snow, storm, night, dust; tundra
  turns rain to snow, badlands to dust). Close terrain (woods, streets,
  jungle) caps the power-ratio bonus at +2 and dents recon; night, storms
  and dust ground the fighters; storms and dust take −1 off the roll;
  harsh ground and weather each cost a fatigue point. The AAR header
  reads "… — ambush on city streets, night action: …".
- ✅ 12C.11 **Morale from the field**: battle morale stays per outcome
  (+5/+3/−1/−5/−10, a mess lance softens the bad days); a win on a
  weighted scenario (breakthrough, base defence, extraction) adds
  `morale_objective_bonus` (+1); a contract closed outstanding or strong
  lifts the whole outfit by `morale_contract_strong` (+5); a breach —
  including a performance failure at term — costs everyone
  `morale_contract_breached` (−10), halved for Cool Under Fire. Log lines
  under [morale].

### Block D — Maintenance & repair depth (the section left out of 12B)

- ✅ 12C.12 **Repair outcomes** (MekHQ repair roll). Depot repairs and
  refits roll at the end of the bay time: 2d6 + (5 − tech skill) against
  `repair_target_base` (6) + the hull's quality modifier (A worst … F
  best). Margin ≥ `repair_fault_margin` (2) is clean; 0–1 lands with a
  lingering fault (quality one step worse); a miss redoes half the bay
  time (`repair_redo_bp`) and the job stays on the bench; a natural 2
  botches (a piece of gear destroyed on the bench, order another). The
  tech is the hull's own, else the sharpest one at home. The refit
  commit log and the HQ bay queue rows show "tech skill 4 vs target 7 ·
  72% clean / 17% fault / 11% redo" before the work starts.
- ✅ 12C.13 **Quality drift** (MekHQ maintenance quality; A worst … F
  best). The weekly maintenance roll already moved the letter; the
  margins are now knobs (`quality_drop_margin` 3, `quality_rise_margin` 5
  — field maintenance requires a clear miss to slip and can gradually
  restore a covered hull), every move is a [maintenance] log
  line, and quality now prices resale (`quality_sale_bp_per_step`, ±5%
  per step from C) on top of reactivation days, the maintenance target
  and the repair check (12C.12).
- ✅ 12C.14 **Part availability** (MekHQ acquisition target by tech base
  and TechManual availability code): `parts.zon` rows carry
  `availability` (A staple … F almost nowhere; PPCs, large lasers, AC/20s,
  big LRM racks, torso/head assemblies and MASH theatres are D, ship bays
  E) and `tech_base`. Every acquisition roll and every rare market slot
  adds `avail_mod` per letter, a `periphery_penalty` on a periphery world
  for Inner Sphere parts rated D or worse, and `comms_bonus_per_two_levels`
  from the HQ's comms. The failed-order log line and the inbound view's
  "not found" say why ("availability d −1, periphery market −2").
- ✅ Fix (play feedback 2026-09-05): the HQ screen's `T` key was never
  bound, though the footer and the tier line advertised it; a field HQ
  could only be raised with `:tier hq:N`. Bound now, with a plain message
  on an HQ that is already regional. The `tier` command also debited the
  HQ before checking it could start (a refusal kept the money); it now
  checks tier, project and funds first and pays once.
- ✅ Fix (play feedback 2026-09-05): HQ screen `u` upgraded the wrong
  facility — it read the cursor as "row − 1 into the facility list", but
  the tier section above the table varies in length (a promoted firebase
  gained rows), so the highlighted mess hall resolved to the spaceport.
  `queries.hqDetailView(...).facility` now carries the rendered row's facility
  identity; rows outside the table open the picker.
- ✅ Fix (play feedback 2026-09-05): the Market screen showed every HQ's
  listings on one board while naming the selected HQ as buyer; a purchase
  always drew on the listing's own HQ, so "not enough money in that
  treasury" could point at a till you were not looking at. The board is
  now per HQ (`[ ]` switches), the title names the paying treasury and
  its balance, and a short till is refused with both numbers and where to
  courier funds from.
- ✅ Soundtracks (play feedback 2026-09-05): `data/music/<name>/` is a
  soundtrack, loose files are "default"; the playlist mixes every
  soundtrack and reshuffles each launch (the first track differs every
  time); `:music` / Settings `t` browses soundtracks and tracks, selects
  one soundtrack or the mix (persisted as `music_set`), plays a track on
  demand; `<` `>` step, `M` toggles with a message naming the track; the
  wide status strip shows "♪ track — soundtrack" and a new track is
  announced once in the status line.
- ✅ Fix (play feedback 2026-09-05): the summary's battle and salvage
  counters (12C.8) only began counting when they were added, so an older
  campaign showed a blank BATTLES section and zero wrecks despite a log
  full of AARs. On load, a campaign whose counters are all zero rebuilds
  them from the AAR lines the log kept (outcome from the header, hulls
  lost / KIA / enemy BV from the losses line, wrecks from the salvage
  line); the next save writes them down for good.
- ✅ Firebases made useful (play feedback 2026-09-05: "what is the point of
  a firebase if it cannot host a company"). (1) Forward depot: `tick.bestSupplyHq`
  is quote-aware (C15 closed) — it selects by (route days, freight cost, HQ id),
  skipping saturated or unroutable sources, so the company's own supplying HQ
  wins when other depots require an extra charter hop. (2) Basing: a
  field HQ hosts one company as it stands (four combat lances, a support
  company) to rest, resupply and stage; its facilities provide forward
  services, but structural depot work and XP training remain regional-tier
  capabilities.
- ✅ 12C.15 **Tech target numbers**: `maintenance.hullHours` scales the
  class table by quality (`hours_quality_bp`: an A-grade wreck wants ×1.5,
  an F-grade machine ×0.8) and by an exotic design (`hours_exotic_bp`,
  very rare on the market: Highlanders, King Crabs, Stukas, the big
  ships); `techHoursFor` then sets the pace by the tech's skill
  (`hours_skill_bp`: elite ×0.75 … untrained ×1.3). The weekly pass,
  the tech load, auto-assign and the hull view all read it, and the
  MANNING astech and mek-tech rows now say "N of M tech-hours/week
  covered" for the company (astech teams already scale the budget).

### Block E — Era & data plumbing

- ✅ 12C.16 **Era progression** (MekHQ `introYear`): `chassis.zon` and
  `parts.zon` carry `intro_year` (default 2400; the 3020s house refits —
  SHD-2D, GRF-1S, WHM-6D, MAD-3D, CPLT-K2, OSR-2C — are dated). The
  market pools, the house RATs, the starter generator and battle salvage
  only field what is in service in the campaign year. The new-campaign
  wizard has a start-year field (3015–3030; `start … <name> [year]` in
  the REPL, 3000–3060), and New Year's Day logs "[tech] new in 3020: …"
  for the designs entering service. Nothing is extinct yet.
- ✅ 12C.17 **Black market** (AtB black market): at an HQ with a hiring
  hall and comms ≥ `black_market_comms` (2), a monthly 2d6 of
  `black_market_target` (8)+ puts a fence's offer on the board — a rare
  or very rare heavy/assault hull of any house, or a scarce part
  (availability D+), at `black_market_price_bp` (×3), gone in
  `black_market_days` (10). Buying rolls 2d6: ≤ `black_market_fraud_target`
  (4) and the money is gone with the fence (house standing −3); a real
  sale still costs a point with the world's house and earns one with the
  pirates. The Market row is marked "fence · black market". Schema v19
  (`listing.black`).
- ✅ 12C.18 **Mod support** (build-time, not runtime — the tables are
  comptime constants and the sim core stays free of global state):
  `zig build -Ddata=<dir>` overlays any `data/*.zon` or
  `data/tables/*.zon` file present in <dir> at the same relative path,
  the rest falling back to stock; the typed structs are the schema, so a
  malformed mod fails the build with a line number, and `zig build test
  -Ddata=<dir>` runs the catalogue link tests against the mod. A
  `build_options` module records the directory and the overlaid files;
  the settings screen's `data` row and the REPL banner report them.
  `docs/modding.md` documents every file and the rules.

### Block F — Terminal cosmetics

- ✅ 12.14 **iTerm2 inline images and the emblem cell editor** — done in
  Stage 12 (see 12.14 above).

### Order & schema

A → B → C → D → E → F. Schema bumps: v15 adds personnel shares; v16 adds
nullable `born_day`; v17 adds `last_raise_day` and `last_award_day`; v18 adds
the `rating_snapshot` table and persisted campaign-stat counters. Every knob lands in
`data/tables/tuning.zon` from the start; rule tables cite the AtB /
CamOps / MekHQ source next to the table.

## Stage 12D — Real loss (planned 2026-09-21) ✅

Play feedback: "there is not a lot of ways for the player to lose an entire
lance". A wreck always came home and always rebuilt for one `comp_ct`; the
enemy was sized off your own BV; a battle was one roll with no way to pull
out. 12D makes permanent loss possible, legible and avoidable, on the
CamOps/MekHQ/TechManual rules, scaled by difficulty.

- ✅ 12D.1 **Loose ends.** A KIA pilot leaves the seat (`personnel.depart`,
  no payout); a performance failure at term is a **failed** contract, not a
  breach (CamOps): no clawback, no cooling, reputation
  `failure_reputation` (−1), employer standing −`standing_failure_loss`
  (10), the record's −5 and the history's failed column finally live. VP
  are banked when the score moves (battles and events alike) and never
  re-added at term, so a broken pool and a served term score the same way.
  An early close-out's log says the remaining payments are forfeited.
  `docs/mekhq-map.md` rows for the contract market, scenarios and rating
  point at the right files.
- ✅ 12D.2 **Why it died: causes and write-offs** (TechManual "Destroying a
  'Mech"). A kill rolls its cause: an ammo slot struck (or cooked off at
  severity 11+, no CASE in the 3025 catalogue) is an **ammunition
  explosion** that guts both side torsos; a severity-12 hit is an **engine
  kill**; anything else cores the centre torso. Engine and ammo kills are
  **scrap** on 2d6 ≤ `loss.scrap_target` (4) + the difficulty's
  `scrap_mod` (green −2 … elite +2). `Unit.wreck` persists (store v20). The
  depot adds a new engine to engine/ammo rebuilds at the TechManual price
  (5,000 × rating × tonnage ÷ 75, rating = walk × tonnage) and
  `engine_rebuild_days`; scrap is refused (`WrittenOff`). The hangar prices
  every wreck — "engine destroyed — rebuild ≈1.4M vs new 4.8M" — and flags
  anything over `writeoff_bp` (75%) as beyond economical repair.
  **`strip <unit>`** (Forces `$` → `s`, MekHQ "salvage unit") crates every
  intact weapon, component and the armour still on a hull into its home
  warehouse; a wreck's sale and liquidation value is now its strip value,
  not zero. AARs read "DESTROYED (engine destroyed)".
- ✅ 12D.3 **Who holds the field keeps the wrecks** (CamOps salvage, both
  ways). On a defeat or rout every hull wrecked there rolls 2d6 + mods ≥
  `loss.recovery_target` (7): a crewed salvage lance +2, SVT-1 trucks
  enough for the wrecks +1, an own DropShip with the company +1, a rout −2,
  the scenario's new `recovery_mod` (base defence +2, hold the line +1,
  breakthrough/ambush/extraction −1) and the difficulty's (green +3 …
  elite −2). A miss leaves the hull to the enemy — gone from the books,
  and battle-loss compensation now covers its full value at the terms'
  rate. Its pilot walks out on 2d6 + (5 − piloting) + the same difficulty
  and rout mods ≥ `escape_target` (6), else is **missing** (`.mia`, held
  by the enemy house): an inbox decision to pay the ransom (12B.7 table),
  trade a prisoner of that house you hold (their own decision goes with
  them), or write them off — missing, presumed dead, company morale −5
  (the default: spends nothing). AAR lines read "· field lost · recovery 5
  vs 7 — LEFT TO THE ENEMY" and "field lost: 2 hulls left to DC, 1 pilot
  missing (inbox)". Calibration (10 hopeless routs, three seeds): Green
  loses none; Elite loses 2–4 hulls and 1–4 pilots, keeping as many wrecks.
- ✅ 12D.4 **Rules of engagement** (ARCH §7's withdrawal thresholds as a
  company standing order). `Force.roe` hold / standard / cautious (store
  v21); `roe co:N <mode>`, Forces `o` on a company row (on a lance it still
  cycles the role); the active contract pane shows it. **Hold**: +1 to the
  roll, but a lost fight hits 10 points more of the company, recovery −1
  and morale −2 more. **Cautious**: −1 to the roll, a lost fight hits 15
  points fewer, recovery +2 — and a draw becomes a withdrawal: field given
  up (no salvage, wrecks roll recovery), score −1. Integrated command
  rights force hold ("ROE hold (integrated command)" in the AAR). Knobs in
  `tuning.loss.roe`. Still one roll per battle: a campaign-level choice.
- ✅ 12D.5 **The enemy is a force, not a mirror** (AtB OpFor). Offers roll
  their opposition when posted (`domain/opfor.zig`, `data/tables/opfor.zon`):
  lances by contract kind (raids 2–3/2–4, relief 3–4, planetary assault
  4–5, garrison probes 1–2), a skill level on 2d6 (+ kind mod, pirates −2:
  green 5/6 … elite 2/3), and one lance's BV off the enemy house's RAT in
  the campaign year (store v22). Each engagement the enemy brings that
  force ± variance × scenario × difficulty — **whatever you brought**: a
  gutted company no longer meets a gutted enemy. The attrition pool is the
  force plus reinforcements (+50% a month, six months cap). Contracts from
  older saves keep the mirror. **Intel**: the board shows "opp 3 lances of
  veteran DC ≈13k BV a fight" from comms 3 (B-rated outfits get one level
  free), the kind's lance range and skill from comms 1, the range alone
  below; `candidates <offer#>` shows each company's **odds** (fieldable BV
  against the estimated enemy power). Calibration (8 seeds, first combat
  offer, 200 days, starter company): Regular wins ~67% of battles (the
  mirror gave 79%), and damage now compounds.
- ✅ 12D.6 **Garrison probes fight** (ARCH §8). Garrison-class contracts
  with a rolled opposition see a probe every `garrison_probe_base_days` (21)
  + 2d6 × 3 days, the enemy committing `garrison_probe_lances` (1) of its
  lances — so the garrison scenario rows, the defence lance's +10% and the
  field-recovery rules are live on quiet worlds too. The pirate-raid
  decision's sortie is now a real engagement (`Effect.engagement`) instead
  of abstract wear. Older garrison contracts (no rolled force) stay quiet.
- ✅ 12D.7 **The contract world has a market** (ARCH §9.8 "buy a local
  replacement"). Each active contract's world gets a thin hull board —
  `market.contract_planet_slots` (3) rolls off the world's house table at
  its industry, at the field markup (×1.5), refreshed monthly and on
  arrival, gone with the contract (`Listing.company`, store v23). The rows
  sit on the company's home HQ Market board marked `@World`, priced against
  the company's **local funds**; buying debits them and the hull joins the
  company on the spot (seat a pilot and a tech). The combat-ineffective
  grace window now points there — it finally has somewhere to shop.
- ✅ 12D.8 **Tonnage-rated structure** (MekHQ `MekLocation` per tonnage;
  TechManual structure cost scales with tonnage). Components carry a
  weight class: the existing `comp_*` keys are the medium (40–55 t)
  assemblies — so older saves' stock and keep-stocked lines stay valid —
  and `comp_*_l` / `_h` / `_a` are light (×0.6 cost), heavy (×1.5, one
  rarity step scarcer) and assault (×2, two steps) in `parts.zon`.
  `part.componentFor(slot, chassis)` picks by the hull's tonnage in the
  depot, the estimate, strip, the damage/demand panes and the REPL; salvage
  assemblies come in the class of the wreck they were pulled from.
  Fabrication is facility-locked, not rarity-locked: heavy assemblies need
  a mek bay at level 2, assault ones level 3 at a regional or brigade HQ
  (`PartDef.fab_min_bay` / `fab_regional`, `hq_ops.canFabricate`, refused
  with `BayTooSmall`); keep-stocked lines and the demand pane order what
  the bay can't build. Fabrication days scale by class (light −2 … assault
  +6).
- ✅ 12D.9 **High-stakes decisions** (the 12.24 inbox rule: hulls and money
  move only by decision). **Betrayal escalates** (combat monthly 2): the
  liaison who sold your routes demands your most battered line hull as
  collateral — hand it over (gone for good, `Effect.seize_hull`), refuse
  and protest (employer standing −6, morale −8, score −2; the default), or
  pay him off (half a month's pay). **Jump-point interdiction**: a company
  in transit without its own crewed DropShip meets raiders on 2d6 ≥
  `contract.interdiction_target` (11) weekly — fight through (a real
  engagement against the contract's opposition), pay them off (100k), or
  divert and wait them out (+7 days, the default; `Effect.delay_arrival`).
  The "recovery raid" deferred here, a decision to win back hulls left on
  a lost field, shipped as 12G.6 "Go back for the downed".

## Stage 12E — Judging a contract (planned 2026-09-21) ✅

Play feedback after 12D: a company that cannot fix its heavies should not
start with them; a lights-and-mediums company needs to see that an offer is
a wall of heavies before it signs; the judgement belongs to the company
that would go; and with several HQs, offers belong to the bases in range.

- ✅ 12E.1 **Starter company: lights and mediums.** The line lances roll
  `company_gen.starterWeightClass` — 2d6 ≤ `generation.starter_light_max`
  (5) light, else medium — so the founding level-1 bay rebuilds everything
  the outfit fields (12D.8). Heavies and assaults come later, off the boards
  and the battlefield; `rollWeightClass` still drives markets and salvage.
- ✅ 12E.2 **Hulls the home bay cannot rebuild are flagged.**
  `hq_ops.bayCanRebuild` (the design's centre-torso assembly against the
  bay, 12D.8) drives a checklist line per company ("Alpha fields 1 heavy
  and 0 assault hull(s) Skye (bay 1) cannot rebuild structure for"), and
  heavy/assault hulls on a Market board or in the raise wizard say "needs a
  level-2 bay to rebuild" / "a level-3 bay at a regional HQ" when the
  buying HQ's bay is short.
- ✅ 12E.3 **Skulls** (HBS BattleTech's half-skull scale, computed not
  rolled). `domain/skulls.zig` + `data/tables/skulls.zon`: half-skull bands
  by the power ratio own ÷ enemy, aligned with `battle.ratioBonus` (≥150%
  ½ skull … 91–109% three skulls, even and hard … under 68% five,
  "outmatched" under 60%). `battle.estimatePower` is the battle's own
  `playerSideIn` run read-only on the caller's allocator (BV × skill ×
  fatigue/injury × condition × quality × supply, recon and the support
  echelon, lance roles under the contract's rights, close terrain), with
  tonnage and the L/M/H/A mix of the hulls that would fight.
  `queries.rateOffer(offer, company)` sets that against the opposition as
  the intel reads it — lances exact from comms 3 (a skull *range* over the
  kind's lance range below that), skill from comms 1, the difficulty's
  enemy multiplier, the mean scenario strength; garrison work against a
  one-lance probe — and averages the 2d6 exactly over the kind's six
  scenario faces for the chance to win a fight and to lose the field
  (scouts, close-terrain cap and the company's ROE included). Enemy lance
  tonnage is rolled with the force (`Contract.enemy_lance_tons`, store v24).
- ✅ 12E.4 **One contract board per HQ.** `contract_market.refresh` posts
  a board for every HQ: worlds inside *its* ring and beachhead band, the
  distance from *it*, the count from the rating and *its* comms (a field
  HQ hears half), the kind caps per board; each offer carries
  `Contract.offer_hq` (store v24; older offers are open to anyone until the
  next refresh). `commands.offerEligible`: only a company based at that HQ
  (its home, `homeHqFor`) may take the offer — from home or redeploying
  from the field — else `OutOfRange` ("only companies based at the HQ that
  posted it … `assignco co:N hq:M` rebases a company"). The Contracts
  screen shows one board at a time (`[ ]` switches, the title names it),
  `candidates` says "based at X, not Y" for the rest, and the REPL `offers`
  names each offer's board.
- ✅ 12E.5 **Skulls on every screen.** Board rows carry the rating for
  the readiest company in range (`queries.bestRating` via the `candidates`
  ranking): "☠☠☠◐ 3–3.5 skulls Alpha · 640t (L7 M9 H0 A0) vs ~660–825t",
  coloured green/amber/red, or "no company in range". `candidates <offer#>`
  replaces the 12D.5 odds column with skulls · win % / lose-the-field % ·
  tonnage per company (the accept picker shows the same). The active
  contract pane shows live skulls from what the company can field today,
  and the checklist warns when it reaches `skulls.warn_half_skulls` (4½):
  "Bravo is outmatched on Talitha … consider cautious ROE or recall".
  Intel is three-tiered (`queries.lanceIntel`): exact from comms 3, within
  a lance either way from comms 1, the kind's whole range blind. `--ascii`
  draws skulls as X / x; the REPL prints them under each offer.
- ✅ 12E.6 **Harder contracts pay more** (CamOps prices by operation, HBS
  by difficulty). `contract_market.threatPayBp`: the opposition's power
  (lances × lance BV at its skill) against the kind's norm (midpoint lances
  of `contract.reference_lance_bv` 3.9k at regular skill), half the
  difference (`threat_pay_weight_bp`), capped at ±25%
  (`threat_pay_cap_bp`) — absolute, so skulls stay relative to a company
  and pay to the job. Sweep (40 seeds, one offer each, 150 days, comms 3):
  ½ skull won 47 / lost 2, 3 skulls 26 / 8, 4 skulls 9 / 7, 5 skulls 26 /
  46 with 8 meks gone — the middle bands read a little harder than they
  play (the enemy pool shrinks over a contract).

## Stage 12F — Size-aware screens (2026-09-21) ✅
The TUI plays on any terminal from ~100×30 up; a big one just shows more.

- ✅ 12F.1 **Column tables.** `sim/table.zig`: a `Table` is column names
  plus rows of markup cells; a query never pads a column, so a header
  cannot disagree with its rows and no screen has a fixed width.
  `Table.render` prints one at natural width for the CLI and the tests.
  `screen.table` lays one into a rect: the first column pinned, ←/→
  scroll the rest (clamped at the last column), an amber hint counts the
  hidden columns either side, a cell at the edge clips rather than
  vanishes. The contract board is the first table on it; its cells shrink
  (913k / 3.65M, 24d, ring / beachhead, "2–3 lances, green").
- ✅ 12F.2–.5 **Every table on the widget**: the Market's four, Desk
  companies, Ledger (treasuries, P&L, transactions), readiness, hangar,
  personnel, hiring hall, manning, the pick modals, the raise wizard,
  upgrades, inbound, stock. Lists that stay lists (the TO&E tree, the
  HQ detail, the stock pane) render their tables at natural width or pad
  hull rows to widths shared across the tree (`finishToe`). The focused
  table's scroll is recorded per frame (`focus_scroll`) so ←/→ move the
  right one; a modal's scroll resets when it closes.
- ✅ 12F.6 **Drop a column before scrolling.** A column may carry a drop
  rank (`table.Col.drop`, 0 never drops). When a table is wider than its
  rect, `table.visibleColumns` drops columns highest rank first, the
  rightmost among equals, until the rest fit; only what still does not fit
  scrolls. The first column is pinned and never drops, and the CLI prints
  every column. The contract board drops distance and total pay first, then
  the weight mix and enemy tonnage, then its own tonnage; the Desk
  companies table drops location, then home HQ.

## Stage 12G — After-action (2026-09-23) ✅
Battles resolved invisibly inside the daily tick and left only prose in
the campaign log: everything that would make a fight legible was computed
and then thrown away. The fight is now a record the game keeps, a sheet
the player reads, and a turn that stops until they have.

- ✅ 12G.1 **Engagements and decisions have ids.** `types.BattleId` and
  `types.EventId`; the inbox answers by id, not by row index, so an
  `orderedRemove` between the draw and the keypress can no longer resolve
  the wrong decision.
- ✅ 12G.2 **One bar helper, and armour that shows.** `screen.bar` and
  `queries.barText` were byte-identical across the layer boundary; the
  single helper now lives in `sim/table.zig` (below `queries`, rule 5)
  and both re-export it. `armorMark`/`armorBar`/`armorPct` band armour
  once (`tuning.unit.armor_amber_pct` / `armor_red_pct`) — the game's
  first armour meters.
- ✅ 12G.3 **The record.** `domain/battle_report.zig` owns `BattleReport`,
  `HullHit`, `CrewOutcome`, `AmmoLine`, `SalvageManifest` and `Journal`;
  `render` stays in `sim/after_action.zig` (uses sim-level imports).
  `resolveEngagement` shrank 434 → 186 lines behind five named phases
  (`openingRoll`, `applyHits`, `recoverWrecks`, `takePrisoners`,
  `aftermath`), and the eight inline `gs.log` calls became one loop over
  the rendered lines. MekHQ counterpart: `AtBScenario` resolution.
- ✅ 12G.4 **Reports kept, listed and read.** `battle_report.Journal`
  holds every resolved fight for the campaign lifetime; `battles` lists
  them and Enter opens a four-pane full-screen sheet — outcome and the
  roll that decided it, ammunition burned against what is left, every
  hull's armour before → after with what broke and what became of its
  pilot, and the salvage. Falls back to a scrollable list below
  `narrow_cols`.
- ✅ 12G.5 **An unread after-action holds the turn.** `advance` refuses
  to start with a report unread (`ReportUnread`) and returns early on the
  day one lands, so a week-long advance stops at the battle; a blocking
  `checklist` warning names it; `read <id>` clears it. The first rule
  besides insolvency that actually stops a turn (ARCH §6: dials never
  block, battle decisions do).
- ✅ 12G.6 **The four decisions.** Each is a blocking inbox decision
  (ARCH §6), answered with the existing `resolve <id> <n>`.
  - ✅ **Press the advance or consolidate.** A held field asks for the
    tempo. Pressing puts the next contact `tuning.battle.press_gap_days`
    out instead of the usual gap and the employer sees initiative, but
    the company fights it unrepaired and unslept; consolidating buys a
    breather. `EventKind.blocksTurn` names which decisions hold the turn
    and `checklist.turnHold` is the one place that decides whether one
    is held, so `advance`, the checklist and the client cannot disagree.
    Garrison work has no front to press and never asks.
  - ✅ **Go back for the downed.** A lost field asks whether the company
    goes back onto ground the enemy now holds. Every hull it left and
    every pilot the enemy took gets one more roll at
    `tuning.loss.push_mod` against the target that already failed;
    `battle.recoveryPush` re-rolls beside `recoverWrecks`, whose roll it
    re-rolls. A hull won back comes off the limbo list (12G.7) and goes
    home to the lance it was taken from, still the wreck it was; a pilot
    who walks out comes home hurt, and the inbox decision about ransoming
    them goes with them. The night costs fatigue either way, and a sortie
    that rolls low costs somebody a wound. The report is not rewritten:
    it is the account of the fight, and at the end of the fight those
    hulls were on the field.
  - ✅ **Salvage priority.** `claimSalvage` used to roll wrecks off the
    RAT *at claim time* and take the first two that fit — the player saw
    a fait accompli. The wrecks are now rolled once when the fight ends
    (`tuning.battle.salvage_candidates`) and kept in the record, and the
    claim is a BV budget spent three ways: the biggest wreck it reaches,
    as many wrecks as it reaches (cheapest first, up to
    `battle.max_salvage_hulls`), or no wrecks at all and the lot in
    spares and armour. `battle.salvagePlan` is pure and is called twice —
    once by the inbox row that offers the haul, once by the command that
    loads the trucks — so the manifest offered and the manifest
    materialised cannot differ. Asked only when taking the biggest and
    taking the most are different hauls (`salvageWorthAsking`);
    otherwise the fight takes the only plan there is.
  - ✅ **Field repair priority.** Repairs used to wait for the weekly
    pass, one 15% armour patch per hull, each hull worked only by its own
    tech, so a fight was followed by up to six days of nothing and the
    order never mattered. Now the night after every fight the company's
    techs **pool** a share of their spare hours
    (`tuning.maintenance.push_hours_bp`), plus a shift from the Logistics
    lance's field workshop when that lance is ready
    (`push_workshop_hours`), and work through the damage with
    the company's field armour and spares, with as many patches on one
    hull as the budget reaches. Three orders: **worst-hit first** (pull
    the near-wrecks back from zero armour, where one hard hit kills),
    **spread the plating** (one job per hull per round, so the most hulls
    fight near full condition), **heaviest first** (protect the big BV
    and keep the company above the combat-ineffective line).
    `maintenance.repairPlan` is pure and is called twice, once by the
    inbox row and once by the command, both from live stores, so the plan
    offered and the plan carried out cannot differ. Asked only when a hull
    is shot up (`Unit.conditionPct` under `tuning.unit.shot_up_condition_pct`,
    the hangar's own test) and the three orders give different results
    (`repairWorthAsking`); otherwise the push runs silently, spread. It is
    queued last after a fight, so spares and armour from a salvage answer
    are in the stores before the techs reach for them. Structure is still depot work, and wrecks
    still go home. The weekly pass is unchanged. MekHQ counterpart: the
    Repair Bay tab, where the player assigns techs to tasks.
- ✅ 12G.7 **Hulls held, not struck off.** A hull left on a lost field
  passes into enemy hands instead of being deleted: `GameState.holdUnit`
  moves it out of `units` into `held_hulls` (`unit.HeldHull`), so every
  walker over `units` is right by construction — no bill, no seat, no
  lance. The hangar still names it as a standing claim, and the store
  round-trips it in the `unit` table, told apart by a non-empty
  `held_by`. Discharges the 12D.9 deferral: the recovery raid now has
  something to win back.
- ✅ 12G.8 **The pre-battle contact warning.** From
  `tuning.battle.contact_warning_days` before a scheduled engagement, a
  non-blocking checklist warning shows the skulls and odds under the ROE in
  force, fieldable BV against what was committed, and whole engagements of
  each munition family the company fires (`field_supply.ammoFights`, on the
  same tons-per-battle rule the fight uses). It names the levers: change ROE
  or recall, or only recall when integrated command holds the ROE. Inside the
  window it replaces the outmatched warning for that contract. A multi-day
  advance stops once, on the day the window opens (`Result.contact`), and the
  next advance goes ahead: a heads-up, not an obligation. The window is at
  most the shortest gap between engagements, so an advance never skips it.
- ✅ 12G.9 **Battle orders** (decided 2026-09-24, from play: a warning with
  nowhere to act on it). The contact warning opens a battle-orders box,
  shaped like the other decision pop-ups: the situation (skulls, odds,
  fieldable strength, fights of each munition) and every lever that can
  still change the fight, with the odds recomputed as they change. Rules
  of engagement (locked under integrated command), each lance's role,
  emergency resupply, and recalling the company (behind a confirm).
  Confirming the orders (`confirm_orders`, stored as the engagement day in
  `Contract.orders_day`) clears the checklist warning; skipping them leaves
  the current settings standing, and time can still move. Emergency
  resupply is the local supplies valve (ARCH §9.6) extended to munitions
  and armour: one more fight of each munition family the company is short
  on and a ton of armour for each hull below full plating, bought on the
  contract world, delivered the same day, priced by the valve's
  multiplier, paid from local funds, and limited by truck room. Enter on
  the warning opens the box, and so does the advance that stops for it.

## Product Release — 1.0.0 ✅

Native macOS arm64, Linux x64, and Windows x64 CI and tag releases publish three
music-free core ZIPs containing the executable, logo assets, license, asset
terms, and third-party notices. Windows packages a verified official SQLite
3.53.4 DLL beside `game.exe`; macOS and Linux use system SQLite. Release
documentation covers package layout, checksums, optional local music builds,
and the tag/version release process.

## Product completion P2 — Conventional vehicles and aerospace

The existing P2 battle-armor and artillery work gains a preceding conventional
vehicle and aerospace track. It first establishes sourced chassis data and the
rules for ownership, market acquisition, readiness, repair, salvage, and
autoresolve participation. Every purchased vehicle or fighter is a unique
`HullInstance` with its own provenance, like a mek. Unlike the finite mek
economy, their markets replenish and are not limited by faction manufacturing.

The approved delivery design is `docs/p2-conventional-combat-design.md`:
P2v-a corrects verified chassis facts and provenance; P2v-b establishes
replenishing market and player vehicle parity; P2v-c completes fighter battle
parity; and P2v-d adds NPC mech-first conventional procurement and reserves.
Candidate chassis are filtered by their verified source `year <= 3025`, not by
source-directory or TRO publication labels.

The separate approved battle-armor and artillery design is
`docs/p2-battle-armor-artillery-design.md`. P2a is design-only: it sets the
source-verification, ownership, attachment, crewing, readiness, and persistence
decisions required before implementation. The 3025 campaign era excludes Inner
Sphere battle armor, so P2b-P2d and the battle-armor portions of P2h-P2i are
deferred pending an explicitly approved campaign-era expansion beyond 3025 and
pinned MegaMek GitHub records verifying each proposed candidate's actual later
introduction date. Artillery continues in order through P2e-P2g, P2h artillery
battle effects, and P2i artillery REPL/TUI/query surfaces.

P2f delivers Mobile Long Tom formation and physical carrier identities,
player-only monthly HQ acquisition, direct company attachment, HQ pool/freight
placement, shared lift demand and ownership carrying/resale accounting in schema
v61, including persisted retired-HQ identity for preserved acquisition and freight
history after an emptied HQ is sold. The explicit game abstractions and typed command boundary are recorded in
`docs/p2-artillery-acquisition-design.md`.

P2g delivers four individual operating crew, a shared local mechanic, complete
readiness, exact magazines and whole-bin reloads, local field/depot repairs,
shared technician hours and bay queues, supply reserves and current schema-62
persistence at its historical P2g boundary. The current P2h boundary is schema 63;
store and campaign formats outside it are preserved and
refused; older formats require a new campaign in a new save file.
`docs/p2-artillery-operations-design.md` owns the project operational adaptations.
Existing personnel, assignment and shared bay views expose truthful references.
P2h delivers project-designed loaded salvos and temporary pre-round suppression,
carrier exposure, crew casualties, recovery/scuttling, terminal physical history,
operating XP and immutable normalized battle reports in current format 63.
Its prerequisite prepares and atomically publishes each complete engagement,
including scheduling, existing aftermath and completion, while preserving ordinary
non-artillery RNG ordering. Existing AAR panes/flat views expose recorded rounds
and outcomes. `docs/p2-artillery-battle-design.md` owns this adaptation. P2i retains
dedicated artillery panels, parser verbs and TUI controls; battle armor is deferred.

This foundation lets player and NPC companies buy the same assets from the
market. The later NPC merc-company economy work sets the four-active-lance
(16-mek) readiness rule; combat vehicles and aerospace may then be retained as
additional reserve assets and contribute their normal combat value without
filling those mek slots. `TODO.md` owns scheduling of the approved increments.

## Stage 13 — Graphical client
Architected after the TUI ships, reusing the same command/query boundary.

## Product completion P3 — MekLab depth

Begins on explicit dispatch; the design is fixed in `docs/p3-meklab-design.md`
(grounded in `docs/p3d-meklab-location-layout.md`). P3 extends the original
Stage 10 MekLab target: data-driven per-location crit capacity and location
rules, campaign-owned custom variants (weapon/equipment/ammo loadout only), and
a per-location slot-layout construction editor. The lab edits weapon, equipment
and ammunition mounts with refit classes A-D; engine/gyro/cockpit/actuators and
internal structure remain fixed derived facts (project-owner decision,
2026-10-03). P3 extends the pure validator (`domain/meklab.zig`), the refit
pipeline, persistence, queries and the Lab screen through their existing owners.
It adds no parallel lab/refit/persistence path, no RNG to construction, and no
rule outside classic BattleTech/CamOps (no hardpoint gates). The detailed
P3a/P3c/P3d prompts below are design references; `TODO.md` owns their delivery
order and the design-approval entry.

### P3a — Data-driven crit capacity and location rules

Grow `data/chassis.zon` with per-location critical slot counts per mek, so free
crits per location derive from data rather than `meklab.zig`'s uniform
`freeCrits`. Add a location-rule field to `PartDef` that replaces the hardcoded
jump-jet check with one owner; CASE (side torso) and AMS (head/torso) placement
rules expressed and tested; part entries follow when TechManual values are
sourced. No engine/gyro/cockpit/actuator part entries. The validator reads the
new per-location capacity and location rule and stays behaviour-preserving for
every existing catalogue design.

### P3c — Hull lifecycle

The hull-lifecycle subsystem: five new persisted entity families (`HullInstance`,
`HullLoadout`, `HullCombatRecord`, `MaintenanceEntry`, `HullOwnershipHistory`).
Every hull that enters the campaign becomes a persisted entity with its own
combat history, maintenance log, and ownership chain. Kills attributed to both
hull and pilot. Custom variants are loadout-only. Prerequisite: P3a.

- P3c.1 — Hull instance entity, loadout, and the Unit link (entity, migration, digest).
- P3c.2 — Combat records and dual kill attribution (battle aftermath, all participating hulls).
- P3c.3 — Maintenance log and repair/modify commands (cli.zig, failure-atomic).
- P3c.4 — Ownership chain and provenance (hull ownership history; current owner on the hull). The living faction/rival economy and conflict-governed market supply are P3e.
- P3c.5 — Company-generation seeded history (deterministic pre-campaign history).
- P3c.6 — Mech detail modal, queries, and verbs (queries.zig, TUI modal, cli.zig verbs).

Design: `docs/p3c-hull-lifecycle-design.md`; TODO.md owns delivery order.

### P3d — Construction editor and variant lifecycle

Implement the `docs/p3d-meklab-location-layout.md` UX in the Lab screen: a
per-location slot layout (eight location boxes, one row per critical slot,
markers/colours per slot kind, multi-slot weapon grouping with a part counter,
narrower arm boxes and no-actuator annotations). A cursor navigates location by
location; Enter on a free slot opens the parts picker filtered by weight
remaining, crits remaining and location rules; conflicts are refused inline with
the rule named. Variant lifecycle (create/name/save/delete a custom variant) is
commands defined once in `cli.zig` with refusal sentences, failure-atomic, with
new read-only `queries.zig` views. The read-only layout may ship first as a pure
TUI improvement; chassis-specific arrangements consume the P3a data.
Prerequisites: P3a, P3c. Gate includes both smoke scripts.

**Acceptance:** a player can edit a hull's loadout (weapons, equipment, ammo
within the rules), the lab quotes the correct A-D refit class and tech-time, a
saved custom variant survives save/load and appears as a buildable design, and
the per-location layout renders each chassis's structure and refuses an illegal
placement inline with the rule named.

### P3e — Mech economy (living rosters & market throughput)

The living mech economy layered on the P3c hull entities: every major faction and every
world merc company owns a finite pool of `HullInstance` records. Hulls are manufactured
slowly (each faction only builds the chassis it historically produces, the 3025 lostech
era), committed to battle from the pool, lost when destroyed, and transferred on salvage.
A faction with a surplus sells hulls onto the existing market; a faction under conflict
pressure (P4i `world_state`) replenishes its own roster first, so market supply tightens
with the war. A world merc company that loses too many hulls cannot meet contract battle-value
requirements and goes insolvent. The delivered P3e roster economy is mechs only;
Product completion P2 adds the separate conventional-vehicle and aerospace foundation
before those assets participate in NPC company reserves.

Two persisted roster families (faction rosters and merc-company rosters), current-owner
fields on `HullInstance` (`owner_type`/`owner_id`, complementing the P3c.4 provenance chain),
campaign-start seeding from the existing RAT (`data/tables/rat.zon`), battle-aftermath
roster draw/attrition/salvage, conflict-throttled monthly market surplus, and merc-company
insolvency. No chassis weight, faction composition or balance value is invented;
specifics are sourced from force sheets / TechManual at implementation. Prerequisite: P3c
(the hull entity and its ownership chain). Faction manufacturing data extends
`data/tables/factions.zon`, not a new data family.

Design: `docs/p3c-economy-design.md`; TODO.md owns delivery order. Sub-increments
P3e.1–P3e.7 (faction data; HullInstance owner fields; roster persistence; campaign-start
seeding; battle aftermath; market throughput; rival insolvency), the economy design
approval first.

P3e.4 delivered: at `create_commander`, every manufacturing faction (nonzero
`replenishment_hulls_per_year`) is deterministically seeded a hull pool of
`replenishment_hulls_per_year × faction_roster_seed_years` hulls drawn from the
RAT via `gen/roster_gen.zig`; orchestrated by `sim/roster_seed.zig` on the
dedicated `.rosters` RNG stream. P3e.5 subsequently seeds the PER pool and
world merc companies at campaign creation.

### P3f — Faction economic loop (wrecks, black market, merc & pirate lifecycle)

P3f closes the faction economic loop P3e opens: the P3e living rosters gain a
loss-and-replacement cycle and a dispersed black-market channel, and the world
merc and pirate populations become self-sustaining. One coherent stage — the
five features land together because each depends on the others. Prerequisite:
P3e (faction/merc-company rosters and HullInstance ownership). The delivered loop is
mek-only; Product completion P2 provides the separate vehicle and aerospace
reserve path. The full design is fixed in a design doc on approval; TODO.md
owns the design-approval entry and delivery order.

- **Lost-field wreck flow.** Losing the field on a pool-path battle lets the
  source faction or merc company recover up to `enemy_recovery_capacity` wrecks;
  the remaining wrecks become
  black-market listings dispersed across black-market worlds (not the origin
  world), each time-delayed by an `available_after: day_index`. The player sees
  them on qualifying worlds, but pirates and world merc companies buy
  competitively.
- **Black-market tier.** A planet attribute gates black-market availability,
  extending the 12C.17 fence mechanic rather than adding a parallel system. A
  listing carries a `planet_key` (dispersed at generation) and an
  `available_after` delay; `buyerEligible` derives access for the player,
  pirates, and merc companies.
- **Merc-company death and replacement.** When a world merc company goes
  insolvent (the P3e.7 rival-insolvency hook), its remaining hulls liquidate
  onto the market; a replacement company spawns with a generated identity and
  a logo not held by an active company, buying from the market and black market
  to field its configured roster. The delivered P3f.4 target is eight hulls
  with a 5M C-bill floor. Owner-approved follow-up work changes new campaigns
  to four active mek lances (16 meks), a 50M formation floor, shared-market
  replacement, player-equivalent operating costs, and active-contract
  protection; the active world merc-company count holds at 12. The scheduled
  identity work makes names and logo assignment campaign-wide unique. Founding
  and dissolution are campaign-log events, every hull a company loses leaves
  its roster when the battle's disposition resolves, and a replacement company
  holds a roster row from the day it spawns so the insolvency rule always has
  one to judge; `TODO.md` orders that work.
- **Pirate replenishment.** Pirates gain a small base
  `replenishment_hulls_per_year` constant (2-3, tunable) for opportunistic
  acquisition and also compete for black-market listings. The delivered model
  has one persistent PER faction roster, not individually named pirate bands;
  pirate-band insolvency and replacement are not part of P3f.
- **Logo picker (campaign wizard).** The campaign wizard gains a logo picker
  showing every logo in `data/logos/`; selecting one auto-fills the outfit name
  (title-case from the filename), complementing the existing emblem import
  (12.7/12.14). The 12 seeded world merc companies draw generated identities
  and logos at campaign start, excluding the player's pick from the logo pool.

Every constant, faction composition and chassis value is sourced at
implementation, never invented; new tunables land in `data/tables/tuning.zon`.

P3f.1–P3f.3 delivered: black-market data foundation (planet attr, listing
fields, schema v57, `buyerEligible`); lost-field wreck dispersal (enemy
recovery + black-market dispersal); NPC black-market competition + pirate
replenishment + per-buyer reach gating.

P3f.4 sim core delivered: merc-company lifecycle (`src/sim/merc_lifecycle.zig`:
`liquidateMercCompany`, `spawnReplacementCompany`, `buyHullsForCompany`,
`runMercLifecycle`); new `MercCompany` fields (`cbills`, `founded_day`,
`dissolved_day`, `logo_key`); schema v58; build-time logo catalog from
`data/logos/` (35 PNGs committed, generated `logos.zon`, `src/domain/logo.zig`
shim, `src/gen/logo_name.zig`); `mercCompanyEligibleAsOpFor` OpFor gate.
Leaderboard TUI (P3f.4b) and campaign-wizard logo picker (P3f.5) are delivered.
The remaining NPC-economy and world-contract work is ordered in `TODO.md`.

## Product completion P4 — Campaign operations and stories

Begins only after the ordered contract, test, data-verification, and P1–P3
work in `TODO.md`. P4 does not add pilot-level or hex-map combat. It makes a
deployment a deterministic operational story in which a commander selects
objectives, assigns scarce force capability, accepts uncertainty, and lives
with the local consequences.

The player loop is:

```text
contract briefing → choose an operation, intent and lance tasking
→ scout, move or delay → resolve the operation and any engagement
→ make post-action choices → alter the contract's finale, people and world
```

The current contract lifecycle, event inbox, battle orders, lance roles,
support assets, after-action reports, faction standing, local markets, and
structured log are the foundation. P4 extends them through shared domain rule
owners; it does not create a parallel command, event, battle, or report path.
Implementation follows the owning requirements in the coding contract, notably
rules 3, 7, 11-17, 45-53, 57, and 67-71; this design does not restate them.
The detailed P4a-P4i prompts below are design references only; `TODO.md` owns
their consolidated P4a-P4j delivery order.

### P4a — Narrative and operations foundation

Write and approve the design before implementation. It defines the line
between authored campaign content and procedural instantiation, the operation
lifecycle (briefing → available → committed → resolved → escalation → finale
→ aftermath), every turn-hold condition, content provenance, state ownership,
and migration behavior. Narrative content is authored game content; a
sourcebook citation is never invented for it. New balance values are labelled
`// TUNE` until verified or deliberately retained as play-tuning values.

- P4a.1 Add a typed, data-driven campaign-content model: arc archetypes,
  operation templates, intents, complications, escalation and finale
  templates, actor archetypes, rival archetypes, and world-state effects.
  Build validation checks stable keys, references, legal contract kinds,
  legal effects, and branch targets.
- P4a.2 Add operation state to `Contract`: selected arc,
  current beat, typed available/committed/resolved operation identities,
  operation history, escalation clocks, attached actors, relationship state,
  command-capacity state, and counters. Persistence and validation follow the
  contract's persistence rules.
- P4a.3 Create the owner modules for operation eligibility, operation
  quotes, resolution outcome bands, escalation-clock changes, and finale
  selection. Commands, ticks, battle setup, queries and persistence validation
  call these owners rather than reconstructing their rules.
- P4a.4 Add the deterministic, persistence, and failure-boundary coverage the
  coding contract requires for the new operation paths.

**Acceptance:** a contract can be accepted, saved, loaded, advanced and closed
with an operation history that explains how its final result came to be.

### P4b — Contract arcs and operations board

Each deployment receives a compact arc: arrival, complication, escalation,
climax and aftermath. An operation is the player-facing unit of deployment
play, not every calendar day or every random event.

- P4b.1 Add a contract briefing that states the employer goal, local
  pressure, opposition posture, known actors, current world state and known
  uncertainty. It is informative and never hides a command-only rule.
- P4b.2 Implement bounded operation choice. Each operation has a type,
  objective, location context, expected time, stakes, force-role needs, known
  and unknown risks, rewards, and follow-up branches. Declining an operation
  remains a real choice with an explicit clock, standing, opportunity or
  readiness consequence.
- P4b.3 Implement operation outcomes through a named outcome owner.
  Outcomes may change contract score, victory points, local state, actors,
  faction or employer standing, stock, fatigue, enemy force, and follow-up
  availability. Every result is recorded in the contract history and the
  structured campaign log.
- P4b.4 Deliver one complete vertical slice: a garrison/security
  `fracturing garrison` arc with a beginning, complication, escalation,
  finale and at least two materially different endings. It includes meaningful
  non-combat operations as well as engagements.
- P4b.5 Expose briefings, available operations, committed plans, arc
  progress, clocks and prior consequences in the Contracts query, REPL and
  TUI. Actionable rows carry typed operation IDs; the battle report identifies
  the operation that produced its engagement.

**Acceptance:** two contracts of the same kind can create different coherent
operational stories, and the player can identify why an engagement happened
and what it changed.

### P4c — Mission planning and objectives

The player selects what an operation is trying to achieve before the
autoresolver acts. Winning an engagement and accomplishing the operation are
separate results.

- [x] P4c.1 Add operation-scoped intents: preserve force, secure objective,
  break enemy, protect assets, secure intelligence, and recover personnel or
  equipment. Operation template, command rights and current state determine
  the legal set.
- [x] P4c.2 Define intent effects for battle score,
  victory-point weight, field-holding requirement, salvage access, local-state
  exposure, enemy-attrition contribution, ammunition/fatigue profile and
  post-battle follow-up availability.
- [x] P4c.3 Pass the committed operation context into battle setup. Scenario
  selection, enemy posture, score effects and recovery context consume that
  context; the AAR names the selected intent and whether it succeeded.
- [x] P4c.4 Apply command-rights constraints through the existing
  `CommandRights` owner: integrated command may mandate an intent, house or
  liaison command may limit it or penalize defiance, and independent command
  provides wider choice with its existing tradeoffs.
- [x] P4c.5 Add planning commands and views under the command rules; ROE remains a
  distinct risk posture inside a mission plan.

**Acceptance:** a force can preserve its hulls but fail the mission, or take
losses while securing an outcome that changes the contract campaign.

### P4d — Lance tasking

Standing lance roles remain doctrine. Tasking is a per-operation assignment
that decides how available lances serve that operation.

- [x] P4d.1 Add operation-scoped tasks: screen, main effort, reserve, escort,
  objective/security, recovery and recon. Training is never an operational
  task.
- [x] P4d.2 Define task eligibility. A lance must be operational,
  co-located, allowed by command rights and compatible with the chosen task.
  Recovery, escort and objective tasks require the actual force/support
  capability they claim to use.
- [x] P4d.3 Define task effects. Main effort adds combat power and exposure;
  screen/recon reduce surprise; reserve protects against a bad opening;
  escort protects convoy/support assets while reducing line power;
  objective/security improves operation success; recovery improves post-field
  recovery. No screen or command re-derives these effects.
- [x] P4d.4 Extend battle reports and operation outcomes with each tasked
  lance, task success, and material consequence, such as a reserve avoiding a
  rout or an escort preserving a convoy.
- [x] P4d.5 Add command/query/TUI/REPL support through the existing
  battle-orders planning surface. Tests cover fixed-seed outcome differences,
  command-rights refusal, and uncrewed, damaged or in-transit lance refusal.

**Acceptance:** companies with scouts, recovery assets, security, air cover
and reserves play differently even at comparable BV.

### P4e — Intelligence versus tempo

Before commitment, the player chooses whether to learn more, act immediately,
prepare, or spend time restoring readiness while the situation worsens.

- [x] P4e.1 Add operation-scoped intelligence state: known enemy-strength
  range, scenario risks, actor motives, enemy preparedness, local support,
  confidence and source. Intelligence is explicitly known or uncertain; it
  never reveals an unrolled outcome.
- [x] P4e.2 Add planning choices: reconnaissance, immediate advance,
  applicable ambush/defensive preparation, and delay for supply, repair, rest
  or diplomacy. Each has named time, resource, readiness and escalation
  consequences.
- [x] P4e.3 Make recon lances, comms, local actors, faction standing, command
  staff and completed operations contribute through location-sensitive rule
  owners. Asymmetric multi-HQ tests prove no unrelated HQ supplies an intel
  benefit.
- [x] P4e.4 Tie delay and tempo to arc-specific clocks: enemy preparation,
  civilian danger, political pressure, supply risk or rival influence. Good
  intelligence must create distinct opportunities, not only numeric bonuses.

**Acceptance:** the player can knowingly choose uncertainty, preparation or
speed, and later see the decision's consequence in both the operation record
and the AAR.

### P4f — Command capacity

Command staff and leadership create a limited, visible intervention economy
without becoming a second currency or a way to negate permanent loss.

- [x] P4f.1 Define a capped, named-cadence `CommandCapacity` resource. Its
  owner derives it from the company commander, relevant HQ command staff,
  comms, command rights and deployment conditions.
- [x] P4f.2 Add interventions that use existing capabilities: emergency
  reconnaissance, field-repair reprioritization, reinforcing a task,
  expediting local procurement/transport, medical evacuation, air-cover
  coordination and local-actor negotiation. Each requires the relevant
  personnel, assets, stock and location.
- [x] P4f.3 Define carry-over, refresh, cap and employer-reservation behavior.
  Integrated command can reserve capacity for employer demands;
  no intervention overrides a permanent-loss or command-refusal rule.
- [x] P4f.4 Show plan, resource cost, forecast, and spending in the operation
  record and AAR through the existing command path.

**Acceptance:** command personnel matter during a deployment, and spending
their attention on one problem prevents its use elsewhere.

### P4g — Escalation, consolidation and withdrawal

The existing press/consolidate, recovery, salvage and field-repair decisions
become part of the operation campaign rather than isolated battle aftermath.

- [x] P4g.1 Bind existing post-battle decisions to operation state and
  escalation clocks. Their answers change follow-up operations, enemy posture,
  readiness, local state or finale paths.
- [x] P4g.2 Add operation-level choices where the template permits: exploit
  success, consolidate gains, tactical withdrawal, redirect to a crisis,
  negotiate, or hand responsibility back to the employer.
- [x] P4g.3 Define distinct tactical withdrawal, operational withdrawal and
  contract recall rules. Each owns its eligibility, cost and consequences;
  contract recall continues to use the breach clause.
- [x] P4g.4 Add named, arc-scoped clocks only where needed: enemy initiative,
  local instability, civilian danger, employer patience, supply pressure and
  rival influence. Do not add a universal hidden doom meter.
- [x] P4g.5 Implement finale selection and resolution from arc state,
  operations, relationships, world state and clocks. A finale may be a battle,
  negotiation, evacuation, holdout, betrayal or withdrawal. It updates the
  contract result and persistent consequences through one resolution owner.

**Acceptance:** momentum matters: a success can tempt a costly push, and a
force-preserving retreat can remain strategically consequential.

### P4h — Persistent people, worlds and rivals

The deployment has memory outside its ledger. Returning to a world or meeting
a former actor should reflect the player's previous choices.

- P4h.1 Add contract-local actors: employer liaisons, officials, militia
  leaders, quartermasters, civilian organizers, smugglers, enemy officers and
  rival commanders. They have deterministic generated identity, archetype,
  faction, relationship and agenda tags.
  *(P4h.1-P4h.3 implemented as increment P4i: persistent actors +
  relationships; read-only display; recurrence; relationship adjustments on
  operation/finale resolution — see branch sim/p4i-actors-relationships)*
- P4h.2 Keep actors distinct from payroll `Person` records unless a named
  conversion rule turns an actor into a prisoner, recruit or employee.
- P4h.3 Add a narrow relationship model, such as trust, debt, respect and
  hostility. Every change has a recorded cause and affects only named owners
  for operations, intelligence, pricing, negotiation, recruitment or finales.
- P4h.4 Add bounded per-world state: security, civilian support,
  infrastructure strain, employer control and enemy influence. Named operation
  and finale effects change it; future contract generation, markets, support
  and intelligence consume it. Map and Contracts queries display the state and
  history without implying a fully simulated population.
  *(implemented as increment sim/p4i-world-state: persistent world_states map,
  schema v44→45, outcomeWorldDelta/finaleWorldDelta owners, read-only display
  on Map world-detail and Contracts active/history panes)*
- P4h.5 Add persistent rival companies with faction, doctrine,
  relationship, status and bounded history. They can take declined work,
  contest contracts, cooperate temporarily or interfere through visible,
  deterministic operations; they never silently remove player assets or void
  an accepted contract.
  *(P4h.5 implemented as increment sim/p4i-rivals: rival table, rivals.zig,
  rival_archetypes.zon, standing deltas on outcomes/finale, recurring carry-
  forward, Operations screen display, schema v46; committed 2026-10-02)*
- P4h.6 Add compact officer arcs for company commanders and selected lance
  leaders only. Their proposals, loyalty, task performance, promotion and
  retention use the personnel system rather than a bespoke story for every
  generated person.
  *(P4h.6 implemented as increment sim/p4i-officers: officer_arc table,
  officers.zig, performance deltas on outcomes/finale, recurring carry-
  forward, Operations screen display, schema v47; committed 2026-10-02)*
- P4h.7 Extend contract history, campaign summary and filtered logs with
  arc, finale, principal actors, key decisions, affected-world summary,
  recurring rivals and officer milestones.

**Acceptance:** returning to a world or encountering a former liaison, rival
or officer produces legible consequences from prior decisions.

### P4i — Content, balance and completion

Start with enough content to prove replayability, then grow content from the
validated framework rather than adding a second story system.

- [x] P4i.1 Add four further complete arcs after the P4b vertical slice:
  `aid under siege` for relief work, `enemy supply network` for raid/guerrilla
  work, `political evacuation` for extraction work, and `beachhead and
  breakthrough` for planetary assault. Each has at least two endings.
  *(shipped sim/p4j-arcs)*
- [x] P4i.2 Add operation variants for every major contract family and a
  bounded actor/rival archetype set. Content expansion changes data, not the
  operation engine.
  *(shipped sim/p4j-variants)*
- [x] P4i.3 Add reports for operation history, decision costs, world-state
  changes, actor/rival history, command-capacity use, and the visible answer to
  “what changed because of this operation?”
  *(shipped: operation report query (queries.operationReport) + Contracts 'G'
  binding; commit 10dbb02)*
- [x] P4i.4 Add deterministic campaign scripts for aggressive, cautious,
  intelligence-heavy, logistics-heavy and force-preservation play. Track
  completion, breach, hull loss, operation success, clock progression,
  capacity spending and ending distribution through test assertions.
  *(shipped sim/p4j-scripts)*
- [x] P4i.5 Complete the contract-required verification for briefing, planning,
  commitment, intervention, post-operation choice, and finale.
  *(shipped sim/p4j-verify: rule 67 sweep — seven new tests covering arcEligible,
  operationQuote, committedCombatOp, taskCapabilitySatisfied, lanceTask,
  operationTempoMods, and the intervention triple)*
- [x] P4i.6 Update `ARCHITECTURE.md`, `GAMEPLAY.md`, `docs/tui.md`, TUI mockups
  and the roadmap only when the corresponding behavior is live.
  *(shipped docs/p4j-sync)*

**Acceptance:** the game supports replayable, legible deployment stories whose
choices affect force readiness, money, people, contracts, worlds and future
opportunities without leaving the mercenary-command fantasy.

## Product completion P5 — The desk is a game

Begins after P2i. P5 adds no fidelity for its own sake: the simulation is deep
enough. Every P5 item answers three questions before it is scheduled: what
decision does the player make with it, how often, and what happens if they get
it wrong. An item without a good answer is cut or deferred. P5 does not add
pilot-level or hex-map combat, and it creates no parallel command, event,
battle, report or currency path; every item consumes the existing owners
(contract rules 3, 7, 20–24). New balance values are labelled `// TUNE`.

The player loop after P5:

```text
ambition → negotiate a contract against rivals → deploy
→ turn = the next thing that needs the commander
→ operation: intel, tempo, tasks, intent → staged battle with interventions
→ situations with actors whose memory outlasts the contract
→ payday with runway → grow reach, or go home and rest
→ world, rivals, people and employer remember → the next contract is different
```

**Order.** P5a, P5b and the P5c slice ship first, as separate branches, into
one playable vertical slice on a single garrison arc. A playtest gate follows:
John plays the slice before P5d is dispatched. If the slice is not fun, P5d
onward is redesigned here before it is scheduled. `TODO.md` owns the delivery
order.

### P5a — Time: the turn is the next stop

The daily tick is the simulation unit and does not change; `tick.advance`
already loops day by day and stops on an unread after-action, an unanswered
battle decision or a contact window. P5a changes the player's unit of time to
"until something needs the commander".

- P5a.1 Add an advance-until-stop command with a day cap (`// TUNE`, 90 days
  initially). It is a new command beside `advance_days`, whose semantics do not
  change. One owner in `checklist.zig`, beside `turnHold` and
  `contactOpenedToday`, decides what stops time; `tick.advance` consults it
  after each day and `commands.Result.stopped` names the reason.
- P5a.2 Stops inside a contract: the existing holds; the contact window; an
  operation becoming available or an arc beat landing; an inbox decision with
  options arriving; the day before any unanswered decision would default;
  payday; contract end, arrival on world or an employer notice. Battle orders
  are confirmed at contact before an engagement resolves; skipping them is no
  longer a silent default.
- P5a.3 Stops at home: payday and the board refresh; a company or shipment
  arriving; a queued construction project or a structural bay job finishing; a
  rare hull listed inside the rings; a personnel event (retirement, resignation,
  recovery); any inbox item.
- P5a.4 Everything else is a notice. Notices accumulate in the existing digest
  and the stop screen shows them as "since you last looked". No bay completion,
  delivery or routine recovery stops time on its own.
- P5a.5 The stop screen names the reason and opens the relevant screen, as the
  client already opens an after-action report. When nothing is coming it says
  so in one sentence: no contract, nothing building, next stop is payday on
  the date shown.
- P5a.6 `n` in the TUI binds to advance-until-stop. One day and one week remain
  explicit keys; the REPL verb takes an optional cap.
- P5a.7 An auto advance never crosses a decision deadline. The cautious default
  happens only when the player explicitly advances past it; the test proves a
  90-day advance with an open decision stops the day before its deadline.

**Acceptance:** a quiet garrison month is four to six stops, a home month
between contracts is one or two, and no decision defaults during an auto
advance.

### P5b — The battle you can touch

The autoresolver stays hands-off at the pilot level; it gains pauses at the
command level.

- P5b.1 A battle resolves in named phases: contact, decisive, pursuit or
  withdrawal. Each phase is a deterministic slice of the existing battle model
  under one seed; no second engine, no re-rolled outcome.
- P5b.2 Between phases the turn pauses on a phase report with recomputed odds
  under the current orders. The interventions are the existing ones: commit a
  reserve-tasked lance, change ROE, call air cover, tactical withdrawal, and
  the P4f command-capacity interventions. Each names its cost and the lance,
  asset, stock or capacity it needs, and refuses with the reason when it is
  missing.
- P5b.3 The after-action report narrates the phases and names each
  intervention and what it changed; the operation record and campaign log keep
  the same. Integrated command may lock interventions the employer reserves.
- P5b.4 Fixed-seed tests prove a phase-two reserve commit produces a different
  outcome from standing pat, and that a phase-one withdrawal preserves hulls at
  the cost of the field. Refusal tests cover an uncrewed reserve, spent
  capacity and a locked intervention.

**Acceptance:** a battle is three or four decisions with the player's hulls at
stake, and a player can lose a mek because they held when they should have
pulled back.

**Delivered in P5b.1:** P5b.1 in full; from P5b.2 the pause, the phase report
with recomputed odds, the ROE change and tactical withdrawal; from P5b.3 the
phase narration in the AAR and campaign log and the employer's ROE lock; from
P5b.4 the phase-one withdrawal fixed-seed test. **Delivered in P5b.2:** reserve
commit, air cover and the command-capacity interventions at the contact pause,
each with its cost, what it needs and its refusal (air cover grounded by the
weather; the employer's integrated command reserving reinforcements and air
cover); the AAR, campaign log and operation record naming each; the
reserve-commit fixed-seed test and the uncrewed-reserve, spent-capacity and
locked-intervention refusal tests. P5b is delivered in full.

### P5c — Situations, not events

The contract event decks (`contract_events.zig`) apply flat stat deltas that
nothing reads back. P5c replaces them with situations owned by persistent
actors (P4i), so a choice is remembered.

- P5c.1 A situation is owned by an actor archetype: liaison, governor,
  quartermaster, smuggler, militia leader, enemy officer or rival commander.
  Fewer situations per month than today's events, higher stakes, and every
  option costs something concrete and named; no option is free.
- P5c.2 Options set typed flags on the actor relationship and the world state,
  not only stat deltas. Later situations, salvage disputes, local pricing,
  intelligence quality, recruitment and the finale read those flags through
  the existing relationship and world-state owners. No new currency.
- P5c.3 Callbacks: an actor met again on a later contract opens with a
  situation that cites what the player did, and the log line says why it came
  up.
- P5c.4 Slice content: three situations on the garrison arc with at least one
  callback inside the same contract. Full content expansion is data, after the
  playtest gate; the event decks are retired deck by deck as their situations
  land, never both firing for the same beat.

**Acceptance:** the same contract played twice with opposite choices produces
different situations, prices and a different finale, and the player can read
why.

**Delivered in the P5c slice:** P5c.1 with the slice's content — three
situations on the Fracturing Garrison arc (garrison and security duty), owned
by the black-market contact (the crates; the contact's return) and the militia
commander (the drill), each option naming its cost from a closed subset and
none free; P5c.2's consumers later situations, local pricing and the finale,
through typed actor and world flags and their owners (a trained militia opens
*Garrison Holds — the Town Stands With It*); P5c.3 within the contract only —
the contact returns because you bought their crates, and the inbox and log say
so; P5c.4, with the monthly deck retired on arcs that have situations. The
acceptance runs as a fixed-seed test. What remains, owned by "P5c content
expansion" in `TODO.md`: intelligence quality and recruitment as flag readers,
callbacks across contracts, content for the other arcs, and the weekly deck.

### P5d — Rivals and pressure

P5d owns the NPC merc-company work previously listed in `TODO.md` under its
own names. The scope of each item is unchanged; P5d adds one rule to each so
the player sees it. Nothing pushes back today, and expansion and money cannot
matter until something does.

- P5d.1 Conflict-first world, designed in `docs/p5d-conflict-world-design.md`
  (§A–§K). Every contract comes from a persisted, employer-backed world
  conflict between named powers and personages, with a timeline fixed when it
  opens; positions post per side from that timeline, and the opposition is
  built from the defender's local force, the aggressor's house force and the
  merc companies committed and present on the battle day. NPC companies travel
  under the player's travel rule, hold commitments with a named employer and
  mandate, and are never counter-hired by the player's acceptance; garrison
  and cadre are the standing-duty exception whose threat comes later. Politics
  progresses without the player, and news surfaces within 100 ly of a player
  presence. Added rule kept: NPC companies bid on the positions the player
  sees; a filled position says who and at what price, and a lost bid names its
  cause (rating, standing, price or arrival). Increments in dependency order:
  - P5d.1a personage record: procedural planetary rulers and faction leaders,
    the `.politics` stream, REPL `who`.
  - P5d.1b who's-who surface: TUI modal and query rows with provenance.
  - P5d.1c personage relations: kin, liege, rival, ally and grudge.
  - P5d.1d canon and authored rows: `personages.zon` with provenance,
    validator, fixtures and corpus report; Sarna facts re-verified.
  - P5d.1e conflict record: monthly schemes open conflicts with the timeline
    and local and strike forces; NPC-only resolution; the board is unchanged.
  - P5d.1f board from conflicts: offers only from conflicts, with side,
    on-station and close days; `TooLateToArrive` and `OppositeSide`.
  - P5d.1g news reach and Newswire.
  - P5d.1h NPC operating base and location (after P5d.2, P5d.3 and P5d.4b).
  - P5d.1i and P5d.1j are replaced by P5d.4 R11 (decision P5): an NPC hire is
    a contract of the player's type, taken from a conflict's posted position
    by the NPC company's force, travelling, paid and released under the
    player's rules.
  - P5d.1k present forces are the opposition; the counter-hire is deleted.
    P5d.5 follows it.
  - P5d.1l defender reaction and late hiring (delivered): every backed
    contract fights from its conflict's strike day; a threatened conflict's
    defender and, on each 1st, an open conflict's losing side hire merc
    companies that can arrive in time, each hire with its cause; schema v92.
  - P5d.1m quiet-contract threats (delivered): on each 1st a standing need
    held on station may draw a pirate or grudge threat, a travelling child
    conflict (`parent_conflict`) whose companies come on contract; a
    `[threat]` notice and a stop on its discovery; the garrison faces its
    strike force and companies from the strike to its resolution; a threat
    and its need are one war for `OppositeSide`; schema v93.
  - P5d.1n.1 scheduled beats (delivered): each offensive conflict draws its
    first beat 20 to 40 days after its strike and the next from each beat
    while its fighting runs; a beat reinforces, attrits or turns a lance of
    one side's force from the `political_events.zon` `beats` list; every
    held position it moves follows with one `[opposition]` line to each
    player contract; each beat is a persisted record holding its sentence,
    and news under G1; schema v94.
  - P5d.1n.2 intrigue (delivered): a deposing template's aggressor win
    deposes the world's governor and seats a procedural successor, the
    losing governor swears a grudge against the winner, and the player's
    own contracts move the side personages' standing; on each 1st up to two
    intrigues (a grudge sworn, a marriage pact, an alliance broken, a
    governor removed by its liege) from the `political_events.zon`
    `intrigues` list, each a persisted record holding its sentence and,
    under G1, personage-only news; the who's-who shows former governors,
    standing and history; schema v95.
  - P5d.1o competition (delivered): NPC bids fill positions. On its posting
    day a hiring side of an offensive conflict draws a bid on `.politics`;
    on the fill day the cheapest merc company that can still arrive takes
    the side's position as an ordinary NPC contract, or the bid lapses; on
    each player board the first offer of that side it beats stays visible
    as filled, naming who, at what pay and why (price, arrival, standing or
    rating), and accepting it is refused `PositionFilled`; schema v96.
  - P5d.1p political decisions in the inbox.
- P5d.2 NPC merc-company identity: unique company names across the campaign;
  assign each unused logo once before creating any logo-less company, then
  leave `logo_key` empty and continue with collision-free generated names. NPC
  logo display remains deferred.
- P5d.3 NPC merc-company lifecycle visibility and hull disposition: log every
  merc company founding and dissolution as a campaign-log event; an enemy hull
  cored on a pool-path battle leaves the losing company's roster when the
  battle's disposition resolves (the cause of the stale active hulls seen in
  play is unverified; a regression test comes first); a replacement company
  holds a roster row from spawn so `mercCompanyInsolvent` always has one to
  judge. Player financing is out of scope.
- P5d.4 NPC companies run on the player's systems, designed in
  `docs/p5d-conflict-world-design.md` §L (decisions P1–P7): each NPC company
  owns units, forces, people and a base HQ of the player's kinds, and every
  player system — battle damage, wreck custody, field and mechbay repair,
  procurement, sale, contracts and travel, upkeep and solvency — runs on
  them, with NPC choices (bands, doctrine, what to buy, sell or repair
  first) as policy that only calls player owners. No NPC-only copy of a
  player rule exists. The owner-approved new-campaign target of 12 companies
  with 16 active mechs and 50M C-bills at `band_4` is kept; an NPC company
  folds by the player's solvency rule (P6) and liquidates through the
  player's sale owner. Added rule kept: a rival based on or present at the
  player's world can recruit a discontented person from the player's roster
  through the existing retention rules; the departure names the rival
  (P5d.4k). Delivered so far: P5d.4a paid black-market buys, P5d.4b roster
  bands, P5d.4c dissolution safeguard (replaced by P6 in R12). The parity
  increments, in order:
  - R1 outfit ownership: every unit and force carries its owner; every
    player walk is player-scoped; commands refuse another outfit's ids;
    schema v78.
  - R2 NPC hulls are units in the company's own force.
  - R3 per-hit battle damage on both sides.
  - R4 wreck custody parity.
  - R5 NPC crews as people.
  - R6 NPC base HQ and treasury.
  - R7 field repair parity.
  - R8 mechbay parity.
  - R9 procurement parity.
  - R10 sale parity.
  - R11a contract ownership; R11b NPC contracts and travel (replaces P5d.1i
    and P5d.1j).
  - R12 operating costs and solvency.
  - R13 NPC policy growth (upgrades, the cash-pressure ladder, earned air,
    promotion).
  - P5d.4k co-located recruiting (delivered): a player person who resigns
    after their notice is recruited by the lowest-id undissolved company
    based on or standing on their world (`posture.personWorld`,
    `rivals.recruitingCompanyOn`), and the `[turnover]` line names it;
    retention rules, severance and every company's state unchanged; no
    schema step. P5d.4l
    NPC artillery does not: John's choice (2026-12-10) is no, not at this
    time. Reschedule only on explicit dispatch.
- P5d.5 NPC contract and battle parity: committed companies fight their real
  roster, choose doctrine-based withdrawals, concede or breach when unable to
  field, and never produce zero-vs-zero victories. Added rule: a rival met as
  opposing force is named in the briefing and the after-action report, and its
  standing moves. Delivered: P5d.5a unable to field (an engagement in
  which the player fields nobody is conceded even when the enemy forfeits, so
  nothing fielded on either side is never a victory; the player's
  combat-ineffectiveness clock runs for every NPC contract on station,
  quietly, and past the grace window breaches it by the player's recall rule
  with the player's own effects omitted, the company leaving the forces
  present that day and a player holding the other side told by one
  `[opposition]` line; no schema step), P5d.5b the rival met (a battle
  report records the merc company an engagement was fought against and the
  rival on the contract that names it, a concession after the company was
  drawn included; the AAR and the after-action sheet name both, the rival's
  standing moving each engagement by the operation scale through the
  battle's combat band; the battle orders and the active contract name the
  rival beside its company; schema v90 with its v89 → v90 migration),
  P5d.5c doctrine-based withdrawal (a merc company the player meets fights
  under the rules of engagement its doctrine picks — aggressive and
  honorable hold, attritional standard, cautious and opportunist cautious —
  its employer's integrated command forcing hold, through the player's own
  ROE rules: its ROE roll counts against the player's contact and decisive
  rolls and a lost fight costs its line that ROE's share, the field staying
  the player's rule; the AAR and the after-action sheet name a company's ROE
  other than standard and each rolled phase's enemy ROE term; schema v91
  with its v90 → v91 migration), and P5d.5d NPC engagements (every NPC
  contract on station that faces a threat fights its own engagements on
  the player's schedule, in the daily tick on the merc companies' `.rivals`
  stream, against what the player's routing gives its side — the companies
  on station on the other side in turn, each with its own units
  (NPC-vs-NPC), else the house or local force — its line by the player's
  side owner without the player's field logistics, under its doctrine's
  ROE and the unattended orders; hits, casualties, wreck custody and each
  company's repair push by the player's owners, quietly; no schema step).
  Both sides hire (P5d.1l), so company against company is reached in play
  with no further code. P5d.5 is complete.
- P5d.6 Employer patience: breaches and refused integrated-command mandates
  lower a house's willingness to post to the outfit. A house can drop the
  outfit from its board for a period; the Contracts screen shows the reason
  and the date it lifts.
- P5d.7 Runway on the Desk: months of cash at the current burn, derived from
  the ledger's authoritative totals. Below a `// TUNE` threshold it shows red
  and the stop screen says so.

**Acceptance:** the player can lose a contract they wanted, lose a pilot to a
competitor, be dropped by an employer, and see insolvency coming three months
out.

### P5e — People as a cast

- P5e.1 Officer arcs (P4h.6) become active: a distinguished officer makes
  proposals (promotion, a specific hull, a lance of their own, leave); a failing
  one asks to be relieved or resigns. Proposals arrive as situations in the
  inbox and resolve through the personnel system.
- P5e.2 One bounded want per person at a time, from a short typed set, read by
  the existing retention and morale owners. Granting a want costs something
  real; refusing it is remembered.
- P5e.3 A named death or capture produces a situation for the commander and a
  reaction from the lance through the existing morale and relationship owners.
- P5e.4 The hiring hall shows people, not stat rows: each recruit carries one
  strength, one flaw and one want, and the record says where they came from.

**Acceptance:** the player knows three people on the roster by name and would
change a plan to keep one of them alive.

### P5f — Negotiation as play

- P5f.1 The one-round `negotiate` verb becomes a bounded haggle with the
  employer actor over pay, salvage, command rights, transport, support and
  advance. The command office and faction standing set the room; rounds are
  limited and each round can harden the employer.
- P5f.2 Rival bids (P5d.1o) set the clock: a contested offer closes sooner, and
  the board says so.
- P5f.3 Signed terms show the consequences they imply: salvage rights change
  what the recovery task may keep; command rights change which intents are
  legal.

**Acceptance:** two players signing the same offer end up with different
contracts, and a bad negotiation is felt at the finale.

### P5g — Reach, not capacity

Expansion today buys capacity that nothing demands. P5g makes an HQ something
the player wants and something that can be taken.

- P5g.1 HQ tier and facility levels gate access: which employers post to the
  outfit, the contract tier visible on the board, and which markets list rare
  hulls. Capacity growth stays but is no longer the reason to build.
- P5g.2 Founding a field HQ is a charter from the local house, granted by the
  world's planetary ruler personage (P5d.1a), with obligations: a garrison
  expectation, a tithe or a right of first refusal. Breaking it is a standing
  hit the charter screen shows before the player signs.
- P5g.3 Home and field HQs are raidable. Pirates or a hostile rival can strike
  a lightly garrisoned base; the depot company and the reserve fight it with
  the P5b battle. The raid is a conflict against the player's HQ with a
  travelling aggressor and the P5d conflict timeline; the raid warning is a
  stop (P5a) on the conflict's discovery day (D17). Depends on P5d.1m.
- P5g.4 Forward-depot stocking, as designed in its own section below,
  unchanged, delivered here because a contested, raidable field HQ is the first
  thing that makes a stocked shelf matter.

**Acceptance:** the player builds because something they want is locked behind
it, and defends what they built because it can be taken.

### P5h — Ambition and ending

- P5h.1 The new-campaign wizard offers one ambition from a short set: clear the
  founding debt, reach regiment strength, land a long-term house contract, or
  settle a named grudge (a personage grudge relation, P5d.1c). Its milestones
  show on the Desk.
- P5h.2 Each ambition has a final contract or finale and a scored campaign
  summary. The campaign can continue afterward, but it has an ending.
- P5h.3 Contract history, the campaign summary and filtered logs extend as
  P4h.7 describes, with the ambition's milestones added.

**Acceptance:** a new player can answer "what am I trying to do" after the
first stop.

### P5i — Desk, TUI and data

- P5i.1 Desk quarterly P&L report: outfit-wide calendar-quarter index and
  drill-down modal using the ledger's authoritative income, expense and net
  totals, shown beside the runway number (P5d.7).
- P5i.2 TUI command parity, as designed in its own section below: coverage
  matrix first, then the F6 ship form's HQ destinations, the F2 found modal and
  the F7 `link` and `assignco` keys. The P5a stop screen and the P5b phase
  report are rows in the matrix.
- P5i.3 Per-location armor data accuracy: John's choice (2026-12-10) is
  not at this time. Do not design or schedule it while other roadmap items
  remain. If later dispatched, the 8 front and 3 rear-torso armor values
  per mech come from the MegaMek 3039u MTF files
  (https://github.com/MegaMek/mm-data/tree/main/data/mekfiles/meks/3039u)
  for all 64 `data/chassis.zon` mechs, cross-checked against ammo-slot
  placement, and are stored per location on the P3c hull instance, so it
  needs schema and domain changes. Re-encode, not copy, the GPL source
  (as 12B.9). Design here first. Reschedule only on explicit dispatch.

**Deferred, unchanged except the choices below:** P2b–P2d battle armor,
not at this time (John, 2026-12-10); do not stop for the era expansion.
Distribution and packaging, not scheduled; Stage 13 graphical client,
icebox. The const-view read path is a feasibility review after every other
roadmap item is complete, not a stop and not an implementation dispatch.
No other open item is cut; P5 changes their order and, for the NPC chain,
requires that the player sees it.

## Forward-depot stocking — field HQ logistics

A founded HQ opens with facilities and nothing on the shelf (`founding.prepareHq`).
Stock reaches it only by a typed `ship` from another HQ: keep-stocked lines order
from the catalogue against the destination HQ's own treasury, the resupply policy
serves deployed companies, and `tick.bestSupplyHq` sources *from* a stocked field
HQ but nothing stocks one. This section is the design for the other direction.

- **Keep-stocked sources from the network first.** A keep-stocked line at any HQ
  is filled, in order, by a shelf transfer from another HQ that can cover the
  shortfall through `network.routeBetween` (the same quote-aware selection as
  `tick.bestSupplyHq`, applied to HQ destinations), then by the catalogue order
  it places today. The sending HQ pays the freight, as the resupply policy's
  shipping treasury does; the catalogue fallback keeps paying from the
  destination HQ. No treasury rule changes: the top-up policy remains the way to
  fund a field HQ.
- **Failures surface the day they happen.** A keep-stocked or resupply line that
  cannot ship logs once per line per failure cause (not once a week) and the
  F6 Supply inbound pane lists the failed line with its reason while the cause
  stands. The refusal for a warehouse running at effective level 0 names the
  staffing shortfall and the HQ screen's `S` remedy, not only `StorageFull`.
  The effective-level rule (ARCH §9.4, `Hq.effectiveFacilityLevel`) is unchanged.
- **Links are visible.** `queries.hqLinks` rows appear on F6 and F7 with each
  link's level and tons/week, and an unlinked pair shows the level-1 charter
  cap (`logistics.linkTonsPerWeek(1)`). A `NoRoute` refusal above that cap
  names the cap and offers the link form; `link` gains a key (see TUI command
  parity).
- **Founding warns.** The F2 found flow and the F7 HQ screen say that a new
  field HQ has no stock, no funds and a warehouse that runs at level 0 until
  staffed, pointing at `S`, the top-up policy and keep-stocked lines.

Delivery updates `ARCHITECTURE.md` §9.5 and `docs/tui.md` in the same change.
No new tunable; existing freight, throughput and treasury owners are consumed,
not duplicated. `TODO.md` owns the order. Scheduled as P5g.4.

## TUI command parity — every verb a key and a modal

The `:` command line is a scripting surface, not the only route to a verb.
Every verb in `cli.verbs` that acts on campaign state has a screen key that
opens the existing picker, amount, text or confirm widget (contract rule 36) and
sends the same command through `execResult`. Known gaps at the time of writing:
`ship` from F6 targets only a company (`s` opens a company picker; HQ→HQ
shipping exists only as `:ship … hq:A hq:B`); `found` (F2 `f`) fills the command
line instead of opening a modal for the HQ name, with the site and the founding
cost shown; `link` and `assignco` have no key.

- **Coverage matrix first.** The first deliverable is a table of every verb
  against the F1–F10 key tables in `docs/tui.md`: keyed with a modal, keyed but
  command-line only, or unkeyed. The matrix lives in `docs/tui.md`; later
  deliverables close rows from it. Artillery verbs stay with P2i's dedicated
  controls and are listed, not closed, here.
- **Ship form takes HQ destinations.** The F6 `s` destination picker lists HQs
  as well as companies; the emitted command is the existing `ship` verb with an
  `hq:` destination.
- **Found modal.** F2 `f` opens a text form for the HQ name with the world and
  `tuning.hq.founding_funds` shown, then sends `found_hq`.
- **`link` and `assignco` keys** on F7, through an HQ picker (and a level form
  for `link`).

Each verb row closed updates `docs/tui.md`'s key tables through the generated
reference (rule 39); the matrix is the tracker, `TODO.md` the order. Scheduled as P5i.2.

## Distribution and packaging — not scheduled

A design-discussion note, not a committed deliverable: cross-platform build and
distribution. GitHub Actions CI building release artifacts for macOS, Windows and Linux;
binary bundling with application icons; a macOS `.app` bundle; a Windows installer; and
published GitHub Releases. The runtime already resolves its loose files through
`src/tui/paths.zig` and ships via `zig build … --prefix dist` (CLAUDE.md), so this is a
packaging and automation design, not a code-architecture change. Reschedule only on
explicit owner dispatch; its design would be fixed here first.

## Later / icebox
Edge points in play, audio beyond the music player, Stage 13 graphics.
(Era progression, black market, mod support and turnover moved into
Stage 12C.)
