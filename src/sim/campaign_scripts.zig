//! P4i.4 deterministic campaign-script test harness.
//! Plays an arc contract to completion under five named play styles and pins
//! P4i.4 tracked outcomes. Reads the board only through queries (inside
//! test/"…ForTest" scope). All other imports are downward or same-layer.
//! No MekHQ counterpart (P4 operations design §5; test scaffolding only).

const std = @import("std");
const GameState = @import("state.zig").GameState;
const commands = @import("commands.zig");
const operations = @import("operations.zig");
const operation_mod = @import("../domain/operation.zig");
const force_mod = @import("../domain/force.zig");
const contract_mod = @import("../domain/contract.zig");
const battle_report = @import("../domain/battle_report.zig");
const types = @import("../domain/types.zig");
const person_mod = @import("../domain/person.zig");
const hq_mod = @import("../domain/hq.zig");
const planet_mod = @import("../domain/planet.zig");
const tuning = @import("../domain/tuning.zig").t;
const rng_mod = @import("rng.zig");
const founding = @import("founding.zig");
const starter_company = @import("starter_company.zig");
const contract_market = @import("contract_market.zig");

pub const Style = enum {
    aggressive,
    cautious,
    intelligence_heavy,
    logistics_heavy,
    force_preservation,
};

pub const Outcome = struct {
    completed: bool,
    breached_or_failed: bool,
    hull_loss: u32,
    operations_succeeded: u32,
    operations_resolved: u32,
    escalation_clock: u16,
    collapse_threshold: u16,
    capacity_spent: u32,
    finale_key: []const u8,
};

/// Return the company ROE for this style. force_preservation uses .cautious
/// (not .hold) to withdraw at first losses. (Rule 2: .hold means fight to
/// the last and conflicts with hull_loss == 0.)
pub fn companyRoe(style: Style) force_mod.Roe {
    return switch (style) {
        .force_preservation => .cautious,
        .aggressive => .hold,
        else => .standard,
    };
}

pub const CombatDisposition = enum { commit, withdraw, decline };

/// For a combat operation: how this style treats it.
pub fn combatDisposition(style: Style) CombatDisposition {
    return switch (style) {
        .aggressive, .intelligence_heavy => .commit,
        .force_preservation => .withdraw,
        .logistics_heavy => .withdraw,
        .cautious => .commit,
    };
}

/// Pick the style's preferred intent from `legal`; fall back to the first
/// legal element; null when legal is empty. Never returns an intent absent
/// from the legal set (rule 20).
pub fn chooseIntent(style: Style, legal: []const operation_mod.Intent) ?operation_mod.Intent {
    const preferred: operation_mod.Intent = switch (style) {
        .aggressive => .break_enemy,
        .cautious, .force_preservation => .preserve_force,
        .intelligence_heavy => .secure_intelligence,
        .logistics_heavy => .protect_assets,
    };
    for (legal) |l| if (l == preferred) return l;
    if (legal.len > 0) return legal[0];
    return null;
}

/// Pick the style's preferred tempo from `legal`; fall back to .advance
/// (always legal). Never returns a posture absent from the legal set.
pub fn chooseTempo(style: Style, legal: []const operation_mod.TempoPosture) operation_mod.TempoPosture {
    const preferred: operation_mod.TempoPosture = switch (style) {
        .aggressive => .advance,
        .intelligence_heavy => .recon,
        .cautious, .force_preservation => .prepare,
        .logistics_heavy => .delay,
    };
    for (legal) |l| if (l == preferred) return l;
    for (legal) |l| if (l == .advance) return l;
    return .advance;
}

/// Does this style want to apply a given intervention?
pub fn wantsIntervention(style: Style, iv: operation_mod.Intervention) bool {
    return switch (style) {
        .intelligence_heavy => iv == .emergency_recon,
        .aggressive => iv == .reinforce or iv == .air_cover,
        .logistics_heavy => iv == .field_repair,
        .force_preservation, .cautious => false,
    };
}

/// Behavioural mirror of main.clearTurnHolds: drain the turn-gate queue.
/// Imports queries at function scope (rule 5 test clause).
pub fn clearHoldsForTest(gs: *GameState, al: std.mem.Allocator) !void {
    const queries = @import("queries.zig");
    while (true) switch (queries.turnHold(gs)) {
        .none => return,
        .after_action => |id| {
            _ = commands.execute(gs, .{ .read_report = id }) catch {};
        },
        .decision => |id| {
            const ev = try queries.pendingDecision(al, gs, id) orelse return;
            _ = commands.execute(gs, .{ .resolve_decision = .{ .event = id, .choice = ev.default_choice } }) catch {};
        },
        .engagement => |id| {
            const view = try queries.battlePhaseReport(al, gs, id) orelse return;
            _ = try commands.execute(gs, .{ .battle_order = .{ .contract = id, .order = view.default_order } });
        },
    };
}

/// An engagement due today for the campaign's first company, for client
/// tests that need the battle screen.
pub fn dueEngagementForTest(gs: *GameState) !types.ContractId {
    for (gs.forces.values()) |f| if (f.ownedByPlayer() and f.echelon == .company) return @import("battle.zig").dueEngagementForCompanyForTest(gs, f.id);
    return error.NoCompany;
}

/// Empty, unassigned companies until the campaign has `count`, for client
/// tests that lay out a Desk with that many company rows. Unassigned, so no
/// HQ's company cap applies.
pub fn companiesForTest(gs: *GameState, count: usize) !void {
    var have: usize = 0;
    for (gs.forces.values()) |f| {
        if (f.ownedByPlayer() and f.echelon == .company) have += 1;
    }
    while (have < count) : (have += 1) _ = try gs.createForce("Test Company", .company, .none);
}

/// A contract a client test puts on a world.
pub const ContractForTest = struct { id: u32, planet_key: []const u8, status: contract_mod.ContractStatus };

/// Garrison contracts for the campaign's first company with these ids,
/// worlds and statuses, for client tests that need companies on contract.
pub fn contractsForTest(gs: *GameState, specs: []const ContractForTest) !void {
    const co = for (gs.forces.values()) |f| {
        if (f.ownedByPlayer() and f.echelon == .company) break f.id;
    } else return error.NoCompany;
    for (specs) |s| {
        const id: types.ContractId = @enumFromInt(s.id);
        try gs.contracts.put(gs.allocator(), id, .{ .id = id, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "DC", .planet_key = s.planet_key, .status = s.status, .assigned_company = co, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } });
    }
}

/// A field HQ named "Local" on `planet_key` under the next HQ id, for client
/// tests that need a second HQ.
pub fn hqForTest(gs: *GameState, planet_key: []const u8) !types.HqId {
    try gs.checkNextHqId();
    try gs.hqs.ensureUnusedCapacity(gs.allocator(), 1);
    return gs.commitHq(.{ .id = .none, .name = "Local", .tier = .field, .planet_key = planet_key, .funds = 0 });
}

