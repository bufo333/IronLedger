//! Contract event decks & the decision engine (Stage 6, ARCH §8).
//! MekHQ counterpart: the AtB monthly contract events (`AtBContract`) (docs/mekhq-map.md).
//! Each active contract rolls 2d6 on
//! its class deck (garrison vs. combat) on the 1st. Auto events apply
//! immediately; decisions land in the inbox with a deadline (turn-based —
//! time never stops; the default applies if the deadline passes).

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const events = @import("../domain/events.zig");
const contract_mod = @import("../domain/contract.zig");
const situation_mod = @import("../domain/situation.zig");
const GameState = @import("state.zig").GameState;
const LogEntry = @import("state.zig").LogEntry;
const situations = @import("situations.zig");
const founding = @import("founding.zig");
const lift = @import("lift.zig");
const unit_mod = @import("../domain/unit.zig");
const maintenance = @import("maintenance.zig");
const personnel = @import("personnel.zig");
const treasury = @import("treasury.zig");
const sites = @import("sites.zig");
const toe = @import("toe.zig");
const commands = @import("commands.zig");
const posture = @import("posture.zig");
const rivals = @import("rivals.zig");

pub const decision_window_days = tuning.contract.decision_window_days;
pub const notice_window_days = tuning.contract.notice_window_days;

// ------------------------------------------------------------------ decks
// Static decks; dynamic magnitudes go through relative effects.

// The inbox rule: an event is a dice roll logged
// with its result unless it meaningfully moves money or breaks hulls —
// cash in or out, supply losses, salvage and stock windfalls, damage — and
// those are decisions the player sees. Fatigue, morale, XP, score,
// reputation and standing swings resolve on their own.

pub const Entry = struct {
    kind: events.EventKind,
    log: []const u8,
    auto_effects: []const events.Effect = &.{},
    options: []const events.Option = &.{},
    default_choice: usize = 0,
};

fn garrisonDeck(roll: u8) Entry {
    return switch (roll) {
        2 => .{ .kind = .pirate_raid, .log = "Pirate raiders hit the perimeter", .options = &.{
            .{ .label = "Sortie and run them down (a real fight)", .effects = &.{ .engagement, .{ .xp_all = 1 }, .{ .score = 1 } } },
            .{ .label = "Hold the perimeter", .effects = &.{ .{ .damage_random_units = 1 }, .{ .morale = -3 }, .{ .score = 1 } } },
            .{ .label = "Leave it to the militia", .effects = &.{ .{ .morale = -3 }, .{ .score = -1 } } },
        }, .default_choice = 1 },
        3 => .{ .kind = .disease_outbreak, .log = "Disease outbreak in the cantonment", .auto_effects = &.{
            .{ .fatigue = 10 }, .{ .morale = -5 },
        } },
        4 => .{ .kind = .logistics_failure, .log = "Supply convoy lost to breakdowns", .options = &.{
            .{ .label = "Buy replacements locally", .effects = &.{.{ .supply_loss = 40_000 }} },
            .{ .label = "Tighten rations until the next convoy", .effects = &.{ .{ .morale = -4 }, .{ .fatigue = 3 } } },
        }, .default_choice = 0 },
        5 => .{ .kind = .civil_disturbance, .log = "Civil disturbance in the capital", .options = &.{
            .{ .label = "Suppress it firmly (employer pays, locals resent)", .effects = &.{ .{ .cash = 100_000 }, .{ .reputation = -2 } } },
            .{ .label = "Measured response (long patrols)", .effects = &.{ .{ .reputation = 2 }, .{ .fatigue = 5 } } },
            .{ .label = "Stay in barracks", .effects = &.{.{ .reputation = -1 }} },
        }, .default_choice = 1 },
        9 => .{ .kind = .sports_riot, .log = "Company wins the garrison games", .auto_effects = &.{
            .{ .morale = 4 },
        } },
        10 => .{ .kind = .bonus_payment, .log = "Employer pays a performance bonus", .options = &.{
            .{ .label = "Bank it", .effects = &.{.{ .cash_monthly_pct = 50 }} },
            .{ .label = "Share half with the troops", .effects = &.{ .{ .cash_monthly_pct = 25 }, .{ .morale = 5 } } },
        }, .default_choice = 0 },
        11 => .{ .kind = .equipment_cache, .log = "Scouts find a sealed supply cache", .options = &.{
            .{ .label = "Crack it open quietly", .effects = &.{ .{ .parts_windfall = 3 }, .{ .reputation = -1 } } },
            .{ .label = "Report it to the employer", .effects = &.{.{ .reputation = 2 }} },
        }, .default_choice = 1 },
        12 => .{ .kind = .off_contract_request, .log = "Local governor requests off-contract work", .options = &.{
            .{ .label = "Accept the side job", .effects = &.{ .{ .cash_monthly_pct = 150 }, .{ .reputation = -2 }, .{ .fatigue = 8 } } },
            .{ .label = "Decline politely", .effects = &.{.{ .reputation = 1 }} },
        }, .default_choice = 1 },
        // Routine XP comes from payday service and training lances; a quiet
        // month just keeps spirits steady.
        else => .{ .kind = .quiet_month, .log = "A quiet month on station", .auto_effects = &.{
            .{ .morale = 1 },
        } },
    };
}

fn combatDeck(roll: u8) Entry {
    return switch (roll) {
        // Betrayal escalates: the liaison who sold your routes also
        // wants a hull as "collateral" against your conduct.
        2 => .{ .kind = .betrayal, .log = "Liaison feeds the enemy your patrol routes — and now demands your most battered hull as collateral", .options = &.{
            .{ .label = "Hand the hull over", .effects = &.{ .seize_hull, .{ .morale = -4 }, .{ .score = -1 } } },
            .{ .label = "Refuse and protest to the employer", .effects = &.{ .{ .employer_standing = -6 }, .{ .morale = -8 }, .{ .score = -2 } } },
            .{ .label = "Pay the liaison off (half a month's pay)", .effects = &.{ .{ .cash_monthly_pct = -50 }, .{ .morale = -4 } } },
        }, .default_choice = 1 },
        3 => .{ .kind = .supply_interdiction, .log = "Enemy interdiction chokes resupply", .options = &.{
            .{ .label = "Run the blockade in force", .effects = &.{ .{ .fatigue = 6 }, .{ .damage_random_units = 1 }, .{ .score = 1 } } },
            .{ .label = "Pay smugglers to bring it through", .effects = &.{.{ .supply_loss = 60_000 }} },
            .{ .label = "Ration and wait it out", .effects = &.{ .{ .morale = -5 }, .{ .fatigue = 3 } } },
        }, .default_choice = 1 },
        4 => .{ .kind = .enemy_reinforcements, .log = "Enemy reinforcements land", .auto_effects = &.{
            .{ .score = -1 },
        } },
        9 => .{ .kind = .intel_windfall, .log = "Recon delivers an intel windfall; the lances act on it overnight", .auto_effects = &.{
            .{ .score = 2 }, .{ .xp_all = 1 }, .{ .fatigue = 3 },
        } },
        10 => .{ .kind = .captured_salvage, .log = "Battlefield salvage recovered", .options = &.{
            .{ .label = "Crate it home for the depot", .effects = &.{.{ .parts_windfall = 2 }} },
            .{ .label = "Strip it for the trucks now", .effects = &.{ .{ .field_stock = .{ .key = "armor", .qty = 4 } }, .{ .field_stock = .{ .key = "mlas", .qty = 1 } }, .{ .fatigue = 3 } } },
        }, .default_choice = 0 },
        11 => .{ .kind = .local_support_offer, .log = "Local militia offers support — for a price", .options = &.{
            .{ .label = "Pay them 100k", .effects = &.{ .{ .cash = -100_000 }, .{ .score = 2 } } },
            .{ .label = "Refuse", .effects = &.{} },
        }, .default_choice = 1 },
        8 => .{ .kind = .salvage_dispute, .log = "The employer's salvage officer disputes your claim on the field", .options = &.{
            .{ .label = "Hand the disputed hulls over", .effects = &.{ .{ .cash = -100_000 }, .{ .employer_standing = 3 } } },
            .{ .label = "Split the difference", .effects = &.{ .{ .cash = -50_000 }, .{ .employer_standing = 1 } } },
            .{ .label = "Stand on the contract terms", .effects = &.{ .{ .employer_standing = -4 }, .{ .score = -1 } } },
        }, .default_choice = 1 },
        12 => .{ .kind = .daring_opportunity, .log = "A daring strike could break the enemy line", .options = &.{
            .{ .label = "Strike (risk the machines)", .effects = &.{ .{ .score = 3 }, .{ .damage_random_units = 2 }, .{ .fatigue = 10 } } },
            .{ .label = "Hold position", .effects = &.{} },
        }, .default_choice = 1 },
        // Real engagements (sim/battle.zig) carry the damage; the deck's
        // middle band is the grind between them.
        else => .{ .kind = .heavy_fighting, .log = "Sustained patrol operations grind on", .auto_effects = &.{
            .{ .fatigue = 5 },
        } },
    };
}

/// Weekly happenings: rolled every week a contract is active,
/// on top of the monthly deck. Most weeks are quiet; the tails bring
/// small choices so the player has something to decide between battles.
fn weeklyDeck(garrison: bool, roll: u8) Entry {
    if (garrison) return switch (roll) {
        2 => .{ .kind = .night_raid, .log = "Saboteurs are probing the wire at night", .options = &.{
            .{ .label = "Stand-to all night", .effects = &.{ .{ .fatigue = 4 }, .{ .xp_all = 1 } } },
            .{ .label = "Trust the pickets", .effects = &.{ .{ .damage_random_units = 1 }, .{ .morale = -2 } } },
        }, .default_choice = 0 },
        3 => .{ .kind = .smuggler_offer, .log = "A smuggler offers parts off the back of a truck", .options = &.{
            .{ .label = "Buy them, no questions", .effects = &.{ .{ .parts_windfall = 2 }, .{ .cash = -40_000 }, .{ .reputation = -1 } } },
            .{ .label = "Turn them in to the employer", .effects = &.{.{ .reputation = 1 }} },
            .{ .label = "Send them away", .effects = &.{} },
        }, .default_choice = 2 },
        // Flavour happens on its own: the inbox is for trade-offs.
        4 => .{ .kind = .employer_inspection, .log = "The employer's liaison inspects the hangar — a long day of parade polish", .auto_effects = &.{
            .{ .fatigue = 2 },
        } },
        10 => .{ .kind = .local_festival, .log = "The town's harvest festival — the company gets the day", .auto_effects = &.{
            .{ .morale = 3 },
        } },
        11 => .{ .kind = .training_exercise, .log = "A quiet week spent on live-fire drills", .auto_effects = &.{
            .{ .xp_all = 1 }, .{ .fatigue = 3 },
        } },
        12 => .{ .kind = .press_visit, .log = "A news crew embeds with the company for a week; the troops enjoy the attention", .auto_effects = &.{
            .{ .morale = 2 }, .{ .fatigue = 1 },
        } },
        else => .{ .kind = .quiet_week, .log = "" },
    };
    return switch (roll) {
        2 => .{ .kind = .night_raid, .log = "Enemy raiders are working toward the laager in the dark", .options = &.{
            .{ .label = "Stand-to and meet them", .effects = &.{ .{ .fatigue = 5 }, .{ .xp_all = 1 }, .{ .score = 1 } } },
            .{ .label = "Trust the pickets", .effects = &.{ .{ .damage_random_units = 1 }, .{ .morale = -3 }, .{ .score = -1 } } },
        }, .default_choice = 0 },
        3 => .{ .kind = .ambush_warning, .log = "Locals warn of an ambush on the supply road", .options = &.{
            .{ .label = "Escort the convoy in force", .effects = &.{ .{ .fatigue = 6 }, .{ .score = 1 } } },
            .{ .label = "Reroute and delay", .effects = &.{.{ .supply_loss = 20_000 }} },
            .{ .label = "Ignore it", .effects = &.{ .{ .damage_convoy_units = 1 }, .{ .score = -1 } } },
        }, .default_choice = 0 },
        4 => .{ .kind = .bad_weather, .log = "A week of storms grounds both sides", .auto_effects = &.{
            .{ .morale = 2 },
        } },
        9 => .{ .kind = .black_market_contact, .log = "A black-market fixer offers munitions off the books", .options = &.{
            .{ .label = "Buy a load (60k local funds, no paperwork)", .effects = &.{ .{ .cash = -60_000 }, .{ .field_stock = .{ .key = "ammo_lrm", .qty = 4 } }, .{ .field_stock = .{ .key = "ammo_srm", .qty = 4 } }, .{ .employer_standing = -2 }, .{ .reputation = -1 } } },
            .{ .label = "Tip off the employer's provost", .effects = &.{ .{ .employer_standing = 3 }, .{ .morale = -1 } } },
            .{ .label = "Decline", .effects = &.{} },
        }, .default_choice = 2 },
        10 => .{ .kind = .supply_cache, .log = "Patrols overrun an enemy supply cache", .options = &.{
            .{ .label = "Haul it back (a long night)", .effects = &.{ .{ .parts_windfall = 1 }, .{ .field_stock = .{ .key = "ammo_srm", .qty = 2 } }, .{ .fatigue = 3 } } },
            .{ .label = "Mark it and move on", .effects = &.{} },
        }, .default_choice = 0 },
        11 => .{ .kind = .prisoner_exchange, .log = "The enemy proposes a prisoner exchange", .options = &.{
            .{ .label = "Exchange — honour among soldiers", .effects = &.{ .{ .reputation = 2 }, .{ .morale = 2 } } },
            .{ .label = "Ransom them instead (50k)", .effects = &.{ .{ .cash = 50_000 }, .{ .reputation = -1 } } },
        }, .default_choice = 0 },
        12 => .{ .kind = .field_promotion, .log = "A lance leader distinguishes themselves — the company stands taller", .auto_effects = &.{
            .{ .morale = 3 },
        } },
        else => .{ .kind = .quiet_week, .log = "" },
    };
}

