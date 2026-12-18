# TODO

Authorized Features lists explicitly authorized work: checked entries are delivered;
unchecked entries remain pending. Not scheduled lists unapproved or deferred work.
One cohesive package per branch; it lands before the next starts (CLAUDE.md).
A package has one primary invariant or subsystem outcome.

## Authorized Features

- [x] P2v-a conventional data and provenance: replace the static catalogue with
  verified source facts and pinned source-path provenance.
- [x] P2v-b conventional market and vehicle parity: replenishing vehicle/fighter
  offers, player acquisition, ownership persistence, and vehicle
  readiness/repair/battle/salvage parity.
- [x] P2v-c aerospace combat parity: fighter battle, damage, ammunition, salvage,
  AAR, and verified aerospace repair behavior.
- [x] P2v-d NPC conventional procurement: mek-first vehicle substitution for line
  lances, aerospace procurement for air lances, and replenishing conventional
  reserves without changing the later 16-mek readiness target.
- [x] P2-design battle-armor/artillery design approval (P2a).
- [ ] P2-battle-armor (P2b-P2d): deferred because Inner Sphere battle armor is
  unavailable in the 3025 campaign era. It requires an explicitly approved
  campaign-era expansion beyond 3025, pinned MegaMek GitHub records verifying
  each candidate's actual later introduction date, and full P2a research before
  a separately approved implementation plan; verified domain facts,
  acquisition/attachment, crewing, readiness, and persistence. John's choice
  (2026-12-10): not at this time. Do not stop to ask for the era expansion.
  Reschedule only on explicit dispatch.
- [x] P2e artillery domain catalogue: verified Mobile Long Tom construction
  facts, provenance, calculated BV/cost, and static artillery category.
- [x] P2f artillery acquisition and attachment: Mobile Long Tom ownership,
  market acquisition, placement, transport, and persisted formation identity.
- [x] P2g artillery operations: crewing, readiness, reloads, repairs, supply,
  operational persistence, and truthful existing personnel/shared-bay views.
- [x] P2h artillery battle effects: atomic engagements, firing/ammunition,
  carrier casualties/recovery/disposal, persistent reports and existing AAR panes.
- [x] P2i artillery REPL/TUI/query surfaces: dedicated controls and panels;
  battle-armor UI remains deferred with P2b-P2d.
- [x] P5a time, the turn is the next stop (ROADMAP P5a): advance-until-stop
  command with a day cap beside the unchanged `advance_days`; one stop owner in
  `checklist.zig`; stops inside and outside a contract as listed; notices batch
  into the digest; the stop screen names the reason and opens the screen; `n`
  binds to it; an auto advance never crosses a decision deadline.
- [x] Phase-atomic daily tick (rule 17): `advance` and `advance_until_stop`
  return an error only with the campaign exactly as before the command (a
  campaign backup taken at the start and restored on error, with rule 17
  retry semantics: a retry reruns the command from that campaign);
  `advance`'s zero-day fold is a typed `.bankrupt` success. Closed
  docs/contract-exceptions.md "Advance commits partial days".
- [x] P5b.1 the battle you can touch (ROADMAP P5b): phased autoresolve (contact,
  decisive, pursuit or withdrawal) under one seed; a pause between phases with
  recomputed odds and the existing interventions (ROE, tactical withdrawal);
  AAR names each phase; fixed-seed and refusal tests.
- [x] P5b.2 the battle you can touch (ROADMAP P5b): the existing interventions
  (reserve commit, air cover, command capacity); AAR and operation record name
  each intervention; fixed-seed and refusal tests.
- [x] P5c situations slice (ROADMAP P5c.1–P5c.4): actor-owned situations with
  typed flags on relationship and world state; three situations on the garrison
  arc with one callback inside the contract; the matching event deck retired.
- [x] Playtest gate: John plays the P5a–P5c slice on one garrison contract before
  P5d is dispatched. If it is not fun, P5d onward is redesigned in ROADMAP.md
  before scheduling. P5a's stop cadence measures one to four stops per garrison
  month on seed 4200 against ROADMAP P5a's four to six, for John to judge in
  play; ROADMAP P5a.2's operation-available or arc-beat stop is not yet
  implemented.
- [x] P5d.1 conflict-world design: `docs/p5d-conflict-world-design.md` designs
  the conflict-first world (§A–§K) and NPC company operations (§L), maps every
  clause of the former P5d.1 and P5d.4 entries to an increment below, and
  records decisions D1–D29.
