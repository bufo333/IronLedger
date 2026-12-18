//! Contract objectives, lifecycle control & the breach clause (Stage 9E,
//! ARCH §7/§11). Duration contracts hold until the end date; attrition
//! contracts grind an opposition pool down across battles and can be
//! closed out once it's substantially broken. Recalling early, or falling
//! below half strength with no replacements bought in time, triggers the
//! breach clause: advance clawback, forfeited remainder, reputation, and a
//! cooling employer.
//! MekHQ counterpart: the AtB contract lifecycle (`AtBContract`)
//! (docs/mekhq-map.md).

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const contract_mod = @import("../domain/contract.zig");
const conflict_mod = @import("../domain/conflict.zig");
const chassis_mod = @import("../domain/chassis.zig");
const planet_mod = @import("../domain/planet.zig");
const force_mod = @import("../domain/force.zig");
const rng_mod = @import("rng.zig");
const logistics = @import("../econ/logistics.zig");
const toe = @import("toe.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const founding = @import("founding.zig");
const readiness_m = @import("readiness.zig");
const lift_mod = @import("lift.zig");
const field_supply = @import("field_supply.zig");
const sites = @import("sites.zig");
const treasury = @import("treasury.zig");
const commander_mod = @import("../domain/commander.zig");
const contract_market = @import("contract_market.zig");
const commands = @import("commands.zig");
const operations = @import("operations.zig");
const actors_m = @import("actors.zig");
const rivals_m = @import("rivals.zig");
const officers_m = @import("officers.zig");
const personnel = @import("personnel.zig");
const merc_contracts = @import("merc_contracts.zig");
const politics = @import("politics.zig");

pub const grace_days: u32 = tuning.contract.grace_days;
pub const cooling_days: u32 = tuning.contract.cooling_days;

/// Combat BV a company can actually field today: its own outfit's hulls
/// in it with a fit pilot, not destroyed, not in the depot. Every outfit's
/// acceptance commits it (`setObjective`).
pub fn fieldableBv(gs: *GameState, company: types.ForceId) i64 {
    const outfit = gs.forceOutfit(company);
    var total: i64 = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or gs.companyOf(u.force) != company or !u.kind.isCombat()) continue;
        if (!readiness_m.unitOperational(gs, u)) continue;
        const design = chassis_mod.find(u.chassis_key) orelse continue;
        total += design.bv;
    }
    return total;
}

/// Effectiveness as a percentage of committed BV: null when nothing was
/// committed (no figure to show). The single representation all three
/// display sites use.
pub fn effectivenessPct(fieldable_bv: i64, committed_bv: i64) ?i64 {
    if (committed_bv <= 0) return null;
    return @divTrunc(fieldable_bv * 100, committed_bv);
}

/// True when the company meets the contract's effectiveness floor: at
/// least `effective_min_pct` percent of committed BV is fieldable.
/// False when nothing was committed (no contract baseline to measure
/// against). The sole owner; `checkEffectiveness` routes through it.
pub fn combatEffective(fieldable_bv: i64, committed_bv: i64) bool {
    if (committed_bv <= 0) return false;
    return fieldable_bv * 100 >= committed_bv * tuning.contract.effective_min_pct;
}

/// The player's acceptance on the contract: every outfit's objective
/// (`setObjective`), then the contract arc (if any), which is the player's
/// story layer. Mutates only `c`.
/// NOTE: actor instantiation is done in the PREPARE phase of acceptContract,
/// not here (instantiateActors is called after onAccept in acceptContract).
pub fn onAccept(gs: *GameState, c: *contract_mod.Contract) void {
    setObjective(gs, c);
    // Arc selection: deterministic in P4b (at most one arc per kind).
    if (operations.selectArcKeyFor(c.kind)) |k| {
        c.arc_key = k;
        c.arc_beat = 0;
        c.escalation_clock = 0;
        c.command_capacity = operations.commandGrant(gs, c);
    }
}

/// What every outfit's acceptance sets on the contract (ARCH §7;
/// docs/p5d-conflict-world-design.md R11b-D4): its objective by kind, the
/// combat BV its company commits (`fieldableBv`), and an attrition
/// objective's opposition pool. Mutates only `c`; draws nothing.
pub fn setObjective(gs: *GameState, c: *contract_mod.Contract) void {
    c.objective = contract_mod.objectiveFor(c.kind);
    c.committed_bv = fieldableBv(gs, c.assigned_company);
    if (c.objective == .attrition) {
        // The enemy's own force and its reinforcements; a contract saved
        // before schema v22 has no opfor and sizes off the company.
        c.enemy_pool_bv = if (c.hasOpfor())
            @import("../domain/opfor.zig").poolBv(c.opforBv(), c.terms.length_months)
        else
            types.applyBp(c.committed_bv, contract_mod.enemyPoolBp(c.kind, c.terms.length_months));
        c.enemy_pool_remaining = c.enemy_pool_bv;
    }
}

/// The money every outfit's acceptance moves (CamOps payment terms;
/// docs/p5d-conflict-world-design.md R11b-D4), before an outfit's own
/// multipliers: the monthly net (base pay less the advance's share), the
/// advance with the signing bonus, and the outbound freight the company
/// pays, `dist_ly × freight_per_ly` less the employer's `transport_pct`.
pub const AcceptanceMoney = struct {
    monthly_net: types.CBills,
    signing: types.CBills,
    freight: types.CBills,
};

/// `AcceptanceMoney` of a contract's terms and distance. Pure.
pub fn acceptanceMoney(c: *const contract_mod.Contract) AcceptanceMoney {
    const freight_base: types.CBills = @as(types.CBills, c.dist_ly) * tuning.logistics.freight_per_ly;
    return .{
        .monthly_net = types.applyPct(c.terms.base_pay_month, 100 - @as(i64, c.terms.advance_pct)),
        .signing = c.terms.advanceAmount() + c.terms.signing_bonus,
        .freight = types.applyPct(freight_base, 100 - @as(i64, c.terms.transport_pct)),
    };
}

pub const PreparedCompletion = struct {
    scratch: std.heap.ArenaAllocator,
    active: bool,
    id: types.ContractId,
    company: types.ForceId,
    bonus: ?GameState.PreparedTreasuryPosting,
    gain: i32,
    employer: GameState.PreparedStandingAdjustment,
    enemy: ?GameState.PreparedStandingAdjustment,
    employer_result: i32,
    enemy_result: ?i32,
    tour: personnel.PreparedContractTour,
    shares: personnel.PreparedProfitShare,
    standing_log: []const u8,
    morale_log: ?[]const u8,
    completion_log: []const u8,
    pub fn deinit(self: *PreparedCompletion) void {
        self.scratch.deinit();
    }
};

/// The close every outfit's completed contract takes (ARCH §7;
/// docs/p5d-conflict-world-design.md R11b-D6): `completed`, its company
/// staying on the world it worked (`finishTour`). The player's completion
/// commits it with its reputation, standings, tour, shares and lines; an
/// NPC contract's release with nothing else. Cannot fail.
pub fn closeCompleted(gs: *GameState, c: *contract_mod.Contract) void {
    c.status = .completed;
    finishTour(gs, c);
}

fn onBooks(gs: *GameState) u32 {
    var n: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.ownedByPlayer() and e.value_ptr.isOnBooks()) n += 1;
    }
    return n;
}

fn prepareCompletion(gs: *GameState, c: *const contract_mod.Contract, broken: bool) !PreparedCompletion {
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    errdefer scratch.deinit();
    if (c.status != .active) return .{ .scratch = scratch, .active = false, .id = c.id, .company = c.assigned_company, .bonus = null, .gain = 0, .employer = undefined, .enemy = null, .employer_result = 0, .enemy_result = null, .tour = undefined, .shares = undefined, .standing_log = "", .morale_log = null, .completion_log = "" };
    const months: i64 = if (c.end_day) |end| @divTrunc(@as(i64, end) - @as(i64, gs.clock.day_index), types.days_per_month) else 0;
    const amount: types.CBills = if (broken and months > 0) @divTrunc(c.monthly_net * @max(0, months), 2) else 0;
    const bonus = if (amount > 0) try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = amount, .category = .contract_payment, .company = c.assigned_company, .contract = c.id, .note = "early completion bonus" }) else null;
    const t = tuning.contract;
    const vp_bonus = std.math.clamp(@divTrunc(c.victory_points, t.rep_vp_per_point), t.rep_vp_bonus_min, t.rep_vp_bonus_max);
    const gain: i32 = if (c.victory_points < 0) vp_bonus else 1 + vp_bonus;
    const delta = @max(t.standing_gain_floor, t.standing_complete_gain + @divTrunc(c.victory_points, t.standing_vp_divisor)) + @as(i32, @intFromBool(c.beachhead)) * t.standing_beachhead_bonus;
    var employer = try gs.prepareStandingAdjustment(c.employer_key, delta);
    const employer_result = employer.value;
    const enemy = if (!std.mem.eql(u8, c.enemy_key, "PER") and !std.mem.eql(u8, c.enemy_key, c.employer_key)) try gs.prepareStandingAdjustment(c.enemy_key, -t.standing_enemy_loss) else null;
    const enemy_result = if (std.mem.eql(u8, c.enemy_key, "PER")) null else if (std.mem.eql(u8, c.enemy_key, c.employer_key)) blk: {
        employer.value = GameState.adjustedStandingValue(employer_result, -t.standing_enemy_loss);
        break :blk employer.value;
    } else enemy.?.value;
    const strong = @intFromEnum(c.gradeOf()) >= @intFromEnum(contract_mod.Contract.Grade.strong);
    const tour = try personnel.prepareContractTour(scratch.allocator(), gs, c.assigned_company, c.gradeOf() == .outstanding);
    const shares = try personnel.prepareProfitShare(scratch.allocator(), gs, c.id, c.assigned_company, amount);
    try gs.reserveLedger(@as(usize, @intFromBool(bonus != null)) + shares.ledgerSlots());
    try gs.reserveLog(tour.log_slots + shares.logSlots() + 2 + @as(usize, @intFromBool(strong)));
    try gs.faction_standing.ensureUnusedCapacity(gs.allocator(), @as(usize, @intFromBool(employer.key != null)) + @as(usize, @intFromBool(if (enemy) |standing| standing.key != null else false)));
    var date: [10]u8 = undefined;
    const enemy_text = if (enemy_result) |value| try std.fmt.allocPrint(gs.allocator(), " · {s} −{d} → {d}", .{ c.enemy_key, t.standing_enemy_loss, value }) else "";
    const standing_log = try std.fmt.allocPrint(gs.allocator(), "{s} [standing] {s} +{d} → {d}{s}", .{ gs.clock.date.text(&date), c.employer_key, @max(t.standing_gain_floor, t.standing_complete_gain + @divTrunc(c.victory_points, t.standing_vp_divisor)), employer_result, enemy_text });
    const morale_log = if (strong) try std.fmt.allocPrint(gs.allocator(), "{s} [morale] a {s} tour — spirits lift across the outfit (+{d} morale, {d} people)", .{ gs.clock.date.text(&date), c.grade(), tuning.person.morale_contract_strong, onBooks(gs) }) else null;
    const pay_note: []const u8 = if (months <= 0) "the employer pays in full" else if (broken) "the employer pays in full plus the early-completion bonus" else "closed out early — the remaining payments are forfeited";
    const completion_log = try std.fmt.allocPrint(gs.allocator(), "{s} [{s}] contract COMPLETE — {s} ({s}, {d} VP, score {d}) — reputation {s} ({s}{d}); {s}", .{ gs.clock.date.text(&date), @tagName(c.kind), c.grade(), if (broken) "objectives broken" else "closed out", c.victory_points, c.score, if (vp_bonus > 0) "soars" else if (gain > 0) "rises" else if (gain == 0) "unchanged" else "slips", if (gain >= 0) "+" else "", gain, pay_note });
    return .{ .scratch = scratch, .active = true, .id = c.id, .company = c.assigned_company, .bonus = bonus, .gain = gain, .employer = employer, .enemy = enemy, .employer_result = employer_result, .enemy_result = enemy_result, .tour = tour, .shares = shares, .standing_log = standing_log, .morale_log = morale_log, .completion_log = completion_log };
}

pub fn prepareComplete(gs: *GameState, id: types.ContractId, broken: bool) !PreparedCompletion {
    return prepareCompletion(gs, gs.contracts.getPtr(id) orelse return error.UnknownContract, broken);
}

pub fn commitComplete(gs: *GameState, prepared: *const PreparedCompletion) void {
    if (!prepared.active) return;
    if (prepared.bonus) |bonus| gs.commitTreasuryPosting(bonus);
    // Nothing below reads the company's world or rotation count that
    // `closeCompleted` sets.
    closeCompleted(gs, gs.contracts.getPtr(prepared.id).?);
    gs.reputation += prepared.gain;
    gs.commitStandingAdjustment(prepared.employer);
    if (prepared.enemy) |enemy| gs.commitStandingAdjustment(enemy);
    gs.event_log.appendAssumeCapacity(.{ .day = gs.clock.day_index, .category = .contract, .company = prepared.company, .contract = prepared.id, .text = prepared.standing_log });
    personnel.commitContractTour(gs, prepared.company, prepared.tour);
    personnel.commitProfitShare(gs, prepared.id, prepared.company, prepared.shares);
    if (prepared.morale_log) |line| {
        _ = personnel.adjustMoraleAll(gs, tuning.person.morale_contract_strong);
        gs.event_log.appendAssumeCapacity(.{ .day = gs.clock.day_index, .category = .rotation, .company = prepared.company, .contract = prepared.id, .text = line });
    }
    gs.event_log.appendAssumeCapacity(.{ .day = gs.clock.day_index, .category = .contract, .company = prepared.company, .contract = prepared.id, .text = prepared.completion_log });
}