/// The static deck entry for an event kind (options live in the decks, so
/// a saved pending decision is rebuilt from its kind).
pub fn entryForKind(kind: events.EventKind) ?Entry {
    if (kind == .notice_given) return noticeEntry();
    if (kind == .prisoner_held) return prisonerEntry();
    if (kind == .mia_held) return miaEntry();
    if (kind == .jump_interdiction) return interdictionEntry();
    // Without this the store drops the decision on load: `save`/`load`
    // rebuild an event's options from its kind, and a kind with no entry
    // is skipped.
    if (kind == .press_or_consolidate) return pressEntry();
    if (kind == .recovery_push) return pushEntry();
    if (kind == .salvage_priority) return salvageEntry();
    if (kind == .field_repair) return repairEntry();
    var roll: u8 = 2;
    while (roll <= 12) : (roll += 1) {
        const g = garrisonDeck(roll);
        if (g.kind == kind) return g;
        const c = combatDeck(roll);
        if (c.kind == kind) return c;
        const wg = weeklyDeck(true, roll);
        if (wg.kind == kind) return wg;
        const wc = weeklyDeck(false, roll);
        if (wc.kind == kind) return wc;
    }
    return null;
}

/// Weekly roll for every active player contract: quiet most weeks. Another
/// outfit's contract draws no dice (`contractOwnedByPlayer`).
pub fn rollWeekly(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .active or !gs.contractOwnedByPlayer(c)) continue;
        // `weekly_event_chance_bp` thins the rolls; the deck's quiet middle
        // keeps most of the rest silent.
        if (gs.rng.random(.events).uintLessThan(u32, 10_000) >= tuning.contract.weekly_event_chance_bp) continue;
        const roll = gs.rng.roll2d6(.events);
        const deck = weeklyDeck(c.kind.isGarrisonClass(), roll);
        if (deck.kind == .quiet_week) continue;
        // A decision of this kind waits out its cooldown: a quiet week instead.
        if (deck.options.len > 0) if (gs.event_memory.get(deck.kind)) |m| {
            if (gs.clock.day_index < m.last_day + tuning.contract.weekly_decision_cooldown_days) continue;
        };
        const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };
        if (deck.options.len == 0) {
            try applyEffects(gs, deck.auto_effects, c);
            try gs.log(.contract, ctx, "[{s}] (2d6 = {d}) {s}{s}", .{ c.kind.label(), roll, deck.log, try effectsPlain(gs, deck.auto_effects) });
        } else try queueDecision(gs, deck, c, roll);
    }
}

/// Jump-point interdiction: a company in transit without an owned,
/// crewed DropShip of its own to escort the charter risks raiders at the
/// jump point — weekly, on 2d6 ≥ `interdiction_target`. The player's
/// contracts only (`contractOwnedByPlayer`).
pub fn rollInterdiction(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .transit or !c.hasOpfor() or !gs.contractOwnedByPlayer(c)) continue;
        const escorted = lift.hasCrewedDropship(gs, c.assigned_company);
        if (escorted) continue;
        const roll = gs.rng.roll2d6(.events);
        if (roll < tuning.contract.interdiction_target) continue;
        try queueDecision(gs, interdictionEntry(), c, roll);
    }
}

pub fn interdictionEntry() Entry {
    return .{ .kind = .jump_interdiction, .log = "Raiders are waiting at the jump point for your unescorted charter", .options = &.{
        .{ .label = "Fight through (a real engagement)", .effects = &.{.engagement} },
        .{ .label = "Pay them off (100k)", .effects = &.{.{ .cash = -100_000 }} },
        .{ .label = "Divert and wait them out (+7 days in transit)", .effects = &.{.{ .delay_arrival = 7 }} },
    }, .default_choice = 2 };
}

/// Queue a decision — or, once the player has answered this kind the same
/// way `standing_order_after` times running, apply that answer on the spot.
fn queueDecision(gs: *GameState, deck: Entry, c: *contract_mod.Contract, roll: u8) !void {
    const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };
    // The standing answer, if any, read out before the effects run: they
    // can reach `event_memory` and move its entries.
    const standing: ?usize = standing: {
        const mem = try gs.event_memory.getOrPut(gs.allocator(), deck.kind);
        if (!mem.found_existing) mem.value_ptr.* = .{};
        mem.value_ptr.last_day = gs.clock.day_index;
        break :standing if (mem.value_ptr.streak >= tuning.contract.standing_order_after and mem.value_ptr.last_choice < deck.options.len) mem.value_ptr.last_choice else null;
    };
    if (standing) |choice| {
        const opt = deck.options[choice];
        try applyEffects(gs, opt.effects, c);
        try gs.log(.contract, ctx, "[{s}] (2d6 = {d}) {s} — standing order: \"{s}\"{s} (`sop clear {s}` to be asked again)", .{ c.kind.label(), roll, deck.log, opt.label, try effectsPlain(gs, opt.effects), @tagName(deck.kind) });
        return;
    }
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = deck.kind,
        .contract = c.id,
        .company = c.assigned_company,
        .options = deck.options,
        .default_choice = deck.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days,
    });
    try gs.log(.decision, ctx, "[{s}] DECISION: {s} (inbox, {d} days to answer)", .{ c.kind.label(), deck.log, decision_window_days });
}

/// " — fatigue +3, rep −1" for an automatic event's log line.
/// Per-effect phrase text comes from `events.effectPhrase` (the single owner).
pub fn effectsPlain(gs: *GameState, effects: []const events.Effect) ![]const u8 {
    if (effects.len == 0) return "";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(gs.allocator(), " — ");
    for (effects, 0..) |e, i| {
        if (i > 0) try out.appendSlice(gs.allocator(), ", ");
        try out.appendSlice(gs.allocator(), try events.effectPhrase(gs.allocator(), e));
    }
    return out.items;
}

/// Queue a decision straight from its deck, for the tests below.
fn pushDeckForTest(gs: *GameState, entry: Entry, company: types.ForceId, person: types.PersonId, deadline: u32) !types.EventId {
    const id: types.EventId = @enumFromInt(gs.event_queue.next_id);
    try gs.event_queue.push(gs.allocator(), .{ .day = gs.clock.day_index, .kind = entry.kind, .company = company, .person = person, .options = entry.options, .default_choice = entry.default_choice, .deadline_day = deadline });
    return id;
}

test "an answer whose effect removes an earlier event logs and removes its own event" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 64 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const pow = try gs.hirePerson("Held", "Prisoner", .mekwarrior);
    gs.person(pow).?.status = .pow;
    gs.person(pow).?.faction = "DC";
    const mia = try gs.hirePerson("Lost", "Pilot", .mekwarrior);
    gs.person(mia).?.status = .mia;
    gs.person(mia).?.faction = "DC";
    const day = gs.clock.day_index;
    // [prisoner_held, mia_held, notice_given]: trading the prisoner removes
    // the row in front of the one being answered.
    _ = try pushDeckForTest(&gs, prisonerEntry(), co, pow, day + 7);
    const mia_ev = try pushDeckForTest(&gs, miaEntry(), co, mia, day + 7);
    const notice = try pushDeckForTest(&gs, noticeEntry(), co, mia, day + 7);

    try resolveChoice(&gs, mia_ev, 1); // trade a prisoner of their house
    const last = gs.event_log.items[gs.event_log.items.len - 1].text;
    try std.testing.expect(std.mem.indexOf(u8, last, "mia_held") != null);
    try std.testing.expect(gs.event_queue.find(mia_ev) == null);
    try std.testing.expect(gs.event_queue.find(notice) != null);
    try std.testing.expectEqual(@as(usize, 1), gs.event_queue.pending.items.len);
}

test "a deadline whose default removes an earlier event leaves every other event standing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 65 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const pow = try gs.hirePerson("Held", "Prisoner", .mekwarrior);
    gs.person(pow).?.status = .pow;
    gs.person(pow).?.faction = "DC";
    const mia = try gs.hirePerson("Lost", "Pilot", .mekwarrior);
    gs.person(mia).?.status = .mia;
    gs.person(mia).?.faction = "DC";
    const day = gs.clock.day_index;
    // Only the MIA row is due, and its default is made the trade here so
    // the effect reaches back into the queue.
    var entry = miaEntry();
    entry.default_choice = 1;
    const later = try pushDeckForTest(&gs, noticeEntry(), co, mia, day + 30);
    _ = try pushDeckForTest(&gs, prisonerEntry(), co, pow, day + 30);
    const due = try pushDeckForTest(&gs, entry, co, mia, day);
    const after = try pushDeckForTest(&gs, noticeEntry(), co, mia, day + 30);

    try expireDue(&gs);
    try std.testing.expect(gs.event_queue.find(due) == null);
    try std.testing.expect(gs.event_queue.find(later) != null);
    try std.testing.expect(gs.event_queue.find(after) != null);
    try std.testing.expectEqual(@as(usize, 2), gs.event_queue.pending.items.len);
    try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[gs.event_log.items.len - 1].text, "mia_held") != null);
}

test "data: weekly deck: every non-quiet kind resolves through entryForKind" {
    var roll: u8 = 2;
    while (roll <= 12) : (roll += 1) {
        for ([_]bool{ true, false }) |g| {
            const e = weeklyDeck(g, roll);
            if (e.kind == .quiet_week) continue;
            try std.testing.expect(entryForKind(e.kind) != null);
            if (e.options.len > 0) try std.testing.expect(e.default_choice < e.options.len);
        }
    }
}

// ----------------------------------------------------------------- engine

/// Monthly roll for every active player contract (called on the 1st;
/// `contractOwnedByPlayer`). A contract whose arc has situations raises its
/// next situation instead, drawing no dice (`situations.queueDue`); every
/// other contract rolls its deck.
pub fn rollMonthly(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .active or !gs.contractOwnedByPlayer(c)) continue;
        const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };

        if (situation_mod.arcHasSituations(c.arc_key)) {
            if (!try situations.queueDue(gs, c)) try gs.log(.contract, ctx, "[situation] a quiet month on station", .{});
            continue;
        }

        const roll = gs.rng.roll2d6(.events);
        const deck = if (c.kind.isGarrisonClass()) garrisonDeck(roll) else combatDeck(roll);

        if (deck.options.len == 0) {
            try applyEffects(gs, deck.auto_effects, c);
            try gs.log(.contract, ctx, "[{s}] (2d6 = {d}) {s}{s}", .{ c.kind.label(), roll, deck.log, try effectsPlain(gs, deck.auto_effects) });
        } else try queueDecision(gs, deck, c, roll);
    }
}

/// Resolve one inbox decision by event id. Player-initiated, between turns.
pub fn resolveChoice(gs: *GameState, event_id: types.EventId, choice: usize) !void {
    // A copy, not a pointer: the effects can add events to the queue or
    // remove earlier ones, so the event is found again by id afterwards.
    const ev = (gs.event_queue.find(event_id) orelse return error.NoSuchDecision).*;
    if (!ev.needsDecision()) return error.NotADecision;
    if (choice >= ev.options.len) return error.NoSuchChoice;
    if (ev.kind == .situation) return situations.resolve(gs, event_id, choice, .answered);

    if (ev.contract != .none) try gs.event_memory.ensureUnusedCapacity(gs.allocator(), 1);
    // Answered while its effects run, so nothing they reach answers it
    // again; unanswered again if one fails.
    gs.event_queue.find(event_id).?.chosen = choice;
    errdefer if (gs.event_queue.find(event_id)) |e| {
        e.chosen = null;
    };
    const c = if (ev.contract != .none) gs.contracts.getPtr(ev.contract) else null;
    try applyEffectsFor(gs, ev.options[choice].effects, c, .{ .person = ev.person, .battle = ev.battle });
    try gs.log(.decision, .{ .company = ev.company, .contract = ev.contract }, "[decision] {s}: chose \"{s}\"", .{ @tagName(ev.kind), ev.options[choice].label });
    // Remember the answer once it has applied: the same one enough times
    // running becomes a standing order (capacity reserved above).
    if (ev.contract != .none) {
        const mem = gs.event_memory.getOrPutAssumeCapacity(ev.kind);
        if (!mem.found_existing) mem.value_ptr.* = .{};
        mem.value_ptr.streak = if (mem.found_existing and mem.value_ptr.last_choice == choice) mem.value_ptr.streak +| 1 else 1;
        mem.value_ptr.last_choice = @intCast(choice);
    }
    _ = gs.event_queue.pending.orderedRemove(gs.event_queue.indexOf(event_id).?);
}