/// Another outfit's entities for tests that prove the player's systems
/// leave them alone (ARCHITECTURE.md §5 "Ownership"): beside the first merc
/// company's seeded units, a lance under its company force holding two more
/// of its units, each embodying a new hull it owns — one damaged (armour 60,
/// one damaged slot) and mothballed, one destroyed. Neither stands in the
/// line, so the company's strength, pool and procurement are unchanged. The
/// company force holds local funds and field stores of medical supplies and
/// armor, so a read that reaches its treasury or stock differs from one
/// naming no force. The company's people (`Person` indices) are each in a
/// state a player personnel rule acts on: a mekwarrior seated on the
/// mothballed unit and a tech serving it, a doctor on the company force, a
/// wounded mekwarrior with an open injury nobody has triaged or admitted, a
/// miserable, exhausted veteran past retirement age, and a trainee midway
/// through a program. Its HQ is the company's own base HQ
/// (`rivals.mercCompanyBaseHq`; docs/p5d-conflict-world-design.md R6b), as
/// seeded: its band's facilities, upkeep and funds, its desks staffed by
/// the company's own posted admins. A merc company holds exactly one HQ,
/// so the fixture adds none: the base is what a player board, hall,
/// staffing, stock, upkeep, influence or liquidation walk reads of another
/// outfit's HQ.
pub const ForeignOutfitForTest = struct {
    pub const local_funds: types.CBills = 250_000;
    pub const medical_supplies: u32 = 7;
    pub const armor: u32 = 11;
    const chassis_key = "SHD-2H";
    pub const Person = enum { pilot, tech, assigned, wounded, restless, trainee };
    const person_count = @typeInfo(Person).@"enum".fields.len;

    company: types.MercCompanyId,
    force: types.ForceId,
    lance: types.ForceId,
    units: [2]types.UnitId,
    hulls: [2]types.HullInstanceId,
    people: [person_count]types.PersonId,
    hq: types.HqId,

    /// Take the fixture's ids from the counters without inserting anything,
    /// so a twin advances its counters exactly as `insert` does.
    pub fn reserve(gs: *GameState) ForeignOutfitForTest {
        const rivals = @import("rivals.zig");
        const company = gs.merc_companies.keys()[0];
        const first_unit = gs.next_unit_id;
        const first_hull = gs.next_hull_instance_id;
        const first_person = gs.next_person_id;
        const lance: types.ForceId = @enumFromInt(gs.next_force_id);
        gs.next_unit_id += 2;
        gs.next_force_id += 1;
        gs.next_hull_instance_id += 2;
        gs.next_person_id += person_count;
        var people: [person_count]types.PersonId = undefined;
        for (&people, 0..) |*id, i| id.* = @enumFromInt(first_person + @as(u32, @intCast(i)));
        return .{
            .company = company,
            .force = rivals.mercCompanyForce(gs, company).?,
            .lance = lance,
            .units = .{ @enumFromInt(first_unit), @enumFromInt(first_unit + 1) },
            .hulls = .{ @enumFromInt(first_hull), @enumFromInt(first_hull + 1) },
            .people = people,
            .hq = rivals.mercCompanyBaseHq(gs, company).?,
        };
    }

    pub fn person(self: ForeignOutfitForTest, which: Person) types.PersonId {
        return self.people[@intFromEnum(which)];
    }

    /// `reserve`, then insert the entities under those ids.
    pub fn insert(gs: *GameState) !ForeignOutfitForTest {
        const fx = reserve(gs);
        const alloc = gs.allocator();
        const outfit: types.Outfit = .{ .merc_company = fx.company };
        gs.force(fx.force).?.local_funds = local_funds;
        try gs.addStock(.{ .company = fx.force }, "medical_supplies", medical_supplies);
        try gs.addStock(.{ .company = fx.force }, "armor", armor);
        try gs.forces.put(alloc, fx.lance, .{ .id = fx.lance, .parent = fx.force, .name = "Foreign Lance", .echelon = .lance, .outfit = outfit });
        try gs.force(fx.force).?.children.append(alloc, fx.lance);
        for (fx.units, fx.hulls, 0..) |id, hull, i| {
            try gs.hull_instances.put(alloc, hull, .{ .id = hull, .base_key = chassis_key, .owner = .{ .merc_company = fx.company } });
            var prepared = try gs.prepareUnit(chassis_key);
            prepared.unit.id = id;
            prepared.unit.force = fx.lance;
            prepared.unit.hull_instance_id = hull;
            prepared.unit.outfit = outfit;
            if (i == 0) {
                prepared.unit.armor_pct = 60;
                prepared.unit.status = .mothballed;
                prepared.unit.slots.items[prepared.unit.slots.items.len - 1].condition = .damaged;
            } else prepared.unit.markWrecked();
            gs.units.putAssumeCapacity(id, prepared.unit);
            try gs.force(fx.lance).?.units.append(alloc, id);
        }
        const day = gs.clock.day_index;
        for (fx.people, 0..) |id, i| {
            const which: Person = @enumFromInt(i);
            const role: person_mod.Role = switch (which) {
                .tech => .tech_mek,
                .assigned => .doctor,
                else => .mekwarrior,
            };
            var p: person_mod.Person = .{ .id = id, .first_name = "Foreign", .last_name = @tagName(which), .role = role, .recruited_day = day, .assigned_force = fx.force, .outfit = outfit };
            p.setBirthdayFromAge(day, 30);
            const slots = role.skillSlots();
            if (slots.primary) |k| try p.skills.put(alloc, k, 4);
            if (slots.secondary) |k| try p.skills.put(alloc, k, 5);
            switch (which) {
                .pilot => p.assigned_force = fx.lance,
                .tech, .assigned => {},
                .wounded => {
                    p.status = .wounded;
                    try p.injuries.append(alloc, .{ .location = .left_arm, .severity = 2, .incurred_day = day });
                },
                .restless => {
                    p.morale = 0;
                    p.fatigue = 100;
                    p.setBirthdayFromAge(day, tuning.person.age_retire + 1);
                },
                .trainee => p.training = .{ .skill = .gunnery_mek, .done_day = day + 10 },
            }
            try gs.people.put(alloc, id, p);
        }
        gs.unit(fx.units[0]).?.pilot = fx.person(.pilot);
        gs.unit(fx.units[0]).?.tech = fx.person(.tech);
        return fx;
    }

    /// Remove the inserted entities and undo the company force's funds and
    /// stores, leaving every other entry, the company's base HQ included, in
    /// order. The wreck is removed if its company has not written it off
    /// (docs/p5d-conflict-world-design.md R8-D3).
    pub fn remove(self: ForeignOutfitForTest, gs: *GameState) void {
        for (self.people) |id| std.debug.assert(gs.people.orderedRemove(id));
        std.debug.assert(gs.units.orderedRemove(self.units[0]));
        _ = gs.units.orderedRemove(self.units[1]);
        for (self.hulls) |id| std.debug.assert(gs.hull_instances.orderedRemove(id));
        const company = gs.force(self.force).?;
        _ = company.children.orderedRemove(std.mem.indexOfScalar(types.ForceId, company.children.items, self.lance).?);
        company.local_funds = 0;
        std.debug.assert(company.stock.orderedRemove("medical_supplies"));
        std.debug.assert(company.stock.orderedRemove("armor"));
        std.debug.assert(gs.forces.orderedRemove(self.lance));
    }

    /// A digest of the inserted entities as they stand: the units, their
    /// lance, the company's people and HQ, and the company force's funds and
    /// stores.
    pub fn hash(self: ForeignOutfitForTest, gs: *GameState) u64 {
        const digest = @import("digest.zig");
        var h = std.hash.Wyhash.init(0);
        for (self.units) |id| digest.update(&h, gs.unit(id).?.*);
        for (self.people) |id| digest.update(&h, gs.person(id).?.*);
        digest.update(&h, gs.hqs.getPtr(self.hq).?.*);
        digest.update(&h, gs.force(self.lance).?.*);
        digest.update(&h, gs.force(self.force).?.local_funds);
        digest.update(&h, gs.force(self.force).?.stock);
        return h.final();
    }

    /// `hash` without what NPC policy moves: the people (its wounded heal,
    /// docs/p5d-conflict-world-design.md R5b-D1), the base HQ's funds, staff
    /// count and stock (its buys, its admins and its bay, R6b-D2, R6b-D4,
    /// R8), and the wreck, which its company's depot pass may write off
    /// (R8-D3). The mothballed unit, the lance but for its seat list, whether
    /// the mothballed unit still holds its seat, the HQ otherwise, and the
    /// company force's funds and stores.
    pub fn holdingsHash(self: ForeignOutfitForTest, gs: *GameState) u64 {
        const digest = @import("digest.zig");
        var h = std.hash.Wyhash.init(0);
        digest.update(&h, gs.unit(self.units[0]).?.*);
        var hq = gs.hqs.getPtr(self.hq).?.*;
        hq.funds = 0;
        hq.staff_assigned = 0;
        hq.stock = .empty;
        digest.update(&h, hq);
        var lance = gs.force(self.lance).?.*;
        lance.units = .empty;
        digest.update(&h, lance);
        digest.update(&h, std.mem.indexOfScalar(types.UnitId, gs.force(self.lance).?.units.items, self.units[0]) != null);
        digest.update(&h, gs.force(self.force).?.local_funds);
        digest.update(&h, gs.force(self.force).?.stock);
        return h.final();
    }
};

