# Modding IRON LEDGER

Every table the sim reads is a `.zon` file under `data/`, imported at
compile time into a typed Zig struct. A mod is a directory holding copies
of the files you want to change, at the same relative paths:

```
mymod/
  chassis.zon            # designs, loadouts, intro years
  tables/tuning.zon      # every knob: fatigue, turnover, rating, market …
  tables/rat.zon         # house random assignment tables
  tables/scenarios.zon   # scenario table per contract kind
  tables/opfor.zon       # opposing force per contract kind
  tables/skulls.zon      # contract difficulty bands in half skulls
  tables/merc_bands.zon  # rival merc-company tiers: seed mix, line, capital, base HQ
  tables/personages.zon  # rulers, leaders, heirs and officials by start year
  tables/political_events.zon  # the schemes and standing needs conflicts open from, the beats that befall wars, and the intrigues between personages
```

Build with the overlay:

```
zig build -Ddata=mymod                  # validates the data first; a broken table fails the build
zig build validate-data -Ddata=mymod    # just the data checks
zig build test -Ddata=mymod             # every test, against your data
zig build run -Ddata=mymod -- --tui
```

The data checks are the tests named `data: …`: every table against the
others (RAT entries are catalogue meks, loadout parts exist, factions and
capitals line up), every string markup-safe, every tuning knob in range,
every 2d6 threshold reachable and in order, the rank ladder one row per
rank in order, skull bands descending to a catch-all, and every catalogue
mek's own loadout legal under the MekLab rules. A table a generator draws
from (the name pools, the rank ladder, the skull bands) that is empty or
the wrong length fails the compile with the file's name. So does a first
or last name pool with an empty or repeated entry, or first and last
pools that together make fewer full names than the world has
personages. Every build's
install waits on the checks, a mod's or not.

Files you leave out fall back to the stock ones in `data/`. The settings
screen (F12) and the REPL banner say which files are overlaid. A `-Ddata`
directory that does not exist, or that overlays no data file, fails the
build; a `.zon` file in it the build does not read (a misspelled name) is
named in a warning and ignored. `docs/data-fixtures.py` builds a broken
overlay of each family and checks that every one fails; CI runs it.

## What the files are