/// Turn upkeep (decisions phase, daily): deadlines pass, defaults apply.
pub fn expireDue(gs: *GameState) !void {
    var i: usize = 0;
    while (i < gs.event_queue.pending.items.len) {
        // A copy: the effects can reshape the queue under it.
        const ev = gs.event_queue.pending.items[i];
        if (ev.defaultsBy(gs.clock.day_index) and ev.kind == .situation) {
            try situations.resolve(gs, ev.id, ev.default_choice, .defaulted);
            i = 0;
        } else if (ev.defaultsBy(gs.clock.day_index)) {
            const opt = ev.options[ev.default_choice];
            const c = if (ev.contract != .none) gs.contracts.getPtr(ev.contract) else null;
            try applyEffectsFor(gs, opt.effects, c, .{ .person = ev.person, .battle = ev.battle });
            try gs.log(.decision, .{ .company = ev.company, .contract = ev.contract }, "[deadline] {s}: no answer — defaulted to \"{s}\"", .{ @tagName(ev.kind), opt.label });
            if (gs.event_queue.indexOf(ev.id)) |at| _ = gs.event_queue.pending.orderedRemove(at);
            // Rows before `i` may have gone too: walk again from the top
            // (a defaulted event is gone, so none applies twice).
            i = 0;
        } else {
            i += 1;
        }
    }
}

// ------------------------------------------------------------------ costs

/// The most effects one `prepareCosts` call takes: a situation option's
/// limit (a deck applies its costs one effect at a time).
pub const max_costs = situation_mod.max_costs;

/// The closed cost subset (`events.isCost`) of an answer, prepared: every
/// fallible step done, so `commitCosts` cannot fail. Valid until the
/// campaign next changes.
pub const PreparedCosts = struct {
    effects: []const events.Effect,
    contract: ?*contract_mod.Contract,
    company: types.ForceId,
    postings: [max_costs]GameState.PreparedTreasuryPosting = undefined,
    standings: [max_costs]GameState.PreparedStandingAdjustment = undefined,
    standing_logs: [max_costs]LogEntry = undefined,
};

/// The log lines `commitCosts` writes for these effects: one per move in
/// employer standing on a contract.
pub fn costLogLines(effects: []const events.Effect, contract: ?*const contract_mod.Contract) usize {
    if (contract == null) return 0;
    var n: usize = 0;
    for (effects) |e| n += @intFromBool(e == .employer_standing);
    return n;
}

/// Rule owner of the closed cost subset's application (rules 3, 11–14;
/// ARCHITECTURE.md §8): prepare `effects` against `contract` (null for an
/// outfit-level event) and `company`, whose operating fund pays when it is
/// set. Money is posted to the ledger (`event` or `supplies`), standing
/// moves the employer's clamped value and logs `[standing]`, score banks
/// victory points as it moves, morale and fatigue reach every active
/// person in the company, escalation moves the arc clock (never below 0).
/// Reserves every ledger, standing-map and log slot and formats every line;
/// changes nothing. Every effect must be in the subset.
pub fn prepareCosts(gs: *GameState, effects: []const events.Effect, contract: ?*contract_mod.Contract, company: types.ForceId) !PreparedCosts {
    std.debug.assert(effects.len <= max_costs);
    var p: PreparedCosts = .{ .effects = effects, .contract = contract, .company = company };
    const contract_id: types.ContractId = if (contract) |c| c.id else .none;
    const account: @import("state.zig").Treasury = if (company != .none) .{ .company = company } else .outfit;
    var postings: usize = 0;
    for (effects) |e| {
        std.debug.assert(events.isCost(e));
        postings += @intFromBool(e == .cash or e == .supply_loss);
    }
    try gs.reserveLedger(postings);
    try gs.reserveLog(costLogLines(effects, contract));
    var n_post: usize = 0;
    var n_standing: usize = 0;
    var standing_now: i32 = 0;
    for (effects) |effect| switch (effect) {
        .cash => |amount| {
            p.postings[n_post] = try gs.prepareTreasuryPosting(account, .{ .day = gs.clock.day_index, .amount = amount, .category = .event, .company = company, .contract = contract_id, .note = "contract event" });
            n_post += 1;
        },
        .supply_loss => |amount| {
            p.postings[n_post] = try gs.prepareTreasuryPosting(account, .{ .day = gs.clock.day_index, .amount = -amount, .category = .supplies, .company = company, .contract = contract_id, .note = "event: supply losses" });
            n_post += 1;
        },
        .employer_standing => |delta| if (contract) |c| {
            // Each move clamps from the one before it; only the first can
            // create the employer's entry.
            p.standings[n_standing] = if (n_standing == 0)
                try gs.prepareStandingAdjustment(c.employer_key, delta)
            else
                .{ .faction = c.employer_key, .value = GameState.adjustedStandingValue(standing_now, delta), .key = null };
            standing_now = p.standings[n_standing].value;
            p.standing_logs[n_standing] = try gs.prepareLog(.contract, .{ .company = company, .contract = contract_id }, "[standing] {s} {s}{d} → {d}", .{ c.employer_key, if (delta < 0) "−" else "+", @abs(delta), standing_now });
            n_standing += 1;
        },
        .score, .morale, .fatigue, .escalation => {},
        else => unreachable,
    };
    return p;
}

/// Apply prepared costs, in their order. Cannot fail.
pub fn commitCosts(gs: *GameState, p: *const PreparedCosts) void {
    var n_post: usize = 0;
    var n_standing: usize = 0;
    for (p.effects) |effect| switch (effect) {
        .cash, .supply_loss => {
            gs.commitTreasuryPosting(p.postings[n_post]);
            n_post += 1;
        },
        .employer_standing => if (p.contract != null) {
            gs.commitStandingAdjustment(p.standings[n_standing]);
            gs.commitLog(p.standing_logs[n_standing]);
            n_standing += 1;
        },
        .score => |delta| if (p.contract) |c| {
            c.score += delta;
            c.victory_points += delta * tuning.contract.vp_per_score; // VP when earned, never again at term end
        },
        .morale => |delta| applyToCompany(gs, p.company, .morale, delta),
        .fatigue => |amount| applyToCompany(gs, p.company, .fatigue, @intCast(amount)),
        .escalation => |delta| if (p.contract) |c| {
            if (delta < 0) {
                c.escalation_clock -|= @intCast(@abs(delta));
            } else {
                c.escalation_clock +|= @intCast(delta);
            }
        },
        else => unreachable,
    };
}

/// What an effect acts on besides the contract: the person a personnel
/// decision is about, the engagement a battle decision is about.
const Subject = struct {
    person: types.PersonId = .none,
    battle: types.BattleId = .none,
};

fn applyEffects(gs: *GameState, effects: []const events.Effect, contract: ?*contract_mod.Contract) !void {
    return applyEffectsFor(gs, effects, contract, .{});
}

