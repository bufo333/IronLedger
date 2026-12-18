# TUI architecture

Companion to `docs/tui-mockup.html` (rendered mockups of every screen).
The terminal client is a **view over the existing command/query boundary**
— it issues the same `commands.Command` values the CLI does and reads state
through query functions; it never mutates `GameState` directly.

## The lobby

The client starts in a lobby, outside any campaign. It is the only place
that talks to the campaign registry directly (`persist/store.zig`):

| Screen | Panes | Keys → effect |
|---|---|---|
| Welcome | Players · Campaigns (emblem mark + outfit + commander + day) · Emblem of the selected campaign · Snapshot | `Enter` load · `n` new campaign · `d` delete campaign (typed-name confirm) · `p` new player · `D` delete player · `q` quit |
| New campaign 1 · Commander | Form (name, faction of origin, profession, start year) · What this means | Values are collected for generation |
| New campaign 2 · Outfit & emblem | Outfit name + company name fields · 5-column catalog logo thumbnail grid (scrolling) | `Enter` generates the fresh campaign and first company |
| New campaign 3 · Company & back office | Starting company (reroll = new seed) · Back office headcount per admin role with payroll and effect | `r` regenerates; `+`/`-` execute `set_office_staff` immediately |
| New campaign 4 · Review | The generated campaign, with the emblem | `Enter` saves and opens the Desk on day 0 |

Inside a campaign, `q` opens **Return to welcome?** (save and return · return
without saving · stay). Saving writes under the current player.

**Players.** The registry has a `player` table (`id, name, created_seq`) and
`campaign.player_id`; `listCampaignsOf` takes a player filter, and
`deletePlayer` cascades to that player's campaigns.

**Emblems.** Emblems are stored on company forces. The wizard sets the first
generated company's emblem; the in-campaign outfit action applies a replacement
to every company. The wizard shows a 5-column grid of PNG thumbnails from the
catalog:

- PNG files from the first asset root's `logos/` directory (installed as
  `share/iron-ledger/logos/`, built from `data/logos/` at build time).
  The grid frame is drawn before any thumbnail is decoded; the run loop then
  decodes the visible cells one per input poll, so keys stay responsive while
  the pictures fill in.
  Selecting a catalog logo auto-fills the outfit name (title-cased from the
  filename stem); manually editing the outfit name freezes this auto-fill.
  The chosen catalog key is reserved from rival merc companies for the
  campaign's life. The decoder accepts 8-bit
  greyscale/RGB/RGBA/palette non-interlaced PNGs; JPEG is out of scope.
  Validation bounds (rule 64): IHDR must be the first chunk; CRC is
  verified on every chunk; images wider than 2048×2048 pixels are refused;
  the inflate output must be exactly `(stride + 1) × height` bytes; colour
  types 4 (grey+alpha) and 6 (RGBA) are alpha-composited against an opaque
  black background before storage; the stored blob must not exceed
  `max_emblem_bytes` (2048 × 2048 bytes, checked on load in `store.zig`).

The in-campaign emblem studio supplies the cell editor. The decoded picture is
stored with the campaign and
**displayed by the best method the terminal supports**, probed once at
startup (`tui/emblem.zig`):

1. **Graphics protocol** — kitty protocol (kitty, Ghostty, WezTerm, Konsole;
   probe with an `APC G …` query and a short response wait) or iTerm2
   inline images (`OSC 1337 File=`, gated on `TERM_PROGRAM=iTerm.app`). The
   PNG bytes are transmitted once and placed over a cell rectangle; the
   cells underneath are kept blank in the buffer so redraws don't erase it.
2. **Half-block colour** — every cell is `▀` with a foreground (top pixel)
   and background (bottom pixel) colour: two pixels per cell, so an 18×9
   pane is an 18×18 image and the wizard preview at 38×19 is 38×38.
   Truecolour SGR (`38;2;r;g;b`) where `COLORTERM=truecolor`, else the
   nearest of the 256-colour cube (Terminal.app). `docs/ascii_logo.py
   pixels()` is the reference sampler and produced the mockups.
3. **ASCII ramp** — luminance to ` .:-=+*#%@`, auto-levelled, only when the
   terminal reports no colour. Recognisable as a shape, not as the crest.

Placement is the same in all three: 24×12 on the Welcome, 18×9 on the Desk
and the wizard review, a 6×3 mark in the top-right corner of every in-game
frame, and 38×19 in the emblem studio preview.

## The frame

One persistent frame, three fixed rows plus the screen body:

```
tab bar        F1 Desk  F2 Map  F3 Forces  F4 Contracts  F5 Ledger  F6 Supply  F7 HQ  F8 Lab   <outfit>  ▒▒ emblem
status strip   <date> day N · outfit <funds> · rep · inbox N · checklist N · urgent N                   ▒▒ (8×3)
screen body    2–4 panes; the focused pane has the bright border
command line   `:` prompt (opens on `:`), hints on the right
```

- **Tabs** are screens; **panes** are the composable windows inside a
  screen. Tab / Shift-Tab cycles pane focus except on F8, where it cycles
  the Lab's physical location headers; each pane owns a cursor.
- **Modals** (end-turn checklist, decision, confirmations, order/transfer
  forms) draw over the current screen and take all input until closed.
  The **after-action sheet** (Desk `b`, then Enter) is the one that carves
  its own layout: the fight, the field, the spoils and the trucks in four
  panes, falling back to the wrapped AAR text below
  `layout.modal.after_action_stack_cols`. A conceded engagement's sheet
  says the objective was given up with nothing to field. When the
  engagement met a merc company, the title and the fight pane name it,
  its rules of engagement when its line fought under other than standard
  (", ROE hold"), and the rival on the contract that names it, with that
  rival's standing change, as plain text; each rolled phase line in the
  fight pane shows the enemy ROE term when it carries one
  (", enemy ROE -1").