/// Another outfit's contracts for tests that prove the player's contract
/// rules, stops, views and commands pass them by (ARCHITECTURE.md §5
/// "Ownership"; `GameState.contractOwnedByPlayer`), built in memory under
/// the next contract ids in the shape a merc company's hire makes
/// (`contract_control.hireMercCompany`): posted by no board, with no arc,
/// operation, actor, rival, officer arc or situation. They stand on the
/// root company forces (`rivals.mercCompanyForce`) of the second and third
/// merc companies, so the position rules, which see every outfit's
/// contracts, leave the first company's `ForeignOutfitForTest` holdings
/// where they are. Each is on the world and conflict side given (a player
/// contract's) and in a state a player contract rule acts on:
/// - `transit`, on the third company: a garrison arriving tomorrow
///   (arrival, the payday projection);
/// - `active`, on the second: a garrison on station with no engagement
///   scheduled, far below its committed strength, its attrition objective
///   met, employer support terms, a monthly net and a term ending in
///   `active_term_days` (events, effectiveness, command capacity, the
///   contract-world board, payday, end of term, warnings);
/// - `closed`, on the second: a completed tour with victory points (the
///   rating, history and worked worlds).
/// Each is garrison work with no opposing force, so it faces no threat
/// (`Contract.facesNoThreat`) and fights no engagement: an NPC contract
/// that fights moves world state the player's systems share (the house
/// roster it meets, the wrecks dispersed to the black market), and those
/// engagements' isolation from the player is `battle`'s own twin
/// (ARCHITECTURE.md §7 "NPC engagements").
/// In play, the NPC owners move them: the one in transit arrives tomorrow
/// (`merc_contracts.runDaily`), and the active one, far below its committed
/// strength, is breached as combat-ineffective when the grace window the
/// next day's clock opens runs out, before its end day
/// (`contract_control.checkEffectiveness`), and its company starts home.
pub const ForeignContractsForTest = struct {
    pub const Which = enum { transit, active, closed };
    const count = @typeInfo(Which).@"enum".fields.len;
    /// Days from insertion to the active contract's end day.
    pub const active_term_days: u32 = 20;

    ids: [count]types.ContractId,

    /// Take the fixture's ids from the counters without inserting anything,
    /// so a twin advances its counters exactly as `insert` does.
    pub fn reserve(gs: *GameState) ForeignContractsForTest {
        const first = gs.next_contract_id;
        gs.next_contract_id += count;
        var ids: [count]types.ContractId = undefined;
        for (&ids, 0..) |*id_out, i| id_out.* = @enumFromInt(first + @as(u32, @intCast(i)));
        return .{ .ids = ids };
    }

    pub fn id(self: ForeignContractsForTest, which: Which) types.ContractId {
        return self.ids[@intFromEnum(which)];
    }

    /// `reserve`, then insert the contracts under those ids.
    pub fn insert(gs: *GameState, planet_key: []const u8, conflict: types.ConflictId, side: contract_mod.ConflictSide) !ForeignContractsForTest {
        const rivals = @import("rivals.zig");
        if (gs.merc_companies.count() < 3) return error.TestUnexpectedResult;
        const second = rivals.mercCompanyForce(gs, gs.merc_companies.keys()[1]).?;
        const third = rivals.mercCompanyForce(gs, gs.merc_companies.keys()[2]).?;
        const fx = reserve(gs);
        const alloc = gs.allocator();
        const day = gs.clock.day_index;
        try gs.contracts.ensureUnusedCapacity(alloc, count);
        for (std.enums.values(Which)) |which| {
            var c: contract_mod.Contract = .{ .id = fx.id(which), .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "DC", .planet_key = planet_key, .terms = .{ .length_months = 3, .base_pay_month = 400_000, .overhead_pct = 50 }, .monthly_net = 300_000, .conflict_id = conflict, .side = side };
            switch (which) {
                .transit => {
                    c.status = .transit;
                    c.assigned_company = third;
                    c.transit_days = 10;
                    c.arrive_day = day + 1;
                },
                .active => {
                    c.status = .active;
                    c.assigned_company = second;
                    c.start_day = day;
                    c.end_day = day + active_term_days;
                    c.objective = .attrition;
                    c.committed_bv = 100_000_000;
                    c.enemy_pool_bv = 100;
                    c.enemy_pool_remaining = 10;
                },
                .closed => {
                    c.status = .completed;
                    c.assigned_company = second;
                    c.start_day = 0;
                    c.end_day = day;
                    c.victory_points = 60;
                    c.score = 5;
                },
            }
            gs.contracts.putAssumeCapacity(c.id, c);
        }
        return fx;
    }

    /// Remove the inserted contracts, leaving every other entry in order.
    pub fn remove(self: ForeignContractsForTest, gs: *GameState) void {
        for (self.ids) |contract_id| std.debug.assert(gs.contracts.orderedRemove(contract_id));
    }

    /// A digest of the inserted contracts as they stand.
    pub fn hash(self: ForeignContractsForTest, gs: *GameState) u64 {
        const digest = @import("digest.zig");
        var h = std.hash.Wyhash.init(0);
        for (self.ids) |contract_id| digest.update(&h, gs.contracts.get(contract_id).?);
        return h.final();
    }

    /// Whether `contract_id` is one of the inserted contracts.
    pub fn holds(self: ForeignContractsForTest, contract_id: types.ContractId) bool {
        return std.mem.indexOfScalar(types.ContractId, &self.ids, contract_id) != null;
    }
};

/// Twelve reachable wrecks: a salvage decision long enough to scroll in the
/// smallest supported modal.
const many_wrecks = blk: {
    const names = [_][]const u8{ "Dragon", "Locust", "Stinger", "Wasp", "Commando", "Jenner", "Panther", "Hunchback", "Centurion", "Trebuchet", "Vindicator", "Wolverine" };
    var out: [names.len]battle_report.SalvageCandidate = undefined;
    for (names, 0..) |name, i| out[i] = .{ .key = name[0..3], .name = name, .bv = 400 + 50 * i, .armor_pct = 30, .quality = .c, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 };
    break :blk out;
};

/// A salvage decision over `many_wrecks` for the campaign's first company,
/// for client tests that need a decision taller than its modal; returns its id.
pub fn salvageDecisionForTest(gs: *GameState) !types.EventId {
    const co = for (gs.forces.values()) |f| {
        if (f.ownedByPlayer() and f.echelon == .company) break f.id;
    } else return error.NoCompany;
    const battle_id = gs.nextBattleId();
    try gs.battle_reports.record(gs.allocator(), .{
        .id = battle_id,
        .day = gs.clock.day_index,
        .contract = @enumFromInt(1),
        .company = co,
        .kind = "recon_raid",
        .enemy_key = "DC",
        .scenario = "breakthrough",
        .terrain = "badlands",
        .weather = "clear skies",
        .outcome = .victory,
        .held_field = true,
        .acknowledged = true,
        .salvage = .{ .claimed_bv = 5_000, .candidates = &many_wrecks, .unclaimed_bv = 5_000 },
    });
    const contract_events = @import("contract_events.zig");
    const entry = contract_events.salvageEntry();
    try gs.event_queue.pending.ensureUnusedCapacity(gs.allocator(), 1);
    return gs.event_queue.pushAssumeCapacity(.{
        .day = gs.clock.day_index,
        .kind = .salvage_priority,
        .company = co,
        .battle = battle_id,
        .options = entry.options,
        .default_choice = entry.default_choice,
        .deadline_day = gs.clock.day_index + contract_events.decision_window_days,
    });
}