pub fn complete(gs: *GameState, c: *contract_mod.Contract, broken: bool) !void {
    var prepared = try prepareComplete(gs, c.id, broken);
    defer prepared.deinit();
    commitComplete(gs, &prepared);
}

pub const PreparedBattleRecord = struct {
    id: types.ContractId,
    victory_points: i32,
    pool_remaining: i64,
    completion: ?PreparedCompletion,
    objective_log: ?[]const u8,
    pub fn deinit(self: *PreparedBattleRecord) void {
        if (self.completion) |*p| p.deinit();
    }
};

pub fn prepareRecordBattle(gs: *GameState, id: types.ContractId, enemy_bv: i64, score: i32) !PreparedBattleRecord {
    const c = gs.contracts.getPtr(id) orelse return error.UnknownContract;
    var projected = c.*;
    projected.victory_points += score * tuning.contract.vp_per_score;
    if (projected.objective != .attrition) return .{ .id = id, .victory_points = projected.victory_points, .pool_remaining = projected.enemy_pool_remaining, .completion = null, .objective_log = null };
    projected.enemy_pool_remaining = @max(0, projected.enemy_pool_remaining - enemy_bv);
    projected.victory_points += @intCast(@divTrunc(enemy_bv * 20, @max(1, projected.enemy_pool_bv)));
    if (projected.enemy_pool_remaining == 0) return .{ .id = id, .victory_points = projected.victory_points, .pool_remaining = projected.enemy_pool_remaining, .completion = try prepareCompletion(gs, &projected, true), .objective_log = null };
    if (projected.objectivesMet()) {
        try gs.reserveLog(1);
        var date: [10]u8 = undefined;
        const line = try std.fmt.allocPrint(gs.allocator(), "{s} [objective] {s}: opposition {d}% destroyed — objectives substantially met; `complete` to close out, or keep grinding", .{ gs.clock.date.text(&date), @tagName(projected.kind), projected.poolDestroyedPct() });
        return .{ .id = id, .victory_points = projected.victory_points, .pool_remaining = projected.enemy_pool_remaining, .completion = null, .objective_log = line };
    }
    return .{ .id = id, .victory_points = projected.victory_points, .pool_remaining = projected.enemy_pool_remaining, .completion = null, .objective_log = null };
}

pub fn commitRecordBattle(gs: *GameState, prepared: *const PreparedBattleRecord) void {
    const c = gs.contracts.getPtr(prepared.id).?;
    c.victory_points = prepared.victory_points;
    c.enemy_pool_remaining = prepared.pool_remaining;
    if (prepared.completion) |*completion| commitComplete(gs, completion) else if (prepared.objective_log) |line| gs.event_log.appendAssumeCapacity(.{ .day = gs.clock.day_index, .category = .contract, .company = c.assigned_company, .contract = c.id, .text = line });
}

pub fn recordBattle(gs: *GameState, c: *contract_mod.Contract, enemy_bv: i64, score: i32) !void {
    var prepared = try prepareRecordBattle(gs, c.id, enemy_bv, score);
    defer prepared.deinit();
    commitRecordBattle(gs, &prepared);
}

/// The breach clause's clawback (ARCH §7; CamOps payment terms): the
/// advance pro-rated over the part of the term not yet served on the
/// campaign day, so a contract breached on its first day returns it whole
/// and one breached at term returns nothing. Every outfit's breach on
/// station owes it (docs/p5d-conflict-world-design.md §D "Release",
/// R12-D4). Pure.
pub fn breachClawback(gs: *const GameState, c: *const contract_mod.Contract) types.CBills {
    const total_days: i64 = @as(i64, c.terms.length_months) * types.days_per_month;
    const elapsed: i64 = if (c.start_day) |s| @as(i64, gs.clock.day_index) - @as(i64, s) else 0;
    const remaining_frac_bp: types.Bp = @intCast(std.math.clamp(@divTrunc((total_days - elapsed) * 10_000, @max(1, total_days)), 0, 10_000));
    return types.applyBp(c.terms.advanceAmount(), remaining_frac_bp);
}

/// Every outfit's breached close: the contract `breached` on the campaign
/// day. Its company's world is its caller's (`finishTour` on station,
/// `abortInTransit` on the road). Cannot fail.
fn markBreached(gs: *const GameState, c: *contract_mod.Contract) void {
    c.status = .breached;
    c.breach_day = gs.clock.day_index;
}

/// Every outfit's recall in transit (ARCH §7): aborted, `breached` on the
/// campaign day with no clawback and no fee, its company turned around at
/// the world it was bound for. Cannot fail.
fn abortInTransit(gs: *GameState, c: *contract_mod.Contract) void {
    markBreached(gs, c);
    if (gs.force(c.assigned_company)) |f| f.location_planet = c.planet_key;
}

/// The breach clause: recalled early, or combat-ineffective with no
/// replacements in time. Pro-rated advance back (`breachClawback`),
/// remainder forfeited, reputation −2, and the employer's faction cools
/// for a year.
pub fn breach(gs: *GameState, c: *contract_mod.Contract, reason: []const u8) !void {
    if (!c.isRunning()) return;
    const clawback = breachClawback(gs, c);
    if (clawback > 0) {
        try gs.postTransaction(.{
            .day = gs.clock.day_index,
            .amount = -clawback,
            .category = .breach_clawback,
            .company = c.assigned_company,
            .contract = c.id,
            .note = "advance clawback",
        });
    }
    markBreached(gs, c);
    // Morale: a breach shames everyone.
    _ = @import("personnel.zig").adjustMoraleAll(gs, tuning.person.morale_contract_breached);
    try gs.log(.rotation, .{ .company = c.assigned_company, .contract = c.id }, "[morale] the breach is felt across the outfit ({d} morale)", .{tuning.person.morale_contract_breached});
    gs.reputation -= 2;
    try gs.faction_cooling.append(gs.allocator(), .{ .faction = c.employer_key, .until_day = gs.clock.day_index + cooling_days });
    const standing_now = try gs.adjustStanding(c.employer_key, -tuning.contract.standing_breach_loss);
    try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[standing] {s} −{d} → {d}", .{ c.employer_key, tuning.contract.standing_breach_loss, standing_now });
    finishTour(gs, c);
    try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[{s}] CONTRACT BREACHED ({s}) — {s} clawed back, remainder forfeited, {s} employers cool for a year", .{
        @tagName(c.kind), reason, try types.moneyText(gs.allocator(), clawback), c.employer_key,
    });
}

/// Performance failure at the end of term (CamOps: failure is not
/// breach). The term was served, so nothing is clawed back and the employer
/// does not cool — but the tour earns no reputation, the employer marks you
/// down, and the outfit feels it.
pub fn fail(gs: *GameState, c: *contract_mod.Contract, reason: []const u8) !void {
    if (c.status != .active) return;
    const t = tuning.contract;
    c.status = .failed;
    c.breach_day = gs.clock.day_index;
    gs.reputation += t.failure_reputation;
    _ = @import("personnel.zig").adjustMoraleAll(gs, tuning.person.morale_contract_breached);
    try gs.log(.rotation, .{ .company = c.assigned_company, .contract = c.id }, "[morale] the failure is felt across the outfit ({d} morale)", .{tuning.person.morale_contract_breached});
    const standing_now = try gs.adjustStanding(c.employer_key, -t.standing_failure_loss);
    try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[standing] {s} −{d} → {d}", .{ c.employer_key, t.standing_failure_loss, standing_now });
    finishTour(gs, c);
    try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[{s}] CONTRACT FAILED ({s}, score {d}, {d} VP) — reputation {d}; the term was served, so no clawback and no cooling", .{
        @tagName(c.kind), reason, c.score, c.victory_points, t.failure_reputation,
    });
}

/// Shared end-of-tour bookkeeping: the company stays on the world it
/// worked until recalled or redeployed. Cannot fail.
fn finishTour(gs: *GameState, c: *const contract_mod.Contract) void {
    if (gs.force(c.assigned_company)) |f| {
        f.location_planet = c.planet_key;
        f.contracts_since_rotation += 1;
    }
}

/// Send a company home from wherever it is. Recalling mid-contract is a
/// breach. Returns the days until it arrives.
pub fn recall(gs: *GameState, company: types.ForceId) !u32 {
    if (gs.deploymentContract(company)) |c| {
        if (c.status == .active) try breach(gs, c, "recalled by command") else abortInTransit(gs, c);
    }
    const f = gs.force(company) orelse return 0;
    const from_key = f.location_planet orelse return 0;
    const days = returnDays(gs, company, from_key) orelse return 0;
    startHome(gs, company, days);
    try gs.log(.contract, .{ .company = company }, "[movement] {s} recalled home — {d} days in transit", .{ f.name, days });
    return days;
}

/// Merc company `id` walks out on its running contract as it dissolves
/// (docs/p5d-conflict-world-design.md §D "Release", R11b-D7, R12-D4), or
/// on station as combat-ineffective past the grace window
/// (`checkEffectiveness`; decision U2): the player's recall of its root
/// company force with the player's own effects omitted. On station the
/// contract is breached, the pro-rated advance
/// (`breachClawback`) debited quietly from its base HQ's funds
/// (`rivals.chargeMercCompanyFunds`) and its tour finished (`finishTour`);
/// in transit it is aborted with no clawback (`abortInTransit`). Then the
/// company starts home by the recall travel rule (`returnDays` from the
/// contract's world, `startHome`), and the NPC return step brings it home
/// on its day. No ledger row, line, morale, reputation, cooling or
/// standing, which are the player's (R11b-D4, R12-D6). A company with no
/// running contract, or no root company force, is untouched. The road home
/// and the base are found before the first change: `CorruptSave` for no
/// road home or no base HQ, nothing changed. Draws nothing.
pub fn breachMercCompanyContract(gs: *GameState, id: types.MercCompanyId) error{CorruptSave}!void {
    const company = rivals_m.mercCompanyForce(gs, id) orelse return;
    const c = gs.deploymentContract(company) orelse return;
    const days = returnDays(gs, company, c.planet_key) orelse return error.CorruptSave;
    const on_station = c.status == .active;
    // The debit is the first change and refuses before it, so a company
    // with no base changes nothing.
    try rivals_m.chargeMercCompanyFunds(gs, id, if (on_station) breachClawback(gs, c) else 0);
    if (on_station) {
        markBreached(gs, c);
        finishTour(gs, c);
    } else abortInTransit(gs, c);
    startHome(gs, company, days);
}

/// The road home every outfit's company takes (ARCH §9.7;
/// docs/p5d-conflict-world-design.md §A "NPC company location and
/// travel"): the days from the world keyed `from_key` to its home HQ's
/// world (`GameState.homeHqFor`), `logistics.daysBetween`. Null when it has
/// no home HQ or either world is no catalog world. Pure.
pub fn returnDays(gs: *GameState, company: types.ForceId, from_key: []const u8) ?u32 {
    const home = gs.hqs.getPtr(gs.homeHqFor(company)) orelse return null;
    const a = planet_mod.find(from_key) orelse return null;
    const b = planet_mod.find(home.planet_key) orelse return null;
    return logistics.daysBetween(a, b);
}

/// Put a company on the road home, `days` (`returnDays`) from today: it
/// leaves its world and is home on `return_eta_day` (`reachHome`). Every
/// outfit's; writes no line. Cannot fail.
pub fn startHome(gs: *GameState, company: types.ForceId, days: u32) void {
    const f = gs.force(company) orelse return;
    f.return_eta_day = gs.clock.day_index + days;
    f.location_planet = null;
}

/// A company on the road home is home on `day` (`startHome`).
pub fn homeDue(f: *const force_mod.Force, day: u32) bool {
    return if (f.return_eta_day) |eta| day >= eta else false;
}

/// A company is home (ARCH §9.7): off the road and on no world but its home
/// HQ's. Every outfit's; the player's carriers and line are its caller's.
/// Cannot fail.
pub fn reachHome(f: *force_mod.Force) void {
    f.return_eta_day = null;
    f.location_planet = null;
}

/// A contract in transit reaches its world on `day` (ARCH §7).
pub fn arrivalDue(c: *const contract_mod.Contract, day: u32) bool {
    return c.status == .transit and if (c.arrive_day) |arrival| day >= arrival else false;
}

/// A contract on station has served its term on `day` (ARCH §7).
pub fn termServed(c: *const contract_mod.Contract, day: u32) bool {
    return c.status == .active and if (c.end_day) |end| day >= end else false;
}

/// Every outfit's arrival (ARCH §7; docs/p5d-conflict-world-design.md §A
/// "NPC company location and travel"): on station from today, the term
/// running `termDays` from today, its company on the contract's world. The
/// player's arrival line and contract-world board are its caller's. Cannot
/// fail.
pub fn arrive(gs: *GameState, c: *contract_mod.Contract) void {
    c.status = .active;
    c.start_day = gs.clock.day_index;
    c.end_day = gs.clock.day_index + contract_mod.termDays(c.terms.length_months);
    if (gs.force(c.assigned_company)) |f| f.location_planet = c.planet_key;
}

/// The employer served the breach notice on `day`: the contract fell below
/// half strength and `checkEffectiveness` opened the `grace_days` window.
/// True of any outfit's contract; the notice stop reads only the player's
/// (`checklist.advanceStop`).
pub fn breachNoticeServed(c: *const contract_mod.Contract, day: u32) bool {
    return c.status == .active and c.ineffective_since == day;
}

/// What the combat-ineffectiveness clock does to a contract on station
/// today: nothing, the window clears (back at or above the floor), the
/// window opens (below it), or the window has run `grace_days` and the
/// contract is breached.
const EffectivenessStep = enum { steady, cleared, opened, expired };

