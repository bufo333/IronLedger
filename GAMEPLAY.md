# Gameplay — how it actually plays

The design spec the simulation stages implement against. ARCHITECTURE.md says
what the systems are; this says what the *player does*. Core fantasy: you run
the whole mercenary command from behind a desk, and the desk matters.

## The three nested loops

**Daily — the turn (minutes of play):** the game is turn-based; a turn is a
day and time moves only when you end one. Between turns you work the desk:
read the AAR from last night's raid, approve an acquisition, answer the
inbox — an employer's off-contract request, a salvage dispute, a black-market
contact, a ransom demand — each with a deadline a few days out. Nothing stops
the clock for you: end turns past a deadline and the cautious default gets
chosen in your name, entered in the log. Skimming a quiet garrison month
is quick with **advance to the next stop** (`n`): time runs until the
commander is genuinely needed — payday, a new decision, a contact window,
between contracts a bay job done, a rare hull on the market or new
positions on the contract board — then the
stop screen says why, lists everything logged since, and opens the screen
the stop is about. Press `.` (or `day` in the console) for a single-day
advance with the checklist opening first if warnings are up.

**Monthly (the heartbeat):** payday. Every company's P&L lands on your desk —
contract income vs. payroll, maintenance, supplies, freight, hardship pay.
The standing garrison and training work *inside your influence rings* is
posted afresh; positions in the wars post on their own days through the
month. Personnel market turns over. Loans tick. This is where you learn whether a
deployment is bleeding you and why: the ledger is itemized down to
"local supplies (3.0×, Deshler, 40 LY beyond ring)".
Turnover risk remains visible on the Desk and each person's People record;
it does not pause an end turn before payday. Someone you let go after their
notice who resigns joins a rival company based on, or standing on, the world
they are on, and the log names that company.

**Strategic (the campaign):** spend profit to grow reach and capacity. Found a
field HQ on a beachhead world. Upgrade it toward regional status. Link it into
the supply network. Raise a facility level so a company can grow from 3 lances
to 5, or an air company slot opens. Buy the dropship that makes a route cheap.
Hire the admin staff the paperwork now demands. Accept a bigger contract than
you could last year.

## Influence: where you can work