/// Found a campaign and accept the first eligible arc-contract offer.
/// Imports queries at function scope (rule 5 test clause) — only needed to
/// hold; the offer hunt reads gs directly (downward).
pub fn foundArcCampaignForTest(
    gs: *GameState,
    style: Style,
) !struct { contract: types.ContractId, company: types.ForceId } {
    _ = try founding.createCommander(gs, "Script", .LC, .line_officer);
    const co = try starter_company.generateInto(gs, "Alpha");
    _ = try contract_market.worldForTest(gs);

    // Hunt the offer board, day by day for up to a year, for an eligible
    // arc offer with an opposition to fight its operations: a standing
    // need's garrison names no threat.
    var arc_offer_id: ?types.ContractId = null;
    for (0..360) |_| {
        // Prefer non-beachhead arc offers.
        for (gs.contract_offers.items) |*offer| {
            if (operations.selectArcKeyFor(offer.kind) == null or !offer.hasOpfor()) continue;
            if (!contract_market.offerEligible(gs, offer, co)) continue;
            if (!offer.beachhead) {
                arc_offer_id = offer.id;
                break;
            }
        }
        if (arc_offer_id != null) break;
        // Accept a beachhead arc offer if that's all that's available.
        for (gs.contract_offers.items) |*offer| {
            if (operations.selectArcKeyFor(offer.kind) == null or !offer.hasOpfor()) continue;
            if (!contract_market.offerEligible(gs, offer, co)) continue;
            arc_offer_id = offer.id;
            break;
        }
        if (arc_offer_id != null) break;
        _ = commands.execute(gs, .{ .advance_days = 1 }) catch {};
    }
    const offer_id = arc_offer_id orelse return error.NoArcOfferFound;
    _ = try commands.execute(gs, .{ .accept_contract = .{ .offer = offer_id, .company = co } });

    // Fund the deployment.
    _ = commands.execute(gs, .{ .transfer = .{ .from = .outfit, .to = .{ .company = co }, .amount = 500_000 } }) catch {};
    _ = commands.execute(gs, .{ .set_policy = .{ .entity = .{ .company = co }, .floor = 300_000, .monthly_cap = 500_000 } }) catch {};

    // Set ROE per style.
    _ = commands.execute(gs, .{ .set_roe = .{ .company = co, .roe = companyRoe(style) } }) catch {};

    return .{ .contract = offer_id, .company = co };
}

/// One pass over the operations board: read the board and issue commands per style.
pub fn applyPolicyForTest(
    gs: *GameState,
    al: std.mem.Allocator,
    style: Style,
    cid: types.ContractId,
) !void {
    const queries = @import("queries.zig");
    const board = try queries.contractOperations(al, gs, cid);
    for (board.rows) |row| {
        switch (row.state) {
            .available => {
                // Set tempo first.
                const tempo = try queries.tempoChoices(al, gs, cid, row.id);
                _ = commands.execute(gs, .{ .set_operation_tempo = .{ .contract = cid, .operation = row.id, .tempo = chooseTempo(style, tempo) } }) catch {};

                if (row.combat and combatDisposition(style) == .withdraw) {
                    if (row.can_withdraw) {
                        _ = commands.execute(gs, .{ .withdraw_operation = .{ .contract = cid, .operation = row.id } }) catch {};
                    }
                } else if (row.combat and combatDisposition(style) == .decline) {
                    _ = commands.execute(gs, .{ .decline_operation = .{ .contract = cid, .operation = row.id } }) catch {};
                } else {
                    const intents = try queries.intentChoices(al, gs, cid, row.id);
                    if (chooseIntent(style, intents)) |intent| {
                        _ = commands.execute(gs, .{ .commit_operation = .{ .contract = cid, .operation = row.id, .intent = intent } }) catch {};
                    }
                }
            },
            .committed => {
                for (row.affordable_interventions) |iv| {
                    if (wantsIntervention(style, iv)) {
                        _ = commands.execute(gs, .{ .apply_intervention = .{ .contract = cid, .operation = row.id, .intervention = iv } }) catch {};
                    }
                }
            },
            .resolved => {
                if (row.can_exploit and (style == .aggressive or style == .intelligence_heavy)) {
                    _ = commands.execute(gs, .{ .exploit_operation = .{ .contract = cid, .operation = row.id } }) catch {};
                } else if (row.can_consolidate and (style == .logistics_heavy or style == .cautious or style == .force_preservation)) {
                    _ = commands.execute(gs, .{ .consolidate_operation = .{ .contract = cid, .operation = row.id } }) catch {};
                }
            },
            else => {},
        }
    }
}

/// Run one full arc contract under `style` with `seed`; return the tracked
/// outcomes. Dups finale_key into `al` before gs.deinit fires.
/// seed pinned empirically; re-pin if balance changes
pub fn runStyleForTest(gpa: std.mem.Allocator, al: std.mem.Allocator, style: Style, seed: u64) !Outcome {
    const queries = @import("queries.zig");
    var gs = GameState.init(gpa, .{ .seed = seed });
    defer gs.deinit();

    var iter_arena = std.heap.ArenaAllocator.init(gpa);
    defer iter_arena.deinit();

    const found = try foundArcCampaignForTest(&gs, style);
    const cid = found.contract;

    const day_cap: u32 = 600;
    var days_elapsed: u32 = 0;
    while (days_elapsed < day_cap) {
        _ = iter_arena.reset(.retain_capacity);
        const ial = iter_arena.allocator();
        try clearHoldsForTest(&gs, ial);
        const c_ptr = gs.contracts.getPtr(cid) orelse break;
        if (c_ptr.isClosed()) break;
        try applyPolicyForTest(&gs, ial, style, cid);
        const r = commands.execute(&gs, .{ .advance_days = 7 }) catch break;
        days_elapsed += r.days_advanced;
    }
    _ = iter_arena.reset(.retain_capacity);
    const ial = iter_arena.allocator();
    try clearHoldsForTest(&gs, ial);

    // Read outcome from contract state.
    const c = gs.contracts.getPtr(cid) orelse return error.ContractNotFound;
    const completed = c.status == .completed;
    const breached_or_failed = c.status == .breached or c.status == .failed;
    const hull_loss = gs.stats.hulls_lost;

    // Dup finale_key before gs.deinit.
    const finale_key = try al.dupe(u8, c.arc_finale_key);

    const escalation_clock = c.escalation_clock;

    // Read operation report for success/capacity metrics.
    const rep = try queries.operationReport(ial, &gs, cid);
    var ops_succeeded: u32 = 0;
    var ops_resolved: u32 = 0;
    var cap_spent: u32 = 0;
    for (rep.rows) |row| {
        ops_resolved += 1;
        if (row.succeeded) |s| if (s) {
            ops_succeeded += 1;
        };
        cap_spent += row.capacity_spent;
    }

    return Outcome{
        .completed = completed,
        .breached_or_failed = breached_or_failed,
        .hull_loss = hull_loss,
        .operations_succeeded = ops_succeeded,
        .operations_resolved = ops_resolved,
        .escalation_clock = escalation_clock,
        .collapse_threshold = rep.collapse_threshold,
        .capacity_spent = cap_spent,
        .finale_key = finale_key,
    };
}