/// The clock's step for contract `c` on `today`, given whether its company
/// meets the floor today (`combatEffective`). Every outfit's. Pure.
fn effectivenessStep(c: *const contract_mod.Contract, effective: bool, today: u32) EffectivenessStep {
    if (effective) return if (c.ineffective_since != null) .cleared else .steady;
    const since = c.ineffective_since orelse return .opened;
    return if (today >= since + grace_days) .expired else .steady;
}

/// Daily: the combat-ineffectiveness clock (ARCH §7 "Breach clause";
/// docs/p5d-conflict-world-design.md §L principle 3, decision U2), one rule
/// for every contract on station, the player's and every merc company's.
/// Below `effective_min_pct` of the committed force (`fieldableBv`,
/// `combatEffective`) the grace window opens in `ineffective_since` (buy
/// local replacements with local funds); back at or above, it clears;
/// expired unfilled, the contract is breached. `committed_bv` is the
/// snapshot taken at acceptance; only battle moves the live figure against
/// it, because selling, stripping, mothballing and transferring a hull are
/// refused while its company is deployed. The player's contract logs the
/// opening and clearing (the opening is the employer's notice,
/// `breachNoticeServed`) and is breached by `breach`. A merc company's is
/// quiet and is breached by `breachIneffectiveMercContract`. Draws nothing.
pub fn checkEffectiveness(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .active or c.committed_bv <= 0) continue;
        const now = fieldableBv(gs, c.assigned_company);
        const step = effectivenessStep(c, combatEffective(now, c.committed_bv), gs.clock.day_index);
        switch (step) {
            .steady, .expired => {},
            .cleared => c.ineffective_since = null,
            .opened => c.ineffective_since = gs.clock.day_index,
        }
        switch (gs.contractOutfit(c)) {
            .player => switch (step) {
                .steady => {},
                .cleared => try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[objective] company back above half strength — employer satisfied", .{}),
                .opened => try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[objective] COMBAT-INEFFECTIVE: fieldable {d} BV of {d} committed — {d} days to buy replacements locally (the contract world's hulls are on the home HQ's Market board, marked @world) or be declared in breach", .{
                    now, c.committed_bv, grace_days,
                }),
                .expired => try breach(gs, c, "combat-ineffective past the grace window"),
            },
            .merc_company => |id| if (step == .expired) try breachIneffectiveMercContract(gs, id, c),
        }
    }
}

/// Merc company `id`'s contract `c` on station is breached as
/// combat-ineffective past the grace window (`checkEffectiveness`;
/// docs/p5d-conflict-world-design.md decisions U2, U3): by
/// `breachMercCompanyContract`, the player's recall with the player's own
/// effects omitted, so the company leaves the forces present today. Each
/// player contract holding a position (`Contract.holdsPosition`) whose
/// opposing side is `c`'s (`merc_contracts.opposes`) gets one `.contract`
/// log line tagged with it and its company, `[opposition]` and the
/// company's leaving (`merc_contracts.leavingNoticeText`); none when no
/// such position is held.
/// Every notice is formatted and its log room reserved before the breach's
/// first change (rules 12, 17), so an error changes nothing. Draws nothing.
fn breachIneffectiveMercContract(gs: *GameState, id: types.MercCompanyId, c: *const contract_mod.Contract) !void {
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    const sa = scratch.allocator();
    var notices: std.ArrayListUnmanaged(state_mod.LogEntry) = .empty;
    if (c.conflict_id != .none) for (gs.contracts.values()) |*held| {
        if (!gs.contractOwnedByPlayer(held) or !held.holdsPosition()) continue;
        if (!merc_contracts.opposes(gs, held, c, gs.clock.day_index)) continue;
        const text = try merc_contracts.leavingNoticeText(sa, gs, id, c);
        try notices.append(sa, try gs.prepareLog(.contract, .{ .company = held.assigned_company, .contract = held.id }, "[opposition] {s}", .{text}));
    };
    try gs.reserveLog(notices.items.len);
    try breachMercCompanyContract(gs, id);
    for (notices.items) |entry| gs.commitLog(entry);
}

/// The transports that sailed with a company go back to
/// their berths once it is home. Returns how many.
pub fn releaseCarriers(gs: *GameState, company: types.ForceId) !u32 {
    var n: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!u.ownedByPlayer() or !u.kind.isTransport() or u.force != company) continue;
        if (gs.force(company)) |f| {
            for (f.units.items, 0..) |id, i| if (id == u.id) {
                _ = f.units.orderedRemove(i);
                break;
            };
        }
        u.force = .none;
        if (gs.person(u.pilot)) |p| p.assigned_force = .none;
        n += 1;
    }
    return n;
}

/// Payday: standing drifts back toward neutral — grudges and gratitude
/// both fade.
pub fn driftStanding(gs: *GameState) void {
    const step = tuning.contract.standing_drift_per_month;
    var it = gs.faction_standing.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr;
        if (v.* > 0) v.* -= @min(step, v.*) else if (v.* < 0) v.* += @min(step, -v.*);
    }
}

/// Daily: the player's companies travelling home arrive (`reachHome`),
/// their ships back in their berths, each with a line. A merc company's
/// return is `merc_contracts.runDaily`'s.
pub fn runReturns(gs: *GameState) !void {
    var it = gs.forces.iterator();
    while (it.next()) |entry| {
        const f = entry.value_ptr;
        if (!f.ownedByPlayer() or !homeDue(f, gs.clock.day_index)) continue;
        reachHome(f);
        const ships = try releaseCarriers(gs, f.id);
        try gs.log(.contract, .{ .company = f.id }, "[movement] {s} is home{s}", .{ f.name, if (ships > 0) " — its ships return to their berths" else "" });
    }
}

// ---- C4b exec wrappers and handlers ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execCompleteContract(gs: *GameState, cid: @FieldType(Command, "complete_contract")) Error!Result {
    const c = gs.contracts.getPtr(cid) orelse return Error.UnknownContract;
    if (c.status != .active) return Error.UnknownContract;
    if (!c.objectivesMet()) return Error.ObjectivesNotMet;
    try complete(gs, c, false);
    return .{};
}

pub fn execRecallCompany(gs: *GameState, company: @FieldType(Command, "recall_company")) Error!Result {
    const f = gs.force(company) orelse return Error.UnknownForce;
    if (f.echelon != .company) return Error.NotACompany;
    if (f.return_eta_day != null) return Error.CompanyInTransit;
    _ = try recall(gs, company);
    return .{};
}

pub fn execConfirmOrders(gs: *GameState, id: @FieldType(Command, "confirm_orders")) Error!Result {
    const battle = @import("battle.zig");
    const c = gs.contracts.getPtr(id) orelse return Error.UnknownContract;
    if (!battle.inContactWindow(gs, c)) return Error.NoContact;
    // The line is prepared before the confirmation so an allocation failure
    // changes nothing (rules 11–12). `orders_day` keys the confirmation to
    // the stored schedule (`battle.ordersConfirmed`); the line names the day
    // it is fought.
    const entry = try gs.prepareLog(.battle, .{ .company = c.assigned_company, .contract = id }, "[orders] battle orders given for the engagement on day {d}", .{battle.nextEngagementDay(gs, c).?});
    c.orders_day = c.next_battle_day;
    gs.commitLog(entry);
    return .{};
}

pub fn execAcceptContract(gs: *GameState, a: @FieldType(Command, "accept_contract")) Error!Result {
    acceptContract(gs, a.offer, a.company) catch |err| return @errorCast(err);
    // The accepted contract has the same id as the offer (assigned at generation).
    return .{ .contract = a.offer };
}

fn completionFixture(gs: *GameState, terminal: bool) !types.ContractId {
    const company = try gs.createForce("Alpha", .company, .none);
    const person = try gs.hirePerson("Award", "Holder", .mekwarrior);
    gs.person(person).?.assigned_force = company;
    gs.person(person).?.shares = 1;
    const id: types.ContractId = @enumFromInt(1);
    try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = 100_000, .category = .contract_payment, .contract = id });
    try gs.contracts.put(gs.allocator(), id, .{
        .id = id,
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = company,
        .monthly_net = 300_000,
        .objective = .attrition,
        .enemy_pool_bv = 100,
        .enemy_pool_remaining = if (terminal) 50 else 25,
        .victory_points = 20,
        .end_day = 180,
    });
    return id;
}

test "recordBattle is atomic through terminal completion and retries equivalently" {
    const digest = @import("digest.zig");
    var failed = false;
    var successful_hash: ?u64 = null;
    var i: usize = 0;
    while (true) : (i += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
        const id = try completionFixture(&gs, true);
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (recordBattle(&gs, gs.contracts.getPtr(id).?, 50, 4)) |_| {
            try std.testing.expectEqual(contract_mod.ContractStatus.completed, gs.contracts.getPtr(id).?.status);
            try std.testing.expect(gs.person(@enumFromInt(1)).?.hasAward("commendation"));
            successful_hash = digest.stateHash(&gs);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed = true;
        }
    }
    try std.testing.expect(failed);

    var clean = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer clean.deinit();
    const clean_id = try completionFixture(&clean, true);
    try recordBattle(&clean, clean.contracts.getPtr(clean_id).?, 50, 4);
    try std.testing.expectEqual(digest.stateHash(&clean), successful_hash.?);
}

test "recordBattle leaves a substantially-met attrition contract unchanged on allocation failure" {
    const digest = @import("digest.zig");
    var failed = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
        const id = try completionFixture(&gs, false);
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (recordBattle(&gs, gs.contracts.getPtr(id).?, 10, 1)) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed = true;
        }
    }
    try std.testing.expect(failed);

    var success = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer success.deinit();
    const complete_id = try completionFixture(&success, false);
    try recordBattle(&success, success.contracts.getPtr(complete_id).?, 10, 1);
    const c = success.contracts.getPtr(complete_id).?;
    try std.testing.expectEqual(contract_mod.ContractStatus.active, c.status);
    try std.testing.expect(c.objectivesMet());
    try std.testing.expectEqual(@as(usize, 1), success.event_log.items.len);
}

test "complete closes ordinarily without an early bonus and leaves inactive contracts alone" {
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer gs.deinit();
    const id = try completionFixture(&gs, true);
    try complete(&gs, gs.contracts.getPtr(id).?, false);
    try std.testing.expectEqual(contract_mod.ContractStatus.completed, gs.contracts.getPtr(id).?.status);
    for (gs.ledger.transactions.items) |txn| try std.testing.expect(!std.mem.eql(u8, txn.note, "early completion bonus"));
    const before = digest.stateHash(&gs);
    try complete(&gs, gs.contracts.getPtr(id).?, false);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "completion applies same-faction standing changes sequentially and logs both results" {
    var gs = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer gs.deinit();
    const id = try completionFixture(&gs, true);
    const c = gs.contracts.getPtr(id).?;
    c.enemy_key = c.employer_key;
    _ = try gs.adjustStanding(c.employer_key, 95);
    try complete(&gs, c, false);
    try std.testing.expectEqual(@as(i32, 97), gs.standing("LC"));
    try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[0].text, "LC +7 → 100 · LC −3 → 97") != null);
}

test "complete leaves the full campaign digest unchanged on every preparation failure" {
    const digest = @import("digest.zig");
    var failed = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
        const id = try completionFixture(&gs, true);
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (complete(&gs, gs.contracts.getPtr(id).?, true)) |_| {
            try std.testing.expectEqual(contract_mod.ContractStatus.completed, gs.contracts.getPtr(id).?.status);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed = true;
        }
    }
    try std.testing.expect(failed);
}

test "confirm_orders leaves the full campaign digest unchanged when its log line cannot be allocated" {
    const digest = @import("digest.zig");
    const battle = @import("battle.zig");
    var failed = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
        const id = try completionFixture(&gs, false);
        // In the contact window: the engagement is due tomorrow.
        gs.contracts.getPtr(id).?.next_battle_day = gs.clock.day_index + 1;
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (commands.execute(&gs, .{ .confirm_orders = id })) |_| {
            const c = gs.contracts.getPtr(id).?;
            try std.testing.expect(battle.ordersConfirmed(c));
            try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[gs.event_log.items.len - 1].text, "[orders] battle orders given") != null);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed = true;
        }
    }
    try std.testing.expect(failed);
}

test "execAcceptContract returns the ContractId of the accepted contract" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 100 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    try std.testing.expect(gs.contract_offers.items.len > 0);
    const offer_id = for (gs.contract_offers.items) |o| {
        if (contract_market.offerEligible(&gs, &o, co)) break o.id;
    } else return error.TestUnexpectedResult;
    const r = try commands.execute(&gs, .{ .accept_contract = .{ .offer = offer_id, .company = co } });
    // The returned contract id is non-none and matches the accepted offer.
    try std.testing.expect(r.contract != .none);
    try std.testing.expectEqual(offer_id, r.contract);
    // The id keys the new entry in gs.contracts.
    try std.testing.expect(gs.contracts.contains(r.contract));
}

test "attrition contracts break when the pool does; duration ones don't care" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 50 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");

    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .start_day = 0,
        .end_day = 180,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    onAccept(&gs, c);
    try std.testing.expectEqual(contract_mod.ObjectiveKind.attrition, c.objective);
    try std.testing.expect(c.enemy_pool_bv > c.committed_bv);

    // Grind 80% of the pool: objectives substantially met, still active.
    try recordBattle(&gs, c, @divTrunc(c.enemy_pool_bv * 8, 10), 2);
    try std.testing.expect(c.objectivesMet());
    try std.testing.expectEqual(contract_mod.ContractStatus.active, c.status);
    // Finish it: pool broken → completed with a bonus and VP-scaled reputation.
    const funds_before = gs.funds;
    try recordBattle(&gs, c, c.enemy_pool_remaining, 1);
    try std.testing.expectEqual(contract_mod.ContractStatus.completed, c.status);
    try std.testing.expect(gs.funds > funds_before);
    try std.testing.expect(gs.reputation >= 2);
    try std.testing.expectEqualStrings("galatea", gs.force(co).?.location_planet.?);
}

