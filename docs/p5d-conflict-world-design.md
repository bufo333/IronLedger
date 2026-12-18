# P5d — Conflict-first world and NPC company operations: design and delivery order

**Status:** approved design for P5d.1a–p and P5d.4a–l; documentation only. No
behaviour, schema, data or test is implemented by this document. §L and the
NPC parts of §A/§D revised 2026-10-22 by John's parity directive (decisions
P1–P7, increments R1–R13).
**Prerequisites:** P3e/P3f merc companies, P4i actors and rivals, P5a stops and
digest, P5c situations and inbox — all on `main`.
**Replaces:** the earlier, unmerged P5d.1 direction (counter-hire at
acceptance, presence from the hire day). None of its content is carried
forward.
**Adaptation note:** BattleTech canon (people, titles, dates) enters only as
facts restated in project words from Sarna, never as copied prose (D8);
ARCHITECTURE.md "Licensing note" applies. Everything else here — scheme
templates, project characters, the NPC operating model and every number — is
project-authored. The game UI never says which is which (direction 4 of the
P5d.1d decisions below). Every new number is `// TUNE` with its unit
in its name (contract rules 24, 81).

The existing P5d.2, P5d.3 and P5d.5–P5d.7 entries keep their scope. This
document redistributes the P5d.1 and P5d.4 work into small increments in
dependency order (see "Increments"). Each increment is its own approved plan
and branch; each has one bounded outcome, named prerequisites and named
acceptance evidence.

## Product direction

1. Every mercenary company maintains its own roster.
2. A player contract is created from an underlying, employer-backed conflict
   before it is offered. Mercenaries do not fight random people: a Great House,
   minor house or other named power hires them.
3. Cadre and garrison are the exception. Their later threat may be a mercenary
   company or pirate organization that chooses to attack after the contract
   exists.
4. Opposition comes from conflict and narrative causality, not from
   post-acceptance counter-hiring.
5. A character and political-conflict model: at least a local governor or
   equivalent per planet, plus faction leaders, family, generals and other
   named actors, each with a grounded backstory, motives and machinations that
   can cause contracts. Canon comes from scoped Sarna research with exact
   pages, kept apart from project-created characters. The design scales to a
   corpus supporting a few thousand scenarios without authoring it all at once.
6. Political stories progress without the player. News surfaces within 100 ly
   of any player HQ or deployed company. Informational news is kept apart from
   decisions that need a modal.
7. NPC travel is modelled because it has a real cost. Timing is solved
   causally before an offer reaches the player:
   - a political conflict begins first, and its parties hire and dispatch
     mercenaries before a player-facing offer is posted;
   - no defensive contract is offered without a real looming or arriving
     threat; discovery, preparation and offer timing are explicit;
   - for player attacks and raids, the opposing force is built from the
     defender, its existing garrison/local forces and any merc companies
     already committed or committed later with a cause. The player taking an
     offensive contract never implies an NPC contract;
   - each merc company keeps its own roster and a named employer and mandate.
     Narrative cause, timeline, travel, readiness and offer visibility are
     coherent and deterministic.
8. Later coding work is split into small, tightly scoped, independently correct
   branches in dependency order.
9. NPC companies are run as companies: an operating base, maintenance and
   repair of damaged hulls, parts procurement, post-contract repair and
   recovery, loss replacement and market upgrades, asset sales and liquidation
   under cash pressure, solvency safeguards, and roster-band archetypes from
   1–2 skull through 5 skull with four fighting lances and earned, optional
   air/artillery growth. A company that can afford to recover does recover; no
   durable passive decay.
10. Intended eventual scale: at least a governor or local leader per planet,
    faction leaders, families and generals, several hundred named people and
    roughly a few thousand scenarios. Canon is restated in project words from
    read-only research done during planning; the game needs no external-source
    validation or citation, and no step depends on web access (John's
    directions for P5d.1d). No player-facing label, word, marker, filter,
    count or lookup says whether a character or company is generated,
    authored, canon or Sarna-derived.

## What exists today

Read at `main` 08a4894; line numbers are at that revision.

- **Offers have no cause.** `contract_market.refresh`
  (`src/sim/contract_market.zig` 104–224) clears the board (105). It then picks
  a uniform random world per attempt (128, `.market`), sets
  `employer_key = world.faction` (192), and takes `enemy_key` from `pickEnemy`
  (75–82). In `pickEnemy`, a garrison-class kind is PER half the time;
  otherwise it is a uniform pick from the employer's `foes`. Opposition size
  comes from `opfor.roll` (186) on `.market`. It runs only on the 1st of the
  month (`tick.runMarkets`, `src/sim/tick.zig` 554–566). Offers have no posted
  or close day.
- **Opposition is decided after acceptance.** At acceptance,
  `rivals.instantiateRivals` (`src/sim/rivals.zig` 222) draws a merc company
  from `mercCompanyEligibleAsOpFor` (111–124: active, solvent, mek target). The
  draw ignores the company's `faction_key` and `side`. `battle.opforPool`
  (`src/sim/battle.zig` 611) routes on it. This is the counter-hire that
  direction 4 rejects.
- **Merc companies.** `GameState.merc_company_rosters` (`src/sim/state.zig`
  384) maps a company to its hull instances. **Changed by P5d R2:** the map
  is gone; a company's hulls are its units in its own company force
  (ARCHITECTURE.md §5 "Ownership"). `MercCompany`
  (`src/domain/merc_company.zig` 18–41) has `archetype_key`, `commander_first`
  and `commander_last`, `unit_name`, `faction_key`, `side`, `doctrine`,
  `cbills`, `founded_day`, `dissolved_day` and `logo_key`. It has no location,
  commitment or income.
- **Player travel is the one travel rule.** `logistics.daysForJumps`
  (`src/econ/logistics.zig` 31) floors a zero-jump route to `same_world_days`
  (3). Any other route uses `transitDays` (18–21): `burn_days` (5) +
  (jumps − 1) × `recharge_days` (7) + `burn_days`. Jumps come from
  `planet.jumpsBetween` / `jumpsForLy` (`src/domain/planet.zig` 42–49), using
  `ly_per_jump` (30). The tuning values are in `data/tables/tuning.zon` 46–49.
  `contract_control.acceptContract` sets `transit_days` and `arrive_day`
  (`src/sim/contract_control.zig` 901–906). `tick.runContracts` activates a
  contract on arrival (`src/sim/tick.zig` 574–581). `queries.offerTransitDays`
  (`src/sim/queries.zig` 1044) shows the best player ETA on the board.
- **Quiet contracts.** `ContractKind.isGarrisonClass`
  (`src/domain/contract.zig` 45–50) covers garrison, cadre, security and riot.
  `battle.zig` 129 skips battles for a garrison-class contract without
  `hasOpfor`.
- **Named people exist only inside a contract** (`Actor` in
  `src/domain/actor.zig`, with `contract: ContractId`). No persistent ruler,
  leader or family exists.
- **Worlds.** `GameState.world_states` is keyed by planet. `data/planets.zon`
  has 234 rows. `data/tables/factions.zon` has 13 factions; 12 hire, and
  ComStar has `hires = false`. The campaign starts 3025-01-01
  (`src/domain/clock.zig` 12).
- **Visibility.** `market.visibilityFor` (`src/econ/market.zig` 35) gives
  `in_ring` / `beachhead` / `hidden` from distance and `Hq.influenceLy`.
- **Positions and inbox.** `queries.companyPlanetKey` (`src/sim/queries.zig`
  5966) is private. `posture.companyPosture` is in `src/sim/posture.zig` 22.
  The `EventQueue` decision inbox, the P5a stop owner (`checklist.zig`) and the
  digest exist and are reused.
- **RNG and schema.** The streams are in `src/sim/rng.zig` 9–20 (no
  `.politics`). `store.schema_version = 67` (`src/persist/store.zig` 55).
- **Licensing.** The repo is GPLv3. ARCHITECTURE.md "Licensing note" applies.

### NPC mercenary-company capability check

Scope of the search: `grep` for `merc_compan` / `MercCompany` over `src/`
lists exactly `domain/{hull_instance,merc_company,rival,tuning,types}.zig`,
`gen/roster_gen.zig`, `persist/store.zig`, `root.zig`,
`sim/{artillery,battle_prepared_storage,battle,black_market,campaign_backup,merc_lifecycle,queries,rivals,roster_seed,state}.zig`
and `tui/app.zig`. "Absent" below means not represented in those files or in
the fields cited; it is a scoped absence, not a proof about unrelated code.
This table is the "today" baseline at base `3f74ff0`; its Parity column names
the increment (§L, "Increments") that replaces each NPC-only mechanism with
the player's owner.

| Capability | Status | Evidence | Parity |
| --- | --- | --- | --- |
| Identity record | Present | `MercCompany` (`src/domain/merc_company.zig` 18–41): `archetype_key`, commander names, `unit_name`, `faction_key`, `side`, `doctrine`, `cbills`, `founded_day`, `dissolved_day`, `logo_key`. **Changed by P5d R6b.1:** `cbills` and `home_planet_key` are gone; the base, cash and base world are the company's base HQ's; `ready_day` stays. R6b.2 adds no field. | R6b.1 (base and treasury) |
| Operating HQ / base / location | **Absent** | No location, base or facility field on `MercCompany` (18–41). Procurement filters listings by kind, price, `available_after`, black-market eligibility and chassis kind only — no planet or reach test (`src/sim/merc_lifecycle.zig` 396–406). **Changed by P5d R6b.1:** every company owns exactly one base `Hq` of its outfit with its band's facilities, staffed by its own admins. **Changed by P5d R6b.2:** that HQ has the player's monthly board, every NPC buy and draw takes only what the player's board rule gives it, and each is the player's zero-day delivery to it; the 60 ly reach and the hull arrivals are gone. **Changed by P5d R11b:** a company's location is its root company force's posture (`rivals.mercCompanyCurrentWorld` → `posture.companyWorld`): it leaves its base on a hire, stands on the contract's world on station and comes home by the player's recall travel rule. | R6b.1 (base), R6b.2 (board and delivery), R11b (location) |
| Hull damage state | **Absent** | `HullStatus = enum { active, permanently_destroyed }` (`src/domain/hull_instance.zig` 35). An NPC hull carries no armor or slot condition; `market.HullCondition` (`src/econ/market.zig` 202–207) exists only as a price input. **Changed by P5d R2:** every NPC hull is a `Unit` with the chassis' full slots and the player's condition fields. **Changed by P5d R3:** a merc company's drawn units take battle hits through the player's `battle.applyHits` on their armour and slots; a surviving unit keeps its damage (nothing repairs it before R7) and fields chassis BV × `Unit.conditionPct`. **Changed by P5d R7:** the player's weekly field repairs and post-battle push work a merc company's damaged non-structure slots and armour, with its own techs, from the stock at its base HQ; structure waits for R8. **Changed by P5d R8:** a merc company's structural damage is depot work in its own base HQ's mek bay by the player's bay owners, so a hull comes back whole; a wreck it does not keep is stripped and its hull finalized. Faction and PER pool hulls carry no damage (P4). | R2 (units), R3 (damage), R7 (field repair), R8 (mechbay) |
| Maintenance and repair of damaged hulls | **Absent** | No merc-company reference in `src/sim/maintenance.zig` (outside the grep list). Lost-field wrecks within `enemy_recovery_capacity` (2, `data/tables/tuning.zon` 136) are re-homed to the company roster with `status = .active` at no cost or time (`src/sim/black_market.zig` 227–240); the rest go to dispersed black-market listings (140–143). **Changed by P5d R2:** each re-homed wreck becomes a new pristine unit placed in its company. **Changed by P5d R4:** the merc re-home and dispersal are gone: a merc company that holds the field keeps its destroyed drawn units as `.destroyed` wrecks in their lance seats, its hulls still its own, and nothing repairs them; faction and PER pools keep their re-home and dispersal (P4). **Changed by P5d R7:** the player's weekly maintenance, weekly field repairs and post-battle push run for every undissolved merc company in its own scope (`maintenance.Scope`): its techs and astechs, the stock at its base HQ, its base HQ's funds at the full rate, `.rivals` for its rolls, no log line; the push order comes from its doctrine (`rivals.mercCompanyRepairOrder`). Wrecks and structure (depot work) wait for R8. **Changed by P5d R8:** its weekly repairs queue a standing hull's structural work and its weekly depot pass (`rivals.mercCompanyDepotPass`) writes off each wreck it does not keep (`rivals.mercCompanyKeepsWreck`, by `hq_ops.beyondEconomicalRepair`), queues each kept wreck whose components are on hand, and fabricates its short components, all in its base HQ's bay by the player's queue, slots, bay time, repair check, accident and prices, paid from the base's funds at the full rate, rolled on `.rivals`, with no log line (R8-D1–D5). | R7 (field, landed), R8 (mechbay, landed) |
| Parts procurement | **Absent** | `selectNpcProcurement` skips `listing.kind != .unit` (`merc_lifecycle.zig` 398); the NPC black-market draw also takes only `.unit` listings (`black_market.zig` 369). **Changed by P5d R9a:** both are gone; parts procurement is R9b's. **Changed by P5d R9b:** each week, after its depot pass, every undissolved merc company works the short lines of its base's components ledger, then its spares ledger (`hq_ops.componentDemand`, `hq_ops.spareDemand`, read for its own outfit), by the player's owners at its base HQ (`rivals.mercCompanyPartsPass`): the board part buy (`contract_market.buyListing`, the cheapest listing its funds cover first, one unit a buy, `rivals.mercCompanyPartListing`), then `sites.orderPart` for the rest within its warehouse room; the listing price and the catalogue markup with no difficulty or commander multiplier, one quiet funds debit with no ledger row or line, the order's acquisition roll on `.rivals`; its orders land quietly at its base and reach no player view, stop or keep-stocked line. Unit armour is not bought (R9b-D1). **Changed by P5d R13:** after its spares ledger the parts pass works an armour line, one `"armor"` ton for each of its units at its base below full armour that is not a wreck, bought and ordered like any short line (`rivals.mercCompanyArmorDemand`; R13-D7); the player's ledger rows are unchanged. | R9b (landed), R13 (armour, landed) |
| Market purchase / loss replacement | Present (fill-to-target only) | Monthly `runMercLifecycle` (`merc_lifecycle.zig` 237–307), called last in `tick.runMarkets` (`src/sim/tick.zig` 565), buys toward a mek target of `merc_company_hulls_each` (8, `tuning.zon` 506), substitutes vehicles inside that line target, then a bounded aerospace reserve (`selectNpcProcurement` 389–436). Price is debited (`stageBuy`, 585). **Changed by P5d.4b:** the mek and line target is the company's band `merc_band.lineTarget` (16), and vehicles substitute only in bands below `band_4` (§L8). **Changed by P5d R9a:** every hull buy, a replacement's founding buy and a black-market buy included, is the player's buy owner (`contract_market.buyHullFor` → `buyListing`) at its base HQ in its outfit's buy scope: the listing price, the listing's condition and the fence's fraud on `.rivals`, a quiet funds debit; NPC policy (`rivals.mercCompanyHullPick`) picks only the listing, own-lot meks included (R9-D1–D4). The monthly pass buys after its dissolutions and foundings, every active company in id order. | R9a (landed) |
| Upgrade | **Absent** | The selector returns `null` once targets are met (393); no path sells or swaps a weaker hull for a better one. **Changed by P5d R13:** a `whole` company at its line target, not on its own contract, whose funds cover a strictly higher-BV mek on its board, its reserve floor and `npc_upgrade_margin_cbills`, buys it through `buyHullFor`, sells its weakest standing mek through the sale owner and seats the new one in its place, at most `npc_upgrades_per_month` a pass, quietly (`merc_growth.upgradeCompany`; R13-D4). | R13 (landed) |
| Sales / liquidation | Whole-company only | `planLiquidation` lists every roster hull at a fixed pristine condition (`armor_pct = 100`, `.quality = .f`, no damage) regardless of state (309–344) on dissolution. No partial or cash-pressure sale exists. **Changed by P5d R2:** it lists the hull of every unit of the company, strikes the units off and keeps the empty skeleton. **Changed by P5d R4:** a kept wreck is not listed: its unit is struck off and its hull finalized as the player's unclaimed wreck is (`finalizeDestroyedWreck`). **Changed by P5d R10:** nothing is listed and `planLiquidation` is gone. A liquidation, its cause judged first, sells every unit of the company, in campaign unit order, wrecks included, through the player's sale owner (`held_hulls.prepareSale` / `commitSale`) at its `market.unitSaleValue` (a wreck at its strip value), one quiet credit each to its base HQ's funds with no ledger row or line, which stay with the dissolved company, inert; each intact hull passes to the market with a `.transfer` interval naming the company's faction and reaches no board, and each wreck's hull is finalized (R10-D1–D4). **Changed by P5d R13:** a cash-pressure sale exists: each monthly pass, after the fold, a company below zero and not out on its own contract sells through the same owner, one unit at a time, its reserve assets, then its kept wrecks, then its cheapest line units down to `npc_min_viable_lances` lances, until its cash is back at zero (`merc_growth.runLadder`; R13-D3); an upgrade sells the weakest mek it replaces. | R10 (landed), R13 (ladder, landed) |
| Cash / solvency | Partial | Seed and replacement capital is `merc_replacement_cbill_floor` (5,000,000, `tuning.zon` 511; `src/sim/roster_seed.zig` 252; `merc_lifecycle.zig` 374). The field comment says "no income" (`merc_company.zig` 33). No operating cost, payroll or contract income on the grep surface. Insolvency is fieldable BV below `merc_company_insolvency_bv` (2000, `tuning.zon` 508; `src/sim/rivals.zig` 101–104); insolvent or negative-cash companies are dissolved and replaced in the same monthly pass (`merc_lifecycle.zig` 270–289). **Changed by P5d.4b:** seed capital is the company's band `capital_cbills` (20M–75M, `data/tables/merc_bands.zon`); a replacement is founded at `band_1_2` with its capital, and `merc_replacement_cbill_floor` is gone. **Changed by P5d.4c:** insolvency gates OpFor selection only; a company dissolves only on cash below zero **and** `npc_understrength_runway_months` (12) whole months below its band's line since its persisted `understrength_since` (schema v69) **and** no active commitment (C1), with that cause in its log line (§L7). With no NPC cost yet, no company dissolves in ordinary play (C2). **Changed by P5d R5b:** the fieldable-BV insolvency floor and `merc_company_insolvency_bv` are gone; OpFor eligibility reads crewed strength (see "Readiness to fight"). **Changed by P5d R6b.1:** cash is the base HQ's `funds`: capital goes there at seed and founding, every NPC buy and paid draw debits it with no ledger row, and the dissolution rule reads it (R6b-D4). **Changed by P5d R11b:** contract money by the player's formulas with no ledger row: a hire moves the base HQ's funds by its advance and signing bonus less its outbound freight in `contract_control.hireMercCompany`'s commit, a net that is negative when the freight is the larger, and each payday's monthly net while on station credits them (`rivals.creditMercCompanyFunds`). **Changed by P5d R12:** each payday's monthly bill by the player's owners (payroll at the full rate, hull bills, base HQ upkeep; `rivals.mercCompanyMonthlyBill`) debits the base HQ's funds quietly, and a company folds by the player's solvency rule on its own outfit (`treasury.solvency`: cash, liquidation value and credit line together below zero), its running contract breached; the runway, `understrength_since` and the commitment test in dissolution are gone (schema v88). **Changed by P5d R13:** every NPC hull buy keeps the base funds at or above the reserve floor, `npc_reserve_months` of the monthly bill (`rivals.mercCompanyReserveFloor`; R13-D2), and a company below zero but covered sells down its cash-pressure ladder after the fold (R13-D3). | R6b.1 (treasury), R11b (income), R12 (solvency, P6), R13 (reserve and ladder) |
| Unpaid acquisition (defect candidate) | Observed | `runNpcBlackMarketDraw` gives active merc companies up to `npc_black_market_draws_per_month` (2, `tuning.zon` 137) unit listings per month (`black_market.zig` 315–382) and `black_market.zig` contains no `cbills` reference, so this owner does not debit the buyer and does not check a roster target. Whether another owner charges it is unverified; P5d.4a proves it with a regression first. **Fixed by P5d.4a:** its regression confirmed the draw left cash unchanged; merc draws now pay the listing price and take only hulls the company needs and can afford. **Changed by P5d R9a:** the merc draw path is gone; a merc company's black-market buy is a lifecycle buy through the player's dispersed buy (R9-D3), and the draw is the pirates' alone. | R9a (landed) |
| Roster composition at seed | Present (flat) | 12 companies (`merc_company_count`, `tuning.zon` 505), each 8 hulls rolled from the faction pool on `.rosters` (`seedMercCompanies`, `roster_seed.zig` 175–283; `roster_gen.rollFactionPoolOne` returns a mek chassis per its test, `src/gen/roster_gen.zig` 116). Archetypes (11 rows, `data/tables/rival_archetypes.zon`) carry key, name, doctrine, faction side, unit noun and arcs — no size, quality or skull band. **Changed by P5d.4b:** every company has a `band_key`; the 12 companies are seeded in the band table's fixed mix (3/4/3/2), each with 16 hulls (`seedMercCompanies`). **Changed by P5d R2:** each seeded company gets its root company force with four line lances (the last the Recon Lance) and its 16 hulls as `.ready` mek units, four to a lance, the seed composition unchanged. | R2 (units), §L8 (bands kept) |
| Roster progression | **Absent** | No band, experience, quality or growth field on `MercCompany`; strength changes only by the fill-to-target buy, battle loss/recovery and dissolution. **Changed by P5d R13:** a company is promoted one band after `npc_promotion_min_days` in its band with `npc_promotion_contracts` own contracts completed and none breached, at strength and at its reserve floor, and demoted one band when its ladder sold a line unit; the day it took its band persists as `band_since_day` (schema v89), and each change writes a `[merc]` line, its base HQ unchanged (`merc_growth.bandChange`; R13-D6). Upgrades replace a weaker mek with a stronger one (R13-D4). | R13 (landed) |
| Readiness to fight | Present | `mercCompanyEligibleAsOpFor` (`rivals.zig` 111–124): active, solvent, active meks ≥ `merc_company_hulls_each`. **Changed by P5d.4b:** active meks ≥ the band's `merc_band.lineTarget` (16). **Changed by P5d R2:** the meks counted are the company's units that stand in the line (`Unit.standsInLine`): hull only, no crew, until R5b. **Changed by P5d R5b:** the meks counted are units operational by the player's crewed test (`readiness.unitOperational`: in the line, pilot fit today); eligibility is active and not under strength (`rivals.mercCompanyBelowLine`), and the solvency half is gone; procurement need still counts hulls. **Changed by P5d.1k:** no eligibility to be drawn remains: `mercCompanyEligibleAsOpFor` is gone, and a company fights the player when it is on station on the other side of the player's conflict (`merc_contracts.forcesPresent`), passed over when it fields no unit; `mercCompanyBelowLine` is the hire's strength test. | R2, R5b, 1k |
| Air | Partial | A reserve of `merc_company_air_reserve_lances` (1) × `force.lance_size` (4, `src/domain/force.zig` 191) aerospace hulls is bought automatically once the line is full (`merc_lifecycle.zig` 392–393). Not earned; whether NPC aerospace takes part in battles is unverified. **Changed by P5d R13:** air is earned: the automatic reserve and `merc_company_air_reserve_lances` are gone; a band row's `air_lances` (0 / 0 / 1 / 1) gives its air, bought only once the line is full and the funds cover the price, the reserve floor and `npc_air_margin_cbills`; fighters held beyond the band's air are kept (`rivals.mercCompanyNeedsHull`; D26, R13-D5). Whether NPC aerospace takes part in battles is still unverified. | R13 (landed) |
| Artillery | **Absent and refused** | Loading refuses any artillery-catalogue hull in a merc-company roster (`src/sim/artillery.zig` 345–347, 381). **Changed by P5d R2:** the refusal covers a merc company's units through the unit walk. | P5d.4l (D29) |
| Design intent vs code | Mismatch noted | `docs/p2-conventional-combat-design.md` §NPC Policy (95–109) says NPC "combat, loss, repair, salvage, and persistence call the same P2 rule owners as the player" and assigns the 16-mek target to the later NPC economy increment. The code above has no NPC repair owner. **Changed by P5d R7:** NPC field repair calls the player's maintenance and repair owners; mechbay repair waits for R8. **Changed by P5d R8:** NPC structural repair, rebuild and fabrication call the player's bay owners (`hq_ops`) at the company's base HQ. ROADMAP P5d.4 records the owner-approved target: 12 companies, 16 active mechs, 50M C-bills. | R1–R13 |

Reusable player-side owners (not yet used for NPCs at this baseline; R7
runs the maintenance owners for NPC outfits):
`maintenance.slotHours`, `maintenance.slotLabour(part_key, wrecked)`,
`maintenance.maintenanceHoursFor(kind, tons, quality, exotic)` and
`maintenance.weeklyConsumables` (`src/sim/maintenance.zig` 38, 42, 137, 80);
`market.hullPrice(base_cost, avg_weapon_cost, cond, price_roll_bp)`
(`src/econ/market.zig` 359). `HullCombatRecord` already records per-battle
`armor_lost`, `slots_damaged`, `slots_destroyed` and `destroyed` for any hull
(`src/domain/hull_instance.zig` 64–87).

## §A Travel and the conflict timeline (D1, D12–D15, D18–D19)

**One travel rule.** NPC movement uses
`logistics.daysForJumps(planet.jumpsBetween(from, to))` exactly as the player
does. There is no second travel model.