fn applyEffectsFor(gs: *GameState, effects: []const events.Effect, contract: ?*contract_mod.Contract, subject: Subject) !void {
    const person_id = subject.person;
    const company: types.ForceId = if (contract) |c| c.assigned_company else if (gs.person(person_id)) |p| gs.companyOf(p.assigned_force) else .none;
    const contract_id: types.ContractId = if (contract) |c| c.id else .none;

    // Field events move field money: company-tagged cash flows
    // through the company's local funds; outfit-level events stay central.
    const account: @import("state.zig").Treasury = if (company != .none) .{ .company = company } else .outfit;
    for (effects) |effect| {
        switch (effect) {
            // The closed cost subset has one applier (rule 3).
            .cash, .supply_loss, .score, .morale, .fatigue, .employer_standing, .escalation => {
                const prepared = try prepareCosts(gs, &[_]events.Effect{effect}, contract, company);
                commitCosts(gs, &prepared);
            },
            .cash_monthly_pct => |pct| if (contract) |c| {
                try gs.postTreasury(account, .{
                    .day = gs.clock.day_index,
                    .amount = @divTrunc(c.monthly_net * pct, 100),
                    .category = .event,
                    .company = company,
                    .contract = contract_id,
                    .note = "contract event",
                });
            },
            .reputation => |delta| gs.reputation += delta,
            .xp_all => |amount| applyToCompany(gs, company, .xp, @intCast(amount)),
            .parts_windfall => |n| {
                // Weapons stay with the company (field techs can fit them);
                // structure goes home with the next convoy (depot work).
                if (company != .none) {
                    try gs.addStock(.{ .company = company }, "mlas", n);
                    try sites.sendHome(gs, company, "comp_arm", n);
                } else {
                    try gs.addStock(gs.defaultSite(), "comp_arm", n);
                    try gs.addStock(gs.defaultSite(), "mlas", n);
                }
            },
            .damage_random_units => |n| damageRandomUnits(gs, company, n, .line),
            .damage_convoy_units => |n| damageRandomUnits(gs, company, n, .support),
            .raise_pct => |pct| if (gs.person(person_id)) |p| {
                const was = p.monthlySalary();
                p.salary_override = types.applyBp(was, 10_000 + @as(types.Bp, pct) * 100);
                p.morale = @intCast(@min(100, @as(u32, p.morale) + 10));
                p.last_raise_day = gs.clock.day_index;
                try gs.log(.rotation, .{ .company = company }, "[turnover] {s} stays on a raise: {s} → {s} c-bills/mo", .{ try p.fullName(gs.allocator()), try types.moneyText(gs.allocator(), was), try types.moneyText(gs.allocator(), p.monthlySalary()) });
            },
            .retention_bonus_months => |months| if (gs.person(person_id)) |p| {
                const bonus = p.monthlySalary() * months;
                try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = -bonus, .category = .payroll, .company = company, .note = "retention bonus" });
                p.morale = @intCast(@min(100, @as(u32, p.morale) + 5));
                p.last_raise_day = gs.clock.day_index;
                try gs.log(.rotation, .{ .company = company }, "[turnover] {s} stays for a {s} c-bill retention bonus", .{ try p.fullName(gs.allocator()), try types.moneyText(gs.allocator(), bonus) });
            },
            .let_go => try letGo(gs, person_id, false),
            .replace_from_hall => try letGo(gs, person_id, true),
            .ransom_prisoner => if (gs.person(person_id)) |p| {
                const price = ransomPrice(p);
                try gs.postTreasury(if (company != .none) .{ .company = company } else .outfit, .{ .day = gs.clock.day_index, .amount = price, .category = .event, .company = company, .note = "prisoner ransom" });
                p.status = .released;
                try gs.log(.contract, .{ .company = company }, "[prisoner] {s} ({s} {s}) ransomed to {s} for {s} c-bills", .{ try p.fullName(gs.allocator()), @tagName(p.experience()), @tagName(p.role), p.faction, try types.moneyText(gs.allocator(), price) });
            },
            .release_prisoner => if (gs.person(person_id)) |p| {
                p.status = .released;
                const now = if (p.faction.len > 0 and !std.mem.eql(u8, p.faction, "PER")) try gs.adjustStanding(p.faction, 2) else 0;
                try gs.log(.contract, .{ .company = company }, "[prisoner] {s} released to {s}{s}", .{ try p.fullName(gs.allocator()), p.faction, if (p.faction.len > 0 and !std.mem.eql(u8, p.faction, "PER")) try std.fmt.allocPrint(gs.allocator(), " — standing +2 → {d}", .{now}) else "" });
            },
            .recruit_prisoner => if (gs.person(person_id)) |p| {
                const roll = gs.rng.roll2d6(.events);
                if (roll >= @import("../domain/tuning.zig").t.contract.recruit_prisoner_target) {
                    p.status = .active;
                    p.recruited_day = gs.clock.day_index;
                    p.morale = 40;
                    applyToCompany(gs, company, .morale, -2);
                    try gs.log(.contract, .{ .company = company }, "[prisoner] {s} ({s} {s} of {s}) takes your coin (2d6 = {d}) — assign a seat; the company mutters (morale −2)", .{ try p.fullName(gs.allocator()), @tagName(p.experience()), @tagName(p.role), p.faction, roll });
                } else {
                    p.status = .released;
                    try gs.log(.contract, .{ .company = company }, "[prisoner] {s} refuses your offer (2d6 = {d}) and is released", .{ try p.fullName(gs.allocator()), roll });
                }
            },
            .ransom_mia => if (gs.person(person_id)) |p| {
                if (p.status != .mia) return;
                const price = ransomPrice(p);
                try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = -price, .category = .event, .company = company, .note = "ransom for a missing pilot" });
                try gs.log(.contract, .{ .company = company }, "[missing] {s} ransomed back from {s} for {s} c-bills", .{ try p.fullName(gs.allocator()), p.faction, try types.moneyText(gs.allocator(), price) });
                bringHome(p, gs.clock.day_index);
            },
            .exchange_mia => if (gs.person(person_id)) |p| {
                if (p.status != .mia) return;
                // A prisoner of that house, held anywhere by the outfit.
                var traded: ?*@import("../domain/person.zig").Person = null;
                var pit = gs.people.iterator();
                while (pit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.status == .pow and std.mem.eql(u8, e.value_ptr.faction, p.faction)) {
                    traded = e.value_ptr;
                    break;
                };
                if (traded) |pow| {
                    pow.status = .released;
                    // Their pending prisoner decision goes with them.
                    var i: usize = 0;
                    while (i < gs.event_queue.pending.items.len) {
                        if (gs.event_queue.pending.items[i].person == pow.id) _ = gs.event_queue.pending.orderedRemove(i) else i += 1;
                    }
                    try gs.log(.contract, .{ .company = company }, "[missing] {s} traded home for {s}, a prisoner of {s}", .{ try p.fullName(gs.allocator()), try pow.fullName(gs.allocator()), p.faction });
                    bringHome(p, gs.clock.day_index);
                } else {
                    try gs.log(.contract, .{ .company = company }, "[missing] no prisoner of {s} to trade for {s} — written off", .{ p.faction, try p.fullName(gs.allocator()) });
                    try writeOffMissing(gs, p, company);
                }
            },
            .engagement => if (contract) |c| {
                // On station, or caught at the jump point on the way in.
                if (c.isRunning()) try @import("battle.zig").resolveEngagement(gs, c);
            },
            .seize_hull => if (company != .none) {
                // The most battered line hull the company has.
                var worst: ?*@import("../domain/unit.zig").Unit = null;
                var uit = gs.units.iterator();
                while (uit.next()) |e| {
                    const u = e.value_ptr;
                    if (!u.ownedByPlayer() or gs.companyOf(u.force) != company or !u.kind.isCombat() or u.isParked()) continue;
                    if (worst == null or u.conditionPct() < worst.?.conditionPct()) worst = u;
                }
                if (worst) |u| {
                    const key = u.chassis_key;
                    const id = u.id;
                    if (gs.person(u.pilot)) |p| p.assigned_force = company; // the pilot stays with you
                    gs.removeUnit(id);
                    gs.stats.hulls_lost += 1;
                    try gs.log(.contract, .{ .company = company }, "[betrayal] the employer's liaison takes {s} #{d} as collateral — gone from the books", .{ key, @intFromEnum(id) });
                }
            },
            // The contract's tempo. Revalidated here rather than
            // pre-checked by the screen — the fight that raised this may
            // have completed the contract before the answer came.
            .next_battle_in => |days| if (contract) |c| {
                if (c.status != .active) return;
                c.next_battle_day = gs.clock.day_index + days;
                try gs.log(.battle, .{ .company = company, .contract = c.id }, "[tempo] the company presses the advance — contact expected in {d} days", .{days});
            },
            // One more roll for everything left on the field.
            // Revalidated here — the hulls may have been won back or the
            // pilots ransomed while the decision sat.
            .recovery_push => {
                const battle = @import("battle.zig");
                const got = try battle.recoveryPush(gs, subject.battle, company);
                try gs.log(.battle, .{ .company = company, .contract = contract_id }, "[recovery] the company goes back onto the field: {d} hull(s) dragged out, {d} crew walked out{s}", .{
                    got.hulls, got.people,
                    if (got.mishap) " — and it cost somebody" else "",
                });
            },
            // Divide the haul the way the commander chose. The
            // wrecks were rolled when the fight ended and live in the
            // record, so this takes exactly what was offered.
            .take_salvage => |plan| if (contract) |c| {
                const battle = @import("battle.zig");
                const report = gs.battle_reports.find(subject.battle) orelse return;
                if (report.salvage.unclaimed_bv <= 0) return; // already divided
                const text = try battle.takeSalvage(gs, c, report.salvage.candidates, report.salvage.unclaimed_bv, plan);
                if (gs.battle_reports.findMut(subject.battle)) |r| {
                    r.salvage.items = text;
                    r.salvage.unclaimed_bv = 0;
                }
                try gs.log(.battle, .{ .company = company, .contract = contract_id }, "[salvage] the trucks are loaded: {s}", .{if (text.len > 0) text else "nothing the claim could reach"});
            },
            // The night's repairs, in the order chosen. Planned again
            // here from the live stores, by the function the inbox row
            // called — so what was offered is what the techs do.
            .field_repair => |order| try fieldRepairNight(gs, company, contract_id, order),
            .delay_arrival => |days| if (contract) |c| {
                if (c.status == .transit) {
                    if (c.arrive_day) |d| c.arrive_day = d + days;
                    try gs.log(.contract, .{ .company = company, .contract = c.id }, "[transit] the company waits the raiders out — arrival {d} days later", .{days});
                }
            },
            .write_off_mia => if (gs.person(person_id)) |p| {
                if (p.status != .mia) return;
                try writeOffMissing(gs, p, company);
            },
            .field_stock => |fs| {
                const site: types.Site = if (company != .none) .{ .company = company } else gs.defaultSite();
                // Trucks have finite room: what does not fit is left on the dock.
                const room: u32 = if (sites.siteCapacityTons(gs, site)) |cap| cap -| sites.siteTons(gs, site) else fs.qty;
                const qty = @min(@as(u32, fs.qty), room);
                if (qty > 0) try gs.addStock(site, fs.key, qty);
            },
        }
    }
}

/// A player person leaves after their notice: status by service length
/// (a retirement from `retire_tenure_months`, else a resignation), seats
/// vacated and the full payout posted (`personnel.depart`); optionally the
/// halls are asked for a replacement in the same role. A resignation is
/// recruited by the rival company on the person's world
/// (`rivals.recruitingCompanyOn` of `posture.personWorld`;
/// docs/p5d-conflict-world-design.md §L, CR1-CR5) and the departure line
/// names it; no company state moves. The departure line is prepared before
/// `depart`, so a failure up to and including the departure leaves the
/// campaign unchanged (rules 11-12).
fn letGo(gs: *GameState, person_id: types.PersonId, replace: bool) !void {
    const p = gs.person(person_id) orelse return;
    if (p.status != .active) return;
    const t = @import("../domain/tuning.zig").t.person;
    const day = gs.clock.day_index;
    const alloc = gs.allocator();
    const retiring = p.tenureMonths(day) >= t.retire_tenure_months;
    const company = gs.companyOf(p.assigned_force);
    const payout = personnel.severanceOwed(gs, person_id, types.full_bp);
    const recruiter: ?types.MercCompanyId = if (retiring) null else if (posture.personWorld(gs, p)) |world| try rivals.recruitingCompanyOn(gs, world) else null;
    const joins: []const u8 = if (recruiter) |id| try std.fmt.allocPrint(alloc, " to join {s}", .{gs.merc_companies.getPtr(id).?.unit_name}) else "";
    const paid_out: []const u8 = if (payout > 0) try std.fmt.allocPrint(alloc, " — {s} c-bills paid out for {d} years' service", .{ try types.moneyText(alloc, payout), p.tenureMonths(day) / types.months_per_year }) else "";
    const line = try gs.prepareLog(.rotation, .{ .company = company, .hq = p.posted_hq }, "[turnover] {s} ({s}) {s}{s}{s}", .{ try p.fullName(alloc), @tagName(p.role), if (retiring) "retires" else "resigns", joins, paid_out });
    const paid = try personnel.depart(gs, person_id, if (retiring) .retired else .resigned, types.full_bp, if (retiring) "retirement payout" else "severance");
    // Only a player person is given notice (`medical.runMonthlyTurnover`),
    // and `depart` pays a player person exactly the quote the line names.
    std.debug.assert(paid == payout);
    gs.commitLog(line);
    if (!replace) return;
    for (gs.candidates.items) |cand| if (cand.spec.role == p.role) {
        const r = @import("commands.zig").execute(gs, .{ .hire_candidate = cand.id }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const reason: []const u8 = switch (err) {
                error.NoSuchCandidate => "no matching candidate on the hiring halls",
                error.InsufficientTreasury => "the outfit cannot cover the signing bonus",
                else => "the hire could not be completed",
            };
            try gs.log(.rotation, .{ .company = company }, "[turnover] no replacement hired: {s}", .{reason});
            return;
        };
        if (gs.person(r.hired)) |np| {
            np.assigned_force = company;
            try gs.log(.rotation, .{ .company = company }, "[turnover] {s} hired from the hall to replace them — assign a seat", .{try np.fullName(gs.allocator())});
        }
        return;
    };
    try gs.log(.rotation, .{ .company = company }, "[turnover] no {s} on the hiring halls to replace them — hire when one walks in", .{@tagName(p.role)});
}

/// What a house asks, or pays, for a pilot by experience
/// (`tuning.contract.ransom_*`).
pub fn ransomPrice(p: *const @import("../domain/person.zig").Person) types.CBills {
    const t = @import("../domain/tuning.zig").t.contract;
    return switch (p.experience()) {
        .green => t.ransom_green,
        .regular => t.ransom_regular,
        .veteran => t.ransom_veteran,
        .elite => t.ransom_elite,
    };
}

/// A missing pilot walks out under their own power: home, and
/// the inbox decision about ransoming them goes with them — it is about
/// somebody who is no longer missing.
pub fn walkOut(gs: *GameState, p: *@import("../domain/person.zig").Person, company: types.ForceId) !void {
    try gs.log(.contract, .{ .company = company }, "[missing] {s} walks out of {s} lines and rejoins the company", .{ try p.fullName(gs.allocator()), p.faction });
    bringHome(p, gs.clock.day_index);
    var i: usize = 0;
    while (i < gs.event_queue.pending.items.len) {
        const ev = gs.event_queue.pending.items[i];
        if (ev.kind == .mia_held and ev.person == p.id) _ = gs.event_queue.pending.orderedRemove(i) else i += 1;
    }
}

/// A missing pilot comes home: back on the books, still nursing
/// whatever wound they walked away with, seat to be reassigned.
fn bringHome(p: *@import("../domain/person.zig").Person, day: u32) void {
    _ = day;
    var open = false;
    for (p.injuries.items) |inj| if (!inj.healed) {
        open = true;
    };
    p.status = if (open) .wounded else .active;
    p.faction = "";
    p.morale = @min(p.morale, 40);
}

/// Missing, presumed dead.
fn writeOffMissing(gs: *GameState, p: *@import("../domain/person.zig").Person, company: types.ForceId) !void {
    p.status = .kia;
    gs.stats.people_kia += 1;
    const t = @import("../domain/tuning.zig").t.loss;
    applyToCompany(gs, company, .morale, t.mia_morale);
    try gs.log(.contract, .{ .company = company }, "[missing] {s}, held by {s}, is written off — missing, presumed dead (company morale {d})", .{ try p.fullName(gs.allocator()), p.faction, t.mia_morale });
}

/// The missing-pilot decision: ransom, trade a prisoner, or write
/// them off. The default spends nothing.
pub fn miaEntry() Entry {
    return .{ .kind = .mia_held, .log = "was left behind on a lost field and is held by the enemy — pay the ransom, trade a prisoner of theirs, or write them off", .options = &.{
        .{ .label = "Pay the ransom", .effects = &.{.ransom_mia} },
        .{ .label = "Trade a prisoner of their house (if you hold one)", .effects = &.{.exchange_mia} },
        .{ .label = "Write them off", .effects = &.{.write_off_mia} },
    }, .default_choice = 2 };
}

/// Queue the missing-pilot decision. No contract on the event, so
/// the answer never hardens into a standing order: every pilot is asked for.
pub fn queueMissing(gs: *GameState, person_id: types.PersonId, company: types.ForceId) !void {
    const e = miaEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .mia_held,
        .company = company,
        .person = person_id,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days * 2,
    });
}