test "the breach clause: clawback, reputation, cooling employer" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 51 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .FS, .paymaster);
    const co = try gs.createForce("Alpha", .company, .none);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "FS",
        .enemy_key = "PER",
        .planet_key = "caph",
        .terms = .{ .length_months = 12, .base_pay_month = 400_000, .advance_pct = 25 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .start_day = 0,
        .end_day = 360,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    gs.clock.day_index = 90; // a quarter in: 75% of the advance comes back
    const rep_before = gs.reputation;
    const funds_before = gs.funds;
    _ = try recall(&gs, co);
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, c.status);
    try std.testing.expectEqual(funds_before - @divTrunc(c.terms.advanceAmount() * 3, 4), gs.funds);
    try std.testing.expectEqual(rep_before - 2, gs.reputation);
    try std.testing.expect(gs.factionCooling("FS"));
    try std.testing.expect(!gs.factionCooling("LC"));
    try std.testing.expect(gs.force(co).?.return_eta_day != null);
}

test "combat-ineffective past the grace window is breach" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 52 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .DC, .chief_engineer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "DC",
        .enemy_key = "LC",
        .planet_key = "dyev",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .start_day = 0,
        .end_day = 90,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    onAccept(&gs, c);

    // Wreck most of the company.
    var uit = gs.units.iterator();
    var wrecked: u32 = 0;
    while (uit.next()) |entry| {
        if (entry.value_ptr.kind == .mek and wrecked < 12) {
            entry.value_ptr.status = .destroyed;
            wrecked += 1;
        }
    }
    try checkEffectiveness(&gs);
    try std.testing.expect(c.ineffective_since != null);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, c.status);
    gs.clock.day_index += grace_days + 1;
    try checkEffectiveness(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, c.status);
}

test "breachNoticeServed: only on the day the grace window opens, while the contract runs; advanceStop agrees" {
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 52 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .DC, .chief_engineer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "DC",
        .enemy_key = "LC",
        .planet_key = "dyev",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .start_day = 0,
        .end_day = 90,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    onAccept(&gs, c);
    gs.clock.day_index = 5;
    var wrecked: u32 = 0;
    for (gs.units.values()) |*u| if (u.kind == .mek and wrecked < 12) {
        u.status = .destroyed;
        wrecked += 1;
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const watch = try checklist.watchDay(arena.allocator(), &gs);

    try std.testing.expect(!breachNoticeServed(c, 5));
    try checkEffectiveness(&gs);
    // The day `checkEffectiveness` opens the window, and no other.
    try std.testing.expect(breachNoticeServed(c, 5));
    try std.testing.expect(!breachNoticeServed(c, 4));
    try std.testing.expect(!breachNoticeServed(c, 6));
    // Consumer: the stop owner names the notice and its contract that day.
    const stop = checklist.advanceStop(&gs, &watch) orelse return error.TestExpectedStop;
    try std.testing.expectEqual(checklist.StopReason.employer_notice, stop.reason);
    try std.testing.expectEqual(c.id, stop.contract);
    // The window stays open the next day; the notice is not served again.
    gs.clock.day_index = 6;
    try checkEffectiveness(&gs);
    try std.testing.expectEqual(@as(?u32, 5), c.ineffective_since);
    try std.testing.expect(!breachNoticeServed(c, 6));
    if (checklist.advanceStop(&gs, &watch)) |s| try std.testing.expect(s.reason != .employer_notice);
    // A contract no longer running serves nothing.
    gs.clock.day_index = 5;
    c.status = .breached;
    try std.testing.expect(!breachNoticeServed(c, 5));
    if (checklist.advanceStop(&gs, &watch)) |s| try std.testing.expect(s.reason != .employer_notice);
}

test "standing rises with the employer and falls with the enemy on completion, drops on breach, drifts home" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1221 });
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
        .victory_points = 30,
    });
    try complete(&gs, gs.contracts.getPtr(@enumFromInt(1)).?, true);
    try std.testing.expect(gs.standing("LC") >= 5);
    try std.testing.expect(gs.standing("DC") < 0);
    const lc_after = gs.standing("LC");
    driftStanding(&gs);
    try std.testing.expectEqual(lc_after - 1, gs.standing("LC"));
    // A breach with the Combine costs a further `standing_breach_loss`.
    try gs.contracts.put(gs.allocator(), @enumFromInt(2), .{
        .id = @enumFromInt(2),
        .kind = .garrison_duty,
        .employer_key = "DC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    try breach(&gs, gs.contracts.getPtr(@enumFromInt(2)).?, "test");
    try std.testing.expect(gs.standing("DC") <= -20);
}

test "the verdict grades by victory points; failure is the score at term" {
    var c: contract_mod.Contract = .{ .id = @enumFromInt(1), .kind = .planetary_assault, .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 400_000 }, .status = .active, .assigned_company = @enumFromInt(1), .monthly_net = 300_000 };
    c.victory_points = 20;
    try std.testing.expectEqualStrings("satisfactory", c.grade());
    c.victory_points = 25;
    try std.testing.expectEqualStrings("strong", c.grade());
    c.victory_points = -3;
    try std.testing.expectEqualStrings("poor", c.grade());
    try std.testing.expectEqual(@as(i32, -5), contract_mod.Contract.fail_score);
}

test "a performance failure at term is .failed — no clawback, no cooling, VP counted once" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1201 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .FS, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid, // arc-less kind: no arc finale interferes with the score check
        .employer_key = "FS",
        .enemy_key = "CC",
        .planet_key = "caph",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000, .advance_pct = 25 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .start_day = 0,
        .end_day = 90,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    onAccept(&gs, c);
    // Two lost fights on the books: score −3 each, VP banked as they happen.
    c.score = -6;
    try recordBattle(&gs, c, 0, -3);
    try recordBattle(&gs, c, 0, -3);
    const vp_before = c.victory_points;
    try std.testing.expectEqual(@as(i32, -30), vp_before);
    const rep_before = gs.reputation;
    gs.clock.day_index = 90;
    try @import("tick.zig").advanceDay(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.failed, c.status);
    try std.testing.expectEqual(vp_before, c.victory_points); // not re-added at term
    try std.testing.expectEqual(rep_before + tuning.contract.failure_reputation, gs.reputation);
    try std.testing.expect(!gs.factionCooling("FS"));
    try std.testing.expect(gs.standing("FS") < 0);
    // No clawback: whatever else the day posted, nothing is filed as one.
    try std.testing.expectEqual(@as(i64, 0), @import("../econ/finance.zig").summarize(&gs.ledger, 0, 1000, .all).category(.breach_clawback));
}

/// Resolve an offer from `contract_offers` by its typed ContractId.
fn findOffer(gs: *GameState, offer_id: types.ContractId) ?usize {
    for (gs.contract_offers.items, 0..) |o, i| {
        if (o.id == offer_id) return i;
    }
    return null;
}

/// Whether a position may still be taken (docs/p5d-conflict-world-design.md
/// §A "Arriving late" and "Both sides"; decisions D15, D16):
/// `error.TooLateToArrive` once the day is past its `close_day`, and
/// `error.OppositeSide` while `outfit`, the accepting company's, holds a
/// position on the other side of the same war (`Contract.holdsPosition`,
/// `GameState.contractOutfit`; `politics.warOf`: a threat and the standing
/// need it threatens are one war, whose need's position is its defender's,
/// decision Q8): both sides are barred per outfit, so another outfit's
/// position never refuses it. A position with no backer is never refused
/// for either. Before both, `error.PositionFilled` for an offer an NPC bid
/// filled (`Contract.filled`; §G "Competition for positions", decision O8).
/// Pure.
pub fn requireOpenPosition(gs: *const GameState, offer: *const contract_mod.Contract, outfit: types.Outfit) error{ PositionFilled, TooLateToArrive, OppositeSide }!void {
    if (offer.filled != null) return error.PositionFilled;
    return requireSlotOpen(gs, .{ .close_day = offer.close_day, .conflict_id = offer.conflict_id, .side = offer.side }, outfit);
}

/// A position's place in its backing conflict: the last day it may be
/// taken, the conflict and the side.
pub const PositionSlot = struct {
    close_day: ?u32,
    conflict_id: types.ConflictId,
    side: contract_mod.ConflictSide,
};

/// `requireOpenPosition` of a position not yet drawn: an NPC hire asks it
/// before it draws the terms. Pure.
pub fn requireSlotOpen(gs: *const GameState, slot: PositionSlot, outfit: types.Outfit) error{ TooLateToArrive, OppositeSide }!void {
    if (slot.close_day) |close| if (gs.clock.day_index > close) return error.TooLateToArrive;
    if (slot.conflict_id == .none) return;
    const war = politics.warOf(gs, slot.conflict_id);
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id == .none or c.side == slot.side or !c.holdsPosition()) continue;
        if (politics.warOf(gs, c.conflict_id) == war and std.meta.eql(gs.contractOutfit(c), outfit)) return error.OppositeSide;
    }
}

/// The force a position names is a company (`UnknownForce`, `NotACompany`):
/// every outfit's acceptance asks it first. Pure.
pub fn requireCompany(gs: *GameState, company_id: types.ForceId) error{ UnknownForce, NotACompany }!*force_mod.Force {
    const company = gs.force(company_id) orelse return error.UnknownForce;
    if (company.echelon != .company) return error.NotACompany;
    return company;
}

/// A company is free to take a position (ARCH §9.7): not out on a contract
/// of any outfit (`CompanyDeployed`; the walk is keyed by the company, and a
/// company on its own contract is deployed whoever owns it) and not on the
/// road home (`CompanyInTransit`). Every outfit's acceptance asks it. Pure.
pub fn requireCompanyFree(gs: *GameState, company_id: types.ForceId) error{ CompanyDeployed, CompanyInTransit }!void {
    if (gs.deploymentContract(company_id) != null) return error.CompanyDeployed;
    if (gs.force(company_id)) |company| if (company.return_eta_day != null) return error.CompanyInTransit;
}

/// Days a company takes to a world from where it stands (ARCH §9.7;
/// docs/p5d-conflict-world-design.md §A "NPC company location and travel",
/// decision P5): the jumps from its world (`sites.sitePlanetKey`: the world
/// it idles on, else its home HQ's) to the world keyed `planet_key`, by
/// `logistics.daysForJumps`; with either world unknown, the jumps `dist_ly`
/// spans. The one travel rule every outfit's acceptance reckons
/// `transit_days` and `arrive_day` by. Pure.
pub fn transitDaysFor(gs: *GameState, company_id: types.ForceId, planet_key: []const u8, dist_ly: u32) u32 {
    var jumps: u32 = planet_mod.jumpsForLy(dist_ly);
    if (planet_mod.find(sites.sitePlanetKey(gs, .{ .company = company_id }) orelse "")) |from| {
        if (planet_mod.find(planet_key)) |to| jumps = planet_mod.jumpsBetween(from, to);
    }
    return logistics.daysForJumps(jumps);
}