- **Size.** The client measures the terminal at startup and on SIGWINCH
  and lays every screen out from the width and height it has: panes split
  the body by ratio, side panes drop below 120 columns (`narrow()`), the
  Desk emblem needs 160, and every table sizes its columns to content and
  scrolls sideways when the pane is narrower. On a short Desk the log and
  the newswire keep at least one row each: the checklist band gives up
  rows, down to `layout.desk_top_min_rows`, and the companies table shows
  only the rows left, its title counting them ("COMPANIES · 5 of 12").
  Every Desk pane is drawn at 80 × 24. Below 80 × 24
  the client shows what it needs instead of fragments. There are no fixed
  tiers; a bigger terminal simply shows more rows and wider panes.
  `docs/tui-mockup.html` shows the layout at 200 × 50.

## Keyboard model

Keys map to actions through binding tables (`src/tui/keys.zig`): one
table for the keys every screen shares, one per screen. The screen's
handler switches on the action, so a key works only if it is listed, and
the footer, pane titles, help modal and the reference under **Keys** below
are all generated from the same tables. The help overlay (`?`) shows only
the context-relevant keys: in-game it shows the shared global keys plus the
focused screen's keys only; the lobby shows the welcome-screen keys; the new
campaign wizard shows the current step's keys. Screen keys are shortcuts for
commands the command line can also run. Help scrolls with the list-navigation
keys and closes with `Esc` or `?`; blank rows separate binding groups and the
global and focused-screen sections.

The command line and the REPL share one parser, `src/sim/cli.zig`
(`game.cli.parseCommand`, `verbs`, `usage`, `errorText`): simulation command
verbs (`accept`, `order`, `transfer`, `assign`, `refit`, `found`, `link`,
`raise`, `sellstock`, `roe`, `role`, `rush`, `confirm`, …) work in both,
with tab completion over verbs and entity ids here. Frontend-only verbs
(`day`, `save`, `quit`, `help`, `settings`, `emblem`, `manning`,
`readiness`, `summary`, `music`) stay in `app.zig`; the REPL's
`briefing <contract id>` prints what the battle-orders box shows. Results
land in the Desk log pane.

Parsing is strict, for the client's own verbs too (`day`, `save`,
`manning`, …: `cli.parseClientVerb`; `:day junk` moves no time). Every
word must be used: anything left over after a
complete command is refused, and a verb that takes a name (`raise`,
`rename`, …) takes the rest of the line as that name. A choice word
outside its list (`xfer`, `office`, `promote`, `cycledifficulty`) is
refused, never read as the default; bare `autoadmit` toggles, and
`autoadmit on|off` sets it. A parse error shows the verb's usage line.

A command the sim refuses shows as `refused: <sentence>` in the status
line (the REPL prints the same line), the sentence coming from
`cli.errorText`, which words every command and parse error and says "an
unexpected failure" for anything else; no error name reaches the screen.
A screen may word an expected refusal its own way (the part a repair
lacks, the role nobody fills) through `execResultWith`. Screen keys do
not pre-check what the command decides: the Forces `+` asks for the new
company's name, aims at an HQ with a free combat-company slot (else the
selected one), and `raise_company` refuses after the name when there is
no room.

## Screens