/// The tempo decision: the field is held and the enemy is off
/// balance. Press, and the next contact comes in days rather than weeks —
/// the employer sees initiative, but the company fights it unrepaired,
/// unrearmed and unslept. Consolidate, and the troops get a night off the
/// line. The numbers live in `tuning.battle`, once.
pub fn pressEntry() Entry {
    const t = tuning.battle;
    return .{ .kind = .press_or_consolidate, .log = "the field is held and the enemy is falling back — press the advance, or consolidate and put the company back together", .options = &.{
        .{ .label = "Press the advance", .effects = &.{ .{ .next_battle_in = @intCast(t.press_gap_days) }, .{ .score = t.press_score }, .{ .fatigue = t.press_fatigue }, .{ .escalation = t.press_escalation } } },
        .{ .label = "Consolidate — repair, rearm, rest", .effects = &.{ .{ .morale = t.consolidate_morale }, .{ .escalation = t.consolidate_escalation } } },
    }, .default_choice = 1 };
}

/// Ask for the tempo after a field held. Garrison work has no
/// front to press, and a contract the fight just completed has no next
/// engagement to schedule — neither asks.
pub fn queuePress(gs: *GameState, c: *const contract_mod.Contract) !void {
    if (c.status != .active or c.kind.isGarrisonClass()) return;
    const e = pressEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .press_or_consolidate,
        .contract = c.id,
        .company = c.assigned_company,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days,
    });
    try gs.log(.decision, .{ .company = c.assigned_company, .contract = c.id }, "[tempo] DECISION: {s}", .{e.log});
}

/// Go back for the downed: the field is lost and hulls and
/// people are still out there. The numbers live in `tuning.loss`, once;
/// `battle.recoveryPush` is the rule this option triggers.
pub fn pushEntry() Entry {
    return .{ .kind = .recovery_push, .log = "hulls and crew are still out there on ground the enemy now holds — go back for them tonight, or let them go", .options = &.{
        .{ .label = "Go back for them tonight", .effects = &.{.recovery_push} },
        .{ .label = "Let them go", .effects = &.{} },
    }, .default_choice = 1 };
}

/// Ask whether to go back, after a field that cost hulls or people.
/// Nothing left out there, nothing to ask.
pub fn queueRecoveryPush(gs: *GameState, c: *const contract_mod.Contract, battle: types.BattleId) !void {
    if (c.status != .active) return;
    const e = pushEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .recovery_push,
        .contract = c.id,
        .company = c.assigned_company,
        .battle = battle,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days,
    });
    try gs.log(.decision, .{ .company = c.assigned_company, .contract = c.id }, "[recovery] DECISION: {s}", .{e.log});
}

/// How the salvage claim is spent. The labels are fixed so the
/// store can rebuild them from the kind; what is actually on offer comes
/// from the battle's record, which the inbox row shows alongside.
pub fn salvageEntry() Entry {
    return .{ .kind = .salvage_priority, .log = "the claim will not stretch to everything worth dragging home — decide what the trucks take", .options = &.{
        .{ .label = "The biggest wreck it reaches", .effects = &.{.{ .take_salvage = .heaviest }} },
        .{ .label = "As many wrecks as it reaches", .effects = &.{.{ .take_salvage = .most_hulls }} },
        .{ .label = "No wrecks — spares and armour", .effects = &.{.{ .take_salvage = .parts_only }} },
    }, .default_choice = 1 };
}

/// Ask how to divide a haul, after a field held.
pub fn queueSalvage(gs: *GameState, c: *const contract_mod.Contract, battle: types.BattleId) !void {
    // Allow queueing even on a completed contract when the held-field salvage
    // is still pending — the contract can complete and leave salvage in the
    // same engagement (P3e.5b-3b).
    const pending = if (gs.battle_reports.find(battle)) |r| r.held_field and r.salvage.unclaimed_bv > 0 else false;
    if (c.status != .active and !pending) return;
    const e = salvageEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .salvage_priority,
        .contract = c.id,
        .company = c.assigned_company,
        .battle = battle,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days,
    });
    try gs.log(.decision, .{ .company = c.assigned_company, .contract = c.id }, "[salvage] DECISION: {s}", .{e.log});
}

/// Field repair priority: the pooled hours and the field armour
/// will not stretch over all the damage. The labels are fixed so the store
/// can rebuild them from the kind; what each order actually does comes
/// from `maintenance.repairPlan`, which the inbox row shows alongside.
pub fn repairEntry() Entry {
    return .{ .kind = .field_repair, .log = "the hours and the armour will not stretch over all the damage — decide whose hull the techs take first", .options = &.{
        .{ .label = "Worst-hit first", .effects = &.{.{ .field_repair = .worst_first }} },
        .{ .label = "Spread the plating", .effects = &.{.{ .field_repair = .spread }} },
        .{ .label = "Heaviest first", .effects = &.{.{ .field_repair = .heaviest_first }} },
    }, .default_choice = 1 };
}

/// The night after a fight: ask whose hull comes first when the
/// orders give different results; otherwise the techs just work the one
/// way there is. A contract the fight completed asks nothing either — the
/// company still patches up, spread.
pub fn queueFieldRepair(gs: *GameState, c: *const contract_mod.Contract, battle: types.BattleId) !void {
    const company = c.assigned_company;
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const scratch = arena.allocator();
    const needs = try maintenance.repairNeeds(gs, scratch, company);
    if (needs.len == 0) return;
    const budget = try maintenance.repairBudget(gs, scratch, company, needs);
    if (c.status == .active and try maintenance.repairWorthAsking(scratch, needs, budget)) {
        const e = repairEntry();
        try gs.event_queue.push(gs.allocator(), .{
            .day = gs.clock.day_index,
            .kind = .field_repair,
            .contract = c.id,
            .company = company,
            .battle = battle,
            .options = e.options,
            .default_choice = e.default_choice,
            .deadline_day = gs.clock.day_index + decision_window_days,
        });
        try gs.log(.decision, .{ .company = company, .contract = c.id }, "[repair] DECISION: {s}", .{e.log});
        return;
    }
    try fieldRepairNight(gs, company, c.id, .spread);
}

/// Carry out the night's repairs and log what they did.
fn fieldRepairNight(gs: *GameState, company: types.ForceId, contract: types.ContractId, order: types.RepairOrder) !void {
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const plan = try maintenance.repairPush(gs, arena.allocator(), company, order);
    if (plan.hours == 0 and plan.armor_tons == 0) return;
    try gs.log(.construction, .{ .company = company, .contract = contract }, "[repair] the techs work the night through: {s}", .{try maintenance.pushSummary(arena.allocator(), plan)});
}

/// The prisoner decision: ransom, release, or recruit.
pub fn prisonerEntry() Entry {
    return .{ .kind = .prisoner_held, .log = "is held prisoner by the company — ransom to their house, release for goodwill, or offer them a contract", .options = &.{
        .{ .label = "Ransom them to their house", .effects = &.{.ransom_prisoner} },
        .{ .label = "Release them (+2 standing with their house)", .effects = &.{.release_prisoner} },
        .{ .label = "Offer them a contract (loyalty roll)", .effects = &.{.recruit_prisoner} },
    }, .default_choice = 1 };
}

/// Queue the prisoner decision for a captive.
pub fn queuePrisoner(gs: *GameState, person_id: types.PersonId, company: types.ForceId) !void {
    const e = prisonerEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .prisoner_held,
        .company = company,
        .person = person_id,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + decision_window_days * 2,
    });
}

/// The notice decision: keep them or let them go.
pub fn noticeEntry() Entry {
    return .{ .kind = .notice_given, .log = "hands in notice — morale or fatigue has worn them down", .options = &.{
        .{ .label = "A raise (+25% for good)", .effects = &.{.{ .raise_pct = 25 }} },
        .{ .label = "A retention bonus (3 months' pay, once)", .effects = &.{.{ .retention_bonus_months = 3 }} },
        .{ .label = "Let them go and hire a replacement from the hall", .effects = &.{.replace_from_hall} },
        .{ .label = "Let them go", .effects = &.{.let_go} },
    }, .default_choice = 3 };
}

/// Queue the notice decision for a person unless one is already pending.
pub fn queueNotice(gs: *GameState, person_id: types.PersonId) !void {
    for (gs.event_queue.pending.items) |ev| if (ev.person == person_id and ev.needsDecision()) return;
    const p = gs.person(person_id) orelse return;
    const e = noticeEntry();
    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .notice_given,
        .company = gs.companyOf(p.assigned_force),
        .person = person_id,
        .options = e.options,
        .default_choice = e.default_choice,
        .deadline_day = gs.clock.day_index + notice_window_days,
    });
    const loyal = try p.loyalty(gs.clock.day_index).text(gs.allocator());
    try gs.log(.decision, .{ .company = gs.companyOf(p.assigned_force), .hq = p.posted_hq }, "[turnover] DECISION: {s} ({s}, {s} c-bills/mo, morale {d}, fatigue {d}{s}{s}) hands in notice — raise, bonus, replace, or let go (inbox, {d} days)", .{
        try p.fullName(gs.allocator()), @tagName(p.role), try types.moneyText(gs.allocator(), p.monthlySalary()), p.morale, p.fatigue, if (loyal.len > 0) ", despite: " else "", loyal, notice_window_days,
    });
}

const PersonStat = enum { morale, fatigue, xp };

pub fn applyToCompany(gs: *GameState, company: types.ForceId, stat: PersonStat, delta: i32) void {
    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active or !toe.personInCompany(gs, p, company)) continue;
        switch (stat) {
            .morale => p.addMorale(delta),
            .fatigue => p.addFatigue(delta),
            .xp => p.xp += @intCast(delta),
        }
    }
}

/// Which echelon an event's wear lands on: the line lances that stand in
/// the way of raids, or the support train (trucks, ambulances, salvage
/// rigs) that sits in the rear and only gets hit when the convoy does.
pub const Echelon = enum { line, support };

fn inEchelon(gs: *GameState, u: *const unit_mod.Unit, which: Echelon) bool {
    const f = gs.force(u.force) orelse return false;
    return switch (which) {
        .line => f.isCombatLance(),
        .support => f.echelon == .support_lance and u.kind != .infantry,
    };
}

/// Abstract wear from an event: armor loss, and on a bad roll a broken
/// slot. Line-lance hulls by default; the support echelon is in reserve
/// and is only touched by convoy events. Each draw picks among the
/// player's units in collection order, so another outfit's units never
/// change which hull a draw lands on.
pub fn damageRandomUnits(gs: *GameState, company: types.ForceId, n: u8, which: Echelon) void {
    var player_units: usize = 0;
    for (gs.units.values()) |*u| player_units += @intFromBool(u.ownedByPlayer());
    if (player_units == 0) return;
    var applied: u8 = 0;
    var attempts: u32 = 0;
    while (applied < n and attempts < 40) : (attempts += 1) {
        const u = nthPlayerUnit(gs, gs.rng.random(.events).uintLessThan(usize, player_units));
        if (gs.companyOf(u.force) != company or u.isParked()) continue;
        if (!inEchelon(gs, u, which)) continue;
        const wear = gs.rng.roll2d6(.events);
        u.armor_pct -|= wear * 3;
        if (wear >= 10 and u.slots.items.len > 0) {
            const slot = &u.slots.items[gs.rng.random(.events).uintLessThan(usize, u.slots.items.len)];
            if (slot.condition == .ok) slot.condition = .damaged;
        }
        applied += 1;
    }
}

/// The player unit at position `index` among the player's units, in
/// `GameState.units` order; `index` is below their count.
fn nthPlayerUnit(gs: *GameState, index: usize) *unit_mod.Unit {
    var seen: usize = 0;
    for (gs.units.values()) |*u| {
        if (!u.ownedByPlayer()) continue;
        if (seen == index) return u;
        seen += 1;
    }
    unreachable;
}

test "event wear draws among the player's units only: another outfit's units change neither which hull a draw lands on nor themselves" {
    // ARCHITECTURE.md §5 "Ownership". Twin A holds another outfit's units
    // (`ForeignOutfitForTest`), twin B only advanced its counters; the same
    // draws must wear the same hulls in both.
    const digest = @import("digest.zig");
    const campaign_scripts = @import("campaign_scripts.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 7805 }), GameState.init(std.testing.allocator, .{ .seed = 7805 }) };
    defer for (&twins) |*g| g.deinit();
    var co: types.ForceId = .none;
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "E", .origin = .CC, .profession = .paymaster } });
        co = (try commands.execute(g, .{ .new_company = "Alpha" })).created_force;
    }
    const fx = try campaign_scripts.ForeignOutfitForTest.insert(&twins[0]);
    _ = campaign_scripts.ForeignOutfitForTest.reserve(&twins[1]);
    const inserted = fx.hash(&twins[0]);
    for (&twins) |*g| for (0..30) |_| {
        damageRandomUnits(g, co, 2, .line);
        damageRandomUnits(g, co, 1, .support);
    };
    try std.testing.expectEqual(inserted, fx.hash(&twins[0]));
    fx.remove(&twins[0]);
    try std.testing.expectEqual(digest.stateHash(&twins[1]), digest.stateHash(&twins[0]));
}