pub fn acceptContract(gs: *GameState, offer_id: types.ContractId, company_id: types.ForceId) !void {
    // ---- VALIDATE: no mutation ----
    const offer_index = findOffer(gs, offer_id) orelse return error.NoSuchOffer;
    _ = try requireCompany(gs, company_id);
    if (!contract_market.offerEligible(gs, &gs.contract_offers.items[offer_index], company_id)) return error.OutOfRange;
    try requireCompanyFree(gs, company_id);
    try requireOpenPosition(gs, &gs.contract_offers.items[offer_index], gs.forceOutfit(company_id));

    // ---- PREPARE: reserve every fallible destination; no GameState mutation ----

    // The arc's actors, rivals and officers draw their streams on the
    // campaign's generator and join their maps (at the end, under new ids)
    // as they are prepared; a failed preparation puts every stream back and
    // removes them again (rule 12's rollback guard). The commit below
    // cannot fail.
    const prior_rng = gs.rng;
    const prior_actors = gs.actors.count();
    const prior_rivals = gs.rivals.count();
    const prior_officer_arcs = gs.officer_arcs.count();
    errdefer {
        gs.rng = prior_rng;
        while (gs.actors.count() > prior_actors) _ = gs.actors.pop();
        while (gs.rivals.count() > prior_rivals) _ = gs.rivals.pop();
        while (gs.officer_arcs.count() > prior_officer_arcs) _ = gs.officer_arcs.pop();
    }

    // Scratch arena for the load-out plan and move list; lives until return.
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    // Copy the offer (do NOT remove it yet); the offer already carries its
    // ContractId from generation time (C6a: no accept-time id draw).
    var c = gs.contract_offers.items[offer_index];
    c.status = .transit;
    c.assigned_company = company_id;
    // Transit from wherever the company stands (a redeploy).
    c.transit_days = transitDaysFor(gs, company_id, c.planet_key, c.dist_ly);
    c.arrive_day = gs.clock.day_index + c.transit_days;
    onAccept(gs, &c); // mutates only the local copy c
    // Pass gs.next_operation_id as the id_start; instantiateOpening reads it
    // but does NOT advance it — the commit phase below does that after all
    // fallible steps succeed (rules 7, 11-13: no counter advance before commit).
    try operations.instantiateOpening(gs, &c, gs.next_operation_id); // failure-atomic: c is still local
    // Attach actors for the arc (if any). Pass gs.next_actor_id as id_start;
    // instantiateActors does NOT advance it — the commit phase does that below (rules 7, 11-13).
    try actors_m.instantiateActors(gs, &c, gs.next_actor_id); // failure-atomic: c is still local
    // Attach rivals for the arc (if any). Called AFTER instantiateActors so actor RNG
    // consumption order is unchanged for existing saves (plan: RNG order).
    // instantiateRivals does NOT advance next_rival_id — the commit phase does (rules 7, 11-13).
    try rivals_m.instantiateRivals(gs, &c, gs.next_rival_id); // failure-atomic: c is still local
    // Attach officer arcs for the arc (if any). Called AFTER instantiateRivals so actor/rival
    // RNG consumption order is unchanged for existing saves (plan: RNG order).
    // instantiateOfficers does NOT advance next_officer_arc_id — the commit phase does (rules 7, 11-13).
    try officers_m.instantiateOfficers(gs, &c, gs.next_officer_arc_id); // failure-atomic: c is still local
    // The position faces what its backer gives it today, so a standing
    // need's garrison accepted while a threat to it is open faces the
    // threat (decision Q5), and an offensive position posted before a beat
    // faces the forces as the beat left them (decision B5).
    if (c.conflict_id != .none) {
        const opposition = try politics.positionOpposition(gs, c.conflict_id, c.side, gs.clock.day_index);
        c.setOpposition(opposition.enemy_key, opposition.force);
    }
    const money = acceptanceMoney(&c);
    c.monthly_net = money.monthly_net;

    // Signing money in, transit freight out (employer covers transport_pct;
    // the quartermaster's 2% shaves the rest).
    const signing = money.signing;
    var freight = types.applyBp(money.freight, commander_mod.costMultBp(gs.commander, .freight));
    // Your own ships lift what they can: query first (read-only), commit
    // in the commit phase. planLiftQuery and commitLift compute identical
    // plans since no unit state changes between the two.
    const lift = try lift_mod.planLiftQuery(gs, company_id);
    freight = types.applyBp(freight, logistics.transitFreightBp(lift.covered_bp, lift.own_jumpship));

    // Deployment defaults: computed from current state (same conditions
    // deploymentDefaults used), with projected funds after advance and charter.
    var has_supply = false;
    for (gs.supply_policies.items) |sp| if (sp.company == company_id) {
        has_supply = true;
    };
    var has_cash = false;
    for (gs.policies.items) |p| if (std.meta.eql(p.entity, .{ .company = company_id })) {
        has_cash = true;
    };
    const float = types.applyBp(signing, tuning.finance.field_float_bp);
    const do_float = float > 0 and (gs.funds + signing - freight) >= float;

    // Prepare the load-out: simulates moves, reserves dest stock-map capacity.
    // Pass transit_days explicitly; the contract is not yet in gs.contracts.
    const lo = try field_supply.prepareLoadOut(scratch, gs, company_id, c.transit_days);

    // Count log entries: lift line (if ships > 0) + deploy-defaults + loadout.
    const n_log: usize = @as(usize, @intFromBool(lift.ships > 0)) + 2;
    // Count ledger entries: advance + optional charter + optional float transfer (2).
    const n_ledger: usize = 1 + @as(usize, @intFromBool(freight > 0)) + @as(usize, if (do_float) 2 else 0);

    // Reserve all fallible destinations before the first GameState mutation.
    try gs.reserveLedger(n_ledger);
    try gs.reserveLog(n_log);
    try gs.contracts.ensureUnusedCapacity(gs.allocator(), 1);
    // Reserve lift hull capacity: commitLift's ensureUnusedCapacity is then a no-op.
    if (gs.forces.getPtr(company_id)) |dest_force| try dest_force.units.ensureUnusedCapacity(gs.allocator(), lift.ships);
    // Load-out dest stock capacity: already reserved inside prepareLoadOut.
    if (!has_supply) try gs.supply_policies.ensureUnusedCapacity(gs.allocator(), 1);
    if (!has_cash) try gs.policies.ensureUnusedCapacity(gs.allocator(), 1);

    // Pre-format every log line now (allocPrint into gs.allocator()); these
    // are the only remaining fallible allocations before the commit phase.
    var date_buf: [10]u8 = undefined;
    const date_text = gs.clock.date.text(&date_buf);

    var lift_line: ?[]const u8 = null;
    if (lift.ships > 0) {
        lift_line = try std.fmt.allocPrint(gs.allocator(), "{s} [lift] {d} of {d} hulls ride the outfit's own ships ({d} dropship{s}{s}) — charter {s}", .{ date_text, lift.carried, lift.needed, lift.ships, if (lift.ships == 1) @as([]const u8, "") else "s", if (lift.own_jumpship) @as([]const u8, ", own jumpship") else "", if (freight > 0) @as([]const u8, "reduced") else "waived" });
    }
    const deploy_line = try std.fmt.allocPrint(gs.allocator(), "{s} [deploy] defaults: resupply every {d} days on the field plan, {d} local operating funds, top-up policy {d}/{d} per month — `supplypolicy`/`policy` with 0 clear them", .{ date_text, tuning.field_supply.default_min_days, float, tuning.finance.field_policy_floor, tuning.finance.field_policy_cap });

    // Compute per-key counts after load-out: current stock + qty in lo.moves.
    var provisions_after = gs.stockCount(.{ .company = company_id }, "provisions");
    var lrm_after = gs.stockCount(.{ .company = company_id }, "ammo_lrm");
    var srm_after = gs.stockCount(.{ .company = company_id }, "ammo_srm");
    var ac5_after = gs.stockCount(.{ .company = company_id }, "ammo_ac5");
    for (lo.moves) |m| {
        if (std.mem.eql(u8, m.key, "provisions")) provisions_after += m.qty;
        if (std.mem.eql(u8, m.key, "ammo_lrm")) lrm_after += m.qty;
        if (std.mem.eql(u8, m.key, "ammo_srm")) srm_after += m.qty;
        if (std.mem.eql(u8, m.key, "ammo_ac5")) ac5_after += m.qty;
    }
    const loadout_line = try std.fmt.allocPrint(gs.allocator(), "{s} [loadout] trucks loaded: {d}t of {d}t — {d}t provisions, {d}t LRM, {d}t SRM, {d}t AC/5", .{ date_text, lo.dest_tons_after, sites.siteCapacityTons(gs, .{ .company = company_id }) orelse 0, provisions_after, lrm_after, srm_after, ac5_after });

    // ---- COMMIT: only *AssumeCapacity / catch unreachable / direct assignment ----

    // Remove the offer (in-place shrink, no allocation).
    _ = gs.contract_offers.orderedRemove(offer_index);

    // Advance in.
    gs.ledger.transactions.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .amount = signing,
        .category = .advance,
        .company = company_id,
        .contract = c.id,
        .note = "contract advance + signing bonus",
    });
    gs.funds += signing;

    // Commit lift: hull capacity reserved above; identical plan to planLiftQuery.
    _ = lift_mod.commitLift(gs, company_id) catch unreachable;

    // Charter out (if any).
    if (freight > 0) {
        gs.ledger.transactions.appendAssumeCapacity(.{
            .day = gs.clock.day_index,
            .amount = -freight,
            .category = .transport_charter,
            .company = company_id,
            .contract = c.id,
            .note = if (lift.covered_bp > 0) "outbound transit charter (own lift credited)" else "outbound transit charter",
        });
        gs.funds -= freight;
    }

    // Lift log entry.
    if (lift_line) |line| gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .delivery,
        .company = company_id,
        .contract = c.id,
        .text = line,
    });

    // Advance the operation id counter by the number of opening operations
    // instantiated in the prepare phase.  This is the commit-phase increment
    // deferred from instantiateOpening (rules 7, 11-13).
    gs.next_operation_id += @as(u32, @intCast(c.operations.items.len));
    // Advance the actor id counter by the number of actors attached in the
    // prepare phase. Deferred from instantiateActors (rules 7, 11-13).
    gs.next_actor_id += @as(u32, @intCast(c.actor_ids.items.len));
    // Advance the rival id counter by the number of rivals attached in the
    // prepare phase. Deferred from instantiateRivals (rules 7, 11-13).
    gs.next_rival_id += @as(u32, @intCast(c.rival_ids.items.len));
    // Advance the officer arc id counter by the number of arcs attached in the
    // prepare phase. Deferred from instantiateOfficers (rules 7, 11-13).
    gs.next_officer_arc_id += @as(u32, @intCast(c.officer_arc_ids.items.len));

    // Record the contract and clear the company's planet (underway).
    gs.contracts.putAssumeCapacity(c.id, c);
    if (gs.force(company_id)) |f| f.location_planet = null;

    // Load out from the home warehouse.
    field_supply.applyLoadOut(gs, lo);

    // Deployment defaults (inlined from the former deploymentDefaults):
    // a resupply policy, a cash policy, and an immediate float transfer
    // (eta 0) — no courier needed, handed over on the ramp.
    if (!has_supply) gs.supply_policies.appendAssumeCapacity(.{ .company = company_id, .min_days = tuning.field_supply.default_min_days, .tons = 0 });
    if (!has_cash) gs.policies.appendAssumeCapacity(.{ .entity = .{ .company = company_id }, .floor = tuning.finance.field_policy_floor, .monthly_cap = tuning.finance.field_policy_cap });
    if (do_float) treasury.transferFunds(gs, .outfit, .{ .company = company_id }, float, 0) catch unreachable;

    gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .finance,
        .company = company_id,
        .text = deploy_line,
    });
    gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .delivery,
        .company = company_id,
        .contract = c.id,
        .text = loadout_line,
    });
}

/// Every expected way an NPC hire is refused (`hireMercCompany`): a
/// structured "not hired" that consumes nothing (rules 13, 18).
pub const HireRefusal = error{
    UnknownForce,
    NotACompany,
    CompanyDissolved,
    CompanyDeployed,
    CompanyInTransit,
    UnknownConflict,
    NoPosition,
    TooLateToArrive,
    OppositeSide,
};

// A neutral employer (standing 0, not cooling) never passes on an NPC
// hire's position (`positionTerms`), so a hire draws its terms whole.
comptime {
    if (tuning.contract.standing_shun_depth < 1) @compileError("data/tables/tuning.zon: contract.standing_shun_depth must be positive");
}

/// Merc company force `company_force` takes the position `side` of conflict
/// `conflict_id` offers an NPC company today as a contract of the player's
/// type (docs/p5d-conflict-world-design.md §D "NPC hires are contracts",
/// decision P5; R11b-D1, R11b-D2, R11b-D4, H2, H3) and its id is returned
/// (rule 16). Validated with no draw by the player's acceptance rules: a
/// merc company's root company force (`requireCompany`,
/// `rivals.mercCompanyForce`; else `NotACompany`) of an undissolved company
/// (`CompanyDissolved`), free (`requireCompanyFree`), and a conflict
/// (`UnknownConflict`) whose side offers a position today
/// (`conflict.hireStationDay`: the strike day for the aggressor while it
/// prepares or is threatened and for the defender while it is threatened,
/// the conflict's `expires_day` for either side while it is open; else
/// `NoPosition`) that it can still take: today is not past its close day
/// (`contract_market.closeDay` of that station day and its own
/// `transitDaysFor`; none at all is `TooLateToArrive`) and its outfit holds
/// no position on the other side (`requireSlotOpen`, `OppositeSide`).
/// Prepared on a copy of `.politics`: the kind
/// (`contract_market.drawPositionKind` among the side's `sideKinds`), the
/// terms (`contract_market.positionTerms`) priced off its own outfit's
/// `companyOpsCost` with the market margin, a neutral rating, standing 0,
/// no cooling and no beachhead premium, the side's opposition and enemy
/// (`politics.positionOpposition`), the objective (`setObjective`) and the
/// money (`acceptanceMoney`). Committed
/// under the next `ContractId`: the contract in transit from where the
/// company stands, employer the side's faction and enemy the other side's,
/// posted by no board; the company off its world; its base HQ's funds moved
/// by the advance and signing bonus less the freight at the full rate, with
/// no ledger row and no line (R11b-D9); and the staged `.politics` stream.
/// A refusal, `OutOfMemory` or `CorruptSave` changes nothing. Composes
/// `prepareHire` and `commitHire`.
pub fn hireMercCompany(gs: *GameState, conflict_id: types.ConflictId, side: contract_mod.ConflictSide, company_force: types.ForceId) (HireRefusal || error{ OutOfMemory, CorruptSave })!types.ContractId {
    const prepared = try prepareHire(gs, conflict_id, side, company_force);
    return commitHire(gs, &prepared);
}

/// An NPC hire validated and drawn but not committed (`prepareHire`): the
/// contract under the next `ContractId`, the company force it moves, the
/// base HQ whose funds it moves and by how much, and the `.politics` stream
/// after its draws.
pub const PreparedHire = struct {
    contract: contract_mod.Contract,
    company_force: types.ForceId,
    base_hq: types.HqId,
    base_funds_delta: types.CBills,
    politics: std.Random.DefaultPrng,
};