| Tab | Screen | Panes |
|---|---|---|
| F1 | Desk | Emblem · Checklist · Inbox · Companies · Log · Newswire (the newest news items heard within reach; Enter reads one) · HQs · Reports (Campaign summary · Readiness · Battles · Merc companies leaderboard — Enter drills into a per-company detail sheet) |
| F2 | Map | Star map · World |
| F3 | Forces | TO&E tree · Hull/Person detail · Unassigned pool · Artillery panel (last `]` view) |
| F4 | Contracts | Board (each offer's close day or `filled`, on-station day and side; under it the selected offer's cause, side, on-station and close days, and a filled offer's company, pay and cause) · Active · History (closed contracts: outcome, world, days served, VP, pay received) · Contract log · `w` who's who (the contract's world governor and its deposed former rulers, employer and enemy leaders, each with standing, relations and history) |
| F5 | Ledger | Treasuries · P&L · Ledger |
| F6 | Supply | Sites · Demand · Order form · Shop |
| F7 | HQ | Facilities/projects · Bays · Back office · Hiring hall |
| F8 | Lab | Budget/plan (wide) · Spatial mech diagram: 8 per-location crit boxes (HD / CT / LT / RT / LA / RA / LL / RL) · Selected-slot detail |
| F9 | People | Personnel (pinned header, role filter) · Person-detail modal (Enter or `r` opens it: file, skills, status, assignment and eligible actions) · Open seats |
| F10 | Market | Boards (an HQ board ends with that HQ's monthly artillery offer) · Order catalog · Demand · Keep stocked |

## Keys

Every key the client answers, from the binding tables that dispatch them
(`src/tui/keys.zig`, each screen's `bindings`). The footer, the pane
titles and the help modal come from the same tables. The help overlay
filters to the active context (see the Keys description above).

<!-- keys: generated from the binding tables by `game --keys-markdown`; a test compares this block -->

### Every screen

| Key | Does |
|---|---|
| `F1-F10 / 1-0` | switch screens: Desk, Map, Forces, Contracts, Ledger, Supply, HQ, Lab, People, Market |
| `F12` | settings |
| `Tab` | next pane (F8: next location; Shift-Tab: previous) |
| `j/k ↑/↓` | move the cursor (PgUp/PgDn ten rows) |
| `← →` | scroll a wide table's columns (◀ 2 · 3 ▶ = hidden); pan the star map |
| `:` | the command line: every CLI verb works (day, transfer, order, accept, …) |
| `n` | advance to the next stop |
| `.` | end the turn (the checklist opens first) |
| `N` | end 7 turns (the checklist opens first) |
| `M` | music on/off |
| `?` | help |
| `q` | back to the welcome screen (save / discard / stay) |

### F1 Desk

| Key | Pane | Does |
|---|---|---|
| `Enter` | checklist | go where the warning points (a contact warning opens its battle orders, a due engagement its battle screen) |
| `Enter` | inbox | open the decision under the cursor |
| `Enter` | log | read the whole log entry under the cursor |
| `Enter` | reports | open the selected report (read-only; Esc closes) |
| `Enter` | newswire | read the whole news item under the cursor |
| `b` | any | the engagements still on record: pick one to read |
| `e` | any | choose the outfit's emblem |

### F2 Map

| Key | Pane | Does |
|---|---|---|
| `h l` | any | pan the map west / east (j k and the arrows pan too) |
| `+ -` | any | zoom in / out (names show at zoom ×2) |
| `c` | any | colour the map by faction, industry, standing or activity |
| `w` | any | move to the next world where a company is on contract |
| `H` | any | move to the next HQ |
| `f` | any | found an HQ on the world under the cursor (fills the command line) |
| `o` | any | open the contract board |

### F3 Forces

| Key | Pane | Does |
|---|---|---|
| `[ ]` | any | previous / next TO&E view: all forces, each company, unassigned hulls, the hangar, artillery |
| `r` | any | cycle the side pane: readiness, manning, damage |
| `Enter` | TO&E | assign people to the hull under the cursor (narrow: its detail); artillery: seat crew (narrow: its detail) |
| `a` | any | seat a pilot, crew or tech on the hull under the cursor; artillery: seat crew |
| `u` | any | clear a seat or the tech on the hull under the cursor; artillery: clear a seat or the mechanic |
| `l` | any | move the hull under the cursor into a lance |
| `x` | any | send the hull under the cursor to another company; artillery: send the carrier to a company |
| `c` | any | hire from the halls to fill the company's manning table; artillery: its company's |
| `A` | any | auto-assign the company's people to its hulls; artillery: its company's |
| `t / T` | any | train one person (the command line); T enrolls the whole company |
| `o` | any | cycle a lance's role, or a company's rules of engagement |
| `d` | any | queue the hull under the cursor for depot repair; artillery: as v |
| `R` | any | on a hull: order spares for its broken gear; on a company: recall it home |
| `m` | any | mothball or reactivate the hull under the cursor |
| `w` | any | raise an air wing for the company under the cursor |
| `+` | any | raise a new combat company |
| `$` | any | sell the hull under the cursor; artillery: as p |
| `X` | any | disband the company under the cursor |
| `b` | any | fabricate the structural parts the company's home HQ lacks |
| `h` | any | open the hull's lifecycle: combat history, maintenance log and ownership chain (artillery too) |
| `e` | any | pooled: pick a company to attach to at home or send to in the field; attached: detach at home (artillery panel) |
| `f` | any | pick crew for an empty artillery seat (artillery panel) |
| `g` | any | pick the artillery mechanic (artillery panel) |
| `i` | any | reload artillery magazines (artillery panel) |
| `v` | any | queue an artillery depot repair (artillery panel) |
| `s` | any | freight a pooled carrier to another HQ (artillery panel) |
| `p` | any | sell the artillery carrier (artillery panel) |

### F4 Contracts

| Key | Pane | Does |
|---|---|---|
| `[ ]` | any | previous / next HQ's board |
| `Enter` | board | accept the offer under the cursor (you pick the company) |
| `b` | board | negotiate the offer under the cursor (one round per offer) |
| `Enter` | active | the active contract's whole log, full screen |
| `c` | active | close out the contract under the cursor |
| `R` | active | recall the company (under contract: a breach, confirmed first) |
| `Enter` | history | the closed contract's whole log, full screen |
| `g` | active | open the arc operations board for the active contract (Enter opens the intent picker, then commits; r sets tempo posture; i opens intervention picker for committed combat ops; x declines); G opens the read-only operation report |
| `t` | active | assign lance tasks for the committed combat operation (P4e) |
| `G` | active | open the operation report for the active contract (history, decision costs, what each operation changed; read-only) |
| `w` | any | who's who for the contract under the cursor: its world's governor, its employer's and its enemy's leaders |

### F5 Ledger

| Key | Pane | Does |
|---|---|---|
| `Enter` | any | open the command line with a transfer from the outfit treasury started |
| `L` | any | take a loan (simple interest) |
| `R` | any | repay the oldest loan |
| `t` | any | send cash from the outfit to the HQ or company row selected |
| `T` | any | pull cash back from the selected HQ or company to the outfit |
| `p` | any | set the selected row's cash top-up policy (floor and monthly cap) |
| `x` | any | clear the selected row's standing cash or resupply policy |

### F6 Supply

| Key | Pane | Does |
|---|---|---|
| `o` | any | order a part delivered to the site under the cursor |
| `s` | any | ship parts from the home shelf (to the company under the cursor) |
| `R` | any | return a company's stock over its field plan to the home HQ |
| `H` | any | send every structural component in a company's field stores home |
| `K` | any | keep a part stocked at the HQ under the cursor |
| `t` | any | send outfit cash to the company or HQ under the cursor |
| `T` | any | transfer the site's cash back to the outfit |
| `p` | any | keep a company or HQ topped up from the outfit treasury |
| `P` | any | set a company's automatic resupply policy |
| `$` | any | sell stock |

### F7 HQ

| Key | Pane | Does |
|---|---|---|
| `[ ]` | any | previous / next HQ |
| `u` | any | upgrade the facility under the cursor (elsewhere: pick one) |
| `T` | any | raise a field HQ to regional |
| `S` | any | staff the back office to requirement |
| `h` | any | hiring hall |
| `f` | any | hall filter forward (F: back) |
| `Enter` | hiring hall | hire the candidate under the cursor |
| `b` | any | fabricate a component at this HQ's bay |
| `$` | any | sell HQ |

### F8 Lab

| Key | Pane | Does |
|---|---|---|
| `[ ]` | any | previous / next mek in the hangar |
| `+` | any | stage installing a part (location picker) |
| `-` | any | stage removing the mount under the cursor |
| `c` | any | clear the staged refit plan |
| `m` | any | commit the plan as a bay job at the home HQ |
| `Enter` | any | on a free slot: open location-scoped part picker; on a loaded slot: stage remove |
| `R` | any | order a replacement for the damaged or destroyed mount under the cursor |
| `D` | any | queue the hull for depot repair |
| `> <` | any | jump to next / previous location box |

### F9 People

| Key | Pane | Does |
|---|---|---|
| `/ ,` | any | next / previous roster filter |
| `a` | any | assign the person under the cursor to an open seat |
| `x` | any | transfer to another company |
| `P` | any | post to an HQ |
| `t` | any | train the person's primary skill |
| `L` | any | send on leave for some days |
| `T` | any | set medical triage priority (higher heals first) |
| `m` | any | admit to the medbay |
| `r` | any | open the person's detail — file, skills and the actions you can take |
| `D` | any | dismiss the person (asks first) |

### F10 Market

| Key | Pane | Does |
|---|---|---|
| `[ ]` | any | previous / next HQ or deployed-company market board |
| `/ ,` | any | next / previous market filter |
| `Enter` | board | buy the board listing or artillery offer under the cursor |
| `Enter` | catalog | order the catalogue part under the cursor |
| `Enter` | demand | order (or fabricate) what a damaged slot is short |
| `Enter` | keep stocked | edit the keep-stocked line under the cursor |
| `b` | catalog | fabricate the structural component under the cursor at this HQ's bay |
| `K` | catalog | keep the catalogue part under the cursor stocked at this HQ |
| `x` | keep stocked | remove the keep-stocked line under the cursor |

### Welcome

| Key | Does |
|---|---|
| `Tab` | players / campaigns |
| `j/k` | choose |
| `Enter` | campaigns |
| `Enter` | continue |
| `n` | new campaign |
| `d` | delete campaign |
| `p` | new player |
| `D` | delete player |
| `s` | settings |
| `M` | music on/off |
| `?` | help |
| `q` | quit |

### New campaign · commander

| Key | Does |
|---|---|
| `Tab` | next field |
| `j/k` | choose |
| `type` | type the name |
| `Backspace` | erase |
| `Enter` | next step |
| `Esc` | back to welcome |

### New campaign · outfit and emblem

| Key | Does |
|---|---|
| `Tab` | next field |
| `h/j/k/l` | logo |
| `type` | type the outfit's name |
| `type` | type the company's name |
| `Backspace` | erase |
| `Enter` | next step |
| `Esc` | back |

### New campaign · company and back office

| Key | Does |
|---|---|
| `r` | reroll (new seed) |
| `Tab` | company / back office |
| `j/k` | row |
| `-/+` | adjust headcount |
| `Enter` | next step |
| `Esc` | back |

### New campaign · review

| Key | Does |
|---|---|
| `Enter` | begin campaign |
| `1-3` | back to a step |
| `Esc` | discard |

### Lists (pick a company, a part, a seat, …)

| Key | Does |
|---|---|
| `j/k ↑/↓` | row |
| `PgUp/PgDn` | page |
| `Home` | top |
| `End` | end |
| `←/→` | columns |
| `Enter` | choose |
| `Esc` | cancel / close |

### Sheets (hull, summary, …)

| Key | Does |
|---|---|
| `←/→` | columns |
| `Esc` | close |
| `type` | any other key closes |

### Help

| Key | Does |
|---|---|
| `j/k ↑/↓` | row |
| `PgUp/PgDn` | page |
| `Home` | top |
| `End` | end |
| `Esc` | cancel / close |
| `?` | close |

### Raise a company · hulls

| Key | Does |
|---|---|
| `[ ]` | lance |
| `b` | take the hull under the cursor (Enter does the same) |
| `p` | pass on a board listing |
| `n` | support train |

### Raise a company · support train

| Key | Does |
|---|---|
| `b` | buy a support hull (Enter does the same) |
| `n` | crews |

### Raise a company · crews

| Key | Does |
|---|---|
| `a` | crew from the halls |

### Soundtrack

| Key | Does |
|---|---|
| `m` | music on/off |
| `< >` | previous / next track |
| `+ -` | louder / quieter |
| `q` | close |

### Decision

| Key | Does |
|---|---|
| `1-9` | choose |

### Battle

| Key | Does |
|---|---|
| `e` | fight the contact phase |
| `p` | fight the decisive phase |
| `w` | give up the field: after contact only the hits so far land; after a lost decisive phase the wrecks take their usual recovery rolls |
| `u` | after a held field: run the enemy down, at the risk of hits |
| `c` | after a held field: end the battle as it stands |
| `v` | after a lost field: cover the recovery of the wrecks, at the risk of hits |
| `r` | at the contact pause: step the ROE for the next phase (standard → cautious → hold) |
| `R` | at the contact pause: send the reserve lance in — a better decisive roll, without its steadying on a lost fight |
| `i` | at the contact pause: step the cursor through the interventions (Enter calls the highlighted one for its command capacity) |

### Contract log

| Key | Does |
|---|---|
| `g` | start |
| `G` | end |
| `q` | close |

### Stop screen (after `n`)

| Key | Does |
|---|---|
| `Enter` | open that screen |
| `g` | start |
| `G` | end |

### After-action report

| Key | Does |
|---|---|
| `←/→` | columns |
| `Esc` | read |

### Emblem editor

| Key | Does |
|---|---|
| `arrows` | move |
| `Backspace` | erase |
| `u` | undo |
| `type` | paint the cell with the character typed |
| `Enter` | save as the outfit's crest |
| `Esc` | cancel |

### Number form

| Key | Does |
|---|---|
| `Tab j/k` | field |
| `+ -` | step |
| `0-9` | type |
| `Backspace` | erase |
| `Enter` | finish |
| `Esc` | cancel |

### Battle orders and settings

| Key | Does |
|---|---|
| `j/k` | row |
| `← →` | change |
| `Enter` | act |
| `Esc` | close |

### Settings shortcuts

| Key | Does |
|---|---|
| `m` | music |
| `+ -` | volume |
| `< >` | track |
| `t` | soundtracks |
| `c` | theme |
| `d` | difficulty |
| `a` | auto-admit |

### End turn

| Key | Does |
|---|---|
| `y` | end the turn anyway (the days asked for) |
| `n` | advance to the next stop instead |
| `N` | end 7 turns |
| `1-9` | go to that warning |
| `Esc` | not yet |

### Leave the campaign

| Key | Does |
|---|---|
| `s` | save and return |
| `r` | return without saving |
| `Esc` | stay in the campaign |

### Game over

| Key | Does |
|---|---|
| `Enter` | return to the welcome screen |
| `r` | retry the save |

### Confirm (fire, sell, disband, recall)

| Key | Does |
|---|---|
| `y` | confirm |
| `s` | the second choice |
| `Esc` | keep |

### Text prompts and the command line

| Key | Does |
|---|---|
| `type` | type |
| `Backspace` | erase |
| `Tab` | complete a verb or an id (the command line) |
| `Enter` | confirm |
| `Esc` | cancel |

<!-- /keys -->

#### Artillery panel (F3 Forces)

The last Forces view (`[` from all forces). Every view switch opens the new
view on its first row with its list focused, so a pane focused in the old
view never leaves the carrier list without a cursor. The list shows each carrier with
its placement — `HQ pool`, `attached`, `in transit → HQ`, `shipping → company
(eta dN)` or `diverted → HQ (eta dN)` — crew, mechanic, magazines and
readiness; the side pane (narrow: Enter's detail modal) shows each seat and
the mechanic with their travel state (`travelling until dN`, `cannot travel
(reason)`, `unavailable`) and one `next:` line: a pooled carrier is attached at
home or sent to a company in the field; a shipping one attaches on arrival; a
diverted one returns to the HQ pool.

Every Forces key acts on the carrier under the cursor or says why it does
not. Enter (wide), `a` and `f` open the crew picker: one row per empty seat
and vehicle crew member, eligible people first, the rest dimmed with the seat
owner's reason. `g` opens the mechanic picker, `u` the clear picker (each
occupied seat, then the mechanic, dimmed while the carrier is on field freight
or its return leg). `x` — and `e` on a pooled carrier — opens
the send picker: every combat company, `attach now` for one home at the
carrier's HQ or `ship: N days, cost` for one in the field, at the field-freight
quote, dimmed with the reason when refused. `e` on an attached carrier
detaches it at home. `s`, `i` and `p`/`$` fill the command line (`shiparty N
hq:`, `reloadarty N`, `sellarty N`); `v`/`d` queue depot repair; `h` opens the
carrier's lifecycle record; `A` and `c` act on an attached carrier's company;
`+` raises a company. Keys that act only on TO&E rows (`r l t T o R m w b X`)
say so and list the panel's keys; on a TO&E view the artillery keys point to
the panel. Enter on a dimmed picker row still sends its command and shows the
canonical refusal.

#### Operations board (P4c)

Opened with `g` in the active pane when the contract has an arc.
Shows the arc's current beat briefing and all instantiated operations.
Each row includes the current tempo posture (`tempo:advance/recon/prepare/delay`) and
an intelligence confidence on a 0–10 scale when non-zero (`intel:N/10`).

The briefing line shows the current beat name followed by the escalation clock and
collapse threshold (`esc:N/T` when a collapse finale is defined; `esc:N` otherwise).

Below it, read-only: one line per attached actor (relationship dimensions, the
last cause, what the actor remembers of the company in amber, and a
`(returning)` tag), rivals and officers; the world line, its flags last
(`· black market open`); and one `situation` line per situation the contract
raised (the day, who brought what, and the answer or `awaiting answer`). A
pending situation is answered from the Desk inbox like any decision.

| Key | Does |
|---|---|
| `↑ ↓` | move cursor |
| `Enter` | commit the highlighted operation (combat: queues the next engagement; non-combat: resolves after `expected_days`) |
| `r` | open the tempo picker for the highlighted operation (P4f) |
| `i` | open the intervention picker for a committed combat operation (P4g) |
| `x` | decline the highlighted operation (raises the escalation clock by the operation's `decline_note` pressure) |
| `w` | operationally withdraw the highlighted operation (available or committed; adds escalation pressure, applies score penalty) (P4h) |
| `e` | exploit a resolved successful combat operation (launches follow-ups, adds escalation pressure) (P4h) |
| `o` | consolidate a resolved operation (relieves escalation pressure) (P4h) |
| `Esc` | close without acting |

#### Intervention picker (P4g)

Opened with `i` from the operations board when the highlighted operation is committed and combat.
Shows remaining command capacity and the interventions that pass their gate and whose cost fits available capacity.

The header shows `command capacity: current / cap (reserved: N)`.

| Key | Does |
|---|---|
| `↑ ↓` | move cursor |
| `Enter` | apply the highlighted intervention (spends capacity) |
| `Esc` | cancel |

The four interventions and their cost:

| Intervention | Cost | Gate | Effect |
|---|---|---|---|
| `emergency_recon` | 1 | scouting lance with an operational unit, or comms ≥ 1 | +2 surprise reduction |
| `reinforce` | 2 | an operational lance without main_effort task | +2 prepared-roll bonus |
| `air_cover` | 1 | operational, piloted aerospace fighter | +1 prepared-roll bonus |
| `field_repair` | 1 | assigned operational tech person | +2 prepared-roll bonus |

#### Tempo picker (P4f)

Opened with `r` from the operations board.
Lists the legal tempo postures for the operation type: all four for combat operations
(`advance`, `recon`, `prepare`, `delay`); `advance` and `delay` only for non-combat.

- **advance** — standard; no modifier
- **recon** — +2 surprise reduction; delays the next battle 7 days; raises the escalation clock +3
- **prepare** — +2 prepared-roll bonus; delays the next battle 7 days; raises the escalation clock +3
- **delay** — delays next battle 14 days (non-combat: resolved 14 days later); raises the escalation clock +6

| Key | Does |
|---|---|
| `↑ ↓` | move cursor |
| `Enter` | set the tempo posture |
| `Esc` | cancel |

#### Operation report (P4i.3)

Opened with `G` in the active pane for an arc contract. Read-only: `↑ ↓`
scroll, `Esc` closes.

The header shows the current beat briefing with the escalation clock
(`esc:N/T` when a collapse finale is defined, `esc:N` otherwise), then
`capacity available/cap (reserved N)  score S · VP V`, then the one-line
world summary when present.

One entry per decided or terminal operation (resolved, aftermath, declined or
withdrawn):

- a heading line — name, `combat`/`non-combat`, state, outcome band and an
  `ok`/`miss` tag (success given the operation's intent), `intent:`, `tempo:`
  and the clock delta `Δclk:N`;
- a cost line — `cost: cap N (interventions) · delay Nd`, ending
  `· reserve committed` when its battle's reserve was committed; the
  interventions and capacity include those called at the battle's contact
  pause;
- for a resolved non-combat operation, a consequence line with the world-state,
  relationship, rival-standing and officer deltas its resolution applied and
  the counts of actors, rivals and officers affected.

With no decided operations the body reads `no decided operations yet`.

Money keys: Ledger `L` → `take_loan`, `R` → `repay_loan`; Forces `$` →
`sell_unit`, `X` → `disband_company`; HQ `$` → `sell_hq`. Turn rules the
client surfaces: urgent checklist items (untreated wounded, hungry or dry
companies, overdrawn treasuries, understaffed HQs, a contract running
combat-ineffective, decisions near deadline) are marked red but advisory —
the turn ends anyway; an **unread after-action** refuses with
`ReportUnread` and a multi-day advance stops on the day the battle lands,
dropping the player into its sheet; it also stops once on the day an
engagement's contact window opens, dropping the player into its battle
orders, and the next advance goes ahead; `advance` refuses with
`Insolvent` until a loan or sale covers it. An advance on which the outfit
folds stops with the game over modal, campaign saved as it ended, and
`Bankrupt` refuses every advance after that.

Modals: **End turn** (the checklist rows that prompt, with jump targets;
opens for `.` (one day) and `N` (seven days) advances while a row prompts,
and `:day n force` skips it; `y` ends the days asked for, `n` advances to
the next stop instead; Desk notes such as a hull waiting on a pilot in the
medbay or restless crew stay on the Desk) ·
**Stop screen** (after `n` or `:next [cap]`: the stop's sentence from
`cli.advanceStopText`, the quiet sentence from `queries.quietOutlook` when
no contract runs and nothing is building, and every log row the advance
produced (`queries.logSpan`), oldest first, in front of the screen the stop
is about — the tab where it is acted on (F4 Contracts for new positions
posted between contracts and for a threat discovered against a world a
contract garrisons), or the after-action, battle
decision, battle screen or battle orders it waits on, which Enter or Esc
then opens; an outfit that folds goes to the saved GAME OVER instead) ·
**Decision** (options with effects, default marked; a line too long for
the modal wraps under its own indent, and an option's label, effects and
what it leaves behind each start a line hung under its `[n]`; a decision
taller than the modal scrolls with the list keys — `j/k ↑/↓`, `PgUp/PgDn`,
`Home/End` — while the key hint stays in its foot; a digit chooses at any
scroll, and Esc, Enter or any other key decides later) ·
**Battle** (`queries.battlePhaseReport`: opens on an engagement that has
come due or is being fought — from an advance that stops on it, the stop
screen, the Desk's warning, or after an after-action is read. The head is
the stored phase report: the orders given, the phase fought and its margin,
the hits taken so far, the ROE for the next phase, the levers given so far
(their decisive-roll modifier, the capacity spent and a committed reserve),
and the next phase's odds by band. The rows are the orders legal at the
pause, each carrying the typed order its command sends; at the contact pause
they include committing the reserve and each intervention with its capacity
cost, its decisive-roll modifier and what it needs. ↑/↓ and Enter give the
highlighted one, `i` steps the cursor through the interventions, and the
battle keys give each order directly. An order likely refused (the employer
reserves it, the weather grounds the fighters, its asset is not ready, it is
spent, or the capacity is short) shows why, from
`battle_phases.leverAllowed` on the engagement's own availability
(`battle.inProgressAvailability`, weather included), and still sends its
command for the canonical refusal. A pause
keeps the screen on its new report; the order that ends the battle opens
the after-action; `Esc` leaves it, and the turn waits) ·
**Battle orders** (the situation and odds; ←/→ step the ROE and each
lance's role with the odds recomputed, Enter buys the emergency resupply,
recalls behind a confirm, or confirms the orders, which clears the
contact warning; `Esc` closes it with the current settings standing) ·
**Settings** (F12, `:settings`, or `s` on the welcome screen: the
store-wide rows — the soundtrack when one is loaded, and the `theme` with
its one-line blurb — and, in a campaign, the medbay, difficulty and
shareholders' cut; ←/→ step the row under the cursor both ways with
wraparound, Enter steps it forward, and the settings shortcuts act from any
row, `c` stepping the theme. A new theme draws from the next frame once the
store has kept it, and the status line says `theme: <name> — <blurb>`; a
store that cannot keep it leaves the theme on screen and says `theme not
changed:` with the reason) ·
**Amount forms** (order, ship, sell, transfer, loan, policies: one to
three numbers held to their ranges; Enter builds a command line for the
shared parser, and a refusal shows as its sentence, never an error code).

## Queries the core exposes

Every screen reads a **query** in `src/sim/queries.zig`, shared by the REPL
and the TUI:

- `desk` (checklist warnings from `checklist.turnWarnings`; inbox;
  company postures; HQ summaries; log tail with filter; the newest news
  rows from `newsRows`)
- `map` (worlds with ring/beachhead/dark classification per HQ, offers per
  world, HQ and company markers)
- `toe` / `toeViews` (tree with slot states), `hull`, `personRecord`,
  `unassigned`, `hullInstanceForUnit`, `hullRecord`, `hullCombatHistory`,
  `hullMaintenanceLog`, `hullOwnershipChain`
- `contracts` (board with close day or `filled`, on-station day and side +
  active with the backer's cause and side, objective/pool/VP/clock/exposure);
  `offerBrief` (the selected offer's cause, side, on-station and close days,
  and a filled offer's company, pay and cause, drawn under the board)
- `allTreasuries`, `ledger(selected, period_days, max_rows)`
- `supply` (sites with tons/capacity/burn/days, inbound), `demandLines`
- `hqList`, `hqDetailView`, `hqCompanies`, `hqLinks` and `hqRoster`
- `lab(unit)` (from `meklab.validate` + `state.labItems`)
- `people(filter)` and `personRecord(id)`
- `leaderboard` (all NPC merc companies sorted by C-bills, the funds of each
  company's base HQ, with a `base` column after the company naming its base
  HQ's world, owned hulls and fieldable
  BV of crewed units only; a company under strength has an amber name; each
  row carries a `LeaderboardRow.id` the Desk Reports hub uses to open the
  detail sheet)
- `mercCompanyDetail(id)` (read-only lines: identity, base (the base HQ's
  world), location — where its company force stands by its posture: the
  destination en route, the contract's world on station, its base on the
  road home or at home — a `contract` line only while it is out on its own
  contract (world, employer, side, and its arrival day en route or its end
  day on station) followed by a `cause` line naming why it was hired — its
  conflict's cause for a recruitment, the defender holding its world for a
  defence, the losing side for an escalation — as plain text, ready day — "ready" or its date — lifecycle, treasury (the base HQ's funds), fieldable BV of
  crewed units tagged `(under strength)` below the band's line, hull roster
  with each unit's crew and its state — `fit`, `wounded`, `unavailable` or
  `no crew` — linked rival standing)
- `artilleryFormationRows` (typed `ArtilleryFormationRow` list: `.id`, `.text`
  with quality, hull id, placement, crew and readiness, `.hull`, the
  `.placement` tag and the attached `.company`; used by the Forces artillery
  panel and the REPL `artillery` list view)
- `artilleryDetailLines(id)` (detail lines for one formation: header with
  hull id, readiness, crew and tech with their travel state, magazines, the
  next step, upkeep; used by the Forces detail pane and the `arty_detail`
  modal on narrow terminals)
- `artilleryCrewChoices(id)`, `artilleryTechChoices(id)`,
  `artilleryUnassignChoices(id)` and `artilleryCompanyChoices(id)` (picker
  rows carrying the typed person, `.artillery_seat`, `.artillery_tech`, the
  company and `.artillery_send` attach/ship; dim reasons from
  `artillery_crew.eligibilityText` of the owners' refusals; send rows show the
  field-freight quote's days and cost)
- `artilleryOfferRows` (typed `ArtilleryOfferRow` list: `.id` + `.text`;
  every HQ's available offer, for the REPL `offers` view whose ids the
  `buyarty` verb takes)
- `market(filter, hq)` and `companyMarket(filter, company)` board rows
  (`ListingRow`) carry a typed `BoardItem`: a `.listing` (Enter sends
  `buy_listing`) or, on an HQ board only and last, that HQ's available
  `.artillery_offer` (Enter sends `buy_artillery` for the board's HQ)
- `personageRows(filter)` and `contractWhosWho(id)` (who's-who rows — id,
  title, name, faction, ambition and motives, with no label for where a
  personage comes from: the REPL `who` view, where `who <faction>` lists the
  leader, then its heirs, family and officials, then its governors; and the
  F4 `w` sheet for an offer, active or closed contract — world governor,
  employer leader, enemy leader, with a dim line for a seat no personage
  holds); each present seat's `relations` are its holder's
  `personageRelationRows`
- `personageRelationRows(id)` (`RelationRow`: kind, the other personage's
  `PersonageId` or null, and an indented line — liege with loyalty, a
  leader's collapsed "fealty of N governors", kin, rival, ally, grudge
  against, grudge borne by, or a dim "no relations"); the F4 `w` sheet draws
  them under each seat's row through the same wrap, and REPL `who <world>`
  and `who <contract id>` print them under each personage

Every query is pure and allocator-parameterized so the TUI can rebuild its
view model each frame from an arena.

## Rendering

- **Terminal layer**: a small hand-rolled ANSI layer (raw mode via termios,
  alternate screen, cursor addressing, 16-color SGR, key decoding for
  arrows/F-keys/Esc sequences, resize via SIGWINCH). Evaluated libvaxis and
  found it the better long-term choice *if* it tracks Zig 0.16; given the
  0.15→0.16 std churn (Io, File, process), the hand-rolled layer (~400
  lines) keeps the build dependency-free now and can be swapped later
  behind the same `Screen`/`Cell` interface. Supported targets (rule 65):
  macOS and Linux use POSIX termios raw mode and `SIGWINCH` for resize;
  Windows uses the console in virtual-terminal mode
  (`ENABLE_VIRTUAL_TERMINAL_PROCESSING` on output,
  `ENABLE_VIRTUAL_TERMINAL_INPUT` on input) and detects resize by polling
  the console size once per frame (no `SIGWINCH` on Windows). The build
  rejects any target outside {macOS, Linux, Windows}.
- **Cell buffer**: the frame renders into a `[]Cell` (char + fg + attrs)
  double buffer; only changed cells are flushed. No per-frame allocation
  beyond the arena the queries fill.
- **Widgets**: `Pane` (title, border, focus), `Table`
  (`sim/table.zig` holds the column names and rows of markup cells, the
  query never pads; `screen.table` sizes every column to its widest cell,
  pins the first, scrolls the rest with ←/→ and hints how many columns are
  hidden either side), `Tree` (the TO&E: lines, with hull rows padded to
  widths shared across the tree), `Bar` (tonnage/pool bars), `Form`,
  `Modal`, `Log`. Each widget draws from a view model struct, never from
  `GameState`. A pane too narrow for a table clips the column at its edge
  rather than dropping it, so nothing is silently missing.
- **Markup**: `table.Tokenizer` (`src/sim/table.zig`) is the one reader
  of `{x}…{/}` tags for drawing, measuring and wrapping; `{{` is a literal
  brace. Free text — names, callsigns, log lines, filenames — enters
  markup escaped (`MarkupBuilder.appendPlain`), and controls and invalid
  UTF-8 draw as `?` and U+FFFD.
- **Soundtrack** (`music.zig`) drives a child-process player (`afplay`,
  `mpv`, `ffplay`, or `aplay`). The player is discovered on `PATH` using
  the platform path delimiter (`':'` on macOS/Linux, `';'` on Windows;
  `std.fs.path.delimiter`). On Windows, only `mpv` or `ffplay` can be
  found (if installed); `afplay` and `aplay` are macOS/Linux-only. The
  client is silent if no supported player is on `PATH`. Lifecycle bounds
  (rule 64): on POSIX, `stop()` sends SIGTERM and polls NOHANG up to
  25 × 10 ms; if the process has not exited within 250 ms it escalates to
  SIGKILL and blocks exactly once. On Windows, `stop()` calls
  `NtTerminateProcess` and polls `NtWaitForSingleObject` up to 25 × 10 ms,
  then waits once without bound. `poll()` discards non-success wait results
  rather than blocking. The shuffle order lives in a single `gpa`-allocated
  buffer sized to `tracks.len` on first use and re-filled in place on each
  rebuild; no per-rebuild arena growth occurs.
- **Colors** are semantic only — amber (attention/active), green (ok),
  red (critical), cyan (cursor/focus), dim (chrome) — on the terminal's own
  background, so the client holds on any theme
  ([rule 43](engineering-contract.md#43-colors-are-semantic)). Under the
  faction lens the Map washes Great House space with a sparse faint `·` in
  the house's normal-intensity colour, with a dot on every rim cell where
  one house's space meets another's or empty space. Worlds are `o` in the
  bright house colour. The wash is semantic, so it is the same under every
  theme, and it does not rely on faint alone: the glyph and the intensity
  also differ from a world's.
- **Themes** (`src/tui/theme.zig`) change chrome only. Chrome is drawn in
  roles — a pane's border (`box`), the focused pane's top line (`focus`),
  an unfocused pane's title (`pane_title`), a modal's border and title band
  (`modal_box`, `modal_title`), a modal's shadow (`shadow`) and the screen
  beneath an open modal (`scrim`) — and a theme is the palette those roles
  draw with (`term.palette`), plus whether a modal scrims and casts a
  shadow. Every semantic colour has the same SGR under every theme. The
  player picks the theme in Settings; the store keeps it (`setting` row
  `theme`, from schema v77).
  - `standard` (the default): dim borders under bold titles, a bold cyan
    focus; a modal in bold bright cyan under the selection band made bold,
    over a scrimmed screen, with a shadow.
  - `classic`: every border and title in one colour, a focused title in
    the selection band; a modal has only its double rule. No scrim, no
    shadow.
  - `high contrast`: for light backgrounds and low vision, no fixed grey:
    bold borders and titles, a bold bright cyan focus, a reverse-video
    modal title, a faint scrim and a shadow.
- **Modal frame** (rule 36: one framing, `PaneOpts.modal`): the double
  rule, the modal border and title roles, and the theme's shadow — `░`
  (`.` under `--ascii`) one cell right of and below the frame, kept off
  the status row so a modal action's report stays readable. While any
  modal but the command line is open, every cell already drawn is
  restyled `scrim` and half-block pixel cells drop to half intensity
  before the modal is drawn over it at full colour. A modal stays distinct
  without colour: the double rule, its title band, the shadow and the
  scrim each mark it, and no theme relies on faint (SGR 2) alone.

## Boundary rules

The TUI's boundary with the core is a contract rule, not a TUI one:
[`docs/engineering-contract.md`](engineering-contract.md) sections 1, 4 and 5 state
what a screen may call, how screens and widgets are structured, and the
greps a reviewer runs. Two notes that are specific to this client and
not rules:

- The CLI remains the scripting/debug interface; both frontends run the
  same golden-master scripts.
- **Glyph set** is ASCII plus box-drawing and block elements only; `--ascii`
  swaps those for `+ - |` and `# .` on terminals that render them
  double-width. Emblem art is plain ASCII by construction.

## Smoke tests

`python3 docs/tui_smoke.py zig-out/bin/game /tmp/smoke.db` drives the
binary through a pty (create player → wizard → begin → every screen → end
turn → `:day 3` → save & return), asserts on landmarks, and runs a second
pass at 80 × 24 with `--ascii`. The REPL has its own:
`docs/repl_smoke.sh zig-out/bin/game /tmp/repl.db`. The commit gate
(`docs/scoped-gate.py`) runs both after any change under `src/tui/`,
`cli.zig`, `queries.zig` or `src/main.zig`, or a build-wide change; the full
gate always runs both.