test "aggressive play resolves operations with at least one success" {
    // seed pinned empirically; re-pin if balance changes
    const seed: u64 = 1001;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const out = try runStyleForTest(std.testing.allocator, al, .aggressive, seed);
    try std.testing.expect(out.operations_resolved > 0);
    try std.testing.expect(out.operations_succeeded >= 1);
}

test "cautious play completes its contract" {
    // seed pinned empirically; re-pin if balance changes
    const seed: u64 = 3;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const out = try runStyleForTest(std.testing.allocator, al, .cautious, seed);
    try std.testing.expect(out.completed == true);
}

test "intelligence-heavy play spends command capacity" {
    // seed pinned empirically; re-pin if balance changes
    const seed: u64 = 3003;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const out = try runStyleForTest(std.testing.allocator, al, .intelligence_heavy, seed);
    try std.testing.expect(out.capacity_spent > 0);
}

test "logistics-heavy play avoids arc collapse" {
    // seed pinned empirically; re-pin if balance changes
    const seed: u64 = 4004;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const out = try runStyleForTest(std.testing.allocator, al, .logistics_heavy, seed);
    if (out.collapse_threshold > 0) {
        try std.testing.expect(out.escalation_clock < out.collapse_threshold);
    } else {
        try std.testing.expect(!out.breached_or_failed);
    }
}

test "force-preservation play loses no hulls" {
    // seed pinned empirically; re-pin if balance changes
    const seed: u64 = 3;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const out = try runStyleForTest(std.testing.allocator, al, .force_preservation, seed);
    try std.testing.expectEqual(@as(u32, 0), out.hull_loss);
}

test "campaign styles diverge in ending and hull loss" {
    // seed pinned empirically; re-pin if balance changes
    const seed_aggressive: u64 = 1001;
    const seed_cautious: u64 = 3;
    const seed_intel: u64 = 3003;
    const seed_logistics: u64 = 4004;
    const seed_fp: u64 = 3;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const aggressive = try runStyleForTest(std.testing.allocator, al, .aggressive, seed_aggressive);
    const cautious = try runStyleForTest(std.testing.allocator, al, .cautious, seed_cautious);
    const intel = try runStyleForTest(std.testing.allocator, al, .intelligence_heavy, seed_intel);
    const logistics = try runStyleForTest(std.testing.allocator, al, .logistics_heavy, seed_logistics);
    const fp = try runStyleForTest(std.testing.allocator, al, .force_preservation, seed_fp);

    // Ending distribution: at least one finale_key differs.
    const keys = [_][]const u8{
        aggressive.finale_key,
        cautious.finale_key,
        intel.finale_key,
        logistics.finale_key,
        fp.finale_key,
    };
    var all_same = true;
    for (keys[1..]) |k| {
        if (!std.mem.eql(u8, k, keys[0])) {
            all_same = false;
            break;
        }
    }
    try std.testing.expect(!all_same);

    // Force-preservation loses no more hulls than aggressive.
    try std.testing.expect(fp.hull_loss <= aggressive.hull_loss);
}

/// `gs` as the player's systems see it, for twins that differ only in
/// another outfit's state (ARCHITECTURE.md §5 "Ownership"): its people,
/// units and forces the player's alone, the bay jobs at player HQs alone,
/// and what NPC policy alone moves set aside: the `.rivals` stream it draws
/// on (docs/p5d-conflict-world-design.md "Implementation choices"), the
/// person counter its hires advance, the rival records whose company link
/// reads NPC strength, each merc company base HQ's funds and stock, which
/// its own spending, field work and bay move (R6b-D4, R7-D1, R8), and the
/// listings on its board and the part orders to it, which its parts pass
/// buys from and places (R9b). Every other field, every other stream
/// included, is the campaign's own. Lists live in `alloc`; the projection
/// is only read.
pub fn playerProjectionForTest(alloc: std.mem.Allocator, gs: *GameState) !GameState {
    var view = gs.*;
    view.market_listings = .empty;
    for (gs.market_listings.items) |l| {
        const on_npc_board = if (gs.hqs.getPtr(l.hq)) |h| !h.ownedByPlayer() else false;
        if (!on_npc_board) try view.market_listings.append(alloc, l);
    }
    view.part_orders = .empty;
    for (gs.part_orders.items) |o| if (gs.siteOutfit(o.dest) == .player) try view.part_orders.append(alloc, o);
    view.people = .empty;
    for (gs.people.keys(), gs.people.values()) |id, p| if (p.ownedByPlayer()) try view.people.put(alloc, id, p);
    view.units = .empty;
    for (gs.units.keys(), gs.units.values()) |id, u| if (u.ownedByPlayer()) try view.units.put(alloc, id, u);
    view.forces = .empty;
    for (gs.forces.keys(), gs.forces.values()) |id, f| if (f.ownedByPlayer()) try view.forces.put(alloc, id, f);
    view.bay_jobs = .empty;
    for (gs.bay_jobs.items) |j| {
        const at_player = if (gs.hqs.getPtr(j.hq)) |h| h.ownedByPlayer() else true;
        if (at_player) try view.bay_jobs.append(alloc, j);
    }
    view.hqs = try gs.hqs.clone(alloc);
    for (view.hqs.values()) |*h| if (!h.ownedByPlayer()) {
        h.funds = 0;
        h.stock = .empty;
    };
    view.rng.prngs[@intFromEnum(rng_mod.Stream.rivals)] = rng_mod.Rng.fresh(0, .rivals);
    view.next_person_id = 0;
    view.rivals = .empty;
    return view;
}

/// `fc`'s contracts in `gs` on day `today`, moved from the shape `inserted`
/// held on day `start` by the NPC owners alone: the one in transit on
/// station from `start + 1` for its term (`merc_contracts.runDaily`), its
/// company on its world; the active one, its grace window opened on
/// `start + 1`, breached `grace_days` later, before its end day
/// (`contract_control.checkEffectiveness`), its company on the road home by
/// the recall travel rule (`contract_control.returnDays` from that world),
/// or home once that road ends by `today`; the closed one as it went in.
/// The window ends inside the arrived one's term and after the breach.
pub fn expectForeignContractsEvolvedForTest(gs: *GameState, fc: ForeignContractsForTest, inserted: [3]contract_mod.Contract, start: u32, today: u32) !void {
    const contract_control = @import("contract_control.zig");
    const digest = @import("digest.zig");
    const arrived = gs.contracts.get(fc.id(.transit)).?;
    const term_end = start + 1 + contract_mod.termDays(inserted[0].terms.length_months);
    try std.testing.expect(term_end > today);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, arrived.status);
    try std.testing.expectEqual(@as(?u32, start + 1), arrived.start_day);
    try std.testing.expectEqual(@as(?u32, term_end), arrived.end_day);
    try std.testing.expectEqualStrings(arrived.planet_key, gs.force(arrived.assigned_company).?.location_planet.?);
    const released = gs.contracts.get(fc.id(.active)).?;
    const breach_day = start + 1 + contract_control.grace_days;
    try std.testing.expect(breach_day < inserted[1].end_day.? and breach_day <= today);
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, released.status);
    try std.testing.expectEqual(@as(?u32, start + 1), released.ineffective_since);
    try std.testing.expectEqual(@as(?u32, breach_day), released.breach_day);
    const company = gs.force(released.assigned_company).?;
    const home_day = breach_day + contract_control.returnDays(gs, released.assigned_company, released.planet_key).?;
    try std.testing.expectEqual(if (today >= home_day) null else @as(?u32, home_day), company.return_eta_day);
    try std.testing.expectEqual(@as(?[]const u8, null), company.location_planet);
    var closed_then = std.hash.Wyhash.init(0);
    var closed_now = std.hash.Wyhash.init(0);
    digest.update(&closed_then, inserted[2]);
    digest.update(&closed_now, gs.contracts.get(fc.id(.closed)).?);
    try std.testing.expectEqual(closed_then.final(), closed_now.final());
}