- [x] P5d.2 NPC merc-company identity: company names are unique across the
  campaign, a collision taking a Roman-numeral suffix (`merc_identity.unitName`);
  each catalog logo goes to one company at most, and once none is left new
  companies are founded logo-less under collision-free names
  (`firstUnusedLogo`). NPC logo display remains deferred.
- [x] P5d.3 NPC merc-company lifecycle visibility and hull disposition: every
  merc company founding and dissolution (with its cause) is a `[merc]`
  campaign-log line; a held field with no salvage claim strikes the destroyed
  drawn hulls off (`finalizeDestroyedWreck`), the stale-active-hull defect its
  regression reproduced; every merc company holds a roster entry from creation,
  durable when empty, so `mercCompanyInsolvent` judges a replacement that
  bought nothing. Lost-field recovery is unchanged; player financing is out of
  scope.
- [x] P5d.4a paid NPC black-market buys: merc black-market draws debit the
  listing price in the hull-transfer commit and take only a known chassis the
  company still needs (`rivals.mercCompanyNeedsHull`, shared with the lifecycle
  buy) within its remaining cash, the unpaid-draw defect its regression
  reproduced; pirates are unchanged.
- [x] P5d.4b NPC roster bands: every merc company carries a band from the
  validated `merc_bands.zon` (`merc_band.zig`; schema v68 `band_key`); the 12
  seeded companies are drawn 3/4/3/2 across four bands, each with four lances
  (16 meks) and its band's capital (50M at `band_4`); fill-to-target, the paid
  black-market draw and OpFor readiness read the band target, vehicles fill
  the line only below `band_4`, and replacements start at `band_1_2` with its
  capital (D23–D25, R1).
- [x] P5d.4c NPC dissolution safeguard: a merc company dissolves only on cash
  below zero, 12 whole months below its band's line since its recorded
  `understrength_since` (schema v69) and no active commitment (a rival on a
  running contract, C1), with that cause in its log line; low BV alone no longer
  dissolves, so none dissolves in play until NPC costs land (C2).
- [x] P5d.1a personage record: `create_commander` seats a procedural ruler on
  every hiring world and a leader on the capital of every hiring faction but
  `PER` (P1), drawn on a new `.politics` stream and persisted at schema v70,
  with a load that refuses a dangling or missing seat; REPL `who` lists them
  with their provenance label (D6, D7).
- [x] P5d.1b who's-who surface: `w` on any F4 offer, active or closed contract
  opens a read-only who's-who sheet (world governor, employer leader, enemy
  leader, each with its provenance label; a dim line for an empty seat), and
  REPL `who <contract id>` prints the same rows.
- [x] P5d.1c personage relations: every ruler owes its leader fealty (its
  loyalty), same-faction namesakes are kin (K1), and rulers within 60 ly may
  draw a rival, ally or grudge (R1 (relations)), drawn on `.politics` after the
  personages and persisted at schema v71 with a load that refuses a dangling
  endpoint; `who <world>`, `who <contract id>` and the F4 sheet show them (S1).
- [x] P5d.1d canon and authored personages: a 3025 start seats 20 canon and
  24 authored figures from a validated `personages.zon` in place of their
  seats' procedural rulers and leaders (heirs, family and officials too),
  with no provenance shown anywhere in the game UI; schema v72 with a
  transactional v71 → v72 migration; Sarna credited in the README.
- [x] Founding offer start year: a campaign founded in any start year stamps
  its founding artillery offer with that year, so its day-0 save loads and the
  offer can be bought on day 0.
- [x] P5d.1e conflict record: on each 1st, schemes from 12 validated
  `political_events.zon` templates open conflicts with the §A timeline and
  local and strike forces, which are discovered, fought and resolved
  NPC-only, moving their worlds; REPL `conflicts` and `[politics]` log
  lines; the board is unchanged; schema v73 with a chained v71/v72 → v73
  migration.
- [x] P5d.1f board from conflicts: every offer is posted daily by an
  offensive conflict or a ruler's standing garrison or training need, with
  side, on-station and close days and a cause line; the monthly clear is gone
  and a between-contracts stop marks new positions; `TooLateToArrive` and
  `OppositeSide` refusals; the opposition is the local or strike force, none
  for a standing need; schema v74 with a chained v71/v72/v73 → v74 migration.