/// `hireMercCompany`'s validation and preparation: every check, the draws on
/// a copy of `.politics`, and room for one more contract in
/// `gs.contracts`; nothing observable changes. The commit (`commitHire`)
/// cannot fail while no contract is added in between. Its refusals and
/// errors are `hireMercCompany`'s.
pub fn prepareHire(gs: *GameState, conflict_id: types.ConflictId, side: contract_mod.ConflictSide, company_force: types.ForceId) (HireRefusal || error{ OutOfMemory, CorruptSave })!PreparedHire {
    // ---- VALIDATE: no mutation, no draw ----
    const force = try requireCompany(gs, company_force);
    const company_id = switch (force.outfit) {
        .player => return error.NotACompany,
        .merc_company => |id| id,
    };
    if (rivals_m.mercCompanyForce(gs, company_id) != company_force) return error.NotACompany;
    const company = gs.merc_companies.get(company_id) orelse return error.CorruptSave;
    if (company.dissolved_day != 0) return error.CompanyDissolved;
    try requireCompanyFree(gs, company_force);
    const conflict = gs.conflicts.getPtr(conflict_id) orelse return error.UnknownConflict;
    const on_station_by = conflict_mod.hireStationDay(conflict, side, gs.clock.day_index) orelse return error.NoPosition;
    const employer = conflict_mod.sideFaction(conflict, side) orelse return error.CorruptSave;
    const opposition = try politics.positionOpposition(gs, conflict_id, side, gs.clock.day_index);
    const world = planet_mod.find(conflict.planet_key) orelse return error.CorruptSave;
    const from = planet_mod.find(sites.sitePlanetKey(gs, .{ .company = company_force }) orelse return error.CorruptSave) orelse return error.CorruptSave;
    const dist = planet_mod.distanceLy(from, world);
    const transit = transitDaysFor(gs, company_force, world.key, dist);
    const close = contract_market.closeDay(on_station_by, transit) orelse return error.TooLateToArrive;
    try requireSlotOpen(gs, .{ .close_day = close, .conflict_id = conflict_id, .side = side }, force.outfit);
    const kinds = try contract_market.sideKinds(conflict, side);
    if (kinds.len == 0) return error.CorruptSave;
    if (gs.next_contract_id == std.math.maxInt(u32)) return error.CorruptSave;
    const base_hq = try rivals_m.mercCompanyBase(gs, company_id);

    // ---- PREPARE: draws on a copy of `.politics`; no GameState mutation ----
    var rng = gs.rng;
    const kind = contract_market.drawPositionKind(&rng, .politics, kinds);
    var c = contract_market.positionTerms(&rng, .politics, .{
        .kind = kind,
        .employer_key = employer,
        .enemy_key = opposition.enemy_key,
        .world = world,
        .beachhead = false,
        .dist_ly = dist,
        .hq = .none,
        .base = contract_market.npcPayBase(gs, force.outfit),
        .rating_pay_bp = types.full_bp,
        .employer_cooling = false,
        .employer_standing = 0,
        .opposition = opposition.force,
        .conflict_id = conflict_id,
        .side = side,
        .on_station_by = on_station_by,
        .close_day = close,
        .id = @enumFromInt(gs.next_contract_id),
    }) orelse unreachable;
    c.status = .transit;
    c.assigned_company = company_force;
    c.transit_days = transit;
    c.arrive_day = gs.clock.day_index + transit;
    setObjective(gs, &c);
    const money = acceptanceMoney(&c);
    c.monthly_net = money.monthly_net;
    try gs.contracts.ensureUnusedCapacity(gs.allocator(), 1);
    return .{
        .contract = c,
        .company_force = company_force,
        .base_hq = base_hq.id,
        .base_funds_delta = money.signing - money.freight,
        .politics = rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
    };
}

/// Commit a hire `prepareHire` prepared on the campaign as it still stands
/// (no contract added since): the contract under its id, the next
/// `ContractId`, the company off its world, its base HQ's funds and the
/// staged `.politics` stream. Cannot fail. Returns the contract's id
/// (rule 16).
pub fn commitHire(gs: *GameState, prepared: *const PreparedHire) types.ContractId {
    std.debug.assert(@intFromEnum(prepared.contract.id) == gs.next_contract_id);
    gs.contracts.putAssumeCapacity(prepared.contract.id, prepared.contract);
    gs.next_contract_id += 1;
    gs.force(prepared.company_force).?.location_planet = null;
    gs.hqs.getPtr(prepared.base_hq).?.funds += prepared.base_funds_delta;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = prepared.politics;
    return prepared.contract.id;
}

test "an offer carries its backer's opposition, and acceptance sizes the pool from it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1205 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try contract_market.worldForTest(&gs);
    // Decision F4: an aggressor's position faces the defender's garrison,
    // a defender's the strike force, and a standing need's no named threat.
    var combat: ?contract_mod.Contract = null;
    var standing = false;
    for (gs.contract_offers.items) |o| {
        const backer = gs.conflicts.get(o.conflict_id).?;
        if (conflict_mod.opposition(&backer, o.side)) |force| {
            try std.testing.expect(o.hasOpfor());
            try std.testing.expectEqual(force.lances, o.enemy_lances);
            try std.testing.expectEqual(force.quality, o.enemy_quality);
            try std.testing.expectEqual(force.lance_bv, o.enemy_lance_bv);
            try std.testing.expectEqual(force.lance_tons, o.enemy_lance_tons);
            combat = combat orelse o;
        } else {
            try std.testing.expect(!o.hasOpfor());
            try std.testing.expectEqual(@as(u8, 0), o.enemy_lances);
            standing = true;
        }
    }
    try std.testing.expect(standing);
    var c = combat.?;
    c.assigned_company = co;
    onAccept(&gs, &c);
    try std.testing.expectEqual(@import("../domain/opfor.zig").poolBv(c.opforBv(), c.terms.length_months), c.enemy_pool_bv);
}

test "accepting a contract leaves state whole when an allocation fails" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 8301 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try contract_market.worldForTest(&gs);
    try std.testing.expect(gs.contract_offers.items.len > 0);

    // Find an eligible offer so validation passes and the first prepare
    // allocation is the one that fails — not an early refusal.
    var idx: usize = 0;
    var found = false;
    for (gs.contract_offers.items, 0..) |*offer, i| {
        if (contract_market.offerEligible(&gs, offer, co)) {
            idx = i;
            found = true;
            break;
        }
    }
    try std.testing.expect(found);

    const before = digest.stateHash(&gs);

    // Block every further main-arena allocation to force OOM in the
    // prepare phase, before any GameState mutation (rules 11–13, 69).
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, acceptContract(&gs, gs.contract_offers.items[idx].id, co));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

/// A founded campaign with companies Alpha and Bravo and an offensive
/// conflict on a world its seat HQ sees, the day after it opened, with
/// positions posted on both its sides.
fn bothSidesForTest(gs: *GameState) !struct { alpha: types.ForceId, bravo: types.ForceId, conflict: types.ConflictId, aggressor: types.ContractId, defender: types.ContractId } {
    _ = try founding.createCommander(gs, "T", .LC, .quartermaster);
    const alpha = try @import("starter_company.zig").generateInto(gs, "Alpha");
    const bravo = try @import("starter_company.zig").generateInto(gs, "Bravo");
    const id = try contract_market.worldForTest(gs);
    gs.clock.day_index += 1;
    gs.clock.date.day += 1;
    try contract_market.refresh(gs);
    var aggressor: ?types.ContractId = null;
    var defender: ?types.ContractId = null;
    for (gs.contract_offers.items) |o| if (o.conflict_id == id) switch (o.side) {
        .aggressor => aggressor = aggressor orelse o.id,
        .defender => defender = defender orelse o.id,
    };
    return .{ .alpha = alpha, .bravo = bravo, .conflict = id, .aggressor = aggressor.?, .defender = defender.? };
}

test "a position is taken on its close day and refused the day after with nothing changed" {
    // docs/p5d-conflict-world-design.md §A "Arriving late"; rule 13.
    const digest = @import("digest.zig");
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74011 });
    defer gs.deinit();
    const w = try bothSidesForTest(&gs);
    const close = for (gs.contract_offers.items) |o| {
        if (o.id == w.aggressor) break o.close_day.?;
    } else unreachable;
    var on_close = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&on_close);
    on_close.clock.day_index = close;
    const taken = try commands.execute(&on_close, .{ .accept_contract = .{ .offer = w.aggressor, .company = w.alpha } });
    try std.testing.expectEqual(w.aggressor, taken.contract);
    try std.testing.expectEqual(@as(?u32, close), on_close.contracts.get(w.aggressor).?.close_day);
    gs.clock.day_index = close + 1;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.TooLateToArrive, commands.execute(&gs, .{ .accept_contract = .{ .offer = w.aggressor, .company = w.alpha } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "holding one side of a conflict refuses the other side's positions with nothing changed, either way round, and leaves other conflicts open" {
    // docs/p5d-conflict-world-design.md §A "Both sides"; decision D16; rule 13.
    const digest = @import("digest.zig");
    for ([_]bool{ true, false }) |aggressor_first| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 74012 });
        defer gs.deinit();
        const w = try bothSidesForTest(&gs);
        const first = if (aggressor_first) w.aggressor else w.defender;
        const second = if (aggressor_first) w.defender else w.aggressor;
        _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = first, .company = w.alpha } });
        const before = digest.stateHash(&gs);
        try std.testing.expectError(commands.Error.OppositeSide, commands.execute(&gs, .{ .accept_contract = .{ .offer = second, .company = w.bravo } }));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        // Another conflict's position is open to the same outfit.
        const other = for (gs.contract_offers.items) |o| {
            if (o.conflict_id != w.conflict and contract_market.offerEligible(&gs, &o, w.bravo)) break o.id;
        } else unreachable;
        _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = other, .company = w.bravo } });
        // Once the held side's contract is over, the other side opens.
        gs.contracts.getPtr(first).?.status = .completed;
        try requireOpenPosition(&gs, for (gs.contract_offers.items) |*o| {
            if (o.id == second) break o;
        } else unreachable, .player);
    }
}

test "another outfit holding one side of a conflict leaves the player's acceptance of the other side open" {
    // docs/p5d-conflict-world-design.md §A "Both sides" is per outfit
    // (decision D16; ARCHITECTURE.md §5 "Ownership"); rule 13.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74014 });
    defer gs.deinit();
    const w = try bothSidesForTest(&gs);
    // A merc company's root company force holds the aggressor position, in
    // memory under the next contract id.
    const company: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), company, .{ .id = company, .faction_key = "DC", .band_key = "band_1_2" });
    const root = try gs.createForce("Npc Company", .company, .none);
    gs.force(root).?.outfit = .{ .merc_company = company };
    const npc_force = rivals_m.mercCompanyForce(&gs, company).?;
    try std.testing.expectEqual(root, npc_force);
    var held = for (gs.contract_offers.items) |o| {
        if (o.id == w.aggressor) break o;
    } else unreachable;
    held.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    held.status = .active;
    held.start_day = gs.clock.day_index;
    held.assigned_company = npc_force;
    try gs.contracts.put(gs.allocator(), held.id, held);
    try std.testing.expectEqual(types.Outfit{ .merc_company = company }, gs.contractOutfit(gs.contracts.getPtr(held.id).?));
    const defender = for (gs.contract_offers.items) |*o| {
        if (o.id == w.defender) break o;
    } else unreachable;
    // The merc company's own outfit is barred from the other side; the
    // player's is not.
    try std.testing.expectError(error.OppositeSide, requireOpenPosition(&gs, defender, .{ .merc_company = company }));
    try requireOpenPosition(&gs, defender, .player);
    const taken = try commands.execute(&gs, .{ .accept_contract = .{ .offer = w.defender, .company = w.alpha } });
    try std.testing.expectEqual(w.defender, taken.contract);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(held.id).?.status);
    // The player's own defender-side hold still refuses the aggressor side,
    // consuming nothing.
    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.OppositeSide, commands.execute(&gs, .{ .accept_contract = .{ .offer = w.aggressor, .company = w.bravo } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "accepting a position changes nothing when any allocation fails" {
    // Rules 12, 69: every acceptance allocation is prepared before the
    // first mutation.
    const digest = @import("digest.zig");
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74013 });
    defer gs.deinit();
    const w = try bothSidesForTest(&gs);
    const before = digest.stateHash(&gs);
    var failures: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var copy = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&copy);
        var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
        const backing = copy.arena.child_allocator;
        copy.arena.child_allocator = failing.allocator();
        defer copy.arena.child_allocator = backing;
        if (acceptContract(&copy, w.defender, w.alpha)) |_| {
            try std.testing.expectEqual(contract_mod.ConflictSide.defender, copy.contracts.get(w.defender).?.side);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&copy));
            failures += 1;
        }
    }
    try std.testing.expect(failures > 0);
}

test "a garrison accepted while its need's threat is open takes the threat's opposition, its first enemy-side rival naming the threat's company on station, and accepting it changes nothing when any allocation fails" {
    // docs/p5d-conflict-world-design.md §D "Rival overlay"; decisions Q5,
    // Q10, K1; rules 12, 69.
    const digest = @import("digest.zig");
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93401 });
    defer gs.deinit();
    const t = try politics.threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const o = conflict_mod.offense(&child).?;
    gs.clock.day_index = o.strike_day;
    gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
    try politics.advanceWorld(&gs);
    const company = gs.merc_companies.keys()[0];
    const hire = try merc_contracts.onStationForTest(&gs, company, t.child, .aggressor);
    // The hire faces its side's opposition, as a hire does.
    const opposition = try politics.positionOpposition(&gs, t.child, .aggressor, gs.clock.day_index);
    gs.contracts.getPtr(hire).?.setOpposition(opposition.enemy_key, opposition.force);
    // A garrison position on the same need, posted before the threat struck.
    const bravo = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    const need = gs.conflicts.get(t.need).?;
    const offer_id: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contract_offers.append(gs.allocator(), .{ .id = offer_id, .kind = .garrison_duty, .employer_key = need.defender.faction_key, .enemy_key = "PER", .planet_key = need.planet_key, .terms = .{ .length_months = 12, .base_pay_month = 100_000 }, .offer_hq = gs.seat(), .conflict_id = t.need, .side = .defender });
    const before = digest.stateHash(&gs);
    var failures: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var copy = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&copy);
        var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
        const backing = copy.arena.child_allocator;
        copy.arena.child_allocator = failing.allocator();
        defer copy.arena.child_allocator = backing;
        if (acceptContract(&copy, offer_id, bravo)) |_| {
            const c = copy.contracts.get(offer_id).?;
            try std.testing.expectEqualStrings(o.aggressor.faction_key, c.enemy_key);
            try std.testing.expectEqual(o.strike_force.lances, c.enemy_lances);
            try std.testing.expectEqual(o.strike_force.quality, c.enemy_quality);
            try std.testing.expectEqual(o.strike_force.lance_bv, c.enemy_lance_bv);
            try std.testing.expectEqual(o.strike_force.lance_tons, c.enemy_lance_tons);
            try std.testing.expect(!c.facesNoThreat());
            const first_enemy = for (c.rival_ids.items) |id| {
                const rv = copy.rival(id).?;
                if (rv.side == .enemy) break rv;
            } else return error.TestNoEnemyRival;
            try std.testing.expectEqual(company, first_enemy.merc_company_id);
            try politics.validate(&copy);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&copy));
            failures += 1;
        }
    }
    try std.testing.expect(failures > 0);
}