/// Hold every merc company back from hire until `day`: its ready day
/// (`merc_contracts.hireCandidate`) is no earlier. For twins whose merc
/// companies differ in what a hire reads (strength, payroll, commitment) and
/// so would hire different companies on different days; held alike, neither
/// twin hires before `day` and the hires' `.politics` draws and contract
/// ids agree.
pub fn holdHiresForTest(gs: *GameState, day: u32) void {
    for (gs.merc_companies.values()) |*company| company.ready_day = @max(company.ready_day, day);
}

/// Hold every undissolved merc company's growth for a window of under a
/// month and one payday: its base HQ's funds set to its reserve floor
/// (`rivals.mercCompanyReserveFloor`), where no hull buy, earned fighter or
/// upgrade qualifies (`rivals.mercCompanyHullPick`,
/// `merc_growth.upgradePick`; docs/p5d-conflict-world-design.md R13-D2,
/// R13-D4), and its floor's months of bills keep it above zero, so its
/// cash-pressure ladder sells nothing (R13-D3). For twins whose merc
/// companies differ in what that policy reads (payroll, their own
/// contracts) and so would grow differently, drawing `.market` differently;
/// held alike, neither twin's companies grow in the window.
pub fn holdGrowthForTest(gs: *GameState) !void {
    const rivals = @import("rivals.zig");
    for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, company| {
        if (company.dissolved_day != 0) continue;
        (try rivals.mercCompanyBase(gs, id)).funds = try rivals.mercCompanyReserveFloor(gs, id);
    }
}

/// Twin campaigns on one seed, founded with a company of the player's
/// (deployed on a raid whose engagements fall due when `deployed`): twin A
/// holds another outfit's entities (`ForeignOutfitForTest`) beside the
/// production merc companies, twin B only advances its counters the same
/// way. Both play `days` days, holds cleared by their default answers. A's
/// foreign wreck is scrap, so NPC policy writes it off at the first weekly
/// service (docs/p5d-conflict-world-design.md R8-D3): it is stripped into
/// the base warehouse and its hull finalized, and since a wreck the company
/// does not keep is no owned hull (R8-D4), its procurement is B's. No
/// player rule acts on A's foreign entities: its pilot and tech keep their
/// seats on the mothballed unit, that unit, its lance, the company funds
/// and stores come out as they went in, and so does the base HQ but for
/// the funds, staff and stock NPC policy moves (nothing billed by a player
/// rule, repaired or maintained (the mothballed unit takes no field work),
/// posted, built or drawn from, no board or hall at the HQ); the base comes
/// out fully staffed by its own admins and byte-identical to twin B's but
/// for its funds, which the company's own field work moves and A's extra
/// people may change (R7), and its stock, which holds the wreck's parts, so
/// no player rule moved its staff either; the miserable veteran is still on
/// the books (no turnover) and the trainee's program unchanged. NPC policy
/// may heal its wounded. A also holds another outfit's contracts
/// (`ForeignContractsForTest`) on the player's contract world and conflict
/// side (galatea, unbacked, at home): they change only by the NPC owners
/// (`merc_contracts.runDaily`, the clock's NPC branch in
/// `contract_control.checkEffectiveness`): the one in transit is on station
/// from tomorrow for its term, the active one breached as combat-ineffective
/// when its grace window runs out with its company sent home by the recall
/// travel rule, the closed one as it went in; and no ledger row, log line,
/// decision, battle report or
/// contract-world listing names them or their companies; the rating and the
/// payday projection read as B's. Both twins hold their merc companies back
/// from hire for the window (`holdHiresForTest`): A's are committed and
/// richer in people where B's are not, so they would hire differently, and
/// NPC hires' isolation is `merc_contracts`' own twin. Both hold their
/// companies' growth alike (`holdGrowthForTest`): A's companies out on its
/// contracts make no upgrade where B's would. As the player's systems see
/// them (`playerProjectionForTest`) the twins agree.
fn expectForeignOutfitIgnoredForTest(seed: u64, deployed: bool, days: u32) !void {
    const digest = @import("digest.zig");
    const tick = @import("tick.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = seed }), GameState.init(std.testing.allocator, .{ .seed = seed }) };
    defer for (&twins) |*g| g.deinit();
    var player_contract: types.ContractId = .none;
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        const co = (try commands.execute(g, .{ .new_company = "Alpha" })).created_force;
        if (deployed) player_contract = try @import("battle.zig").dueEngagementForCompanyForTest(g, co);
    }
    const a = &twins[0];
    const b = &twins[1];
    const fx = try ForeignOutfitForTest.insert(a);
    try std.testing.expectEqual(fx, ForeignOutfitForTest.reserve(b));
    a.unit(fx.units[1]).?.markWreckedBy(.scrap);
    const inserted = fx.holdingsHash(a);
    const held: contract_mod.Contract = if (a.contracts.get(player_contract)) |c| c else .{ .id = .none, .kind = .objective_raid, .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 400_000 } };
    const fc = try ForeignContractsForTest.insert(a, held.planet_key, held.conflict_id, held.side);
    try std.testing.expectEqual(fc, ForeignContractsForTest.reserve(b));
    const inserted_contracts = [_]contract_mod.Contract{ a.contracts.get(fc.id(.transit)).?, a.contracts.get(fc.id(.active)).?, a.contracts.get(fc.id(.closed)).? };
    const npc_companies = [_]types.ForceId{ inserted_contracts[0].assigned_company, inserted_contracts[1].assigned_company };
    const training = a.person(fx.person(.trainee)).?.training;
    const start = a.clock.day_index;
    for (&twins) |*g| {
        holdHiresForTest(g, start + days + 1);
        try holdGrowthForTest(g);
    }
    var reports: usize = 0;
    var paydays: usize = 0;
    for (&twins) |*g| {
        while (g.clock.day_index < start + days) {
            try tick.clearHolds(g);
            _ = try commands.execute(g, .advance_day);
            if (g.clock.date.day == 1) paydays += 1;
        }
        try tick.clearHolds(g);
        reports += g.battle_reports.kept.items.len;
    }
    // Both twins crossed a payday and its month start, and the deployed
    // company fought.
    try std.testing.expect(paydays >= 2);
    if (deployed) try std.testing.expect(reports >= 2);
    try std.testing.expectEqual(inserted, fx.holdingsHash(a));
    try std.testing.expect(a.unit(fx.units[1]) == null);
    try std.testing.expect(a.hull_instances.get(fx.hulls[1]).?.status == .permanently_destroyed);
    try std.testing.expectEqual(fx.person(.pilot), a.unit(fx.units[0]).?.pilot);
    try std.testing.expectEqual(fx.person(.tech), a.unit(fx.units[0]).?.tech);
    try std.testing.expect(a.person(fx.person(.restless)).?.isOnBooks());
    try std.testing.expectEqual(training, a.person(fx.person(.trainee)).?.training);
    try std.testing.expectEqual(types.Outfit{ .merc_company = fx.company }, a.unit(fx.units[0]).?.outfit);
    for (fx.people) |id| try std.testing.expectEqual(types.Outfit{ .merc_company = fx.company }, a.person(id).?.outfit);
    try std.testing.expectEqual(types.Outfit{ .merc_company = fx.company }, a.hqs.getPtr(fx.hq).?.outfit);
    const base = a.hqs.getPtr(fx.hq).?;
    try std.testing.expect(base.stock.count() > b.hqs.getPtr(fx.hq).?.stock.count());
    try std.testing.expect(base.staff_assigned > 0);
    try std.testing.expectEqual(base.staffRequired().total(), base.staff_assigned);
    var base_a = std.hash.Wyhash.init(0);
    var base_b = std.hash.Wyhash.init(0);
    var base_without_funds = base.*;
    base_without_funds.funds = b.hqs.getPtr(fx.hq).?.funds;
    base_without_funds.stock = b.hqs.getPtr(fx.hq).?.stock;
    digest.update(&base_a, base_without_funds);
    digest.update(&base_b, b.hqs.getPtr(fx.hq).?.*);
    try std.testing.expectEqual(base_b.final(), base_a.final());
    // The NPC owners alone moved the other outfit's contracts.
    try expectForeignContractsEvolvedForTest(a, fc, inserted_contracts, start, start + days);
    for (a.ledger.transactions.items) |t| try std.testing.expect(!fc.holds(t.contract) and std.mem.indexOfScalar(types.ForceId, &npc_companies, t.company) == null);
    for (a.event_log.items) |e| try std.testing.expect(!fc.holds(e.contract) and std.mem.indexOfScalar(types.ForceId, &npc_companies, e.company) == null);
    for (a.event_queue.pending.items) |ev| try std.testing.expect(!fc.holds(ev.contract));
    for (a.battle_reports.kept.items) |r| try std.testing.expect(!fc.holds(r.contract));
    for (a.market_listings.items) |l| try std.testing.expect(std.mem.indexOfScalar(types.ForceId, &npc_companies, l.company) == null);
    try std.testing.expectEqual(try @import("rating.zig").score(b), try @import("rating.zig").score(a));
    try std.testing.expectEqual(@import("treasury.zig").nextPaydayContractPay(b), @import("treasury.zig").nextPaydayContractPay(a));
    fc.remove(a);
    fx.remove(a);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const seen_a = try playerProjectionForTest(arena.allocator(), a);
    const seen_b = try playerProjectionForTest(arena.allocator(), b);
    var difference: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", digest.firstStateDifference(&seen_a, &seen_b, &difference) orelse "");
}