| file | typed against | what it holds |
|---|---|---|
| `chassis.zon` | `domain/chassis.zig` `Chassis` | every hull: tonnage, BV, cost, rarity, intro year, construction facts, loadout slots; optional `left_arm_actuators` / `right_arm_actuators` (`.full` / `.no_hand` / `.no_lower_arm`, default `.full`) drive the fixed-occupant derivation for arm crits |
| `planets.zon` | `domain/planet.zig` `Planet` | the star map: position, faction, industry, optional terrain |
| `parts.zon` | `domain/part.zig` `PartDef` | weapons, ammo, components, supplies: cost, rarity, availability code, tech base, intro year, mount facts |
| `tables/tuning.zon` | `domain/tuning.zig` `Tuning` | every balance knob, by subsystem |
| `tables/difficulty.zon` | `domain/difficulty.zig` `Table` | green / regular / veteran / elite: multipliers on pay, fabrication, purchases, opposition, turnover; scrap and field-recovery modifiers |
| `tables/meklab.zon` | `domain/meklab.zig` `Tables` | TechManual engine and internal-structure tables |
| `tables/names.zon` | `gen/person_gen.zig` | first names, last names, callsigns |
| `tables/ranks.zon` | `domain/rank.zig` `RankRow` | rank names, abbreviations, pay multipliers |
| `tables/awards.zon` | `domain/award.zig` `AwardRow` | decorations and the counters that earn them |
| `tables/abilities.zon` | `domain/ability.zig` `AbilityRow` | special pilot abilities |
| `tables/rat.zon` | `domain/rat.zig` `RatRow` | per-house design pools by weight class |
| `tables/factions.zon` | `domain/faction.zig` `FactionRow` | houses, colours, foes, pay, whether they hire, manufacturing chassis list (provisional), replenishment rate, and conflict sensitivity |
| `tables/scenarios.zon` | `domain/scenario.zig` `Table` | scenario types and the d6 table per contract kind (with `recovery_mod` for a lost field) |
| `tables/opfor.zon` | `domain/opfor.zig` `Table` | the opposing force per contract kind: lances, quality roll, reinforcements |
| `tables/skulls.zon` | `domain/skulls.zig` `Table` | half-skull bands by power ratio (keep them aligned with `battle.ratioBonus`), the outmatched line, the checklist warning level |
| `tables/merc_bands.zon` | `domain/merc_band.zig` `Table` | rival merc-company bands, lowest tier first (the first row is where replacement companies start): stable key, label, companies of the band seeded at campaign creation, line target in lances, founding capital in C-bills, whether vehicles may fill line positions, and the company's base HQ: its tier (`base_tier`, an HQ tier such as `.regional`) and the built levels of its mek bay, warehouse and spaceport (`base_mek_bay_level`, `base_warehouse_level`, `base_spaceport_level`); and its earned air (`air_lances`, fighter lances a company of the band buys once its line is full). Rows are also the promotion ladder: a company is promoted one row down the list and demoted one row up, keeping the base it was built with, so every row must share one `base_tier`. The build refuses an empty table, a duplicate key, a band with no lances or no capital, an unknown tier, bands of differing base tiers, a base facility level outside 1–5, more air lances than a company's most lances (5), a line shorter than `generation.npc_min_viable_lances` in `tuning.zon`, and a mix that seeds no company or more companies than the logo catalog can mark. A retuned base applies to companies founded after it; a saved base keeps its levels, but a save whose base HQ is not at its band's tier is refused |
| `tables/personages.zon` | `domain/personage_data.zig` `Table` | the political world's data figures: `families` (key, name) and `rows` (stable key, role — `planetary_ruler`, `faction_leader`, `heir`, `family` or `intelligence_chief` — names, title, faction, seat, family key or `""`, two or three motives, ambition, an inclusive start-year window, and an internal `canon` or `authored` provenance no screen shows). A campaign whose start year is in a row's window seats it: a ruler or leader row in place of that seat's procedural figure, any other row in addition; rows sharing a family are kin. The build refuses a duplicate or malformed key or one equal to a faction or planet key, an unknown faction, seat or family, a ruler off a hiring world of its own faction, a leader off its faction's capital, two rows on one seat in overlapping windows, a repeated motive or a motive count or ambition out of range, a window not covering 3025, an empty or markup-bearing name or title, two rows with one full name, and a full name the `names.zon` pools could draw. A save made under a different table is refused on load |
| `tables/political_events.zon` | `domain/political_event.zig` `Table` | the political event templates: the `opening` family wars open from, and the `standing` family (`stability`) each hiring world's ruler draws a standing garrison or training need from (`events`: stable key, short name, family, instigator roles, motives (the instigator holds at least one), whether the instigator is a pirate (`PER`) or not, target rule — `hostile_world`, `recent_victor_world`, `grudge_seat`, `rival_seat`, `ally_foe_world` or `own_seat` — the target world's least industry (`hostile_world` only), the instigator's side, the contract kind whose `opfor.zon` row sizes the strike force (`null` on a standing row), the kinds of position the row posts (`position_kinds`: an opening row's aggressor's, its defender always posting relief, security and riot duty; a standing row's garrison and cadre duty), a draw weight, one cause sentence whose only placeholders are `{instigator}`, `{target}`, `{world}`, `{aggressor}` and `{defender}`, and an optional `deposes`, default `false`: when set, an aggressor win deposes the defender personage if it is the world's active ruler, and a procedural successor of the world's faction is seated). The build refuses a duplicate, empty or non-lowercase key, a family other than `opening` or `standing`, an empty role, motive or position-kind list, an unknown role, motive, strike or position kind, an opening row with no strike kind or a strike kind with no `opfor.zon` row, a standing row with a strike kind or `deposes` set, a position kind other than garrison or cadre duty, a target other than `own_seat` or an `{aggressor}` placeholder, `min_industry` on a rule other than `hostile_world`, a zero weight, an empty or markup-bearing name or cause, an unknown placeholder, and an `own_seat` row on the aggressor side or another row on the defender side. Every motive should be named by a standing row of each pirate kind, or a ruler holding none of them has no standing need. The `beats` list is the `beat` family, what may befall an offensive conflict on a beat day while its fighting runs (`beats`: stable key, short name, effect — `reinforce` (the side's force gains a lance), `attrit` (it loses one) or `defect` (one goes over to the other side) — the side whose force it changes, `aggressor` or `defender`, a draw weight among the rows applicable that day, and one sentence with the cause placeholders). The build also refuses a beat key that repeats one of either list or is empty or not lowercase, an unknown effect or side, an empty or markup-bearing name or sentence, an unknown placeholder, a zero weight, and a table without a `reinforce` and an `attrit` row for each side. The `intrigues` list is the `intrigue` family, the non-violent happenings each 1st of the month may draw between personages, up to `intrigues_per_month` of them (`intrigues`: stable key, short name, effect — `swear_grudge` (a ruler swears a grudge against a ruler in reach whose faction it may hold one against), `form_alliance` (two rulers in reach whose factions may ally, holding neither an ally nor a rival relation, become allies), `break_alliance` (two allies stop being allies) or `depose_vassal` (a faction leader deposes a vassal governor of loyalty at most `intrigue_depose_loyalty_max` that is no party to an unresolved war, and a successor is seated) — the subject roles, `faction_leader` for `depose_vassal` and `planetary_ruler` for every other effect, motives (the subject holds at least one), a draw weight before the subject's ambition, and one sentence whose only placeholders are `{instigator}` (the subject), `{target}` (the object) and `{world}`). The build also refuses an intrigue key that repeats one of any list or is empty or not lowercase, an empty role or motive list, a role its effect cannot use, an unknown effect, a zero weight, an empty or markup-bearing name or sentence, and an unknown, `{aggressor}` or `{defender}` placeholder. A save holding a conflict, beat or intrigue record whose template the table no longer has is refused on load; a beat's or an intrigue's stored sentence is shown as saved, never re-rendered |
| `tables/terrain.zon` | `domain/terrain.zig` `Table` | terrain classes, weather, the 2d6 weather table |
| `tables/arcs.zon` | `domain/arc.zig` `Table` | operation arc archetypes: narrative beats, finale options (each optionally gated on a world flag, `requires_world_flag`), opening templates per contract kind |
| `tables/operations.zon` | `domain/operation.zig` `Table` | operation mission templates: arc ownership, combat flag, objectives, follow-up keys |
| `tables/actor_archetypes.zon` | `domain/actor.zig` `Table` | actor archetypes attached to arcs: NPC roles (liaison, official, militia leader …), faction side, agenda text, and the arc keys they appear in (P4i) |
| `tables/rival_archetypes.zon` | `domain/rival.zig` `ArchetypeTable` | rival company archetypes instantiated at contract accept: hostile/allied faction side, doctrine (aggressive/cautious/attritional/opportunist/honorable), which also sets the rules of engagement a merc company of the archetype fights under in battle (aggressive and honorable hold, attritional standard, cautious and opportunist cautious; `rivals.mercCompanyStandingRoe`), and the arc keys they appear in (P4i) |
| `tables/situations.zon` | `domain/situation.zig` `Table` | actor-owned situations on an arc contract: owner archetype, arc, earliest beat, an optional actor-flag requirement (a callback, with its note), the default, and 2–3 options with their costs, relationship and world deltas, the actor and world flags they leave, and a `remembers` phrase (ARCHITECTURE.md §8 "Situations"). An arc with rows here raises them in place of its contracts' monthly event deck |

## Rules of the road

- The struct is the schema. A missing field with no default, a wrong
  type, or an unknown field fails the build with a line number. Fields
  with defaults may be omitted.
- Keys are referenced across files: every loadout `part` must exist in
  `parts.zon`, every RAT entry in `chassis.zon`, every faction key in
  `factions.zon`, every manufacturing chassis in `factions.zon` must exist in
  `chassis.zon`, every operation `arc_key` in `arcs.zon`, and every arc
  `kinds` entry must name a known `ContractKind`. Additionally, every arc
  defined in `arcs.zon` must have at least one actor archetype in
  `actor_archetypes.zon` and at least one rival archetype in
  `rival_archetypes.zon` whose `arcs` list includes that arc key; the build
  enforces this at compile time and fails with the first uncovered arc key.
  An arc has exactly one finale with `min_clock = 0` and no
  `requires_world_flag` (the unconditional fallback), and a finale gated on a
  world flag is never a collapse (`ends_contract`).
  `zig build test -Ddata=<dir>` runs the catalogue tests that check those
  links, plus the MekLab construction rules on every mek.
- The build refuses a `situations.zon` row with an unknown arc, a
  `min_beat` that is not a beat of its arc, an owner archetype that does not
  attach to that arc, a `callback_note` present without a
  `requires_actor_flag` or missing with one, fewer than 2 or more than 3
  options, a `default_choice` out of range, or an option whose costs are
  empty, more than 4, outside the cost subset (`cash`, `supply_loss`,
  `fatigue`, `morale`, `employer_standing`, `score`, `escalation`), or free —
  every option must take something from the company. Flags are
  `domain/actor.zig` `ActorFlag` and `domain/world_state.zig` `WorldFlag`
  tags; an unknown one fails the build, and so does an option setting both
  flags of an exclusive pair (`did_business` and `informed_on`;
  `black_market_open` and `black_market_closed`).
- Every string must be safe to show as it is: valid UTF-8, no `{`
  anywhere (braces start the screens' colour tags, and there is no escape
  for a literal one in data), and no control characters — no tabs,
  newlines or escape codes. `zig build test -Ddata=<dir>` walks every
  string in every data file and names the first one that breaks this.
- Money is integer C-bills; multipliers are basis points (`10_000` = ×1).
- The build checks every tuning knob: a `_bp` share stays within
  0..100000, a `_pct` knob within 0..100 (−100..100 for a listed signed
  delta), an unsigned count is above zero (desk and slot tables may hold
  zeros), and a signed knob is never negative unless `domain/tuning.zig`
  lists it in `signed_knobs` (roll modifiers and penalties).
- Knobs are named by subsystem in `tuning.zon`. For example, an HQ supply
  link carries `logistics.throughput_per_level` supply units a week per
  link level, each `logistics.tons_per_supply_unit` tons.
- Saves record no data provenance. A campaign saved under one mod and
  loaded under another looks designs, parts, planets and factions up by
  key; if any key it holds is missing from the data it is loaded with,
  the game refuses to load it as a corrupt save.
- Cite the sourcebook next to any rule table you change, as the stock
  files do.