test "event wear lands on the line lances; only convoy events touch the support train" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 2025 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "E", .origin = .CC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    for (0..30) |_| damageRandomUnits(&gs, co, 2, .line);
    var uit = gs.units.iterator();
    var line_worn: u32 = 0;
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (gs.companyOf(u.force) != co) continue;
        if (inEchelon(&gs, u, .support)) {
            try std.testing.expectEqual(@as(u8, 100), u.armor_pct);
        } else if (u.armor_pct < 100) line_worn += 1;
    }
    try std.testing.expect(line_worn > 0);
    damageRandomUnits(&gs, co, 3, .support);
    var support_worn: u32 = 0;
    uit = gs.units.iterator();
    while (uit.next()) |e| if (inEchelon(&gs, e.value_ptr, .support) and e.value_ptr.armor_pct < 100) {
        support_worn += 1;
    };
    try std.testing.expect(support_worn > 0);
}

test "auto events apply, decisions queue with deadlines, defaults fire" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);

    // Hand-plant an active garrison contract.
    const co = try gs.createForce("Alpha", .company, .none);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });

    // Roll many months: the log fills, and some decisions hit the inbox.
    for (0..24) |_| try rollMonthly(&gs);
    try std.testing.expect(gs.event_log.items.len >= 24);

    if (gs.event_queue.pending.items.len > 0) {
        const before = gs.event_queue.pending.items.len;
        // Answer one by hand...
        try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 0);
        try std.testing.expectEqual(before - 1, gs.event_queue.pending.items.len);
        // ...and let the rest hit their deadlines: inbox drains, log notes it.
        gs.clock.day_index += decision_window_days + 1;
        try expireDue(&gs);
        try std.testing.expectEqual(@as(usize, 0), gs.event_queue.pending.items.len);
    }
}

test "effects change real state: cash, reputation, score, spares" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 43 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;

    try applyEffects(&gs, &.{
        .{ .cash_monthly_pct = 50 }, .{ .reputation = 2 }, .{ .score = 3 }, .{ .parts_windfall = 2 },
    }, c);
    // Field cash lands in the company's local funds, not home.
    try std.testing.expectEqual(@as(i64, 150_000), gs.force(co).?.local_funds); // +50% of 300k
    try std.testing.expectEqual(@as(i64, 10_000_000), gs.funds);
    try std.testing.expectEqual(@as(i32, 2), gs.reputation);
    try std.testing.expectEqual(@as(i32, 3), c.score);
    // Weapons stay with the company; structural parts are crated home.
    try std.testing.expectEqual(@as(u32, 2), gs.stockCount(.{ .company = co }, "mlas"));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .company = co }, "comp_arm"));
    var crated: u32 = gs.stockCount(gs.defaultSite(), "comp_arm"); // no HQ in this test → the outfit depot
    for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, "comp_arm") and o.dest == .hq and o.status == .in_transit) {
        crated += o.quantity;
    };
    try std.testing.expectEqual(@as(u32, 2), crated);
}

test "the black market and a salvage dispute move standing and field stock" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1222 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    gs.force(co).?.local_funds = 200_000;
    const bm = entryForKind(.black_market_contact).?;
    const before = gs.stockCount(.{ .company = co }, "ammo_lrm");
    try applyEffects(&gs, bm.options[0].effects, c); // buy
    try std.testing.expect(gs.stockCount(.{ .company = co }, "ammo_lrm") > before);
    try std.testing.expectEqual(@as(i32, -2), gs.standing("LC"));
    try std.testing.expectEqual(@as(i64, 140_000), gs.force(co).?.local_funds);
    const sd = entryForKind(.salvage_dispute).?;
    try applyEffects(&gs, sd.options[0].effects, c); // hand it over
    try std.testing.expectEqual(@as(i32, 1), gs.standing("LC"));
    try applyEffects(&gs, sd.options[2].effects, c); // stand firm
    try std.testing.expectEqual(@as(i32, -3), gs.standing("LC"));
    try std.testing.expectEqual(@as(i32, -1), c.score);
    // Both kinds are in a deck the rollers reach.
    try std.testing.expect(combatDeck(8).kind == .salvage_dispute);
    try std.testing.expect(weeklyDeck(false, 9).kind == .black_market_contact);
}

/// A campaign with the starter company on an active raid contract, and
/// `standing` with its employer (a fixture for the cost owner's tests).
fn costFixtureForTest(gs: *GameState, standing: i32) !*contract_mod.Contract {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .escalation_clock = 6,
    });
    if (standing != 0) _ = try gs.adjustStanding("LC", standing);
    return gs.contracts.getPtr(@enumFromInt(1)).?;
}

test "the cost owner applies each cost in the subset as the deck's effects always did" {
    const digest = @import("digest.zig");
    const costs = [_]events.Effect{ .{ .cash = -30_000 }, .{ .supply_loss = 12_000 }, .{ .score = -2 }, .{ .morale = -3 }, .{ .fatigue = 4 }, .{ .employer_standing = -2 }, .{ .escalation = -9 }, .{ .escalation = 5 } };
    for (costs) |cost| {
        var deck = GameState.init(std.testing.allocator, .{ .seed = 6101 });
        defer deck.deinit();
        var owner = GameState.init(std.testing.allocator, .{ .seed = 6101 });
        defer owner.deinit();
        const dc = try costFixtureForTest(&deck, 0);
        const oc = try costFixtureForTest(&owner, 0);
        try applyEffects(&deck, &.{cost}, dc);
        const prepared = try prepareCosts(&owner, &.{cost}, oc, oc.assigned_company);
        commitCosts(&owner, &prepared);
        try std.testing.expectEqual(digest.stateHash(&deck), digest.stateHash(&owner));
    }
    // Each lands where the rule says.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6102 });
    defer gs.deinit();
    const c = try costFixtureForTest(&gs, 0);
    const co = c.assigned_company;
    const funds = gs.force(co).?.local_funds;
    const vp = c.victory_points;
    const prepared = try prepareCosts(&gs, &.{ .{ .cash = -30_000 }, .{ .supply_loss = 12_000 }, .{ .score = -2 }, .{ .escalation = -9 } }, c, co);
    commitCosts(&gs, &prepared);
    try std.testing.expectEqual(funds - 42_000, gs.force(co).?.local_funds);
    try std.testing.expectEqual(@as(i32, -2), c.score);
    try std.testing.expectEqual(vp - 2 * tuning.contract.vp_per_score, c.victory_points);
    try std.testing.expectEqual(@as(u16, 0), c.escalation_clock); // relief never below 0
    const ledger = gs.ledger.transactions.items;
    try std.testing.expectEqual(finance_mod_for_test.Category.event, ledger[ledger.len - 2].category);
    try std.testing.expectEqual(finance_mod_for_test.Category.supplies, ledger[ledger.len - 1].category);
}

const finance_mod_for_test = @import("../econ/finance.zig");

test "standing moves in one batch clamp one after another, each logged" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6103 });
    defer gs.deinit();
    const c = try costFixtureForTest(&gs, 99);
    const logs = gs.event_log.items.len;
    const before = @import("digest.zig").stateHash(&gs);
    const prepared = try prepareCosts(&gs, &.{ .{ .employer_standing = 5 }, .{ .employer_standing = -5 } }, c, c.assigned_company);
    // Preparing changes nothing.
    try std.testing.expectEqual(before, @import("digest.zig").stateHash(&gs));
    commitCosts(&gs, &prepared);
    // +5 clamps at 100, then −5: 95, not the 99 a summed delta would leave.
    try std.testing.expectEqual(@as(i32, 95), gs.standing("LC"));
    try std.testing.expectEqual(logs + 2, gs.event_log.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[logs].text, "[standing] LC +5 → 100"));
    try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[logs + 1].text, "[standing] LC −5 → 95"));
}

test "automatic events never move money, stock or hulls — those are decisions" {
    var roll: u8 = 2;
    while (roll <= 12) : (roll += 1) {
        const decks = [_]Entry{ garrisonDeck(roll), combatDeck(roll), weeklyDeck(true, roll), weeklyDeck(false, roll) };
        for (decks) |e| {
            if (e.options.len > 0) continue;
            for (e.auto_effects) |fx| switch (fx) {
                .fatigue, .morale, .xp_all, .score, .reputation, .employer_standing => {},
                .cash, .cash_monthly_pct, .supply_loss, .parts_windfall, .field_stock, .damage_random_units, .damage_convoy_units, .raise_pct, .retention_bonus_months, .let_go, .replace_from_hall, .ransom_prisoner, .release_prisoner, .recruit_prisoner, .ransom_mia, .exchange_mia, .write_off_mia, .engagement, .seize_hull, .delay_arrival, .next_battle_in, .recovery_push, .take_salvage, .field_repair, .escalation => {
                    std.debug.print("auto event {s} carries a player-facing effect\n", .{@tagName(e.kind)});
                    return error.TestUnexpectedResult;
                },
            };
        }
    }
}

test "letGo propagates OutOfMemory from the replacement hire and hires no one" {
    // `outer` owns every byte the campaign arena ever hands out, so
    // detaching the arena's own headroom tracking below cannot leak.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 1225 });
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    // Hired today: zero tenure, zero severance, so `depart`'s unconditional
    // status/seat change (below) is the only thing it touches — nothing
    // moves money before the replacement hire is even attempted.
    const pilot = try gs.hirePerson("A", "Departing", .mekwarrior);
    // A replacement on the hall in the departing pilot's own role, at no
    // signing bonus, so a successful hire would also move no money before
    // `hirePerson` — isolating the failure to that one call.
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = gs.seat(), .spec = @import("../gen/person_gen.zig").generate(&gs.rng, .market, .mekwarrior), .asking_bonus = 0, .listed_day = 0, .expires_day = 400 });
    gs.next_candidate_id += 1;
    const candidates_before = gs.candidates.items.len;
    const people_before = gs.people.count();
    const funds_before = gs.funds;
    const events_before = gs.event_log.items.len;

    // Discard the arena's spare headroom and fail every further allocation
    // (calibrated: 850 bytes holds the prepared departure line and fails
    // inside the replacement `hire_candidate` call itself, through
    // `hireFromSpec`/`state.hirePerson`): the replacement hire's own OOM
    // must surface as OutOfMemory and hire no one, not be caught and logged
    // as "no replacement hired".
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    const buf = try std.testing.allocator.alloc(u8, 850);
    defer std.testing.allocator.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    gs.arena.child_allocator = fba.allocator();

    try std.testing.expectError(error.OutOfMemory, letGo(&gs, pilot, true));

    // The departure and its prepared line commit before the replacement
    // hire is attempted, so the pilot has resigned and exactly one line
    // (the departure) is logged: no "hired from the hall" and no "no
    // replacement hired" line, since the OOM reaches neither log call.
    try std.testing.expectEqual(@import("../domain/person.zig").Status.resigned, gs.person(pilot).?.status);
    try std.testing.expectEqual(events_before + 1, gs.event_log.items.len);
    // What the replacement hire's own OOM must not do: consume the
    // candidate, create a new person, or move money.
    try std.testing.expectEqual(candidates_before, gs.candidates.items.len);
    try std.testing.expectEqual(people_before, gs.people.count());
    try std.testing.expectEqual(funds_before, gs.funds);
}

test "letGo logs a human-readable reason when the replacement hire is refused, never the raw error name" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1225 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const pilot = try gs.hirePerson("A", "Departing", .mekwarrior);
    // A replacement candidate exists in the departing pilot's role, but
    // the signing bonus exceeds the outfit's treasury.
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = gs.seat(), .spec = @import("../gen/person_gen.zig").generate(&gs.rng, .market, .mekwarrior), .asking_bonus = 500_000, .listed_day = 0, .expires_day = 400 });
    gs.next_candidate_id += 1;
    gs.funds = 0;

    try letGo(&gs, pilot, true);

    const last = gs.event_log.items[gs.event_log.items.len - 1].text;
    try std.testing.expect(std.mem.indexOf(u8, last, "the outfit cannot cover the signing bonus") != null);
    try std.testing.expect(std.mem.indexOf(u8, last, "InsufficientTreasury") == null);
}

/// A player company idling afield on the world keyed `world_key` with one
/// mekwarrior surnamed `last` in it, recruited `tenure_months` before today.
/// Returns the mekwarrior.
fn pilotAfieldForTest(gs: *GameState, world_key: []const u8, last: []const u8, tenure_months: u32) !types.PersonId {
    const co = try gs.createForce(last, .company, .none);
    gs.force(co).?.location_planet = world_key;
    const id = try gs.hirePerson("A", last, .mekwarrior);
    gs.person(id).?.assigned_force = co;
    gs.person(id).?.recruited_day = gs.clock.day_index - tenure_months * types.days_per_month;
    return id;
}