test "another outfit's units, forces, people and HQ are untouched and unseen by the player's systems across weekly passes, a payday and a month start" {
    try expectForeignOutfitIgnoredForTest(7801, false, 45);
}

test "another outfit's units, forces, people and HQ are untouched and unseen while the player's company is deployed and fights" {
    try expectForeignOutfitIgnoredForTest(7802, true, 45);
}

/// Twin campaigns on one seed with the production merc companies' crews
/// (docs/p5d-conflict-world-design.md R5b): twin A as seeded, twin B with
/// every merc company's crew struck off and its seats emptied, so its first
/// month start hires them afresh. Its admins keep their base HQ posts: a
/// base HQ's staffing sets the levels its monthly board draws on `.market`
/// by (R6b-D3). Both found a company of the
/// player's (deployed on a raid whose engagements fall due when
/// `deployed`) and play `days` days across weekly passes, paydays and a
/// month start. As the player's systems see them
/// (`playerProjectionForTest`) they agree: payroll, turnover, training,
/// rest, shares, ranks, awards, morale, staffing, rating and the campaign
/// log. The twins' merc crews are different people, so a `[medbay]`,
/// `[medical]` or `[award]` line naming one would split the logs. Both hold
/// their merc companies back from hire for the window
/// (`holdHiresForTest`): a crewless company is under strength, so A's would
/// hire on the month start a day before B's recrewed ones. Both hold their
/// companies' growth alike (`holdGrowthForTest`): B's crewless companies'
/// smaller payroll lowers their reserve floors, so they would upgrade where
/// A's do not.
fn expectNpcCrewsIgnoredForTest(seed: u64, deployed: bool, days: u32) !void {
    const digest = @import("digest.zig");
    const tick = @import("tick.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = seed }), GameState.init(std.testing.allocator, .{ .seed = seed }) };
    defer for (&twins) |*g| g.deinit();
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        const co = (try commands.execute(g, .{ .new_company = "Alpha" })).created_force;
        if (deployed) _ = try @import("battle.zig").dueEngagementForCompanyForTest(g, co);
    }
    var npc: usize = 0;
    for (twins[0].people.values()) |p| npc += @intFromBool(!p.ownedByPlayer());
    try std.testing.expect(npc > 0);
    stripNpcCrewsForTest(&twins[1]);
    const start = twins[0].clock.day_index;
    for (&twins) |*g| {
        holdHiresForTest(g, start + days + 1);
        try holdGrowthForTest(g);
    }
    var paydays: usize = 0;
    var reports: usize = 0;
    for (&twins) |*g| {
        while (g.clock.day_index < start + days) {
            try tick.clearHolds(g);
            _ = try commands.execute(g, .advance_day);
            if (g.clock.date.day == 1) paydays += 1;
        }
        try tick.clearHolds(g);
        reports += g.battle_reports.kept.items.len;
    }
    try std.testing.expect(paydays >= 2);
    if (deployed) try std.testing.expect(reports >= 2);
    // B's month start crewed its companies again.
    var rehired: usize = 0;
    for (twins[1].people.values()) |p| rehired += @intFromBool(!p.ownedByPlayer());
    try std.testing.expect(rehired > 0);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const seen_a = try playerProjectionForTest(arena.allocator(), &twins[0]);
    const seen_b = try playerProjectionForTest(arena.allocator(), &twins[1]);
    var difference: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", digest.firstStateDifference(&seen_a, &seen_b, &difference) orelse "");
}

/// Strike every merc company's crew off, its admins posted to its base HQ
/// kept, empty its units' seats and refresh every HQ's staffing, counters
/// as they stand.
fn stripNpcCrewsForTest(gs: *GameState) void {
    var i: usize = 0;
    while (i < gs.people.count()) {
        const p = gs.people.values()[i];
        if (p.ownedByPlayer() or p.posted_hq != .none) i += 1 else gs.people.orderedRemoveAt(i);
    }
    for (gs.units.values()) |*u| if (!u.ownedByPlayer()) {
        u.pilot = .none;
        u.tech = .none;
    };
    @import("hq_ops.zig").refreshHqStaffing(gs);
}

test "a campaign with production NPC crews and its twin without them agree on every player-scoped value across weekly passes, a payday and a month start" {
    try expectNpcCrewsIgnoredForTest(7803, false, 45);
}

test "a campaign with production NPC crews and its twin without them agree on every player-scoped value while the player's company is deployed and fights" {
    try expectNpcCrewsIgnoredForTest(7804, true, 45);
}