**NPC company location and travel (decision P5).** An NPC company is where
its force is, as a player company is: at its base HQ (R6b.1) when home, on its
contract's world while deployed (`Force.location_planet`), and travelling
home while `return_eta_day` is set. An NPC hire is a `Contract` of the
player's type taken from a conflict's posted position by the company's
force (R11, §D): acceptance fixes `transit_days` and `arrive_day` by the
shared travel rule, the contract pays by the player's contract pay, and it
ends and releases the company by the player's rules. There is no NPC
`Movement` record and no second status owner: the company's state is
`posture.companyPosture` of its force. Travel costs it what it costs the
player — time in transit, no fight before `arrive_day`, and the contract's
transport terms. In the rest of this design an NPC company's "commitment"
is that contract, its "depart day" the acceptance day, and "on station"
the contract running on its world.

*Landed in R11b:* a hire's `transit_days` and `arrive_day` come from where
its company stands by the player's travel rule
(`contract_control.transitDaysFor`, shared with the player's acceptance);
its arrival (`contract_control.arrive`), completion
(`contract_control.closeCompleted`), road home (`contract_control.returnDays`,
`startHome`) and return (`reachHome`) are the player's cores; its sheet's
location follows `posture.companyWorld` (`rivals.mercCompanyCurrentWorld`).
A hire takes its position straight from the conflict's aggressor side, not
from a posted board (R11b-D1).

**The conflict timeline.** All days are fixed when the conflict opens and drawn
on `.politics`. Each is shown on the conflict record.

| Day | Meaning | How it is fixed |
| --- | --- | --- |
| `opened_day` (T0) | The instigator commits. The aggressor starts recruiting. State `preparing`; the defender does not know. | Scheme step (§C) |
| `strike_day` | Planned arrival of the aggressor's first element on the target world | T0 + preparation (`// TUNE` range) + travel of the aggressor's house force from its staging world (D19) |
| `muster_by` | Last day an aggressor hire may depart and still arrive by `strike_day` | Per candidate: `strike_day − daysForJumps(route)` |
| `discovery_day` | The defender learns of the threat. State `threatened`. | min(intelligence day, detection day) — D12 |
| `strike_day` reached | Fighting starts. State `open`. | — |
| `expires_day` / resolution | §C resolution | — |

*Landed in P5d.1l (H1):* fighting starts on the strike day for every
contract the conflict backs, the player's included: a company on station
before it holds its position, and its first engagement is scheduled from
the strike day (`conflict.fightingFrom`, `battle.fightsEngagements`).

**Discovery (D12):**

- intelligence day = T0 + an intelligence lag drawn on `.politics`, shortened by
  the defender's intelligence weight (faction `// TUNE` plus an
  `intelligence_chief` personage's standing);
- detection day = `strike_day − detection_lead_days` (`// TUNE`, the last-leg
  warning).

So the defender always gets at least the last-leg warning. Discovery depends
only on the conflict plan, never on whether the player accepted a position.
That keeps §K's position-independence: the same seed gives the same discovery
whatever the player does.

**Who knows what, and when:**

- Before `discovery_day`, only the aggressor's recruiting is visible: its
  posted positions in rings. Their cause line names the instigator and target,
  because the employer recruiting you tells you the job.
- News of the preparation (§K) is emitted on `discovery_day`, not on T0.
- An NPC aggressor hire is public on `discovery_day` or on its own
  `depart_day`, whichever is later.

**Player offers per side (D15, D16):**

- **Aggressor positions** (assault, raids, guerrilla where the template allows)
  post from T0. Each carries `on_station_by = strike_day` (raids: their own
  strike day).
- **Defender positions** (relief, security, riot per D3) post only from
  `discovery_day`. Each carries `on_station_by` = the strike day as the defender
  knows it.
- **Garrison and cadre** are the direction-3 exception. They come from a
  `stability` conflict (a standing need such as deterrence or training) and post
  without a threat. Their threat emerges later under §E.
- **Posting cadence.** A position posts on the day its rule allows, not only on
  the 1st, and closes on its own `close_day`. `close_day` is the last day the
  posting HQ's best ETA (`offerTransitDays`) still reaches `on_station_by`
  plus a grace (`// TUNE` days). The monthly refresh stops clearing the board.
  It keeps the existing per-HQ caps and kind/class caps.
- **Arriving late.** Accepting after the grace closes is a typed refusal,
  `TooLateToArrive`, with one sentence (rule 13). A player inside the grace
  arrives after the fighting has started, and the briefing says so.
- **Both sides.** A player holding a position on one side of a conflict is
  refused the other side's positions (`OppositeSide`).

**The opposing force is built from records, not invented (direction 7).**

- **Local forces.** At opening each conflict rolls the defender's garrison
  once: `local_force{lances, quality, lance_bv, lance_tons}`, from the
  defender's faction roster, scaled by `world_states` security, using the
  existing `opfor.roll` on `.politics`. It is persisted on the conflict. Both
  sides' offers read the same garrison.
- **Aggressor house force (D19).** `strike_force`, rolled the same way from the
  aggressor faction. Its staging world is the nearest world of that faction
  (`distanceLy`, ties in catalog order). Its travel sets `strike_day`.
- **Committed merc companies.** On each side, the commitments `on_station` on
  that world on the battle day, read by one owner,
  `world_contracts.forcesPresent(conflict, side, day)`.
- **Player defensive contract.** The opposition is the aggressor's
  `strike_force` plus aggressor commitments on station.
- **Player attack or raid.** The opposition is:
  - the defender's `local_force`;
  - plus any defender commitments already on station. This includes NPC
    companies on standing garrison commitments from an earlier `stability`
    conflict on that world, each with its own employer and mandate;
  - plus defender hires made at discovery (D13/D14) that have arrived.

  No NPC contract exists because the player took a raid.
- **Battle routing.** `battle.opforPool` reads `forcesPresent` on the battle
  day:
  - merc companies in arrival order (ties by `MercCompanyId`), rotated per
    battle, each fighting its own roster;
  - when none is present, the house force or local force from the faction
    roster;
  - a pirate organization uses the PER roster.
- **Briefing honesty.** The offer and briefing show the opposition known on the
  posting day (snapshot). A force arriving later is announced by a notice
  naming who, for whom and why (its hire cause). It is never a silent swap.

**What this resolves from the replaced direction.** A company in transit is
not in `forcesPresent`, so there is no rival-routing fallback while it travels.
`arrive_day` is known at hire, because travel is deterministic, so a
commitment's `end_day = arrive_day + term days` is fixed at hire by one rule
for every kind.

*Landed in P5d.1k:* the owner is `merc_contracts.forcesPresent(gs,
alloc, conflict, side, day)` in the NPC contract module (no
`world_contracts` module is created): every contract not the player's that
the conflict backs on that side, on station (`.active`) since `day` or
before, in (`start_day`, `MercCompanyId`) order. A contract in transit,
completed or breached is never present. `battle.opforPool` reads it on the
battle day for a player contract with a backer, on the other side of its
position: the rotation starts at its `battles_fought` mod the number
present and takes the first company with a unit operational by the
player's crewed test, that company's units its pool on the merc route
(per-hit damage, wreck custody, its own repair push, salvage); a company
that fields none is passed over (K3); with none present or none fielding,
routing falls to the PER roster for pirate work, else the enemy faction's
roster, as before. A contract with no backer meets no company. The posted
opposition (F4), the attrition pool and the odds are unchanged. Briefing:
the battle orders, the active contract and the offer brief each carry an
`against` line naming the companies known on the other side today
(`merc_contracts.forcesKnown`, shown by `queries.opposingForcesLine`): each
on station with its employer, then each en route whose hire is public
(from the later of `discovery_day` and its depart day, `arrive_day −
transit_days`) with its expected arrival, names as plain text; "no merc
company on the other side" when there is none. The offer reads it live
each day it is on the board, with no snapshot (K5). Late arrival: when an
NPC contract comes on station (`merc_contracts.runArrivals`), each player
contract holding a position on the other side of that conflict gets one
`.contract` log line, tagged with that contract and its company,
`[opposition] <company> reaches <world> for <employer>: <cause>`, prepared
before the first arrival commits. It stops no advance (K4) and makes no news
item; an arrival opposing no player position stays quiet (R11b-D9).

## §B Powers and personages (D6, D7)

- **Power.** A party that can back a conflict: a faction (`factions.zon` key),
  optionally narrowed to a named personage acting for it, for example a duke
  pursuing his own claim. A pirate organization is a power that hires no one
  and is hired by no one. A merc company is never a power; it is always hired
  (direction 2).
- **Personage** (new persisted entity, `domain/personage.zig`, `PersonageId`
  from a new `next_personage_id`). This is distinct from the contract-scoped
  `Actor`, and an `Actor` may point at one (`Actor.personage_id`).
  - Identity: `key` (a stable data key for authored rows; empty for procedural
    ones), names, `role` (`faction_leader`, `heir`, `family`, `general`,
    `intelligence_chief`, `planetary_ruler`, `noble`, `corporate`,
    `pirate_lord`, `merc_commander`), `faction_key`, `seat_planet_key`,
    `family_key` (house/dynasty), and `title` text.
  - Character: `motives`, a closed typed set of two or three of: `expansion`,
    `dynastic_security`, `secession`, `revenge`, `profit`, `honor`, `reform`,
    `survival`, `ambition`. Plus `ambition` and `loyalty` (to liege) on a 0–100
    `// TUNE` scale, and a backstory as a short authored or composed text.
  - Relations: `personage_relation(a, b, kind ∈ {kin, liege, rival, ally,
    grudge}, weight)`.
  - Provenance (internal metadata on every row, for tests and save
    validation; never displayed): `canon` (setting facts restated in project
    words), `authored` (project-created), or `procedural` (generated, with the
    generator version). No per-row URL, retrieval date or citation field.
  - State: `status` (`active`, `deposed`, `dead`, `exiled`),
    `standing_with_player`, and typed flags (as `ActorFlags`).
- **Coverage target (directions 5, 10).** Every `hires` world has exactly one
  `planetary_ruler`. Every faction has its leader. Canon heirs, family,
  generals and spymasters are added where Sarna names them for 3025. The
  eventual named-personage target is several hundred (`// TUNE`, for John to
  confirm); procedural rulers count toward it until promoted.
- **Static vs persisted.** Canon and authored rows live in
  `data/tables/personages.zon` (validated every build, rule 58: unique keys,
  faction/planet/family references, provenance fields present, era window
  covering 3025, relation endpoints exist). Their runtime state persists keyed
  by stable `key`. Procedural rulers are generated at `create_commander` for
  worlds with no data row, on a new `.politics` stream, and persisted in full.
- **Merc commanders.** A merc company's existing `commander_first` /
  `commander_last` are linked to one `merc_commander` personage, so the name
  is not stored twice.
- **Landed in P5d.1a.** The `personage` record holds the identity subset
  (names, `role` limited to `planetary_ruler` and `faction_leader`,
  `faction_key`, `seat_planet_key`), `motives`, `ambition` and a
  `procedural` provenance with its generator version; the title is derived
  ("Governor of …", "Leader, …"), not stored. Every hiring world has a ruler
  and every hiring faction except `PER` (P1) a leader on its capital, drawn
  on `.politics` at `create_commander` and persisted at schema v70.
  Relations and `loyalty` belong to 1c (S1); `key`, `family_key`, the other
  roles, stable keys, backstory, canon titles and the `canon`/`authored`
  layers to 1d, and `status`, `standing_with_player` and flags to later
  increments.
- **Landed in P5d.1c.** `personage_relation` holds the five kinds, each with a
  weight from 1 to 100: `liege` (vassal → liege) and `grudge` (holder →
  target) are directed, `kin`, `rival` and `ally` symmetric. `loyalty` is the
  weight of a ruler's liege relation, not a separate field, so it exists
  exactly where a liege does. At `create_commander`, after every personage,
  on `.politics`: every ruler of a leader-bearing faction owes fealty to its
  leader; every pair of same-faction personages sharing a last name is kin
  (K1); and each ruler may draw one rival (same faction), one ally (a faction
  neither side lists as a foe) and one grudge (a faction either side lists)
  toward a ruler within `relation_reach_ly` (60 ly, `// TUNE`; R1 (relations)).
  Leaders hold only kin and receive lieges. Persisted at schema v71; the
  loader refuses a dangling endpoint, a broken liege and rival plus ally on
  one pair. Which pairs creation draws is not a load check, because later
  increments relate others (§C resolution grudges, §K pacts and broken
  alliances).
- **Landed in P5d.1d.** `data/tables/personages.zon` (`domain/personage_data.zig`,
  validated every build) holds `families` and `rows` with `key`, `role`
  (adding `heir`, `family` and `intelligence_chief`), names, `title`,
  faction, seat, `family_key`, motives, ambition, an inclusive start-year era
  window and an internal `canon` or `authored` provenance. A campaign seats,
  in each ruler and leader seat, the row whose window holds its start year,
  else a procedural draw, and then every other in-window row (Y1); stock rows
  are 3025–3025, so other start years seat exactly the procedural world.
  Two data rows sharing a `family_key` are kin (K2), procedural pairs stay K1,
  and a data row and a procedural row are never kin; heirs, family and
  officials hold kin only. A data row shows its own title; a procedural row
  keeps "Governor of …" / "Leader, …" (T1). `personage` gains `key` and
  `family_key` at schema v72, with a transactional v71 → v72 migration that
  keeps every existing personage procedural and adds no data row (M1).
  `general`, `noble`, `corporate`, `pirate_lord` and `merc_commander`,
  backstory, `status`, standing and flags remain later work.
- **Landed in P5d.1n.2.** `status` holds `active` and `deposed` (N6), with
  the day a personage was deposed; only a planetary ruler is deposed, by a
  resolution (§C) or its liege's intrigue (§K). A deposed personage keeps
  its record, role, seat key, title, relations and standing and stays a
  party to every conflict naming it, but holds no seat: it never
  instigates, is never targeted or an intrigue object, and the standing
  needs, schemes and who's-who read the successor (N13;
  `personage.rulesWorld`, `personage.active`). The successor is a
  procedural ruler of the world's faction seated the same day under the next
  `PersonageId`, drawn on `.politics` by `personage_gen.generate` (its name
  without replacement while the name space lasts), owing fealty to its
  faction's leader with a drawn loyalty, none for `PER`, and no other
  relation (N3). `standing_with_player` is `GameState.personage_standing`,
  one value per personage in −100..100, absent = 0, clamped by
  `GameState.adjustedStandingValue` and moved only at an offensive
  conflict's resolution by the player's own contracts (N5); the who's-who
  rows show it. Persisted at schema v95 (`personage.status`,
  `personage.deposed_day`, `personage_standing`), with the v94 → v95
  migration making every v94 personage active with no standing (N12).
  `dead` and `exiled`, backstory and flags remain later work.

## §C World conflicts: the cause of every contract (D2)

- **Conflict** (new persisted entity, `ConflictId`, new `next_conflict_id`):
  - `planet_key`, `kind` (scheme template key);
  - `aggressor` and `defender`, each a power (`faction_key` plus optional
    `PersonageId`);
  - `instigator: PersonageId`;
  - `cause`: template key plus bound personages, rendered as one sentence;
  - `status ∈ {preparing, threatened, open, resolved}`;
  - the §A days;
  - `local_force` and `strike_force`;
  - `outcome` and `parent_conflict`.