test "a recruited resignation leaves the full campaign digest unchanged on every allocation failure, and on success resigns, pays and names the company" {
    const digest = @import("digest.zig");
    var failed = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        // `outer` owns every byte the campaign arena hands out, so
        // detaching the arena's headroom tracking below cannot leak.
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = 1225, .start_funds = 1_000_000 });
        const seat = try founding.createCommander(&gs, "T", .LC, .paymaster);
        try std.testing.expect(!std.mem.eql(u8, gs.hqs.get(seat).?.planet_key, "terra"));
        // Two years' service: a resignation that owes severance.
        gs.clock.day_index = 2 * types.months_per_year * types.days_per_month;
        _ = try rivals.basedMercCompanyForTest(&gs, "Test Raiders", "terra");
        const pilot = try pilotAfieldForTest(&gs, "terra", "Departing", 2 * types.months_per_year);
        const owed = personnel.severanceOwed(&gs, pilot, types.full_bp);
        try std.testing.expect(owed > 0);
        const funds = gs.funds;
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (letGo(&gs, pilot, false)) |_| {
            try std.testing.expectEqual(@import("../domain/person.zig").Status.resigned, gs.person(pilot).?.status);
            try std.testing.expectEqual(funds - owed, gs.funds);
            const line = gs.event_log.items[gs.event_log.items.len - 1].text;
            try std.testing.expect(std.mem.indexOf(u8, line, "[turnover] A Departing (mekwarrior) resigns to join Test Raiders — ") != null);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed = true;
        }
    }
    try std.testing.expect(failed);
}

/// The `[turnover]` departure line logged from `from` on that names `who`.
fn departureLineForTest(gs: *const GameState, from: usize, who: []const u8) ?[]const u8 {
    for (gs.event_log.items[from..]) |e| {
        if (std.mem.indexOf(u8, e.text, "[turnover] ") != null and std.mem.indexOf(u8, e.text, who) != null) return e.text;
    }
    return null;
}

test "a defaulted notice resigns a person to the company based on their world, and on a world with none the line is unchanged; a retirement is never recruited" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1225 });
    defer gs.deinit();
    const seat = try founding.createCommander(&gs, "T", .LC, .paymaster);
    for ([_][]const u8{ "terra", "vega" }) |w| try std.testing.expect(!std.mem.eql(u8, gs.hqs.get(seat).?.planet_key, w));
    // Six years in: the veteran's service reaches retirement, the others'
    // two years owe severance short of it.
    gs.clock.day_index = 6 * types.months_per_year * types.days_per_month;
    const on_terra = try pilotAfieldForTest(&gs, "terra", "Atwood", 2 * types.months_per_year);
    const on_vega = try pilotAfieldForTest(&gs, "vega", "Brandt", 2 * types.months_per_year);
    const veteran = try pilotAfieldForTest(&gs, "terra", "Veteran", 6 * types.months_per_year);
    const raiders = try rivals.basedMercCompanyForTest(&gs, "Test Raiders", "terra");
    // Two unequal worlds: the one company is based and stands on terra,
    // none on vega.
    try std.testing.expectEqual(@as(usize, 1), gs.merc_companies.count());
    try std.testing.expectEqualStrings("terra", (try rivals.mercCompanyBaseWorld(&gs, raiders)).key);
    try std.testing.expectEqualStrings("terra", (try rivals.mercCompanyCurrentWorld(&gs, raiders)).key);
    try std.testing.expect(gs.person(veteran).?.tenureMonths(gs.clock.day_index) >= @import("../domain/tuning.zig").t.person.retire_tenure_months);
    var owed: types.CBills = 0;
    for ([_]types.PersonId{ on_terra, on_vega, veteran }) |id| {
        try std.testing.expect(personnel.severanceOwed(&gs, id, types.full_bp) > 0);
        owed += personnel.severanceOwed(&gs, id, types.full_bp);
        try queueNotice(&gs, id);
    }
    // The three notices are all that can default.
    try std.testing.expectEqual(@as(usize, 3), gs.event_queue.pending.items.len);
    const companies = gs.merc_companies.values()[0];
    const funds = gs.funds;
    const from = gs.event_log.items.len;

    // Nobody answers: each notice defaults to "Let them go" at its deadline.
    gs.clock.day_index += notice_window_days;
    try expireDue(&gs);

    const Status = @import("../domain/person.zig").Status;
    try std.testing.expectEqual(Status.resigned, gs.person(on_terra).?.status);
    try std.testing.expectEqual(Status.resigned, gs.person(on_vega).?.status);
    try std.testing.expectEqual(Status.retired, gs.person(veteran).?.status);
    try std.testing.expectEqual(funds - owed, gs.funds);
    const al = gs.allocator();
    const paid_two_years = try std.fmt.allocPrint(al, " — {s} c-bills paid out for 2 years' service", .{try types.moneyText(al, personnel.severanceOwed(&gs, on_vega, types.full_bp))});
    const terra_line = departureLineForTest(&gs, from, "A Atwood").?;
    try std.testing.expect(std.mem.indexOf(u8, terra_line, "[turnover] A Atwood (mekwarrior) resigns to join Test Raiders — ") != null);
    const vega_line = departureLineForTest(&gs, from, "A Brandt").?;
    try std.testing.expect(std.mem.endsWith(u8, vega_line, try std.fmt.allocPrint(al, "[turnover] A Brandt (mekwarrior) resigns{s}", .{paid_two_years})));
    const veteran_line = departureLineForTest(&gs, from, "A Veteran").?;
    try std.testing.expect(std.mem.indexOf(u8, veteran_line, "[turnover] A Veteran (mekwarrior) retires — ") != null);
    try std.testing.expect(std.mem.indexOf(u8, veteran_line, "Test Raiders") == null);
    // The company is untouched: no person of the player's joins it.
    try std.testing.expectEqualDeep(companies, gs.merc_companies.values()[0]);
    for (gs.people.values()) |p| if (p.id == on_terra or p.id == on_vega or p.id == veteran) {
        try std.testing.expect(p.ownedByPlayer());
    };
}

test "letting a person go with a replacement through the command names a company only standing on their world, and the hall replaces them as without it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1225 });
    defer gs.deinit();
    const seat = try founding.createCommander(&gs, "T", .LC, .paymaster);
    for ([_][]const u8{ "dyev", "caph" }) |w| try std.testing.expect(!std.mem.eql(u8, gs.hqs.get(seat).?.planet_key, w));
    gs.clock.day_index = 2 * types.months_per_year * types.days_per_month;
    const pilot = try pilotAfieldForTest(&gs, "caph", "Departing", 2 * types.months_per_year);
    const co = gs.person(pilot).?.assigned_force;
    // Based on dyev, idling afield on caph, the pilot's world.
    const visitors = try rivals.basedMercCompanyForTest(&gs, "Visiting Lances", "dyev");
    gs.force(rivals.mercCompanyForce(&gs, visitors).?).?.location_planet = "caph";
    try std.testing.expectEqualStrings("dyev", (try rivals.mercCompanyBaseWorld(&gs, visitors)).key);
    try std.testing.expectEqualStrings("caph", (try rivals.mercCompanyCurrentWorld(&gs, visitors)).key);
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = gs.seat(), .spec = @import("../gen/person_gen.zig").generate(&gs.rng, .market, .mekwarrior), .asking_bonus = 0, .listed_day = 0, .expires_day = 10_000 });
    gs.next_candidate_id += 1;
    const people_before = gs.people.count();
    const owed = personnel.severanceOwed(&gs, pilot, types.full_bp);
    const funds = gs.funds;
    try queueNotice(&gs, pilot);
    const notice = gs.event_queue.pending.items[gs.event_queue.pending.items.len - 1].id;
    const from = gs.event_log.items.len;

    _ = try commands.execute(&gs, .{ .resolve_decision = .{ .event = notice, .choice = 2 } });

    try std.testing.expectEqual(@import("../domain/person.zig").Status.resigned, gs.person(pilot).?.status);
    try std.testing.expectEqual(funds - owed, gs.funds);
    try std.testing.expect(std.mem.indexOf(u8, departureLineForTest(&gs, from, "A Departing").?, "[turnover] A Departing (mekwarrior) resigns to join Visiting Lances — ") != null);
    // The replacement is hired into the departed pilot's company.
    try std.testing.expectEqual(people_before + 1, gs.people.count());
    const hired = gs.people.values()[gs.people.count() - 1];
    try std.testing.expectEqual(co, hired.assigned_force);
    try std.testing.expect(hired.ownedByPlayer());
    try std.testing.expect(departureLineForTest(&gs, from, "hired from the hall to replace them") != null);
}

test "a company based on a restless person's world changes no turnover roll: the same notices and the same .medical stream" {
    const medical = @import("medical.zig");
    var notices: [2]u32 = undefined;
    var noticed: [2][12]bool = undefined;
    var streams: [2][@import("rng.zig").Rng.state_len]u8 = undefined;
    for ([_]bool{ false, true }, 0..) |rival, k| {
        // The first `.medical` roll is a 2, under every difficulty's target,
        // so the pass queues at least one notice.
        var gs = GameState.init(std.testing.allocator, .{ .seed = @import("rng.zig").seedForFirstRoll(.medical, 2).? });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
        gs.clock.day_index = 2 * types.months_per_year * types.days_per_month;
        var pilots: [12]types.PersonId = undefined;
        for (&pilots) |*id| {
            id.* = try pilotAfieldForTest(&gs, "terra", "Restless", 2 * types.months_per_year);
            gs.person(id.*).?.morale = 0;
            gs.person(id.*).?.fatigue = 100;
        }
        if (rival) _ = try rivals.basedMercCompanyForTest(&gs, "Test Raiders", "terra");
        notices[k] = try medical.runMonthlyTurnover(&gs);
        for (pilots, 0..) |id, i| {
            noticed[k][i] = false;
            for (gs.event_queue.pending.items) |ev| if (ev.kind == .notice_given and ev.person == id) {
                noticed[k][i] = true;
            };
        }
        streams[k] = gs.rng.encode(.medical);
    }
    try std.testing.expect(notices[0] > 0);
    try std.testing.expectEqual(notices[0], notices[1]);
    try std.testing.expectEqual(noticed[0], noticed[1]);
    try std.testing.expectEqual(streams[0], streams[1]);
}

test "notice is a decision — a raise keeps them, letting go vacates the seat, replacing hires from the hall" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1225 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var pilot: types.PersonId = .none;
    var mek: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and pilot == .none) {
        pilot = e.value_ptr.pilot;
        mek = e.value_ptr.id;
    };
    try queueNotice(&gs, pilot);
    try queueNotice(&gs, pilot); // no duplicate
    try std.testing.expectEqual(@as(usize, 1), gs.event_queue.pending.items.len);
    const before = gs.person(pilot).?.monthlySalary();
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 0); // raise
    try std.testing.expect(gs.person(pilot).?.monthlySalary() > before);
    try std.testing.expectEqual(@import("../domain/person.zig").Status.active, gs.person(pilot).?.status);
    // Let go: the seat opens.
    try queueNotice(&gs, pilot);
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 3);
    try std.testing.expectEqual(@import("../domain/person.zig").Status.resigned, gs.person(pilot).?.status);
    try std.testing.expectEqual(types.PersonId.none, gs.unit(mek).?.pilot);
    // Replace: a mekwarrior on the hall is hired into the company.
    const other = gs.unit(gs.units.keys()[1]).?.pilot;
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = gs.seat(), .spec = @import("../gen/person_gen.zig").generate(&gs.rng, .market, .mekwarrior), .asking_bonus = 0, .listed_day = 0, .expires_day = 400 });
    gs.next_candidate_id += 1;
    const people_before = gs.people.count();
    try queueNotice(&gs, other);
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 2);
    try std.testing.expectEqual(people_before + 1, gs.people.count());
    try std.testing.expectEqual(co, gs.person(gs.people.keys()[gs.people.count() - 1]).?.assigned_force);
}