/// Twin campaigns on one seed, each with a company of the player's: in twin
/// A, three merc companies each hold a wreck whose component their base
/// holds and a standing hull with a destroyed limb whose component it holds
/// too, which their weekly passes queue and their bays rebuild
/// (docs/p5d-conflict-world-design.md R8); twin B's hulls are whole. Kept
/// wrecks and hulls on the bench are owned (R8-D4), so the companies buy
/// alike. Both play `days` days, a stop at a time, across weekly passes, bay
/// days and a month start: each advance stops alike, the `.maintenance` and
/// `.medical` streams, the ledger and the log agree, and as the player's
/// systems see them (`playerProjectionForTest`) the twins agree.
fn expectNpcBaysIgnoredForTest(seed: u64, days: u32) !void {
    const digest = @import("digest.zig");
    const tick = @import("tick.zig");
    const rivals = @import("rivals.zig");
    const hq_ops = @import("hq_ops.zig");
    const part_mod = @import("../domain/part.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = seed }), GameState.init(std.testing.allocator, .{ .seed = seed }) };
    defer for (&twins) |*g| g.deinit();
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        _ = try commands.execute(g, .{ .new_company = "Alpha" });
    }
    const a = &twins[0];
    var worked: usize = 0;
    var wrecks: [3]types.UnitId = undefined;
    for (a.merc_companies.keys()) |company| {
        if (worked == wrecks.len) break;
        const base = rivals.mercCompanyBaseHq(a, company) orelse continue;
        var hulls: [2]types.UnitId = undefined;
        var found: usize = 0;
        for (a.units.values()) |u| if (found < hulls.len and rivals.ownedByMercCompany(u.outfit, company)) {
            hulls[found] = u.id;
            found += 1;
        };
        if (found < hulls.len) continue;
        const wreck = a.unit(hulls[0]).?;
        wreck.markWrecked();
        try a.addStock(.{ .hq = base }, part_mod.componentFor("ct.structure", wreck.chassis_key), 1);
        const standing = a.unit(hulls[1]).?;
        for (standing.slots.items) |*s| if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, "la.")) {
            s.condition = .destroyed;
            try a.addStock(.{ .hq = base }, part_mod.componentFor(s.slot_key, standing.chassis_key), 1);
            break;
        };
        try std.testing.expect(rivals.mercCompanyKeepsWreck(a, wreck));
        wrecks[worked] = hulls[0];
        worked += 1;
    }
    try std.testing.expectEqual(wrecks.len, worked);
    const start = a.clock.day_index;
    var steps: usize = 0;
    var paydays: usize = 0;
    while (a.clock.day_index < start + days) : (steps += 1) {
        if (steps == 4 * days) return error.TestUnexpectedResult;
        var results: [2]commands.Result = undefined;
        for (&twins, &results) |*g, *r| {
            try tick.clearHolds(g);
            r.* = try commands.execute(g, .{ .advance_until_stop = 1 });
            if (r.days_advanced == 0) r.* = try commands.execute(g, .advance_day);
        }
        try std.testing.expectEqual(results[1].stopped, results[0].stopped);
        try std.testing.expectEqual(results[1].days_advanced, results[0].days_advanced);
        try std.testing.expectEqual(twins[1].clock.day_index, a.clock.day_index);
        if (a.clock.date.day == 1) paydays += 1;
    }
    try std.testing.expect(paydays >= 1);
    // A's bays worked: every wreck was rebuilt or is on the bench.
    for (wrecks) |uid| try std.testing.expect(a.unit(uid).?.status != .destroyed or hq_ops.hasJobForUnit(a, uid));
    const b = &twins[1];
    for ([_]rng_mod.Stream{ .maintenance, .medical }) |stream| try std.testing.expectEqual(b.rng.encode(stream), a.rng.encode(stream));
    try std.testing.expectEqual(b.ledger.transactions.items.len, a.ledger.transactions.items.len);
    for (a.ledger.transactions.items, b.ledger.transactions.items) |x, y| {
        try std.testing.expectEqual(y.amount, x.amount);
        try std.testing.expectEqualStrings(y.note, x.note);
    }
    try std.testing.expectEqual(b.event_log.items.len, a.event_log.items.len);
    for (a.event_log.items, b.event_log.items) |x, y| try std.testing.expectEqualStrings(y.text, x.text);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const seen_a = try playerProjectionForTest(arena.allocator(), a);
    const seen_b = try playerProjectionForTest(arena.allocator(), b);
    var difference: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", digest.firstStateDifference(&seen_a, &seen_b, &difference) orelse "");
}

test "a campaign whose merc companies rebuild wrecks and structure in their bays and its twin with whole hulls agree on every player-scoped value, stop and stream across weekly passes, bay days and a month start" {
    try expectNpcBaysIgnoredForTest(7806, 45);
}

/// `gs`'s player-scoped values in one hash: its funds and standings, the
/// ledger, the campaign log, every player unit, force, person and HQ, and
/// every listing on a player HQ's board.
fn playerValuesHashForTest(gs: *GameState) u64 {
    const digest = @import("digest.zig");
    var h = std.hash.Wyhash.init(0);
    digest.update(&h, gs.funds);
    digest.update(&h, gs.faction_standing);
    digest.update(&h, gs.ledger.transactions.items);
    for (gs.event_log.items) |entry| digest.update(&h, entry);
    for (gs.units.values()) |u| if (u.ownedByPlayer()) digest.update(&h, u);
    for (gs.forces.values()) |f| if (f.ownedByPlayer()) digest.update(&h, f);
    for (gs.people.values()) |p| if (p.ownedByPlayer()) digest.update(&h, p);
    for (gs.hqs.values()) |hq| if (hq.ownedByPlayer()) digest.update(&h, hq);
    for (gs.market_listings.items) |l| {
        const on_player_board = if (gs.hqs.getPtr(l.hq)) |hq| hq.ownedByPlayer() else false;
        if (on_player_board) digest.update(&h, l);
    }
    return h.final();
}

/// Twin campaigns on one seed, each with a company of the player's, played
/// to the eve of a month start. Twin B's merc companies then hold their
/// reserve floor and one month's bill, so after the 1st's bill they stand at
/// their floor and buy nothing, nor sell (docs/p5d-conflict-world-design.md
/// R13-D2, R13-D3); twin A's hold fifty million more and buy through the
/// player's buy owner (docs/p5d-conflict-world-design.md R9a). Crossing the 1st stops
/// alike, and the player-scoped values (`playerValuesHashForTest`) agree:
/// an NPC buy writes no ledger row, campaign-log line or standing, touches
/// no player entity or player board, and its own condition and fence rolls
/// draw on `.rivals` (R9-D3, R9-D4). The world-less surplus both sides buy
/// from is one market, so it is not compared.
fn expectNpcBuysIgnoredForTest(seed: u64) !void {
    const tick = @import("tick.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = seed }), GameState.init(std.testing.allocator, .{ .seed = seed }) };
    defer for (&twins) |*g| g.deinit();
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        _ = try commands.execute(g, .{ .new_company = "Alpha" });
        // Play to the eve of the next 1st.
        while (g.clock.date.next().day != 1) {
            try tick.clearHolds(g);
            _ = try commands.execute(g, .advance_day);
        }
        try tick.clearHolds(g);
    }
    {
        const rivals = @import("rivals.zig");
        // A's companies hold fifty million above that, so each buys what its
        // board offers.
        for (&twins, [_]types.CBills{ 50_000_000, 0 }) |*g, above| {
            for (g.merc_companies.keys(), g.merc_companies.values()) |id, company| {
                if (company.dissolved_day != 0) continue;
                (try rivals.mercCompanyBase(g, id)).funds = try rivals.mercCompanyReserveFloor(g, id) + try rivals.mercCompanyMonthlyBill(g, id) + above;
            }
        }
    }
    // The hulls merc companies acquired by a buy that day: an upgrade
    // replaces a unit, so a count of units would not show it.
    var npc_buys: [2]usize = .{ 0, 0 };
    var results: [2]commands.Result = undefined;
    for (&twins, &results, &npc_buys) |*g, *r, *n| {
        r.* = try commands.execute(g, .{ .advance_until_stop = 1 });
        try std.testing.expectEqual(@as(u8, 1), g.clock.date.day);
        for (g.hull_ownership_history.items) |h| {
            if (h.from_day != g.clock.day_index or !h.isOpen() or h.acquisition_type == .transfer) continue;
            if (g.hull_instances.get(h.hull_instance_id).?.owner == .merc_company) n.* += 1;
        }
    }
    // A's companies bought; B's did not.
    try std.testing.expect(npc_buys[0] > 0);
    try std.testing.expectEqual(@as(usize, 0), npc_buys[1]);
    try std.testing.expectEqual(results[1].stopped, results[0].stopped);
    try std.testing.expectEqual(results[1].days_advanced, results[0].days_advanced);
    try std.testing.expectEqual(playerValuesHashForTest(&twins[1]), playerValuesHashForTest(&twins[0]));
}

test "a month start whose merc companies buy hulls and its twin whose companies buy nothing agree on every player-scoped value and stop" {
    try expectNpcBuysIgnoredForTest(7807);
}