test "idle companies stay where they worked; recall brings them home; redeploy from the field" {
    const posture = @import("posture.zig");
    const tick = @import("tick.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 83 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .CC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;

    // Take the shortest offer, run it out.
    var best: usize = 0;
    for (gs.contract_offers.items, 0..) |o, i| {
        if (o.terms.length_months < gs.contract_offers.items[best].terms.length_months) best = i;
    }
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[best].id, .company = co } });
    const c = gs.contracts.values()[0];
    try std.testing.expect(c.committed_bv > 0);
    try tick.advanceReading(&gs, c.transit_days + @as(u32, c.terms.length_months) * 30 + 5);
    const done = gs.contracts.values()[0];
    try std.testing.expect(done.status == .completed or done.status == .breached or done.status == .failed);

    // The company is still out there, eating from its trucks, until told.
    try std.testing.expect(!posture.isCompanyHome(&gs, co));
    try std.testing.expectEqualStrings(done.planet_key, gs.force(co).?.location_planet.?);

    // Redeploy straight from the field if there's work (transit from
    // where it stands), else recall it.
    if (gs.contract_offers.items.len > 0) {
        _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[0].id, .company = co } });
        try std.testing.expect(gs.deploymentContract(co) != null);
        const rep = gs.reputation;
        _ = try commands.execute(&gs, .{ .recall_company = co }); // aborted underway or breached on station
        try std.testing.expect(gs.reputation <= rep);
    } else {
        _ = try commands.execute(&gs, .{ .recall_company = co }); // idle: heads home, no penalty
    }
    // Either way the company is now travelling and can't be recalled twice.
    try std.testing.expectError(commands.Error.CompanyInTransit, commands.execute(&gs, .{ .recall_company = co }));
    while (!posture.isCompanyHome(&gs, co)) _ = try commands.execute(&gs, .{ .advance_days = 5 });
}

test "effectivenessPct: null when nothing committed; exact ratio otherwise" {
    // committed_bv <= 0 → null.
    try std.testing.expectEqual(@as(?i64, null), effectivenessPct(500, 0));
    try std.testing.expectEqual(@as(?i64, null), effectivenessPct(500, -1));
    // fieldable == committed → 100%.
    try std.testing.expectEqual(@as(?i64, 100), effectivenessPct(1000, 1000));
    // fieldable == half → 50%.
    try std.testing.expectEqual(@as(?i64, 50), effectivenessPct(500, 1000));
    // fieldable exceeds committed → > 100%.
    try std.testing.expectEqual(@as(?i64, 150), effectivenessPct(1500, 1000));
    // Division truncates toward zero.
    try std.testing.expectEqual(@as(?i64, 66), effectivenessPct(666, 1000));
}

test "combatEffective: false when nothing committed; threshold at effective_min_pct" {
    const min_pct = tuning.contract.effective_min_pct;
    // Nothing committed: always false.
    try std.testing.expect(!combatEffective(1000, 0));
    try std.testing.expect(!combatEffective(1000, -1));
    // Exactly at min: effective.
    try std.testing.expect(combatEffective(min_pct, 100));
    // One below min: ineffective.
    try std.testing.expect(!combatEffective(min_pct - 1, 100));
    // Well above: effective.
    try std.testing.expect(combatEffective(100, 100));
}

test "acceptContract: arc contract attaches actors (len > 0) and advances next_actor_id; non-arc attaches none (P4i)" {
    const starter_company = @import("starter_company.zig");
    // Arc contract (garrison_duty): actors are attached and next_actor_id advances.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 14141 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try starter_company.generateInto(&gs, "Alpha");
        _ = try contract_market.worldForTest(&gs);
        var arc_idx: ?usize = null;
        for (0..gs.contract_offers.items.len) |i| {
            const o = &gs.contract_offers.items[i];
            if (operations.selectArcKeyFor(o.kind) != null and
                contract_market.offerEligible(&gs, o, co))
            {
                arc_idx = i;
                break;
            }
        }
        try std.testing.expect(arc_idx != null); // seed must generate a garrison offer
        const id_before = gs.next_actor_id;
        const offer_id = gs.contract_offers.items[arc_idx.?].id;
        try acceptContract(&gs, offer_id, co);
        const c = gs.contracts.getPtr(offer_id).?;
        try std.testing.expect(c.actor_ids.items.len > 0);
        try std.testing.expect(gs.actors.count() > 0);
        try std.testing.expect(gs.next_actor_id > id_before);
    }
    // Non-arc contract (raid kind): no actors attached.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 14142 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try starter_company.generateInto(&gs, "Alpha");
        _ = try contract_market.worldForTest(&gs);
        var noarc_idx: ?usize = null;
        for (0..gs.contract_offers.items.len) |i| {
            const o = &gs.contract_offers.items[i];
            if (operations.selectArcKeyFor(o.kind) == null and
                contract_market.offerEligible(&gs, o, co))
            {
                noarc_idx = i;
                break;
            }
        }
        try std.testing.expect(noarc_idx != null); // seed must generate a raid offer
        const offer_id = gs.contract_offers.items[noarc_idx.?].id;
        try acceptContract(&gs, offer_id, co);
        try std.testing.expectEqual(@as(usize, 0), gs.actors.count());
    }
}

// ---- an NPC hire through the player's acceptance (docs/p5d-conflict-world-design.md R11b) ----

test "a merc company at home and a player company idle on the same world take one conflict's aggressor position with the same transit and arrival day, today plus the days between the worlds" {
    // docs/p5d-conflict-world-design.md §A "NPC company location and
    // travel"; decision P5: one travel rule.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87101 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const offer = for (gs.contract_offers.items) |o| {
        if (o.conflict_id == id and o.side == .aggressor and contract_market.offerEligible(&gs, &o, alpha)) break o.id;
    } else return error.TestUnexpectedResult;
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const world = try rivals_m.mercCompanyBaseWorld(&gs, first);
    const target = planet_mod.find(gs.conflicts.get(id).?.planet_key).?;
    try std.testing.expect(world != target);
    // The player's company idles afield on the merc company's base world.
    gs.force(alpha).?.location_planet = world.key;
    const taken = (try commands.execute(&gs, .{ .accept_contract = .{ .offer = offer, .company = alpha } })).contract;
    const hired = try hireMercCompany(&gs, id, .aggressor, rivals_m.mercCompanyForce(&gs, first).?);
    const player = gs.contracts.get(taken).?;
    const npc = gs.contracts.get(hired).?;
    const days = logistics.daysBetween(world, target);
    try std.testing.expectEqual(days, player.transit_days);
    try std.testing.expectEqual(days, npc.transit_days);
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index + days), player.arrive_day);
    try std.testing.expectEqual(player.arrive_day, npc.arrive_day);
}

test "a merc company takes its position on its close day and is refused TooLateToArrive the day after or when no day reaches it, each refusal changing nothing" {
    // docs/p5d-conflict-world-design.md §A "Arriving late"; rule 13.
    const campaign_backup = @import("campaign_backup.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87102 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    try std.testing.expectEqual(@as(u32, 0), gs.clock.day_index);
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const transit = logistics.daysBetween(try rivals_m.mercCompanyBaseWorld(&gs, first), planet_mod.find(gs.conflicts.get(id).?.planet_key).?);
    const grace = tuning.market.position_close_grace_days;
    // Its close day today: the strike its transit and the grace away.
    merc_contracts.strikeInForTest(&gs, id, transit + grace);
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index), contract_market.closeDay(gs.conflicts.get(id).?.strike_day.?, transit));
    {
        var on_close = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&on_close);
        const cid = try hireMercCompany(&on_close, id, .aggressor, root);
        try std.testing.expectEqual(@as(?u32, on_close.clock.day_index), on_close.contracts.get(cid).?.close_day);
    }
    {
        var day_after = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&day_after);
        day_after.clock.advance();
        const before = digest.stateHash(&day_after);
        try std.testing.expectError(error.TooLateToArrive, hireMercCompany(&day_after, id, .aggressor, root));
        try std.testing.expectEqual(before, digest.stateHash(&day_after));
    }
    {
        // A day short: no day from day 0 reaches it.
        var unreachable_position = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&unreachable_position);
        merc_contracts.strikeInForTest(&unreachable_position, id, transit + grace - 1);
        try std.testing.expectEqual(@as(?u32, null), contract_market.closeDay(unreachable_position.conflicts.get(id).?.strike_day.?, transit));
        const before = digest.stateHash(&unreachable_position);
        try std.testing.expectError(error.TooLateToArrive, hireMercCompany(&unreachable_position, id, .aggressor, root));
        try std.testing.expectEqual(before, digest.stateHash(&unreachable_position));
    }
}

test "the NPC entry refuses a lance, a player company, a deployed, returning or dissolved company and its own outfit's other side, each changing nothing, and another outfit's other side refuses nothing" {
    // docs/p5d-conflict-world-design.md §A "Both sides" per outfit (decision
    // D16), §D; decision R11b-D4; rule 13.
    const campaign_backup = @import("campaign_backup.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87103 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const c = gs.conflicts.get(id).?;
    const Case = enum { lance, player_company, deployed, returning, dissolved, own_other_side };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        var force = root;
        const expected: HireRefusal = switch (case) {
            .lance => blk: {
                force = g.force(root).?.children.items[0];
                break :blk error.NotACompany;
            },
            .player_company => blk: {
                force = alpha;
                break :blk error.NotACompany;
            },
            .deployed => blk: {
                _ = try hireMercCompany(&g, id, .aggressor, root);
                break :blk error.CompanyDeployed;
            },
            .returning => blk: {
                g.force(root).?.return_eta_day = g.clock.day_index + 5;
                break :blk error.CompanyInTransit;
            },
            .dissolved => blk: {
                g.merc_companies.getPtr(first).?.dissolved_day = g.clock.day_index + 1;
                break :blk error.CompanyDissolved;
            },
            .own_other_side => blk: {
                // Its own outfit holds the defender position, accepted.
                const held: types.ContractId = @enumFromInt(g.next_contract_id);
                g.next_contract_id += 1;
                try g.contracts.put(g.allocator(), held, .{ .id = held, .kind = .garrison_duty, .employer_key = c.defender.faction_key, .enemy_key = c.aggressor.?.faction_key, .planet_key = c.planet_key, .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .accepted, .assigned_company = root, .conflict_id = id, .side = .defender });
                break :blk error.OppositeSide;
            },
        };
        const before = digest.stateHash(&g);
        try std.testing.expectError(expected, hireMercCompany(&g, id, .aggressor, force));
        try std.testing.expectEqual(before, digest.stateHash(&g));
    }
    // The player's company holds the defender position: the merc company is
    // hired on the aggressor side all the same.
    const held: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), held, .{ .id = held, .kind = .garrison_duty, .employer_key = c.defender.faction_key, .enemy_key = c.aggressor.?.faction_key, .planet_key = c.planet_key, .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = alpha, .conflict_id = id, .side = .defender });
    const cid = try hireMercCompany(&gs, id, .aggressor, root);
    try std.testing.expectEqual(contract_mod.ConflictSide.aggressor, gs.contracts.get(cid).?.side);
}