test "a prisoner can be ransomed, released for standing, or recruited on a loyalty roll" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1237 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const mk = struct {
        fn captive(g: *GameState, company: types.ForceId) !types.PersonId {
            const spec = @import("../gen/person_gen.zig").generate(&g.rng, .market, .mekwarrior);
            const pid = try personnel.hireFromSpec(g, spec);
            const p = g.person(pid).?;
            p.status = .pow;
            p.assigned_force = company;
            p.faction = "DC";
            try queuePrisoner(g, pid, company);
            return pid;
        }
    };
    // Ransom pays the company by experience.
    const a = try mk.captive(&gs, co);
    const funds_before = gs.force(co).?.local_funds;
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 0);
    try std.testing.expectEqual(@import("../domain/person.zig").Status.released, gs.person(a).?.status);
    try std.testing.expect(gs.force(co).?.local_funds > funds_before);
    // Release earns standing with their house.
    const b = try mk.captive(&gs, co);
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 1);
    try std.testing.expectEqual(@import("../domain/person.zig").Status.released, gs.person(b).?.status);
    try std.testing.expectEqual(@as(i32, 2), gs.standing("DC"));
    // Recruitment: over enough tries, someone joins and someone refuses.
    var joined = false;
    var refused = false;
    var tries: u32 = 0;
    while ((!joined or !refused) and tries < 40) : (tries += 1) {
        const c = try mk.captive(&gs, co);
        try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 2);
        switch (gs.person(c).?.status) {
            .active => joined = true,
            .released => refused = true,
            else => unreachable,
        }
    }
    try std.testing.expect(joined and refused);
    // Prisoners are not paid but do eat.
    const heads_before = toe.companyHeadcount(&gs, co);
    const payroll_before = treasury.monthlyPayroll(&gs, .player);
    _ = try mk.captive(&gs, co);
    try std.testing.expectEqual(heads_before + 1, toe.companyHeadcount(&gs, co));
    try std.testing.expectEqual(payroll_before, treasury.monthlyPayroll(&gs, .player));
}

test "a weekly decision cools down, and the same answer three times becomes a standing order" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 303 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    // A garrison contract on the books, active, so the weekly deck rolls.
    const cid: types.ContractId = @enumFromInt(900);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = gs.hqs.values()[0].planet_key,
        .status = .active,
        .assigned_company = co,
        .terms = .{ .length_months = 12, .base_pay_month = 100_000 },
    });
    const smuggler = weeklyDeck(true, 3);
    try std.testing.expectEqual(events.EventKind.smuggler_offer, smuggler.kind);

    // Answer "Send them away" (option 2) three times running: the fourth
    // offer resolves itself; the inbox stays empty.
    var seen: u32 = 0;
    var answered: u32 = 0;
    var day: u32 = 0;
    while (day < 5000 and answered < 3) : (day += 1) {
        gs.clock.day_index = day;
        try rollWeekly(&gs);
        for (gs.event_queue.pending.items) |ev| if (ev.kind == .smuggler_offer and ev.needsDecision()) {
            seen += 1;
            try resolveChoice(&gs, ev.id, 2);
            answered += 1;
            break;
        };
    }
    try std.testing.expectEqual(@as(u32, 3), answered);
    try std.testing.expectEqual(@as(u8, 3), gs.event_memory.get(.smuggler_offer).?.streak);
    // Cooldown held between the three: they were at least a quarter apart.
    try std.testing.expect(day >= 2 * tuning.contract.weekly_decision_cooldown_days);

    // From here the smuggler never reaches the inbox again …
    const log_before = gs.event_log.items.len;
    while (day < 20000) : (day += 1) {
        gs.clock.day_index = day;
        try rollWeekly(&gs);
        for (gs.event_queue.pending.items) |ev| try std.testing.expect(ev.kind != .smuggler_offer);
    }
    var standing_lines: u32 = 0;
    for (gs.event_log.items[log_before..]) |e| if (std.mem.indexOf(u8, e.text, "standing order") != null) {
        standing_lines += 1;
    };
    try std.testing.expect(standing_lines > 0);

    // … until the standing order is cleared.
    _ = try commands.execute(&gs, .{ .clear_standing_order = "smuggler_offer" });
    try std.testing.expectEqual(@as(u8, 0), gs.event_memory.get(.smuggler_offer).?.streak);
    try std.testing.expectError(commands.Error.NoSuchEvent, commands.execute(&gs, .{ .clear_standing_order = "no_such_thing" }));
}

test "a missing pilot is ransomed, traded for a prisoner of their house, or written off" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1203 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var pilots: [3]types.PersonId = undefined;
    var n: usize = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and n < 3) {
        pilots[n] = e.value_ptr.pilot;
        n += 1;
    };
    for (pilots) |pid| {
        _ = try personnel.depart(&gs, pid, .mia, 0, "");
        gs.person(pid).?.faction = "DC";
        try queueMissing(&gs, pid, co);
    }
    try std.testing.expectEqual(@as(usize, 3), gs.event_queue.pending.items.len);

    // Ransom: the outfit pays, they come home without a seat.
    const funds = gs.funds;
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 0);
    try std.testing.expect(gs.funds < funds);
    try std.testing.expect(gs.person(pilots[0]).?.status == .active);
    try std.testing.expectEqualStrings("", gs.person(pilots[0]).?.faction);

    // Trade: a Combine prisoner goes back, their decision with them.
    const spec = @import("../gen/person_gen.zig").generateWithBonus(&gs.rng, .events, .mekwarrior, 0);
    const pow = try personnel.hireFromSpec(&gs, spec);
    gs.person(pow).?.status = .pow;
    gs.person(pow).?.faction = "DC";
    try queuePrisoner(&gs, pow, co);
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 1);
    try std.testing.expect(gs.person(pilots[1]).?.status == .active);
    try std.testing.expect(gs.person(pow).?.status == .released);
    try std.testing.expectEqual(@as(usize, 1), gs.event_queue.pending.items.len); // the prisoner's own decision went too

    // Unanswered: written off at the deadline.
    gs.clock.day_index += decision_window_days * 2;
    try expireDue(&gs);
    try std.testing.expect(gs.person(pilots[2]).?.status == .kia);
}

test "betrayal can cost a hull; raiders at the jump point delay or fight an unescorted company" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1209 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 150_000,
        .enemy_lances = 2,
        .enemy_lance_bv = 3_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;

    // Betrayal: handing the hull over takes the most battered one off the books.
    const hulls_before = gs.units.count();
    try queueDecision(&gs, combatDeck(2), c, 2);
    try resolveChoice(&gs, gs.event_queue.pending.items[gs.event_queue.pending.items.len - 1].id, 0);
    try std.testing.expectEqual(hulls_before - 1, gs.units.count());

    // Interdiction: an unescorted company in transit meets raiders sooner or later.
    c.status = .transit;
    c.arrive_day = 30;
    var weeks: u32 = 0;
    while (gs.event_queue.pending.items.len == 0 and weeks < 200) : (weeks += 1) try rollInterdiction(&gs);
    try std.testing.expect(gs.event_queue.pending.items.len == 1);
    try std.testing.expectEqual(events.EventKind.jump_interdiction, gs.event_queue.pending.items[0].kind);
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 2); // divert
    try std.testing.expectEqual(@as(?u32, 37), c.arrive_day);
    try queueDecision(&gs, interdictionEntry(), c, 11);
    const fought_before = c.battles_fought;
    try resolveChoice(&gs, gs.event_queue.pending.items[0].id, 0); // fight through
    try std.testing.expectEqual(fought_before + 1, c.battles_fought);
}

/// A company on an active contract with three hulls shot up and nothing
/// else to fix, and `armor` tons in its stores (a shared test fixture).
pub fn damagedCompanyForTest(gs: *GameState, armor: u32) !struct { c: *contract_mod.Contract, hulls: [3]types.UnitId } {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
    });
    var hulls: [3]types.UnitId = undefined;
    var n: usize = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (gs.companyOf(u.force) != co) continue;
        u.armor_pct = 100;
        for (u.slots.items) |*slot| slot.condition = .ok;
        if (n < hulls.len and u.kind.isCombat()) {
            u.armor_pct = @intCast(10 + 20 * n);
            hulls[n] = u.id;
            n += 1;
        }
    }
    const site = sites.siteForForce(gs, co);
    _ = gs.takeStock(site, "armor", gs.stockCount(site, "armor"));
    try gs.addStock(site, "armor", armor);
    return .{ .c = gs.contracts.getPtr(@enumFromInt(1)).?, .hulls = hulls };
}

test "the repairs the inbox offers are the repairs the techs make" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12066 });
    defer gs.deinit();
    const f = try damagedCompanyForTest(&gs, 2);
    const co = f.c.assigned_company;

    // Two tons over three shot-up hulls: the order decides who gets them.
    try queueFieldRepair(&gs, f.c, .none);
    const ev = gs.event_queue.blocking() orelse return error.NotAsked;
    try std.testing.expectEqual(events.EventKind.field_repair, ev.kind);
    try std.testing.expect(ev.holdsTurn());
    const id = ev.id;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const offered = try maintenance.planFor(&gs, arena.allocator(), co, .worst_first);
    try std.testing.expectEqual(@as(u32, 2), offered.armor_tons);
    try resolveChoice(&gs, id, 0);

    for (offered.hulls) |h| try std.testing.expectEqual(h.armor_after, gs.unit(h.unit).?.armor_pct);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(sites.siteForForce(&gs, co), "armor"));
    // Worst-hit first put both tons on the worst hull.
    try std.testing.expectEqual(10 + 2 * tuning.maintenance.armor_patch_pct, gs.unit(f.hulls[0]).?.armor_pct);
    try std.testing.expect(gs.event_queue.blocking() == null);
}

test "when the stores cover everything, the techs just do it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12067 });
    defer gs.deinit();
    const f = try damagedCompanyForTest(&gs, 60);
    try queueFieldRepair(&gs, f.c, .none);
    try std.testing.expect(gs.event_queue.blocking() == null);
    for (f.hulls) |uid| try std.testing.expectEqual(@as(u8, 100), gs.unit(uid).?.armor_pct);
}

// ---- C4b handlers (moved from commands.zig) ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execResolveDecision(gs: *GameState, r: @FieldType(Command, "resolve_decision")) Error!Result {
    try resolveChoice(gs, r.event, r.choice);
    return .{};
}

pub fn execClearStandingOrder(gs: *GameState, name: @FieldType(Command, "clear_standing_order")) Error!Result {
    const kind = std.meta.stringToEnum(events.EventKind, name) orelse return Error.NoSuchEvent;
    if (gs.event_memory.getPtr(kind)) |m| m.streak = 0;
    try gs.log(.decision, .{}, "[sop] {s}: standing order cleared — the inbox asks again", .{name});
    return .{};
}

test "answering one decision does not shift the answer to another" {
    // Answering removes an event and slides every later row up, so a row
    // index held by a frontend would reach the wrong event; the inbox is
    // addressed by id.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const al = gs.allocator();
    const opts: []const events.Option = &.{
        .{ .label = "yes", .effects = &.{.{ .reputation = 1 }} },
        .{ .label = "no", .effects = &.{} },
    };
    for (0..3) |i| try gs.event_queue.push(al, .{
        .day = 0,
        .kind = if (i == 0) .quiet_month else if (i == 1) .bonus_payment else .sports_riot,
        .options = opts,
        .deadline_day = 30,
    });
    const second = gs.event_queue.pending.items[1].id;
    const third = gs.event_queue.pending.items[2].id;

    // Answer the first: the queue now holds two, and the survivors keep
    // the ids they were queued with even though their rows moved up.
    _ = try commands.execute(&gs, .{ .resolve_decision = .{ .event = gs.event_queue.pending.items[0].id, .choice = 0 } });
    try std.testing.expectEqual(@as(usize, 2), gs.event_queue.pending.items.len);
    try std.testing.expectEqual(second, gs.event_queue.pending.items[0].id);

    // Answering the third by id reaches the third, not whatever slid into
    // its old row.
    _ = try commands.execute(&gs, .{ .resolve_decision = .{ .event = third, .choice = 0 } });
    try std.testing.expectEqual(@as(usize, 1), gs.event_queue.pending.items.len);
    try std.testing.expectEqual(second, gs.event_queue.pending.items[0].id);

    // An id that has already been answered is refused, not silently
    // applied to its former neighbour.
    try std.testing.expectError(commands.Error.NoSuchDecision, commands.execute(&gs, .{ .resolve_decision = .{ .event = third, .choice = 0 } }));
}

test "a resignation notice waits two weeks — a week's skip cannot walk past it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    gs.funds = 50_000_000;
    const someone = gs.people.values()[0].id;
    try queueNotice(&gs, someone);
    var deadline: u32 = 0;
    for (gs.event_queue.pending.items) |ev| if (ev.kind == .notice_given and ev.person == someone) {
        deadline = ev.deadline_day;
    };
    try std.testing.expectEqual(gs.clock.day_index + notice_window_days, deadline);
    try std.testing.expect(notice_window_days >= 14);
    try std.testing.expect(notice_window_days > decision_window_days);
    // Seven days on: still in the inbox, still unanswered.
    _ = try commands.execute(&gs, .{ .advance_days = 7 });
    var still_open = false;
    for (gs.event_queue.pending.items) |ev| if (ev.kind == .notice_given and ev.person == someone and ev.needsDecision()) {
        still_open = true;
    };
    try std.testing.expect(still_open);
}