- [x] P5d.1g news reach and Newswire: one reach owner (`news.newsReach`,
  100 ly from any HQ or company, on `posture.companyWorld`), a persisted news
  item for each discovery, strike and resolution heard, whose `[politics]`
  line replaces the galaxy-wide one; the Desk NEWSWIRE pane and REPL `news`;
  news never stops time; schema v75 with a chained v71–v74 → v75 migration.
- [x] P5d.1h NPC operating base and location: every NPC company has a base
  world of its own faction (`npc_base`, drawn on `.rivals`), a derived current
  world and a ready day; its buys and black-market draws take only listings
  within 60 ly of its base, faction surplus and liquidations from anywhere as
  wholesale from the seller's capital; a hull bought off the base world cannot
  fight before it arrives; the base on the Merc companies report; no movement
  yet; schema v76 with a chained v71–v75 → v76 migration.
- [x] P5d R1 NPC outfit ownership (docs/p5d-conflict-world-design.md §L):
  every unit and force carries its owner, the player or one merc company,
  saved and validated; every player rule, view and command walk sees only
  the player's (`ownedByPlayer`), and commands refuse another outfit's unit
  or force as unknown; the program documentation revised to NPC parity;
  schema v78 with a chained v71–v77 → v78 migration.
- [x] P5d R2 NPC hulls are units: each merc company, dissolved ones included,
  holds a root company force with its band's line lances (the player's lance
  naming), and each hull it owns is a pristine `.ready` unit with the
  chassis' full slots, placed by the player's TO&E rule; the roster map and
  its table go; seed, the lifecycle buy and replacement, the paid draw and a
  lost field's recovery create units, liquidation and a destroyed drawn hull
  strike them off; strength and the battle pool read units in line (hull
  only); NPC behaviour is pinned unchanged; the ids come from the shared
  counters; schema v79 with a chained v71–v78 → v79 migration.
- [x] P5d R3 per-hit battle damage on both sides: on a merc contract the
  enemy line takes hits from the same phase verdicts read from its side (the
  contact band and outcome mirrored, standard ROE, no reserve, a pursuit's
  enemy-loss bonus as extra hits), applied by the player's `applyHits` to the
  drawn units; destroyed units are the enemy's losses, salvage candidates and
  lost-field wrecks, survivors keep their damage, stay drawable and field
  BV × condition; the outcome-only merc draw and exclusion scan go, faction
  and PER pools keep them; no tuning or schema change.
- [x] P5d R4 wreck custody parity: whoever holds the field keeps the wrecks;
  a merc company that holds it keeps its destroyed drawn units as
  `.destroyed` wrecks with their damage, in their lance seats, never drawn or
  counted again; the merc re-home and merc dispersal go, faction and PER
  pools keep theirs; a liquidation strikes a wreck off and finalizes its hull
  instead of listing it; no NPC drag-off roll, and a player hull lost to a
  merc company stays a held hull; no tuning or schema change.
- [x] P5d R5a NPC person ownership: every person carries their owner, the
  player or one merc company, saved and validated; every player rule, view
  and command walk of people sees only the player's (`ownedByPlayer`),
  commands and queries read another outfit's person as unknown, and a
  departure or reseating clears seats only on the person's own outfit's
  units; no production path creates an NPC person; schema v80 with a chained
  v71–v79 → v80 migration.
- [x] P5d R5b NPC crews: every merc company hires its crews, techs, doctors
  and medics as people of its outfit at seed, founding and each monthly pass
  (the dead and departed replaced, the wounded holding their row), walk-ins
  with no bonus drawn on `.rivals`, seated by the player's auto-assign rule;
  enemy hits wound and kill them through the player's per-hit code with no
  player statistic, payout or log line; their wounded heal by the field rule
  on their own medics; a dissolved company's people are released; OpFor
  readiness, fieldable BV and the battle draw read crewed readiness and the
  BV insolvency floor goes; the company sheet lists crews and `(under
  strength)` replaces `(insolvent)`; schema v81 with a chained v71–v80 → v81
  migration crewing every undissolved company from the retained seed.
- [x] P5d R6a NPC HQ ownership: every HQ carries its owner, the player or
  one merc company, saved and validated; every player rule, view and command
  walk of HQs sees only the player's (`ownedByPlayer`), the seat is the
  player's first HQ, commands and queries read another outfit's HQ as
  unknown, and every player record naming an HQ names the player's; no
  production path creates an NPC HQ; schema v82 with a chained v71–v81 → v82
  migration.