test "an NPC hire draws its kind among the aggressor's and the player's terms on .politics with neutral relations, priced off its own outfit's operating cost and not the difficulty, and leaves .market alone" {
    // docs/p5d-conflict-world-design.md §D "The draw is on .politics";
    // decisions R11b-D1, R11b-D2; rule 71's asymmetric twins.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87104 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const outfit: types.Outfit = .{ .merc_company = first };
    const conflict = gs.conflicts.get(id).?;
    const kinds = try contract_market.sideKinds(&conflict, .aggressor);
    const world = planet_mod.find(conflict.planet_key).?;
    const from = try rivals_m.mercCompanyBaseWorld(&gs, first);
    // The position drawn apart on a copy of the stream.
    var rng = gs.rng;
    const kind = contract_market.drawPositionKind(&rng, .politics, kinds);
    const want = contract_market.positionTerms(&rng, .politics, .{
        .kind = kind,
        .employer_key = conflict.aggressor.?.faction_key,
        .enemy_key = conflict.defender.faction_key,
        .world = world,
        .beachhead = false,
        .dist_ly = planet_mod.distanceLy(from, world),
        .hq = .none,
        .base = types.applyBp(contract_market.companyOpsCost(&gs, outfit), contract_market.market_margin_bp),
        .rating_pay_bp = types.full_bp,
        .employer_cooling = false,
        .employer_standing = 0,
        .opposition = conflict_mod.opposition(&conflict, .aggressor),
        .conflict_id = id,
        .side = .aggressor,
        .on_station_by = conflict.strike_day,
        .close_day = null,
        .id = .none,
    }).?;
    const market = gs.rng.encode(.market);
    var unhired = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&unhired);
    const cid = try hireMercCompany(&gs, id, .aggressor, root);
    const c = gs.contracts.get(cid).?;
    try std.testing.expect(std.mem.indexOfScalar(contract_mod.ContractKind, kinds, c.kind) != null);
    try std.testing.expectEqual(want.kind, c.kind);
    try std.testing.expectEqualDeep(want.terms, c.terms);
    try std.testing.expectEqualStrings(conflict.aggressor.?.faction_key, c.employer_key);
    try std.testing.expectEqualStrings(conflict.defender.faction_key, c.enemy_key);
    const opposition = conflict_mod.opposition(&conflict, .aggressor).?;
    try std.testing.expectEqual(opposition.lances, c.enemy_lances);
    try std.testing.expectEqual(opposition.quality, c.enemy_quality);
    try std.testing.expectEqual(opposition.lance_bv, c.enemy_lance_bv);
    try std.testing.expectEqual(types.HqId.none, c.offer_hq);
    try std.testing.expect(!c.beachhead);
    try std.testing.expectEqualSlices(u8, &rng.encode(.politics), &gs.rng.encode(.politics));
    try std.testing.expectEqualSlices(u8, &market, &gs.rng.encode(.market));
    // The difficulty moves the player's board base, never the hire's pay.
    var harder = try campaign_backup.take(&unhired);
    defer campaign_backup.discard(&harder);
    harder.difficulty = if (unhired.difficulty == .elite) .green else .elite;
    try std.testing.expect(unhired.diff().contract_pay_bp != harder.diff().contract_pay_bp);
    const pay_hard = try hireMercCompany(&harder, id, .aggressor, root);
    try std.testing.expectEqualDeep(c.terms, harder.contracts.get(pay_hard).?.terms);
    // A bigger payroll costs the company more to field, and the employer
    // pays more for it.
    var richer = try campaign_backup.take(&unhired);
    defer campaign_backup.discard(&richer);
    const hand = try richer.hirePerson("Extra", "Hand", .mekwarrior);
    richer.person(hand).?.outfit = outfit;
    richer.person(hand).?.assigned_force = root;
    try std.testing.expect(contract_market.companyOpsCost(&richer, outfit) > contract_market.companyOpsCost(&unhired, outfit));
    const pay_rich = try hireMercCompany(&richer, id, .aggressor, root);
    try std.testing.expect(richer.contracts.get(pay_rich).?.terms.base_pay_month > c.terms.base_pay_month);
}

test "an NPC hire moves its base HQ's funds by the advance and signing bonus less the freight at the full rate, with no ledger row or line and the player's funds untouched" {
    // Decisions R11b-D4, R11b-D9.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87105 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const base_funds = try rivals_m.mercCompanyFunds(&gs, first);
    const funds = gs.funds;
    const ledger = gs.ledger.transactions.items.len;
    const log = gs.event_log.items.len;
    const cid = try hireMercCompany(&gs, id, .aggressor, rivals_m.mercCompanyForce(&gs, first).?);
    const c = gs.contracts.get(cid).?;
    try std.testing.expectEqual(planet_mod.distanceLy(try rivals_m.mercCompanyBaseWorld(&gs, first), planet_mod.find(c.planet_key).?), c.dist_ly);
    const freight = types.applyPct(@as(types.CBills, c.dist_ly) * tuning.logistics.freight_per_ly, 100 - @as(i64, c.terms.transport_pct));
    try std.testing.expectEqual(base_funds + c.terms.advanceAmount() + c.terms.signing_bonus - freight, try rivals_m.mercCompanyFunds(&gs, first));
    try std.testing.expectEqual(types.applyPct(c.terms.base_pay_month, 100 - @as(i64, c.terms.advance_pct)), c.monthly_net);
    try std.testing.expectEqual(funds, gs.funds);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(log, gs.event_log.items.len);
}

test "a defender hire while the conflict is threatened takes the defender's position for the strike, its faction the employer, the aggressor's the enemy and the strike force the opposition, a defender kind drawn on .politics, closing by the travel rule, and leaves .market alone; an escalation while open wants either side's company by the resolution" {
    // docs/p5d-conflict-world-design.md §D; decisions D13, D14, H2, H3;
    // R11b-D2, R11b-D4.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87107 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    merc_contracts.threatenForTest(&gs, id);
    const first = merc_contracts.firstSideCandidateForTest(&gs, id, .defender).?;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const outfit: types.Outfit = .{ .merc_company = first };
    const conflict = gs.conflicts.get(id).?;
    const kinds = try contract_market.sideKinds(&conflict, .defender);
    try std.testing.expectEqualSlices(contract_mod.ContractKind, &@import("../domain/political_event.zig").defender_kinds, kinds);
    const world = planet_mod.find(conflict.planet_key).?;
    const from = try rivals_m.mercCompanyBaseWorld(&gs, first);
    const dist = planet_mod.distanceLy(from, world);
    const transit = transitDaysFor(&gs, root, world.key, dist);
    var rng = gs.rng;
    const kind = contract_market.drawPositionKind(&rng, .politics, kinds);
    const want = contract_market.positionTerms(&rng, .politics, .{
        .kind = kind,
        .employer_key = conflict.defender.faction_key,
        .enemy_key = conflict.aggressor.?.faction_key,
        .world = world,
        .beachhead = false,
        .dist_ly = dist,
        .hq = .none,
        .base = types.applyBp(contract_market.companyOpsCost(&gs, outfit), contract_market.market_margin_bp),
        .rating_pay_bp = types.full_bp,
        .employer_cooling = false,
        .employer_standing = 0,
        .opposition = conflict_mod.opposition(&conflict, .defender),
        .conflict_id = id,
        .side = .defender,
        .on_station_by = conflict.strike_day,
        .close_day = null,
        .id = .none,
    }).?;
    const market = gs.rng.encode(.market);
    const base_funds = try rivals_m.mercCompanyFunds(&gs, first);
    const funds = gs.funds;
    const ledger = gs.ledger.transactions.items.len;
    var unhired = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&unhired);
    const cid = try hireMercCompany(&gs, id, .defender, root);
    const c = gs.contracts.get(cid).?;
    try std.testing.expectEqual(contract_mod.ConflictSide.defender, c.side);
    try std.testing.expectEqualStrings(conflict.defender.faction_key, c.employer_key);
    try std.testing.expectEqualStrings(conflict.aggressor.?.faction_key, c.enemy_key);
    try std.testing.expect(std.mem.indexOfScalar(contract_mod.ContractKind, kinds, c.kind) != null);
    try std.testing.expectEqual(want.kind, c.kind);
    try std.testing.expectEqualDeep(want.terms, c.terms);
    const strike_force = conflict.strike_force.?;
    try std.testing.expectEqual(strike_force.lances, c.enemy_lances);
    try std.testing.expectEqual(strike_force.quality, c.enemy_quality);
    try std.testing.expectEqual(strike_force.lance_bv, c.enemy_lance_bv);
    try std.testing.expectEqual(conflict.strike_day, c.on_station_by);
    try std.testing.expectEqual(contract_market.closeDay(conflict.strike_day.?, transit), c.close_day);
    try std.testing.expectEqual(contract_mod.ContractStatus.transit, c.status);
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index + transit), c.arrive_day);
    try std.testing.expectEqualSlices(u8, &rng.encode(.politics), &gs.rng.encode(.politics));
    try std.testing.expectEqualSlices(u8, &market, &gs.rng.encode(.market));
    // The money moves as an aggressor hire's does (R11b-D4), quietly.
    const freight = types.applyPct(@as(types.CBills, c.dist_ly) * tuning.logistics.freight_per_ly, 100 - @as(i64, c.terms.transport_pct));
    try std.testing.expectEqual(base_funds + c.terms.advanceAmount() + c.terms.signing_bonus - freight, try rivals_m.mercCompanyFunds(&gs, first));
    try std.testing.expectEqual(funds, gs.funds);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);

    // Once open, either side's position wants its company by the
    // resolution, closing by the same travel rule.
    for ([_]contract_mod.ConflictSide{ .aggressor, .defender }) |side| {
        errdefer std.debug.print("side {s}\n", .{@tagName(side)});
        var open = try campaign_backup.take(&unhired);
        defer campaign_backup.discard(&open);
        merc_contracts.openForTest(&open, id, 365);
        const company = merc_contracts.firstSideCandidateForTest(&open, id, side).?;
        const force = rivals_m.mercCompanyForce(&open, company).?;
        const expires = open.conflicts.get(id).?.expires_day.?;
        const esc_id = try hireMercCompany(&open, id, side, force);
        const esc = open.contracts.get(esc_id).?;
        try std.testing.expectEqual(side, esc.side);
        try std.testing.expectEqual(@as(?u32, expires), esc.on_station_by);
        try std.testing.expectEqual(contract_market.closeDay(expires, esc.transit_days), esc.close_day);
        try std.testing.expectEqualStrings(conflict_mod.sideFaction(&conflict, side).?, esc.employer_key);
        try std.testing.expectEqualStrings(conflict_mod.sideFaction(&conflict, side.other()).?, esc.enemy_key);
    }
}

test "the NPC entry refuses the defender before discovery, either side of a standing need or a resolved conflict, and a company that cannot arrive by its station day, each changing nothing, its contract id and .politics included" {
    // Decisions H2, H3; rule 13.
    const campaign_backup = @import("campaign_backup.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87108 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    const standing = for (gs.conflicts.values()) |*k| {
        if (k.family == .standing) break k.id;
    } else return error.TestUnexpectedResult;
    const first = merc_contracts.firstSideCandidateForTest(&gs, id, .aggressor).?;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const Case = struct { name: []const u8, conflict: types.ConflictId, side: contract_mod.ConflictSide, expected: HireRefusal };
    const cases = [_]Case{
        .{ .name = "defender before discovery", .conflict = id, .side = .defender, .expected = error.NoPosition },
        .{ .name = "standing aggressor", .conflict = standing, .side = .aggressor, .expected = error.NoPosition },
        .{ .name = "standing defender", .conflict = standing, .side = .defender, .expected = error.NoPosition },
        .{ .name = "resolved aggressor", .conflict = id, .side = .aggressor, .expected = error.NoPosition },
        .{ .name = "resolved defender", .conflict = id, .side = .defender, .expected = error.NoPosition },
        .{ .name = "late defender", .conflict = id, .side = .defender, .expected = error.TooLateToArrive },
        .{ .name = "late escalation", .conflict = id, .side = .defender, .expected = error.TooLateToArrive },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        switch (i) {
            3, 4 => g.conflicts.getPtr(id).?.outcome = .defender_held,
            5 => {
                merc_contracts.threatenForTest(&g, id);
                merc_contracts.strikeInForTest(&g, id, 2);
            },
            6 => merc_contracts.openForTest(&g, id, 2),
            else => {},
        }
        const before = digest.stateHash(&g);
        const next_id = g.next_contract_id;
        const stream = g.rng.encode(.politics);
        try std.testing.expectError(case.expected, hireMercCompany(&g, case.conflict, case.side, root));
        try std.testing.expectEqual(before, digest.stateHash(&g));
        try std.testing.expectEqual(next_id, g.next_contract_id);
        try std.testing.expectEqualSlices(u8, &stream, &g.rng.encode(.politics));
    }
}

test "an NPC hire changes nothing, its contract id and .politics included, when any allocation fails" {
    // Rules 12, 69: the hire's one fallible step, the contract map's room,
    // is prepared before its first mutation (the contract's insertion), for
    // a recruitment, a defence and an escalation alike.
    for ([_]conflict_mod.HireKind{ .recruitment, .defence, .escalation }) |kind| {
        errdefer std.debug.print("hire {s}\n", .{@tagName(kind)});
        try expectHireAtomicForTest(kind);
    }
}

/// `hireMercCompany` of a `kind` hire against a full contract map at every
/// allocation failure, until it succeeds under the next id. Tests only.
fn expectHireAtomicForTest(kind: conflict_mod.HireKind) !void {
    const digest = @import("digest.zig");
    const side: contract_mod.ConflictSide = if (kind == .recruitment) .aggressor else .defender;
    var failures: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = 87106 });
        const id = try merc_contracts.conflictForTest(&gs);
        switch (kind) {
            .recruitment => {},
            .defence => merc_contracts.threatenForTest(&gs, id),
            .escalation => merc_contracts.openForTest(&gs, id, 365),
        }
        const root = rivals_m.mercCompanyForce(&gs, merc_contracts.firstSideCandidateForTest(&gs, id, side).?).?;
        // The contract map full, so the hire's reservation must allocate.
        while (gs.contracts.count() < gs.contracts.capacity()) {
            const filler: types.ContractId = @enumFromInt(gs.next_contract_id);
            gs.next_contract_id += 1;
            gs.contracts.putAssumeCapacity(filler, .{ .id = filler, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .completed });
        }
        const before = digest.stateHash(&gs);
        const next_id = gs.next_contract_id;
        const stream = gs.rng.encode(.politics);
        // Every further campaign allocation reaches the failing allocator.
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (hireMercCompany(&gs, id, side, root)) |cid| {
            try std.testing.expectEqual(@as(types.ContractId, @enumFromInt(next_id)), cid);
            try std.testing.expectEqual(@as(?conflict_mod.HireKind, kind), conflict_mod.hireKind(gs.conflicts.getPtr(id).?, side, gs.contracts.get(cid).?.on_station_by));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            try std.testing.expectEqual(next_id, gs.next_contract_id);
            try std.testing.expectEqualSlices(u8, &stream, &gs.rng.encode(.politics));
            failures += 1;
        }
    }
    try std.testing.expect(failures > 0);
}