Each HQ projects an **influence ring** — a radius in light-years on the star
map (ARCHITECTURE §9). Inside a ring: full contract market, normal logistics,
normal morale. In the **beachhead band** (one jump past the ring): offers are
still visible but flagged, with a penalty preview ("expect 2.5× supply costs,
hardship pay, slow training"). Beyond the band: dark — nobody out there has
heard of you.

Deploying past your rings is *expensive but viable*: supplies must be bought
locally at 2–4× price, payroll carries a remote-hardship bonus, morale and
training sag, shipments crawl. A rich beachhead contract can still profit —
and completing one lets you **plant a field HQ** on-site, your toehold. Field
HQ → regional HQ is an upgrade project, and when it completes, a new ring
appears on the map. That is the expansion loop:

```
profitable ring → beachhead contract at a premium → field HQ toehold
      ↑                                                  ↓
   new ring  ←  regional upgrade + supply link  ←  survive the costs
```

## Capacity: why you need more HQs

A regional HQ supports exactly:

| Slot | Base | Grown by |
|---|---|---|
| 1 combat company | 3 lances | mek_bay + barracks levels → up to 5 lances |
| 1 support company | MASH, security/prisoner, mess, salvage, logistics-transport lances | hospital/mess/warehouse levels unlock lance slots |
| 1 air company | locked | spaceport level unlocks aerofighter lances |
| Dropship berths | 1 | spaceport levels |
| Jumpship berths | 0 | spaceport + comms levels |

A brigade HQ is the planned one-only home-base tier (Product completion P1)
and carries roughly double. Current outfits begin at regional tier. A field HQ
is a forward base: one company can be based there to rest, resupply and
stage. The C15 target sends deployed-company convoys from the best stocked
warehouse with a feasible route, so a stocked firebase beside the fighting
shortens every convoy. Its facilities provide forward services, but
the echelon still caps them: structural depot work and XP training activate
only after promotion to regional. **Want a second company at full service? You
need a second regional HQ** — with the staff, upkeep, and supply line that
implies. Growth is infrastructure-first, always.

A new company is raised empty: you name it, then take every hull from the
pool, cold storage and the boards, buy its support train and crew it. The
slot check is the order's, not the screen's — name a company where no HQ
has a free combat-company slot and the order is refused after the name,
with the reason.

## Upgrades: C-bills are the cheap part

Every facility (mek bay, logistics warehouse, hospital, mess, training ground,
hiring hall, comms, spaceport) has levels 1–5. An upgrade is a **project**:
a paperwork phase (admin capacity determines how long the permits and
procurement take), then construction. And each level *permanently raises the
HQ's staffing requirement* — more astechs, clerks, HR and finance staff on
payroll forever. An understaffed HQ runs its facilities below their built
level. Expansion therefore commits future payroll, not just cash: the classic
tail-to-teeth tradeoff, on purpose.

## Supply lines: the map is a graph

HQs are connected by **supply links** the player establishes: charter
(level 1) → scheduled service → dedicated jumpship (level 3+, requires owning
one). A link has a throughput cap (supply units/week) and per-hop delay/cost
multipliers. In the C15 target, a shipment excludes routes that cannot carry
its tonnage, then chooses the least delivery time, freight cost and HQ id, in
that order; direct charter is the capped fallback when no linked route is
feasible. Every intermediate hop
multiplies delay and freight cost — *unless* the intermediary HQ's warehouse
and spaceport are upgraded, turning it into a proper hub. Throughput is
bottlenecked by the weakest hop: stack two deployed companies behind one
charter link and watch both starve. A shipment or part order that would
overfill a hop this week is refused before any money moves; paid freight
takes its tons out of every hop's week. The fix is always a purchase order
away, and always costs more than you'd like.

## Rotation: why companies come home

The field keeps a company *running*; only a regional HQ keeps it *sharp*:

- **Field repair** covers armor patches, weapon/equipment swaps (if you have
  the parts), and ammo reloads. **Structural damage** — a cored torso, a
  blown-off leg or arm, a destroyed mek — waits for a regional HQ mek bay and
  takes real weeks in it. Deploy long enough and your roster fills with
  three-quarter-strength meks and hangar queens riding the dropship.
- **Fatigue** climbs with every contract finished without rotation — a
  little for a quiet garrison, a lot for a long bloody campaign. In the C10
  target it falls only when physically at home, as fast as the home HQ's mess
  allows, its HR staff keeping
  spirits up; garrison barracks give back only a share of that. Tired
  companies fight worse, maintain worse, and grumble.
- **Training** converts XP into skill levels only at a training ground,
  and only at a person's home HQ — where they are posted, else their
  company's home base — at the pace of that HQ's HR office. Your veterans
  earn XP in the field; they *become* veterans at home.
- **The field workshop**: each night's repair push pools the techs' spare
  hours, and a ready Logistics lance adds its workshop crews' shift.

So the deployment rhythm becomes a real decision: take the lucrative
back-to-back contract, or pay the transit and the idle month to rotate home
and reset? The readiness report beside the P&L shows fatigue, deferred
structural repairs, and banked XP per company — profit now vs. force quality
later, every quarter.

## Oversight: the desk between turns

Everything that happens leaves a record you can drill into, and everything
you own reports to you (Stages 9A–9C):

- **The log is a database, not a scroll**: filter the campaign history to
  any company or HQ — every battle AAR, every decision and what it cost,
  every delivery, every construction milestone, every recovery.
- **Every entity keeps books**: the outfit, each regional HQ, each deployed
  company has its own treasury, ledger, and P&L. Money moves by courier
  with real delays — manually, or by standing policy ("keep Bravo topped up
  to 500k, monthly"). A rich outfit with a broke forward company is a
  logistics failure you can see coming on two ledgers at once.
- **Supplies are pallets, not abstractions**: munitions by family, parts,
  provisions and medical stock — stocked per site with real tonnage against
  warehouse capacity. Provisions burn daily, ammunition in battle, medical
  stock when treatment begins, and parts during work; AARs itemize battle use
  (\"expended: 3t LRM reloads\"). The `supplies` and `demand` screens answer "what do we
  have, what are we burning, what must be ordered" at every level.
- **The HQ works in queues you can read**: mek bay slots (who's in, what
  for, done when), construction projects (paperwork → build), fabrication
  jobs for the torso assemblies nobody sells this month.
- **Contracts show their win condition**: victory points against a duration
  clock or an enemy force pool that battles grind down. Close out a met
  objective, redeploy straight to the next contract, or recall early and
  eat the breach clause — your call, priced on screen.
- **The back office is staff, not UI**: logistics admins speed orders and
  deliveries, HR staff and hiring halls feed recruits, morale, and training
  throughput, command admins shorten paperwork. Their headcount and
  experience are levers like any other — at the HQ where they sit: a
  recruit is as good as the hiring HQ's hall and HR office, and a company
  trains and rests on its home HQ's staff. The C10 target makes negotiation use
  the offer HQ's command office and freight use transport staff at the
  shipment's involved HQ.
- **C15 target — support counts only when it can roll**: a MASH, mess, security,
  salvage or logistics lance helps only while one of its hulls can take
  the field with a crew fit for duty, and the same test decides recon (a
  scouting lance), air cover (a fighter) and the battle line. Field wounds heal at the MASH rate only with a
  ready MASH truck, and when field beds run short they go to patients by
  priority, the rest waiting a day.
- **Rosters are assignments, not lists**: every mek shows its pilot and its
  tech, every truck its driver and mechanic — and every empty slot is a hull
  that won't be repaired, reloaded, or fielded. Techs have hours in the
  week; a wounded tech (accidents happen in the bay) gets swapped, and the
  medbay shows who's out, for how long, and who you've triaged to the front.
- **The turn ends with a checklist** (`.` / `day`): before the day advances
  you see what you left undone — decisions near deadline, open slots, hungry
  companies, overdrawn treasuries, idle bays with demand — and choose to fix
  it or proceed anyway; a week's advance (`N`) asks the same. Red marks what
  costs you if left, but nothing is forced: most of it is a bounded tax, and
  the one hard deadline is a contract left combat-ineffective, which breaches
  after two weeks. Nothing you should have known slips past a turn boundary.
  What you cannot act on stays on the Desk without stopping the turn: a mek
  whose pilot is in the medbay keeps the seat for them, and the TO&E shows it
  sitting out until the day they are back.
  **Advance to the next stop** (`n` / `next` in the console) skips the
  checklist and runs forward, up to three months, until the commander is
  needed. Inside a contract that is a hold, contact, a new decision, the
  employer's breach notice, a threat discovered against a world you
  garrison, payday, the contract closing or reaching its
  world, or a company or hull arriving; between contracts also deliveries,
  finished structural bay work and construction, a rare hull on the board,
  new positions posted on a contract board, and people recovering or
  leaving. The stop screen names the reason, lists
  what was logged since you last looked — with nothing coming it says so in
  one sentence, naming the next payday — and opens the screen the stop is
  about. The advance never crosses an unanswered decision deadline: it stops
  the day before and waits; only an explicit `.` or `day` lets the default
  apply.
- **Contact is announced**: a few days before a scheduled engagement the
  checklist warns — skulls and odds under the ROE in force, fieldable
  strength against what was committed, fights of each munition on the
  trucks — and a multi-day advance stops once, the day that window opens.
  The warning opens the **battle orders**: rules of engagement (locked
  under the employer's integrated command), each lance's role, an
  emergency resupply bought on the contract world at local prices from
  the company's local funds and truck room (a fight of each short
  munition, armour for dented hulls, delivered the same day), and a
  recall that breaches the contract. The odds recompute as you change
  them. Confirming the orders clears the warning; skipping them leaves the
  current settings standing, and the next advance goes ahead either way.
- **You fight the battle**: on the engagement's day, after the day's other
  business, the turn holds until you fight it — the client opens the
  battle screen (`battle <contract>` in the REPL). `engage` joins contact;
  the battle then pauses on a phase report: the margin, the hits taken so
  far (none land until the battle ends), and the exact odds of the next
  phase under your orders. At the contact pause you can **press on** to
  the decisive phase, change the **ROE** for it (not under integrated
  command), or **withdraw**: the field is lost, but only the hits so far
  land and the wrecks roll as a cautious withdrawal. Before you press on
  you can also pull the **levers**, each once, each recomputing the odds:
  **commit the reserve** (a lance tasked reserve on the committed combat
  operation) for a better decisive roll, at the price of its steadying
  hand if the fight is lost anyway; or **call an intervention** — emergency
  recon, reinforcements, air cover or field repair — for its command
  capacity and the same bonus it would have given before the battle, here
  to the decisive phase alone. Each needs what it needs before battle (a
  scout lance or comms, a spare combat lance, a fighter that can fly in
  the weather, a tech); an integrated employer directs reinforcements and
  air cover itself; one already applied before battle cannot be called
  again. Withdrawing after a lever still spends its capacity. The
  operation and the after-action record every lever. After the decisive
  phase a held field may be **pursued** (more of the enemy run down, at the
  risk of hits) or **consolidated**; a lost field may be **covered** (the
  wrecks roll better to come home, at the risk of hits) or left now. The
  dice are fixed when contact is joined — an order changes what happens
  next, never what already happened — and while a battle is being fought
  nothing else can be ordered. A save taken mid-battle resumes the same
  fight. The after-action names every phase and the order you gave.
- **Orders are exact**: the command line (and the console) takes every
  word you type or refuses the order with its usage — a stray word is
  never quietly dropped, a choice outside its list is never read as the
  default. Bare `autoadmit` flips the medbay's standing order to admit the
  wounded itself. A refused order says why in one sentence
  (`refused: …`), in the same words on every screen and in the console.

## Your outfit, your hangar

You name the outfit and every company in it, and give each an emblem —
identity shows up on rosters, contracts, and after-action reports.
Founding: adopting a catalog logo (the *import* source in the new-campaign
wizard) auto-fills the outfit name from the file's stem (title-cased) and
reserves that logo for the whole campaign: no rival merc company, seeded at
creation or spawned as a replacement, ever carries it. Each rival company has
its own name and a logo no other company ever had; once the catalog runs out,
new companies have no logo.

The hangar is a portfolio, not a garage. Every hull you own bills you
monthly whether it fights or rusts, so the roster screen ranks meks by what
they cost against what they contribute. Markets are physical places — the
board at each regional HQ, the thin listings at a field HQ, whatever the
local contract planet's industry can offer — and good machines *appear* by
rarity: when a rare chassis surfaces on a market two rings away, getting it
home is a logistics exercise you'll feel. Structural parts for anything you
already own are always available at a regional HQ (fabricate or buy), so
repair is never rarity-locked. A company in the field that loses a mek can
buy a local replacement — if its **local operating funds** cover it; the
brigade treasury can't teleport. And when a company rotates home overweight,
cold storage turns spare hulls into a cheap strategic reserve that takes
weeks, not hours, to wake back up.

Lost-field wrecks do not vanish. A house force or a pirate band recovers a
limited number; the rest become delayed, dispersed black-market listings. A
rival merc company that holds the field keeps its wrecks: they stay in its
lances, out of the fight. In its own base's mek bay it rebuilds what it can,
fabricating the components it is short when its bay and its funds allow,
and strips the rest for parts; it buys replacements only for the hulls it
writes off. Pirate bands take some of those listings before the player
returns to the board. Each week a rival merc company restocks the spares
and components its repairs need off its own base's board, the cheapest it
can afford first, and orders the rest from the catalogue to its base,
quietly: nothing reaches your log, ledger, orders or stops. It buys armour
for its meks the same way, a ton a week for each one still holed, and its
techs patch it on. A rival merc company buys its hulls the way you do,
off the board at its own base: its own lot, the house surplus you see too,
and a black-market hull on its own world. It
pays the listing price, keeps a cash reserve of three months' bills that no
hull buy touches (repairs and parts may spend below it), buys only hulls it
still needs to reach strength, gets them in the condition they are listed
in, and can be cheated by the fence. A hull a rival buys is gone from your
board, and one you buy is gone from theirs. Its buys are quiet: they write
nothing to your log or ledger and never move your standings.

A rival company with money to spare grows. Once its line is whole and fully
repaired, and its cash covers a better mek, its reserve and a margin, it
buys the better mek and sells its weakest, one a month. The upper tiers earn
an air lance: a "4 skull" or "5 skull" company buys fighters once its line
is full and it can afford them beside its reserve; the lower tiers buy none,
and keep any they already have. A company short of cash sells instead: when
its cash goes below zero and it is not out on a contract, it sells its
fighters and spare vehicles first, then the wrecks it was keeping, then its
cheapest line units, until its cash is back at zero, never below two lances.
A company that completes contracts without breaking one, holds its tier six
months and stays at strength with its reserve in hand rises a tier; one
forced to sell its line drops one. Its base stays as it was built. The log
records each rise and fall; its sales, upgrades and fighter buys are quiet.
Wrecks on a field you held but claimed nothing from are struck off. The
campaign log records each rival merc company's founding and its dissolution,
with the reason. Rival companies pay the same monthly bills you do (their
people, their hulls, their base) and fold the way you would, when even
selling everything and borrowing to the limit could not cover their debts;
a company that folds while hired walks out on its contract, as does one
held below half strength on its contract (below). Losing its meks
alone does not end a company. A company that has lost its hulls stays in the world, out of the fight, and buys
back toward strength with the money it has above its reserve. A damaged
company with parts within reach repairs itself back to strength; one whose
parts cannot reach it waits, and its sheet on the Merc companies report says
it is awaiting parts. A company that folds sells its
hulls the way you sell yours, for what they are worth as they stand, its
wrecks for scrap; the money stays with the folded company, and the hulls
leave the market rather than reaching any board. A company that folds is
replaced the same month.

Rival merc companies come in tiers, from "1-2 skull" outfits up to "5 skull"
ones — a company's own standing, not the difficulty of any one contract. Every
tier fields four lances of meks; higher tiers start with more money, and the
lower tiers stand in vehicles where they are short of meks. A company is not
ready to be hired until its four lances are all meks. New
companies that replace a folded one start at the bottom tier. A company's
sheet on the Merc companies report shows its tier and its repair state:
whole, repairing, or awaiting parts.

Rival companies take the attacking side's work in a war while it is still
being prepared: each house going to war hires one company that is ready, at
strength, at home and not already committed, never one of its foes' or the
defender's own house, the one that can get there soonest. A hired company
travels to the world and home again the way yours do, arrives when your
company would on the same route, and is paid by the same terms (an advance,
a signing bonus less its share of the freight, then the monthly net while it
is on station), all quietly: nothing reaches your ledger or news, and
nothing reaches your log unless it arrives or leaves against you (below). A company
that arrives too late is not hired. Once the defender learns a strike is
coming, the defending house hires one company of its own the same way —
one that can reach the world by the strike, of neither the attacker's house
nor one of its own foes; a company of the defender's own house may defend
it. And while the fighting runs, on the 1st of each month the side that is
losing (its share of the strength on the world, house forces and hired
companies together, below half) may hire one more company that can arrive
before the war is decided. Your own contracts never decide who is hired.
Its sheet on the Merc companies report shows where it is — on its way, on
the contract's world, or home — the contract it is on, and why it was
hired: the war's own cause, the defender holding its world, or a losing
side hiring against the other.

Fighting starts on the strike day, for everyone: a company that reaches the
world earlier, yours or a hired one, holds its position until the strike,
and the local garrison, warned since the defender learned of the strike,
meets everyone opposing it from that day.

A hired company on the world fights its own war there, on the schedule your
companies keep: the house force or the local garrison it was hired against,
or the companies the other side has on the world, in turn, just as you
would meet them — never your company. It fights with its own meks and
crews, under the rules of engagement its doctrine picks, without your
ammunition and parts worries, and takes its losses for real: a company
that keeps the field keeps its wrecks to rebuild, one that loses it loses
them for good, and its own techs patch what they can that night. You get no
report and no news of these fights. You see them in the company's sheet,
which shows it worn down and repairing, in the house forces it thins out,
and when a company is beaten below half strength and stays there past the
grace window, it is sent home like yours would be, and if you hold the
other side you are told it has left.

Who you fight on a contract is whoever the other side has on the world that
day. The companies the other side hired and that have arrived take turns,
one a battle, in the order they arrived, each fighting with its own meks and
crews and keeping its own damage; a company with nothing fit to field sits
its turn out. When none has arrived, or none can field anything, you meet
the house force or the local garrison, or the pirates on pirate work. A
company still on its way does not fight. Your battle orders, the contract on
the Contracts screen and the offer on the board each name the companies on
the other side that you know of: those on the world, and those on their way
with the day they are due once their hire is known. When a company arrives
on the world while you hold the other side of its war, the campaign log
says who arrived, for whom and why — why that company was hired; it does
not stop the clock. A company
that a rival on your contract names shows that rival and whether it is
hostile, active or allied beside it; nothing says which company the next
battle will meet, since that is settled on the day. After the battle, the
after-action report and its sheet name the company you fought, and the
rival that names it with how far its standing moved — a company you gave
the objective to without a fight included. A hired
company is held to the same half-strength rule as yours: below half the
strength it brought for two weeks, it is in breach and walks out on its
contract, paying back its share of the advance, and leaves the world. Its
side hires no one in its place. Against you, the campaign log says which
company left and why; it does not stop the clock. The war's
outcome counts the strength of every company on the world for each side on
the day it is decided, beside the house forces.

Every rival company has a home world in its own house's space (a Periphery
outfit's is a Periphery world), shown on the Merc companies report beside its
name. It buys only within 60 light-years of that home: boards, contract
worlds and black-market worlds further out are beyond its reach. A house's
factory surplus is the exception: any company can order it, and it is shipped
from the house capital, so a company far from that capital waits the travel
time before the hull reaches it. A hull still in transit is the company's,
but it cannot fight until it arrives: it does not count toward the four lances
a company needs to take the field against you, nor toward its strength in
battle.

## The Lab: construction editor (P3d)

The **Lab screen** (F8) shows the selected hull's per-location critical-slot
grid. Each location box lists its fixed occupants (cockpit, sensors, engine,
gyro, actuators, leg structure — derived from chassis construction facts, not
editable), then the mounted equipment in that location, then free slots. A `*`
in the hull title marks a variant — a hull whose loadout differs from the
catalogue baseline.

Interactions:

- **Move `j`/`k`** to scroll the LAYOUT pane row by row.
- **Tab / Shift-Tab** moves between location headers in physical order: HD, CT,
  RT, LT, RA, LA, RL, LL, then wraps. The selected-slot pane shows complete
  mount detail and its live condition; headers and separators show no slot.
- **Enter on a free slot** opens a location-scoped part picker: only parts
  that fit this location are listed. Selecting a part stages the install.
- **`-`** stages removing the mount under the cursor.
- **`+`** opens the full install picker (part first, then location), for
  cases where you want to browse all available parts first.
- **`m`** commits the staged plan as a bay job at the home HQ. The HQ
  screen (F7) shows bays, queue, and days left.
- **`c`** clears the staged plan.

A hull whose plan is committed leaves the Lab's queue; the HQ tech queue picks
it up on the next pass.

## Losing a lance

Hulls die in the field, and not every death is a depot job (Stage 12D).
A mek whose centre torso was cored comes home for a new assembly; one
whose engine was killed needs a new engine at TechManual prices; an
ammunition explosion guts the torsos too; some wrecks are scrap, worth
only what `strip` crates into the warehouse. The hangar prices each rebuild
against a new hull and says when it is not worth doing.

Losing the field is worse. Whoever holds it keeps the wrecks: without a
salvage lance, trucks or a DropShip on-world, a rout leaves hulls to the
enemy — gone — and their pilots may walk out or be taken, a ransom to pay
or a prisoner to trade. Enemy wrecks left on a lost field are not idle: a
rival company keeps its own, and a house force or pirate band recovers what
it can while the rest quietly surface as grey-market offers at trading hubs
across the Inner Sphere, days or weeks later. The enemy is a force of its own, posted with the
offer (the board says what the intel can read, `candidates` gives each
company's odds), and it does not shrink as your company wears down. A
company's **rules of engagement** decide how it takes a turning fight:
hold the ground for a better roll and heavier losses, or pull back early
and give up the field on a draw. A rival merc company you meet fights by its
doctrine the same way: an aggressive or honorable company holds its ground,
making your rolls harder and losing more of its line when it is beaten; a
cautious or opportunist one pulls back, making them easier and losing less;
an attritional one fights at standard; its employer's integrated command
makes it hold. Whether you hold the field stays your orders' call. The
after-action names the company's rules of engagement when they are not
standard, and each rolled phase the enemy's term. Vehicles fight on their crews' vehicle
gunnery and driving, not on MechWarrior skills. A company with nothing
fit to field concedes the engagement: a defeat, scored and reported like
any other, and its after-action report holds the turn until read. It
concedes even when the enemy has nothing to field either: a fight nobody
turned up for is never a win. A company with only its fighters fit still
takes the enemy's forfeit. A
mauled company can buy a local replacement off the contract world's board
with its local funds — the treasury still cannot teleport. Assault-class
structure needs a proper regional bay; the rest of the outfit's growth has
to catch up with its hulls.

## Reading a contract before you sign it

Every HQ posts its own board — work inside its ring and beachhead band —
and only the companies based there can take it. Each offer says why it
exists (the cause of the war or standing need behind it), which side it
serves, the day the employer wants you on the world and the day it closes;
the board shows each offer's cause under the cursor. Each offer is rated in
**skulls**, half a skull at a time, for the company that would go: three
skulls is an even, hard fight; fewer is easier; five is outmatched. The
rating is the battle model's own arithmetic — your company's power as it
stands today (machines, pilots, fatigue, supply, recon) against the
enemy's lances and skill as the comms of the HQ that posted the offer can
read them — so a blurry intel picture shows as a range ("2–3½ skulls"),
and it sits beside the tonnage ("640t, L7 M9, vs ~660–825t") and the odds
of winning a fight or losing the field. `candidates` rates every company in range side by side. The
enemy does not shrink when you do: a mauled company's skulls climb on the
active contract, and the checklist says so. Harder jobs pay more — the
employer prices the opposition. A new outfit starts with lights and
mediums, which its founding mek bay can rebuild; heavies wait for a bigger
bay.

Rival mercenary companies want the same work. When a side of a war starts
recruiting, its employer may take bids from them, quietly: on a day a few
weeks on, if a rival company can still reach the world in time, it signs on.
Until that day every offer of that side is yours to take. From it, the
first of your board's offers of that side the rival beats stays on the
board marked `filled`, and its brief says who took it, at what monthly pay
and why — a lower price, an earlier arrival, a better standing or a better
rating than yours; you can no longer accept or negotiate it. An offer the
rival beats on nothing stays open. The company that took it travels, arrives
and fights like any other hire, opposite you if you hold the other side.

## A worked month (mid-game)

Marik border, 3027. Two regional HQs: **Zenith** (home region, mature) and
**Anchorage** (young). Alpha Company is experienced; Bravo is still growing.

1. Market day: the player compares the offers inside each HQ's reach with the
   beachhead work beyond it. Pay, terms, opposition, travel and supply exposure
   come from the same rules the command will enforce.
2. Before assigning Bravo, the player reviews its readiness and field plan.
   Any charter, local-purchase or resupply cost shown is the current quote, not
   a promise baked into this example.
3. Later, Anchorage's warehouse approaches its limit. The upgrade screen shows
   cost, paperwork, construction and added staffing before the player commits;
   understaffing lowers effective facility levels until corrected.
4. An event arrives in the inbox with explicit choices and a deadline. It can
   wait, but the turn cannot silently discard a decision whose deadline has
   arrived.
5. Payday posts the actual salaries, maintenance, food, housing and freight to
   their treasuries. The ledger and P&L show whether each operation is carrying
   itself; the player decides whether a forward HQ is worth the continuing
   payroll and construction commitment.

Nobody piloted a mek. That's the game.

---

## Who rules the Inner Sphere (P5d.1a–P5d.1d)

Every world whose house hires mercenaries has a governor, and every great
power that hires has a leader seated on its capital; the Periphery's pirate
bucket has worlds and governors but no leader. Each carries two or three
motives (expansion, honor, revenge, …) and an ambition. In a 3025 start the
great houses' leaders, their heirs and family, and the notable rulers of the
realm are the setting's own figures under their own titles — the Archon on
Tharkad, the First Prince on New Avalon, the Duke of New Syrtis — and the
lesser Periphery powers and the great industrial worlds have their own
named rulers; every other world has a Governor of the realm. In the console
`who` lists the leaders, `who LC` a power's leader, then its heirs, family
and officials, then its governors, and `who skye` that world's governor. On
the Contracts screen (F4), `w` on an offer, an active contract or a closed
one shows who governs its world and who leads its employer and its enemy
(the pirates have no leader, and a world whose house does not hire has no
governor); `who <contract id>` in the console shows the same. They scheme
against one another (below).

They are also tied to one another. Every governor of a house with a leader
owes that leader fealty, with a loyalty from 1 to 100. Members of one
family are kin. Governors whose worlds lie within
two jumps (60 light-years) may be rivals (same house), allies (houses that do
not count each other as foes) or hold a grudge (houses that do). Leaders,
heirs, family and officials hold only family ties, and leaders their
governors' fealty. `who skye` and `who <contract
id>` list each personage's ties beneath it, and so does the F4 `w` sheet; a
leader's governors show as one "fealty of N governors" line. These ties are
fixed when the campaign starts; grudges, rivalries, alliances and a weak
loyalty all feed the schemes below.

## Wars between the powers (P5d.1e)

The great powers and their governors scheme against each other without you.
On the 1st of each month a few of them move: a ruler covets a hostile
neighbour's world, a house avenges a recent defeat, a governor strikes at a
rival or at the target of a grudge, a disloyal governor declares its world
free and its liege sends troops, a pirate world sends raiders to plunder.
Each war is prepared in secret, then the threatened side discovers it —
sooner if it keeps an intelligence chief, and always some days before the
blow lands, and its garrison stands to and its house hires a company if one
can arrive in time — then the strike force arrives from its nearest world
and the fighting starts, for every company on the world at once; a losing
side may hire another company on a 1st while the fighting runs; and some
weeks later the war is decided by the strength of the two forces and the
companies each side has on the world. The result changes the world fought over: a world that
falls loses security and its holder's grip, and one that holds is the
stronger for it, though either way the fighting strains it. In the
console, `conflicts` lists every war its defender has discovered, with the
two sides, how it stands, when it struck and when it ends, the positions it
has posted, the side you hold if any, and why it began; a war still in
preparation shows nowhere.

You hear of a war's discovery, its first blows and its outcome as news
only when it happens within 100 light-years of one of your HQs or
companies (P5d.1g). A company on a contract counts where the contract is,
even while it is still on its way there; one heading home counts at its
home HQ. Each piece of news is fixed on the day it breaks: moving an HQ
later never brings back what it missed. News within reach appears in the
log under `politics` and on the Desk's NEWSWIRE pane (Enter reads a whole
item), and the console's `news [n]` prints the newest. News never stops
time. Wars nobody of yours hears of still run their course and change their
worlds; `conflicts` still lists them.

While a war is fought, things happen to it every few weeks (P5d.1n.1):
reinforcements land, a garrison loses a lance, a lance changes sides. Each
moves the war's balance, and if you hold a position in it your contract
faces the forces as they now stand, with a line in the log saying why.
Within reach each is news like the rest; `conflicts` shows a war's latest
one at any distance.

Personages are not fixed for the whole campaign (P5d.1n.2). A governor
whose world is seized or claimed may be deposed, and a new governor of the
world's house takes the seat; the losing governor of a war between two
governors swears a grudge against the winner. On the 1st of each month a
couple of quieter happenings may follow — a grudge sworn, a marriage pact,
an alliance broken, a governor removed by their own liege — and within reach
each is news like the rest, about the people involved rather than a war.
Your own contracts change how a war's personages regard you: serve a side
to its end and its figure warms to you while the other side's cools; fail
a side and its figure cools. `who <world>` shows the ruling governor and
any deposed former governors, each with your standing and their history,
and `who <contract id>` and the Contracts screen's `w` sheet show the same
for the people behind a contract.

## Every contract comes from a war or a standing need (P5d.1f)

Every offer on every board is posted by a war or by a governor's standing
need, and says so. The side that attacks recruits from the day it commits —
assaults and raids, and guerrilla work where the scheme allows — and the
side attacked recruits relief, security and riot duty only once it
discovers the threat. Garrison and cadre work comes from each governor's
standing need to guard or train on its own world, posted afresh each month;
a garrison there faces no named threat yet, so it sees no fighting until a
threat emerges (below). A position wants your company on the world by the
day the blow is due, and it closes on the last day your company best placed to go
when it posted can still get there with a few days in hand: after that it
leaves the
board. You cannot take both sides of one war — while you hold a position on
one side, the other side's positions are refused. The opposition an offer
shows is the war's own: an attack meets the world's garrison, a defence
meets the strike force on its way.

## The threat that chooses to come (P5d.1m)

A garrison or cadre posting is quiet until somebody decides it is worth
attacking. On each 1st of the month, while one of your companies holds such a
world on station, a pirate lord within reach or a ruler with a grudge
against someone seated there may scheme against it: it is an ordinary war
on that world with its own secret preparation, a strike force that travels
from its staging world and mercenaries it hires on contract. Nothing is known until the
governor's people discover it: that day the advance stops (F4 Contracts),
and the log names who is coming, why and when the strike is expected. From
the strike your garrison faces the raiders' strike force and any company
they hired that is on the world, at garrison tempo; when the war is decided
your garrison is quiet again. The war's own defence positions may still be
taken by a garrison holder; its attackers' may not. Whoever wins, your
contract runs to its end.

## Persistent actors (P4i)

Some contracts introduce named NPCs — a sector liaison, an enemy commander, a
black-market contact — who persist in the outfit's records after the contract
ends. Each actor carries four relationship dimensions (trust, debt, respect,
hostility; −100…100) that shift with every operation outcome and finale result.
Encountering the same faction/archetype combination on a later contract surfaces
the stored relationship: a trusted ally from a previous garrison duty turns up
as a liaison again, their history intact. The Operations screen shows the
current actors for the active contract with a "(returning)" tag for recurrences
and what each remembers of you. On a garrison or security contract some of
them bring you **situations** (below).

## Situations on a garrison contract (P5c)

On garrison and security duty the monthly event deck gives way to
**situations**: on the 1st, the contract's own people bring you at most one
decision, and each comes up once per contract. The weekly happenings go on as
before.

- **The black-market contact** offers crates of munitions at a discount while
  the local official watches. Buy them (60,000 C off the books, a point of
  employer standing), turn the contact in (fatigue and a little spirit), or send
  them away (spirit).
- **The militia commander**, once the pressure rises, asks for instructors to
  drill the town militia. Drilling costs fatigue and 20,000 C; keeping the
  company on the line adds escalation and costs the town's support.
- **The contact comes back** at the open-conflict beat — but only if you bought
  their crates — selling the enemy's patrol routes, and yours. The inbox and the
  log say why they returned.

Every option names what it costs; none is free. Your answers stay with the
people and the world: the contact remembers the coin or the betrayal, an open
black market makes local supplies cheaper on that world and a shut one dearer,
and a drilled militia lets the garrison end as **Garrison Holds — the Town
Stands With It**, a better finale than the plain hold. Play the same contract
twice with opposite answers and you see different situations, different local
prices and a different ending. The Contracts screen and the Operations panel
list every situation the contract raised and how you answered; an unanswered
one takes its cautious default at the deadline.

## Persistent rivals (P4i)

Some arcs introduce a named mercenary company that the outfit will encounter
repeatedly over the course of a contract. Each rival carries a single standing
dimension (−100…100). Standing starts at 0, then shifts each time a relevant
operation resolves: +6 decisive, +3 success, 0 partial, −3 setback, −6 failure;
the contract finale applies a larger swing (+10 held / −12 collapse). Each
battle you fight against the company a rival names moves it on the same
scale by the battle's result: +6 decisive victory, +3 victory, 0 draw, −3
defeat (an objective given up included), −6 rout. A rival
with standing ≤ −40 is **hostile**; ≥ +40 is **allied**; between is **active**.

When a new contract is accepted, any rival whose archetype key and faction key
match a rival from a closed contract carries its standing forward (the
**recurring** flag). The Operations screen shows the current rivals with their
doctrine, status, standing, faction, and recurring tag. A merc company's
doctrine also sets the rules of engagement its line fights under when you
meet it. No player decisions in
this increment — rivals are read-only display, groundwork for future narrative
and negotiation hooks. An enemy-side rival names one of the merc companies on
the world against you when you accept, if any is there (the first rival the
first to arrive, and so on), and its row shows whether that company is under
strength; it never decides who you fight, but when you do fight that
company, it is the rival you met.

## Officer arcs (P4i)

When an arc contract is accepted, a compact **officer arc** is created for the
deployed company's commander and each combat-lance leader. An arc rides on the
existing payroll `Person` — it never creates, converts, or modifies a person.
Each arc carries a single task-performance standing (−100…100). Performance
starts at 0, then shifts each time a relevant operation resolves: +6 decisive,
+3 success, 0 partial, −3 setback, −6 failure; the contract finale applies a
larger swing (+10 held / −12 collapse). A performance standing ≤ −40 is
**failing**; ≥ +40 is **distinguished**; between is **steady**.

When a new contract is accepted, any officer whose person id already has a
closed arc carries its performance forward (the **recurring** flag). The
Operations screen shows current officers with their seat, rank, performance
score, band, and recurring tag. Officers never alter loyalty, rank, retention,
or any other `Person` field in this increment — officer arcs are read-only
display, groundwork for future proposals and personnel hooks (ROADMAP P4h.6).

Operation arcs now cover garrison/security, relief, raid/guerrilla, extraction,
and planetary-assault contract families, so every major deployment type draws a
narrative arc with ordered beats and two possible endings.

Each family offers several operation variants rather than one scripted beat, so
repeat deployments of the same type play differently. The Contracts screen's
read-only operation report answers "what changed because of this operation?":
it lists every decided operation with its intent, tempo, outcome,
command-capacity spent and the campaign-state consequences its resolution
applied.