- [x] P5d R6b.1 NPC base HQ: every merc company, dissolved ones included,
  owns exactly one regional base HQ of its outfit on the world its base draw
  gives, with its band's mek bay, warehouse and spaceport levels; its funds
  are the company's cash (seed and founding capital, every NPC buy and paid
  draw, the dissolution rule) with no NPC ledger row; its desks are staffed
  by the company's own admins hired at seed, founding and each monthly pass,
  and the staffing refresh derives every HQ from its own outfit's postings;
  a dissolved company keeps its base, inert; `cbills` and `home_planet_key`
  are gone and `ready_day` stays; reach (60 ly from the base HQ's world) and
  arrival are unchanged; schema v83 with a chained v71–v82 → v83 migration
  founding each base HQ from the stored base and cash, keeping each stored
  ready day, and staffing its desks from the retained seed.
- [x] P5d R6b.2 NPC board and delivery: every undissolved merc company's
  base HQ gets the player's monthly board after every player and
  contract-world board, and its buys and paid black-market draws take only
  what the player's board rule gives that HQ, the seat its own base; every
  NPC buy is the player's zero-day delivery to its base, so the hull fights
  the day it is bought; a dissolved company's board is struck; no NPC board
  listing reaches a player surface or `buy_hull_for`; `npc_base.zig`,
  `merc_hull_arrivals` and `npc_market_reach_ly` are gone; schema v84 with a
  chained v71–v83 → v84 migration dropping every hull arrival, each such hull
  fieldable from the migration.
- [x] P5d R7 NPC field repair parity: the player's weekly maintenance and
  field repairs run for every undissolved merc company after the player's,
  in company id order, and its drawn line gets the player's repair push the
  night after a merc-contract fight in the order its doctrine picks; each
  works the company's own units by its own techs and astechs, from the stock
  at its base HQ, paid from its base HQ's funds at the player's prices with
  no ledger row; NPC rolls and accidents are on `.rivals` and write no log
  line; depot work stays the player's (R8); every live crew pass hires
  astechs, and the frozen v81 crew reconstruction does not; no schema step.
- [x] P5d R8 NPC mechbay parity: every merc company's structural repair,
  rebuilds and component fabrication run in its own base HQ's mek bay by the
  player's bay owners, on its slots, queue, bay time, repair check and
  accident, paid from its base HQ's funds at the player's prices with no
  commander or difficulty multiplier and no ledger row; its weekly repairs
  queue a standing hull's structural work, and its weekly depot pass writes
  off each wreck it does not keep by `beyondEconomicalRepair` or a missing,
  unfabricable component (stripped into the base warehouse by the now
  failure-atomic player strip, its hull finalized), queues each kept wreck
  whose components are on hand, and fabricates its short components; hulls
  on the bench and kept wrecks count toward the line; NPC bay rolls are on
  `.rivals` and write no log line; a dissolved company's base loses its bay
  jobs and keeps its stock; schema v85 with a chained v71–v84 → v85
  migration that changes no row.
- [x] P5d R9a NPC hull procurement: every merc company hull buy — the
  monthly fill-to-line buy, a replacement's founding buy and every
  black-market buy — is the player's buy owner (`buyHullFor` → `buyListing`)
  at its base HQ in its outfit's buy scope: the listing price, a quiet funds
  debit with no ledger row or line, the listing's condition and the fence's
  fraud rolled on `.rivals`, no standing change; NPC policy
  (`rivals.mercCompanyHullPick`) picks only the listing, its own lot's meks
  included; the world-less surplus is one market; the monthly pass runs
  dissolutions and foundings, then buys in id order, then understrength
  records and the crew pass; the private NPC buy staging and the merc
  black-market draw are gone, the pirates' draw unchanged; no schema step.
- [x] P5d R9b NPC parts procurement: each week after its depot pass,
  every undissolved merc company buys the short lines of its base's
  components and spares ledgers (`hq_ops.componentDemand`,
  `hq_ops.spareDemand`, read for its own outfit) by the player's owners
  at its base HQ: the board part buy (`contract_market.buyListing`,
  now failure-atomic), cheapest listing first, then `sites.orderPart`
  for the rest within its warehouse room (`rivals.mercCompanyPartsPass`);
  the listing price and the catalogue markup with no difficulty or
  commander multiplier, one quiet funds debit with no ledger row or
  line, the acquisition roll on `.rivals`; its orders land quietly at
  its base and reach no player view, stop or keep-stocked line; unit
  armour stays unbought; schema v86 with a chained v71–v85 → v86
  migration that changes no row.
- [x] P5d R10 NPC sale parity: one sale owner
  (`held_hulls`, the player's `sell_unit`, now failure-atomic) sells a
  unit for any outfit at its `market.unitSaleValue`, a wreck at its
  strip value: the player's ledger row and `[sale]` line, or one quiet
  credit to a merc company's base HQ with no ledger row or line; an
  intact hull passes to the market with a transfer interval naming its
  seller, a wreck's is finalized, and disband's hulls take the same
  disposition; a liquidation, judged first, sells every unit of the
  company through it into its inert base, and no sold hull is listed
  (`planLiquidation` is gone); no schema step.
- [x] P5d R11a NPC contract ownership: every contract belongs to its
  company's outfit (`GameState.contractOutfit`); every player rule,
  stop, view and command walk of contracts sees only the player's,
  commands and queries read another outfit's contract id as unknown,
  `OppositeSide` is the holder's own, and a company's posture, world
  and a standing need's stand-down see every outfit's; no production
  path creates an NPC contract; no schema step.
- [x] P5d R11b NPC contracts and travel: while a conflict prepares,
  its aggressor side hires at most `npc_hires_per_side` (1) merc
  companies (undissolved, ready, at strength, home, uncommitted, of
  neither a foe's nor the defender's faction), the earliest to arrive
  first, as contracts of the player's type through the player's
  acceptance (`contract_control.hireMercCompany`): its travel from where
  the company stands (the player's `arrive_day` for the same route; a
  late candidate refused `TooLateToArrive`), the player's position terms
  priced off the company's own operating cost and drawn on `.politics`,
  the advance and signing bonus less outbound freight and each month's
  net paid quietly into its base HQ's funds; it arrives on station,
  completes at its end day with no player effect and travels home by the
  player's recall rule (`merc_contracts`); an NPC contract fights no
  engagement and reaches no player surface but its company's sheet, and
  a company on its own contract is committed and never an overlay rival
  (replaces P5d.1i and P5d.1j); schema v87 with a chained v71–v86 → v87
  migration that changes no row.
- [x] P5d R12 NPC operating costs and solvency: each payday every
  undissolved merc company pays, quietly from its base HQ's funds with
  no ledger row or line, what the player's owners bill for the same
  assets: its payroll at the full rate (`treasury.monthlyPayroll`), its
  hulls' monthly bills (`treasury.monthlyHullUpkeep`) and its base HQ's
  upkeep (`treasury.monthlyHqUpkeep`); it folds by the player's solvency
  rule on its own outfit (`treasury.solvency`: cash, liquidation value
  and credit line together below zero), judged in the monthly pass after
  the bill, its running contract breached by the player's recall rule
  with the player-only effects omitted, then liquidated and replaced as
  before; the runway, `understrength_since` and the commitment test are
  gone; schema v88 with a chained v71–v87 → v88 migration that drops
  `understrength_since`.
- [x] P5d R13 NPC policy growth: every NPC hull buy keeps a merc
  company's funds at or above its reserve (`npc_reserve_months` of its
  monthly bill); each monthly pass, after the fold, a company below
  zero and not on a contract sells through the player's sale owner,
  quietly, its reserve assets, then its kept wrecks, then its cheapest
  line units down to `npc_min_viable_lances`, until its cash is back at
  zero, and drops a band if it sold its line; a whole company at its
  line with money above its reserve and margin upgrades its weakest mek
  by the player's buy and sale owners (`merc_growth`); air is earned by
  band (`merc_bands.zon` `air_lances`; the automatic air reserve is
  gone); a company rises a band after `npc_promotion_contracts`
  contracts completed without breach in `npc_promotion_min_days`, with a
  `[merc]` line; its weekly parts pass buys armour for its units; the
  company sheet shows its band and repair state; a fixed-seed test
  proves §L9 recovery and its no-supply twin; schema v89 with a chained
  v71–v88 → v89 migration adding `band_since_day`.
- [x] P5d.1k present forces are the opposition: on a player contract
  the opposition is the NPC companies on station on its conflict's
  other side on the battle day (`merc_contracts.forcesPresent`), in
  arrival order and taking turns by battle, each fighting with its own
  units, the house or local force when none can field; a company in
  transit does not fight; acceptance draws no merc company (the
  counter-hire and `mercCompanyEligibleAsOpFor` are gone) and the rival
  overlay links only present opposing companies, committing none; the
  briefing, active contract and offer name the opposing companies on
  station or en route; a company reaching the world while you hold the
  other side is announced by a campaign-log notice naming who, for whom
  and why; conflict resolution counts the present companies' strength
  (R11b-D10); no schema step.
- [x] P5d.5a unable to field: an engagement in which you field nobody
  is conceded even when the enemy fields nobody, so no engagement with
  nothing fielded on either side is a victory; the player's
  combat-ineffectiveness clock (`contract_control.checkEffectiveness`)
  runs for every NPC contract on station, quietly, and past the grace
  window breaches it by the player's recall rule with the player's own
  effects omitted (`breachMercCompanyContract`), so the company leaves
  the forces present that day; a player holding the other side gets one
  `[opposition]` line; no schema step.
- [x] P5d.5b the rival met: a battle report records the merc company
  an engagement was fought against and the rival on the contract that
  names it (`rivals.opposingRival`), each named in the AAR and the
  after-action sheet; that rival's standing moves each engagement by
  the operation scale through the battle's combat band
  (`rivals.adjustRival`); the battle orders and active contract name
  the rival beside its company; schema v90 with its v89 → v90
  migration.
- [x] P5d.5c doctrine-based withdrawal: a merc company the player
  meets fights under the ROE its doctrine picks
  (`rivals.mercCompanyStandingRoe`; aggressive and honorable hold,
  attritional standard, cautious and opportunist cautious), its
  employer's integrated command forcing hold, through the player's ROE
  rules (`battle.effectiveRoe`): its roll counts against yours and a
  lost fight costs its line the ROE's share; the AAR and the
  after-action sheet name it; schema v91 with its v90 → v91
  migration.
- [x] P5d.5d NPC engagements: every NPC contract on station that faces
  a threat fights its own engagements on the player's schedule, in the
  daily tick on the NPC companies' `.rivals` stream, against what the
  player's routing gives its side (`battle.opforPool`): the merc
  companies on station on the other side in turn, each with its own
  units (NPC-vs-NPC), else the house or local force; its line by the
  player's side owner with the player's field logistics not applied,
  under its doctrine's ROE and the unattended orders; hits, casualties,
  wreck custody and each company's repair push by the player's owners,
  quietly; completes P5d.5; no schema step.
- [x] P5d.1l defender reaction and late hiring: a contract an
  offensive conflict backs fights from its strike day, every outfit's
  alike (the local force fights from the strike); while a conflict is
  threatened its defender side hires at most `npc_hires_per_side` (1)
  merc companies that can arrive by the strike, of neither the
  aggressor's nor a foe's faction, through the player's acceptance
  (`contract_control.hireMercCompany`, for either side); on each 1st
  of an open conflict its losing side (`conflict.losingSide`) may hire
  one company that can arrive before the resolution, on a
  `npc_escalation_chance_bp` draw on `.politics`; each hire carries its
  cause (recruitment, defence or escalation;
  `politics.hireCauseText`), named in the late-arrival notice and on the
  company sheet; company against company is reached in play; schema v92
  with a chained v71–v91 → v92 migration that changes no row.
- [x] P5d.1m quiet-contract threats: garrison and cadre threats as
  travelling child conflicts whose NPC companies come on a contract; on
  each 1st every unresolved standing need a contract holds on station may
  draw, on one `.politics` draw below `quiet_threat_chance_bp` (2 000), a
  threat from a pirate or grudge template (`political_event.quietThreat`)
  under every existing cap (`politics.threatEmerges`): an offensive child
  conflict with `parent_conflict` the need, its aggressor hiring through
  R11b; on its discovery day each player contract holding the need's
  position gets a `[threat]` notice and the `threat_discovered` stop; from
  its strike to its resolution those contracts face its strike force and
  its aggressor companies on station (`politics.positionOpposition`,
  `merc_contracts.opposingSide`); a threat and its need are one war for
  `OppositeSide` (`politics.warOf`); schema v93 with a chained v71–v92 →
  v93 migration.
- [x] P5d.4k co-located recruiting: when a discontented player person
  resigns after their notice (let go, chosen or defaulted), the lowest-id
  undissolved company whose base HQ is on, or whose company stands on, the
  person's world (`posture.personWorld`: posted HQ, else company world, else
  home HQ) recruits them (`rivals.recruitingCompanyOn`); the `[turnover]`
  line reads "resigns to join <company>"; the retention rules, severance and
  every company's state are unchanged; a retirement recruits no one; the
  People and force rows read the same position owners; no schema step.