- **Producer: the political step.** One owner, `politics.runSchemes(gs)`, runs
  monthly in the markets phase. For each active personage it scores the scheme
  templates whose preconditions hold (motive, role, relations, world state,
  liege's foes, recent conflicts). Then it draws at most `// TUNE` new
  conflicts per month on `.politics`, in stable personage-id order. A template
  binds an instigator, a target world and a target personage. It yields the
  sides, the position kinds each side may post and the cause sentence. Example
  templates:
  - border grab;
  - succession dispute;
  - secession plot;
  - punitive raid for an earlier defeat;
  - corporate seizure;
  - insurrection;
  - pirate predation;
  - `stability` (a standing garrison or training need).
- **Offers come from conflicts** under the §A posting rules. The aggressor
  posts assault and raids. The defender posts relief, security and riot (per
  D3). Either side may post guerrilla, by template. A `stability` conflict
  posts garrison and cadre. The posting faction is that side's faction. Pay,
  terms, rating gates, beachhead, cooling and the per-HQ caps keep their
  existing owners and order. `Contract` gains `conflict_id`, `side`,
  `on_station_by` and `close_day`.
- **No contract without a backer.** Every offer and contract has a
  `conflict_id` whose side faction is the employer. The loader refuses one
  without it (rule 47).
- **Resolution.** A conflict resolves at `expires_day` or when its contracts
  and commitments close. The inputs are the player's result plus a
  deterministic strength comparison of the NPC sides: faction weight
  (`// TUNE`) plus the present commitments' `mercCompanyFieldableBv`, with one
  `.politics` draw. Resolution:
  - writes `outcome`;
  - moves `world_states` through their existing owner;
  - sets personage consequences (deposed ruler, grudge relation, standing).

  These feed later scheme preconditions ("the Duke lost Galtor last spring,
  now he wants revenge").
- **Landed in P5d.1e.** `conflict` is persisted at schema v73 (with
  `next_conflict_id`; a v72 store migrates with no conflict and the counter
  at 1). It holds its template key, world, aggressor and defender (faction
  plus personage), instigator, staging world, the §A days, `local_force`,
  `strike_force` and `outcome`; `status` is derived from the days and the
  outcome by one owner, never stored, and `cause` is rendered from the
  template, never stored. `politics.runSchemes` opens at most
  `schemes_per_month` conflicts on each 1st, under `max_open_conflicts`,
  from 12 `opening` templates in `data/tables/political_events.zon`:
  `border_grab`, `industrial_seizure`, `supply_raid`, `probing_raid`,
  `punitive_raid`, `grudge_strike`, `rival_feud`, `secession_revolt`,
  `sponsored_unrest`, `pirate_predation`, `allied_reprisal` and
  `dynastic_claim` (E1: corporate seizure became `industrial_seizure` by a
  ruler, insurrection `sponsored_unrest` by a hostile power, and pirate
  predation is a `PER` world's ruler's). A candidate draws with weight
  template weight × (1 + ambition); each draw removes the candidates sharing
  its instigator or world, and no world or instigator holds two unresolved
  conflicts. `local_force` is `opfor.roll` for `garrison_duty` scaled by
  world security, `strike_force` `opfor.roll` for the template's strike
  kind, and the strike force stages from the aggressor faction's nearest
  other world. Resolution is NPC-only (E4): the aggressor wins with chance
  `strike BV / (strike BV + local BV)` on one `.politics` draw; it writes
  `outcome` and moves the world by `world_state.conflictWorldDelta` (E5).
  Deferred: `stability` conflicts and every offer to 1f, `parent_conflict`
  to 1m, personage consequences (deposition, grudges, standing) to 1n; the
  faction weight in resolution and discovery is dropped (E4, E6).
- **Landed in P5d.1f.** Every offer comes from a conflict, at schema v74
  (with a transactional v73 → v74 migration: every v73 conflict becomes
  offensive and every v73 offer and contract has no backer, such an offer
  leaving the board at the next month start). A conflict's `family` is
  `offensive` or `standing` (F1): a standing conflict is §E's `stability`
  need, drawn from four `standing` templates in `political_events.zon` for
  every hiring world with a ruler at campaign creation and kept on each 1st
  (`politics.maintainStanding`), with no aggressor, staging world, strike,
  end day or strike force; its ruler is defender and instigator; it stands
  down once `standing_lifetime_days` have passed and no contract it backs
  holds its position. `Contract` gains `conflict_id`, `side`,
  `on_station_by` (the strike day) and `close_day`. `contract_market.refresh`
  runs daily (F2): it retires a position past its `close_day` and, on the
  1st, every position without one (a standing need's), then posts each
  unresolved conflict's sides in id order on each board that sees the world
  — the aggressor's from `opened_day`, the defender's from `discovery_day`
  (D15) — up to `positions_per_side` positions each (F3), kinds drawn on
  `.market` from the aggressor's template `position_kinds` or the
  defender's relief, security and riot (D3), under the existing per-HQ
  offer count, kind and garrison-class caps. `close_day` is `on_station_by`
  less the best company's ETA on the posting day
  (`contract_market.bestTransitDays`, the ETA the board shows) less
  `position_close_grace_days`; a side whose close day has passed posts
  nothing. An offer's opposition is the backer's force facing its side
  (F4): the defender's `local_force` for the aggressor's positions, the
  `strike_force` for the defender's, none for a standing need's, whose
  garrison fights no engagement until §E's threats emerge (1m); the
  per-offer opposition roll, kind roll and enemy pick are gone. Accepting a
  position past its close day is refused `TooLateToArrive`, and the other
  side of a conflict the outfit holds a position in `OppositeSide`, both
  before any change. The board, the offer's brief and the active contract
  show the cause, side, on-station day and close day; `conflicts` lists the
  standing needs with positions posted and the side the outfit holds.
  Between contracts a day that posts new positions stops an advance
  (`positions_posted`); payday no longer names a board refresh. The
  opposition gap between 1f and 1k stands: forces present and opposition
  routing are 1k's, and the old counter-hire still runs until 1k deletes it.
- **Landed in P5d.1k.** Resolution counts the commitments (E4's commitment
  term, R11b-D10): on `expires_day` the aggressor wins with chance `(strike
  BV + Σ aggressor present fieldable BV) / (that + local BV + Σ defender
  present fieldable BV)`, each company's BV by `rivals.mercCompanyFieldableBv`
  over `merc_contracts.forcesPresent` for that side on that day
  (`merc_contracts.presentFieldableBv`), still one `.politics` draw in the
  same place (`conflict.aggressorWinChanceBp`, sums in i128). With none
  present the chance is the two forces' alone. No faction weight is added.
- **Landed in P5d.1m.** `parent_conflict` is persisted at schema v93 (with a
  transactional v92 → v93 rebuild of `conflict`: every v92 row keeps its
  `ord` and id and gains `parent_conflict` NULL, since no v92 conflict
  threatens a standing need). It is set only on an offensive child conflict
  `politics.threatEmerges` opens against a standing need (§E): the parent is
  a standing conflict on the same world with a lower id, opened no later,
  whose defender faction the child shares, and the child's template is a
  quiet threat (`political_event.quietThreat`). The schema refuses a
  negative or overflowing value, one on a standing row, a self-parent and a
  dangling parent; `politics.validate` refuses the rest. A child is an
  ordinary offensive conflict in every other respect: its own §A timeline,
  news, positions, hires and resolution.
- **Landed in P5d.1n.2.** Resolution sets its personage consequences
  (decisions N1–N5, N11; `politics.prepareResolution`), drawing on
  `.politics` after the outcome: an `aggressor_won` resolution of a
  template flagged `deposes` (N2: `border_grab`, `industrial_seizure`,
  `secession_revolt`, `sponsored_unrest`, `dynastic_claim`) deposes its
  defender personage when it is the world's active ruler and seats the
  successor (N1, N3); when both side personages are planetary rulers and
  differ, the loser holds a grudge toward the winner with a drawn weight,
  an existing one kept as it is (N4); and for each side the player served
  (a contract of its own on the side, or for a threat its parent need's,
  `completed` or still holding its position) that side's personage gains
  `personage_standing_step` (10, `// TUNE`) and the other side's loses it,
  else for a side it only failed (`breached` or `failed`) its personage
  loses it, whatever the outcome (N5). A deposition appends "; <First Last
  (Title)> is deposed, and <First Last> succeeds" to the resolution's
  sentence (its `[politics]` line and item, under G1); each standing change
  writes one `.contract` line "[standing] <First Last> +10 → 10" tagged
  with the lowest-id deciding contract (N11). These feed later scheme
  preconditions: grudges feed `grudge_seat`; standing is read by nothing
  else until P5d.1p.

## §D NPC hires are contracts (P5, D13, D14)

- **The hire is a contract.** An NPC company is hired when its company force
  takes a conflict's posted position as a `Contract` of the player's type
  (`assigned_company` = its force), under the player's acceptance rule
  (R11). "Named employer and mandate" is that contract: its employer and
  backing conflict, side, kind and cause line. A merc company is never in a
  fight without one.
- **Aggressor hires** happen during `preparing`, through one policy owner
  that calls the player's acceptance. A candidate must:
  - be ready by the player's crewed readiness over its units (R5b);
  - be home and not on another contract;
  - not be affiliated with a foe of the hiring faction;
  - not hold the other side's position (`OppositeSide`);
  - arrive in time: the player's acceptance refuses a late arrival
    (`TooLateToArrive`).

  Candidates are ordered by (arrival day, `MercCompanyId`). The draw is on
  `.politics`.
- **Defender reaction (D13)** on `discovery_day`, in one owner, in order:
  - the local force is alerted (the `local_force` lances fight from
    `strike_day`);
  - defender positions post for the player (§A);
  - the defender may hire NPC companies whose contracts can arrive by the
    known `strike_day`.
- **Emergency late hiring (D14).** During `open`, a monthly escalation chance
  (`// TUNE`) lets a losing side hire. Each hire carries a beat cause (§K),
  e.g. "the Duke, losing ground, hires …". Its contract joins
  `forcesPresent` only once it is running on the world. The player's
  acceptance is never an input.
- **Release.** At its end day or the conflict's resolution, whichever is
  first, the contract ends by the player's rules and the company travels
  home (`return_eta_day`). A contract whose company dissolves is breached.
  From that day `forcesPresent` drops it, logged with its cause.
- **Pay.** The player's contract pay credits the company's own treasury
  (its base HQ's funds, R6b.1; R11); transport follows the contract's terms.
- **Rival overlay.** `instantiateRivals` stops drawing a company. It links
  the companies whose contracts are on the opposing side in `forcesPresent`.
  The counter-hire is deleted (direction 4).

*Landed in R11b:* aggressor hires (`merc_contracts.runDaily`,
`contract_control.hireMercCompany`): while an offensive conflict is
`preparing`, its aggressor side hires at most `npc_hires_per_side` (1) merc
companies, the player's never counting, candidates in (arrival day,
`MercCompanyId`) order, each undissolved, ready, not under strength, home,
uncommitted and of neither a foe's nor the defender's faction (R11b-D3).
The hire runs the player's acceptance checks, travel, objective and money;
the position's kind and terms are drawn on `.politics` by the player's
position-terms rule, priced off the company's own operating cost with no
difficulty, rating, standing, cooling or beachhead (R11b-D2, R11b-D4). The
advance and signing bonus less the outbound freight, and each payday's
monthly net, move quietly into its base HQ's funds. It completes at its end
day with no player effect and travels home by the recall rule (R11b-D6). A
company on its own contract is committed and never drawn by the rival
overlay (R11b-D8). Not landed: release at the conflict's resolution
(R11b-D6). The overlay's replacement by `forcesPresent` and commitments in
the resolution sum (R11b-D10) landed in P5d.1k; defender and escalation
hires landed in P5d.1l (below).

*Landed in R12:* the dissolving company's breach (R11b-D7, R12-D4). A
company that folds (§L7) walks out on its running contract by the player's
recall rule with the player's own effects omitted
(`contract_control.breachMercCompanyContract`, inside the one liquidation
owner): on station the contract is `breached` on the day, the player's
pro-rated advance clawback (`contract_control.breachClawback`) debited
quietly from its base HQ's funds and its tour finished; in transit it is
aborted with no clawback; then its empty skeleton travels home by the
recall rule. No ledger row, line, morale, reputation, cooling or standing.
The breached contract still counts toward its side's hires (R11b-D3), so
the side hires no one in its place. A breached contract is not on station,
so from its breach day `forcesPresent` (P5d.1k) drops it from the
conflict's battles and resolution sum.

*Landed in P5d.5a:* the breach when unable to field (U2, U3). The player's
combat-ineffectiveness clock (`contract_control.checkEffectiveness`) runs
for every contract on station, the player's and every merc company's, by
the same `fieldableBv`, `combatEffective` floor (`effective_min_pct`),
`committed_bv` snapshot, `grace_days` and `ineffective_since`. A merc
company's window opens and clears with no line or stop; past it the
contract is breached by `contract_control.breachMercCompanyContract`, as a
fold breaches it (above): `breached` on the day, the clawback quietly from
its base HQ's funds, home by the recall rule, no ledger row, morale,
reputation, cooling or standing. Until then a company that fields nothing
sits out each engagement (K3). The breached contract leaves `forcesPresent`
that day, is paid on no later payday and still counts toward its side's
hires. The one line is the leaving notice (U3): each player contract
holding a position on the other side of the breached contract's conflict
gets one `.contract` line, `[opposition] <company> leaves <world>:
combat-ineffective` (`merc_contracts.leavingNoticeText`), prepared before
the breach's first change, stopping nothing. In the same increment, an
engagement in which the player fields nobody is conceded even when the enemy
forfeits (U1). No schema step.

*Landed in P5d.1k:* the counter-hire is deleted (direction 4).
`rivals.instantiateRivals` draws no company: the k-th enemy-side rival, in
archetype table order, links the k-th company of `forcesPresent` on the
other side of the contract's conflict on the acceptance day; the other
enemy-side rivals and every employer-side rival link none (K1). The
`.rivals` stream advances only by the rivals' names. The link is shown on
the company sheet and the rival row and routes no battle and commits no
company: a company's one commitment is its own running contract
(`rivals.mercCompanyOnContract`), which is all the hire reads, so the hire
reads no player input. `mercCompanyEligibleAsOpFor` and
`mercCompanyCommitted` are gone; `mercCompanyBelowLine` stays the hire's
strength test. A link an earlier save holds is kept as the record of which
company the rival was, shown as before, with no schema step (K2).

*Landed in P5d.5b:* the rival met (V1–V4). The company an engagement routes
to (`battle.opforPool`) is the company met, a concession after it was drawn
included (V4); a faction, PER or abstraction opposition and a forfeit meet
none. The rival met is the K1 link read back: the first rival in the
contract's `rival_ids` order that is enemy-side and names that company
(`rivals.opposingRival`); an employer-side link a save holds (K2) is no
rival met. The battle report records the company's id and name and the
rival's id, name and standing change, captured at resolution. That change
is the operation scale through the battle's combat band
(`rivals.engagementRivalStandingDelta` =
`outcomeRivalStandingDelta(operations.combatBand(outcome))`: decisive
victory +6, victory +3, draw 0, defeat −3, rout −6; a concession is a
defeat), applied by the one standing owner (`rivals.adjustRival`, clamped,
with its `[rival]` line) after the report is recorded (V2). The staged
engagement isolates and publishes the rivals, so a paused, refused or
failed engagement moves none. The AAR headline and concession line and the
after-action sheet name the company and the rival with its change
(`after_action.opponentText`), and the briefing's `against` line names,
beside a known company a rival on the contract names, that rival and its
status (`rivals.statusFor`), forecasting no next opponent (V3). The link
still routes no battle and commits no company; only the rival's standing
moves. Schema v90 adds the report's columns; a v89 report met nobody, the
documented compatibility value (`migrateV89ToV90`). Doctrine-based
withdrawal landed in P5d.5c and NPC-vs-NPC engagements in P5d.5d.

*Landed in P5d.5c:* doctrine-based withdrawal (W1–W3). A merc company's
line fights under the rules of engagement its doctrine picks
(`rivals.mercCompanyStandingRoe`: aggressive and honorable hold,
attritional standard, cautious and opportunist cautious), and integrated
command on the contract the company runs forces hold, through the one
`battle.effectiveRoe` every outfit uses (W2); a merc company force's stored
`roe` is never read. When an engagement routes to a company, its line's
ROE is fixed when contact is joined, before the phase dice, and fights
through the player's own ROE rules (W1): its ROE roll counts against the
player's contact and decisive rolls (`battle_phases.enemyRoeRoll`, a plain
shift of those rolls and of the pause odds), and a lost fight costs its line
that ROE's share (`battle_phases.enemyDecisiveHits`); the field, recovery
and morale stay the player's rule. A faction, PER or abstraction
opposition, a forfeit and a concession have no company line and fight at
standard. The report records the line's ROE and each rolled phase its term;
a battle in progress records the ROE contact was joined under, and every
later order and replay fights under that value. The AAR headline and the
after-action sheet name a company's ROE other than standard, and each rolled
phase line its term (W3). No new number or draw. Schema v91 adds the three
columns; every v90 opposing line fought at standard, the exact
compatibility value (`migrateV90ToV91`).

*Landed in P5d.5d:* NPC engagements (X1–X5). Every active contract that
faces a threat fights engagements, every outfit's alike
(`battle.fightsEngagements`), scheduled by `nextBattleGap` on its
engagement stream: `.battle` for the player's, `.rivals` for another
outfit's (`battle.engagementStream`; X1), so an NPC contract's fighting
never moves the player's dice. Another outfit's engagement whose day has
come is fought in the battle-resolution phase, before the effectiveness
clock, in contract order, each in its own staged engagement published with
its next schedule; it never holds the turn, and the contact window, the
stops and the battle order command stay the player's. It meets what the
player's routing gives its side (`battle.opforPool`, X1): the companies on
station on the other side of its conflict in turn, each with its own units
(NPC-vs-NPC), else the house or local force or the PER roster, never the
player's company; the abstraction, a forfeit or a line with nobody fit to
field fights nothing and changes only the next schedule. Its line is its
company's combat lances by the player's side owner, the player's field
logistics not applied (no reload census or spend, every working mount fed,
parts supply at its default; X2, as R11b-D4 leaves lift and straight
support unapplied), under its doctrine's ROE (W2) and the course the
unattended orders give (`battle_phases.defaultOrder`; X3), with no
artillery and no Edge. In a fixed draw order on `.rivals` it leaves (X4)
the opposition's losses, the hits on its own line (casualties included,
with no MASH lance and outside the player's statistics), hull combat
records naming no battle and crediting no kill, custody (whoever holds the
field keeps its own wrecks seated; a merc company's unit destroyed on a
field the other side holds is struck off with its hull finalized, as no
NPC side salvages; a pool's destroyed hulls are finalized on a field the
contract's line holds and recovered or dispersed by the P4 rule on one the
house holds), the contract's `battles_fought` and `casualties`, and each
fighting company's repair push. Nothing else, and nothing the player sees
but through the company sheet, the `against` line and the leaving notice a
beaten company's breach writes (X5). No new number, table row, verb,
screen or stream; no schema step: every value lies in an existing column or
record the loader already admits. Since P5d.1l both sides hire, so company
against company is reached in play with no further rule.

*Landed in P5d.1l:* defender reaction and late hiring (D13, D14; decisions
H1–H5). Fighting starts on the strike day (H1): a contract an offensive
conflict backs, every outfit's, fights no engagement before that
conflict's `strike_day` (`conflict.fightingFrom`, read by
`battle.fightsEngagements`), so a company on station early holds its
position and the local force, standing to from discovery, fights every
contract opposing it from the strike; a v91 save's pre-strike schedule is
not due before the strike and falls due on it. The hire command takes a
side (`contract_control.hireMercCompany`): the position a side offers
today (`conflict.hireStationDay`) wants its company by the strike day for
the aggressor while `preparing` or `threatened` and for the defender while
`threatened`, and by the conflict's `expires_day` for either side while
`open`; none otherwise (`NoPosition`). The policy (`merc_contracts.runDaily`)
hires, conflict by conflict: the aggressor while it prepares (R11b-D3); the
defender while it is threatened, at most `npc_hires_per_side` (1), the
candidates mirrored (neither the aggressor's faction nor a foe of the
defender's; a defender-faction company may defend its own house's world)
and each refused `TooLateToArrive` unless it reaches the strike (H2); and
on each 1st an open conflict's losing side (`conflict.losingSide` of
`politics.resolutionChanceBp` today, the resolution's own strength sum),
when its faction hires, draws once on `.politics` below
`npc_escalation_chance_bp` (3 000, `// TUNE`) and on a hit hires one company
that can arrive before the resolution, the draw spent when none can (H3).
Each hire's cause is derived from its side and station day
(`conflict.hireKind`, `politics.hireCauseText`): a recruitment carries the
conflict's cause, a defence "<defender personage> hires to hold <world>
against <aggressor faction>", an escalation "<side personage>, losing ground
on <world>, hires against <other faction>" (H4), named in the late-arrival
notice and on the company sheet's `cause` line and nowhere else (H5).
Schema v92 admits an escalation's station day on another outfit's contract
whose company left on or after the strike; the v91 → v92 migration changes
no row (`migrateV91ToV92`).

## §E Garrison and cadre: the threat that chooses to come (D3)

- A garrison or cadre offer belongs to a `stability` conflict. The defender is
  the employer (often the planetary ruler), and there is no aggressor yet. The
  opposition is "no named threat".
- **Threat emergence**, one owner `politics.threatEmerges(gs, contract)`, runs
  monthly while the contract is active. Either of these may decide to attack:
  - a pirate organization (motive `profit`, scored by world industry and
    security);
  - an NPC company hired by a personage with a grudge against the ruler (the
    hire has its own cause).

  Either opens a child conflict (`parent_conflict`) with that aggressor and
  cause, and its own §A timeline. The aggressor travels.
- The contract gets a P5a stop and an inbox notice on the child conflict's
  `discovery_day`. The notice names who, why and the expected arrival. The
  opposition joins on its `arrive_day`. Until then, probe battles keep today's
  garrison behaviour (`battle.zig` 129, `hasOpfor` false path).
- **Landed in P5d.1f.** Every hiring world with a ruler holds one standing
  need from the campaign's first day (`border_watch`, `militia_training`,
  `household_guard`, and `den_guard` for a pirate world), posting garrison
  and/or cadre duty for its world's faction with no named threat (enemy
  `PER`, no opposition lances); threat emergence and `parent_conflict` are
  1m's.
- **Landed in P5d.1m** (decisions Q1–Q10). On each 1st, after
  `runSchemes`, `politics.threatEmerges(gs)` walks the unresolved standing
  needs in `ConflictId` order; a need whose position a contract of any
  outfit holds on station (`.active`) may draw a threat (Q1), while the
  unresolved offensive conflicts are below `max_open_conflicts` and its
  world holds none (Q4). Its candidates are `runSchemes`'s own candidate
  rules restricted to its world and the quiet-threat templates
  (`political_event.quietThreat`: an `opening` row of a pirate or against a
  grudge seat, in the stock table `pirate_predation` and `grudge_strike`;
  Q3); with none it draws nothing; else one `.politics` draw below
  `quiet_threat_chance_bp` (2 000, `// TUNE`; Q2) opens a child conflict
  planned by `runSchemes`'s step-3 rules, `parent_conflict` the need. The
  child's aggressor hires through R11b unchanged and its defender reacts by
  H2 and H3 (Q7). On the child's `discovery_day` every player contract
  holding the need's position gets one `.contract` line, "[threat] <world>
  is threatened by <aggressor faction>: <cause>; strike expected <eta>", and
  the `threat_discovered` stop, after `employer_notice` and before
  `payday`, opening F4 Contracts (Q6). From the child's strike day every
  contract holding the position faces the child's strike force and
  aggressor faction (`conflict.threatFacing`, through the one opposition
  owner `politics.positionOpposition`), at garrison cadence and probe scale
  (Q5); a garrison posted or accepted while the child is open carries it.
  From the child's discovery its aggressor side is the side the position
  fights (`merc_contracts.opposingSide`; Q10): the `[opposition]` arrival
  and leaving notices, battle routing, the rival overlay and the `against`
  line read it. At the child's resolution the opposition returns to none
  and `PER`, and the engagement schedule and confirmed orders clear (Q5);
  the outcome changes nothing else of the garrison contract (Q9). A
  garrison holder may take the child's defender positions, not its
  aggressor's, and a holder of the child's aggressor position is refused the
  need's (`politics.warOf`; Q8). The arrival-day wording above is replaced
  by the strike day (Q5, H1).

## §F Narrative surfaces

- **Cause sentence.** Every offer, briefing and conflict detail shows one
  sentence built from the template and its bound personages. Example (style
  only, project-authored, not canon): "Baron Ilse Varga of Zebebelgenubi has
  refused her levy; the Lyran Commonwealth's Duke of Skye hires you to enforce
  it."
- **Timing.** The board shows `on_station_by`, your ETA and the close day. The
  briefing shows the known opposition and each force's expected arrival.
- **Who's who.** A personage detail (REPL `who <id|key>`, and a modal from the
  Contracts detail and the conflict view in the TUI) shows:
  - title, seat, liege, kin, motives and backstory;
  - no provenance label: nothing says where the personage comes from
    (P5d.1d removed the `procedural` label P5d.1a had shown);
  - standing with you;
  - conflicts instigated or targeted;
  - for a merc commander, the company's location and commitment.

  P5d.1b landed the Contracts entry point: `w` on any F4 offer, active or
  closed contract opens a read-only sheet of the contract's world governor,
  employer leader and enemy leader, each the `who` row (since P5d.1d without
  any provenance label), and REPL `who <contract id>` prints the same rows. P5d.1c added
  liege and kin, with rivals, allies and grudges, as relation lines under each
  seat on that sheet and under each personage in `who <world>` and
  `who <contract id>`. The conflict-view entry comes with the conflict view;
  backstory, standing, conflicts and the merc commander come with the
  increments that create them.
- **Conflicts list.** REPL `conflicts` and a TUI pane list open conflicts in
  your rings, with sides, the timeline, known hires and the player's position.
- **Log.** Log lines for:
  - conflict opened (cause);
  - threat discovered;
  - hire made (who, for whom);
  - company departed and arrived;
  - threat emerged;
  - conflict resolved (outcome and consequence for named personages).
- Exact TUI keys and placement are fixed in each increment's plan against
  `docs/tui.md` and rule 39; this document fixes content, not keys.

## §G Competition for positions (D5)

- On a `// TUNE` share of positions, `world_contracts.rollBids` (on
  `.rivals`) sets an NPC bidder and a fill day. A bidder must be able to arrive
  by `on_station_by` (§A).
- The player keeps priority until the fill day. After it, the row stays
  visible as "filled by <company> at <pay>/mo — <cause>". Accepting it refuses
  with typed `PositionFilled` (rule 13, one sentence, one smoke step).
- Causes: `rating`, `standing`, `price`, `arrival` (the bidder's arrival day
  against the player's ETA). Fixed tie order: price, arrival, standing, rating.
- A fill becomes a §D commitment with travel, and can be the player's
  opposition on the other side.

**Landed in P5d.1o** (decisions O1–O9), at schema v96. A bid is per side,
not per player offer (O1): on its posting day (`conflict.postsFrom`) a
hiring offensive side draws once on `.politics` below `bid_chance_bp`
(`competition.rollBid`; `.politics`, not `.rivals`, which the player's
acceptance advances); on a hit a second draw of `bid_fill_days_min` to
`bid_fill_days_max` days gives the fill day, and a fill day not before the
strike records no bid (O2). Pending bids are `GameState.position_bids`.
Standing needs draw none (O6). The markets-phase step is
`competition.runDaily`, after `merc_contracts.runDaily` and before the
board posts: fills, then rolls. On the fill day the side's hire candidates
(`merc_contracts.rankCandidates`), ranked lowest price
(`contract_market.npcPayBase`), then earliest arrival, then
`MercCompanyId` (`competition.Bidder.before`), are tried through the NPC
hire's preparation (`contract_control.prepareHire`); the first admitted is
committed as an ordinary R11 contract for the strike (O3), counted in
`sideHires` and not capped by it (O5); with none admitted the bid lapses,
nothing drawn. On each player board the lowest-`ContractId` open offer of
the side the bidder beats on a cause (`contract.fillCause`: price, arrival
against the player's ETA, standing below 0, rating below C) is marked
filled with the filler and the cause (`competition.boardMarks`, O4); an
offer the bidder beats on nothing stays open. The filled offer stays on its
board until its close day (O8), its `closes` cell reading `filled` and its
brief "filled by <company> at <pay>/mo — <cause>" (O7); `accept` and
`negotiate` refuse it `PositionFilled` before any draw. No log line, news
item or stop. Bids and fills read no player presence, board, acceptance,
rating or standing (§K); the marks alone read them. With the shipped
`// TUNE` values and travel times most bids lapse: the fixed-seed 24-month
report (`competition` tests) rolled 92 sides, 34 bids, 5 late rolls and 53
misses, and every due bid lapsed, each bidder too far to reach the strike.

## §H Corpus: size, provenance and composition (D6, D8)

- **Composition (three layers, each row's layer internal metadata, never
  shown to the player):**
  1. **Canon** — facts restated in project words from Sarna, 3025 state
     only; no per-row citation.
  2. **Authored** — project characters filling named gaps (rulers of notable
     worlds, pirate lords, merc commanders), written for this project.
  3. **Procedural** — rulers for remaining worlds and minor family, generated
     from names tables plus motive/trait tables. One can be promoted to
     authored by adding a data row with the same seat.
- **Scenario count.** A scenario is a reachable binding of (scheme template ×
  instigator role × target relation × position kind set), with its cause text.
  The target is about 3,000: roughly 60 templates × 5 roles × 10 kind/side
  combinations, filtered by preconditions. All counts are `// TUNE`, for John
  to confirm.
- **First corpus** (P5d.1a, 1d, 1e):
  - leaders for every hiring faction (12 at the base; canon where verified in
    §I, otherwise authored and labelled);
  - the §I canon figures;
  - about 20 authored rulers for notable worlds;
  - every other ruler slot procedural;
  - about 12 scheme templates.

  Growth after that is data-only ("P5d content expansion").
- **The corpus as built (P5d.1d):** 20 canon rows (the eight great and
  Periphery leaders, the rulers of New Syrtis, St. Ives and Summer, and nine
  heirs, family and officials), 24 authored rows (leaders of the Marian
  Hegemony, Circinus Federation and Oberon Confederation, and the rulers of
  the 21 hiring worlds of industry 4 or more with no canon ruler), and a
  procedural ruler for every other hiring world. The counts are asserted by
  tests over the table; no player-visible corpus report or count exists.
- Canon enters through `personages.zon` from the planning research in §I;
  the implementer encodes it from that record and needs no web access.

## §I Sarna research record (planning input, retrieved 2026-10-15 and 2026-10-17)

The facts below were read read-only during planning and are restated in
project words; no Sarna prose is copied. They are planning input only: the
game carries no citation, re-verification step or player-facing source
disclosure, and the implementer encodes the P5d.1d plan's restated list
without web access. The URLs below record where planning read; they enter no
data row and no screen.

- **P5d.1d research (2026-10-17).** The P5d.1d plan restates the 3025 figures
  it encodes: the eight faction leaders on their capitals; Michael
  Hasek-Davion (New Syrtis), Candace Liao (St. Ives) and Aldo Lestrade IV
  (Summer) as rulers; and Melissa Steiner, Theodore Kurita and Thomas Marik
  as heirs, Marie Davion-St. Claire, Romano, Tormano, Duggan and Duncan as
  family, and Quintus Allard as acting intelligence head. Thomas, Romano,
  Tormano, Duggan, Duncan and Quintus are placed on their faction's capital
  because the pages give no 3025 seat; placement is a model choice. Dropped
  because the pages read do not confirm a 3025 role, or only a
  disambiguation page was read: Morgan Hasek-Davion, Frederick Steiner, Ryan
  Steiner and Ardan Sortek. No `general` or `noble` row exists. The Concord
  of Kapteyn date (3022 or 3024) and the start of Liao's dealings with
  Michael (3020 or about 3027) remain recorded disagreements; neither is
  encoded.

- **Licence.** Sarna states its content is under the GNU FDL 1.2 unless
  otherwise noted, and that this licensing does not cover the original works or
  trademarked names (https://www.sarna.net/wiki/BattleTechWiki:Copyrights).
- **Era.** The Third Succession War is treated as ending in 3025 and the
  Fourth as breaking out in 3028 (https://www.sarna.net/wiki/Third_Succession_War).
  The Fourth War ran 20 August 3028 – 19 February 3030, Lyran Commonwealth and
  Federated Suns against the Combine, the League and the Confederation
  (https://www.sarna.net/wiki/Fourth_Succession_War). The FedCom alliance
  document was signed in 3022. The Concord of Kapteyn (DC/FWL/CC) is dated 3022
  on the war page and 3024 on the leader pages. This is a **source
  disagreement**, recorded rather than resolved.
- **FS.** Hanse Davion, First Prince from 3013, born 2983, nicknamed the Fox.
  Advisors include Quintus Allard (intelligence) and Ardan Sortek; half-sister
  Marie Davion-St. Claire. He was captured in, and escaped, Operation
  DOPPELGANGER in 3025 (https://www.sarna.net/wiki/Hanse_Davion). Michael
  Hasek-Davion was Duke of New Syrtis and Field Marshal of the Capellan March
  from 3013, married to Marie (3003), with son Morgan. He worked secretly with
  Liao from about 3027 and died on Sian on 14 February 3029
  (https://www.sarna.net/wiki/Michael_Hasek-Davion).
- **LC.** Katrina Steiner, Archon, took power in a 3007 coup against her uncle
  Alessandro. Her daughter Melissa was born in 3010; Katrina issued the Peace
  Proposal in 3020 (https://www.sarna.net/wiki/Katrina_Steiner). Aldo Lestrade
  IV (2981–3029) was Duke of Summer and led Skye separatism with Frederick and
  Ryan Steiner. He plotted against Katrina and Melissa
  (https://www.sarna.net/wiki/Aldo_Lestrade_(31st_c.)).
- **DC.** Takashi Kurita, Coordinator from 3004. His son Theodore was born in
  3000. He survived assassination attempts in 3021, 3023 and 3024, and Wolf's
  Dragoons served the Combine from 3022
  (https://www.sarna.net/wiki/Takashi_Kurita). Theodore was heir and commanded
  the Legion of Vega from the mid-3020s, after a falling-out with his father
  (https://www.sarna.net/wiki/Theodore_Kurita).
- **CC.** Maximilian Liao, Chancellor (2964–3036, nicknamed the Diablo), with
  children Candace, Romano and Tormano. He built up the Maskirovka and the
  Warrior Houses, and dealt secretly with Michael Hasek-Davion from 3020. The
  Liao page dates this 3020 and the Hasek-Davion page about 3027, another
  recorded disagreement. He ran DOPPELGANGER
  (https://www.sarna.net/wiki/Maximilian_Liao).
- **FWL.** Janos Marik, 48th Captain-General, with son and heir Thomas, son
  Duggan and nephew Duncan. Wolf's Dragoons left League service in spring 3020.
  He signed the Concord under Kurita pressure. The Andurien secession came in
  September 3030 (https://www.sarna.net/wiki/Janos_Marik).
- **Periphery.** Thomas Calderon, Protector of the Taurian Concordat, 3017–3055
  (https://www.sarna.net/wiki/Protector_of_the_Realm). Kyalla Centrella,
  Magestrix of Canopus, 3012–3040 (https://www.sarna.net/wiki/Magestrix).
  Neil Avellar II, President of the Outworlds Alliance, 3015–3056
  (https://www.sarna.net/wiki/President_of_the_Outworlds_Alliance).
- **Not researched or unverified:** leaders of the Marian Hegemony, Circinus
  Federation and Oberon Confederation; ComStar's Primus; Combine and Davion
  generals beyond those named; every planetary ruler name.
- **Planet pages generally lack 3025 rulers.**
  https://www.sarna.net/wiki/Hesperus_II gives a noble-ruler title (Duke of
  Hesperus II) with no name, and only an HPG precentor for 3025. So most of the
  234 rulers cannot be canon; this drives D6.

## §J Persistence, determinism, contract mapping

Per increment, never in this document: one schema step per increment that adds
state, taking the next number at its own base (not pre-assigned here). The
rule-51 refusal applies to older stores. The loader fails closed on:

- dangling refs;
- an offer without a conflict;
- a commitment whose company is not under it;
- a movement without a commitment;
- an `arrive_day` that disagrees with the travel rule for its route;
- an NPC hull condition row for a hull not owned by a merc company, or a
  condition outside `HullCondition`'s ranges;
- a company `band` not in `merc_bands.zon`, negative `spares_cbills`, or an
  `understrength_since` later than today. *Replaced by P5d R12:* schema v88
  drops `understrength_since` (P6); its v87 → v88 migration refuses one the
  v87 loader refused;
- a company's `band_since_day` (schema v89, R13-D6) NULL, negative, not an
  integer, before its `founded_day` or after the campaign day. Its v88 →
  v89 migration sets it to the row's `founded_day` and refuses a founding
  day that is not an integer day not after its campaign's;
- a conflict's `parent_conflict` (schema v93, P5d.1m) on a standing row,
  unknown, or naming a conflict that is not standing, is on another world,
  has an id not below the child's or opened after it; a child whose
  defender faction differs from its parent's or whose template is not a
  quiet threat; and a contract holding a standing need's position whose
  opposition is not `politics.positionOpposition` today;
- a conflict's `next_beat_day` (schema v94, P5d.1n.1) on a standing or
  resolved conflict, not strictly between its strike and its resolution, at
  or before today, or not `beat_gap_days_min` to `beat_gap_days_max` days
  after the later of its strike and its last beat; a `conflict_beat` record
  on an unknown or standing conflict, of a template that is not a `beats`
  row, with a sequence not consecutive from 1 in its conflict, a day not
  strictly between its conflict's strike and resolution or after today, a
  gap from its conflict's record before it (or the strike) outside the tuned
  range, out of (day, `ConflictId`) order, or with empty or non-UTF-8 text; a
  `beat` news item naming no record of its conflict, two items for one beat,
  or a beat reference on another kind; and a contract holding an offensive
  position whose opposition is not `politics.positionOpposition` today
  (decision B5);
- a personage's `status` (schema v95, P5d.1n.2) unknown, a deposed
  personage that is no ruler or whose `deposed_day` is missing or after
  today, an active one with a day, a world or faction with no active ruler
  or leader or two, and a deposition with no source or two (a resolved
  `aggressor_won` conflict of a `deposes` template whose defender it is on
  that day, or a `depose_vassal` record whose object it is); a standing
  entry on a missing personage or outside −100..100; an `intrigue` record
  with an id at or above `next_intrigue_id`, a day after today or not on a
  1st, an unknown template, a missing or repeated personage, a world other
  than its effect's or empty or non-UTF-8 text; an `intrigue` news item
  naming a conflict or no loaded record, two items for one record, a record
  on another kind, or one beyond reach of its record's world;
- a pending `position_bid` (schema v96, P5d.1o) on an unknown, resolved or
  standing conflict, on a side whose faction hires no one, before its
  side's posting day, with a fill day at or before today, at or after the
  strike or not `bid_fill_days_min` to `bid_fill_days_max` days after the
  posting day, or out of (`ConflictId`, side) order or twice for a side; a
  filled offer with no backer or board, whose filler is unknown, the
  player's, of another conflict, side or station day, or taken after today,
  or a second filled offer of one board, conflict and side; and a contract
  carrying a fill (`competition.validate`). The executable schema refuses an
  unknown cause, a filler without a cause or the reverse, and a fill on a
  row that is not an offer with a backer.

Every field is classified (rule 45) and digest-covered (rule 53). `.politics`
is a new stream with a permanent salt (rule 57). §L's draws stay on the
existing `.rivals` (identity, base, band at seed) and `.market` (purchases,
upgrades) streams; repair, ledger and ladder draw nothing. Contract rules
mapped: 1, 2, 3, 7, 11–14, 17, 20–24, 29–34, 45–53, 55–59, 61, 67–71, 84, 86.

## §K The living world: progression, news and decisions (D10, D11)

**One event architecture.** Every political happening is an instance of a data
template in `data/tables/political_events.zon`. Scheme templates (§C) are one
family of it. The families are:

- `opening`: a conflict starts;
- `beat`: escalation, a hire, a setback, a betrayal;
- `resolution`: a conflict ends with consequences;
- `intrigue`: non-violent, for example an heir named, a marriage pact, a
  governor deposed, a grudge sworn, an alliance broken.

Each template declares:

- its preconditions over personages, relations, world state and conflict state;
- its effects through existing owners;
- one news sentence;
- optionally, decision options (the P5c option shape and closed cost subset).

Corpus growth is data-only.

**Progression is independent of the player.** One owner,
`politics.advanceWorld(gs)`, runs in the daily tick's markets phase. In order,
it handles:

1. due NPC movements, by (`arrive_day`, `MercCompanyId`);
2. due timeline days and beats, by (day, `ConflictId`): discovery, strike,
   escalation and resolution;
3. once per month, `opening` and `intrigue` templates, by `PersonageId`, then
   template-file order.

A conflict draws its beat schedule (`next_beat_day`, `// TUNE` day ranges) on
`.politics` when it opens.

**Landed in P5d.1e.** `politics.advanceWorld` runs in the markets phase after
the hiring halls churn and before the monthly refreshes. It implements steps
2 and 3 without beats or intrigue: discovery, the strike and NPC-only
resolution by (day, `ConflictId`), each with one `[politics]` log line (an
opening is secret and logs nothing, E3), then `opening` templates on the
1st. Step 1 (NPC companies travelling on contracts) belongs to R11 and beats
to 1n.

**Landed in R11b.** Step 1 is `merc_contracts.runDaily`, in the markets
phase right after `politics.advanceWorld` and before the board posts: the
merc companies' returns, arrivals, releases and payday credits, each by the
player's cores, then the aggressor sides' hires for the conflicts still
preparing. It writes no line or news (R11b-D9); hire and arrival news is a
later item. The asymmetric test above also holds the merc companies'
contracts and movements equal.

**Landed in P5d.1o.** The NPC bids (§G) follow step 1 in the same phase,
before the board posts: `competition.runDaily` fills the bids due today,
then rolls the sides posting today. It reads no player presence, board,
acceptance, rating or standing, so it needs no exception (decision O1); the
asymmetric test and the accepted-position twin also hold the bids, the
fills and `.politics` equal, and a third twin shows a player taking one of a
pending bid's side offers before its fill day changes no filler.

- **Rule:** player presence and visibility are never inputs to progression.
- **Test (asymmetric, rule 71):** two campaigns on the same seed, with the HQ on
  different worlds, have byte-identical personage, conflict, commitment and
  movement state, while their news logs differ.
- **Exception:** the player's own contract results and decision answers do
  change progression, and that is the point of them. Accepting a position does
  not change discovery (§A). One bounded exception more (decision Q1): a
  garrison or cadre position held on station is an input to threat
  emergence (§E), so a standing need draws a threat only while a contract
  holds it on station; nothing else of the player's is, and a campaign
  holding no such contract draws exactly as one never offered it.

**Reach: who hears about it.** One sim owner,
`politics.newsReach(gs, planet_key) ?Reach`, returns the nearest player
presence within the threshold (the distance and which presence), or null. A
presence is:

- every HQ world;
- every company's world, by `posture.companyPosture`:
  - `deployed` / `idle_afield`: its world;
  - `en_route`: its destination contract world;
  - `returning`: its home HQ world.

The position rule moves from the private `queries.companyPlanetKey` into
`posture.companyWorld`, which the reach owner and the transfer queries both
call (rules 3, 29), so one rule serves both.

- **Threshold:** `tuning.politics.news_reach_ly = 100` (`// TUNE`,
  light-years, inclusive, measured by `planet.distanceLy`). It is declared once
  in `data/tables/tuning.zon` with its unit in the name (rules 24, 81), and is
  separate from HQ influence rings, which still gate offers (D10).
- **Evaluation:** reach is evaluated once, on the day the happening becomes
  public, against presences at that day's start, and stored on the item. Public
  days are:
  - preparation: `discovery_day`;
  - a hire: its public day (§A);
  - an arrival: `arrive_day`;
  - anything else: its occurrence day.

  Moving an HQ later never back-fills history. Out-of-reach happenings stay
  queryable through conflict and personage records with no news item.

**News (informational, non-blocking).** A `NewsItem` record has:

- `id` (new `next_news_id`), `day`, `template_key`;
- `conflict` / `personage` refs, `planet_key`;
- `reach_ly` and `reach_from`;
- `severity ∈ {routine, notable, major}`;
- `text`, rendered once at emission and stored as plain validated text
  (rule 41).

Also:

- one campaign-log line per item, in a new `LogCategory.politics`;
- news never holds the turn and never stops advance-until-stop;
- notable and major items go to the P5a digest (D11);
- surfaces: a Desk "Newswire" pane and a REPL `news [n]` from one query,
  `queries.newsRows` (rule 30). It formats and filters but never decides reach
  (rule 29). Rows carry their `NewsId`, conflict and personage ids (rule 32);
- all items persist; the pane shows the newest `// TUNE` count.

**Decisions (modal).** A happening needs a modal only if all three hold:

1. its template has options;
2. it is in reach;
3. the player has a stake, from one owner `politics.playerStake(gs, ev)`. A
   stake is any of:
   - an HQ, deployed company or open contract on the world;
   - a relation or standing with an involved personage above a `// TUNE`
     magnitude;
   - a position or commitment in the conflict.

Otherwise it is news only.

- **Inbox.** The decision goes into the existing `EventQueue` as a
  `politics`-kind event owned by the personage, with `deadline_day` from the
  template (`// TUNE` days). It uses the existing decision modal and answer
  verb.
- **Timing.** It is a P5a stop when it arrives. P5a.7 holds: an auto advance
  stops the day before its deadline. It does not `blocksTurn`, so ordinary
  advancing past the deadline applies the template's named default.
- **Answers.** An answer applies through `politics.answer` (validate, prepare,
  commit; rules 11–13), and its effects feed progression.
- **Unanswerable.** A decision with no answerable option is downgraded to news
  at raise time (rule 1).

**Determinism.** All political draws use `.politics` in the order above. Text
rendering, reach and stake draw nothing. Same seed and same player inputs give
the same world.

**Persistence and digest.** New state:

- `news_item`, `next_news_id`, beat fields;
- `politics`-kind inbox rows;
- `LogCategory.politics`.

Each is classified (rule 45) and digest-covered (rule 53). An unknown template
or dangling ref is `CorruptSave` (rule 47). Stored news text is reloaded, not
regenerated.

**Landed in P5d.1g.** News reach and the Newswire, at schema v75 with the
v74 → v75 migration (an empty `news_item` table and `next_news_id = 1`):

- the position rule lives in `posture.companyWorld`, and the reach owner is
  `news.newsReach(gs, planet_key)` in `sim/news.zig` (not `politics`): the
  nearest HQ or company world within `news_reach_ly = 100` (decision D10),
  an HQ before a company at equal distance, then the lower id, evaluated in
  the markets phase before the day's arrivals and returns;
- news is made for discovery, the strike and resolution of an offensive
  conflict only; an opening stays secret (E3) and a standing need makes
  none;
- decision G1: the news item's `[politics]` line replaces E3's line. A
  happening in reach logs exactly one `[politics]` line and makes one item
  with the same sentence; one out of reach logs no `[politics]` line and
  makes no item, still resolves, still writes its `[world]` line, and stays
  visible through `conflicts` (E2);
- a `NewsItem` stores `id`, `kind`, `conflict`, `reach_from`,
  `reach_from_planet_key` and `text`; its day (the conflict's day for the
  kind), world, template, distance and severity are derived from its
  conflict, never stored, refining the field list above;
- severity: a discovery and a strike are `notable`, a resolution `major`;
  none is `routine` until 1n, so every item reaches the P5a digest through
  its log line;
- `queries.newsRows` serves the Desk NEWSWIRE pane (its newest
  `newswire_rows`, Enter reads one) and REPL `news [n]`; rows carry their
  `NewsId` and conflict id, and show the calendar date of the derived day
  (`clock.Clock.dateOf`, so no date is stored). Personage refs and personage-only items are 1n's.

**Landed in P5d.1n.1.** Scheduled beats (decisions B1–B8), at schema v94
with the v93 → v94 migration (every conflict's `next_beat_day` NULL, an
empty `conflict_beat` table and every news item's `beat` NULL; B8). The
`intrigue` family, personage refs and personage-only news and resolution's
personage consequences are P5d.1n.2's (B1):

- the schedule (B2): `plan`'s last draw on `.politics`, after the strike
  force, is the gap to the first beat (`tuning.politics.beat_gap_days_min =
  20` to `beat_gap_days_max = 40`, `// TUNE`); `next_beat_day` is the strike
  day plus that gap when before `expires_day` (`conflict.nextBeatDay`), else
  null. A standing need has none. Beats fall only strictly between the
  strike and the resolution, so a conflict has at most one due step a day
  (`politics.dueKindOn`);
- the family (B3, B4): `political_events.zon`'s `beats` list
  (`political_event.BeatRow`: key, name, effect, side, weight, sentence),
  six project-authored rows of weight 10; the build refuses a table without
  a `reinforce` and an `attrit` row for each side, so every beat day has a
  candidate. `conflict.beatApplicable` and `conflict.applyBeat` own the
  effects: `reinforce` adds a lance to the side's force (below 255),
  `attrit` takes one (from two or more), `defect` moves one to the other
  side (from two or more, the other below 255); each force keeps its
  quality, lance BV and tons;
- the beat step (`politics.prepareBeat`, in `prepareDue`'s `ConflictId`
  walk): one `.politics` draw picks an applicable row by weight, one draws
  the next gap from the beat day; the sentence is rendered by the one
  template-sentence formatter (`politics.templateText`, which `causeText`
  calls); the forces change through `commitDue`, so the NPC resolution
  chance, H3's losing side, new hires and new postings read them;
- held positions follow (B5): every contract of any outfit holding a
  position of the conflict, or of a threat's parent need, whose
  `positionOpposition` the beat changes takes the new one
  (`Contract.setOpposition`); each such player contract gets one `.contract`
  line tagged with it and its company, "[opposition] <world>: <sentence>",
  stopping nothing. Offers keep their posted snapshot and acceptance takes
  today's; signed pay is never re-priced. A paused engagement is unaffected:
  no day advances while one is in progress;
- the record (B3, B7): `GameState.conflict_beats`, one `conflict.Beat` per
  beat in (day, `ConflictId`) order (conflict, sequence from 1, day,
  template key, rendered text), persisted in `conflict_beat` and reloaded,
  never regenerated; `queries.conflictRows` shows a conflict's latest beat
  and its day at any distance;
- news (B7): G1 unchanged. A beat a presence hears logs one `[politics]`
  line and makes one `notable` item of kind `beat` naming its record
  (`NewsItem.beat`), whose day is the record's; out of reach it makes
  neither and still happens and is recorded;
- the hire beat (B6): §K's "a hire" stays the escalation hire (D14, H3), its
  cause derived (H4) and quiet (H5).

**Landed in P5d.1n.2.** The `intrigue` family, personage-only news and
resolution's personage consequences (§B, §C; decisions N1–N13), at schema
v95 with the v94 → v95 migration (N12):

- the family (N7): `political_events.zon`'s `intrigues` list
  (`political_event.IntrigueRow`: key, name, effect, subject roles,
  motives, weight, sentence with `{instigator}`, `{target}` and `{world}`
  only), four project-authored rows of weight 10: `grudge_sworn`
  (`swear_grudge`), `marriage_pact` (`form_alliance`), `alliance_broken`
  (`break_alliance`) and `governor_removed` (`depose_vassal`). Each effect
  is one rule owner in `sim/intrigue.zig`: two active rulers in
  `relation_reach_ly` whose factions allow the relation, holding none of
  it yet (and for an alliance no rival either); an allied active pair; a
  faction leader over an active vassal of loyalty at most
  `intrigue_depose_loyalty_max` (25, `// TUNE`; N9) that is no side
  personage or instigator of an unresolved offensive conflict;
- the cadence (N8): on each 1st, after `threatEmerges`,
  `intrigue.runMonthly` draws up to `intrigues_per_month` (2, `// TUNE`)
  on `.politics` from every candidate (active subject by `PersonageId`,
  then `intrigues` file order, then object by `PersonageId`), weighted by
  the row's weight times one plus the subject's ambition, each draw
  removing the candidates sharing either personage; then each drawn
  intrigue's effect through its owner (a relation added or removed, or a
  deposition with its successor);
- the record: `GameState.intrigues`, one `personage.Intrigue` per happening
  in id order (`next_intrigue_id`; day, template key, subject, object,
  world, rendered text), persisted in `intrigue` and reloaded, never
  regenerated; `queries.personageHistoryRows` shows a personage's at any
  distance on the who's-who rows;
- personage-only news (N10): G1 unchanged. An intrigue a presence hears
  (`news.newsReach` on the object's seat for `depose_vassal`, the subject's
  otherwise) logs one `[politics]` line and makes one `notable` item of
  kind `intrigue` naming its record (`NewsItem.intrigue`) and no conflict;
  out of reach neither, the intrigue still happening and recorded.
  `queries.newsRows` rows carry their `NewsId`, an optional conflict and an
  optional personage (the subject).

## §L NPC companies are outfits (P1–P7)

Revised 2026-10-22 by John's parity directive, which replaced the earlier
§L1–§L10 operating model (decisions P1–P7). An NPC merc company is an outfit
like the player's: it owns units, forces, people and a base HQ of the
player's own kinds, and every player system runs on them unchanged, or with
only its owner parameter widened. What a player does by hand is NPC policy,
and policy only calls player owners. This restores
`docs/p2-conventional-combat-design.md` §NPC Policy: NPC combat, loss,
repair, salvage and persistence call the same rule owners as the player.
The parity increments R1–R13 ("Increments") deliver it; the capability
check under "What exists today" names the increment that replaces each
NPC-only mechanism.

**Target architecture.**

1. **One owner fact.** `types.Outfit = union(enum) { player, merc_company:
   MercCompanyId }` is carried by `Unit` and `Force` (R1), `Person` (R5a)
   and `Hq` (R6a). A loader refuses any reference across outfits that the rules
   below do not allow.
2. **Shared collections, shared IDs.** NPC entities live in the same
   `gs.units`, `gs.forces`, `gs.people` and `gs.hqs` maps under the same
   `next_*_id` counters. Every accessor (`gs.unit(id)`, …), and so every
   player function that takes an id, works on them unchanged. Battle
   reports, bay jobs and salvage keep one ID space.
3. **Player scope is one predicate per kind** (`Unit.ownedByPlayer`,
   `Force.ownedByPlayer`, `Person.ownedByPlayer` and `Hq.ownedByPlayer`; the
   seat is the player's first HQ). Every walk that renders, aggregates or applies player-only policy —
   queries, checklist, rating, payroll, contract eligibility, starter
   company, commands — admits only `outfit == .player`, from R1 on. A later
   increment opens a rule to NPC outfits by routing that rule's money and
   logs to the entity's own outfit; it never copies the rule.
4. **Commands are the player's.** `commands.execute` refuses a payload
   `UnitId` or `ForceId` that names a non-player entity with `UnknownUnit` /
   `UnknownForce`, so no player command reaches an NPC entity (rules 7, 32).
5. **NPC decisions are policy, not systems.** The monthly NPC pass and the
   NPC battle orders choose: bands, doctrine, and what to buy, sell or
   repair first. Every effect they cause goes through a player owner.

**The choices as made** (John's, 2026-10-22; each in "Product-policy
decisions"): P1 this direction; P2 NPC pilots and techs are `Person`s; P3
the base is an `Hq` with the player's facilities at band levels, no NPC
facility construction yet; P4 faction and PER pools stay out of the first
pass; P5 an NPC hire is a `Contract` of the player's type (§A, §D); P6 an
NPC company folds by the player's solvency rule; P7 the bands stay as
policy data (§L8).

**§L1 Operating base** (the base HQ landed in R6b.1, its board and the
player's delivery in R6b.2). Every company, dissolved ones included, owns exactly
one `Hq` of its outfit, its base HQ (`rivals.mercCompanyBaseHq`), on a world
of its own faction drawn at seed on `.rivals` by `rivals.drawMercCompanyBase`,
weighted by industry like the starter HQ, in a second seeding pass after
every company's identity, band and pool draws, and for a replacement right
after its identity. The base HQ holds its band's tier and facilities
(R6b-D1), the company's cash as its funds (R6b-D4), and its own posted admins
(R6b-D2); a dissolved company keeps it, inert (R6b-D5). Its current world is
derived (the base HQ's world), and its `ready_day` is 0 at seed and the
founding day for a replacement. Each undissolved company's base HQ gets
the player's monthly board after every player and contract-world board, in
company-id order, from the first 1st after its founding (R6b-D3). Its buys
and black-market draws take only what the player's board rule gives that
HQ: its own listings; a world-less faction-surplus listing (or a
liquidation listing a v86 store saved before R10 may still hold)
at its outfit's seat, the base HQ; a dispersed black-market listing on its
own world, never a PER world. Every buy is the player's delivery from the
board's world to the company's home HQ, the same world, so the hull joins
at once and is fieldable that day; fieldable BV, the hire's strength test
(`rivals.mercCompanyBelowLine`) and the battle draw read crewed units only. A dissolved company has no board: its
liquidation strikes the board's listings, and the hulls its liquidation
sells reach no board (R10-D1). No NPC board listing reaches a
player surface. A v75 company
is migrated to the compatibility base of its faction: its capital when
that world is the faction's own, otherwise the faction's world nearest the
capital, ties in catalog order (a `PER` company is based on Star's End;
decision M3 bases every company on a world of its own faction); a v82
company's base HQ is founded on its stored base world with its stored cash
(R6b-D6); a v83 hull arrival is dropped, its hull fieldable from the
migration (R6b-D7).

**§L7 Dissolution** (landed in P5d R12, decision P6). Each payday every
undissolved company first pays the player's owners' monthly bill for its
assets (R12-D1, R12-D2): its payroll at the full rate, its hulls' monthly
bills and its base HQ's upkeep (`rivals.mercCompanyMonthlyBill`), quietly
from its base HQ's funds. Then, in the same monthly pass, it folds by the
player's solvency rule on its own outfit (`treasury.solvency`,
`merc_lifecycle.dissolutionCause`; R12-D3): its cash, the liquidation value
of its own units and base stock and its credit line (the player's formula,
with no loans) together below zero. Every company is judged before any is
sold, so the proceeds never undo a fold. Cash below zero that its assets
still cover keeps the company operating, buying no hull below its reserve
floor, and, once the fold is judged, its cash-pressure ladder sells it back
to zero (§L8 "Growth and pressure", landed in R13, R13-D3). Strength,
its own contract and an overlay rival keep no company (R12-D5); its own
contract running (`rivals.mercCompanyOnContract`, R11b-D8) is read by the
hire's eligibility only (`merc_contracts.hireCandidate`), and a rival naming
it commits nothing (P5d.1k). A folding
company's running contract is breached by the player's recall rule (§D
"Release", R12-D4). A dissolved company is liquidated and a replacement is
founded at `band_1_2`, first billed the next payday. Schema v88 drops
`understrength_since` with its migration; `npc_understrength_runway_months`
is gone. *Replaced by P5d R12:* the interim P5d.4c rule (cash below zero,
twelve whole months below the line since `understrength_since`, and no
active commitment, decisions C1 and C2).

**§L8 Roster bands** (policy data, decision P7). A company has a `band`
(D24): `band_1_2`, `band_3`, `band_4` or `band_5`, matching "1–2 skull
through 5 skull", from `data/tables/merc_bands.zon` (rule 58 validated, rule
59 cited as project-tuned). A band row gives the line target — four
fighting lances, 16 meks (`force.lance_size` × 4), for every band (D23),
with vehicles filling line positions only below `band_4` — the seed mix
(3 / 4 / 3 / 2) and seed capital (20M / 35M / 50M / 75M, D25). P3 adds the
band's base facility levels. The band only selects what the company buys
through the player's buy owners; it is the company's intrinsic tier, while
the contract difficulty the player sees is still `skulls.fromRatioBp` on
actual power (`src/domain/skulls.zig`).

*Growth and pressure* (landed in P5d R13, R13-D1 to R13-D10;
`src/sim/merc_growth.zig`). Every NPC hull buy keeps the company's base
funds at or above its reserve floor, `npc_reserve_months` (3) of its monthly
bill (`rivals.mercCompanyReserveFloor`; R13-D2); repairs, bay work and parts
are recovery and spend within funds alone. A band row's `air_lances` (0 / 0
/ 1 / 1) is its earned air: fighters are bought only once the line is full
and the funds cover the price, the floor and `npc_air_margin_cbills`
(R13-D5); the automatic air reserve is gone, and fighters held beyond the
band's air are kept. Each monthly pass, after the fold, a company below zero
and not out on its own contract (`rivals.mercCompanyOnContract`: a company
returning or idle afield sells; one en route or on station waits) sells
through the player's sale owner, quietly, its reserve assets,
then its kept wrecks, then its cheapest line units down to
`npc_min_viable_lances` lances, until its cash is back at zero (R13-D3). A
whole company at its line target whose funds cover a strictly higher-BV mek
on its board, its floor and `npc_upgrade_margin_cbills` buys it through
`buyHullFor`, sells its weakest standing mek and seats the new one in its
place, at most `npc_upgrades_per_month` a pass (R13-D4). A company is
promoted one band after holding its band `npc_promotion_min_days` (180) with
`npc_promotion_contracts` (2) of its own contracts completed and none
breached since, at strength and at or above its floor, and demoted one band
when its ladder sold a line unit; each change writes one `[merc]` line, sets
`MercCompany.band_since_day` (schema v89) and leaves its base HQ as built
(P3, R13-D6), so every band row shares one `base_tier` (build-validated).

**§L9 No durable passive decay** (policy invariant, restated over units).
Nothing degrades an NPC company's units with the passage of time alone: no
armour, slot or quality loss without a battle, sale or named event, and the
player's own weekly maintenance, which R7 runs for NPC outfits, is the only
routine wear. A company that can afford recovery recovers: at its base HQ,
with treasury and reachable supply, its repair backlog shrinks through the
player's field and mechbay owners and its units climb back to its band
target. **Proof obligation (R13):** a fixed-seed run damages a solvent
company's units, then shows them back at band target and fully repaired
within a bounded number of months given supply; its asymmetric twin (rule
71) with no reachable supply shows it waiting with the logged cause, not
dissolving. *Landed in R13:* the weekly parts pass buys unit armour, one
ton per unit at the base below full armour (R13-D7), so "fully repaired"
can hold; the cause is the company's repair state
(`rivals.mercCompanyRepairState`: `whole`, `repairing` or `awaiting_parts`,
the last when a line of its base's components, spares or armour ledger is
short), shown on its sheet with its band, with no log line (R13-D8). The
proof (`merc_lifecycle` test "a damaged solvent company with supply is back
at its line ...") damages two band_3 companies of sixteen KGC-0000s alike
(two meks wrecked, two AC/20s shot away, all armour at 40 per cent) on
unequal bases: the supplied one is back at its line, crewed, whole and at
full armour by the end of its second month, within a six-month bound, and
stays whole six more; its twin, whose warehouse is over capacity so no
catalogue order can be placed, and whose AC/20 is no board staple, is still
awaiting parts at the bound, undissolved and holding its units. The same run
with each company's funds raised by its own unequal sum ends with each
exactly its own sum apart and every other hashed value, the player's
included, equal, so neither company's money reaches the other or the
player.

**§L10 Surfaces.** An NPC company is shown through the player's own query
rows for units, forces and HQs, selected by outfit: the rows a player view
admits only for `.player` are produced for one `.merc_company` outfit by the
same query owner. Its detail adds the band, line strength against target
and its contract, and shows a cash bucket rather than exact C-bills (D28).
Log lines are the player owners' own, tagged with the company. Keys and
placement are fixed in each increment's plan.

## Redistribution across P5d and later items

Existing items keep their stated scope. Only their position and dependency
notes change, except where marked.

- **P5d.1** becomes this design, followed by the increments P5d.1a–P5d.1p.
- **P5d.2 identity** and **P5d.3 lifecycle and hull disposition** move ahead of
  every increment where a merc company is hired or fights. P5d.3 has a
  regression-first bug (stale active hulls). It must land before a company's
  own roster is the player's opposition.
- **P5d.4 economy** was split into P5d.4a–P5d.4l; 4a–4c landed. The rest is
  replaced by the parity increments R1–R13 (§L, revised 2026-10-22). Every
  clause of its entry maps to one increment: 12 companies / 16 active mechs /
  50M → 4b (kept as policy, §L8); shared mech-market replacement → R9;
  player-equivalent operating costs → R12; liquidation → R12 by the player's
  solvency rule (P6) and R10's sale owner; contract income → R11 (the
  player's contract pay); co-located recruiting → 4k (reads the base HQ's
  world). The cost-bearing increment (R12) comes after R11 so no company
  bleeds cash before it can earn.
- **P5d.5 parity** moves after P5d.1k (present forces are the opposition).
  Its "committed companies fight their real roster" is met for the opposition
  route by P5d.1k; concession and breach when unable to field are met by
  P5d.5a (U1–U3); the rival met as opposing force named with its standing
  moving is met by P5d.5b (V1–V4); doctrine-based withdrawal is met by
  P5d.5c (W1–W3); NPC contracts fighting their own engagements, NPC-vs-NPC
  included, are met by P5d.5d (X1–X5), which completes it.
- **P5d.6–P5d.7** have no dependency and keep their place.
- **P5f.2** (rival bids set the clock) depends on P5d.1o.
- **P5g.2** (field-HQ charter from the local house): the charter's grantor is
  the world's `planetary_ruler` personage (P5d.1a). Wording only.
- **P5g.3** (raidable HQs): becomes a conflict against the player's HQ with a
  travelling aggressor and §A discovery. The raid warning stop fires on
  `discovery_day` (D17). Depends on P5d.1m.
- **P5h.1** "settle a named grudge": the grudge is a personage `grudge` relation
  (P5d.1c). Wording only.
- **P5c content expansion**: unchanged scope. Cross-contract callbacks may link
  an `Actor` to a personage after P5d.1a; noted, not required.
- **P5e, P5g.1, P5g.4, P5h.2–3, P5i**: no dependency on this work; unchanged.

## Increments

Each row is its own approved plan and branch, green on the rule-72 gate. Every
row:

- adds at most one schema step;
- owes owner tests (rule 67), fixed-seed tests, refusal tests that consume
  nothing (rule 13), one injected-failure test per new compound operation
  (rule 69), adversarial persistence for each new table or column (rule 70),
  rule-58 fixtures for each new data family, and both smokes when a surface
  changes;
- updates the affected ARCHITECTURE/GAMEPLAY/docs/tui.md/docs/schema.sql/
  docs/modding.md sections.

"Evidence" names the specific acceptance proof beyond that floor. A "D"
prerequisite is a product-policy decision the increment's plan settles with
John before approval. R11 is delivered as R11a and R11b; elsewhere in this
document "R11" where it describes the hire behaviour means the two together.

| Id | One bounded outcome | Prerequisites | Evidence |
| --- | --- | --- | --- |
| **P5d.2** (existing) | Unique NPC company names and logos | — | as its entry |
| **P5d.3** (existing) | Founding/dissolution logged; cored enemy hulls leave the roster | — | regression test first, as its entry |
| **P5d.1a** personage record | Every hiring world has a procedural `planetary_ruler` and every hiring faction a leader, persisted; `.politics` stream; REPL `who` | this design, D6, D7 | same seed → same rulers; adding `.politics` leaves other streams' values unchanged; load refuses a dangling seat |
| **P5d.1b** who's-who surface | TUI who's-who modal and query rows with the provenance label | 1a | query test; TUI smoke step |
| **P5d.1c** personage relations | `kin/liege/rival/ally/grudge` relations generated and shown | 1a | fixed-seed relation set; dangling endpoint refused |
| **P5d.1d** canon and authored rows | `personages.zon` with internal provenance, rule-58 validator and fixtures; §I canon restated from planning research; no player-facing provenance; schema v72 with its v71 migration; Sarna credit (D8) | 1a, D6–D8 | data-fixtures fail on each broken row; test-asserted counts by layer |
| **P5d.1e** conflict record | Monthly `runSchemes` opens conflicts from about 12 templates with the §A timeline, local and strike forces; NPC-only resolution; REPL `conflicts`; log lines. **Board unchanged.** | 1a, 1c | same seed → same conflicts and days; strike/discovery invariants; resolution writes world state |
| **P5d.1f** board from conflicts | Offers come only from conflicts under the §A posting rules; `conflict_id`, `side`, `on_station_by`, `close_day`; cause line; `TooLateToArrive`, `OppositeSide`; opposition = local/strike force | 1e | no offer without a conflict; no defender offer before `discovery_day`; close-day boundary; both refusals |
| **P5d.1g** news reach and Newswire | `newsReach` (absorbs the company-position rule), `NewsItem`, Newswire pane and `news`, for conflict open/discover/resolve | 1e | 99/100/101 ly; position-independence test; out-of-reach conflict still resolves |
| **P5d.4a** paid NPC black-market buys | NPC black-market draws debit the listing price and respect roster target and cash | P5d.3 | rule-68 regression first (cash unchanged after a draw today); refusal of an unaffordable draw consumes no `.market` draw beyond today's order; digest re-pin explained |
| **P5d.4b** roster bands | `band` on every company; `merc_bands.zon` (validated, fixtures); band-scaled seed (four lances, 12 companies, capital per D25); fill-to-target and readiness read band targets instead of the flat 8 | P5d.4a, D23–D25 | seed composition per band by fixed seed; eligibility at band target; data-fixtures fail each broken band row |
| **P5d.4c** dissolution safeguard | Dissolution only on cash < 0 **and** 12-month understrength **and** no active commitment; `understrength_since` persisted; logged cause | P5d.4b | low-BV company with cash survives; runway 11/12/13-month boundary; replacement still spawns; load refuses a future `understrength_since` |
| **P5d.1h** NPC operating base and location | Every NPC company has a base (§L1) and current world and a flat `ready_day`; base market reach for purchases (D21); shown in the company list. No movement yet | P5d.2, P5d.3, P5d.4b | seeded base fixed by seed; asymmetric two-base purchase test (rule 71); off-world buy not fieldable before arrival; load refuses an unknown world |
| **R1** outfit ownership | `Unit` and `Force` carry an `Outfit`; every unit and force walk is player-scoped through one predicate; commands refuse NPC ids; persisted at v78; this design's revision | — | isolation twin over a weekly, payday and monthly pass and a deployed engagement; query isolation; command refusals consume nothing; round trip, load refusals and the v77 → v78 migration |
| **R2** NPC hulls are units | Each merc company's meks and reserves as `Unit`s (full slots from the chassis loadout) in its own company `Force` with lances by the player's TO&E rules; `merc_company_rosters` and its table go; seed, lifecycle buy, paid draw and liquidation create and remove units; strength predicates read units (hull-only, named narrowly); migration builds pristine units from v78 rosters | R1 | migration fixture; seed composition unchanged per band |
| **R3** per-hit battle damage both sides | On a merc contract the enemy line takes phase hits from the same verdicts read from its side (`battle_phases` `Final.enemy_hits`): `lineHits` at the mirrored contact band (`ContactBand.mirror`), `decisiveHits` for the mirrored outcome (`Outcome.mirror`: decisive victory ↔ rout, victory ↔ defeat, draw ↔ draw) at standard ROE with no reserve, the larger of the two, and a pursuit that runs it down adds `extraHits` at its `enemy_loss_bonus_pct`; `applyHits` damages the drawn units; the destroyed units are the enemy's losses (destroyed BV, salvage candidates, lost-field wrecks, removal) and the rest keep their damage and stay drawable; fielded BV is chassis BV × condition; the merc outcome roll and exclusion scan are gone, and faction and PER pools keep both (P4); no tuning, schema or AAR change | R2, P4 | the same per-hit owner on both sides; balance run reported |
| **R4** wreck custody parity | The holder keeps the wrecks: a merc company holding the field keeps its destroyed drawn units as `.destroyed` wrecks with their damage, in their lance seats, its hulls still its own, as a held field keeps the player's; they are never drawn or counted again; the merc re-home and merc dispersal are gone, and faction and PER pools keep theirs (P4); a liquidation strikes a wreck off and finalizes its hull (`finalizeDestroyedWreck`) instead of listing it; no NPC drag-off roll, and a player hull lost to a merc company stays a held hull | R3 | asymmetric field-holder test |
| **R5a** person ownership | `Person` carries an `Outfit`; every person walk is player-scoped through one predicate; commands and queries read an NPC person id as unknown; seat owners stay within the person's outfit; persisted at v80; no production path creates an NPC person | R2, P2 | person isolation twin over a weekly, payday and monthly pass and a deployed engagement; query isolation; command refusals consume nothing; round trip, load refusals and the v79 → v80 migration |
| **R5b** NPC crews | Pilots and techs as `Person`s of the outfit, hired at seed and founding; casualties apply; NPC readiness is the player's crewed readiness; the hull-only predicate and the BV insolvency floor go | R5a, P2 | casualty on an NPC pilot by the player's per-hit code |
| **R6a** HQ ownership | `Hq` carries an `Outfit`; every HQ walk is player-scoped through one predicate and the seat is the player's first HQ; commands and queries read an NPC HQ id as unknown; persisted at v82; no production path creates an NPC HQ | R2 | HQ isolation twin over a weekly, payday and monthly pass and a deployed engagement; seat with a foreign HQ first; query isolation; command refusals consume nothing; round trip, load refusals and the v81 → v82 migration |
| **R6b.1** NPC base HQ (landed) | The base is an `Hq` in the outfit with P3's facilities at its band's levels (R6b-D1), staffed by the company's own admins (R6b-D2); cash moves from `cbills` to its treasury with no NPC ledger row (R6b-D4); a dissolved company keeps its base, inert (R6b-D5); `home_planet_key` goes and `ready_day` stays; schema v83 (R6b-D6). Interim reach (60 ly from the base HQ's world) and arrival are unchanged | R6a, P3 | asymmetric two-base purchase test (rule 71) |
| **R6b.2** NPC board and delivery (landed) | Reach is the base HQ's board and arrival the player's delivery (R6b-D3); `npc_base.zig`, `merc_hull_arrivals` and `npc_market_reach_ly` go; a dissolved company has no board; no NPC board listing reaches a player surface; schema v84 drops the arrivals (R6b-D7) | R6b.1 | asymmetric two-base purchase test (rule 71), restated for the board |
| **R7** field repair parity (landed) | Weekly maintenance and repairs and the post-battle repair push run for NPC outfits (their techs, company or HQ stock, treasury); the push order comes from doctrine | R5b, R6b.2 | repair cost equals the player's for the same slot |
| **R8** mechbay parity (landed) | NPC structural repair, rebuild and fabrication at its base HQ by `hq_ops` once home; a write-off follows `beyondEconomicalRepair` (R8-D1–D5; schema v85) | R7 | bay limits apply to NPC jobs |
| **R9a** hull procurement (landed) | Every NPC hull bought by `buyHullFor` → `buyListing` at its base HQ in its outfit's buy scope, chosen by `rivals.mercCompanyHullPick`; `selectNpcProcurement`, `stageBuy` and the merc draw path go (R9-D1–D5) | R6b.2, R8 | refusal consumes nothing; shared market |
| **R9b** parts procurement (landed) | NPC field spares and components bought by the board part buy and `orderPart` at its base, chosen by `spareDemand` / `componentDemand` (`rivals.mercCompanyPartsPass`); quiet deliveries; schema v86 (R9b-D1–D3) | R9a | refusal consumes nothing; shared market |
| **R10** sale parity (landed) | Every NPC sale, liquidation included, uses the player's sale owner at real condition; `planLiquidation` goes | R9b | sale price equals `unitSaleValue` |
| **R11a** contract ownership (landed) | Every contract belongs to its company's outfit; player walks, views and commands see only the player's; no production path creates an NPC contract; no schema step | R5b, R6b.2, P5 | contract isolation twin over a weekly, payday and monthly pass and a deployed engagement; query isolation; command refusals consume nothing; `OppositeSide` per outfit |
| **R11b** NPC hires, travel, pay and release (replaces 1i/1j) (landed) | Conflicts' aggressor (and later defender) positions are taken by NPC company forces as `Contract`s under the player's acceptance, travel, pay and release rules | R11a | `arrive_day` equals the player rule for the same route; late candidate refused |
| **R12** operating costs and solvency (landed) | The player's monthly bill, payroll and HQ upkeep owners charge NPC outfits; dissolution follows P6 (R12-D1–D6; schema v88) | R11b, P6 | an idle company's burn equals the player owners' for the same assets |
| **R13** NPC policy growth (landed) | Upgrades, the cash-pressure ladder, earned air and promotion (former 4g–4j policy) as policy calling R9/R10; the §L9 recovery proof; NPC armour bought by the parts pass; the reserve floor on every NPC hull buy; schema v89 (`band_since_day`) (R13-D1–D10) | R12 | §L9 recovery and its no-supply twin |
| **P5d.1k** present forces are the opposition (landed) | `forcesPresent` (the NPC companies on a contract on the world) feeds `opforPool` and the briefing; counter-hire deleted; rival overlay links; late-arrival notice | 1f, R11b | asymmetric two-world locality (rule 71); company in transit not fighting; no draw at acceptance |
| **P5d.1l** defender reaction and late hiring (landed) | Discovery alerts, and defender and escalation hires as NPC company contracts per D13/D14, each with a cause (H1–H5; schema v92) | 1k | hire only if it can arrive; escalation independent of the player |
| **P5d.1m** quiet-contract threats (landed) | Garrison/cadre (D3) threats as travelling child conflicts whose NPC companies come on a contract; stop on discovery (Q1–Q10; schema v93) | 1k | stop the day of discovery; opposition joins on arrival |
| **P5d.1n.1** scheduled beats (landed) | `political_events.zon` `beat` family; each offensive conflict's beat schedule from its strike; beats change the forces and the held positions follow; persisted beat records and beat news (B1–B8; schema v94) | 1c, 1g | beat order by (day, id); stored text survives a template edit |
| **P5d.1n.2** intrigue — landed | `intrigue` family on each 1st by `PersonageId`; personage refs and personage-only news; resolution's personage consequences (deposition, grudges, standing) | 1n.1, 1c, 1g | landed: decisions N1–N13 at schema v95; owner tests for status, succession, standing and each intrigue effect; resolution and intrigue reach twins; position-independence twins; failure-atomicity sweeps of a resolution day and a 1st; v94 → v95 migration fixture, failure and refusal tests |
| **P5d.1o** competition (landed) | NPC bids fill positions (`PositionFilled`, causes incl. `arrival`); a fill is an R11 contract | 1f, R11b | landed: decisions O1–O9 at schema v96; per-side bids on `.politics`; the cause owner's table test (§G's order); bidder tie order; close-day priority; per-board marking on two asymmetric boards; refusals with the full digest unchanged; position-independence twins with fills and lapses; failure-atomicity sweeps of a fill day and a roll day; v95 → v96 migration fixture, failure and refusal tests; fixed-seed report |
| **P5d.1p** political decisions | In-reach, stake-bearing happenings raise personage-owned inbox decisions with deadline and default | 1g, 1n | stake/no-stake; P5a.7 day-before stop; default on ordinary advance |
| **P5d.4k** co-located recruiting (landed) | A rival whose base HQ is on, or whose company is present at, the player's world recruits a discontented person through the existing retention rules; the departure names the rival (P5d.4's added rule; CR1–CR5) | R6b.2, 1m | asymmetric two-world test (rule 71); departure log names the company |
| **P5d.4l** NPC artillery (not scheduled) | John's choice (2026-12-10): not at this time. Do not start it. If later dispatched, NPC artillery uses the player's formation records under an outfit, then earned artillery growth | explicit dispatch | defined by its own plan |
| **P5d.5a** unable to field (landed) | An engagement in which the player fields nobody is conceded even when the enemy forfeits (U1); the player's combat-ineffectiveness clock runs for every NPC contract on station and past the grace window breaches it by `breachMercCompanyContract` (U2), with one `[opposition]` line to a player holding the other side (U3); no schema step | 1k, U1–U3 | regression first (nothing fielded on either side was a victory); asymmetric two-world locality (rule 71); breach and notice failure atomicity (rule 69) |
| **P5d.5b** the rival met (landed) | A battle report records the merc company an engagement met and the rival on the contract that names it (`rivals.opposingRival`, V1), a concession after the company was drawn included (V4); the rival's standing moves by the operation scale through the battle's combat band (V2); the AAR, the after-action sheet and the `against` line name them (V3); schema v90 with its v89 → v90 migration | 5a, V1–V4 | asymmetric two-world locality (rule 71); staged-rival isolation and publication, failure atomicity (rule 69); v89 fixture, per-step failure and refusal tests (rule 51) |
| **P5d.5c** doctrine-based withdrawal (landed) | A merc company the player meets fights under the ROE its doctrine picks (`rivals.mercCompanyStandingRoe`), its employer's integrated command forcing hold, through the one `battle.effectiveRoe` (W2) and the player's ROE rules: its roll counts against the player's rolls and a lost fight costs its line that ROE's share, the field the player's rule (W1); the AAR and the after-action sheet name it (W3); schema v91 with its v90 → v91 migration | 5b, W1–W3 | owner table and plain-shift rule tests; replay under the recorded ROE; asymmetric two-world locality (rule 71); failure atomicity (rule 69); v90 fixture, per-step failure and refusal tests (rule 51) |
| **P5d.5d** NPC engagements (landed) | Every NPC contract on station that faces a threat fights its own engagements on the player's schedule, in the daily tick on `.rivals` (X1), against what the player's routing gives its side (`battle.opforPool`: the companies on station on the other side in turn, NPC-vs-NPC, else the house or local force), its line by the player's side owner without the player's field logistics (X2), under its doctrine's ROE and the unattended orders (X3); hits, casualties, custody, records, counters and each company's repair push by the player's owners and nothing else (X4), quietly (X5); no schema step | 5c, X1–X5 | schedule and no-hold tests; fixed-seed course and per-hit replay; custody both ways; NPC-vs-NPC fixture; nothing-to-fight; quiet twin; asymmetric two-world locality (rule 71); failure atomicity and the advance backup (rules 17, 69); save, load and continue (rule 70) |
| **P5d.5** (complete) | Parity as its entry: the opposition route met by 1k, the unable-to-field rule by 5a, the rival met by 5b, the doctrine-based withdrawal by 5c and NPC contracts fighting their own engagements with their own units (NPC-vs-NPC) by 5d | 5d | as its entry |
| **P5d content expansion** | Corpus growth toward the §H target; data only | 1d, 1n | corpus report |

No increment needs another increment's unlanded state beyond its listed
prerequisites, and no increment adds a recurring cost before the increment
that provides the matching income (R12 after R11).

**Delivery order:** P5d.2, P5d.3, 4a, 4b, 4c, 1a, 1b, 1c, 1d, 1e, 1f, 1g, 1h
(all landed), then the parity increments R1, R2, R3, R4, R5a, R5b, R6a, R6b.1,
R6b.2, R7, R8, R9, R10, R11a, R11b, R12, R13, then the political chain R11b → 1k (the companies on
contracts are the opposition; the counter-hire goes) → P5d.5 → 1l, 1m (hires
as R11 contracts) → 4k (co-located recruiting reads the base HQ's world) →
1n, 1o (a fill is an R11 contract), 1p → 4l (D29; NPC artillery can use the
player's formation records under an outfit) → content expansion →
P5d.6–P5d.7. Each row's prerequisites, not this list, are binding: an
independent row may move earlier if John asks.

**First increment.** P5d.3 is the recommended first increment: it is a known
regression-first roster bug, it is a prerequisite of every company increment,
and it needs no policy decision. Then 4a (a second suspected defect,
regression first). P5d.1a remains the first political increment and needs D6
and D7.

## Requirement mapping

Every product direction and every clause of the previous ROADMAP P5d.1 and
P5d.4 entries maps to the section and increment(s) that own it. Where a clause
spans two increments, the row says which part each delivers. No clause is
removed.

| Requirement | Section | Increment(s) |
| --- | --- | --- |
| Direction 1 — each company keeps its own roster | §D, §L | 4b (band roster target); R2 (its units in its own force); 1k (a present company fights with its own units); P5d.5d (landed: an NPC contract fights its own engagements with its own units, NPC-vs-NPC included, X1–X5) |
| Direction 2 — contracts come from employer-backed conflicts | §B, §C | 1e (conflicts); 1f (offers only from conflicts) |
| Direction 3 — garrison/cadre exception | §E | 1f (`stability` postings); 1m (landed: a threat emerges while the position is held on station, Q1–Q10) |
| Direction 4 — no post-acceptance counter-hire | §A, §D "Rival overlay" | 1k (counter-hire deleted) |
| Direction 5 — characters and political conflict, canon kept apart | §B, §H, §I | 1a, 1b, 1c, 1d |
| Direction 6 — progression without the player; news within 100 ly; news vs decisions | §K | 1e (progression); 1g (reach and news); 1n.1 (scheduled beats); 1n.2 (intrigue, personage-only news, resolution consequences; landed); 1p (decisions) |
| Direction 7 — NPC travel with cost; causal timing | §A, §D | 1h (location); R11 (hires as contracts under the player's travel and transport terms); 1l (defender and late hires) |
| Direction 8 — documentation first; small increments | this document | the increment table |
| Direction 9 — NPC companies run as companies | §L | 4a–4c; 1h (base); R1–R13 (on the player's systems) |
| Direction 10 — scale and provenance | §B coverage, §H, §I | 1a (procedural rulers); 1d (canon and authored rows); content expansion |
| P5d.1 — shared world conflicts | §C | 1e |
| P5d.1 — typed opposing forces (faction, pirate or named merc company) | §A "opposing force", §E | 1f (faction local/strike forces); 1m (landed: pirate and grudge threats to quiet contracts, their companies on contract; Q3, Q5, Q7); 1k (named merc companies present) |
| P5d.1 — player offers | §A, §C | 1f |
| P5d.1 — NPC commitments | §D | R11 (an NPC company's contract) |
| P5d.1 — location and transit | §A | 1h (location); R6b.1 (base HQ); R11 (transit) |
| P5d.1 — pay | §D | R11 (the player's contract pay into the company's treasury) |
| P5d.1 — readiness | §D | R5b (the player's crewed readiness); R11 (readiness test for a hire) |
| P5d.1 — withdrawal | §D "Release" | R11 (contract ended at its end or resolution); P5d.5c (landed: doctrine-based battle withdrawal, W1–W3) |
| P5d.1 — breach | §D "Release" | R11 (contract breached on dissolution); P5d.5a (landed: concede or breach when unable to field, U1–U3) |
| P5d.5 — added rule: a rival met as opposing force is named in the briefing and the after-action report, and its standing moves | §D "Rival overlay" | P5d.5b (landed: V1–V4) |
| P5d.1 — completion | §D "Release", §C resolution | R11 |
| P5d.1 — NPC companies bid on the offers the player sees | §G | 1o (landed: a bid per side of the conflict the offers serve, O1) |
| P5d.1 — the board says who took it and at what price | §G | 1o (landed: the filled offer's brief, O7) |
| P5d.1 — a lost bid names its cause (rating, standing, price, speed) | §G | 1o (landed; speed is `arrival`, the bidder's arrival day against the player's ETA; O4) |
| P5d.4 — 12 companies / 16 active mechs / 50M | §L8 | 4b (D23–D25 set how the 50M applies per band); R2 (as units) |
| P5d.4 — shared mech-market replacement | §L | 4b (band targets); R9 (the player's buy owners at the base HQ); R13 (upgrades) |
| P5d.4 — player-equivalent operating costs | §L | R12 (landed: the player's own bill owners) |
| P5d.4 — 12-month understrength runway | §L7 | 4c (landed); replaced by the player's solvency rule in R12 (landed, P6) |
| P5d.4 — contract income | §D | R11 (the player's contract pay) |
| P5d.4 — liquidation only after no cash, understrength and no active contract | §L7 | 4c (landed); R12 (landed: the player's solvency rule, P6); R10 (liquidation through the player's sale owner) |
| P5d.4 — a co-located rival recruits a discontented person | §L | 4k (reads the base HQ's world, R6b.1; after R6b.2) |

## Product-policy decisions

**D1 is John's choice.** For D2–D28 no separate choice by John is recorded.
D29 is John's choice (2026-12-10): not at this time. It is settled. Do not
stop a later plan to ask it again.
This design is written to the recommendation shown for each; the alternatives
are recorded and are not adopted here. An increment that lists a decision as a
prerequisite settles it with John in that increment's plan, and an increment
whose design depends on a different choice is re-planned.

- **D1 — travel.** *John's choice:* NPC companies travel under the player's
  rule (§A). *Rejected:* presence from the hire day; no NPC location.
- **D2 — conflicts persisted and first.** *Recommended:* yes (§C).
  *Alternative:* conflicts derived from offers (the replaced model).
- **D3 — scope of the "threat comes later" exception.** "No defensive contract
  without a looming threat" interacts with direction 3.
  - *Recommended:* garrison and cadre are the only exception (standing need,
    §E). Security and relief require a discovered threat. Riot comes from an
    insurrection conflict with a named local instigator.
  - *Alternatives:* add security to the exception; or all four garrison-class
    kinds.
- **D4 — "its own roster".** *Recommended:* hull roster, quality and a named
  commander personage. *Alternative:* named NPC pilots. **Superseded by
  P1–P7 (2026-10-22):** the roster is the company's own units, crewed by its
  own people (P2).
- **D5 — competition.** *Recommended:* P5d.1o with causes rating, standing,
  price and arrival. *Alternatives:* drop bidding; move it to P5f.
  **Settled by O1–O9** (the P5d.1o plan): the recommendation.
- **D6 — corpus.** *Recommended:* three labelled layers. Procedural rulers come
  first (1a), and canon and authored rows follow (1d). The target is about
  3,000 scenarios from about 60 templates. *Alternatives:* authored-only;
  canon-only. **John's choice (P5d.1a plan):** the recommendation —
  procedural rows first, in 1a; canon and authored rows in 1d. Until 1d
  every faction leader is procedural too, labelled `procedural`; 1d
  replaces the procedural leaders.
- **D7 — era and canon.** *Recommended:* canon is the 3025-01-01 state only;
  history is the sim's own. *Alternatives:* scripted canon milestones;
  fictional leaders only. **John's choice (P5d.1a plan):** the
  recommendation. 1a generates no canon and reads no year; how 1d's 3025
  canon applies to another start year is left to 1d.
- **D8 — Sarna text.** *Recommended:* restate facts, cite the URL per row, copy
  no prose, credit Sarna in 1d. *Alternative:* adapt GFDL text after a
  licensing decision. **John's choice (P5d.1d plan):** restate facts in
  project words and copy no prose, with no per-row URL, retrieval date or
  citation field and no validator check on sources; `README.md`
  "Attribution" and the ARCHITECTURE.md "Licensing note" credit Sarna
  (BattleTechWiki) as the source of the restated setting facts.
- **P5d.1d decisions. John's choices (P5d.1d plan):**
  - *Directions.* The game needs no external-source validation or citation;
    Sarna research is read-only planning input restated in project words;
    no player-facing provenance anywhere in the game UI (the founding
    wizard's company pane is the "Starting company"); every schema change
    includes a migration (applied to 1d; standing policy in
    [contract rule 51](engineering-contract.md#51-save-format-support-is-explicit)).
  - *Y1 — start years.* Every data row has an era window; stock rows are
    3025–3025. A campaign seats a row only in a start year its window holds;
    other start years are seeded exactly as before.
  - *K2 — kin.* Two data rows sharing a non-empty `family_key` are kin;
    procedural pairs stay K1; a data row and a procedural row never are.
  - *A1 — authored layer.* Authored leaders for MH, CIR and OBR, and an
    authored ruler for each of the 21 hiring worlds of industry 4 or more
    with no canon ruler.
  - *T1 — titles.* A data row shows its own title, a procedural row the
    generic one; no label marks either, and authored rows use styled titles
    too, so a styled title does not mean canon.
  - *M1 — migrated campaigns.* The v71 → v72 migration keeps every existing
    personage procedural with empty `key` and `family_key` and adds no data
    row; a new 3025 campaign gets the canon figures.
- **P5d.1e decisions. John's choices (P5d.1e plan):**
  - *E1 — the first template set.* The 12 opening templates of the plan,
    each buildable from today's roles, motives, relations, factions and
    world data: corporate seizure becomes `industrial_seizure` by a ruler,
    insurrection becomes `sponsored_unrest` by a hostile neighbour, and
    pirate predation is instigated by a `PER` world's ruler. `stability`
    moves to 1f.
  - *E2 — what `conflicts` shows before news reach.* Every conflict whose
    `discovery_day` has come, at any distance: threatened, open and
    resolved. A `preparing` conflict is shown nowhere; 1g adds reach and 1f
    ring-gated positions.
  - *E3 — log lines.* In `LogCategory.politics`: on discovery, on fighting
    starting and on resolution. Opening is not logged.
  - *E4 — NPC-only resolution.* The aggressor wins with chance `strike BV /
    (strike BV + local BV)` in basis points, decided by one `.politics`
    draw; commitments join the sum in 1j, and no faction weight is added.
    (The commitment term landed with P5d.1k: R11b-D10, §C "Landed in
    P5d.1k".)
  - *E5 — consequences of resolution.* Resolution writes `outcome` and moves
    the target world's `world_states` through the existing owner; personage
    consequences go to 1n.
  - *E6 — defender intelligence.* One flat lag range, shortened by a fixed
    `intel_chief_cut_days` when the defender faction has an
    `intelligence_chief` personage.
- **P5d.1f decisions. John's choices (P5d.1f plan):**
  - *F1 — the `stability` backer.* One `Conflict` record with a defender-only
    `standing` family (optional aggressor side, a `family` column, a
    `standing` status), not a separate entity, so every contract keeps one
    `conflict_id`.
  - *F2 — board cadence.* Positions post on the day their rule allows and
    close on their own `close_day`; the monthly clear ends; payday no longer
    names a board refresh, and a between-contracts `positions_posted` stop
    restates it as "new positions posted".
  - *F3 — board density.* Each side posts up to `positions_per_side`
    (`// TUNE`) positions per board from its kinds, under the existing
    per-HQ, per-kind and garrison-class caps.
  - *F4 — the opposition before `forcesPresent`.* An offer's opposition is
    the backer's stored force at posting (the `local_force` for an
    aggressor's position, the `strike_force` for a defender's, none for a
    standing need's); offers no longer roll their own.
- **P5d.1g decision. John's choice (P5d.1g plan):**
  - *G1 — `[politics]` lines out of reach.* The news item's log line
    replaces E3's: an in-reach discovery, strike or resolution logs one
    `[politics]` line, its news item's; an out-of-reach one logs none and
    makes no item. The `[world]` resolution line is written at any distance.
- **D9 — playtest gate.** The gate entry is unchecked on `main`, and no verdict
  from John is recorded on `main`. *Recommended:* check it, worded as John's
  verdict, once John confirms it. *Alternative:* leave it for separate
  reconciliation. Until John confirms, the gate stays unchecked.
- **D10 — news reach.** *John's choice (P5d.1g plan):* a fixed 100 ly from
  every HQ and every company presence. *Alternatives:* `max(news_reach_ly,
  influenceLy)`; HQs only.
- **D11 — does news stop time?** *John's choice (P5d.1g plan):* no; only
  decisions stop. *Alternative:* `major` news in reach stops.
- **D12 — threat intelligence and discovery.**
  - *Recommended:* discovery = the earlier of an intelligence lag after T0
    (shortened by defender intelligence) and a last-leg detection warning. It
    never depends on the player. The player sees aggressor recruiting in their
    rings and learns of the threat with the defender.
  - *Alternatives:* defender knows at T0 (no surprise); detection-only (always
    short notice); a player intelligence asset (HPG/spies) that reveals
    `preparing` conflicts early (a later item).
- **D13 — defender reaction on discovery.**
  - *Recommended:* alert the local force, post defender positions, and hire NPC
    companies that can arrive by the strike day.
  - *Alternatives:* positions only (no NPC defender hires); add a house
    reinforcement force that travels from the nearest own world (mirrors D19).
  - *Settled by P5d.1l decisions H1, H2, H4, H5* (below).
- **D14 — emergency late hiring.**
  - *Recommended:* a monthly escalation hire during `open` fighting, each with
    a cause beat, joining only on arrival.
  - *Alternatives:* none after discovery; or unlimited hiring until resolution
    (more volatile).
  - *Settled by P5d.1l decisions H3, H4, H5* (below).
- **D15 — what posts when, and board cadence.**
  - *Recommended:* aggressor positions from T0, defender positions from
    discovery, and garrison/cadre any time. Positions post daily with their own
    close day (ETA + grace). The monthly clear ends. Late acceptance is refused
    `TooLateToArrive`.
  - *Alternatives:* keep the monthly board and require conflicts to plan at
    least 1 month + max travel ahead; or allow late arrival with reduced pay
    instead of a refusal.
- **D16 — one side per conflict.** *Recommended:* refuse the other side's
  positions while holding one (`OppositeSide`). *Alternative:* allow
  double-dealing with a standing penalty when found out.
- **D17 — HQ raids (P5g.3) use the conflict timeline.** *Recommended:* yes; the
  warning stop fires on discovery, and the raider travels. *Alternative:* keep
  P5g.3 as written (contact-window warning only).
- **D18 — NPC travel cost.** *Recommended:* time plus a per-jump fee, with the
  employer's transport share fixed at hire. *Alternative:* time only (money
  waits for P5d.4f).
- **D19 — the aggressor's own house force.** *Recommended:* yes, a
  `strike_force` from the aggressor faction travels from its nearest world and
  sets `strike_day`. *Alternative:* aggressors fight only through hired
  companies and the player (strike day then set by the first hire's arrival).
- **D20 — what an NPC base is.** *Recommended:* a base world with a band-set
  repair capacity; no facility construction. *Alternatives:* NPC companies
  build HQ facilities like the player (large scope); no base (repair
  anywhere, which loses the reason to go home). **John's choice (P5d.1h
  plan):** the recommendation. **Superseded by P1–P7 (2026-10-22):** the
  base is an `Hq` of the player's kind (P3).
- **D21 — NPC market reach.** *Recommended:* purchases only from listings on or
  within `npc_market_reach_ly` of the base, off-world buys arriving by the
  shared travel rule. *Alternatives:* keep today's galaxy-wide reach (no
  locality); the player's `Hq.influenceLy` rings. **John's choice (P5d.1h
  plan):** the recommendation, with world-less wholesale listings buyable from
  every base and delivered from the seller's capital (§L1 "Landed in P5d.1h").
  **Superseded by R6b-D3 (landed in R6b.2):** reach is the base HQ's board.
- **D22 — parts model.** *Recommended:* an abstract spares stock in C-bills.
  *Alternative:* per-part inventories like the player (much larger state and
  test surface). **Superseded by P1–P7 (2026-10-22):** NPC parts are real
  per-part stock bought by the player's part orders (R9).
- **D23 — "four fighting lances" per band.** *Recommended:* every band targets
  four lances (16 meks, matching P5d.4's approved 16-mek target); bands differ
  by weight mix, quality, capital and growth rights; vehicles substitute only
  below `band_4`. *Alternative:* lances scale with band (1–2 skull = 1–2
  lances … 5 skull = 4 lances plus support), which conflicts with the approved
  flat 16-mek target unless John replaces it. **John's choice (P5d.4b plan):**
  the recommendation — four lances for every band, vehicles fill line positions
  only below `band_4`.
- **D24 — band scale.** *Recommended:* four bands `1–2`, `3`, `4`, `5` skulls as
  an intrinsic tier, distinct from the per-contract skull rating computed by
  `skulls.zig`. *Alternatives:* five whole-skull bands; half-skull bands
  matching `skulls.zon`. **John's choice (P5d.4b plan):** the recommendation —
  `band_1_2`, `band_3`, `band_4`, `band_5`.
- **D25 — seed capital and population.** *Recommended:* keep 12 companies;
  50M is the `band_4` capital, other bands scale (`// TUNE`), with a fixed
  seed band mix. *Alternative:* flat 50M for every band, as the P5d.4 entry
  literally says. **John's choice (P5d.4b plan):** the recommendation — 12
  companies seeded 3 / 4 / 3 / 2 across `band_1_2` / `band_3` / `band_4` /
  `band_5`, with capital 20M / 35M / 50M / 75M C-bills (`// TUNE`,
  project-tuned, `data/tables/merc_bands.zon`).
- **R1 — replacement companies.** A replacement forms at the lowest band,
  `band_1_2`, with that band's capital, and `merc_replacement_cbill_floor` is
  deleted (one capital number per band). *Alternative:* `band_1_2` with the 5M
  floor kept. **John's choice (P5d.4b plan):** the first. Promotion and demotion
  stay in P5d.4j.
- **C1 — "active commitment" before P5d.1j.** *Recommended:* a company has an
  active commitment when some rival naming it (`Rival.merc_company_id`) sits on
  a contract that `isRunning()`, the test `priorRival` already uses, owned by
  one predicate (`rivals.mercCompanyCommitted`) whose body P5d.1j replaces with
  commitment records. *Alternative:* no company has a commitment until P5d.1j.
  **John's choice (P5d.4c plan):** the recommendation.
- **C2 — no ordinary-play dissolution until NPC costs.** With nothing able to
  take NPC cash below zero before P5d.4f, the §L7 three-part rule means no
  company dissolves or is replaced in play until P5d.4f/4g add costs; a company
  that lost its hulls stays, keeps its cash and buys back toward its band
  target. *Alternative:* keep fieldable-BV insolvency as an interim fourth
  dissolution cause (contradicts §L7, needs a design amendment). **John's
  choice (P5d.4c plan):** the recommendation, as the design orders it.
- **P1 — a leader for `PER`.** `PER` ("Periphery / pirates") hires, but it is
  a catch-all bucket, not a polity, and §B models a pirate organization as
  its own power led by a `pirate_lord`. *Recommended:* the hiring factions
  other than `PER` each get one `faction_leader`; `PER` gets none, and its
  worlds still get planetary rulers. *Alternative:* every hiring faction,
  `PER` included, with a "Periphery / pirates" leader seated on Galatea.
  **John's choice (P5d.1a plan):** the recommendation.
- **S1 — what P5d.1c covers.** The §B "Landed in P5d.1a" note gave `key`,
  `family_key`, `loyalty`, relations and the other roles to 1c, while the
  increment row and `TODO.md` scope 1c to relations. *Recommended:* 1c is
  relations only; loyalty is the liege relation's weight; `key`,
  `family_key` and the other roles go to 1d. *Alternative:* 1c also
  generates procedural heirs and family members with new roles. **John's
  choice (P5d.1c plan):** the recommendation.
- **K1 — what makes two personages kin.** *Recommended:* two personages of
  the same faction who share a last name are kin, one relation per pair;
  kin never crosses factions. *Alternatives:* kin pairs drawn at random
  within a faction; no kin until 1d's canon dynasties. **John's choice
  (P5d.1c plan):** the recommendation.
- **R1 (relations) — who holds rivalries, alliances and grudges** (the
  P5d.1c plan's R1, distinct from the replacement-company R1 above).
  *Recommended:* only planetary rulers, toward another ruler within
  `relation_reach_ly` (60 ly, two jumps, `// TUNE`): a rival of the same
  faction, an ally of a faction neither side lists as a foe, a grudge
  against a ruler of a faction either side lists (`factions.zon` `foes`).
  Leaders hold only kin and receive lieges. *Alternative:* leaders also hold
  grudges against hostile leaders. **John's choice (P5d.1c plan):** the
  recommendation.
- **D26 — air and artillery growth.** *Recommended:* air is earned (band and
  cash margin) and replaces today's automatic aerospace reserve; artillery is
  deferred to D29. *Alternatives:* keep the automatic air reserve; allow both
  from `band_4`. **Settled by R13-D5:** the recommendation; air is earned
  by band (`air_lances`).
- **D27 — NPC salvage.** *Recommended:* a company on a commitment keeps its
  salvage share of NPC-side wrecks as damaged hulls (feeds §L5).
  *Alternative:* no NPC salvage; wrecks follow today's market dispersal only.
  **Superseded by P1–P7 (2026-10-22):** an NPC company holding the field
  keeps its wrecks, as the player does (R4).
- **D28 — how much NPC finance the player sees.** *Recommended:* a cash bucket
  (healthy / stretched / in distress) and strength vs target, never exact
  C-bills. *Alternatives:* exact cash; nothing. Unchanged by P1–P7.
- **P1–P7 — the parity directive. John's choices (2026-10-22, the R1 plan):**
  every recommendation, as §L states them.
  - *P1 — program direction.* NPC companies own entities of the player's
    kinds and run on the player's systems (§L). This supersedes D4, D20,
    D22 and D27, the non-goals "named NPC pilots", "NPC technicians as
    people" and "NPC HQ facility construction", the former §L1–§L7
    operating model and the §A/§D `Movement` and commitment records.
  - *P2 — NPC personnel.* NPC companies hire pilots and techs as `Person`
    records, generated at seed and founding by the player's hiring
    generator and paid through the player's payroll once income exists
    (R12). *Alternatives:* techs only, with a hull-only readiness for
    pilots; or no people.
  - *P3 — NPC base and mechbay.* Each company's base is an `Hq` of the
    player's kind on its base world, seeded with the player's facility types
    (mek bay, warehouse) at levels set by its band row; repair, rebuild,
    fabrication and bay limits are `hq_ops`'. NPC facility construction is
    not modelled until a later policy increment. *Alternative:* NPC
    companies build facilities through the player's construction projects
    from the start.
  - *P4 — faction and PER pools.* Out of the first pass: their hulls keep
    the outcome-only draw and black-market dispersal until a separately
    approved increment; merc companies fight with `Unit`s from R3.
    *Alternative:* pool hulls become `Unit`s in R3 too.
  - *P5 — NPC hires and travel.* An NPC hire is a `Contract` of the player's
    type taken by the company's force, travelling, paid and released by the
    player's rules (§A, §D); this replaces P5d.1i and P5d.1j's `Movement` /
    `Commitment` design. *Alternative:* keep the NPC-only records.
  - *P6 — dissolution.* An NPC company folds by the player's solvency rule
    on its outfit (`tick.solvencyOf` / `treasury.isInsolvent`), then
    liquidates through the player's sale owner and a replacement spawns;
    P5d.4c's runway, `understrength_since` and committed test go with a
    migration (R12). *Alternative:* keep P5d.4c's three-part rule as policy.
  - *P7 — bands.* `merc_bands.zon` stays as NPC policy data (line target,
    seed mix, capital, vehicle substitution), plus P3's facility levels.
    *Alternative:* fold bands into a flat company template.

  Decision records in this section that name P5d.1i, P5d.1j or
  P5d.4d–P5d.4j keep the wording they were made in; those increments are
  replaced by R1–R13 ("Increments").
- **D29 — NPC artillery at all.** *John's choice (2026-12-10):* not at this
  time. Do not stop to ask again, and do not start P5d.4l. Reschedule only
  on explicit dispatch. *Recommended, and not adopted as a start:* not in
  P5d; revisit after 4j with a separate architecture plan, because NPC
  artillery would need ownership outside the player-scoped formation records
  the loader enforces. *Alternative:* an abstract artillery battery
  contributing BV only.
- **R5b-D1 to R5b-D6 — NPC crews. John's choices (2026-10-28, the R5b
  plan):** every recommendation.
  - *R5b-D1 — NPC wounded heal before R6.* By the player's healing owner,
    scoped to the outfit, as field care: beds from the company's own medics,
    cover from its own doctors and medics, no supplies drawn from any player
    site (the empty-dispensary slowdown applies), admitted on the day of the
    wound by NPC policy. *Alternatives:* no NPC healing until R6; an
    NPC-only interim rule.
  - *R5b-D2 — crews for later hulls and losses.* The last stage of the
    monthly lifecycle pass hires every active company to the player's
    manning table and reseats it; the wounded hold their row, so only the
    dead and departed are replaced. *Alternatives:* crews only at seed and
    founding; crew each bought hull but never replace the dead.
  - *R5b-D3 — what the player sees.* A quiet log: no NPC person writes a
    `[medbay]`, `[medical]` or `[award]` line and no NPC death counts in the
    player's statistics; the AAR is unchanged; the company sheet lists each
    unit's crew and state; fieldable BV and counts read crewed strength;
    `(under strength)` replaces `(insolvent)`. *Alternatives:* an AAR
    enemy-losses block; NPC log lines tagged with the company; nothing new
    visible.
  - *R5b-D4 — roles.* Crews, techs, doctors and medics; astechs and admins
    wait for R7, R6 and R12. *Alternatives:* crews and techs only; the full
    manning table.
  - *R5b-D5 — recruit quality.* The player's walk-in roll with no bonus.
    *Alternative:* a band-scaled experience bonus.
  - *R5b-D6 — existing campaigns.* A v80 → v81 migration crews every
    undissolved company from the campaign's retained seed. *Alternative:* no
    schema step; old saves self-crew at the next 1st.
- **R6b-D1 to R6b-D6 — NPC base HQ. John's choices (2026-10-29, the R6b.1
  plan, which splits R6b into R6b.1 and R6b.2):** every recommendation.
  - *R6b-D1 — tier, facility set and levels.* `regional` for every band,
    with a mek bay, a warehouse and a spaceport, which extends P3's named
    pair: a board offers a fighter only at spaceport 2 or more, and every
    company wants an air reserve. Levels (mek bay / warehouse / spaceport)
    `band_1_2` 1/1/2, `band_3` 2/2/2, `band_4` 3/3/2, `band_5` 4/4/2, all
    `// TUNE`. *Alternatives:* P3 as written (mek bay and warehouse only);
    a field tier below `band_4`; brigade.
  - *R6b-D2 — staffing.* Real admins: the crew pass hires each active
    company's base-HQ desks as people of its outfit posted there, by the
    player's walk-in roll with no bonus on `.rivals`, after its crews; the
    staffing refresh derives every HQ's count from its own outfit's
    postings. *Alternatives:* a stored count at requirement with no people
    until R12; no staff.
  - *R6b-D3 — what "its board" is (binds R6b.2).* Each active company's
    base HQ gets the player's monthly board, run after every player board;
    an NPC buy or draw takes only what the player's board rule gives its
    HQ, with "the seat" read as its outfit's first HQ; delivery is the
    player's, from the board's world to the company's home HQ.
    *Alternatives:* reach as the HQ's influence ring over every board; the
    60 ly radius kept as an HQ-board read.
  - *R6b-D4 — the cash move.* `cbills` removed; the HQ's funds are the cash;
    NPC spend changes the funds with no ledger row until R12.
    *Alternative:* NPC ledger rows now, with every ledger reader
    player-scoped.
  - *R6b-D5 — a dissolved company's HQ.* It stays with the dissolved
    company, inert (no board, buys or staff; cash kept); a replacement
    founds a new HQ. *Alternative:* retire it, adding an owner to retired
    records.
  - *R6b-D6 — existing campaigns.* A v82 → v83 migration founds every
    company's base HQ on its stored base world with its stored cash and
    staffs every undissolved company's desks from the campaign's retained
    seed. *Alternative:* unstaffed HQs that the next 1st staffs.
- **R6b-D7 — in-transit hulls in existing campaigns (v83 → v84). John's
  choice (2026-10-30, the R6b.2 plan):** the recommendation. The migration
  drops the arrival rows, so each such hull is fieldable from the
  migration: under R6b-D3 the same buy is the player's zero-day delivery.
  In an old save an NPC company may field a hull up to its remaining
  transit days early, once. *Alternative:* convert each row into the
  player's in-transit form (a `unit_transfers` row due on its arrival day),
  which needs NPC support in the transfer-arrival tick reachable only by
  migrated saves.
- **R7-D1 to R7-D5 — NPC field repair. John's choices (2026-10-31, the R7
  plan):** every recommendation.
  - *R7-D1 — NPC companies pay.* Weekly consumables and repair labour at
    the player's prices come out of the base HQ's funds, with no ledger row
    (R6b-D4) and no commander multiplier. *Alternative:* hours only, with no
    cash until R12.
  - *R7-D2 — doctrine → push order.* `aggressive` and `opportunist` →
    heaviest first; `cautious` and `honorable` → worst-hit first;
    `attritional` → spread (`rivals.mercCompanyRepairOrder`).
    *Alternative:* every company spreads.
  - *R7-D3 — astechs in existing saves.* No schema step: a v84 campaign's
    companies hire their astechs at the next 1st, at the short-team rate
    until then. *Alternative:* a v84 → v85 migration hiring them from the
    retained seed.
  - *R7-D4 — what the player sees.* A quiet log: no `[maintenance]`,
    `[repair]`, `[roster]` or `[medbay]` line for an NPC outfit; the company
    sheet's unit condition shows the result. *Alternative:* the player's
    lines tagged with the company.
  - *R7-D5 — no stock until R9.* NPC repair sites hold nothing until R9
    buys parts, so R7 restores damaged slots and quality but not destroyed
    slots or armour. *Alternative:* R9 ahead of R8.
- **R8-D1 to R8-D5 — NPC mechbay parity. John's choices (the R8 plan):**
  every recommendation.
  - *R8-D1 — what NPC bay work costs.* The player's prices from the base
    HQ's funds with no ledger row: fabrication up front, depot labour and
    engine at completion, no commander multiplier and no difficulty
    `fab_cost_bp` (`hq_ops.fabricationCost`), as NPC buys pay the listing
    price without `purchase_bp`. *Alternative:* NPC fabrication scaled by
    difficulty too.
  - *R8-D2 — where NPC components come from before R9.* The base fabricates
    its shortfall when its bay is rated and its funds cover the quote
    (§9.8's structural-parts guarantee), plus what write-offs strip.
    *Alternative:* no NPC fabrication; components only from strips until R9.
  - *R8-D3 — which wrecks are written off, and how.* A wreck is written off
    when `beyondEconomicalRepair` (scrap included) or a needed component is
    neither on hand, coming nor fabricable at its base
    (`rivals.mercCompanyKeepsWreck`); the write-off is the player's strip
    into the base warehouse, then its hull is finalized like a liquidated
    wreck's, and its parts become the company's field spares.
    *Alternatives:* strike it off and finalize with no parts; or keep every
    wreck until R10 can sell it.
  - *R8-D4 — what counts toward the line.* The owned count adds hulls on the
    bench and kept wrecks, so a hull coming back is not replaced.
    *Alternative:* standing units only, so the company buys at once and may
    sit over its line when the rebuild returns.
  - *R8-D5 — what the player sees.* Quiet, as R7-D4: no `[bay]`, `[medbay]`,
    `[award]`, `[roster]` or `[strip]` line and no hull maintenance entry for
    NPC work; the company sheet's unit state shows it. *Alternative:* the
    player's lines tagged with the company.
- **R9-D1 to R9-D5 — NPC hull procurement. John's choices (the R9a plan):**
  every recommendation.
  - *R9-D1 — which meks an NPC company may buy.* Every mek its base's board
    shows, as the player's board shows it: its own lot (at its rolled
    condition), world-less surplus and liquidation at its seat, and a
    dispersed black-market hull on its own world. *Alternative:* meks only
    from hull-instance listings.
  - *R9-D2 — what an NPC company pays.* The listing price without the
    difficulty's `purchase_bp` (`contract_market.listingPrice`), as R8-D1
    treats fabrication, paid from the base HQ's funds with no ledger row
    (R6b-D4). *Alternative:* the player's difficulty-scaled price.
  - *R9-D3 — the black market for an NPC buyer.* The player's fence: a 2d6
    fraud roll on `.rivals` can take the money and the listing with no hull.
    No standing moves; standings are the player's relations.
    *Alternative:* no fraud for NPC buyers.
  - *R9-D4 — what the player sees.* Quiet, as R7-D4 and R8-D5: no
    `[market]`, `[black market]` or `[raise]` line and no ledger row for an
    NPC buy; the company sheet shows the units. *Alternative:* the player's
    lines tagged with the company.
  - *R9-D5 — split.* R9a hulls, then R9b parts, each its own approved plan
    and branch. *Alternative:* one R9 branch.
- **R9b-D1 to R9b-D3 — NPC parts procurement. John's choices (the R9b
  plan):** every recommendation.
  - *R9b-D1 — unit armour.* An NPC company buys only what the two ledgers
    list (`hq_ops.componentDemand`, `hq_ops.spareDemand`), and the spares
    ledger has no armour line for a unit, so unit armour stays unrestored
    for NPCs until a separately approved item gives it an owner; §L9's R13
    proof needs that item. *Alternative:* an `"armor"` spares line for every
    hull below full armour, which changes the player's ledger rows too.
    **Given its owner by R13-D7:** the parts pass's NPC armour line.
  - *R9b-D2 — the policy's shape.* Weekly, after each company's depot pass,
    in company id order; the components ledger, then the spares ledger,
    each in ledger order; per short line, board buys first, the cheapest
    listing of the key available and within funds, ties in board order, one
    unit a buy, then one catalogue order for the rest within the
    warehouse's room; spending within funds with no cash reserve, a line
    funds or room cannot cover waiting for the next pass.
    *Alternatives:* monthly after the hull buys; catalogue only; a cash
    reserve for hull buys.
  - *R9b-D3 — the player's black-market part buy.* The board part buy, the
    owner NPCs now share, becomes failure-atomic for the player's
    black-market part too (prepared roll, payment, standings, log and
    stock), with each outcome, line and standing unchanged.
    *Alternative:* leave it for a separately approved item.
- **R10-D1 to R10-D4 — NPC sale parity. John's choices (the R10 plan):**
  every recommendation.
  - *R10-D1 — whether a sold hull reaches a board.* Parity: a sold hull,
    the player's or an NPC's, goes to no board, so a liquidation lists
    nothing; faction surplus listings are unaffected. *Alternatives:* every
    sale also lists the hull world-less at its real condition; or NPC
    liquidation alone relists it.
  - *R10-D2 — a sold hull's instance.* For every sale (`sell_unit`, each hull
    of a disbanded company, every NPC sale) an intact hull passes to the
    market with a `.transfer` interval naming its seller (`"player"`, or the
    company's faction key), as the artillery carrier sale does; a wreck's
    hull is finalized (`GameState.finalizeDestroyedWreck`); a unit with no
    hull instance has no disposition. *Alternative:* only NPC hulls take a
    disposition.
  - *R10-D3 — a liquidated company's kept wrecks.* Each is sold like any
    unit, at its strip value (`market.unitSaleValue`), and its hull
    finalized. *Alternative:* keep R4, wrecks bringing nothing.
  - *R10-D4 — what the player sees of an NPC sale.* Quiet, as R7-D4, R8-D5
    and R9-D4: no `[sale]` line and no ledger row, one credit to the
    company's base HQ's funds; the `[merc] … dissolved: <cause>` line
    stays. *Alternative:* the player's `[sale]` line tagged with the
    company.
- **R11b-D1 to R11b-D10 — NPC contracts and travel. John's choices (the
  R11b plan):** every recommendation.
  - *R11b-D1 — where an NPC hire's position comes from.* Built straight from
    the conflict's aggressor side for the hiring company by the player's
    position-terms rule, and taken at once; never posted on any board, so
    player boards and `.market` draws are unchanged and player presence is
    never an input (§K). *Alternatives:* each NPC base HQ gets the player's
    board (its terms read the player's rating, standing and cooling); NPCs
    take positions from the player's boards (P5d.1o's competition).
  - *R11b-D2 — an NPC position's pay inputs.* The player's per-company
    operating-cost owner (`contract_market.companyOpsCost`) read for the
    company's own outfit (its payroll, hull upkeep and consumables
    estimate), with the market margin; no difficulty multiplier and no
    commander discount (as R8-D1 and R9-D2); a neutral rating (`full_bp`),
    standing 0, no cooling and no beachhead premium; the kind and terms
    drawn on `.politics` (§D). *Alternatives:* a fixed pay row per band in
    `merc_bands.zon`; the player's board base for the same position.
  - *R11b-D3 — how many hires, when, and who is eligible.* Daily, for each
    `preparing` offensive conflict in `ConflictId` order; at most
    `npc_hires_per_side` (a `// TUNE` 1 in `tuning.politics`) NPC contracts
    ever backed by its aggressor side, the player's never counting;
    candidates in (arrival day, `MercCompanyId`) order; eligible when
    undissolved, ready, not under strength, home, uncommitted, and of
    neither a foe's (the employer's `foes`) nor the defender's faction. The
    defender exclusion goes one step beyond §D's foe rule, so a company never
    attacks its own house's world. *Alternatives:* up to
    `positions_per_side` (2) hires; §D's foe rule alone.
  - *R11b-D4 — which parts of the player's acceptance apply.* Applied: the
    company checks; `TooLateToArrive` against its own close day and
    `OppositeSide` per outfit; travel; objective, committed BV and
    attrition pool; `monthly_net`; the advance and signing bonus; freight at
    the contract's transport share at the full rate. Not applied (the
    player's story layer, logistics, or records the loader keeps
    player-only): arcs, operations, actors, rivals and officer arcs; the
    commander's freight multiplier; lift; the load-out, deployment defaults
    and float; hardship pay and straight-support goods; the rating gate on
    planetary assault; board caps; negotiation. *Alternative:* also apply
    straight-support goods into the company's field stores.
  - *R11b-D5 — whether an NPC contract fights.* No engagement, event deck,
    situation, operation or effectiveness clock before P5d.1k and P5d.5; it
    holds its position and runs its term. *Alternative:* none deliverable
    before 1k's opposition routing.
  - *R11b-D6 — when an NPC contract ends.* At its end day only, by the
    player's completion with the player-only effects omitted, then straight
    home by the recall travel rule. §D's "or the conflict's resolution,
    whichever is first" is not applied: the player's contracts do not end
    at resolution either, so an NPC-only close-out would be a second rule
    (§L principle 3); ending both outfits' contracts at resolution is a
    later item. *Alternative:* close out NPC contracts alone at resolution,
    the remaining payments forfeited.
  - *R11b-D7 — a dissolving company's contract.* Not built in R11b:
    dissolution is blocked while committed (C1), and the loader refuses a
    running contract of a dissolved company; R12 removes the committed test
    (P6) and builds the breach where it first becomes reachable.
    *Alternative:* implement and test the breach now (dead code until R12).
  - *R11b-D8 — the rival overlay.* Committed means a company's own running
    contract or, until P5d.1k deletes it, an overlay rival on a running
    contract; the overlay draw excludes a company on its own running
    contract, so until 1k the player's acceptance (through the overlay) can
    change which company is free to hire, and no other player state is read.
    *Alternative:* leave the overlay untouched until 1k.
  - *R11b-D9 — what the player sees.* Quiet, as R7-D4 to R10-D4: no ledger
    row and no log or news line for a hire, departure, arrival, pay,
    completion or return; the merc company sheet's location follows its
    posture and shows its running contract (§L10). Hire and arrival news
    (§K public days) is a later item. *Alternative:* `[merc]` lines for
    hire, arrival and return.
  - *R11b-D10 — present NPC companies in conflict resolution (E4).* Not in
    R11b: resolution strength stays strike BV against local BV; who is
    present is P5d.1k's `forcesPresent`, so E4's commitment term lands with
    1k. *Alternative:* add every on-station NPC company's
    `mercCompanyFieldableBv` to its side's sum now.
- **R12-D1 to R12-D6 — NPC operating costs and solvency. John's choices
  (the R12 plan's recommendations):**
  - *R12-D1 — what an NPC company is billed, and which companies.* Every
    undissolved company, each payday: its payroll by
    `treasury.monthlyPayroll` for its outfit (everyone of its outfit on the
    books, at the full rate, no commander discount, as R11b-D2 prices it),
    its hulls by `treasury.monthlyHullUpkeep` for its outfit
    (`Unit.monthlyBill`, wrecks and benched hulls included, as the
    player's), and its base HQ's `monthly_upkeep`
    (`treasury.monthlyHqUpkeep`). Nothing else: it holds no loan, supply
    link, artillery or courier; hardship pay and straight support are not
    applied to NPC contracts (R11b-D4); weekly consumables and repair labour
    are already charged (R7, R8). A dissolved company is not billed: its base
    is inert (R6b-D5). A replacement founded in a pass is first billed the
    next payday. *Alternatives:* payroll only; also bill a dissolved
    company's inert base HQ upkeep.
  - *R12-D2 — when the bill lands.* On payday, as the first step of the
    monthly lifecycle pass (markets phase, after the NPC contracts' payday
    pay), so income, bill and the fold judgment fall on the same day in that
    order, and the month's buys spend only what is left. *Alternative:* in
    `tick.runFinances` after the player's charges, the fold judged a month
    later.
  - *R12-D3 — how often the fold is judged, and what the middle state does.*
    Once a month, step 2 of the monthly pass, after the bill. The player's
    insolvent middle state (cash below zero, assets and credit still cover
    it) has no NPC effect: an NPC company never borrows and keeps operating;
    R13's ladder owns selling under pressure. The credit-line term counts as
    for the player (`creditLimit` with no loans), so a company folds only
    when its cash is below minus (its liquidation value plus its credit
    line). *Alternatives:* judge daily; treat the middle state as a fold;
    let NPC companies draw the player's loans.
  - *R12-D4 — a dissolving company's running contract (R11b-D7).* Breached
    by the player's recall rule with the player-only effects omitted: on
    station the pro-rated advance clawed back quietly from its base funds;
    in transit aborted with no clawback; then home by the recall travel
    rule. The side does not rehire for that conflict (R11b-D3 counts every
    contract it ever backed). *Alternatives:* close it with no clawback; let
    the side hire again in its place.
  - *R12-D5 — the rival overlay and dissolution.* As P6 states, the
    commitment test goes from dissolution entirely, the overlay included. A
    company named by an overlay rival on a running player contract can fold;
    the player's later engagement on that contract meets no merc unit and the
    existing `.forfeit` (a bloodless win) applies until P5d.1k replaces the
    overlay. Hire eligibility keeps excluding overlay-committed companies
    (R11b-D8). *Alternative:* keep the overlay rival as a dissolution
    blocker until P5d.1k.
  - *R12-D6 — what the player sees.* Quiet, as R7-D4 to R11b-D9: no ledger
    row and no line for an NPC bill or breach; the existing `[merc] <name>
    dissolved: <cause>` line, cause `bankrupt`, and its replacement's
    founding line. NPC upkeep and payroll parity land with no NPC ledger:
    the one ledger stays the player's. No sheet or leaderboard change; D28's
    cash bucket stays unbuilt. *Alternatives:* NPC ledger rows; D28's cash
    bucket on the company sheet now.
- **R13-D1 to R13-D10 — NPC policy growth. John's choices (the R13 plan's
  recommendations):**
  - *R13-D1 — one branch or two.* One branch: the reserve floor bounds the
    line buys the ladder must not undo and the growth spends; demotion is a
    ladder outcome; the upgrade gate reads the repair state the §L9 proof
    introduces. One schema step (v89). *Alternative:* R13a (floor, ladder,
    NPC armour, repair state, §L9 proof) then R13b (upgrades, earned air,
    promotion and demotion; schema v89).
  - *R13-D2 — the reserve floor and what it gates.* Floor =
    `npc_reserve_months` (3, `// TUNE`) × the company's monthly bill. Every
    NPC hull buy (line, vehicle, air, upgrade) keeps funds at or above it;
    repairs, bay work and parts, the armour line included, keep "within
    funds", because they are recovery (§L9). A company that sold to get back
    to zero cannot then spend the proceeds on hulls, so the ladder and the
    buys do not churn. *Alternatives:* gate only upgrades and air; no floor.
  - *R13-D3 — the ladder: trigger, order and limit.* In each monthly pass
    after the fold, for a surviving company with funds below zero not out on
    its own contract: reserve assets, then kept wrecks, then line units,
    cheapest sale value first within a step, stopping at funds ≥ 0; never
    below `npc_min_viable_lances` (2, `// TUNE`) lances of line units; never
    a unit on the bench or with a bay job. A company on its own contract
    waits for its return. *Alternatives:* the most valuable unit first; no
    viable minimum; also run it daily.
  - *R13-D4 — upgrades.* At its line target, repair state `whole`, a mek of
    strictly higher chassis BV than its weakest standing mek, funds ≥ price
    + floor + `npc_upgrade_margin_cbills` (2,000,000, `// TUNE`), at most
    `npc_upgrades_per_month` (1, `// TUNE`); any mek its board shows, black
    market included (R9-D1, R9-D3 fraud); no weight-class rule. The replaced
    mek is sold, not kept. *Alternatives:* pick the highest-BV candidate;
    keep the replaced mek as a reserve; limit by weight class.
  - *R13-D5 — earned air (settles D26).* The automatic reserve goes; a
    `merc_bands.zon` column `air_lances` (band_1_2 0, band_3 0, band_4 1,
    band_5 1, `// TUNE`); fighters only at the line target with funds ≥
    price + floor + `npc_air_margin_cbills` (2,000,000, `// TUNE`). Fighters
    a company already holds beyond its band's air are kept and are the
    ladder's first reserve assets. Spaceports stay at level 2 (R6b-D1).
    *Alternatives:* keep the automatic reserve; air from `band_3`; sell
    excess fighters at once.
  - *R13-D6 — promotion and demotion.* Promotion after
    `npc_promotion_min_days` (180, `// TUNE`) in its band and
    `npc_promotion_contracts` (2, `// TUNE`) own contracts completed in that
    time with none breached, while not under strength and at or above its
    reserve; demotion when the ladder sells a line unit; one band a pass;
    the base HQ unchanged (P3); a `band_since_day` column (schema v89,
    migrated as `founded_day`); the band table must share one base tier
    (build-validated). *Alternatives:* the old time-at-target rule;
    demotion after a run of months below the line; promotion with no
    demotion; promotion re-tiers the base HQ (needs NPC construction, P3).
  - *R13-D7 — NPC unit armour (R9b-D1's follow-up).* NPC policy, not the
    player's ledger: the weekly parts pass adds an armour line of one ton
    per unit at its base below full armour and not a wreck, bought and
    ordered like any line; the player's ledger rows do not change.
    *Alternatives:* an `"armor"` line for every unit in the player's spares
    ledger; tons for the whole deficit at once.
  - *R13-D8 — the waiting cause (§L9 "logged cause").* No log line; the
    cause is the repair-state owner, shown on the company sheet as `repair
    awaiting parts`, with a `band` line beside it (§L10). The no-supply twin
    asserts that state. *Alternatives:* a `[merc] <name> awaiting parts`
    line; nothing on the sheet.
  - *R13-D9 — what the player sees.* Ladder sales, upgrades and fighter buys
    are quiet, as R10-D4 and R9-D4; a band change writes one `[merc]` line,
    as founding and dissolution do; the sheet's `band` and `repair` lines;
    no leaderboard or D28 change. *Alternatives:* `[merc]` lines for ladder
    sales and upgrades too; band changes quiet.
  - *R13-D10 — the new numbers.* All `// TUNE`, project-tuned, in
    `tuning.generation`, each validated at build (rule 58):
    `npc_reserve_months` 3, `npc_min_viable_lances` 2 (1 to the smallest
    band's `line_lances`), `npc_upgrade_margin_cbills` 2,000,000,
    `npc_air_margin_cbills` 2,000,000, `npc_upgrades_per_month` 1,
    `npc_promotion_contracts` 2, `npc_promotion_min_days` 180;
    `merc_bands.zon` `air_lances` 0/0/1/1 (≤ `force.max_lances_per_company`).
    *Alternative:* any other values.
- **K1 to K5 — present forces are the opposition. John's choices (the
  P5d.1k plan's recommendations):**
  - *K1 — how the rival overlay links a company.* At acceptance, the k-th
    enemy-side rival (archetype table order) links to the k-th company of
    `forcesPresent` on the opposing side that day; extra rivals and every
    employer-side rival stay `.none`; no draw; the link is display only (the
    company sheet's `rival` line and the rival row's `under_strength`),
    never routing or commitment. *Alternatives:* every enemy-side rival to
    the first present company; link at each engagement to the company drawn
    (a battle-time mutation); no link until P5d.5 names rivals met in the
    AAR.
  - *K2 — existing saves' counter-hire links.* No schema step; a v89
    campaign's links, employer-side ones included, are kept as the record of
    which company each rival was, shown as before; they route and commit
    nothing. *Alternative:* a v89 → v90 migration clearing every link (or
    every link on a running contract).
  - *K3 — a present company that fields no unit.* Passed over in the
    rotation; when no present company fields, the house or local force
    (the faction roster) fights, as when none is present. *Alternative:*
    keep `.forfeit` for the rotated company until P5d.5.
  - *K4 — the late-arrival notice and the advance.* A campaign-log notice
    that reaches the P5a digest and stops nothing, as D11 keeps news
    non-blocking and only decisions stop; the contact window already stops
    before the next engagement. *Alternative:* a new P5a stop reason on the
    arrival day.
  - *K5 — the offer's known opposition.* The offer brief shows the live
    known opposing companies each day the offer is on the board, with no
    persisted snapshot; the posted F4 force, the board's opposition cell and
    the odds are unchanged. *Alternatives:* persist a posting-day snapshot
    on the offer (schema step); name no company on the offer at all.
- **U1 to U3 — unable to field. John's choices (the P5d.5a plan's
  recommendations):**
  - *U1 — what a zero-vs-zero victory is.* An engagement with nothing
    fielded on either side; the player's company with nobody fit to field
    concedes even when the enemy forfeits (judged with flight permitted, as
    no weather is drawn). A forfeit while the player fields stays a
    bloodless win (P3c §8.E decision 2b, kept by K3). *Alternative:* also
    stop booking a forfeit against a fielding player as a victory (no
    engagement, or a draw), which changes an approved P3c rule.
  - *U2 — what unable to field means for an NPC contract.* The player's
    combat-ineffectiveness rule unchanged (below `effective_min_pct` of the
    committed BV for `grace_days`, then breach), by one owner
    (`contract_control.checkEffectiveness`), as §L principle 3 requires one
    rule for every outfit; until then K3's pass-over is its concession.
    *Alternatives:* breach only at zero fieldable BV (at once or after the
    grace window); never breach, keep K3's pass-over only.
  - *U3 — does the player hear that an opposing company left.* One
    `[opposition]` campaign-log line to each player contract holding the
    other side of the breached contract's conflict, stopping nothing, as
    K4. *Alternatives:* quiet (the briefing's `against` line simply drops
    the company); a notice to every player position in the conflict, same
    side included.
- **V1 to V4 — the rival met. John's choices (the P5d.5b plan's
  recommendations):**
  - *V1 — what "a rival met as opposing force" and "its standing" are.*
    The merc company an engagement draws is the force met; it is named in
    every such report, and the rival overlay on the contract that links it
    (K1) is the rival met, named beside it, whose standing moves.
    *Alternatives:* name the company only when a rival links it; name the
    company and move no standing (the overlay stays operation- and
    finale-driven).
  - *V2 — how much the standing moves per engagement, and which way.* The
    existing operation table through the battle's combat band (decisive
    victory +6, victory +3, draw 0, defeat −3, rout −6), the sign every
    existing mover uses (the company's success raises it); no new number. A
    combat operation resolved by the battle moves no rival, so nothing is
    counted twice. *Alternatives:* the inverse sign; smaller per-battle
    values as new `// TUNE` numbers; a move only on decisive results.
  - *V3 — what the briefing says.* The rival's name and status beside the
    company it links in the existing `against` line; no prediction of the
    next opponent, because the rotation is decided on the battle day and can
    change before it (§A "Briefing honesty"). *Alternative:* also a "next
    engagement" line read from `opforPool` today, marked as a forecast.
  - *V4 — is a concession "meeting" the company.* Yes: the company was
    drawn and took the objective, so the report names it and a linked
    rival's standing moves at the defeat band (−3), one rule for every
    engagement routed to a company. *Alternatives:* the concession names
    the company but moves no standing; or names nothing.
- **W1 to W3 — doctrine-based withdrawal. John's choices (the P5d.5c
  plan's recommendations):**
  - *W1 — what "doctrine-based withdrawal" is.* The merc company's
    standing rules of engagement (ARCHITECTURE.md §7's withdrawal
    threshold as a standing order, 12D.4) chosen by its doctrine, applied
    to its line as the player's ROE applies to the player's: its ROE roll
    counts against the player's contact and decisive rolls, and it sets the
    share of its line a lost fight costs. The field stays the player's rule
    (a cautious company that draws gives up nothing the player does not
    already hold), and recovery and morale have no NPC counterpart (R4).
    *Alternatives:* its losses only, no roll (hold pure cost, cautious pure
    gain, so no trade-off); also a doctrine-chosen tactical withdrawal at
    contact, ending the battle before the decisive phase, as its own
    increment.
  - *W2 — which ROE each doctrine picks, and whether its employer can
    override it.* Aggressive and honorable hold; attritional standard;
    cautious and opportunist cautious. Integrated command on the company's
    own contract forces hold, as it does the player's, so one
    `battle.effectiveRoe` serves every outfit (§L principle 3).
    *Alternatives:* honorable standard; opportunist standard; no employer
    override for NPC contracts.
  - *W3 — what the player sees.* The AAR headline and the after-action
    sheet name the company's ROE beside it when it is not standard, and
    each rolled phase line shows the enemy ROE term; the briefing's
    `against` line and the battle screen are unchanged (which company is
    met is decided on the battle day, V3; the contact pause's odds already
    include the term). *Alternatives:* also each known company's doctrine
    ROE in the `against` line; also the company and its ROE on the battle
    screen at the contact pause.
- **X1 to X5 — NPC engagements. John's choices (the P5d.5d plan's
  recommendations):**
  - *X1 — whom an NPC contract's engagement meets.* Exactly what the
    player's routing gives its side (`battle.opforPool`): the companies on
    station on the other side of its conflict in turn (NPC-vs-NPC), else
    the house or local force, else nothing; never the player's company, who
    meets companies in its own engagements. Every draw of it, its schedule
    and its wounds' injury dice included, is on `.rivals`, the merc
    companies' stream. *Alternatives:* companies only, no house-force fights
    (nothing would fight before P5d.1l); also the player's company on the
    other side, fought without orders.
  - *X2 — how its line fights.* The player's side owner on its company
    force, with the player's field logistics not applied: no reload census
    or spend, every working mount fed, parts supply at its default, as
    R11b-D4 leaves lift and straight support unapplied to NPC contracts.
    *Alternatives:* the side owner unchanged, so every ballistic and missile
    mount is silenced (NPC companies stock no reloads) and the parts-shortage
    penalty applies; the enemy-line rule on both sides (a drawn subset at
    chassis BV × condition and the posted quality).
  - *X3 — its orders.* The unattended script (`battle_phases.defaultOrder`),
    its doctrine speaking through its ROE only (W2). *Alternative:*
    doctrine-chosen orders (aggressive pursues, cautious withdraws at
    contact), W1's alternative, as its own item.
  - *X4 — what an NPC engagement leaves.* Hits and casualties on both lines;
    custody (whoever holds the field keeps its own wrecks seated; a merc
    company's unit destroyed on a field the other side holds is struck off
    and its hull finalized, as no NPC side salvages; a pool's destroyed
    hulls finalized on a field the NPC holds and recovered or dispersed by
    the P4 rule on one the house holds); hull combat records with no battle
    and no kill; the contract's `battles_fought` and `casualties`; both
    companies' repair pushes. Not applied: score, victory points, attrition
    and early completion (an NPC contract ends at its end day, R11b-D6),
    experience, kills, awards, morale, fatigue (W1: no NPC morale),
    prisoners, salvage, battle-loss compensation, reload spend, statistics.
    *Alternatives:* the holder takes the other side's wrecks as its own units
    (NPC salvage); a house that holds the field disperses a company's wrecks
    too; NPC score and victory points.
  - *X5 — what the player sees.* Nothing new: the effects show through the
    company sheet's strength and repair state, the `against` line and U3's
    leaving notice (the R11b-D9 and R12-D6 pattern). *Alternatives:* an
    `[opposition]` line to a player holding the other side when an opposing
    company fights; a Newswire item per NPC engagement in reach.
- **H1 to H5 — defender reaction and late hiring. John's choices (the
  P5d.1l plan's recommendations), settling D13 and D14:**
  - *H1 — what "the local force is alerted" means.* Fighting starts on the
    strike day: no contract an offensive conflict backs, any outfit's, the
    player's included, fights an engagement before that conflict's strike
    day (`conflict.fightingFrom`, read by `battle.fightsEngagements`); a
    company on station early holds its position and is first scheduled
    from the strike day by `nextBattleGap`. From discovery the local force
    stands to, and it fights every contract opposing it from the strike.
    *Alternatives:* the discovery news is the alert and contracts fight from
    arrival; an `[opposition]` alert line to each player position on the
    aggressor side on discovery, contracts fighting from arrival.
  - *H2 — defender hires.* Daily while the conflict is `threatened`, in
    `ConflictId` order, its defender side hires up to `npc_hires_per_side`
    (1) NPC contracts, candidates in (arrival day, `MercCompanyId`) order,
    eligible as R11b-D3 mirrored (undissolved, ready, not under strength,
    home, uncommitted, of neither the aggressor's faction nor a foe of the
    defender's; a defender-faction company may defend its own house's
    world), through the player's acceptance: one that cannot arrive by the
    known strike day is refused `TooLateToArrive` and the next is tried. Its
    kind is drawn among the defender kinds, the terms as R11b-D2, the
    opposition the strike force and the enemy the aggressor's faction. A
    faction that hires no one makes no hire; a standing need's defender
    makes none. *Alternatives:* discovery day only; up to
    `positions_per_side` (2) hires; positions only.
  - *H3 — escalation hires.* On each 1st every `open` offensive conflict is
    checked in `ConflictId` order. Its losing side is the side whose share
    of today's resolution chance (`conflict.losingSide` of
    `politics.resolutionChanceBp`, the forces and each side's present
    companies' fieldable BV) is below half; at exactly half neither loses.
    When that side's faction hires, one `.politics` draw below
    `npc_escalation_chance_bp` (3 000, `// TUNE`) lets it hire one company
    whose position wants it on the world by the conflict's `expires_day`,
    refused `TooLateToArrive` unless it can arrive before the resolution;
    with no candidate there is no hire and the draw stays spent. The
    player's acceptance, presence and contracts are never inputs; the
    player's own engagement results can change a present company's
    fieldable BV (§K "Exception"). A hire joins `forcesPresent` only once on
    station. *Alternatives:* none after discovery; unlimited hiring until
    resolution; either side may escalate; a certain hire each month; a
    different chance.
  - *H4 — each with a cause.* A hire's cause has three kinds, derived from
    the contract's side and station day and never stored
    (`conflict.hireKind`): a recruitment (aggressor, strike day) carries the
    conflict's cause; a defence (defender, strike day) reads "<defender
    personage> hires to hold <world> against <aggressor faction>"; an
    escalation (either side, `expires_day`) reads "<side personage>, losing
    ground on <world>, hires against <other faction>"; each personage by the
    one personage formatter (`politics.hireCauseText`). *Alternatives:* a
    persisted cause or kind column; beat-family templates in
    `political_events.zon` now (P5d.1n's scope).
  - *H5 — what the player sees.* The hire's cause where an NPC contract
    already reaches the player: the late-arrival notice names it in place
    of the conflict's, and the merc company sheet gets one `cause` line
    under its `contract` line; the `against` line is unchanged. Hires stay
    quiet otherwise (R11b-D9). *Alternatives:* a Newswire item per hire
    within reach; a `[merc]` line per hire.
- **Q1 to Q10 — quiet-contract threats. John's choices (the P5d.1m plan's
  recommendations), settling §E:**
  - *Q1 — what makes a threat emerge, and the §K exception.* On each 1st,
    after `runSchemes`, each unresolved standing conflict, in `ConflictId`
    order, whose position a contract holds on station (`.active`, any
    outfit; only the player's can, since `conflict.hireStationDay` offers no
    NPC standing position) draws once. Recorded as an explicit, bounded §K
    exception beside "the player's own contract results": holding a
    garrison or cadre position on station is an input; nothing else of the
    player's is, and a campaign with no such contract draws exactly as
    before. *Alternative:* every standing need draws, position-independent.
  - *Q2 — the chance.* One `.politics` draw below
    `tuning.politics.quiet_threat_chance_bp = 2_000` (`// TUNE`: project
    value, per eligible standing need per 1st), bounded 0..10 000 at build
    time with a data fixture; invented, not sourced, for the playtest gate
    to tune. *Alternatives:* any other value.
  - *Q3 — who may threaten.* A threat template is an `opening` row whose
    instigator is a pirate (`row.pirate`) or that targets a grudge seat (in
    the stock table `pirate_predation` and `grudge_strike`), by one pure
    rule (`political_event.quietThreat`) and no data-format change.
    Candidates are `runSchemes`'s own candidate rules restricted to the
    guarded world (`instigatorEligible`, the row's target rule with its
    `scheme_reach_ly` reach, a staging world), drawn by `schemeWeight`; no
    new industry or security scoring. *Alternatives:* a data flag on rows;
    §E's industry and security scoring as new `// TUNE` weights; a wider
    pirate reach for threats.
  - *Q4 — caps.* A child is an offensive conflict and obeys every existing
    cap: one unresolved offensive conflict per world, an instigator with
    none unresolved, and `max_open_conflicts`; a standing need with no
    candidate makes no draw. *Alternative:* children outside the cap.
  - *Q5 — what the garrison fights.* From the child's strike day until its
    resolution every contract holding the standing need's position carries
    the child's strike force and aggressor faction as its opposition (the
    F4 shape a defender position has), and its engagements route to the
    child's aggressor companies on station before the house roster (K3,
    X1); garrison-class cadence and probe scale stay as for security and
    riot defenders (H1). A garrison position posted or accepted while the
    child is open carries the same opposition. At resolution the opposition
    returns to none and `PER`, and the engagement schedule and confirmed
    orders clear, so a later threat schedules afresh. *Alternatives:*
    combat cadence and full lances while a threat is open; opposition from
    discovery.
  - *Q6 — the notice and the stop.* One `.contract` campaign-log line per
    player contract holding the standing need's position on the child's
    discovery day, tagged with that contract and company: `[threat] <world>
    is threatened by <aggressor faction>: <child's cause>; strike expected
    <etaText>`; and a new stop reason `threat_discovered` (that contract's
    id), inside or between contracts, after `employer_notice` and before
    `payday`, opening F4 Contracts. The inbox stays decisions only (K4, U3,
    H5 deliver notices as log lines; inbox decisions are P5d.1p's).
    *Alternative:* a new non-decision inbox event kind.
  - *Q7 — "whose NPC companies come on a contract".* The child's aggressor
    recruits through the R11b policy unchanged (at most
    `npc_hires_per_side`, eligible candidates, arrival by the strike); a
    threat with no company hired is the strike force alone.
    *Alternative:* a grudge threat emerges only if a company can be hired.
  - *Q8 — one side per war.* A child and its standing parent are one war
    for D16 (`politics.warOf`): holding the parent's defender position
    refuses the child's aggressor positions `OppositeSide`, and holding a
    child's aggressor position refuses the parent's; the child's defender
    positions stay open to a garrison holder. *Alternative:* sides judged
    per conflict only.
  - *Q9 — what the outcome does to the garrison contract.* Nothing beyond
    today's rules: the world moves by `conflictWorldDelta`, the contract's
    own engagements score it, and it runs to its end. *Alternative:* a
    contract-level consequence of `aggressor_won`.
  - *Q10 — when a garrison holder learns of the threat's companies.* The
    child's aggressor side opposes the garrison holder's contract (the
    `against` line, arrival and leaving notices, routing, the rival
    overlay) only from the child's `discovery_day`, so nothing reveals a
    secret (`preparing`) threat (§A "Who knows what"). *Alternative:* from
    opening.
- **CR1 to CR5 — co-located recruiting. John's choices (the P5d.4k plan's
  recommendations), settling §L's added rule:**
  - *CR1 — does the recruited person join the rival?* No. They leave the
    player's books exactly as a resignation does; the `[turnover]` line
    names the company; its roster, payroll and crew rules (R5) are
    unchanged and no company state moves. *Alternative:* they become the
    company's person (needs a seat, pay and crew-policy design).
  - *CR2 — does a co-located rival raise the odds or alter the notice?* No:
    the same turnover roll, notice and raise, bonus, replace or let-go
    choices; the rival only decides where a resignation goes.
    *Alternative:* a `// TUNE` turnover modifier.
  - *CR3 — which world is "the player's world".* The departing person's own
    world (`posture.personWorld`: the HQ they are posted to, else their
    company's `companyWorld`, else their home HQ's), per contract rule 22.
    A qualifying company is undissolved and has its base HQ on that world
    or stands on it (`rivals.mercCompanyCurrentWorld`, so en route counts at
    the destination); with several, the lowest `MercCompanyId`
    (`rivals.recruitingCompanyOn`). *Alternative:* the player's seat world
    for everyone.
  - *CR4 — a long-service person let go retires; recruited?* No. Only a
    resignation is recruited; a retirement, an age retirement, a firing and
    a disbanding recruit no one. *Alternative:* every notice departure.
  - *CR5 — show the rival before the decision?* No: the departure line
    only; the inbox notice row is unchanged. *Alternative:* the notice row
    names the recruiting company, read live from the same owner.
- **B1 to B8 — scheduled beats. John's choices (the P5d.1n.1 plan's
  recommendations), settling §K's `beat` family:**
  - *B1 — split P5d.1n.* Two increments: P5d.1n.1 scheduled beats (the
    `beat` family, the schedule, the beat record, beat news) and P5d.1n.2
    intrigue (the `intrigue` family on each 1st by `PersonageId`, personage
    refs and personage-only news, resolution's personage consequences and
    the personage `status` they need). Each takes its own schema step and
    failure-atomic progression step. *Alternative:* all of P5d.1n on one
    branch.
  - *B2 — when beats fall.* Only while the fighting runs, strictly between
    `strike_day` and `expires_day`. At opening, as the last draw of
    `plan`'s step-3 order, the first beat day is the strike day plus a gap
    drawn in `beat_gap_days_min..beat_gap_days_max` (20 and 40, `// TUNE`:
    invented project values); each beat draws the next gap from its own
    day; a day at or past `expires_day` means no further beat. A standing
    need has no schedule. *Alternatives:* beats from discovery; other gap
    values.
  - *B3 — what a beat does.* Each `beat` row names an effect and a side; a
    side's force is the aggressor's `strike_force` or the defender's
    `local_force`. `reinforce` adds one lance, `attrit` takes one (from two
    or more), `defect` moves one to the other side's force (from two or
    more, the other below 255); each force keeps its quality, lance BV and
    lance tons. Preconditions are conflict state only; one `.politics` draw
    picks an applicable row by weight, one draws the next gap; the build
    requires a `reinforce` and an `attrit` row for each side.
    *Alternatives:* world-state deltas only, or news-only beats.
  - *B4 — the stock rows.* Six project-authored rows of weight 10
    (`// TUNE`): `reinforcements_land`, `garrison_reinforced`,
    `supply_lines_cut`, `garrison_losses`, `garrison_turncoats` and
    `aggressor_deserters`, their sentences in the cause placeholder set.
    *Alternatives:* other wording, keys or weights.
  - *B5 — who follows a beat.* Every contract of any outfit holding a
    position whose `positionOpposition` the beat changes takes the new one
    through `Contract.setOpposition`: the conflict's positions facing a
    changed force, and a threat's parent need's held positions when the
    aggressor force changed (Q5). Each such player contract gets one
    `[opposition] <world>: <sentence>` line, stopping nothing. Offers keep
    their posted snapshot and acceptance takes today's opposition; signed
    and posted pay is never re-priced. The loader also refuses a held
    offensive position whose opposition is not `positionOpposition` today.
    *Alternative:* held contracts keep their acceptance snapshot.
  - *B6 — the hire beat.* §K's "a hire" stays the escalation hire (D14,
    H3): its cause derived (H4) and quiet (H5); no beat row or news for
    hires. *Alternative:* hire causes become beat templates.
  - *B7 — beat news.* G1 unchanged: a beat a presence hears logs one
    `[politics]` line and makes one `notable` news item of kind `beat`, both
    its sentence; out of reach neither, the beat still happening and
    recorded. *Alternative:* `routine` items with no log line.
  - *B8 — migrated campaigns.* A v93 conflict migrates with no beat
    schedule (`next_beat_day` NULL) and no beat records, the documented
    compatibility value (rule 51); conflicts opened after the migration
    draw their schedules. *Alternative:* a deterministic compatibility
    schedule for unresolved v93 wars.
- **N1 to N13 — intrigue. John's choices (the P5d.1n.2 plan's
  recommendations):**
  - *N1 — what deposes a ruler at resolution.* An `aggressor_won`
    resolution of an `opening` template flagged `deposes` deposes the
    conflict's defender personage when it is the active planetary ruler of
    the conflict's world. Leaders and court rows are never deposed.
    *Alternatives:* every `aggressor_won` resolution; none (intrigue only).
  - *N2 — the deposing stock rows.* `border_grab`, `industrial_seizure`,
    `secession_revolt`, `sponsored_unrest` and `dynastic_claim`; the raids
    do not; a standing row never (build check). Under `secession_revolt`
    an aggressor win deposes the rebel ruler. *Alternative:* another subset.
  - *N3 — the successor.* A procedural ruler of the world's faction seated
    the same day, drawn on `.politics` by the existing generator, its name
    without replacement while the name space lasts, owing fealty to its
    faction's leader with a drawn loyalty (none for `PER`), and no other
    relation. *Alternatives:* a vacant seat; a kin or court member.
  - *N4 — grudges at resolution.* When both side personages are planetary
    rulers and differ, the loser holds a grudge toward the winner with a
    drawn weight; an existing grudge of that pair and direction is kept as
    it is. *Alternatives:* any roles; an existing grudge deepens.
  - *N5 — standing.* `standing_with_player`, one value per personage,
    −100..100, absent = 0, moved only at an offensive conflict's resolution
    by the player's own contracts: a side served (`completed` or still
    holding) gains `personage_standing_step` (10, `// TUNE`) and costs the
    other side's personage as much; a side only failed (`breached`,
    `failed`) loses it; outcome-independent; nothing for offers or NPC
    contracts; read by nothing else yet. *Alternatives:* scaled by outcome;
    political standing within the faction.
  - *N6 — statuses.* `active` and `deposed`, with the deposition day;
    `dead` and `exiled` arrive with the increment that produces them.
  - *N7 — the `intrigue` family.* An `intrigues` list with four effects,
    `swear_grudge`, `form_alliance`, `break_alliance` and `depose_vassal`,
    and four rows of weight 10 (`// TUNE`): `grudge_sworn`,
    `marriage_pact`, `alliance_broken` and `governor_removed`. "An heir
    named" is excluded: it needs procedural court members.
    *Alternatives:* news-only intrigue; other effects, keys or wording.
  - *N8 — cadence.* On each 1st, after `threatEmerges`, up to
    `intrigues_per_month` (2, `// TUNE`) weighted draws from every
    candidate in subject, row and object order, each removing the
    candidates sharing either personage. *Alternative:* one chance draw
    per active personage.
  - *N9 — the governor-removal bound.* `intrigue_depose_loyalty_max = 25`
    (`// TUNE`), separate from `secession_loyalty_max`.
  - *N10 — intrigue news.* G1 unchanged: an intrigue a presence hears (on
    the object's seat for `depose_vassal`, the subject's otherwise) logs
    one `[politics]` line and makes one `notable` item of kind `intrigue`
    naming its record and no conflict. *Alternative:* `routine` items.
  - *N11 — reporting resolution consequences.* A deposition appends its
    clause to the resolution's sentence; a grudge adds no text; each
    standing change writes one `[standing]` line tagged with the lowest-id
    deciding player contract. *Alternatives:* a separate news item per
    deposition; no standing line.
  - *N12 — migrated campaigns.* Every v94 personage migrates `active` with
    no deposition day; no standing, no intrigue records and
    `next_intrigue_id` 1; every v94 news item kept; resolved v94 conflicts
    get no retroactive consequences.
  - *N13 — what a deposed personage still is.* It keeps its record, role,
    seat key, title, relations and standing, stays a party to every
    conflict and standing need already naming it, never instigates a
    scheme, threat or intrigue, is never a target or an intrigue object,
    and holds no seat for the who's-who, the standing needs or the
    schemes. *Alternatives:* its standing need stands down at once; its
    relations are stripped.
- **O1 to O9 — competition. John's choices (the P5d.1o plan's
  recommendations):**
  - *O1 — what a bid is, and whose state it reads.* One bid per side of an
    offensive conflict, rolled on that side's posting day from conflict
    state only; on its fill day the bidder is chosen from merc company state
    only and hired as an R11 contract whether or not the player holds a
    position of that side; the player's boards only show the fill and refuse
    the filled offer; no §K exception. *Alternatives:* a bid per posted
    player offer (a new §K exception); a player holding the side's position
    cancels the bid (against H3).
  - *O2 — share and timing.* On its posting day, a side whose faction hires
    draws once on `.politics` below `bid_chance_bp` (5 000, `// TUNE`); on a
    hit one draw of `bid_fill_days_min` (7, `// TUNE`) to
    `bid_fill_days_max` (21, `// TUNE`) days gives the fill day; a fill day
    not before the strike records no bid, both draws spent, so every fill
    takes a strike-day position. *Alternatives:* other values; clamp a late
    fill day to the day before the strike.
  - *O3 — the bidder.* Chosen on the fill day among the side's hire
    candidates in §G's tie order: lowest price (the company's pay base),
    then earliest arrival, then standing and rating (neutral for every merc
    company, R11b-D2), then lowest `MercCompanyId`; each tried through the
    NPC hire, a refusal passing to the next; none hired: the bid lapses.
    *Alternative:* the bidder fixed on the roll day.
  - *O4 — which offers a fill closes, and the cause.* The first of price,
    arrival (against the player's ETA), standing (below 0) and rating (pay
    multiplier below the whole) on which the bidder beats the offer; on each
    player board the lowest-`ContractId` open, unfilled offer of the side
    with a cause is filled; an offer the bidder beats on nothing stays open;
    offers posted after the fill day are not filled. *Alternatives:* every
    open offer of the side filled; a fallback cause.
  - *O5 — fills and the strike-hire cap.* A fill counts in `sideHires` and
    is not capped by `npc_hires_per_side`. *Alternative:* a fill only below
    the cap.
  - *O6 — standing needs.* Their positions draw no bid and are never
    filled. *Alternative:* an NPC standing-need hire rule first.
  - *O7 — what the player sees.* The board's `closes` cell reads `filled`
    (dim); the brief appends "filled by <company> at <pay>/mo — <cause>",
    the company's name escaped, the pay by `moneyShort`, the cause labels
    "lower price", "earlier arrival", "better standing", "better rating"; no
    log line, news item or stop. *Alternative:* a `[contract]` line per
    filled offer.
  - *O8 — the refusal and the row's life.* `accept` of a filled offer is
    refused `PositionFilled` first among the position checks, and
    `negotiate` before its roll; the filled offer stays on its board until
    its close day retires it, counting in the board's caps.
    *Alternative:* remove it on the fill day.
  - *O9 — migrated campaigns.* Every v95 offer is unfilled and no bid is
    pending; a v95 conflict whose sides' posting days are past never draws
    a bid.

## Implementation choices (planner-owned; not decisions for John)

Each increment plan may refine these under the contract:

- NPC decision policy (bands, doctrine, what to buy, sell or repair first)
  lives in the existing NPC policy modules (`merc_lifecycle.zig`,
  `rivals.zig`) and only calls player owners; no NPC-only copy of a player
  rule is added (rules 3, 20, 80);
- markets-phase order: the monthly NPC policy pass keeps its place in
  `tick.runMarkets`, by `MercCompanyId` (rule 17);
- draws only on existing `.rivals` and `.market` for §L; `.politics` only for
  the political chain; an NPC contract's engagements, their schedule
  included, draw only `.rivals`, the shared battle owners taking the stream
  from the engagement that starts the fight (P5d.5d, X1);
- one schema step per state-adding increment, numbered at its own base;
- exact TUI keys, query row shapes and log wording per increment against
  `docs/tui.md` and rule 39.

## Risks

- **Increment count.** There are 28 new increments (P5d.1a–p, P5d.4a–l) plus
  moved P5d.2/3/5/6/7. Each lands a visible, testable invariant. Optional
  surfaces (1b, 1n, 1p) can be reordered later without breaking prerequisites.
- **Board change in 1f.** Daily posting with close days changes the board's
  monthly rhythm and P5a's "board refresh" stop. The 1f plan restates the stop
  as "new positions posted", subject to D15.
- **Travel makes far conflicts unreachable.** With 30 ly jumps (7-day
  recharge), a distant conflict's positions close before far HQs can arrive.
  That is the intended cost. Board density is `// TUNE` in 1f.
- **Simulation cost.** Open conflicts and movements are capped
  (`tuning.politics.max_open_conflicts`, `// TUNE`). Due-movement and due-beat
  iteration is ordered and bounded.
- **Opposition gap between 1f and 1k (closed by 1k).** From 1f until 1k, the
  opposition was local and house forces only, and the old counter-hire still
  ran. 1k deleted it and routes the companies present; no increment re-adds
  it. Since 1l both sides hire and every backed contract fights from the
  strike day, so a player on either side meets the other side's companies
  on station from the strike.
- **Late hires are rare (1l).** An escalation hire must arrive before the
  resolution and a defence hire before the strike, so only companies near
  the world answer, and a busy year commits most companies; in fixed-seed
  24-month runs escalations hire one or two companies. The chance
  (`npc_escalation_chance_bp`) and the windows are `// TUNE` for the
  playtest gate.
- **Canon drift.** Canon personages can meet non-canon fates after 3025 (D7).
  No label marks them as canon.
- **Licensing.** GFDL text is not copied into the GPLv3 tree (D8). The
  summarizing tool's extraction could be wrong; the game makes no claim of
  source accuracy and carries no citation.
- **News volume.** 100 ly around several HQs covers a large region. Severity
  and a per-day digest cap (`// TUNE`) keep it readable.
- **Stale reach.** Reach is fixed on the public day and never back-filled. This
  is intended and stated in the Newswire help.
- **Pinned digests** move in most increments. Each reviewer confirms there is
  no other cause.
- **R1 walk classification.** About 240 unit and force walk sites (tests
  included) in 38 files are each player-scoped or all-outfit. A missed
  filter is caught only by a twin that exercises that walk; R1's isolation
  twins cross the weekly, payday and monthly passes and a deployed company's
  engagements, and its query twin covers every player-scoped view.
- **R3 battle balance.** Per-hit damage on the enemy line changes how fast
  the opposition breaks and what wrecks remain; each R3 plan reports a
  fixed-seed balance run against today's outcome-only draw.
- **NPC economy balance.** Costs (R12) and the ladder (R13) can make companies
  churn far more than today. Each plan includes a fixed-seed 24-month
  population run reporting dissolutions and band mix; a result far outside
  John's expectation is a tuning finding, not a reason to weaken §L9.
- **Market pressure.** 12 companies at 16 meks plus upgrades compete with the
  player for the same listings (shared market is P5d.4's approved rule). 4b's
  plan reports listing depletion on a fixed seed.
- **Suspected defect.** The unpaid NPC black-market draw is inferred from the
  absence of any `cbills` write in `black_market.zig`; 4a starts with a
  regression test, and if another owner already charges it, 4a reduces to the
  target check only.
- **Design-doc mismatch (closed by R7 and R8).** `docs/p2-conventional-combat-design.md`
  §NPC Policy claimed NPC repair through P2 owners that did not run for NPC
  companies; R7 made the field-repair claim true and R8 the mechbay claim
  (structural repair, rebuild and fabrication in the company's own bay).

## Non-goals

- Strategic map, territorial ownership change, or scripted canon timeline
  (unless D7 picks them).
- Desktop OS notifications.
- NPC-vs-NPC battles with orders, a report or a battle screen: an NPC
  engagement is fought unattended and quietly (P5d.5d, X3, X5).
- Mid-jump reversal of an NPC company's travel; NPC interception en route.
- NPC artillery before D29 and its own architecture plan.