- [x] P5d.1n.1 scheduled beats: an offensive conflict draws its first beat
  day as the last of its opening draws on `.politics`, a gap of
  `beat_gap_days_min` to `beat_gap_days_max` (20 to 40) days after its
  strike, and each beat the next from its own day, while before its
  resolution (`conflict.nextBeatDay`); on a beat day one draw picks an
  applicable row of the `political_events.zon` `beats` list
  (`conflict.beatApplicable`) and applies it (`conflict.applyBeat`:
  `reinforce`, `attrit` or `defect` one lance of a side's force); every
  held position whose `politics.positionOpposition` it changes follows, each
  player contract with one `[opposition]` line; the beat is a persisted
  `conflict_beat` record holding its rendered sentence, reloaded never
  regenerated, and news under G1 (a `notable` `beat` item); schema v94 with
  a chained v71–v93 → v94 migration.
- [x] Scoped commit gate: every commit runs `python3 docs/scoped-gate.py`,
  which derives its scope from the paths changed since local `main` (the
  changed files' tests and their direct importers'; none for a build-wide
  change), runs that whole selection, aiming at 90 seconds and reporting its
  measured time, and runs both smokes when rule 72 triggers them; the full gate (rule 72) runs on the accepted commit before
  integration and in CI; `docs/test-costs.tsv` records each test's measured
  cost class.
- [x] P5d.1n.2 intrigue: an `aggressor_won` resolution of a `deposes`
  template deposes its defender when it is the world's active ruler, and a
  procedural successor of the world's faction is seated under the next
  `PersonageId` owing fealty to its leader (`personages.prepareDeposition`);
  the losing ruler swears a grudge against the winning one; the player's own
  contracts on the sides move the side personages' standing
  (`personage_standing_step` 10), one `[standing]` line each; the
  resolution sentence names the deposition. On each 1st, after
  `threatEmerges`, `intrigue.runMonthly` draws up to `intrigues_per_month`
  (2) intrigues from the `political_events.zon` `intrigues` list by
  personage (`swear_grudge`, `form_alliance`, `break_alliance`,
  `depose_vassal`, loyalty at most `intrigue_depose_loyalty_max` 25), each a
  persisted `intrigue` record holding its rendered sentence and, under G1,
  a `notable` personage-only `intrigue` news item; deposed personages never
  instigate, are never targeted and hold no seat; the who's-who shows
  former rulers, standing and history; schema v95 with a chained v71–v94 →
  v95 migration.
- [x] P5d.1o competition: per-side bids on `.politics` — on its posting day
  a hiring offensive side draws below `bid_chance_bp` (5 000) and on a hit a
  fill day `bid_fill_days_min` (7) to `bid_fill_days_max` (21) days on,
  kept as a pending `position_bid` only before the strike
  (`competition.runDaily`, after `merc_contracts.runDaily`); on the fill day
  the side's candidates, cheapest (`contract_market.npcPayBase`), then
  earliest, then by id, are tried through the NPC hire
  (`contract_control.prepareHire`), the first admitted committed as an R11
  contract for the strike, else the bid lapses; on each player board the
  lowest-id open offer of that side the bidder beats on a cause
  (`contract.fillCause`: price, arrival, standing, rating) is marked filled,
  its `closes` cell `filled` and its brief naming the company, its pay and
  the cause; `accept` and `negotiate` refuse it `PositionFilled`, consuming
  nothing; bids and fills read no player state; schema v96 with a chained
  v71–v95 → v96 migration.
- [ ] P5d.1p political decisions: in-reach, stake-bearing happenings raise
  personage-owned inbox decisions with a deadline and default. Needs P5d.1g
  and P5d.1n.
- [ ] P5d content expansion: personage and scenario corpus growth toward the
  design's target; data only. Needs P5d.1d and P5d.1n.
- [ ] P5d.6–P5d.7 employer patience and Desk runway: a house can drop the outfit
  from its board for a shown period with the reason; months of runway from the
  ledger on the Desk, red below a `// TUNE` threshold.
- [ ] P5c content expansion: situations for every arc family with callbacks
  across contracts; remaining event decks retired.
- [ ] P5e people as a cast (ROADMAP P5e): active officer proposals, one bounded
  want per person, named-loss situations, recruits with a strength, a flaw and
  a want.
- [ ] P5f negotiation as play (ROADMAP P5f): bounded multi-round haggle with the
  employer actor; rival bids set the clock (after P5d.1o); signed terms show
  their consequences.
- [ ] P5g reach, not capacity (ROADMAP P5g.1–P5g.3): HQ tier gates employers,
  contract tier and rare markets; field-HQ charters granted by the planetary
  ruler (after P5d.1a) with obligations; raidable HQs fought with the P5b
  battle, the raid a conflict with a travelling aggressor (after P5d.1m).
- [ ] P5g.4 Forward-depot stocking (ROADMAP "Forward-depot stocking"):
  keep-stocked lines at any HQ source from another HQ's shelf before the
  catalogue, the sender paying freight; failed keep-stocked and resupply lines
  log the day they fail and show on the F6 inbound pane with the reason; a
  level-0 warehouse refusal names the staffing cause; HQ links and the charter
  cap show on F6/F7; the found flow warns that a new field HQ is empty,
  unfunded and unstaffed. Updates ARCHITECTURE.md §9.5 and docs/tui.md.
- [ ] P5h ambition and ending (ROADMAP P5h): one ambition chosen at founding with
  Desk milestones (a named grudge is a personage relation, after P5d.1c), a
  final contract or finale, a scored campaign summary.
- [ ] P5i.1 Desk quarterly P&L report: outfit-wide calendar-quarter index and
  drill-down modal using the ledger's authoritative income, expense, and net
  totals, beside the runway number.
- [ ] P5i.2 TUI command parity (ROADMAP "TUI command parity"): first a verb→key
  coverage matrix in docs/tui.md over every `cli.verbs` entry, including the
  P5a stop screen and P5b phase report; then the F6 ship form offers HQ
  destinations, F2 `f` opens a name modal for `found`, and `link`/`assignco`
  gain F7 keys.

## Not scheduled

Design ideas, not defects; each needs its design in ROADMAP.md first.

Deferred indefinitely — uncommitted features. Their ROADMAP.md designs stand;
reschedule only on explicit dispatch.

- [ ] Const view read path: give the frontend/view read path a `*const
  GameState` so view code cannot mutate campaign state through the pointer it
  reads; mutation stays reachable only through `commands.execute` (contract
  rules 7, 8, 31). Because Zig `const` coercion is one-directional, this reaches
  the whole `src/sim/queries.zig` read path, the sim read-helpers it calls
  (`posture`, `readiness`, `battle`, `contract_control`, `operations`, `lift`,
  `maintenance`, `toe`), and the shared `GameState` interior-pointer accessors
  (`person`, `unit`, `force`, `deploymentContract`, `actor`, `rival`,
  `officerArc`, `refitPlanFor`), so the end state changes the `GameState`
  accessor surface (a public API) and spans more than one cohesive branch
  (rule 86). The accessor API strategy — additive const read variants,
  const-canonical accessors with explicit mutation paths, or a read-only view
  wrapper — is unresolved. John's choice (2026-12-10): do not stop the rest
  of the roadmap for this, and do not implement it now. After every other
  roadmap item is complete, review feasibility only. That review is not an
  implementation dispatch.
- [ ] P5d.4l NPC artillery: John's choice (2026-12-10) is no, not at this
  time. Do not stop to ask D29 again, and do not start it. NPC artillery
  would use the player's formation records under an outfit, then earned
  artillery growth, and would need R13 and P5d.1p. Reschedule only on
  explicit dispatch.
- [ ] P5i.3 Per-location armor data accuracy: John's choice (2026-12-10) is
  not at this time. Do not design or schedule it while other roadmap items
  remain. The work, if later dispatched, is the 8 front and 3 rear-torso
  armor values per mech from the MegaMek 3039u MTF files
  (https://github.com/MegaMek/mm-data/tree/main/data/mekfiles/meks/3039u) for
  all 64 `data/chassis.zon` mechs, cross-checked against ammo-slot placement,
  stored per-location on the P3c hull instance, so it needs schema/domain
  changes. Re-encode, not copy, the GPL source (as 12B.9). Design in
  ROADMAP.md first. Reschedule only on explicit dispatch.
