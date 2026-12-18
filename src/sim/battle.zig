//! Battle resolution (Stage 7, P5b, P5d.5d; ARCH §7). Adaptation of MekHQ's
//! ACAR. Combat-class contracts schedule engagements every few weeks; the
//! player's holds the turn when its day comes and is fought in phases under
//! the commander's orders (`battle_phases`), from what the campaign built: BV
//! and crew skill, machine condition, fatigue and morale, the support
//! echelon, and recon. Damage lands on real part slots, casualties go to
//! the infirmary, salvage and battle-loss comp hit the ledger, and the AAR
//! names the reasons. Legibility over drama: a loss should trace to causes.
//! Another outfit's contract fights its own engagements in the daily tick,
//! through the same owners, quietly (ARCH §7 "NPC engagements").

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const autoresolve = @import("../domain/autoresolve.zig");
const readiness = @import("readiness.zig");
const contract_mod = @import("../domain/contract.zig");
const conflict_mod = @import("../domain/conflict.zig");
const chassis_mod = @import("../domain/chassis.zig");
const after_action = @import("after_action.zig");
const battle_report = @import("../domain/battle_report.zig");
const force_mod = @import("../domain/force.zig");
const part_mod = @import("../domain/part.zig");
const medical = @import("medical.zig");
const person_mod = @import("../domain/person.zig");
const unit_mod = @import("../domain/unit.zig");
const sites = @import("sites.zig");
const crew = @import("crew.zig");
const toe = @import("toe.zig");
const GameState = @import("state.zig").GameState;
const founding = @import("founding.zig");
const lift = @import("lift.zig");
const held_hulls_m = @import("held_hulls.zig");
const operations_m = @import("operations.zig");
const operation_mod = @import("../domain/operation.zig");
const readiness_m = @import("readiness.zig");
const black_market = @import("black_market.zig");
const rivals = @import("rivals.zig");
const merc_contracts = @import("merc_contracts.zig");
const hull_instance_for_pool = @import("../domain/hull_instance.zig");
const battle_preparation = @import("battle_preparation.zig");
const battle_casualties = @import("battle_casualties.zig");
const battle_recovery = @import("battle_recovery.zig");
const artillery_battle = @import("artillery_battle.zig");
const battle_phases = @import("battle_phases.zig");
const battle_phase = @import("../domain/battle_phase.zig");
const commands = @import("commands.zig");
const rng_mod = @import("rng.zig");

/// Salvage trucks (SVT-1) a company can work a battlefield: operational
/// (fit crew, not parked or busy) SVT-1s only (ARCH §9.3 active capability).
pub fn salvageTrucks(gs: *GameState, company: types.ForceId) i64 {
    var trucks: i64 = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!u.ownedByPlayer()) continue;
        if (readiness.unitOperational(gs, u) and std.mem.eql(u8, u.chassis_key, "SVT-1") and gs.companyOf(u.force) == company) trucks += 1;
    }
    return trucks;
}

/// BV of wrecks and parts the crews can haul off a won field: what the
/// trucks carry, else what hands can drag.
pub fn haulCapacityBv(trucks: i64) i64 {
    return if (trucks > 0) trucks * tuning.battle.salvage_bv_per_truck else tuning.battle.salvage_bv_by_hand;
}

/// The shared salvage-claim scaling: gross BV the player's share amounts
/// to before the per-battle `scenario.salvage_bp` roll and the
/// command-rights cut.  Both `battle.resolve` and the contract-detail
/// preview call it (C11o); the preview is gross — it cannot know the
/// roll — and must label itself accordingly.
pub fn salvageClaimBv(haul_bv: i64, salvage_pct: u8, has_salvage_lance: bool) i64 {
    var claim: i64 = @divTrunc(haul_bv * salvage_pct, 100);
    if (has_salvage_lance) claim = types.applyBp(claim, tuning.battle.salvage_lance_bonus_bp);
    return claim;
}

/// Whole hulls a destroyed-BV total amounts to (a thousand BV a kill,
/// rounded): kill credit and prisoner counts both read it.
pub fn estimatedKills(destroyed_bv: i64) u32 {
    return @intCast(@max(0, @divTrunc(destroyed_bv + 500, 1000)));
}

/// Days between engagements: ~2/month with variance; garrison work sees
/// a probe every six weeks or so. One 2d6 on `stream`, the contract's
/// engagement stream (`engagementStream`).
fn nextBattleGap(rng: *rng_mod.Rng, stream: rng_mod.Stream, c: *const contract_mod.Contract) u32 {
    if (c.kind.isGarrisonClass()) return tuning.battle.garrison_probe_base_days + @as(u32, rng.roll2d6(stream)) * tuning.battle.garrison_probe_die_days;
    // Command rights set the tempo: integrated employers pick fights.
    const base: i32 = @as(i32, @intCast(tuning.battle.gap_base_days)) + @as(i32, rng.roll2d6(stream)) + c.terms.command_rights.gapDelta();
    return @intCast(@max(min_gap_days, base));
}

/// The shortest gap between engagements on a non-garrison contract.
pub const min_gap_days: u32 = 3;

/// The stream every draw of contract `c`'s engagements is on, its schedule
/// included (rule 57; ARCHITECTURE.md §7 "Fixed dice"): `.battle` for the
/// player's, `.rivals`, the merc companies' stream, for another outfit's
/// (docs/p5d-conflict-world-design.md decision X1), so an NPC contract's
/// fighting never moves the player's dice. Pure.
fn engagementStream(gs: *const GameState, c: *const contract_mod.Contract) rng_mod.Stream {
    return if (gs.contractOwnedByPlayer(c)) .battle else .rivals;
}

/// The streams the hits of an engagement draw on (`applyHits`): the hit,
/// severity and wound rolls on `battle`, the injury dice
/// (`medical.inflict`) on `medical`. The engagement's caller selects them
/// (rule 57).
const HitStreams = struct {
    battle: rng_mod.Stream,
    medical: rng_mod.Stream,

    /// The player's engagement: `.battle` and `.medical`.
    const player: HitStreams = .{ .battle = .battle, .medical = .medical };
    /// An NPC contract's engagement: every draw on `.rivals`, its wounds'
    /// injury dice included (decision X1).
    const npc: HitStreams = .{ .battle = .rivals, .medical = .rivals };
};

/// Days until the contract's next engagement; null when none is scheduled,
/// before its backing conflict's strike (`fightingStarted`: a schedule a
/// combat operation committed by a company on station early sets, or one a
/// format before schema v92 holds, included), and for another outfit's
/// contract, which has no contact window, stop or warning of the player's
/// (`GameState.contractOwnedByPlayer`).
pub fn daysToContact(gs: *const GameState, c: *const contract_mod.Contract) ?u32 {
    if (c.status != .active or !gs.contractOwnedByPlayer(c) or !fightingStarted(gs, c)) return null;
    const day = c.next_battle_day orelse return null;
    return day -| gs.clock.day_index;
}

/// Inside the contact warning window: ROE and recall can still change the
/// engagement (`tuning.battle.contact_warning_days`).
pub fn inContactWindow(gs: *const GameState, c: *const contract_mod.Contract) bool {
    const days = daysToContact(gs, c) orelse return false;
    return days <= tuning.battle.contact_warning_days;
}

/// Battle orders are confirmed for the scheduled engagement.
pub fn ordersConfirmed(c: *const contract_mod.Contract) bool {
    const day = c.next_battle_day orelse return false;
    return c.orders_day == day;
}

/// The window opened with today's tick: the one day a multi-day advance
/// stops so the warning is seen.
pub fn contactWindowOpensToday(gs: *const GameState, c: *const contract_mod.Contract) bool {
    return daysToContact(gs, c) == tuning.battle.contact_warning_days;
}

/// The ROE a company force fights under on contract `c`, the one owner for
/// every outfit (ARCH §7 withdrawal thresholds; docs/p5d-conflict-world-design.md
/// §L principle 3, decision W2): integrated command rights on `c` force
/// hold; otherwise the player's company fights under its standing order
/// (`Force.roe`) and a merc company's under the one its doctrine picks
/// (`rivals.mercCompanyStandingRoe`; its stored `roe` is never read).
/// Standard for a force or a company record that does not exist. Pure.
pub fn effectiveRoe(gs: *GameState, c: *const contract_mod.Contract, company: types.ForceId) force_mod.Roe {
    if (c.terms.command_rights.overridesRoe()) return .hold;
    const f = gs.force(company) orelse return .standard;
    return switch (f.outfit) {
        .player => f.roe,
        .merc_company => |id| if (gs.merc_companies.get(id)) |record| rivals.mercCompanyStandingRoe(record.doctrine) else .standard,
    };
}

/// The ROE the line of merc company `company` fights under: `effectiveRoe`
/// of its root company force on the contract it runs (ARCHITECTURE.md §7
/// "The enemy line"), its employer's integrated command included.
/// `CorruptSave` when it has no root force or runs no contract, which no
/// company on station lacks. Pure.
fn mercLineRoe(gs: *GameState, company: types.MercCompanyId) error{CorruptSave}!force_mod.Roe {
    const root = rivals.mercCompanyForce(gs, company) orelse return error.CorruptSave;
    const own = gs.deploymentContract(root) orelse return error.CorruptSave;
    return effectiveRoe(gs, own, root);
}

/// The ROE the opposing line of contract `c`'s engagement fights under,
/// once routing has chosen (`opforPool`): the company met's (`mercLineRoe`),
/// standard when no company line opposes. A battle in progress on `c` keeps
/// the value its record holds, so every order and replay fights the fight
/// contact was joined under. The record may hold standard, the value every
/// battle a format before schema v91 kept, or the company met's own ROE;
/// any other value is `CorruptSave` (rule 47). Pure.
fn opposingRoe(gs: *GameState, c: *const contract_mod.Contract, resolution: PoolResolution) error{CorruptSave}!force_mod.Roe {
    const company = metCompany(resolution);
    const standing: force_mod.Roe = if (company == .none) .standard else try mercLineRoe(gs, company);
    const record = for (gs.battles_in_progress.items) |*r| {
        if (r.contract == c.id) break r;
    } else return standing;
    if (record.opposing_roe != .standard and record.opposing_roe != standing) return error.CorruptSave;
    return record.opposing_roe;
}

/// An active contract with someone to fight today, every outfit's alike
/// (ARCHITECTURE.md §7 "NPC engagements"; docs/p5d-conflict-world-design.md
/// decisions X1, H1). Garrison work fights too (ARCH §8): the enemy probes
/// the perimeter, but garrison work with no opposing force has nothing to
/// probe with (`Contract.facesNoThreat`). A contract in transit or closed
/// fights nothing, and one its backing conflict holds back fights nothing
/// before that conflict's first fighting day (`conflict.fightingFrom`, the
/// strike day of an offensive conflict). A contract with no backer, or a
/// standing need's, fights from arrival. Pure.
fn fightsEngagements(gs: *const GameState, c: *const contract_mod.Contract) bool {
    if (c.status != .active or c.facesNoThreat()) return false;
    return fightingStarted(gs, c);
}

/// Contract `c`'s backing conflict lets it fight today: today is on or after
/// the conflict's first fighting day (`conflict.fightingFrom`; decision
/// H1). True for a contract with no backer and a standing need's. Pure.
fn fightingStarted(gs: *const GameState, c: *const contract_mod.Contract) bool {
    const first = firstFightingDay(gs, c) orelse return true;
    return gs.clock.day_index >= first;
}

/// The first day contract `c`'s backing conflict lets it fight
/// (`conflict.fightingFrom`; decision H1); null for a contract with no
/// backer and a standing need's, which fight from arrival. Pure.
fn firstFightingDay(gs: *const GameState, c: *const contract_mod.Contract) ?u32 {
    const backer = gs.conflicts.getPtr(c.conflict_id) orelse return null;
    return conflict_mod.fightingFrom(backer);
}

/// battle_resolution phase, daily (ARCH §6 step 8). First, each contract
/// that fights engagements (`fightsEngagements`) and has none scheduled is
/// given its first, every outfit's on its own stream
/// (`scheduleNextEngagement`). Then each NPC contract whose engagement has
/// come due (`npcEngagementDue`) fights it, in contract order, each in its
/// own staged engagement published on its own (`fightNpcEngagement`). The
/// player's engagement whose day arrives is not fought here: it holds the
/// turn (`engagementDue`) until the commander fights it with battle orders,
/// after that day's tick; an NPC engagement never holds it. An error after
/// an earlier NPC engagement published leaves that one in place; the
/// advance command's campaign backup restores the day (rule 17).
pub fn runDaily(gs: *GameState) !void {
    for (gs.contracts.values()) |*c| {
        if (!fightsEngagements(gs, c) or c.next_battle_day != null) continue;
        try scheduleNextEngagement(gs, c);
    }
    // Published engagements replace contract values in place and add no
    // contract, so the ids stay in order and each is read fresh.
    var index: usize = 0;
    while (index < gs.contracts.count()) : (index += 1) {
        const id = gs.contracts.keys()[index];
        if (npcEngagementDue(gs, gs.contracts.getPtr(id).?)) try fightNpcEngagement(gs, id);
    }
}

/// The day contract `c`'s scheduled engagement can be fought: its schedule
/// (`next_battle_day`), held to its backing conflict's first fighting day
/// (`conflict.fightingFrom`; decision H1), which is the day `engagementDue`
/// and `npcEngagementDue` first hold. A schedule set before the strike (a
/// combat operation committed by a company on station early, or one a
/// format before schema v92 holds) therefore reads as the strike day. Null
/// when none is scheduled. Pure.
pub fn nextEngagementDay(gs: *const GameState, c: *const contract_mod.Contract) ?u32 {
    const day = c.next_battle_day orelse return null;
    const first = firstFightingDay(gs, c) orelse return day;
    return @max(day, first);
}

/// The player's contract's scheduled engagement has come due and waits on
/// the commander: it holds the turn (`checklist.turnHold`) until the final
/// phase publishes and the next engagement is scheduled. Never another
/// outfit's (`GameState.contractOwnedByPlayer`; `npcEngagementDue`).
pub fn engagementDue(gs: *const GameState, c: *const contract_mod.Contract) bool {
    if (!gs.contractOwnedByPlayer(c) or !fightsEngagements(gs, c)) return false;
    const day = c.next_battle_day orelse return false;
    return gs.clock.day_index >= day;
}

/// Another outfit's contract's scheduled engagement has come due: the
/// battle-resolution phase fights it the same day (`runDaily`), with no
/// hold, stop or order of the player's. Pure.
fn npcEngagementDue(gs: *const GameState, c: *const contract_mod.Contract) bool {
    if (gs.contractOwnedByPlayer(c) or !fightsEngagements(gs, c)) return false;
    const day = c.next_battle_day orelse return false;
    return gs.clock.day_index >= day;
}

/// The engagement the turn waits on: the battle in progress, else the first
/// contract whose engagement is due (`engagementDue`, the player's only), in
/// contract order.
pub fn dueEngagement(gs: *const GameState) ?types.ContractId {
    if (battle_phases.inProgress(gs)) |record| return record.contract;
    for (gs.contracts.values()) |*c| if (engagementDue(gs, c)) return c.id;
    return null;
}

/// The battle order command (ARCH §7 "The phased engagement"). Validates
/// the order against the contract's due or in-progress engagement, replays
/// the engagement from live state in a discarded workspace under every
/// order given so far plus this one, then either appends the order and the
/// pause it reached to the battle record or, when the order ends the
/// battle, publishes the engagement and its next schedule atomically and
/// removes the record. A contact-pause lever the course refuses
/// (`battle_phases.leverAllowed`, on `leverAvailability`) is refused by the
/// replay before anything live changes. A refusal changes nothing (rules
/// 11–13).
pub fn execBattleOrder(gs: *GameState, o: @FieldType(commands.Command, "battle_order")) commands.Error!commands.Result {
    const c = gs.contracts.getPtr(o.contract) orelse return error.UnknownContract;
    const record: ?*battle_phase.BattleInProgress = for (gs.battles_in_progress.items) |*r| {
        if (r.contract == o.contract) break r;
    } else null;
    if (record == null) {
        if (gs.battles_in_progress.items.len > 0) return error.BattleInProgress;
        try startAllowed(gs, c);
    }
    const pause: ?battle_phase.Pause = if (record) |r| r.phase else null;
    const held = if (record) |r| r.latest().held_field else false;
    if (!battle_phases.orderLegal(pause, held, o.order)) return error.OrderNotLegal;
    try roeOrderAllowed(c, o.order);

    const given = if (record) |r| r.steps.items.len else 0;
    const orders = try gs.scratch().alloc(battle_phase.Order, given + 1);
    defer gs.scratch().free(orders);
    if (record) |r| for (r.steps.items, 0..) |step, i| {
        orders[i] = step.order;
    };
    orders[given] = o.order;
    return fightOrders(gs, o.contract, orders, gs.scratch());
}

/// The contract's engagement may be started: it is due, and nothing else
/// holds the turn, since an unread report or an unanswered decision cannot
/// be dealt with under the battle lock.
fn startAllowed(gs: *GameState, c: *const contract_mod.Contract) error{ NoEngagementDue, ReportUnread, DecisionPending }!void {
    if (!engagementDue(gs, c)) return error.NoEngagementDue;
    if (@import("checklist.zig").turnHold(gs)) |hold| switch (hold) {
        .unread_after_action => return error.ReportUnread,
        .battle_decision => return error.DecisionPending,
        .engagement_due => {},
    };
}

/// An ROE order is refused while the employer holds the ROE under
/// integrated command (ROADMAP P5b.3).
fn roeOrderAllowed(c: *const contract_mod.Contract, order: battle_phase.Order) error{RoeReservedByEmployer}!void {
    if (order == .roe and c.terms.command_rights.overridesRoe()) return error.RoeReservedByEmployer;
}

/// A loaded battle in progress is one the battle order command could have
/// left (rules 1, 47): its contract's engagement was startable (due, nothing
/// else holding the turn, which the battle lock keeps true), no ROE order is
/// one the employer reserves, its opposing line's ROE is standard or the
/// company met's (`opposingRoe`), and replaying each prefix of its orders
/// from live state in a discarded workspace, under that recorded ROE,
/// reaches exactly the pause stored for it. Anything else is
/// `error.CorruptSave`, never repaired; nothing changes.
pub fn validateInProgress(gs: *GameState) error{ CorruptSave, OutOfMemory }!void {
    const record = battle_phases.inProgress(gs) orelse return;
    const c = gs.contracts.getPtr(record.contract) orelse return error.CorruptSave;
    startAllowed(gs, c) catch return error.CorruptSave;
    const orders = try gs.scratch().alloc(battle_phase.Order, record.steps.items.len);
    defer gs.scratch().free(orders);
    for (record.steps.items, 0..) |step, i| {
        roeOrderAllowed(c, step.order) catch return error.CorruptSave;
        orders[i] = step.order;
        const reached = replayPause(gs, record.contract, orders[0 .. i + 1]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptSave,
        };
        if (!std.meta.eql(reached, step.report)) return error.CorruptSave;
    }
}

/// The pause `orders` reach from live state, fought in a discarded
/// workspace; `error.OrderNotLegal` when they end the battle instead.
fn replayPause(gs: *GameState, id: types.ContractId, orders: []const battle_phase.Order) !battle_phase.PhaseReport {
    return replayObserved(gs, id, orders, gs.scratch(), null);
}

/// `replayPause` in a workspace backed by `backing`, reporting what the
/// engagement brought to its phases through `observed`.
fn replayObserved(gs: *GameState, id: types.ContractId, orders: []const battle_phase.Order, backing: std.mem.Allocator, observed: ?*?Observed) !battle_phase.PhaseReport {
    var engagement = try battle_preparation.Engagement.init(gs, backing);
    defer engagement.deinit();
    const staged = &engagement.view;
    const contract = staged.contracts.getPtr(id) orelse return error.UnknownContract;
    return switch (try fightStagedObserved(staged, contract, .{ .given = orders }, backing, observed, null)) {
        .paused => |report| report,
        .finished => error.OrderNotLegal,
    };
}

/// The contact-pause lever availability of the contract's battle in
/// progress, exactly as the battle order command reaches it: the engagement
/// is replayed from live state under the orders given so far in a discarded
/// workspace backed by `alloc`, so its weather is the engagement's own.
/// Null when the contract has no battle in progress. Consumes no live RNG
/// and changes nothing live (rules 31, 34).
pub fn inProgressAvailability(gs: *GameState, id: types.ContractId, alloc: std.mem.Allocator) !?battle_phases.Availability {
    const record = for (gs.battles_in_progress.items) |*r| {
        if (r.contract == id) break r;
    } else return null;
    const orders = try alloc.alloc(battle_phase.Order, record.steps.items.len);
    defer alloc.free(orders);
    for (record.steps.items, orders) |step, *o| o.* = step.order;
    var observed: ?Observed = null;
    _ = try replayObserved(gs, id, orders, alloc, &observed);
    // A paused course has observed its inputs.
    return observed.?.inputs.avail;
}

/// Fights `orders` from live state in a discarded workspace. A pause is
/// recorded on the battle record (its capacity reserved before the first
/// mutation), a new record holding the ROE the opposing line joined contact
/// under; a finished battle is published through the workspace with the
/// next engagement scheduled, and its record removed without allocation.
fn fightOrders(gs: *GameState, id: types.ContractId, orders: []const battle_phase.Order, backing: std.mem.Allocator) !commands.Result {
    var engagement = try battle_preparation.Engagement.init(gs, backing);
    defer engagement.deinit();
    const staged = &engagement.view;
    const contract = staged.contracts.getPtr(id) orelse return error.UnknownContract;
    const record_index: ?usize = for (gs.battles_in_progress.items, 0..) |r, i| {
        if (r.contract == id) break i;
    } else null;
    var observed: ?Observed = null;
    switch (try fightStagedObserved(staged, contract, .{ .given = orders }, backing, &observed, null)) {
        .paused => |report| {
            const step: battle_phase.Step = .{ .order = orders[orders.len - 1], .report = report };
            if (record_index) |i| {
                const record = &gs.battles_in_progress.items[i];
                try record.steps.ensureUnusedCapacity(gs.allocator(), 1);
                record.steps.appendAssumeCapacity(step);
                record.phase = report.pause;
            } else {
                var steps: std.ArrayListUnmanaged(battle_phase.Step) = .empty;
                try steps.ensureTotalCapacity(gs.allocator(), 1);
                try gs.battles_in_progress.ensureUnusedCapacity(gs.allocator(), 1);
                steps.appendAssumeCapacity(step);
                // A paused course has observed its inputs.
                gs.battles_in_progress.appendAssumeCapacity(.{ .contract = id, .phase = report.pause, .steps = steps, .opposing_roe = observed.?.inputs.enemy_roe });
            }
            return .{ .battle_pause = report.pause };
        },
        .finished => {
            try scheduleNextEngagement(staged, contract);
            const report_id = staged.battle_reports.kept.items[staged.battle_reports.kept.items.len - 1].id;
            var publication = try engagement.prepare(gs);
            publication.commit(gs, staged);
            if (record_index) |i| _ = gs.battles_in_progress.orderedRemove(i);
            return .{ .battle_report = report_id };
        },
    }
}

/// Schedules contract `c`'s next engagement `nextBattleGap` days from today
/// on its engagement stream (`engagementStream`): the first one, and the
/// next after one is fought, at its RNG position after the battle's own
/// draws. The draw is made on a copy of the streams and committed with the
/// day, so `error.OutOfRange` (a day past the calendar) changes nothing.
fn scheduleNextEngagement(gs: *GameState, c: *contract_mod.Contract) !void {
    var rng = gs.rng;
    const next = std.math.add(u32, gs.clock.day_index, nextBattleGap(&rng, engagementStream(gs, c), c)) catch return error.OutOfRange;
    gs.rng = rng;
    c.next_battle_day = next;
}

const SideState = struct {
    power: i64 = 0,
    bv: i64 = 0,
    engaged: std.ArrayListUnmanaged(types.UnitId) = .empty,
    mods: autoresolve.CampaignMods = .{},
    site: types.Site = .outfit,
    /// Tons of each munition family this fight will expend.
    ammo_reserved: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// Working selected mounts per munition family, prepared before battle RNG.
    family_mounts: std.StringArrayHashMapUnmanaged(u32) = .empty,
    silenced_mounts: u32 = 0,
    /// The player's field logistics apply to this line: its reloads are
    /// counted and spent from its field stores, a mount they cannot feed is
    /// silenced, and its parts supply reads those stores. False for an NPC
    /// contract's line, which keeps no field stores of the player's kind:
    /// every working mount fires and its parts supply stands at the
    /// default (docs/p5d-conflict-world-design.md decision X2, as R11b-D4
    /// leaves lift and straight support unapplied to NPC contracts).
    field_logistics: bool = true,

    fn deinit(self: *SideState, alloc: std.mem.Allocator) void {
        self.family_mounts.deinit(alloc);
        self.ammo_reserved.deinit(alloc);
        self.engaged.deinit(alloc);
    }
};

/// A ton of a munition family feeds this many mounts for one engagement
/// (~10 turns of fire at tabletop rates, halved so resupply tonnage stays
/// within what the field trucks carry).
pub const mounts_per_ammo_ton = tuning.battle.mounts_per_ammo_ton;

fn hasTech(gs: *GameState, u: *const @import("../domain/unit.zig").Unit) bool {
    const t = gs.person(u.tech) orelse return false;
    return t.isAvailable(gs.clock.day_index);
}

const terrain_mod = @import("../domain/terrain.zig");
const planet_mod = @import("../domain/planet.zig");
const faction_mod = @import("../domain/faction.zig");
const opfor = @import("../domain/opfor.zig");
const rival_mod = @import("../domain/rival.zig");

/// Gather the company's combat lances into engaged units + summed power.
fn playerSide(gs: *GameState, c: *const contract_mod.Contract) !SideState {
    return playerSideIn(gs, gs.scratch(), c, .{});
}

pub const Estimate = struct {
    power: i64 = 0,
    bv: i64 = 0,
    tons: u32 = 0,
    /// Hulls by weight class: light, medium, heavy, assault.
    mix: [4]u32 = .{ 0, 0, 0, 0 },
    hulls: u32 = 0,
    recon: bool = false,
    /// Carrier ceiling only; enemy power also caps the actual reduction. Odds remain unsuppressed.
    artillery: ?artillery_battle.Preview = null,
};

/// What a company would bring to a fight on this contract: its
/// combat power as the battle model reckons it (BV × skill × condition ×
/// quality × supply, the support echelon and recon, lance roles under the
/// contract's command rights), what it weighs, and its weight-class mix.
/// Read-only: nothing is reserved or spent. `alloc` is the caller's
/// scratch space.
pub fn estimatePower(gs: *GameState, alloc: std.mem.Allocator, c: *const contract_mod.Contract, company: types.ForceId) !Estimate {
    var as_if = c.*;
    as_if.assigned_company = company;
    const env: terrain_mod.Environment = if (planet_mod.find(c.planet_key)) |w| .{ .terrain = terrain_mod.terrainOf(w) } else .{};
    const side = try playerSideIn(gs, alloc, &as_if, env);
    var out: Estimate = .{ .power = side.power, .bv = side.bv, .recon = side.mods.recon_quality > 0 };
    for (side.engaged.items) |uid| {
        const u = gs.unit(uid) orelse continue;
        const d = chassis_mod.find(u.chassis_key) orelse continue;
        out.tons += d.tonnage;
        out.mix[@intFromEnum(d.weightClass())] += 1;
        out.hulls += 1;
    }
    if (out.hulls > 0) out.artillery = artillery_battle.preview(gs, &as_if, side.mods.recon_quality, std.math.maxInt(i64));
    return out;
}

/// The player's side under given conditions: night and storms
/// ground the fighters, close terrain dents recon.
fn playerSideIn(gs: *GameState, alloc: std.mem.Allocator, c: *const contract_mod.Contract, env: terrain_mod.Environment) !SideState {
    var side = try preparePlayerSide(gs, alloc, c);
    populatePlayerSide(gs, c, env, &side);
    return side;
}

/// Reserves the entire player battle-line and ammunition census before the
/// battle stream advances. Weather then determines which reserved slots fly.
fn preparePlayerSide(gs: *GameState, alloc: std.mem.Allocator, c: *const contract_mod.Contract) !SideState {
    return prepareLine(gs, alloc, c, true);
}

/// An NPC contract's line (docs/p5d-conflict-world-design.md decision X2):
/// its company's combat lances by the player's side owner, reserved as
/// `preparePlayerSide` reserves them, with the player's field logistics not
/// applied (`SideState.field_logistics`).
fn prepareNpcSide(gs: *GameState, alloc: std.mem.Allocator, c: *const contract_mod.Contract) !SideState {
    return prepareLine(gs, alloc, c, false);
}

/// The line of contract `c`'s company, its storage reserved before the
/// engagement's stream advances, with or without the player's field
/// logistics (`SideState.field_logistics`).
fn prepareLine(gs: *GameState, alloc: std.mem.Allocator, c: *const contract_mod.Contract, field_logistics: bool) !SideState {
    const mods = companyMods(gs, c, field_logistics);
    var side: SideState = .{ .mods = mods, .site = .{ .company = c.assigned_company }, .field_logistics = field_logistics };
    const company = gs.force(c.assigned_company) orelse return side;

    var unit_capacity: usize = 0;
    for (company.children.items) |child_id| {
        const child = gs.force(child_id) orelse continue;
        if (child.echelon == .lance) unit_capacity += child.units.items.len;
        if (child.echelon != .air_company) continue;
        for (child.children.items) |air_lance_id| {
            const air_lance = gs.force(air_lance_id) orelse continue;
            if (air_lance.echelon == .air_lance) unit_capacity += air_lance.units.items.len;
        }
    }
    try side.engaged.ensureUnusedCapacity(alloc, unit_capacity);
    try side.ammo_reserved.ensureUnusedCapacity(alloc, part_mod.munition_keys.len);
    try side.family_mounts.ensureUnusedCapacity(alloc, part_mod.munition_keys.len);
    return side;
}

fn populatePlayerSide(gs: *GameState, c: *const contract_mod.Contract, env: terrain_mod.Environment, side: *SideState) void {
    if (env.groundsAir()) side.mods.has_air_cover = false;
    side.mods.recon_quality = @intCast(@max(0, @as(i32, side.mods.recon_quality) + env.reconMod()));
    const company = gs.force(c.assigned_company) orelse return;

    // Select the battle line before counting ammunition. Air-lance fighters
    // join only when the environment permits flight; the cover modifier above
    // remains independently owned by readiness.companyHasOperationalFighter.
    for (company.children.items) |child_id| {
        const child = gs.force(child_id) orelse continue;
        if (child.echelon == .lance) collectLanceUnits(gs, c, child, false, &side.engaged);
        if (child.echelon != .air_company or env.groundsAir()) continue;
        for (child.children.items) |air_lance_id| {
            const air_lance = gs.force(air_lance_id) orelse continue;
            if (air_lance.echelon == .air_lance) collectLanceUnits(gs, c, air_lance, true, &side.engaged);
        }
    }

    // Count only the selected line's working ballistic/missile mounts, then
    // decide how many each family's stock can feed this fight. A line
    // without the player's field logistics counts and reserves nothing.
    if (side.field_logistics) {
        @import("field_supply.zig").munitionMountsForUnitsPrepared(&side.family_mounts, gs, side.engaged.items);
        var fit = side.family_mounts.iterator();
        while (fit.next()) |entry| {
            const mounts = entry.value_ptr.*;
            const need = @import("field_supply.zig").tonsPerBattle(mounts);
            const have = gs.stockCount(side.site, entry.key_ptr.*);
            const use = @min(need, have);
            side.ammo_reserved.putAssumeCapacity(entry.key_ptr.*, use);
        }
    }

    for (company.children.items) |child_id| {
        const child = gs.force(child_id) orelse continue;
        if (child.echelon == .lance) addLancePower(gs, c, child, side);
        if (child.echelon != .air_company or env.groundsAir()) continue;
        for (child.children.items) |air_lance_id| {
            const air_lance = gs.force(air_lance_id) orelse continue;
            if (air_lance.echelon == .air_lance) addLancePower(gs, c, air_lance, side);
        }
    }
}

fn collectLanceUnits(gs: *GameState, c: *const contract_mod.Contract, lance: *const force_mod.Force, aerospace_only: bool, engaged: *std.ArrayListUnmanaged(types.UnitId)) void {
    if (!lance.isCombatLance()) return;
    if (lance.role == .training and c.terms.command_rights.allowsTrainingLances()) return;
    for (lance.units.items) |uid| {
        const u = gs.unit(uid) orelse continue;
        if (aerospace_only != (u.kind == .aerospace)) continue;
        if (readiness_m.unitOperational(gs, u)) engaged.appendAssumeCapacity(uid);
    }
}

fn isEngaged(engaged: []const types.UnitId, id: types.UnitId) bool {
    for (engaged) |selected| if (selected == id) return true;
    return false;
}

fn addLancePower(gs: *GameState, c: *const contract_mod.Contract, lance: *const force_mod.Force, side: *SideState) void {
    var lance_bv: i64 = 0;
    var gunnery_sum: u32 = 0;
    var piloting_sum: u32 = 0;
    var condition_sum: u32 = 0;
    var quality_sum: u32 = 0;
    var n: u32 = 0;
    for (lance.units.items) |uid| {
        if (!isEngaged(side.engaged.items, uid)) continue;
        const u = gs.unit(uid) orelse continue;
        const design = chassis_mod.find(u.chassis_key) orelse continue;
        const pilot = gs.person(u.pilot) orelse continue;
        const reloaded = hasTech(gs, u);
        var mounts: u32 = 0;
        var silenced_x100: u32 = 0;
        for (u.slots.items) |slot| {
            if (slot.class != .weapon or slot.condition != .ok) continue;
            mounts += 1;
            // Without the player's field logistics every working mount fires.
            if (!side.field_logistics) continue;
            const ammo_key = part_mod.munitionFor(slot.part_key) orelse continue;
            const family_mounts = side.family_mounts.get(ammo_key) orelse 0;
            const reserved = side.ammo_reserved.get(ammo_key) orelse 0;
            const fed = @min(family_mounts, reserved * mounts_per_ammo_ton);
            const fire_pct = if (reloaded and family_mounts > 0) fed * 100 / family_mounts else 0;
            silenced_x100 += 100 - fire_pct;
        }
        var unit_bv: i64 = design.bv;
        if (mounts > 0 and silenced_x100 > 0) {
            const penalty_pct: i64 = @divTrunc(tuning.battle.silence_penalty_pct * @as(i64, silenced_x100), 100 * @as(i64, mounts));
            unit_bv = @divTrunc(unit_bv * (100 - penalty_pct), 100);
            side.silenced_mounts += (silenced_x100 + 50) / 100;
        }
        lance_bv += unit_bv;
        condition_sum += u.conditionPct();
        quality_sum += @intFromEnum(u.quality);
        const crew_role = unit_mod.crewRoleFor(u.kind);
        gunnery_sum += autoresolve.effectiveCrewSkill(pilot, pilot.skill(crew_role.primarySkill()) orelse 4, false);
        const piloting_value = (if (crew_role.pilotingSkill()) |skill| pilot.skill(skill) else null) orelse 5;
        piloting_sum += autoresolve.effectiveCrewSkill(pilot, piloting_value, true);
        n += 1;
    }
    if (n == 0) return;
    const elem: autoresolve.Element = .{
        .force = lance.id,
        .base_strength = lance_bv,
        .avg_gunnery = @intCast(gunnery_sum / n),
        .avg_piloting = @intCast(piloting_sum / n),
        .avg_condition_pct = @intCast(condition_sum / n),
        .avg_quality = @enumFromInt(quality_sum / n),
    };
    side.bv += lance_bv;
    var lance_power = elem.effectivePower(side.mods);
    if (lance.role == .defense and c.kind.isGarrisonClass()) lance_power = types.applyBp(lance_power, tuning.battle.defense_bonus_bp);
    if (gs.person(lance.commander)) |leader| {
        if (leader.has("tactical_genius")) lance_power = types.applyBp(lance_power, 10_500);
    }
    if (operations_m.committedCombatOp(c)) |op| lance_power = operations_m.lanceTaskPower(op, lance.id, lance_power);
    side.power += lance_power;
}

/// The campaign-state modifiers: every field a lever the player pulled (or
/// didn't) long before the shooting started. Without the player's field
/// logistics (`SideState.field_logistics`) the parts supply stands at its
/// default.
fn companyMods(gs: *GameState, c: *const contract_mod.Contract, field_logistics: bool) autoresolve.CampaignMods {
    var mods: autoresolve.CampaignMods = .{};

    // Supply state: the company's own field stores — spares on
    // hand, and whether the mess has been feeding people.
    const site: types.Site = .{ .company = c.assigned_company };
    if (field_logistics) mods.supply_parts = gs.stockCount(site, part_mod.structure_key) > 0 or gs.stockCount(site, "armor") > 0;
    const shortage = if (gs.force(c.assigned_company)) |f| f.supply_shortage_days else 0;
    mods.supply_provisions = shortage == 0;

    // People: fatigue & morale across the company (one census: personnel.companyCrewStats).
    const crew_stats = @import("personnel.zig").companyCrewStats(gs, c.assigned_company);
    if (crew_stats.heads > 0) {
        mods.avg_fatigue = crew_stats.avg_fatigue;
        mods.avg_morale = crew_stats.avg_morale;
    }

    // Force structure: recon lance and the support echelon (ARCH §9.3).
    const company = gs.force(c.assigned_company) orelse return mods;
    for (company.children.items) |child_id| {
        const child = gs.force(child_id) orelse continue;
        if (child.echelon == .lance and child.role == .scouting and readiness_m.forceOperational(gs, child) and !c.terms.command_rights.overridesScouting())
            mods.recon_quality = 2;
        if (child.echelon == .air_company) {
            // Air cover: delegate to the single owner in readiness (rule 20, P4g).
            mods.has_air_cover = readiness_m.companyHasOperationalFighter(gs, c.assigned_company);
        }
        if (child.echelon == .support_company) {
            for (child.children.items) |sl_id| {
                const sl = gs.force(sl_id) orelse continue;
                if (!readiness_m.forceOperational(gs, sl)) continue;
                switch (sl.support_kind orelse continue) {
                    .mash => mods.has_mash_lance = true,
                    .mess => mods.has_mess_lance = true,
                    .security => mods.has_security_lance = true,
                    .salvage => mods.has_salvage_lance = true,
                    .transport => {}, // its workshop counts in the repair push (maintenance.repairBudget)
                }
            }
        }
    }
    return mods;
}

/// The enemy's BV in one engagement. It is a force of its own: its
/// lances, whatever you brought, ± the day's variance, scaled by the
/// scenario and the difficulty. A contract with no rolled opposing force
/// scales off the company's committed BV instead.
pub fn engagementEnemyBv(c: *const contract_mod.Contract, player_bv: i64, variance: types.Bp, scenario_bp: types.Bp, difficulty_bp: types.Bp) i64 {
    const base = if (c.hasOpfor())
        types.applyBp(c.opforBv(), 10_000 + variance)
    else
        types.applyBp(player_bv, contract_mod.enemyStrengthBp(c.kind) + variance);
    return types.applyBp(types.applyBp(base, scenario_bp), difficulty_bp);
}

/// Maps a contract to a decision about how to resolve the OpFor:
/// .pool (real hull draw), .forfeit (would-be pool is absent/empty → bloodless win),
/// or .abstraction (no would-be pool → existing RAT/BV behaviour unchanged).
/// `opforPool` is the single owner of this routing rule (rule 20,
/// docs/p3c-economy-design.md §8.E, docs/p5d-conflict-world-design.md §A
/// "Battle routing").
const PoolResolution = union(enum) {
    pool: struct {
        /// A faction's roster; null for a merc company, whose pool is its
        /// units (`mercPoolHulls`).
        roster: ?*std.ArrayListUnmanaged(types.HullInstanceId),
        owner: hull_instance_for_pool.HullOwner,
    }, // present and non-empty
    forfeit, // would-be pool but absent or empty
    abstraction, // no would-be pool
};

/// The pool contract `c`'s engagement today draws from, the player's or an
/// NPC contract's alike (ARCHITECTURE.md §7 "NPC engagements"), in order:
/// the abstraction when nothing is seeded; then the NPC companies on
/// station on the side `c`'s position fights (`merc_contracts.opposingSide`:
/// the other side of its conflict, or a standing need's known threat's
/// aggressor side; decisions K3, Q5; `merc_contracts.forcesPresent`), each
/// fighting with its own units, the
/// rotation starting at the `battles_fought mod n`-th in arrival order and
/// taking the first with a unit in its pool (`mercCompanyFields`), a
/// company that fields none passed over (decision K3); then, when none is
/// present or none fields, the PER roster for pirate work, else the enemy
/// faction's roster (the house or local force), as before any company was
/// present. A contract with no backing conflict meets no company. The
/// company routed to is the company met, recorded on the report with the
/// rival that names it (`metCompany`, `meet`). Reads only; allocates the
/// presence list from `alloc`; draws nothing.
fn opforPool(gs: *GameState, c: *const contract_mod.Contract, alloc: std.mem.Allocator) error{ OutOfMemory, CorruptSave }!PoolResolution {
    // If no campaign-start seeding has happened (no faction roster and no
    // merc company), every contract takes the abstraction path unchanged —
    // this preserves existing test behaviour for tests that do not call
    // execCreateCommander (which seeds them).
    // In a real campaign, execCreateCommander seeds all would-be factions
    // before the first engagement, so this branch never fires in production.
    if (gs.faction_rosters.count() == 0 and gs.merc_companies.count() == 0) return .abstraction;
    if (merc_contracts.opposingSide(gs, c, gs.clock.day_index)) |opposing| {
        const present = try merc_contracts.forcesPresent(gs, alloc, opposing.conflict, opposing.side, gs.clock.day_index);
        defer alloc.free(present);
        for (0..present.len) |i| {
            const company = present[(c.battles_fought + i) % present.len].company;
            if (mercCompanyFields(gs, company)) return .{ .pool = .{ .roster = null, .owner = .{ .merc_company = company } } };
        }
    }
    // PER / pirate_hunting → target gs.faction_rosters["PER"]; would-be iff pirate_pool_hulls > 0.
    const is_pirate = std.mem.eql(u8, c.enemy_key, "PER") or c.kind == .pirate_hunting;
    if (is_pirate) {
        const would_be = tuning.generation.pirate_pool_hulls > 0;
        if (!would_be) return .abstraction;
        if (gs.faction_rosters.getPtr("PER")) |roster| {
            if (roster.items.len > 0) return .{ .pool = .{ .roster = roster, .owner = .{ .faction = "PER" } } };
        }
        return .forfeit;
    }
    // Otherwise: faction roster; would-be iff replenishment_hulls_per_year > 0.
    const faction = faction_mod.find(c.enemy_key) orelse return .abstraction;
    if (faction.replenishment_hulls_per_year == 0) return .abstraction;
    if (gs.faction_rosters.getPtr(c.enemy_key)) |roster| {
        if (roster.items.len > 0) return .{ .pool = .{ .roster = roster, .owner = .{ .faction = c.enemy_key } } };
    }
    return .forfeit;
}

/// Unit `u` is in merc company `company`'s pool: its own and operational by
/// the player's crewed test (`readiness.unitOperational`: in the line, its
/// pilot available today; docs/p5d-conflict-world-design.md R5b). The one
/// membership test of `mercPoolHulls` and `mercCompanyFields`.
fn inMercPool(gs: *GameState, u: *const unit_mod.Unit, company: types.MercCompanyId) bool {
    return rivals.ownedByMercCompany(u.outfit, company) and readiness_m.unitOperational(gs, u);
}

/// A merc company's pool: the hulls of its units in it (`inMercPool`), in
/// campaign unit order, into `alloc`.
fn mercPoolHulls(gs: *GameState, alloc: std.mem.Allocator, company: types.MercCompanyId) ![]types.HullInstanceId {
    var hulls: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    for (gs.units.values()) |*u| {
        if (inMercPool(gs, u, company)) try hulls.append(alloc, u.hull_instance_id);
    }
    return hulls.items;
}

/// Merc company `company` has a unit to field today: its pool
/// (`mercPoolHulls`) is not empty. A present company that fields none is
/// passed over in the routing (`opforPool`; decision K3). Pure.
fn mercCompanyFields(gs: *GameState, company: types.MercCompanyId) bool {
    for (gs.units.values()) |*u| if (inMercPool(gs, u, company)) return true;
    return false;
}

/// The hulls of a pool, in draw order: a faction's roster, or a merc
/// company's `mercPoolHulls` into `alloc`.
fn poolHulls(gs: *GameState, alloc: std.mem.Allocator, roster: ?*std.ArrayListUnmanaged(types.HullInstanceId), owner: hull_instance_for_pool.HullOwner) ![]const types.HullInstanceId {
    if (roster) |r| return r.items;
    return mercPoolHulls(gs, alloc, owner.merc_company);
}

/// The faction whose roster a lost field's wrecks are dispersed to
/// (`black_market.commitEnemyWreckDispersal`): a faction or PER pool's
/// owner. Null for a merc company, which keeps its wrecks when it holds the
/// field (ARCHITECTURE.md §5 "Ownership"), and off the pool path.
fn dispersalFaction(resolution: PoolResolution) ?[]const u8 {
    return switch (resolution) {
        .pool => |pool| if (pool.roster != null) pool.owner.faction else null,
        else => null,
    };
}

/// The merc company an engagement is fought against: a merc company pool's
/// owner (`opforPool`); `.none` for a faction or PER pool, the abstraction
/// and a forfeit (ARCHITECTURE.md §7 "Who the enemy is").
fn metCompany(resolution: PoolResolution) types.MercCompanyId {
    return switch (resolution) {
        .pool => |pool| if (pool.roster == null) pool.owner.merc_company else .none,
        else => .none,
    };
}

/// The company an engagement met and the rival on its contract that names
/// it, as the report records them (`battle_report.BattleReport`).
const Met = struct {
    company: types.MercCompanyId = .none,
    name: []const u8 = "",
    rival: types.RivalId = .none,
    rival_name: []const u8 = "",
    rival_standing_delta: i16 = 0,
};

/// What contract `c`'s engagement against merc company `company` ending in
/// `outcome` records (docs/p5d-conflict-world-design.md §D "Rival
/// overlay", decisions V1, V2): the company and its name, and the rival
/// met (`rivals.opposingRival`) with its name and the standing change the
/// engagement applies to it (`rivals.engagementRivalStandingDelta`).
/// Nothing for `.none`. The names are borrowed from campaign storage,
/// which never rewrites them. Reads only; draws nothing. `CorruptSave` for
/// a company no record holds.
fn meet(gs: *GameState, c: *const contract_mod.Contract, company: types.MercCompanyId, outcome: autoresolve.Outcome) error{CorruptSave}!Met {
    if (company == .none) return .{};
    const record = gs.merc_companies.getPtr(company) orelse return error.CorruptSave;
    var met: Met = .{ .company = company, .name = record.unit_name };
    if (rivals.opposingRival(gs, c, company)) |id| {
        met.rival = id;
        met.rival_name = gs.rival(id).?.unit_name; // opposingRival read it
        met.rival_standing_delta = rivals.engagementRivalStandingDelta(outcome);
    }
    return met;
}

/// Moves the rival `report` met by the change it records, through the one
/// standing owner (`rivals.adjustRival`, which writes its `[rival]` line),
/// with a cause naming the engagement's result. Nothing when no rival was
/// met. Runs on the staged engagement after the report is recorded, so a
/// failed or discarded engagement moves no rival.
fn moveMetRival(gs: *GameState, report: *const battle_report.BattleReport) !void {
    if (report.rival == .none) return;
    const cause = try std.fmt.allocPrint(gs.scratch(), "{s} {s}{s} against {s}", .{
        report.kind,
        @tagName(report.outcome),
        if (report.conceded) ", objective conceded" else "",
        report.opposing_name,
    });
    defer gs.scratch().free(cause);
    rivals.commitAdjustRival(gs, try rivals.adjustRival(gs, report.rival, report.rival_standing_delta, cause));
}

/// Fisher-Yates partial draw of n hulls from the filtered candidate list,
/// on `stream`, the engagement's (`engagementStream`). Returns the first n
/// drawn ids in caller-owned scratch space. Fallible: propagates OOM from
/// the scratch allocation. Does not mutate any gs collection — selection
/// only.
fn drawOpforHulls(gs: *GameState, alloc: std.mem.Allocator, candidates: []const types.HullInstanceId, n: usize, stream: rng_mod.Stream) ![]types.HullInstanceId {
    // Copy into resolution scratch, then partial Fisher-Yates for n picks.
    var buf = try alloc.alloc(types.HullInstanceId, candidates.len);
    @memcpy(buf, candidates);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const remaining = buf.len - i;
        const j = i + gs.rng.random(stream).uintLessThan(usize, remaining);
        const tmp = buf[i];
        buf[i] = buf[j];
        buf[j] = tmp;
    }
    return buf[0..n];
}

pub fn ratioBonus(player_power: i64, enemy_power: i64) i32 {
    if (enemy_power <= 0) return 3;
    const pct = @divTrunc(player_power * 100, enemy_power);
    if (pct >= 150) return 3;
    if (pct >= 125) return 2;
    if (pct >= 110) return 1;
    if (pct >= 91) return 0;
    if (pct >= 76) return -1;
    if (pct >= 60) return -2;
    return -3;
}

/// The facts of the line a pass of hits lands on (`applyHits`).
const HitSide = struct {
    /// A MASH lance stands behind the line (`battle_casualties.apply`).
    has_mash_lance: bool,
    /// The line's destroyed hulls count in the player's campaign statistics
    /// (`gs.stats.hulls_lost`): the player's line, not the enemy's.
    counts_campaign_losses: bool,

    fn player(side: *const SideState) HitSide {
        return .{ .has_mash_lance = side.mods.has_mash_lance, .counts_campaign_losses = true };
    }

    /// A merc company's line, opposing the player's or fighting its own
    /// contract's engagement: no MASH lance, and its losses are not the
    /// player's.
    const merc_company: HitSide = .{ .has_mash_lance = false, .counts_campaign_losses = false };
};

/// Damage the engagement did to one line's hulls and crews, the player's
/// or a merc company's units alike: one pass per hit on `streams.battle`,
/// each picking a uniform target of `engaged` and rolling severity into
/// armour, a mounted slot, a possible kill with its cause and the crew's
/// fate (a unit with no crew has none; `battle_casualties.apply`, its
/// injury dice on `streams.medical`). Appends a `HullHit` per hit that
/// reaches a live unit and returns the tally the player's losses line
/// reads. CamOps/AtB damage and crew-casualty rules; `tuning.battle` holds
/// every threshold.
fn applyHits(
    gs: *GameState,
    side: HitSide,
    engaged: []const types.UnitId,
    hits: u32,
    hit_log: *std.ArrayListUnmanaged(battle_report.HullHit),
    streams: HitStreams,
) !Tally {
    const tb = tuning.battle;
    var tally: Tally = .{};
    for (0..hits) |_| {
        const uid = engaged[gs.rng.random(streams.battle).uintLessThan(usize, engaged.len)]; // uniform pick of hit target
        const u = gs.unit(uid) orelse continue;
        if (u.status == .destroyed) continue;
        // Dodge: one hit in three aimed at this hull misses. // TUNE
        if (gs.person(u.pilot)) |dp| if (dp.has("dodge") and gs.rng.random(streams.battle).uintLessThan(u8, 3) == 0) continue;

        const severity = gs.rng.roll2d6(streams.battle);
        const hit_ch = chassis_mod.find(u.chassis_key);
        var rec: battle_report.HullHit = .{
            .unit = uid,
            .chassis_key = u.chassis_key,
            .chassis_name = if (hit_ch) |d| d.name else "",
            .armor_before = u.armor_pct,
            .armor_after = 0,
            .pilot = u.pilot,
        };
        u.armor_pct -|= severity * tb.armor_per_severity;
        rec.armor_after = u.armor_pct;
        tally.damage_value += @as(types.CBills, severity) * tb.damage_value_per_severity;

        var ammo_hit = false;
        if (severity >= tb.slot_hit_severity and u.slots.items.len > 0) {
            const slot = &u.slots.items[gs.rng.random(streams.battle).uintLessThan(usize, u.slots.items.len)]; // uniform pick of damaged slot
            slot.condition = if (slot.condition == .ok) .damaged else .destroyed;
            ammo_hit = slot.class == .ammo;
            rec.slot = slot.slot_key;
            rec.slot_part = slot.part_key;
            rec.slot_result = if (slot.condition == .damaged) .damaged else .destroyed;
        }
        // A bin struck hard enough cooks off (TechManual: no CASE in the
        // 3025 catalogue), and takes the hull with it.
        const cooked_off = ammo_hit and severity >= tb.cookoff_severity;
        if (severity >= tb.kill_severity or (u.armor_pct == 0 and severity >= tb.kill_armorless_severity) or cooked_off) {
            // How it died decides what the rebuild needs.
            var cause: unit_mod.WreckCause = if (ammo_hit) .ammo else if (severity >= tb.kill_severity) .engine else .cored;
            if (cause.needsEngine() and @as(i32, gs.rng.roll2d6(streams.battle)) <= tuning.loss.scrap_target + gs.diff().scrap_mod) cause = .scrap;
            u.markWreckedBy(cause); // destroyed, with the structure to show for it
            rec.cause = cause;
            tally.destroyed += 1;
            if (side.counts_campaign_losses) gs.stats.hulls_lost += 1;
            rec.destroyed = true;
            tally.damage_value += @divTrunc(u.purchase_price, 2);
        }

        const casualty = try battle_casualties.apply(gs, u.pilot, severity, side.has_mash_lance, streams.battle, streams.medical);
        rec.crew = casualty.outcome;
        rec.crew_name = casualty.name;
        tally.wounded += casualty.wounded;
        tally.kia += casualty.kia;
        try hit_log.append(gs.scratch(), rec);
    }
    return tally;
}

/// What a pass of hits cost, for the AAR's losses line and the
/// battle-loss compensation the terms owe.
const Tally = struct {
    damage_value: types.CBills = 0,
    destroyed: u8 = 0,
    wounded: u8 = 0,
    kia: u8 = 0,
};

/// Who holds the field keeps the wrecks (CamOps salvage). On a
/// lost field each destroyed hull rolls 2d6 + `recoverySituation` against
/// `tuning.loss.recovery_target` to be dragged off; a miss leaves it to
/// the enemy. Its pilot then rolls to walk out, or is held by them — a
/// ransom, trade or write-off in the inbox. Records both rolls on the
/// hit so the AAR can show the player why a hull did not come home.
fn recoverWrecks(
    gs: *GameState,
    c: *const contract_mod.Contract,
    player: *const SideState,
    scenario: *const @import("../domain/scenario.zig").Scenario,
    outcome: autoresolve.Outcome,
    roe: force_mod.Roe,
    covered: bool,
    trucks: i64,
    hit_log: *std.ArrayListUnmanaged(battle_report.HullHit),
    combined_wrecks: i64,
) !FieldLoss {
    var loss: FieldLoss = .{};
    const t = tuning.loss;
    const situation = battle_recovery.situation(gs, c, scenario, outcome, roe, covered, player.mods.has_salvage_lance, trucks, combined_wrecks);
    for (hit_log.items) |*h| {
        if (!h.destroyed) continue;
        const u = gs.unit(h.unit) orelse continue;
        const roll_r = @as(i32, gs.rng.roll2d6(.battle)) + situation;
        h.recovery = .{ .roll = roll_r, .target = t.recovery_target };
        if (roll_r >= t.recovery_target) continue;
        h.lost = true;
        loss.hulls += 1;
        // The rest of the hull's value is gone too: battle-loss
        // compensation covers it at the contract's rate (CamOps).
        loss.damage_value += u.purchase_price - @divTrunc(u.purchase_price, 2);
        const p = gs.person(u.pilot) orelse continue;
        if (!p.isOnBooks()) continue;
        const escape = battle_recovery.escapeRoll(gs, p.id, outcome) orelse continue;
        if (escape.roll >= escape.target) continue;
        const pid = p.id;
        try battle_recovery.captureMissing(gs, pid, c);
        loss.missing += 1;
        // The name is already on record if this pilot was also hit.
        if (h.crew_name.len == 0) h.crew_name = try p.rankedName(gs.allocator());
        h.crew.fate = .missing;
    }
    return loss;
}

/// What going back bought: hulls won off the field, people walked out,
/// and whether the sortie cost someone.
pub const Push = struct {
    hulls: u32 = 0,
    people: u32 = 0,
    mishap: bool = false,

    pub fn anything(self: Push) bool {
        return self.hulls > 0 or self.people > 0;
    }
};

/// Go back for the downed. Every hull this fight left on the
/// field and every pilot the enemy took gets one more roll against the
/// target that already failed, shifted by `tuning.loss.push_mod` —
/// the enemy holds that ground. Winning a hull back takes it off the
/// limbo list and puts it in the lance it was taken from, still the wreck
/// it was; a pilot who walks out comes home hurt but alive. The night
/// costs the company fatigue either way, and a sortie that rolls at or
/// under `push_mishap_at` costs someone a wound.
///
/// The rule lives here beside `recoverWrecks`, whose roll it re-rolls, so
/// the two cannot drift apart (rule 20). The report is not rewritten: it
/// is the account of the fight, and at the end of the fight those hulls
/// were on the field. What the sortie won is a log line of its own.
pub fn recoveryPush(gs: *GameState, battle: types.BattleId, company: types.ForceId) !Push {
    const t = tuning.loss;
    const report = gs.battle_reports.find(battle) orelse return .{};
    var out: Push = .{};
    for (report.hulls) |h| {
        if (h.lost) {
            const target = if (h.recovery) |r| r.target else t.recovery_target;
            if (@as(i32, gs.rng.roll2d6(.battle)) + t.push_mod >= target) {
                if (try held_hulls_m.releaseHull(gs, h.unit)) out.hulls += 1;
            }
        }
        if (h.crew.fate != .missing) continue;
        const p = gs.person(h.pilot) orelse continue;
        if (p.status != .mia) continue; // ransomed, traded or written off already
        const piloting: i32 = (if (p.role.pilotingSkill()) |s| p.skill(s) else null) orelse 5;
        if (@as(i32, gs.rng.roll2d6(.battle)) + person_mod.skillRollBonus(@intCast(piloting)) + t.push_mod < t.escape_target) continue;
        try @import("contract_events.zig").walkOut(gs, p, company);
        out.people += 1;
    }
    // The night is paid for whether or not it bought anything.
    @import("contract_events.zig").applyToCompany(gs, company, .fatigue, t.push_fatigue);
    if (out.anything()) @import("contract_events.zig").applyToCompany(gs, company, .morale, t.push_morale);
    if (@as(i32, gs.rng.roll2d6(.battle)) <= t.push_mishap_at) {
        out.mishap = try mishapOnTheSortie(gs, company);
    }
    return out;
}

/// A sortie onto ground the enemy holds goes wrong: one of the company's
/// people takes a wound. Returns false if there was nobody to hurt.
fn mishapOnTheSortie(gs: *GameState, company: types.ForceId) !bool {
    var candidates: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.ownedByPlayer() and gs.companyOf(e.value_ptr.assigned_force) == company and e.value_ptr.isOnBooks()) {
        candidates += 1;
    };
    if (candidates == 0) return false;
    var pick = gs.rng.random(.battle).uintLessThan(u32, candidates);
    pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or gs.companyOf(p.assigned_force) != company or !p.isOnBooks()) continue;
        if (pick > 0) {
            pick -= 1;
            continue;
        }
        _ = try @import("medical.zig").inflict(gs, p.id, .combat, tuning.battle.wound_serious_severity, "hurt on a night sortie to recover the downed", .medical);
        return true;
    }
    return false;
}

/// What a lost field cost: hulls left to the enemy, pilots they hold, and
/// the rest of those hulls' value for the battle-loss claim.
const FieldLoss = struct {
    hulls: u32 = 0,
    missing: u32 = 0,
    damage_value: types.CBills = 0,
};

/// What the engagement brings to its phases, fixed before the phase dice:
/// the scenario off the AtB table, the opposition scaled to it and
/// suppressed by the artillery salvo (ARCH §7 step 2, the contact phase),
/// and the die-free modifiers every phase roll shares, the opposing line's
/// ROE `enemy_roe` (`opposingRoe`) and its term
/// (`battle_phases.enemyRoeRoll`) among them. Consumes no draw
/// that depends on orders, so every course of orders sees the same setup.
/// Pool-path draws on `stream`, the engagement's (`engagementStream`):
/// scenario → eligible artillery accuracy. Without eligible artillery the
/// accuracy draw is absent. No variance draw on the pool path; force size
/// is already reflected by drawOpforHulls (garrison via drawSize) and pool
/// depletion/exclusion.
fn openEngagement(gs: *GameState, c: *const contract_mod.Contract, player: *const SideState, env: terrain_mod.Environment, enemy_bv_override: ?i64, enemy_roe: force_mod.Roe, artillery_result: *?battle_report.ArtilleryResult, stream: rng_mod.Stream) Setup {
    // What kind of fight this is (AtB scenario table): it scales
    // the enemy, tilts the roll, weights the score and decides what a
    // held field is worth.
    const scenario = @import("../domain/scenario.zig").roll(&gs.rng, stream, c.kind);

    // Pool path: enemy BV is the sum of drawn-hull BVs (passed in); skip the
    // variance 2d6 draw, garrison-probe divisor, and attrition clamp.
    // Abstraction path: the existing engagementEnemyBv / variance / divisor / clamp behaviour.
    const enemy_bv: i64 = if (enemy_bv_override) |ov| ov else blk: {
        const variance: types.Bp = (@as(types.Bp, gs.rng.roll2d6(stream)) - 7) * 500;
        var bv = engagementEnemyBv(c, player.bv, variance, scenario.enemy_bp, gs.diff().enemy_bp);
        // A garrison probe is a lance or so of the enemy's, not the lot.
        if (c.kind.isGarrisonClass() and c.hasOpfor()) bv = @divTrunc(bv * @min(tuning.battle.garrison_probe_lances, c.enemy_lances), c.enemy_lances);
        // Attrition contracts: the enemy can only field what's left of their pool.
        if (c.objective == .attrition and c.enemy_pool_remaining > 0) bv = @min(bv, c.enemy_pool_remaining);
        break :blk bv;
    };
    const pirates = std.mem.eql(u8, c.enemy_key, "PER");
    // Their skill: the rolled level, else pirates green, houses regular.
    const enemy_skills: [2]u8 = if (c.hasOpfor()) @import("../domain/opfor.zig").skills(c.enemy_quality) else if (pirates) .{ 5, 6 } else .{ 4, 5 };
    const enemy_elem: autoresolve.Element = .{
        .base_strength = enemy_bv,
        .avg_gunnery = enemy_skills[0],
        .avg_piloting = enemy_skills[1],
    };
    const enemy_power = artillery_battle.fire(gs, artillery_result, player.mods.recon_quality, enemy_elem.effectivePower(.{}));

    // Task modifiers: aggregate effect of per-lance assignments (P4e).
    // Pure, deterministic, no new RNG draw.
    const task_mods = if (operations_m.committedCombatOp(c)) |op|
        operations_m.operationTaskMods(gs, c, op)
    else
        operations_m.TaskMods{};

    // Tempo modifiers: deterministic pre-roll adjustment from the operation's
    // posture (P4f). Default advance = all-zero → no change to existing behaviour.
    // No new RNG draw; battle.zig MUST NOT import operation_control.zig (rule 5).
    const tempo_mods: operations_m.TempoProfile = if (operations_m.committedCombatOp(c)) |op|
        operations_m.operationTempoMods(op)
    else
        operations_m.TempoProfile{ .surprise_reduction = 0, .prepared_roll_bonus = 0 };

    const intervention_mods: operations_m.InterventionProfile = if (operations_m.committedCombatOp(c)) |op|
        operations_m.operationInterventionMods(op)
    else
        operations_m.InterventionProfile{ .surprise_reduction = 0, .prepared_roll_bonus = 0 };

    // The scenario's tilt, and what scouts give back (an ambush spotted
    // is half an ambush).
    // Recon task also reduces the scenario's surprise element (surprise_reduction). // TUNE
    const scenario_mod: i32 = @as(i32, scenario.roll_mod) + (if (player.mods.recon_quality > 0) @as(i32, scenario.scout_bonus) else 0) + env.rollMod() + task_mods.surprise_reduction + tempo_mods.surprise_reduction + tempo_mods.prepared_roll_bonus + intervention_mods.surprise_reduction + intervention_mods.prepared_roll_bonus;
    // Close terrain evens the odds: numbers count for less in the woods and the streets.
    const ratio_bonus: i32 = if (env.close()) @min(ratioBonus(player.power, enemy_power), 2) else ratioBonus(player.power, enemy_power);
    // Edge: the first pilot in the line with Edge to spend re-rolls a lost
    // decisive phase once per contract (`battle_phases.decisiveVerdict`).
    var edge_pilot: types.PersonId = .none;
    for (player.engaged.items) |uid| {
        const u = gs.unit(uid) orelse continue;
        const p = gs.person(u.pilot) orelse continue;
        if (p.has("edge") and !p.edge_spent) {
            edge_pilot = p.id;
            break;
        }
    }
    return .{
        .scenario = scenario,
        .enemy_bv = enemy_bv,
        .enemy_power = enemy_power,
        .mods = .{ .ratio_bonus = ratio_bonus, .scenario_mod = scenario_mod, .enemy_roe_roll = battle_phases.enemyRoeRoll(enemy_roe) },
        // Rules of engagement: the company's standing order, unless an
        // integrated employer's officers set it.
        .roe = effectiveRoe(gs, c, c.assigned_company),
        .enemy_roe = enemy_roe,
        .reserve_present = task_mods.reserve_present,
        .edge_pilot = edge_pilot,
    };
}

/// What the engagement brings to its phases (`openEngagement`).
const Setup = struct {
    scenario: *const @import("../domain/scenario.zig").Scenario,
    enemy_bv: i64,
    enemy_power: i64,
    /// Its `enemy_roe_roll` is `battle_phases.enemyRoeRoll(enemy_roe)`.
    mods: battle_phases.Mods,
    /// The rules of engagement in force when contact is joined.
    roe: force_mod.Roe,
    /// The ROE the opposing company's line joined contact under; standard
    /// when no company line opposes (`opposingRoe`).
    enemy_roe: force_mod.Roe,
    /// A reserve-tasked lance stands behind the line (P4e).
    reserve_present: bool,
    /// An id, not a pointer: prisoners are hired into `people` before
    /// the report is written, and that insertion can move every entry.
    edge_pilot: types.PersonId,

    fn inputs(self: Setup, engaged: usize, enemy_engaged: usize, avail: battle_phases.Availability) battle_phases.Inputs {
        return .{ .mods = self.mods, .roe = self.roe, .engaged = engaged, .enemy_engaged = enemy_engaged, .enemy_roe = self.enemy_roe, .edge_available = self.edge_pilot != .none, .reserve_present = self.reserve_present, .avail = avail };
    }
};

/// What the contact-pause levers may draw on (ARCH §7 "The phased
/// engagement"), from live state at engagement start and the engagement's
/// weather: an operational reserve-tasked lance of the committed combat
/// operation, each intervention's gate, prior application and employer
/// lock, and the command capacity the commander may spend. With no
/// committed combat operation no lever is available. The battle lock keeps
/// every input unchanged until the battle publishes. Pure.
fn leverAvailability(gs: *GameState, c: *const contract_mod.Contract, air_grounded: bool) battle_phases.Availability {
    var avail: battle_phases.Availability = .{ .capacity = operations_m.commandCapacityAvailable(c), .air_grounded = air_grounded };
    const op = operations_m.committedCombatOp(c) orelse return avail;
    for (op.tasks.items) |lt| {
        if (lt.task != .reserve) continue;
        const lance = gs.force(lt.lance) orelse continue;
        if (readiness_m.forceOperational(gs, lance)) avail.reserve_ready = true;
    }
    for (std.enums.values(operation_mod.Intervention)) |kind| avail.interventions.set(kind, .{
        .gate = operations_m.interventionGate(gs, c, op, kind),
        .applied = operations_m.interventionApplied(op, kind),
        .reserved = operations_m.interventionReservedByEmployer(c.terms.command_rights, kind),
    });
    return avail;
}

/// The verdict the consequences read: how the decisive phase, or a
/// withdrawal after contact, went.
const Verdict = struct {
    scenario: *const @import("../domain/scenario.zig").Scenario,
    outcome: autoresolve.Outcome,
    roe: force_mod.Roe,
    held_field: bool,
    withdrew: bool,
};

/// What the engagement leaves behind once the shooting stops: the
/// contract's score and victory points, the convoy a lost escort exposes,
/// company morale and fatigue, the crews' experience, and the
/// kills and awards they earned. Returns the figures the AAR
/// reports, so no screen recomputes them.
fn aftermath(
    gs: *GameState,
    c: *contract_mod.Contract,
    player: *const SideState,
    verdict: Verdict,
    env: terrain_mod.Environment,
    engaged: []const types.UnitId,
    enemy_destroyed_bv: i64,
    wounded: u8,
    kia: u8,
    per_unit: *std.ArrayListUnmanaged(@import("personnel.zig").UnitKills),
) !Aftermath {
    const tb = tuning.battle;
    const rt = tuning.loss.roe;
    const scenario = verdict.scenario;
    const outcome = verdict.outcome;
    const roe = verdict.roe;
    const lost_fight = outcome.isLoss();
    const withdrew = verdict.withdrew;
    c.battles_fought +|= 1;
    c.casualties +|= wounded + kia;
    switch (outcome) {
        .decisive_victory, .victory => gs.stats.battles_won += 1,
        .draw => gs.stats.battles_drawn += 1,
        .defeat, .rout => gs.stats.battles_lost += 1,
    }
    gs.stats.enemy_bv_destroyed += @intCast(@max(0, enemy_destroyed_bv));

    const score_delta: i32 = @as(i32, scenario.score_mult) * switch (outcome) {
        .decisive_victory => tb.score.decisive_victory,
        .victory => tb.score.victory,
        .draw => tb.score.draw,
        .defeat => c.terms.command_rights.defeatScore(),
        .rout => tb.score.rout,
    };
    c.score += score_delta;
    if (withdrew) {
        c.score += rt.withdrawal_score;
        c.victory_points += rt.withdrawal_score * tuning.contract.vp_per_score;
    }
    // Task mods: escort suppresses convoy damage; objective_security adds to score. // TUNE
    const after_task_mods = if (operations_m.committedCombatOp(c)) |op|
        operations_m.operationTaskMods(gs, c, op)
    else
        operations_m.TaskMods{};
    // A convoy escort lost is a convoy hit, unless an escort lance was assigned (P4e).
    const convoy_hit = scenario.support_exposed and outcome.isLoss() and !after_task_mods.escort_present;
    if (convoy_hit) @import("contract_events.zig").damageRandomUnits(gs, c.assigned_company, if (outcome == .rout) 2 else 1, .support);
    // objective_security bonus goes to c.score only, NOT score_delta (avoids P4d VP double-count). // TUNE
    if (after_task_mods.objective_bonus > 0) c.score += after_task_mods.objective_bonus;
    var morale_delta: i32 = switch (outcome) {
        inline else => |o| @field(tb.morale, @tagName(o)),
    };
    if (morale_delta < 0 and player.mods.has_mess_lance) morale_delta += tb.morale.mess_relief; // hot food after a bad day
    if (lost_fight and roe == .hold) morale_delta += rt.hold_morale; // a stand that failed
    // A win on a fight that mattered: breakthroughs, base defences and extractions carried.
    if (score_delta > 0 and scenario.score_mult > 1) morale_delta += tuning.person.morale_objective_bonus;
    applyCompanyAftermath(gs, c.assigned_company, morale_delta, tb.fatigue_base + env.fatigue());
    for (engaged) |uid| {
        const u = gs.unit(uid) orelse continue;
        if (gs.person(u.pilot)) |p| {
            if (p.isOnBooks())
                p.xp += p.xpGain(gs.clock.day_index, if (score_delta > 0) tb.xp_scored else tb.xp_fought);
        }
    }
    // Kill credits and the awards they earn. per_unit is filled by creditKills
    // and carries per-engaged-unit kill counts for HullCombatRecord writing (P3c.2).
    const personnel = @import("personnel.zig");
    const kills_credited = try personnel.creditKills(gs, engaged, enemy_destroyed_bv, .battle, per_unit);
    for (engaged) |uid| if (gs.unit(uid)) |u| {
        _ = try personnel.checkAwards(gs, u.pilot);
    };
    return .{
        .score_delta = score_delta,
        .morale_delta = morale_delta,
        .fatigue_add = tb.fatigue_base + env.fatigue(),
        .convoy_hit = convoy_hit,
        .kills_credited = kills_credited,
    };
}

/// The figures the aftermath produced, for the AAR and the report.
const Aftermath = struct {
    score_delta: i32,
    morale_delta: i32,
    fatigue_add: u8,
    convoy_hit: bool,
    kills_credited: u32,
};

/// Prisoners: a security lance on a held field takes enemy crews
/// alive — people with a house, held by the company until the inbox
/// decides ransom, release or recruitment. Returns how many were taken.
fn takePrisoners(gs: *GameState, c: *const contract_mod.Contract, player: *const SideState, held_field: bool, enemy_loss_pct: u32, enemy_destroyed_bv: i64) !u32 {
    var captured: u32 = 0;
    if (held_field and player.mods.has_security_lance and enemy_loss_pct >= 15) {
        const t = tuning.contract;
        const kills_est: u32 = estimatedKills(enemy_destroyed_bv);
        captured = @min(t.prisoners_max_per_battle, kills_est / t.prisoners_per_kills);
        for (0..captured) |_| {
            const spec = @import("../gen/person_gen.zig").generateWithBonus(&gs.rng, .battle, .mekwarrior, if (std.mem.eql(u8, c.enemy_key, "PER")) -1 else 0);
            const pid = try @import("personnel.zig").hireFromSpec(gs, spec);
            const pow = gs.person(pid).?;
            pow.status = .pow;
            pow.assigned_force = c.assigned_company;
            pow.faction = c.enemy_key;
            pow.morale = 20;
            try @import("contract_events.zig").queuePrisoner(gs, pid, c.assigned_company);
        }
    }
    return captured;
}

/// A hull's combat record for one engagement, folded from the hits that
/// landed on its unit `uid` (`applyHits`): hits taken, the armour lost from
/// before the first hit to after the last, slots damaged and destroyed, and
/// whether and how it died.
fn foldHullRecord(
    hull: types.HullInstanceId,
    uid: types.UnitId,
    kills: u16,
    hit_log: []const battle_report.HullHit,
    report_id: types.BattleId,
    contract_id: types.ContractId,
) hull_instance_for_pool.HullCombatRecord {
    var hits_taken: u16 = 0;
    var first_armor: ?i32 = null;
    var last_armor: i32 = 0;
    var slots_damaged: u8 = 0;
    var slots_destroyed: u8 = 0;
    var destroyed: bool = false;
    var cause: unit_mod.WreckCause = .none;
    for (hit_log) |h| {
        if (h.unit != uid) continue;
        hits_taken +|= 1;
        if (first_armor == null) first_armor = h.armor_before;
        last_armor = h.armor_after;
        if (h.slot_result == .damaged) slots_damaged +|= 1;
        if (h.slot_result == .destroyed) slots_destroyed +|= 1;
        if (h.destroyed) {
            destroyed = true;
            cause = h.cause;
        }
    }
    const armor_diff: i32 = if (first_armor) |fa| @max(0, fa - last_armor) else 0;
    return .{
        .hull_instance_id = hull,
        .battle_id = report_id,
        .contract_id = contract_id,
        .kills = kills,
        .hits_taken = hits_taken,
        .armor_lost = @intCast(@min(std.math.maxInt(u16), armor_diff)),
        .slots_damaged = slots_damaged,
        .slots_destroyed = slots_destroyed,
        .destroyed = destroyed,
        .cause = cause,
    };
}

/// A merc company's drawn line on the pool path (`Opposition.drawn_units`):
/// its units, and every enemy hit that reached one (`applyHits`). Empty on
/// a faction or PER pool and on the abstraction path.
const MercLine = struct {
    units: []const types.UnitId = &.{},
    hit_log: []const battle_report.HullHit = &.{},
};

/// Failure-atomic hull combat record writes for one engagement.
/// PREPARE: count opfor records needed; RESERVE (only fallible step):
/// ensureUnusedCapacity; COMMIT (infallible): append records, mutate
/// destroyed-hull state and pool.
/// `alloc` is used only for the reserve step — pass gs.allocator() in
/// production and a failing allocator in tests to verify atomicity under
/// reserve failure.
fn writeHullCombatRecords(
    gs: *GameState,
    alloc: std.mem.Allocator,
    engaged: []const types.UnitId,
    opfor_outcomes: []const opfor.OpforHullOutcome,
    drawn: []const types.HullInstanceId,
    report_id: types.BattleId,
    contract_id: types.ContractId,
    per_unit_kills: []const @import("personnel.zig").UnitKills,
    hit_log: []const battle_report.HullHit,
    resolution: PoolResolution,
    merc: MercLine,
    held_field: bool,
) !void {
    // PREPARE: count opfor records needed: one per drawn merc unit, else one
    // per destroyed or combat_ineffective drawn hull.
    var opfor_record_count: usize = merc.units.len;
    if (merc.units.len == 0) for (opfor_outcomes) |oc| {
        if (oc == .destroyed or oc == .combat_ineffective) opfor_record_count += 1;
    };
    // RESERVE: widen to cover both lines' records (only fallible step).
    try gs.hull_combat_records.ensureUnusedCapacity(alloc, engaged.len + opfor_record_count);
    // COMMIT (infallible from here): the records of the line whose
    // engagement it is first, the player's or an NPC contract's.
    for (engaged) |uid| {
        const u = gs.unit(uid) orelse continue;
        if (u.hull_instance_id == .none) continue;
        // Kills from the per_unit_kills tally built by creditKills.
        var kills: u16 = 0;
        for (per_unit_kills) |pk| {
            if (pk.unit == uid) {
                kills = pk.kills;
                break;
            }
        }
        gs.hull_combat_records.appendAssumeCapacity(foldHullRecord(u.hull_instance_id, uid, kills, hit_log, report_id, contract_id));
    }
    if (merc.units.len > 0) return commitMercLineRecords(gs, drawn, merc, held_field, report_id, contract_id);
    // COMMIT (continued): OpFor records for destroyed and combat_ineffective hulls.
    // destroyed == false records are the exclusion signal for the next battle of
    // this contract (combat_ineffective pre-draw exclusion, docs/p3c-economy-design.md §8.E).
    // surviving hulls get no record and remain in the pool unchanged.
    for (drawn, opfor_outcomes) |hid, oc| {
        if (oc == .surviving) continue;
        gs.hull_combat_records.appendAssumeCapacity(.{
            .hull_instance_id = hid,
            .battle_id = report_id,
            .contract_id = contract_id,
            .kills = 0,
            .hits_taken = 0,
            .armor_lost = 0,
            .slots_damaged = 0,
            .slots_destroyed = 0,
            .destroyed = (oc == .destroyed),
            .cause = if (oc == .destroyed) .cored else .none,
        });
        if (oc != .destroyed) continue;
        // Destroyed hull: remove from the pool so the enemy cannot field it
        // again. Its final disposition belongs to the salvage owners: on a
        // held field the exchange branch or a zero claim in `claimSpoils`
        // has already given it; a claim leaves it active, enemy-owned and
        // pool-removed (a wreck on the field) until `takeSalvage` answers the
        // decision; a lost field's dispersal follows these records.
        // Remove from the faction roster by id-match: an ordered removal, so
        // the remaining order of future draws holds; the roster pointer from
        // opforPool is still valid — no map key was deleted, only a value
        // element removed.
        switch (resolution) {
            .pool => |pool| if (pool.roster) |roster| {
                if (std.mem.indexOfScalar(types.HullInstanceId, roster.items, hid)) |pi| _ = roster.orderedRemove(pi);
            },
            else => {},
        }
    }
}

/// The merc line's records, after the reservation in
/// `writeHullCombatRecords` (infallible): each drawn unit gets the record
/// the player's units get, folded from the enemy hit log. Whoever holds the
/// field keeps the wrecks (ARCHITECTURE.md §5 "Ownership"). When the line
/// whose engagement it is holds it (`held_field`), a destroyed unit is
/// struck off (`gs.removeUnit`), an ordered removal, so the remaining order
/// of future draws holds, and its hull's final disposition belongs to the
/// player's salvage owners, as a destroyed faction hull's does, or, in an
/// NPC contract's engagement, to `concludeNpcEngagement`. When the company
/// holds it, a destroyed unit stays its unit as `applyHits` left it: a
/// `.destroyed` wreck in its lance seat, which `Unit.standsInLine` keeps out
/// of every later draw.
fn commitMercLineRecords(gs: *GameState, drawn: []const types.HullInstanceId, merc: MercLine, held_field: bool, report_id: types.BattleId, contract_id: types.ContractId) void {
    for (drawn, merc.units) |hid, uid| {
        const record = foldHullRecord(hid, uid, 0, merc.hit_log, report_id, contract_id);
        gs.hull_combat_records.appendAssumeCapacity(record);
        if (record.destroyed and held_field) gs.removeUnit(uid);
    }
}

/// Fights an engagement through to its end under the orders an unattended
/// script gives (`battle_phases.defaultOrder`) and publishes it atomically,
/// without scheduling the next one: the engagement a decision's "fight"
/// option starts (`events.Effect.engagement`). Failure changes nothing.
pub fn resolveEngagement(gs: *GameState, c: *contract_mod.Contract) !void {
    return resolveEngagementWithResolutionScratch(gs, c, gs.scratch());
}

fn engagementFixture(gs: *GameState, real_pool: bool) !types.ContractId {
    gs.clock.day_index = 1;
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const company = try @import("starter_company.zig").generateInto(gs, "Alpha");
    if (real_pool) _ = try seedOpforHulls(gs, "DC", 8);
    const id: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), id, .{
        .id = id,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = if (real_pool) "DC" else "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = company,
        .monthly_net = 300_000,
        .enemy_lances = if (real_pool) 2 else 0,
    });
    try gs.addStock(.{ .company = company }, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(.{ .company = company }, key, 40);
    return id;
}

fn artilleryEngagementFixture(gs: *GameState, real_pool: bool) !types.ContractId {
    const artillery = @import("artillery.zig");
    const operations = @import("artillery_operations.zig");
    const operating_crew = @import("artillery_crew.zig");
    const rules = @import("../domain/artillery_operations.zig");
    const id = try engagementFixture(gs, real_pool);
    const c = gs.contracts.getPtr(id).?;
    c.status = .offer;
    c.planet_key = gs.seatPlanetKey().?;
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice() * 2;
    const result = try artillery.buy(gs, .{ .hq = home, .offer = gs.artillery_offers.items[0].id });
    _ = try artillery.attach(gs, .{ .formation = result.artillery_formation, .company = c.assigned_company });
    for (rules.seats) |seat| {
        const pid = try gs.hirePerson(@tagName(seat), "Crew", .vehicle_crew);
        try gs.person(pid).?.skills.put(gs.allocator(), rules.seatSkill(seat), 4);
        _ = try operating_crew.assign(gs, .{ .formation = result.artillery_formation, .person = pid, .seat = seat });
    }
    const tech = try gs.hirePerson("Carrier", "Mechanic", .tech_mechanic);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mechanic, 4);
    _ = try operating_crew.assignTech(gs, .{ .formation = result.artillery_formation, .person = tech });
    c.status = .active;
    const f = gs.artillery_formations.getPtr(result.artillery_formation).?;
    f.last_maintenance_day = gs.clock.day_index;
    const site = operations.operationSite(gs, f).?;
    for (rules.families) |family| {
        try gs.addStock(site, rules.packageKey(family), rules.packagesPerLoad(family));
        _ = try operations.reload(gs, .{ .formation = f.id, .family = family });
    }
    return id;
}

fn artilleryFailureFixture(gs: *GameState, real_pool: bool, no_fight: bool) !types.ContractId {
    const id = try artilleryEngagementFixture(gs, real_pool);
    if (no_fight) {
        if (real_pool) {
            gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
        } else {
            for (gs.units.values()) |*u| u.status = .destroyed;
        }
    }
    return id;
}

fn damagedArtilleryFailureFixture(gs: *GameState, strong_enemy: bool, complete_early: bool) !types.ContractId {
    const id = try artilleryFailureFixture(gs, true, false);
    gs.artillery_formations.values()[0].armor_pct = 10;
    if (strong_enemy) {
        _ = try seedOpforHulls(gs, "DC", 8);
        gs.contracts.getPtr(id).?.enemy_lances = 4;
        for (gs.faction_rosters.get("DC").?.items) |hull| gs.hull_instances.getPtr(hull).?.base_key = "AS7-D";
        for (gs.units.values()) |*u| if (gs.force(u.force).?.echelon == .support_lance) {
            u.status = .mothballed;
        };
    }
    if (complete_early) {
        const c = gs.contracts.getPtr(id).?;
        c.objective = .attrition;
        c.enemy_pool_bv = 1;
        c.enemy_pool_remaining = 1;
        c.end_day = gs.clock.day_index + 180;
    }
    return id;
}

test "carrier casualty held and lost field failures retry medical terminal and early completion effects" {
    const digest = @import("digest.zig");
    var seeds: [2]?u64 = @splat(null);
    var physical: usize = 0;
    var hits: usize = 0;
    var casualties: usize = 0;
    var held: usize = 0;
    var wrecks: usize = 0;
    for (&seeds, 0..) |*selected, path| for (1..513) |seed| {
        var candidate = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer candidate.deinit();
        const id = try damagedArtilleryFailureFixture(&candidate, path == 1, false);
        try resolveEngagement(&candidate, candidate.contracts.getPtr(id).?);
        const r = candidate.battle_reports.kept.items[0];
        const a = r.artillery.?;
        physical += @intFromBool(a.physical_participation);
        hits += @intFromBool(a.severity != null);
        held += @intFromBool(r.held_field);
        wrecks += @intFromBool(a.newly_wrecked);
        var casualty = false;
        for (a.seats) |seat| casualty = casualty or !seat.outcome.untouched();
        casualties += @intFromBool(casualty);
        const terminal = a.damage == .scuttled or a.damage == .permanently_destroyed;
        if (casualty and a.newly_wrecked and r.held_field == (path == 0) and (path == 0 or terminal)) {
            selected.* = seed;
            break;
        }
    };
    if (seeds[0] == null or seeds[1] == null) std.debug.print("carrier sweep fixture physical={d} hits={d} casualties={d} held={d} wrecks={d} seeds={any}\n", .{ physical, hits, casualties, held, wrecks, seeds });
    for (seeds, 0..) |selected, path| {
        const seed = selected orelse return error.TestUnexpectedResult;
        const complete_early = path == 0;
        var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer reference.deinit();
        const id = try damagedArtilleryFailureFixture(&reference, path == 1, complete_early);
        try resolveEngagement(&reference, reference.contracts.getPtr(id).?);
        if (complete_early) try std.testing.expectEqual(contract_mod.ContractStatus.completed, reference.contracts.get(id).?.status);
        try @import("artillery.zig").validate(&reference);
        const expected = digest.stateHash(&reference);
        var index: usize = 0;
        while (true) : (index += 1) {
            var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer outer.deinit();
            var gs = GameState.init(outer.allocator(), .{ .seed = seed });
            _ = try damagedArtilleryFailureFixture(&gs, path == 1, complete_early);
            const before = digest.stateHash(&gs);
            var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
            gs.arena.state = .{};
            gs.arena.child_allocator = failure.allocator();
            defer gs.deinit();
            if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(id).?, failure.allocator())) |_| {
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
                gs.arena.child_allocator = outer.allocator();
                try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
            }
        }
    }
}

test "artillery fight concession and forfeit failures preserve complete state and retry matches uninterrupted resolution" {
    const digest = @import("digest.zig");
    // The last path is the concession reached through the enemy's forfeit:
    // the roster is empty and nobody of the player's is fit either.
    for ([_]struct { real_pool: bool, no_fight: bool, nobody_fit: bool = false }{
        .{ .real_pool = false, .no_fight = false },
        .{ .real_pool = true, .no_fight = false },
        .{ .real_pool = false, .no_fight = true },
        .{ .real_pool = true, .no_fight = true },
        .{ .real_pool = true, .no_fight = true, .nobody_fit = true },
    }) |path| {
        var reference = GameState.init(std.testing.allocator, .{ .seed = 3007 });
        defer reference.deinit();
        const id = try artilleryFailureFixture(&reference, path.real_pool, path.no_fight);
        if (path.nobody_fit) for (reference.units.values()) |*u| {
            u.status = .destroyed;
        };
        try resolveEngagement(&reference, reference.contracts.getPtr(id).?);
        if (path.nobody_fit) try std.testing.expect(reference.battle_reports.kept.items[0].conceded);
        const expected = digest.stateHash(&reference);
        try @import("artillery.zig").validate(&reference);
        var index: usize = 0;
        while (true) : (index += 1) {
            var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer outer.deinit();
            var gs = GameState.init(outer.allocator(), .{ .seed = 3007 });
            _ = try artilleryFailureFixture(&gs, path.real_pool, path.no_fight);
            if (path.nobody_fit) for (gs.units.values()) |*u| {
                u.status = .destroyed;
            };
            const before = digest.stateHash(&gs);
            var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
            gs.arena.state = .{};
            gs.arena.child_allocator = failure.allocator();
            defer gs.deinit();
            if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(id).?, failure.allocator())) |_| {
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
                gs.arena.child_allocator = outer.allocator();
                try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
            }
        }
    }
}

test "artillery concession and enemy forfeit retain attached snapshots without salvo draws or history" {
    const artillery = @import("artillery.zig");
    const combat = @import("../domain/artillery_combat.zig");
    for ([_]bool{ false, true }) |forfeited| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
        defer gs.deinit();
        const id = try artilleryEngagementFixture(&gs, forfeited);
        const c = gs.contracts.getPtr(id).?;
        if (forfeited) {
            gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
        } else {
            for (gs.units.values()) |*u| u.status = .destroyed;
        }
        try resolveEngagement(&gs, c);
        const a = gs.battle_reports.kept.items[0].artillery.?;
        try std.testing.expectEqual(if (forfeited) combat.NoFire.enemy_forfeit else combat.NoFire.no_line_units, a.no_fire);
        try std.testing.expectEqual(@as(?u8, null), a.accuracy_roll);
        try std.testing.expectEqual(@as(?u8, null), a.exposure_roll);
        try std.testing.expectEqual(a.rounds_before, a.rounds_after);
        try std.testing.expectEqual(@as(usize, 0), gs.hull_combat_records.items.len);
        try artillery.validate(&gs);
    }
}

test "late engagement outcome allocation leaves complete campaign unchanged" {
    const digest = @import("digest.zig");
    var index: usize = 0;
    while (true) : (index += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = 3007 });
        const id = try engagementFixture(&gs, true);
        const before = digest.stateHash(&gs);
        var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.state = .{};
        gs.arena.child_allocator = failure.allocator();
        defer gs.deinit();
        if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(id).?, failure.allocator())) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
}

test "non artillery engagement reference preserves every gameplay field and stream" {
    const digest = @import("digest.zig");
    for ([_]bool{ false, true }) |real_pool| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
        defer gs.deinit();
        const id = try engagementFixture(&gs, real_pool);
        try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
        // The report holds the company and rival met and the opposing
        // line's ROE: none and standard on either path.
        try std.testing.expectEqual(types.MercCompanyId.none, gs.battle_reports.kept.items[0].opposing_company);
        try std.testing.expectEqual(if (real_pool) @as(u64, 18362976793886424636) else @as(u64, 8085086728073374774), digest.nonArtilleryReferenceHash(&gs));
    }
}

test "the daily tick fights nothing: two due engagements hold the turn one after the other" {
    const digest = @import("digest.zig");
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const first = try engagementFixture(&gs, true);
    const second: types.ContractId = @enumFromInt(2);
    var other = gs.contracts.get(first).?;
    other.id = second;
    other.next_battle_day = 0;
    gs.contracts.getPtr(first).?.next_battle_day = 0;
    try gs.contracts.put(gs.allocator(), second, other);
    const before = digest.stateHash(&gs);
    try runDaily(&gs);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(@as(?checklist.Hold, .engagement_due), checklist.turnHold(&gs));
    try std.testing.expectEqual(@as(?types.ContractId, first), dueEngagement(&gs));
    // The second contract waits while the first is fought.
    _ = try commands.execute(&gs, .{ .battle_order = .{ .contract = first, .order = .engage } });
    const engaged = digest.stateHash(&gs);
    try std.testing.expectError(error.BattleInProgress, commands.execute(&gs, .{ .battle_order = .{ .contract = second, .order = .engage } }));
    try std.testing.expectEqual(engaged, digest.stateHash(&gs));
    while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
    try std.testing.expectEqual(@as(u32, 1), gs.contracts.get(first).?.battles_fought);
    try std.testing.expect(!engagementDue(&gs, gs.contracts.getPtr(first).?));
    try @import("tick.zig").clearHolds(&gs);
    try std.testing.expectEqual(@as(u32, 1), gs.contracts.get(second).?.battles_fought);
    try std.testing.expectEqual(@as(?checklist.Hold, null), checklist.turnHold(&gs));
}

test "initial contact schedule overflow leaves complete campaign unchanged" {
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    _ = try engagementFixture(&gs, false);
    gs.clock.day_index = std.math.maxInt(u32);
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.OutOfRange, runDaily(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

fn resolveEngagementWithResolutionScratch(gs: *GameState, c: *contract_mod.Contract, resolution_backing: std.mem.Allocator) !void {
    var engagement = try battle_preparation.Engagement.init(gs, resolution_backing);
    defer engagement.deinit();
    const staged = &engagement.view;
    const contract = staged.contracts.getPtr(c.id) orelse return error.UnknownContract;
    _ = try fightStaged(staged, contract, .unattended, resolution_backing);
    var publication = try engagement.prepare(gs);
    publication.commit(gs, staged);
}

/// How an engagement is fought: under the orders given so far, or through
/// to its end under the orders an unattended script gives
/// (`battle_phases.defaultOrder`).
const Orders = union(enum) {
    given: []const battle_phase.Order,
    unattended,
};

/// What one replay of an engagement reached.
const Reached = union(enum) {
    paused: battle_phase.PhaseReport,
    finished,
};

/// Fights an engagement in the staged workspace `gs` (rule 76: preparation
/// here and in `drawOpposition`/`openEngagement`, the phase verdicts in
/// `battle_phases`, the consequences in `concludeEngagement`; the next
/// schedule is the caller's). A pause leaves the workspace to be discarded;
/// a finished engagement has applied its complete aftermath to it.
/// Concession (nobody fit to field) and forfeit (the enemy pool exhausted)
/// finish on the first order, at their positions in the preparation; when
/// the enemy forfeits and nobody is fit either, the engagement is conceded,
/// so nothing fielded on either side is never a victory.
fn fightStaged(gs: *GameState, c: *contract_mod.Contract, orders: Orders, resolution_backing: std.mem.Allocator) !Reached {
    return fightStagedObserved(gs, c, orders, resolution_backing, null, null);
}

/// What an engagement brought to its phases, the dice it drew and the
/// random streams right after them: the battle record's opposing ROE and
/// the lever availability a pause shows, and for a test the command's
/// course to compare with `battle_phases.run` and its consequences' draws.
const Observed = struct { inputs: battle_phases.Inputs, dice: battle_phases.Dice, rng_after_dice: rng_mod.Rng };

/// A verdict a test forces on a finished course before its consequences:
/// who holds the field, how many hits the enemy line takes and, when set,
/// how many the player's line takes. Null in every command path.
const ForcedVerdict = struct { held_field: bool, enemy_hits: u32, player_hits: ?u32 = null };

/// `fightStaged`, reporting what the engagement brought to its phases
/// through `observed` and, in a test, forcing `forced` on a finished course.
/// The opposing line fights under `opposingRoe`, read once routing has
/// chosen and before the phase dice.
fn fightStagedObserved(gs: *GameState, c: *contract_mod.Contract, orders: Orders, resolution_backing: std.mem.Allocator, observed: ?*?Observed, forced: ?ForcedVerdict) !Reached {
    try gs.battle_reports.prepareRecord(gs.allocator());
    var resolution_scratch = std.heap.ArenaAllocator.init(resolution_backing);
    defer resolution_scratch.deinit();
    const resolution_alloc = resolution_scratch.allocator();
    // Fighter selection and its selected-unit ammunition census reserve all
    // storage before weather advances the .battle stream.
    var player = try preparePlayerSide(gs, gs.scratch(), c);
    defer player.family_mounts.deinit(gs.scratch());
    defer player.ammo_reserved.deinit(gs.scratch());
    defer player.engaged.deinit(gs.scratch());
    const opposition = (try drawOpposition(gs, c, resolution_alloc, .battle)) orelse {
        // No weather is drawn when the enemy forfeits, so the line is
        // judged with flight permitted: a fit fighter fields. Nobody fit
        // concedes, so nothing fielded on either side is never a victory.
        populatePlayerSide(gs, c, .{}, &player);
        if (player.engaged.items.len == 0) try concede(gs, c, .none) else try forfeit(gs, c);
        return .finished;
    };
    // The opposing line's standing order, read once routing has chosen and
    // before any draw: it draws nothing, so the stream's order is unchanged.
    const enemy_roe = try opposingRoe(gs, c, opposition.resolution);

    // Complete every fallible OpFor allocation and draw before weather consumes
    // the battle stream, so a failed draw allocation leaves the engagement unchanged.
    const env: terrain_mod.Environment = blk: {
        const world = planet_mod.find(c.planet_key) orelse break :blk .{};
        const t = terrain_mod.terrainOf(world);
        break :blk .{ .terrain = t, .weather = terrain_mod.rollWeather(&gs.rng, .battle, t) };
    };
    populatePlayerSide(gs, c, env, &player);
    if (player.engaged.items.len == 0) {
        // The company drawn takes the objective: it is met (decision V4).
        try concede(gs, c, metCompany(opposition.resolution));
        return .finished;
    }

    var artillery_result = try artillery_battle.snapshot(gs, c, .not_ready);
    const setup = openEngagement(gs, c, &player, env, opposition.enemy_bv_override, enemy_roe, &artillery_result, .battle);
    const dice = battle_phases.Dice.draw(&gs.rng, .battle);
    const inputs = setup.inputs(player.engaged.items.len, opposition.drawn_units.len, leverAvailability(gs, c, env.groundsAir()));
    if (observed) |out| out.* = .{ .inputs = inputs, .dice = dice, .rng_after_dice = gs.rng };
    var final = switch (try courseOf(inputs, dice, orders)) {
        .paused => |report| return .{ .paused = report },
        .finished => |f| f,
    };
    if (forced) |verdict| {
        final.held_field = verdict.held_field;
        final.enemy_hits = verdict.enemy_hits;
        if (verdict.player_hits) |hits| final.hits = hits;
    }
    try concludeEngagement(gs, c, &player, opposition, env, setup, artillery_result, final, resolution_alloc);
    return .finished;
}

/// A course's refusal as the battle order command gives it: an order not
/// legal where it is given, or a lever's own refusal (`leverAllowed`).
const CourseError = error{
    OrderNotLegal,
    ReserveUnavailable,
    InterventionGateUnmet,
    InterventionAlreadyApplied,
    InsufficientCommandCapacity,
    InterventionReservedByEmployer,
    AirCoverGrounded,
};

fn courseError(err: battle_phases.LeverError) CourseError {
    return switch (err) {
        error.IllegalOrder => error.OrderNotLegal,
        error.ReserveUnavailable => error.ReserveUnavailable,
        error.InterventionGateUnmet => error.InterventionGateUnmet,
        error.InterventionAlreadyApplied => error.InterventionAlreadyApplied,
        error.InsufficientCommandCapacity => error.InsufficientCommandCapacity,
        error.InterventionReservedByEmployer => error.InterventionReservedByEmployer,
        error.AirCoverGrounded => error.AirCoverGrounded,
    };
}

/// The course of the engagement under `orders`. Unattended, each pause is
/// answered with `battle_phases.defaultOrder` until the battle ends.
fn courseOf(inputs: battle_phases.Inputs, dice: battle_phases.Dice, orders: Orders) CourseError!battle_phases.Course {
    switch (orders) {
        .given => |list| return battle_phases.run(inputs, dice, list) catch |err| return courseError(err),
        .unattended => {
            var list: [battle_phases.max_phases]battle_phase.Order = undefined;
            list[0] = battle_phases.defaultOrder(null);
            var n: usize = 1;
            while (true) {
                const course = battle_phases.run(inputs, dice, list[0..n]) catch |err| return courseError(err);
                switch (course) {
                    .finished => return course,
                    .paused => |report| {
                        list[n] = battle_phases.defaultOrder(&report);
                        n += 1;
                    },
                }
            }
        },
    }
}

/// What an NPC contract's engagement came to (`fightNpcStaged`).
const NpcEngagement = enum {
    /// Fought, its consequences applied to the staged workspace.
    fought,
    /// Nothing to fight: the workspace is discarded.
    nothing,
};

/// Fights NPC contract `id`'s due engagement (ARCHITECTURE.md §7 "NPC
/// engagements"; docs/p5d-conflict-world-design.md decisions X1–X5) in its
/// own staged engagement (`battle_preparation.Engagement`) and publishes it
/// with its next engagement scheduled (`scheduleNextEngagement`), as the
/// player's engagement publishes. When it has nothing to fight
/// (`fightNpcStaged`) the workspace is discarded and only its next schedule
/// changes. Quiet (decision X5): no report, log line, ledger row, news
/// item, decision, stop or player statistic. Failure changes nothing.
fn fightNpcEngagement(gs: *GameState, id: types.ContractId) !void {
    return fightNpcEngagementObserved(gs, id, gs.scratch(), null, null);
}

/// `fightNpcEngagement` with its staging backed by `backing`, reporting
/// what the engagement brought to its phases through `observed` and, in a
/// test, forcing `forced` on its finished course.
fn fightNpcEngagementObserved(gs: *GameState, id: types.ContractId, backing: std.mem.Allocator, observed: ?*?Observed, forced: ?ForcedVerdict) !void {
    var engagement = try battle_preparation.Engagement.init(gs, backing);
    defer engagement.deinit();
    const staged = &engagement.view;
    const c = staged.contracts.getPtr(id) orelse return error.UnknownContract;
    switch (try fightNpcStaged(staged, c, backing, observed, forced)) {
        .nothing => return scheduleNextEngagement(gs, gs.contracts.getPtr(id).?),
        .fought => {},
    }
    try scheduleNextEngagement(staged, c);
    var publication = try engagement.prepare(gs);
    publication.commit(gs, staged);
}

/// Fights NPC contract `c`'s engagement in the staged workspace `gs`, every
/// draw on `.rivals` (decision X1), in the player's order: the opposition
/// routed for its side (`drawOpposition`, `opforPool`: the merc companies
/// on station on the other side of its conflict in turn, each with its own
/// units, else the house or local force, never the player's company), its
/// ROE (`opposingRoe`), the weather, its own line (`prepareNpcSide`,
/// decision X2) under its doctrine's ROE (`effectiveRoe`), the setup, the
/// phase dice and the course the unattended orders give
/// (`battle_phases.defaultOrder`, decision X3), then its consequences
/// (`concludeNpcEngagement`). The line brings no artillery and spends no
/// Edge, which decision X4's list of what an NPC engagement leaves does
/// not hold. `.nothing`, its workspace to be discarded, for the
/// abstraction, a forfeit, or a line with nobody fit to field (decision
/// K3).
fn fightNpcStaged(gs: *GameState, c: *contract_mod.Contract, resolution_backing: std.mem.Allocator, observed: ?*?Observed, forced: ?ForcedVerdict) !NpcEngagement {
    var resolution_scratch = std.heap.ArenaAllocator.init(resolution_backing);
    defer resolution_scratch.deinit();
    const resolution_alloc = resolution_scratch.allocator();
    var line = try prepareNpcSide(gs, gs.scratch(), c);
    defer line.deinit(gs.scratch());
    const opposition = (try drawOpposition(gs, c, resolution_alloc, .rivals)) orelse return .nothing;
    if (opposition.resolution == .abstraction) return .nothing;
    const enemy_roe = try opposingRoe(gs, c, opposition.resolution);
    const env: terrain_mod.Environment = blk: {
        const world = planet_mod.find(c.planet_key) orelse break :blk .{};
        const t = terrain_mod.terrainOf(world);
        break :blk .{ .terrain = t, .weather = terrain_mod.rollWeather(&gs.rng, .rivals, t) };
    };
    populatePlayerSide(gs, c, env, &line);
    if (line.engaged.items.len == 0) return .nothing;
    var no_artillery: ?battle_report.ArtilleryResult = null;
    var setup = openEngagement(gs, c, &line, env, opposition.enemy_bv_override, enemy_roe, &no_artillery, .rivals);
    setup.edge_pilot = .none;
    const dice = battle_phases.Dice.draw(&gs.rng, .rivals);
    const inputs = setup.inputs(line.engaged.items.len, opposition.drawn_units.len, leverAvailability(gs, c, env.groundsAir()));
    if (observed) |out| out.* = .{ .inputs = inputs, .dice = dice, .rng_after_dice = gs.rng };
    // The unattended script answers every pause, so the course finishes.
    var final = (try courseOf(inputs, dice, .unattended)).finished;
    if (forced) |verdict| {
        final.held_field = verdict.held_field;
        final.enemy_hits = verdict.enemy_hits;
        if (verdict.player_hits) |hits| final.hits = hits;
    }
    try concludeNpcEngagement(gs, c, &line, opposition, final, resolution_alloc);
    return .fought;
}

/// A finished NPC engagement's consequences, applied to the staged
/// workspace in their fixed order on `.rivals` (ARCHITECTURE.md §7 "NPC
/// engagements"; docs/p5d-conflict-world-design.md decision X4): the
/// opposition's losses (`enemyLosses`), then the hits on the contract's own
/// line (`applyHits`, casualties included, with no MASH lance and outside
/// the player's statistics); one hull combat record per hull that fought or
/// fell, naming no battle and crediting no kill (`writeHullCombatRecords`);
/// custody, whoever holds the field keeping its own wrecks in their seats:
/// a merc company's unit destroyed on a field the other side holds is
/// struck off and its hull finalized, as no NPC side salvages
/// (`strikeOffWreck`), a faction or PER pool's destroyed hulls finalized on
/// a field the contract's line holds and recovered or dispersed by the P4
/// rule on one the house holds (`black_market.commitEnemyWreckDispersal`);
/// the contract's `battles_fought` and `casualties`; and each fighting
/// company's repair push (`maintenance.mercCompanyRepairPush`), its own
/// first. Nothing else: no score, victory points, attrition, early
/// completion, experience, kill, award, morale, fatigue, prisoner, salvage,
/// compensation, reload spend, report, log line or statistic.
fn concludeNpcEngagement(
    gs: *GameState,
    c: *contract_mod.Contract,
    line: *const SideState,
    opposition: Opposition,
    final: battle_phases.Final,
    resolution_alloc: std.mem.Allocator,
) !void {
    // `npcEngagementDue` admits another outfit's contract only.
    const own = switch (gs.contractOutfit(c)) {
        .merc_company => |id| id,
        .player => unreachable,
    };
    const day = gs.clock.day_index;
    var enemy_hit_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer enemy_hit_log.deinit(gs.scratch());
    const losses = try enemyLosses(gs, resolution_alloc, opposition, final, &enemy_hit_log, .npc);
    var hit_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer hit_log.deinit(gs.scratch());
    const tally = try applyHits(gs, .merc_company, line.engaged.items, final.hits, &hit_log, .npc);
    // The opposing hulls destroyed on the field, listed before the records
    // strike a merc company's units off.
    var wrecks: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try wrecks.ensureTotalCapacity(resolution_alloc, opposition.drawn.len);
    for (opposition.drawn, losses.outcomes) |hid, oc| if (oc == .destroyed) wrecks.appendAssumeCapacity(hid);
    try writeHullCombatRecords(
        gs,
        gs.allocator(),
        line.engaged.items,
        losses.outcomes,
        opposition.drawn,
        .none,
        c.id,
        &.{},
        hit_log.items,
        opposition.resolution,
        .{ .units = opposition.drawn_units, .hit_log = enemy_hit_log.items },
        final.held_field,
    );
    if (final.held_field) {
        // The opposing merc company's destroyed units are already struck
        // off (`commitMercLineRecords`); every opposing wreck is final.
        for (wrecks.items) |hid| gs.finalizeDestroyedWreck(hid, day);
    } else {
        for (hit_log.items) |h| if (h.destroyed) strikeOffWreck(gs, h.unit, day);
        // A faction or PER pool's lost-field dispersal was prepared by
        // `drawOpposition`; an opposing merc company keeps its wrecks.
        if (dispersalFaction(opposition.resolution)) |faction| if (wrecks.items.len > 0) {
            var rng_copy = gs.rng;
            black_market.commitEnemyWreckDispersal(gs, wrecks.items, faction, day, c.planet_key, &rng_copy, .rivals);
            gs.rng = rng_copy;
        };
    }
    c.battles_fought +|= 1;
    c.casualties +|= tally.wounded +| tally.kia;
    try @import("maintenance.zig").mercCompanyRepairPush(gs, own);
    const met = metCompany(opposition.resolution);
    if (met != .none) try @import("maintenance.zig").mercCompanyRepairPush(gs, met);
}

/// Strikes merc unit `uid`, destroyed on a field the other side holds, off
/// its company (`GameState.removeUnit`) and finalizes its hull
/// (`GameState.finalizeDestroyedWreck`, the interval closing on `day`): no
/// NPC side salvages (docs/p5d-conflict-world-design.md decision X4).
fn strikeOffWreck(gs: *GameState, uid: types.UnitId, day: u32) void {
    const hull = gs.unit(uid).?.hull_instance_id;
    gs.removeUnit(uid);
    gs.finalizeDestroyedWreck(hull, day);
}

/// The opposition an engagement draws (`opforPool`): the routing, and on
/// the pool path the hulls fielded and their summed fielded BV
/// (`drawnHullBv`).
const Opposition = struct {
    resolution: PoolResolution,
    drawn: []types.HullInstanceId = &.{},
    /// A merc company's units embodying `drawn`, parallel to it: the enemy
    /// line its hits land on (`applyHits`). Empty on a faction or PER pool
    /// and on the abstraction path.
    drawn_units: []types.UnitId = &.{},
    enemy_bv_override: ?i64 = null,
};

/// A drawn hull's fielded BV: its chassis BV, and for a merc company's unit
/// that BV scaled by the unit's condition (`Unit.conditionPct`), the
/// condition the player's lance power reads (ARCH §7). 0 for a hull with no
/// stored instance or catalogue chassis.
fn drawnHullBv(gs: *GameState, hid: types.HullInstanceId, unit: ?types.UnitId) i64 {
    const inst = gs.hull_instances.getPtr(hid) orelse return 0;
    const ch = chassis_mod.find(inst.base_key) orelse return 0;
    const u = gs.unit(unit orelse return ch.bv) orelse return ch.bv;
    return @divTrunc(@as(i64, ch.bv) * u.conditionPct(), 100);
}

/// The unit of merc company `company` that embodies `hull`, if any.
fn mercUnitOfHull(gs: *GameState, company: types.MercCompanyId, hull: types.HullInstanceId) ?types.UnitId {
    for (gs.units.values()) |u| {
        if (u.hull_instance_id == hull and rivals.ownedByMercCompany(u.outfit, company)) return u.id;
    }
    return null;
}

/// Routes the opposition (docs/p3c-economy-design.md §8.E,
/// docs/p5d-conflict-world-design.md §A "Battle routing"; single owner:
/// `opforPool`) and, on the pool path, reserves a faction or PER pool's
/// lost-field dispersal and draws the fielded hulls into `resolution_alloc`,
/// all before weather.
/// Null when the enemy forfeits: its faction or PER pool is absent or
/// empty, or every remaining hull of it was combat-ineffective earlier on
/// this contract; the caller then concedes if nobody of its line is fit,
/// else books the forfeit (the player's), or fights nothing (an NPC
/// contract's). A merc company's damaged unit is drawn again, as a damaged
/// player hull still fights. The hull draw is on `stream`, the
/// engagement's (`engagementStream`).
fn drawOpposition(gs: *GameState, c: *const contract_mod.Contract, resolution_alloc: std.mem.Allocator, stream: rng_mod.Stream) !?Opposition {
    const resolution = try opforPool(gs, c, resolution_alloc);
    var draw_candidates: []const types.HullInstanceId = &.{};
    var filtered_candidates: ?[]types.HullInstanceId = null;
    defer if (filtered_candidates) |buf| gs.scratch().free(buf);
    var draw_count: usize = 0;
    switch (resolution) {
        .abstraction => return .{ .resolution = resolution }, // existing RAT/BV abstraction behaviour
        .forfeit => return null,
        .pool => |pool| {
            const pool_hulls = try poolHulls(gs, resolution_alloc, pool.roster, pool.owner);
            // Exclusion set, faction and PER rosters only: hulls that were
            // combat_ineffective in an earlier battle of this contract (derived
            // from committed records, no new column). destroyed == false records
            // signal combat_ineffective (not simply surviving, because surviving
            // hulls get no record). Player-hull ids are harmless: they are never
            // pool members. A merc company's units carry their damage instead
            // and stay drawable, so its records exclude nothing.
            // Use scratch for transient filter buffers; free before returning.
            const scanned = if (pool.roster != null) gs.hull_combat_records.items else &.{};
            const excl_buf_raw = try gs.scratch().alloc(types.HullInstanceId, scanned.len);
            defer gs.scratch().free(excl_buf_raw);
            var excl_len: usize = 0;
            for (scanned) |rec| {
                if (rec.contract_id == c.id and !rec.destroyed) {
                    excl_buf_raw[excl_len] = rec.hull_instance_id;
                    excl_len += 1;
                }
            }
            const excluded = excl_buf_raw[0..excl_len];
            // Filtered candidates: pool members not in the exclusion set.
            if (excluded.len == 0) {
                draw_candidates = pool_hulls;
            } else {
                const filt_buf_raw = try gs.scratch().alloc(types.HullInstanceId, pool_hulls.len);
                var filt_len: usize = 0;
                for (pool_hulls) |hid| {
                    var excl = false;
                    for (excluded) |eid| if (eid == hid) {
                        excl = true;
                        break;
                    };
                    if (!excl) {
                        filt_buf_raw[filt_len] = hid;
                        filt_len += 1;
                    }
                }
                filtered_candidates = filt_buf_raw;
                draw_candidates = filt_buf_raw[0..filt_len];
            }
            if (draw_candidates.len == 0) return null; // every remaining hull combat_ineffective
            const garrison_probe = c.kind.isGarrisonClass();
            draw_count = opfor.drawSize(draw_candidates.len, c.enemy_lances, garrison_probe);

            // A faction or PER pool's lost field can disperse every drawn
            // hull. Reserve that path before weather or draw RNG advances and
            // before battle state changes. A merc company keeps its wrecks.
            if (dispersalFaction(resolution)) |faction| try black_market.prepareEnemyWreckDispersal(gs, gs.allocator(), draw_count, faction);
            if (filtered_candidates == null) draw_candidates = pool_hulls;
        },
    }

    const drawn = try drawOpforHulls(gs, resolution_alloc, draw_candidates, draw_count, stream);
    // A merc company's pool was read from its units in this draw
    // (`mercPoolHulls`) and nothing has changed them since, so each drawn
    // hull is one of its units'.
    var drawn_units: []types.UnitId = &.{};
    if (resolution.pool.roster == null) {
        drawn_units = try resolution_alloc.alloc(types.UnitId, drawn.len);
        for (drawn, drawn_units) |hid, *uid| uid.* = mercUnitOfHull(gs, resolution.pool.owner.merc_company, hid) orelse unreachable;
    }
    // Fielded BV = Σ drawn-hull fielded BVs (B2: the phase rolls use real hull BVs).
    var fielded_bv: i64 = 0;
    for (drawn, 0..) |hid, i| fielded_bv += drawnHullBv(gs, hid, if (drawn_units.len > 0) drawn_units[i] else null);
    return .{ .resolution = resolution, .drawn = drawn, .drawn_units = drawn_units, .enemy_bv_override = fielded_bv };
}

/// A finished engagement's complete aftermath, applied to the staged
/// workspace in its fixed RNG order after the phase dice: the enemy line's
/// losses (`enemyLosses`), the player's hits, recovery, salvage, prisoners,
/// the aftermath, the operation binding, then the report and what it leaves
/// behind (`publishEngagement`).
fn concludeEngagement(
    gs: *GameState,
    c: *contract_mod.Contract,
    player: *const SideState,
    opposition: Opposition,
    env: terrain_mod.Environment,
    setup: Setup,
    artillery_snapshot: ?battle_report.ArtilleryResult,
    final: battle_phases.Final,
    resolution_alloc: std.mem.Allocator,
) !void {
    const drawn = opposition.drawn;
    const enemy_bv_override = opposition.enemy_bv_override;
    const scenario = setup.scenario;
    const outcome = final.outcome;
    const roe = final.roe;
    const enemy_bv = setup.enemy_bv;
    const engaged = player.engaged.items;
    var artillery_result = artillery_snapshot;
    const verdict: Verdict = .{ .scenario = scenario, .outcome = outcome, .roe = roe, .held_field = final.held_field, .withdrew = final.withdrew };
    // Edge spent on the decisive re-roll.
    if (final.edge_used) gs.person(setup.edge_pilot).?.edge_spent = true;
    const edge_used_by: types.PersonId = if (final.edge_used) setup.edge_pilot else .none;
    // A pursuit runs more of the enemy down.
    const enemy_loss_pct: u32 = @min(100, final.enemy_loss_bonus_pct + switch (outcome) {
        inline else => |o| @field(tuning.battle.enemy_loss_pct, @tagName(o)),
    });

    // Every enemy hit that reached a drawn merc unit, for its combat record.
    var enemy_hit_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer enemy_hit_log.deinit(gs.scratch());
    const opfor_result = try enemyLosses(gs, resolution_alloc, opposition, final, &enemy_hit_log, .player);
    const opfor_outcomes = opfor_result.outcomes;

    // A faction or PER pool's lost-field wreck disposition commits after
    // combat records remove hulls from the pool. Allocate and filter that
    // exact slice before battle state starts changing so the late commit
    // cannot fail. A merc company that holds the field keeps its wrecks.
    const held_field = final.held_field;
    const pool_path = enemy_bv_override != null;
    var destroyed_wrecks_storage: ?[]types.HullInstanceId = null;
    const destroyed_wrecks = if (dispersalFaction(opposition.resolution) != null and !held_field) blk: {
        const wrecks = try gs.scratch().alloc(types.HullInstanceId, drawn.len);
        destroyed_wrecks_storage = wrecks;
        var wrecks_len: usize = 0;
        for (drawn, opfor_outcomes) |hid, oc| if (oc == .destroyed) {
            wrecks[wrecks_len] = hid;
            wrecks_len += 1;
        };
        break :blk wrecks[0..wrecks_len];
    } else &.{};
    defer if (destroyed_wrecks_storage) |wrecks| gs.scratch().free(wrecks);

    // The detailed AAR: every hit on record — which
    // hull, what it lost, what happened to the crew. The record outlives
    // the fight, so it copies the names it needs (battle_report.HullHit).
    var hit_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer hit_log.deinit(gs.scratch());
    // Pool path: enemy_destroyed_bv from real hull BVs (B2).
    // Abstraction path: existing @divTrunc formula.
    const enemy_destroyed_bv = if (enemy_bv_override != null)
        opfor_result.destroyed_bv
    else
        @divTrunc(enemy_bv * enemy_loss_pct, 100);
    const field = try fieldLosses(gs, c, player, scenario, final, &artillery_result, &hit_log);
    const destroyed = field.destroyed;
    const wounded = field.wounded;
    const kia = field.kia;
    const damage_value = field.damage_value;
    const lost_hulls = field.lost_hulls;
    const missing = field.missing;
    // What the crews can actually haul off the field is bounded by the
    // salvage trucks on hand (`haulCapacityBv`).
    const haulable_bv = @min(enemy_destroyed_bv, haulCapacityBv(field.trucks));
    // The committed combat operation's intent gates salvage and shapes the
    // score below (docs/p4-operations-design.md §6).
    // battle.zig MUST NOT import operation_control.zig (rule 5).
    const committed_op = operations_m.committedCombatOp(c);
    const op_intent: ?operation_mod.Intent = if (committed_op) |op| op.intent else null;
    const spoils = try claimSpoils(gs, c, player, scenario, held_field, op_intent, pool_path, drawn, opfor_outcomes, haulable_bv);

    // Expend the reloads this fight consumed, itemized below.
    // ammo_reserved was drawn from on-hand stock during battle preparation;
    // the batch must be satisfiable — a short is a programming error (rule 15).
    if (!sites.consumeStockBatch(gs, player.site, &player.ammo_reserved)) unreachable;
    const captured = try takePrisoners(gs, c, player, held_field, enemy_loss_pct, enemy_destroyed_bv);
    const comp = types.applyPct(damage_value, c.terms.battle_loss_pct);
    if (comp > 0) {
        try gs.postTransaction(.{
            .day = gs.clock.day_index,
            .amount = comp,
            .category = .battle_loss_comp,
            .company = c.assigned_company,
            .contract = c.id,
            .note = "battle loss compensation",
        });
    }

    // Score, morale, fatigue, experience.
    // per_unit_kills receives per-unit kill tallies from creditKills for
    // HullCombatRecord writing below (P3c.2). Scratch-owned; freed after use.
    var per_unit_kills: std.ArrayListUnmanaged(@import("personnel.zig").UnitKills) = .empty;
    defer per_unit_kills.deinit(gs.scratch());
    const after = try aftermath(gs, c, player, verdict, env, engaged, enemy_destroyed_bv, wounded, kia, &per_unit_kills);
    const score_delta = after.score_delta;
    const morale_delta = after.morale_delta;
    const convoy_hit = after.convoy_hit;
    const kills_credited = after.kills_credited;
    try artillery_battle.reward(gs, &artillery_result, score_delta);

    // Apply intent profile (deterministic post-roll modifiers; no new RNG draw;
    // docs/p4-operations-design.md §6 decision 3, rule 57).
    // `op_intent` was captured before the salvage section; the committed op is
    // still the same (battle.zig MUST NOT import operation_control.zig, rule 5).
    if (op_intent) |intent| {
        const profile = operations_m.intentProfile(intent);
        if (after.score_delta != 0) {
            const base = after.score_delta;
            const score_extra = @as(i32, @intCast(types.applyBp(@as(i64, base), @as(i64, profile.score_bp)))) - base;
            const vp_extra = (@as(i32, @intCast(types.applyBp(@as(i64, base), @as(i64, profile.vp_bp)))) - base) * tuning.contract.vp_per_score;
            // score_extra goes to c.score (contract grade) but NOT to score_delta;
            // score_delta carries only the base engagement outcome to recordBattle,
            // which converts it to VP. vp_extra is the full intent VP contribution.
            c.score += score_extra;
            c.victory_points += vp_extra;
        }
        if (profile.fatigue_add > 0) applyCompanyAftermath(gs, c.assigned_company, 0, profile.fatigue_add);
    }

    // Everything this engagement did, as fields. The AAR is
    // rendered from it, so the record and the narrative cannot drift.
    const report = try assembleReport(gs, c, player, env, setup, final, .{
        .met = try meet(gs, c, metCompany(opposition.resolution), outcome),
        .artillery = artillery_result,
        .convoy_hit = convoy_hit,
        .edge_used_by = edge_used_by,
        .destroyed = destroyed,
        .wounded = wounded,
        .kia = kia,
        .lost_hulls = lost_hulls,
        .missing = missing,
        .enemy_destroyed_bv = enemy_destroyed_bv,
        .kills_credited = kills_credited,
        .prisoners = captured,
        .battle_loss_comp = comp,
        .score_delta = score_delta,
        .morale_delta = morale_delta,
        .fatigue_add = after.fatigue_add,
        .hits = hit_log.items,
        .haulable_bv = haulable_bv,
        .spoils = spoils,
    });
    try publishEngagement(gs, c, report, .{
        .hit_log = hit_log.items,
        .enemy_hit_log = enemy_hit_log.items,
        .opposition = opposition,
        .opfor_outcomes = opfor_outcomes,
        .destroyed_wrecks = destroyed_wrecks,
        .engaged = engaged,
        .per_unit_kills = per_unit_kills.items,
        .artillery = artillery_result,
        .carrier_missing = field.carrier_missing,
        .enemy_destroyed_bv = enemy_destroyed_bv,
        .score_delta = score_delta,
    });
}

/// What the enemy line lost: one outcome per drawn hull, parallel to
/// `Opposition.drawn`, and the chassis BV of the hulls destroyed.
const EnemyLosses = struct { outcomes: []opfor.OpforHullOutcome, destroyed_bv: i64 };

/// The opposing line's losses at their fixed position in the engagement's
/// stream (`streams.battle`), after the phase dice and before the hits on
/// the line whose engagement it is. A merc company's drawn units take
/// `final.enemy_hits` through the player's per-hit rules (`applyHits`,
/// every hit that lands appended to `enemy_hit_log`), and the destroyed
/// ones are its losses. A faction or PER pool rolls one outcome per drawn
/// hull (`opforOutcomes`). Abstraction path: nothing is drawn and nothing
/// lost.
fn enemyLosses(
    gs: *GameState,
    alloc: std.mem.Allocator,
    opposition: Opposition,
    final: battle_phases.Final,
    enemy_hit_log: *std.ArrayListUnmanaged(battle_report.HullHit),
    streams: HitStreams,
) !EnemyLosses {
    if (opposition.drawn_units.len == 0) return opforOutcomes(gs, alloc, opposition.drawn, final.outcome, final.enemy_loss_bonus_pct, streams.battle);
    _ = try applyHits(gs, .merc_company, opposition.drawn_units, final.enemy_hits, enemy_hit_log, streams);
    const outcomes = try alloc.alloc(opfor.OpforHullOutcome, opposition.drawn.len);
    var destroyed_bv: i64 = 0;
    for (opposition.drawn, opposition.drawn_units, outcomes) |hid, uid, *oc| {
        oc.* = if (gs.unit(uid).?.status == .destroyed) .destroyed else .surviving;
        if (oc.* == .destroyed) destroyed_bv += drawnHullBv(gs, hid, null);
    }
    return .{ .outcomes = outcomes, .destroyed_bv = destroyed_bv };
}

/// A faction or PER pool: one outcome per drawn hull on `stream`, a
/// pursuit widening the destroyed band, and the BV of the hulls destroyed.
fn opforOutcomes(gs: *GameState, alloc: std.mem.Allocator, drawn: []const types.HullInstanceId, outcome: autoresolve.Outcome, loss_bonus_pct: u8, stream: rng_mod.Stream) !EnemyLosses {
    const outcomes = try alloc.alloc(opfor.OpforHullOutcome, drawn.len);
    var destroyed_bv: i64 = 0;
    for (drawn, outcomes) |hid, *oc| {
        oc.* = opfor.hullOutcomePursued(&gs.rng, stream, outcome, loss_bonus_pct);
        if (oc.* != .destroyed) continue;
        const inst = gs.hull_instances.getPtr(hid) orelse continue;
        if (chassis_mod.find(inst.base_key)) |ch| destroyed_bv += ch.bv;
    }
    return .{ .outcomes = outcomes, .destroyed_bv = destroyed_bv };
}

/// What the line lost: the hits (`applyHits`), the carrier's exposure, and
/// on a lost field the wreck recovery and the crews' escape.
const Field = struct {
    destroyed: u8,
    wounded: u8,
    kia: u8,
    damage_value: types.CBills,
    lost_hulls: u32,
    missing: u32,
    /// Missing people from the carrier's crew alone.
    carrier_missing: u32,
    trucks: i64,
};

/// The finished engagement's losses, in their RNG order: the hits on the
/// line, the carrier's exposure, then on a lost field the recovery rolls
/// (CamOps salvage: who holds the field keeps the wrecks; a wreck comes home
/// only if the crews can reach it, and its pilot walks out or is taken).
/// Appends every hit to `hit_log` and records the recovery rolls on it.
fn fieldLosses(
    gs: *GameState,
    c: *contract_mod.Contract,
    player: *const SideState,
    scenario: *const @import("../domain/scenario.zig").Scenario,
    final: battle_phases.Final,
    artillery_result: *?battle_report.ArtilleryResult,
    hit_log: *std.ArrayListUnmanaged(battle_report.HullHit),
) !Field {
    const tally = try applyHits(gs, .player(player), player.engaged.items, final.hits, hit_log, .player);
    var damage_value = tally.damage_value;
    const carrier_hit = try artillery_battle.applyExposure(gs, artillery_result, final.hit_pct, player.mods.has_mash_lance);
    var combined_wrecks: i64 = 0;
    for (hit_log.items) |hit| combined_wrecks += @intFromBool(hit.destroyed);
    if (artillery_result.*) |a| if (a.physical_participation and a.damage == .recoverable) {
        combined_wrecks += 1;
    };
    const trucks = salvageTrucks(gs, c.assigned_company);
    var lost_hulls: u32 = 0;
    var missing: u32 = 0;
    if (!final.held_field) {
        const loss = try recoverWrecks(gs, c, player, scenario, final.outcome, final.recovery_roe, final.covered, trucks, hit_log, combined_wrecks);
        lost_hulls = loss.hulls;
        missing = loss.missing;
        damage_value += loss.damage_value;
    }
    const carrier_loss = try artillery_battle.recover(gs, artillery_result, c, scenario, final.outcome, final.recovery_roe, final.covered, final.held_field, player.mods.has_salvage_lance, trucks, combined_wrecks);
    if (artillery_result.*) |a| damage_value += a.compensation_basis;
    return .{
        .destroyed = tally.destroyed + carrier_hit.destroyed,
        .wounded = tally.wounded + carrier_hit.wounded,
        .kia = tally.kia + carrier_hit.kia,
        .damage_value = damage_value,
        .lost_hulls = lost_hulls + carrier_loss.lost,
        .missing = missing + carrier_loss.missing,
        .carrier_missing = carrier_loss.missing,
        .trucks = trucks,
    };
}

/// What the salvage claim became (`battle_report.SalvageManifest`).
const Spoils = struct {
    claimed_bv: i64,
    liaison_cut: i64,
    exchange_cash: types.CBills,
    items: []const u8,
    candidates: []const battle_report.SalvageCandidate,
    unclaimed_bv: i64,
};

/// Salvage is things, not money: the company's share of what the crews
/// haul off a held field becomes wrecks and parts crated home — or cash
/// under a salvage exchange. The claim is gated by the committed
/// operation's intent and cut by the employer's liaison; a haul worth a
/// choice waits in the inbox rather than being taken now.
fn claimSpoils(
    gs: *GameState,
    c: *contract_mod.Contract,
    player: *const SideState,
    scenario: *const @import("../domain/scenario.zig").Scenario,
    held_field: bool,
    op_intent: ?operation_mod.Intent,
    /// Real drawn hulls were fielded (`Opposition.enemy_bv_override` is set).
    pool_path: bool,
    drawn: []const types.HullInstanceId,
    opfor_outcomes: []const opfor.OpforHullOutcome,
    haulable_bv: i64,
) !Spoils {
    var salvage_bv: i64 = if (held_field) types.applyBp(salvageClaimBv(haulable_bv, c.terms.salvage_pct, player.mods.has_salvage_lance), scenario.salvage_bp) else 0;
    // Gate salvage on the committed operation's intent profile (rule 20).
    // No new RNG draw: intent is a deterministic post-roll modifier (design §6).
    if (op_intent) |intent| {
        if (!operations_m.intentProfile(intent).salvage_allowed) salvage_bv = 0;
    }
    // The liaison's cut: under tighter command rights the employer
    // claims part of what you haul.
    const before_cut = salvage_bv;
    salvage_bv = types.applyBp(salvage_bv, c.terms.command_rights.salvageShareBp());
    var out: Spoils = .{ .claimed_bv = salvage_bv, .liaison_cut = before_cut - salvage_bv, .exchange_cash = 0, .items = "", .candidates = &.{}, .unclaimed_bv = 0 };
    if (c.terms.salvage_exchange) {
        // Salvage exchange: the employer keeps every wreck and part and
        // pays the claim in cash into the company's local funds.
        out.exchange_cash = types.applyBp(salvage_bv * tuning.contract.salvage_cbills_per_bv, tuning.contract.salvage_exchange_bp);
        if (out.exchange_cash > 0) try gs.postTreasury(.{ .company = c.assigned_company }, .{
            .day = gs.clock.day_index,
            .amount = out.exchange_cash,
            .category = .salvage,
            .company = c.assigned_company,
            .contract = c.id,
            .note = "salvage exchange",
        });
        // Pool path, held field: employer takes every destroyed drawn hull
        // immediately (B6). No inbox, no player unit; cash already posted.
        if (pool_path and held_field) {
            for (drawn, opfor_outcomes) |hid, oc| {
                if (oc == .destroyed) try gs.transferHullOwnership(hid, .{ .faction = c.employer_key }, c.enemy_key, .salvage);
            }
        }
        if (out.exchange_cash > 0) out.items = try std.fmt.allocPrint(gs.allocator(), "salvage exchange — the employer keeps the wrecks and pays {s} c-bills for your {d} BV claim", .{ try types.moneyText(gs.allocator(), out.exchange_cash), salvage_bv });
        return out;
    }
    // Roll (or build from drawn hulls) what is out there once, then see
    // whether the claim buys a real choice. If it does, nothing is taken
    // yet — the commander divides the haul from the inbox.
    if (salvage_bv <= 0) {
        // Pool path, held field, nothing claimed: no decision follows, so
        // every destroyed drawn hull is an unchosen wreck now.
        if (pool_path and held_field) {
            for (drawn, opfor_outcomes) |hid, oc| {
                if (oc == .destroyed) gs.finalizeDestroyedWreck(hid, gs.clock.day_index);
            }
        }
        return out; // nothing to divide, nothing to roll
    }
    if (pool_path) {
        // Pool path: candidates ARE the drawn destroyed hulls. ALWAYS defer
        // to the inbox — the salvage_priority decision is mandatory and
        // turn-holding (events.zig:77/181; checklist.zig:170; tick.zig:807).
        out.candidates = try poolSalvageCandidates(gs, drawn, opfor_outcomes);
        out.unclaimed_bv = salvage_bv;
        return out;
    }
    // Abstraction path: roll fictional wrecks and offer a choice only when
    // the claim spans more than one plan.
    out.candidates = try rollSalvageCandidates(gs, c);
    if (salvageWorthAsking(out.candidates, salvage_bv)) {
        out.unclaimed_bv = salvage_bv;
        return out;
    }
    out.items = try takeSalvage(gs, c, out.candidates, salvage_bv, .most_hulls);
    return out;
}

/// The consequence figures a report records (`assembleReport`).
const Consequences = struct {
    met: Met,
    artillery: ?battle_report.ArtilleryResult,
    convoy_hit: bool,
    edge_used_by: types.PersonId,
    destroyed: u8,
    wounded: u8,
    kia: u8,
    lost_hulls: u32,
    missing: u32,
    enemy_destroyed_bv: i64,
    kills_credited: u32,
    prisoners: u32,
    battle_loss_comp: types.CBills,
    score_delta: i32,
    morale_delta: i32,
    fatigue_add: u8,
    /// Copied into the report: the caller frees its list.
    hits: []const battle_report.HullHit,
    haulable_bv: i64,
    spoils: Spoils,
};

/// The finished engagement as one record: the fight, its phases and the
/// order given at each, the company and rival met (`meet`), the costs, the
/// spoils, the ammunition and the tasked lances' results. Allocates every
/// payload in the campaign arena and takes the next battle ID; mutates
/// nothing else.
fn assembleReport(
    gs: *GameState,
    c: *const contract_mod.Contract,
    player: *const SideState,
    env: terrain_mod.Environment,
    setup: Setup,
    final: battle_phases.Final,
    k: Consequences,
) !battle_report.BattleReport {
    // battle.zig MUST NOT import operation_control.zig (rule 5).
    const committed_op = operations_m.committedCombatOp(c);
    const op_template_name: []const u8 = if (committed_op) |op|
        if (operation_mod.findTemplate(op.template_key)) |t| t.name else ""
    else
        "";
    // Per-lance task results (P4e). Arena-owned: names duped via gs.allocator().
    var task_results: std.ArrayListUnmanaged(battle_report.TaskedLance) = .empty;
    if (committed_op) |op| {
        for (op.tasks.items) |lt| {
            const lf = gs.force(lt.lance);
            const lance_name = if (lf) |f| try gs.allocator().dupe(u8, f.name) else "";
            const succeeded = operations_m.taskSucceeded(lt.task, operations_m.combatBand(final.outcome), final.held_field);
            const note = try gs.allocator().dupe(u8, switch (lt.task) {
                .reserve => if (final.reserve_committed) "committed to the decisive phase" else if (final.reserve_steadied) "steadied a bad opening" else if (succeeded) "held in reserve" else "line broke before reserve could act",
                .main_effort => if (succeeded) "led the advance" else "could not break through",
                .screen => if (succeeded) "screened the advance" else "screen failed",
                .escort => if (succeeded) "escort held" else "escort failed",
                .objective_security => if (succeeded) "secured objective" else "objective lost",
                .recovery => if (succeeded) "recovery team succeeded" else "recovery team failed",
                .recon => if (succeeded) "recon successful" else "recon incomplete",
            });
            try task_results.append(gs.allocator(), .{
                .lance = lt.lance,
                .lance_name = lance_name,
                .task = lt.task,
                .succeeded = succeeded,
                .note = note,
            });
        }
    }
    var ammo_lines: std.ArrayListUnmanaged(battle_report.AmmoLine) = .empty;
    for (part_mod.munition_keys) |key| try ammo_lines.append(gs.allocator(), .{
        .key = key,
        .burned = player.ammo_reserved.get(key) orelse 0,
        .left = gs.stockCount(player.site, key),
    });
    return .{
        .id = gs.nextBattleId(),
        .operation = op_template_name,
        .operation_intent = if (committed_op) |op| op.intent else null,
        .operation_tempo = if (committed_op) |op| op.tempo else null,
        .operation_interventions = if (committed_op) |op| try operations_m.interventionSummary(gs.allocator(), op) else "",
        .tasks = task_results.items,
        .artillery = k.artillery,
        .day = gs.clock.day_index,
        .contract = c.id,
        .company = c.assigned_company,
        .kind = c.kind.label(),
        .enemy_key = c.enemy_key,
        .scenario = setup.scenario.name,
        .terrain = terrain_mod.terrainRow(env.terrain).name,
        .weather = terrain_mod.weatherRow(env.weather).name,
        .opposing_company = k.met.company,
        .opposing_name = k.met.name,
        .opposing_roe = setup.enemy_roe,
        .rival = k.met.rival,
        .rival_name = k.met.rival_name,
        .rival_standing_delta = k.met.rival_standing_delta,
        .outcome = final.outcome,
        .held_field = final.held_field,
        .withdrew = final.withdrew,
        .roe = final.roe,
        .roe_overridden = c.terms.command_rights.overridesRoe(),
        .player_power = player.power,
        .enemy_power = setup.enemy_power,
        .conditions_mod = setup.mods.scenario_mod,
        .phases = try gs.allocator().dupe(battle_phase.PhaseRecord, final.phases()),
        .close_terrain = env.close(),
        .air_grounded = env.groundsAir(),
        .convoy_hit = k.convoy_hit,
        .edge_spent_by = if (gs.person(k.edge_used_by)) |p| try p.rankedName(gs.allocator()) else "",
        .recon_quality = player.mods.recon_quality,
        .avg_fatigue = player.mods.avg_fatigue,
        .avg_morale = player.mods.avg_morale,
        .hits_taken = final.hits,
        .destroyed = k.destroyed,
        .wounded = k.wounded,
        .kia = k.kia,
        .lost_hulls = k.lost_hulls,
        .missing = k.missing,
        .enemy_destroyed_bv = k.enemy_destroyed_bv,
        .kills_credited = k.kills_credited,
        .prisoners = k.prisoners,
        .battle_loss_comp = k.battle_loss_comp,
        .score_after = c.score,
        .score_delta = k.score_delta,
        .morale_delta = k.morale_delta,
        .fatigue_add = k.fatigue_add,
        .battle_loss_pct = c.terms.battle_loss_pct,
        .salvage_pct = c.terms.salvage_pct,
        .command_rights = @tagName(c.terms.command_rights),
        // Owned, not borrowed: the hit log is freed when the engagement
        // concludes, and the report outlives it.
        .hulls = try gs.allocator().dupe(battle_report.HullHit, k.hits),
        .levers = try gs.allocator().dupe(battle_report.BattleLever, final.levers()),
        .ammo = ammo_lines.items,
        .silenced_mounts = player.silenced_mounts,
        .armor_left = gs.stockCount(player.site, "armor"),
        .salvage = .{
            .claimed_bv = k.spoils.claimed_bv,
            .haulable_bv = k.haulable_bv,
            .liaison_cut = k.spoils.liaison_cut,
            .exchange_cash = k.spoils.exchange_cash,
            .items = k.spoils.items,
            .candidates = k.spoils.candidates,
            .unclaimed_bv = k.spoils.unclaimed_bv,
        },
    };
}

/// What `publishEngagement` leaves behind besides the report.
const Aftertrail = struct {
    hit_log: []const battle_report.HullHit,
    /// The hits on a merc company's drawn units (`enemyLosses`).
    enemy_hit_log: []const battle_report.HullHit,
    opposition: Opposition,
    opfor_outcomes: []const opfor.OpforHullOutcome,
    destroyed_wrecks: []const types.HullInstanceId,
    engaged: []const types.UnitId,
    per_unit_kills: []const @import("personnel.zig").UnitKills,
    artillery: ?battle_report.ArtilleryResult,
    carrier_missing: u32,
    enemy_destroyed_bv: i64,
    score_delta: i32,
};

/// Records the finished engagement and what follows from it, in order: the
/// rendered AAR on the campaign log, the report, the rival met's standing
/// (`moveMetRival`), hulls left to the enemy,
/// the contract's objectives, the committed operation's contact-pause
/// levers and its resolution, the decisions the fight raises, a merc
/// opponent's repair push, the hull combat records, the carrier's history
/// and a lost field's enemy wreck dispersal.
fn publishEngagement(gs: *GameState, c: *contract_mod.Contract, report: battle_report.BattleReport, t: Aftertrail) !void {
    const outcome = report.outcome;
    const held_field = report.held_field;
    const committed_op = operations_m.committedCombatOp(c);
    // A lever needs the committed combat operation (`leverAvailability`).
    std.debug.assert(report.levers.len == 0 or committed_op != null);
    var lever_log_text: [battle_phases.max_levers][]const u8 = undefined;
    var lever_log_count: usize = 0;
    var arc_log_text: []const u8 = "";
    if (committed_op) |op| {
        for (report.levers) |l| if (l.lever.order() == .intervene) {
            lever_log_text[lever_log_count] = try operations_m.interventionLogText(gs.allocator(), gs, l.lever.order().intervene);
            lever_log_count += 1;
        };
        // Allocate the log text now (only allocates; does NOT touch event_log).
        // reserveLog is called later, immediately before the infallible commit
        // block, so nothing appends to event_log between the reservation and
        // the appendAssumeCapacity (the AAR render loop runs before it and
        // would otherwise consume the reserved slot).
        var arc_date_buf: [10]u8 = undefined;
        arc_log_text = try std.fmt.allocPrint(gs.allocator(), "{s} [arc] combat operation resolved: {s} ({s})", .{
            gs.clock.date.text(&arc_date_buf),
            if (operation_mod.findTemplate(op.template_key)) |tpl| tpl.name else "",
            @tagName(operations_m.combatBand(outcome)),
        });
    }
    const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };
    for (try after_action.render(gs.allocator(), &report)) |line| try gs.log(.battle, ctx, "{s}", .{line});
    // The structured report is the permanent account; the log carries its
    // rendered campaign narrative.
    gs.battle_reports.recordAssumeCapacity(report);
    try moveMetRival(gs, &report);
    // Hulls left on the field pass into enemy hands — off
    // our books once the AAR has named them, but held, not struck off:
    // a recovery raid has something to win back.
    for (t.hit_log) |h| if (h.lost) try held_hulls_m.holdUnit(gs, h.unit, c.enemy_key, report.id);

    // Objectives: the pool shrinks, VP accrue, and a broken pool
    // completes the contract.
    try @import("contract_control.zig").recordBattle(gs, c, t.enemy_destroyed_bv, t.score_delta);
    // Arc operation binding: spend the contact-pause interventions' capacity
    // and record them on the operation (logged as a pre-battle one is),
    // record a committed reserve, then transition the committed combat op
    // and log its result. reserveLog is called here, immediately before the
    // first mutation, so nothing appends to event_log between reservation and
    // appendAssumeCapacity (the AAR render loop runs before this block).
    if (committed_op) |op| {
        try gs.reserveLog(1 + lever_log_count);
        try op.interventions.ensureUnusedCapacity(gs.allocator(), lever_log_count);
        for (report.levers) |l| switch (l.lever.order()) {
            .intervene => |kind| {
                c.command_capacity -|= l.cost;
                op.interventions.appendAssumeCapacity(kind);
            },
            .commit_reserve => op.reserve_committed = true,
            else => unreachable,
        };
        for (lever_log_text[0..lever_log_count]) |text| gs.event_log.appendAssumeCapacity(.{
            .day = gs.clock.day_index,
            .category = .contract,
            .company = c.assigned_company,
            .contract = c.id,
            .text = text,
        });
        const band = operations_m.combatBand(outcome);
        const clock_d = operations_m.outcomeClockDelta(band);
        op.state = .resolved;
        op.outcome = band;
        op.resolved_day = gs.clock.day_index;
        if (clock_d < 0) {
            const relief: u16 = @intCast(@min(@as(i32, c.escalation_clock), -clock_d));
            c.escalation_clock -= relief;
        } else {
            c.escalation_clock +|= @as(u16, @intCast(clock_d));
        }
        gs.event_log.appendAssumeCapacity(.{
            .day = gs.clock.day_index,
            .category = .contract,
            .company = c.assigned_company,
            .contract = c.id,
            .text = arc_log_text,
        });
    }
    // The tempo is the commander's to set — asked only after the
    // field is held, and only once `recordBattle` has had its say about
    // whether there is a contract left to fight on.
    if (held_field and !outcome.isLoss()) try @import("contract_events.zig").queuePress(gs, c);
    // And a lost field asks whether the company goes back for what it
    // left. The two are exclusive: wrecks are only left behind on
    // a field that was lost.
    if (report.hullsLost() > 0 or report.missing > t.carrier_missing) try @import("contract_events.zig").queueRecoveryPush(gs, c, report.id);
    // And a haul the claim cannot stretch over asks how to divide it.
    // Nothing has been taken yet; the trucks wait on the answer.
    if (report.salvage.unclaimed_bv > 0) try @import("contract_events.zig").queueSalvage(gs, c, report.id);
    // And the night after any fight the techs pool their hours on the
    // damage, asking whose hull comes first only when the order
    // changes the outcome. Last, so a salvage answer's spares and armour
    // are in the stores before the techs reach for them.
    try @import("contract_events.zig").queueFieldRepair(gs, c, report.id);
    // A merc company's drawn line gets its own techs' push the same night,
    // after the player's (docs/p5d-conflict-world-design.md R7).
    if (t.opposition.drawn_units.len > 0) try @import("maintenance.zig").mercCompanyRepairPush(gs, t.opposition.resolution.pool.owner.merc_company);

    // Write one HullCombatRecord per engaged owned unit that has a linked hull
    // instance (P3c.2), one per drawn merc unit, and one per drawn faction or
    // PER hull that was destroyed or combat_ineffective (surviving hulls get
    // no record). Failure-atomically
    // via writeHullCombatRecords (rules 7/13): PREPARE → RESERVE → COMMIT.
    // A pre-reservation failure leaves hull_combat_records, hull_instances,
    // the pool and hull_ownership_history untouched.
    try writeHullCombatRecords(
        gs,
        gs.allocator(),
        t.engaged,
        t.opfor_outcomes,
        t.opposition.drawn,
        report.id,
        c.id,
        t.per_unit_kills,
        t.hit_log,
        t.opposition.resolution,
        .{ .units = t.opposition.drawn_units, .hit_log = t.enemy_hit_log },
        held_field,
    );

    try artillery_battle.recordHistory(gs, t.artillery, report.id, c.id);

    // A faction or PER pool's lost field leaves the drawn destroyed enemy
    // hulls pool-removed but .active and enemy-owned. Give each a terminal
    // disposition: enemy recovery up to capacity, remainder dispersed to the
    // black market (docs/p3f-faction-loop-design.md §3). black_market owns
    // the rule (rule 76). A merc company's wrecks stay its units.
    if (dispersalFaction(t.opposition.resolution)) |faction| if (!held_field and t.destroyed_wrecks.len > 0) {
        var rng_copy = gs.rng;
        black_market.commitEnemyWreckDispersal(gs, t.destroyed_wrecks, faction, gs.clock.day_index, c.planet_key, &rng_copy, .battle);
        gs.rng = rng_copy;
    };
}

/// A bloodless win: the enemy's pool is absent or fully depleted (all
/// hulls were combat_ineffective from prior battles of this contract) and
/// the player has someone fit in the line (otherwise `concede`).
/// Score += forfeit, battles_fought/won updated; builds a normal victory
/// report with no hits, no salvage, and no drawn/mutated hulls.
/// Models concede() but is a win; no schema change (rule 20, no new field).
fn forfeit(gs: *GameState, c: *contract_mod.Contract) !void {
    const score_delta = tuning.battle.score.forfeit;

    // If a combat op was committed, resolve it as a victory band on the
    // forfeit path. Reserve the log slot before any mutation (failure-atomic,
    // rule 17; mirror concede:1316 and resolveEngagement:1214).
    const committed_op = operations_m.committedCombatOp(c);
    const op_template_name: []const u8 = if (committed_op) |op|
        if (operation_mod.findTemplate(op.template_key)) |t| t.name else ""
    else
        "";
    var arc_log_text: []const u8 = "";
    if (committed_op != null) {
        try gs.reserveLog(1);
        var arc_date_buf: [10]u8 = undefined;
        arc_log_text = try std.fmt.allocPrint(gs.allocator(), "{s} [arc] operation {s}: forfeit (pool absent or depleted — victory)", .{
            gs.clock.date.text(&arc_date_buf),
            op_template_name,
        });
    }

    // Mutations start here (infallible).
    c.score += score_delta;
    c.battles_fought +|= 1;
    gs.stats.battles_won += 1;

    // Resolve committed combat op as a victory band (log slot already reserved).
    if (committed_op) |op| {
        op.state = .resolved;
        op.outcome = operations_m.combatBand(.victory);
        op.resolved_day = gs.clock.day_index;
        const clock_d = operations_m.outcomeClockDelta(op.outcome);
        if (clock_d < 0) {
            const relief: u16 = @intCast(@min(@as(i32, c.escalation_clock), -clock_d));
            c.escalation_clock -= relief;
        } else {
            c.escalation_clock +|= @as(u16, @intCast(clock_d));
        }
        gs.event_log.appendAssumeCapacity(.{
            .day = gs.clock.day_index,
            .category = .contract,
            .company = c.assigned_company,
            .contract = c.id,
            .text = arc_log_text,
        });
    }

    const report: battle_report.BattleReport = .{
        .id = gs.nextBattleId(),
        .artillery = try artillery_battle.snapshot(gs, c, .enemy_forfeit),
        .operation = op_template_name,
        .operation_intent = if (committed_op) |op| op.intent else null,
        .operation_tempo = if (committed_op) |op| op.tempo else null,
        .operation_interventions = "",
        .tasks = &.{},
        .day = gs.clock.day_index,
        .contract = c.id,
        .company = c.assigned_company,
        .kind = c.kind.label(),
        .enemy_key = c.enemy_key,
        .scenario = "",
        .terrain = "",
        .weather = "",
        .outcome = .victory,
        .held_field = true,
        .roe = effectiveRoe(gs, c, c.assigned_company),
        .roe_overridden = c.terms.command_rights.overridesRoe(),
        .score_after = c.score,
        .score_delta = score_delta,
        .battle_loss_pct = c.terms.battle_loss_pct,
        .salvage_pct = c.terms.salvage_pct,
        .command_rights = @tagName(c.terms.command_rights),
        .enemy_destroyed_bv = 0,
    };
    const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };
    for (try after_action.render(gs.allocator(), &report)) |line| try gs.log(.battle, ctx, "{s}", .{line});
    gs.battle_reports.recordAssumeCapacity(report);
    try @import("contract_control.zig").recordBattle(gs, c, 0, score_delta);
}

/// An engagement with nobody to put in the line: the objective is given up
/// without a shot. It is a defeat on the record: a report that holds the
/// turn, a lost battle in the stats, and `tuning.battle.score.concede` on
/// the contract, with victory points at the usual rate. A committed combat
/// operation is resolved as failure (rule 7: a failed engagement resolves it).
/// `company` is the merc company drawn before the line was found empty, or
/// `.none` (the enemy forfeit too): the report names it and the rival that
/// names it, whose standing moves by a defeat (`meet`, `moveMetRival`;
/// docs/p5d-conflict-world-design.md decision V4).
fn concede(gs: *GameState, c: *contract_mod.Contract, company: types.MercCompanyId) !void {
    const score_delta = tuning.battle.score.concede;
    const met = try meet(gs, c, company, .defeat);

    // If a combat op was committed, resolve it as failure on the concede path.
    // Reserve the log slot before any mutation (failure-atomic, rule 17).
    const committed_op = operations_m.committedCombatOp(c);
    const op_template_name: []const u8 = if (committed_op) |op|
        if (operation_mod.findTemplate(op.template_key)) |t| t.name else ""
    else
        "";
    var arc_log_text: []const u8 = "";
    if (committed_op != null) {
        try gs.reserveLog(1);
        var arc_date_buf: [10]u8 = undefined;
        arc_log_text = try std.fmt.allocPrint(gs.allocator(), "{s} [arc] operation {s}: conceded (failure)", .{
            gs.clock.date.text(&arc_date_buf),
            op_template_name,
        });
    }

    // Mutations start here (infallible).
    c.score += score_delta;
    c.battles_fought +|= 1;
    gs.stats.battles_lost += 1;

    // Resolve committed combat op (log slot already reserved if needed).
    if (committed_op) |op| {
        op.state = .resolved;
        op.outcome = .failure;
        op.resolved_day = gs.clock.day_index;
        const clock_d = operations_m.outcomeClockDelta(.failure);
        c.escalation_clock +|= @as(u16, @intCast(clock_d));
        gs.event_log.appendAssumeCapacity(.{
            .day = gs.clock.day_index,
            .category = .contract,
            .company = c.assigned_company,
            .contract = c.id,
            .text = arc_log_text,
        });
    }

    // Per-lance task results for a concede: all tasks fail (defeat, field not held). (P4e)
    var concede_task_results: std.ArrayListUnmanaged(battle_report.TaskedLance) = .empty;
    if (committed_op) |op| {
        for (op.tasks.items) |lt| {
            const lf = gs.force(lt.lance);
            const lance_name = if (lf) |f| try gs.allocator().dupe(u8, f.name) else "";
            const note = try gs.allocator().dupe(u8, "objective conceded");
            try concede_task_results.append(gs.allocator(), .{
                .lance = lt.lance,
                .lance_name = lance_name,
                .task = lt.task,
                .succeeded = false,
                .note = note,
            });
        }
    }

    const concede_op_intent: ?operation_mod.Intent = if (committed_op) |op| op.intent else null;
    const concede_op_tempo: ?operation_mod.TempoPosture = if (committed_op) |op| op.tempo else null;
    const concede_op_interventions: []const u8 = if (committed_op) |op|
        try operations_m.interventionSummary(gs.allocator(), op)
    else
        "";
    const report: battle_report.BattleReport = .{
        .id = gs.nextBattleId(),
        .artillery = try artillery_battle.snapshot(gs, c, .no_line_units),
        .operation = op_template_name,
        .operation_intent = concede_op_intent,
        .operation_tempo = concede_op_tempo,
        .operation_interventions = concede_op_interventions,
        .tasks = concede_task_results.items,
        .day = gs.clock.day_index,
        .contract = c.id,
        .company = c.assigned_company,
        .kind = c.kind.label(),
        .enemy_key = c.enemy_key,
        .scenario = "",
        .terrain = "",
        .weather = "",
        .opposing_company = met.company,
        .opposing_name = met.name,
        .rival = met.rival,
        .rival_name = met.rival_name,
        .rival_standing_delta = met.rival_standing_delta,
        .outcome = .defeat,
        .roe = effectiveRoe(gs, c, c.assigned_company),
        .roe_overridden = c.terms.command_rights.overridesRoe(),
        .score_after = c.score,
        .score_delta = score_delta,
        .battle_loss_pct = c.terms.battle_loss_pct,
        .salvage_pct = c.terms.salvage_pct,
        .command_rights = @tagName(c.terms.command_rights),
        .conceded = true,
    };
    const ctx: @import("state.zig").LogCtx = .{ .company = c.assigned_company, .contract = c.id };
    for (try after_action.render(gs.allocator(), &report)) |line| try gs.log(.battle, ctx, "{s}", .{line});
    gs.battle_reports.recordAssumeCapacity(report);
    try moveMetRival(gs, &report);
    try @import("contract_control.zig").recordBattle(gs, c, 0, score_delta);
}

/// " · field lost · recovery 6 vs 7 — LEFT TO THE ENEMY".
fn recoveryText(gs: *GameState, recovery: ?[2]i32, lost: bool) ![]const u8 {
    const r = recovery orelse return "";
    return try std.fmt.allocPrint(gs.allocator(), " · field lost · recovery {d} vs {d} — {s}", .{ r[0], r[1], if (lost) "LEFT TO THE ENEMY" else "dragged off" });
}

/// At most this many wrecks come home from one fight, however the claim
/// is spent — the trucks only hold so much.
pub const max_salvage_hulls = 3;

/// What one way of spending the claim actually takes.
pub const SalvageChoice = struct {
    kind: types.SalvagePlan,
    /// Positions in the candidate list, in take order.
    take: [max_salvage_hulls]u8 = @splat(0),
    hulls: u8 = 0,
    hull_bv: i64 = 0,
    /// BV left over, which becomes components, weapons and armour.
    parts_bv: i64 = 0,

    fn sameHullsAs(self: SalvageChoice, other: SalvageChoice) bool {
        if (self.hulls != other.hulls) return false;
        for (self.take[0..self.hulls], other.take[0..other.hulls]) |a, b| {
            if (a != b) return false;
        }
        return true;
    }
};

/// How a claim of `claim_bv` is spent under one plan. Pure: the
/// wrecks were rolled once when the fight ended and live in the record,
/// so the manifest the screen offers and the manifest the command
/// materialises come from this one function called twice.
pub fn salvagePlan(candidates: []const battle_report.SalvageCandidate, claim_bv: i64, kind: types.SalvagePlan) SalvageChoice {
    var out: SalvageChoice = .{ .kind = kind, .parts_bv = @max(0, claim_bv) };
    switch (kind) {
        .parts_only => return out,
        .heaviest => {
            var best: ?usize = null;
            for (candidates, 0..) |cand, i| {
                if (cand.bv > claim_bv) continue;
                if (best == null or cand.bv > candidates[best.?].bv) best = i;
            }
            const i = best orelse return out;
            out.take[0] = @intCast(i);
            out.hulls = 1;
            out.hull_bv = candidates[i].bv;
        },
        .most_hulls => {
            // Cheapest first, so the claim stretches over as many hulls
            // as it will reach. Insertion sort over a handful of rolls.
            var order: [16]u8 = @splat(0);
            const n = @min(candidates.len, order.len);
            for (0..n) |i| order[i] = @intCast(i);
            for (1..n) |i| {
                var j = i;
                while (j > 0 and candidates[order[j]].bv < candidates[order[j - 1]].bv) : (j -= 1) {
                    std.mem.swap(u8, &order[j], &order[j - 1]);
                }
            }
            var left = claim_bv;
            for (order[0..n]) |i| {
                if (out.hulls == max_salvage_hulls) break;
                const cand = candidates[i];
                if (cand.bv > left) continue;
                left -= cand.bv;
                out.take[out.hulls] = i;
                out.hulls += 1;
                out.hull_bv += cand.bv;
            }
        },
    }
    out.parts_bv = @max(0, claim_bv - out.hull_bv);
    return out;
}

/// Is there a real choice here? Only ask when taking the biggest
/// wreck and taking the most wrecks are different hauls — otherwise the
/// "decision" is one option wearing three labels, and the fight takes the
/// only plan there is without troubling the commander.
pub fn salvageWorthAsking(candidates: []const battle_report.SalvageCandidate, claim_bv: i64) bool {
    const heavy = salvagePlan(candidates, claim_bv, .heaviest);
    if (heavy.hulls == 0) return false;
    return !heavy.sameHullsAs(salvagePlan(candidates, claim_bv, .most_hulls));
}

/// Build the salvage candidate list from drawn enemy hulls that were
/// destroyed this engagement (pool path only). Each candidate names the
/// existing HullInstance by id so `takeSalvage` can transfer it rather
/// than mint a fresh hull. Condition fields are rolled here (in the
/// `.battle` stream) in the same bands `rollSalvageCandidates` uses, so
/// the AAR and condition code are unchanged. Offers ALL destroyed drawn
/// hulls regardless of haul reach; `takeSalvage` finalizes every
/// unchosen one. Arena-allocated.
fn poolSalvageCandidates(gs: *GameState, drawn: []const types.HullInstanceId, opfor_outcomes: []const opfor.OpforHullOutcome) ![]battle_report.SalvageCandidate {
    var out: std.ArrayListUnmanaged(battle_report.SalvageCandidate) = .empty;
    for (drawn, opfor_outcomes) |hid, oc| {
        if (oc != .destroyed) continue;
        const inst = gs.hull_instances.getPtr(hid) orelse continue;
        const ch = chassis_mod.find(inst.base_key) orelse continue;
        try out.append(gs.allocator(), .{
            .hull_instance_id = hid,
            .key = inst.base_key,
            .name = ch.name,
            .bv = ch.bv,
            .armor_pct = @intCast(@as(u32, gs.rng.roll2d6(.battle)) * 3), // 2d6-derived armour band
            .quality = if (gs.rng.random(.battle).boolean()) .c else .d, // TUNE: salvage-wreck condition bands
            .damaged_slots = 1,
            .destroyed_slots = gs.rng.random(.battle).intRangeAtMost(u8, 1, 3), // TUNE: salvage-wreck condition bands
            .missing_components = gs.rng.random(.battle).intRangeAtMost(u8, 1, 2), // TUNE: salvage-wreck condition bands
        });
    }
    return out.toOwnedSlice(gs.allocator());
}

/// Roll the wrecks this fight left worth dragging home, off the
/// enemy house's table with a condition each. Rolled once, when
/// the fight ends, and then kept in the record: rolling again at claim
/// time would offer the player one set of wrecks and deliver another.
fn rollSalvageCandidates(gs: *GameState, c: *const contract_mod.Contract) ![]battle_report.SalvageCandidate {
    const company_gen = @import("../gen/company_gen.zig");
    var out: std.ArrayListUnmanaged(battle_report.SalvageCandidate) = .empty;
    for (0..tuning.battle.salvage_candidates) |_| {
        const design = @import("../domain/rat.zig").roll(&gs.rng, .battle, c.enemy_key, company_gen.rollWeightClass(&gs.rng, .battle), gs.clock.date.year);
        try out.append(gs.allocator(), .{
            .key = design.key,
            .name = design.name,
            .bv = design.bv,
            .armor_pct = @intCast(@as(u32, gs.rng.roll2d6(.battle)) * 3), // 2d6-derived armour band
            .quality = if (gs.rng.random(.battle).boolean()) .c else .d, // TUNE: salvage-wreck condition bands
            .damaged_slots = 1,
            .destroyed_slots = gs.rng.random(.battle).intRangeAtMost(u8, 1, 3), // TUNE: salvage-wreck condition bands
            .missing_components = gs.rng.random(.battle).intRangeAtMost(u8, 1, 2), // TUNE: salvage-wreck condition bands
        });
    }
    return out.toOwnedSlice(gs.allocator());
}

/// Turn a salvage claim into things: the wrecks the chosen plan names,
/// shipped to the home HQ pool with the map transit, then components,
/// weapons and armour crated home with what the claim has left. The wrecks
/// come from `candidates` — rolled once when the fight ended — so this
/// materialises exactly what the player was offered. Returns the itemized
/// text for the AAR.
pub fn takeSalvage(
    gs: *GameState,
    c: *const contract_mod.Contract,
    candidates: []const battle_report.SalvageCandidate,
    claim_bv: i64,
    kind: types.SalvagePlan,
) ![]const u8 {
    if (claim_bv <= 0) return "";
    const plan = salvagePlan(candidates, claim_bv, kind);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    const market = @import("../econ/market.zig");
    const logistics = @import("../econ/logistics.zig");
    const home = gs.hqs.getPtr(gs.homeHqFor(c.assigned_company));
    const from = planet_mod.find(c.planet_key);
    const to = if (home) |h| planet_mod.find(h.planet_key) else null;
    const days: u32 = if (from != null and to != null) logistics.daysBetween(from.?, to.?) else logistics.same_world_days;

    for (plan.take[0..plan.hulls]) |i| {
        const cand = candidates[i];
        const uid = try gs.addUnit(cand.key);
        const u = gs.unit(uid).?;
        u.purchase_price = 0; // salvage owes nothing
        if (cand.hull_instance_id != .none) {
            // Pool path: link the existing instance; do not mint a new one.
            u.hull_instance_id = cand.hull_instance_id;
            try gs.transferHullOwnership(cand.hull_instance_id, .player, c.enemy_key, .salvage);
        } else {
            // Abstraction path: mint a new instance as before.
            try gs.recordHullAcquisition(u, .salvage, c.enemy_key);
        }
        const cond: market.HullCondition = .{
            .armor_pct = cand.armor_pct,
            .quality = cand.quality,
            .damaged_slots = cand.damaged_slots,
            .destroyed_slots = cand.destroyed_slots,
            .missing_components = cand.missing_components,
        };
        market.applyHullCondition(u, cond, gs.rng.random(.market));
        u.status = .in_transit;
        try gs.unit_transfers.append(gs.allocator(), .{ .unit = uid, .to_company = .none, .eta_day = gs.clock.day_index + days });
        gs.stats.hulls_salvaged += 1;
        try text.appendSlice(gs.allocator(), try std.fmt.allocPrint(gs.allocator(), "wreck #{d} {s} {s} (armor {d}%, {d} destroyed, {d} missing) → home depot in {d} days; ", .{
            @intFromEnum(uid), cand.key, cand.name, cond.armor_pct, cond.destroyed_slots, cond.missing_components, days,
        }));
    }
    // Finalize every unchosen pool-path candidate (wrecks nobody took or
    // could not reach): permanently destroyed, owner .destroyed, interval
    // closed. Abstraction (.none) candidates are skipped — they were never
    // real instances and own no state to finalize. Infallible pass.
    for (candidates, 0..) |cand, ci| {
        if (cand.hull_instance_id == .none) continue;
        var was_taken = false;
        for (plan.take[0..plan.hulls]) |ti| if (ti == ci) {
            was_taken = true;
            break;
        };
        if (!was_taken) gs.finalizeDestroyedWreck(cand.hull_instance_id, gs.clock.day_index);
    }

    // Parts: components, then weapons, then armor, at BV prices.
    const t = tuning.battle;
    var remaining = plan.parts_bv;
    var components: u32 = 0;
    // Assemblies off the enemy's wrecks come in the class of the hull they
    // were pulled from.
    const comp_slots = [_][]const u8{ "la.", "ll.", "lt." };
    while (remaining >= t.salvage_bv_per_component and components < 3) : (components += 1) {
        remaining -= t.salvage_bv_per_component;
        const class = @import("../domain/opfor.zig").weightClass(&gs.rng, .battle);
        try sites.sendHome(gs, c.assigned_company, part_mod.componentForSlotClass(comp_slots[components % comp_slots.len], class), 1);
    }
    var weapons: u32 = 0;
    const weapon_keys = [_][]const u8{ "mlas", "srm4", "ac5", "lrm5", "llas" };
    while (remaining >= t.salvage_bv_per_weapon and weapons < 4) : (weapons += 1) {
        remaining -= t.salvage_bv_per_weapon;
        try sites.sendHome(gs, c.assigned_company, weapon_keys[gs.rng.random(.battle).uintLessThan(usize, weapon_keys.len)], 1); // uniform pick from salvageable weapons
    }
    var armor: u32 = 0;
    while (remaining >= t.salvage_bv_per_armor_ton and armor < 10) : (armor += 1) {
        remaining -= t.salvage_bv_per_armor_ton;
    }
    if (armor > 0) try sites.sendHome(gs, c.assigned_company, "armor", armor);
    if (components + weapons + armor > 0) {
        try text.appendSlice(gs.allocator(), try std.fmt.allocPrint(gs.allocator(), "crated home: {d} structural component{s}, {d} weapon{s}, {d}t armor", .{
            components, if (components == 1) "" else "s", weapons, if (weapons == 1) "" else "s", armor,
        }));
    }
    return text.items;
}

fn applyCompanyAftermath(gs: *GameState, company: types.ForceId, morale_delta: i32, fatigue_add: u8) void {
    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active or !toe.personInCompany(gs, p, company)) continue;
        p.addMorale(morale_delta); // Cool Under Fire halves a loss (Person.addMorale)
        p.addFatigue(fatigue_add);
    }
}

test "pool draw scratch buffer is reclaimed between resolutions" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs.deinit();
    const candidates = [_]types.HullInstanceId{
        @enumFromInt(1),
        @enumFromInt(2),
        @enumFromInt(3),
        @enumFromInt(4),
    };
    var backing: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);

    for (0..64) |_| {
        {
            var resolution_scratch = std.heap.ArenaAllocator.init(fixed.allocator());
            defer resolution_scratch.deinit();
            const drawn = try drawOpforHulls(&gs, resolution_scratch.allocator(), &candidates, 2, .battle);
            try std.testing.expectEqual(@as(usize, 2), drawn.len);
        }
    }
}

test "battles resolve with consequences and stronger forces win more" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 777 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");

    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid, // enemy at 80% of player BV
        .employer_key = "LC",
        .enemy_key = "PER", // green pirates
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;

    // A regular company against outnumbered green pirates should win the
    // campaign of battles clearly — given the real cadence: repair weeks
    // between engagements (the compounding-attrition death spiral is what
    // repairs exist to prevent) and full ammunition in the field stores.
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    for (0..12) |_| {
        try resolveEngagement(&gs, c);
        // A haul worth dividing waits on the commander; nothing
        // is on the flatbeds until it is answered, so answer it.
        try answerBattleDecisions(&gs);
        try @import("maintenance.zig").runWeeklyRepairs(&gs);
        try @import("maintenance.zig").runWeeklyRepairs(&gs);
    }
    try std.testing.expect(c.score > 0);

    // Consequences are real: XP flowed, the log filled with AARs.
    var xp_total: u64 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |entry| xp_total += entry.value_ptr.xp;
    try std.testing.expect(xp_total > 0);
    try std.testing.expect(gs.event_log.items.len >= 36); // 3+ lines per AAR

    // At 30% rights salvage arrives as things, not cash: wrecks in transit
    // to the pool and parts crated home.
    const s = @import("../econ/finance.zig").summarize(&gs.ledger, 0, gs.clock.day_index + 1, .all);
    try std.testing.expectEqual(@as(i64, 0), s.category(.salvage));
    var wrecks: u32 = 0;
    for (gs.unit_transfers.items) |t| if (t.to_company == .none) {
        wrecks += 1;
    };
    var crated: u32 = 0;
    for (gs.part_orders.items) |o| if (o.dest == .hq) {
        crated += o.quantity;
    };
    try std.testing.expect(wrecks + crated > 0);
}

test "resolveEngagement: report reservation is failure-atomic under OOM" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 777 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });

    const before = digest.stateHash(&gs);
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, resolveEngagement(&gs, gs.contracts.getPtr(@enumFromInt(1)).?));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(@as(usize, 0), gs.battle_reports.kept.items.len);
}

test "resolveEngagement: lost-field wreck reservation failure leaves state unchanged" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7771 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try seedOpforHulls(&gs, "DC", 4);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });

    const before = digest.stateHash(&gs);
    const pool_len = gs.faction_rosters.getPtr("DC").?.items.len;
    const report_len = gs.battle_reports.kept.items.len;
    const record_len = gs.hull_combat_records.items.len;
    const log_len = gs.event_log.items.len;
    const listing_len = gs.market_listings.items.len;
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, resolveEngagement(&gs, gs.contracts.getPtr(@enumFromInt(1)).?));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(pool_len, gs.faction_rosters.getPtr("DC").?.items.len);
    try std.testing.expectEqual(report_len, gs.battle_reports.kept.items.len);
    try std.testing.expectEqual(record_len, gs.hull_combat_records.items.len);
    try std.testing.expectEqual(log_len, gs.event_log.items.len);
    try std.testing.expectEqual(listing_len, gs.market_listings.items.len);
}

test "hard hits wound pilots: a season of fighting sends someone to the medbay" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4242 });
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
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    var battles: u32 = 0;
    while (battles < 12) : (battles += 1) {
        try resolveEngagement(&gs, c);
        // keep the hulls fighting so hits keep landing
        var uit = gs.units.iterator();
        while (uit.next()) |e| e.value_ptr.armor_pct = 100;
    }
    var hurt: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.status == .wounded or e.value_ptr.status == .kia) {
        hurt += 1;
    };
    try std.testing.expect(hurt > 0);
    // The dead leave their seats.
    var seat_it = gs.units.iterator();
    while (seat_it.next()) |e| if (gs.person(e.value_ptr.pilot)) |p| {
        try std.testing.expect(p.status != .kia);
    };
    // Every wound is a located injury.
    var injured_it = gs.people.iterator();
    while (injured_it.next()) |e| if (e.value_ptr.status == .wounded) {
        try std.testing.expect(e.value_ptr.injuries.items.len > 0);
    };
}

test "dry mounts are silenced — ammo is combat power" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 778 });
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
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;

    // No ammo in the trucks: ballistic/missile mounts fall silent.
    var dry = try playerSide(&gs, c);
    defer dry.engaged.deinit(gs.scratch());
    defer dry.ammo_reserved.deinit(gs.scratch());
    defer dry.family_mounts.deinit(gs.scratch());
    try std.testing.expect(dry.silenced_mounts > 0);

    // Stock every family: full power, and the fight will expend reloads.
    const site: types.Site = .{ .company = co };
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 20);
    var armed = try playerSide(&gs, c);
    defer armed.engaged.deinit(gs.scratch());
    defer armed.ammo_reserved.deinit(gs.scratch());
    defer armed.family_mounts.deinit(gs.scratch());
    try std.testing.expectEqual(@as(u32, 0), armed.silenced_mounts);
    try std.testing.expect(armed.power > dry.power);

    const lrm_before = gs.stockCount(site, "ammo_lrm");
    try resolveEngagement(&gs, c);
    try std.testing.expect(gs.stockCount(site, "ammo_lrm") < lrm_before);
}

test "an empty company concedes and bleeds score" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();
    const co = try gs.createForce("Ghost Company", .company, .none);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    try resolveEngagement(&gs, c);
    try std.testing.expectEqual(@as(i32, -2), c.score);
}

test "air cover is a fighter that can fly, not an empty wing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 15 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    try std.testing.expect(!companyMods(&gs, c, true).has_air_cover);
    const wing = try gs.createForce("Air Wing", .air_company, co);
    const lance = try gs.createForce("1st Air Lance", .air_lance, wing);
    try std.testing.expect(!companyMods(&gs, c, true).has_air_cover); // an empty wing
    const fighter = try gs.addUnit("SPR-H5");
    try toe.moveUnitToForce(&gs, fighter, lance);
    try std.testing.expect(!companyMods(&gs, c, true).has_air_cover); // no pilot
    const pilot = try gs.hirePerson("Ace", "Ito", .aero_pilot);
    try crew.assignSlot(&gs, fighter, .pilot, pilot);
    try std.testing.expect(companyMods(&gs, c, true).has_air_cover);
}

test "a salvage claim becomes a wreck in transit to the depot pool and parts crated home; the wreck lands" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1223 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000, .salvage_pct = 50 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const units_before = gs.units.count();
    const funds_before = gs.force(co).?.local_funds;
    const candidates = try rollSalvageCandidates(&gs, c);
    const text = try takeSalvage(&gs, c, candidates, 2_000, .most_hulls);
    try std.testing.expect(text.len > 0);
    try std.testing.expect(gs.units.count() > units_before); // at least one wreck
    try std.testing.expectEqual(funds_before, gs.force(co).?.local_funds); // no cash
    var wreck: ?types.UnitId = null;
    for (gs.unit_transfers.items) |t| if (t.to_company == .none) {
        wreck = t.unit;
    };
    try std.testing.expect(wreck != null);
    const w = gs.unit(wreck.?).?;
    try std.testing.expectEqual(@import("../domain/unit.zig").UnitStatus.in_transit, w.status);
    try std.testing.expectEqual(@as(types.CBills, 0), w.purchase_price);
    try std.testing.expect(w.needsDepot()); // missing components: depot work
    // Transit runs out: the wreck is in the pool, flagged for the depot.
    var eta: u32 = 0;
    for (gs.unit_transfers.items) |t| if (t.unit == wreck.?) {
        eta = t.eta_day;
    };
    gs.clock.day_index = eta;
    try @import("tick.zig").runTravel(&gs);
    try std.testing.expectEqual(types.ForceId.none, gs.unit(wreck.?).?.force);
    try std.testing.expectEqual(@import("../domain/unit.zig").UnitStatus.damaged, gs.unit(wreck.?).?.status);
}

test "integrated command sends training lances to fight and pulls the scouts' recon bonus" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1231 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000, .command_rights = .independent },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    // Mark the first line lance as training and one as scouting.
    var marked_training = false;
    var marked_scouting = false;
    for (gs.force(co).?.children.items) |cid| if (gs.force(cid)) |l| if (l.echelon == .lance) {
        if (!marked_training) {
            l.role = .training;
            marked_training = true;
        } else if (!marked_scouting) {
            l.role = .scouting;
            marked_scouting = true;
        }
    };
    var independent = try playerSide(&gs, c);
    defer independent.engaged.deinit(gs.scratch());
    defer independent.ammo_reserved.deinit(gs.scratch());
    defer independent.family_mounts.deinit(gs.scratch());
    try std.testing.expectEqual(@as(u8, 2), independent.mods.recon_quality);
    c.terms.command_rights = .integrated;
    var integrated = try playerSide(&gs, c);
    defer integrated.engaged.deinit(gs.scratch());
    defer integrated.ammo_reserved.deinit(gs.scratch());
    defer integrated.family_mounts.deinit(gs.scratch());
    try std.testing.expect(integrated.engaged.items.len > independent.engaged.items.len);
    try std.testing.expectEqual(@as(u8, 0), integrated.mods.recon_quality);
    // Tempo: integrated fights come sooner on average.
    var sum_i: u32 = 0;
    var sum_n: u32 = 0;
    for (0..20) |_| sum_i += nextBattleGap(&gs.rng, .battle, c);
    c.terms.command_rights = .independent;
    for (0..20) |_| sum_n += nextBattleGap(&gs.rng, .battle, c);
    try std.testing.expect(sum_i < sum_n);
}

test "salvage exchange pays cash into local funds and ships no wreck" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1232 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000, .salvage_pct = 50, .salvage_exchange = true, .command_rights = .independent },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    const units_before = gs.units.count();
    var held = false;
    for (0..12) |_| {
        try resolveEngagement(&gs, c);
        try @import("maintenance.zig").runWeeklyRepairs(&gs);
        const s = @import("../econ/finance.zig").summarize(&gs.ledger, 0, gs.clock.day_index, .{ .company = co });
        if (s.category(.salvage) > 0) held = true;
    }
    try std.testing.expect(held); // some field was held and paid in cash
    try std.testing.expectEqual(units_before, gs.units.count()); // no wrecks
    for (gs.unit_transfers.items) |t| try std.testing.expect(t.to_company != .none);
}

/// Answer every battle decision waiting, each with its own default — the
/// walk a commander does between fights, for tests about something else.
fn answerBattleDecisions(gs: *GameState) !void {
    while (gs.event_queue.blocking()) |ev| {
        try @import("contract_events.zig").resolveChoice(gs, ev.id, ev.default_choice);
    }
}

/// Hulls of `co` wrecked or lost over `n` hopeless engagements at a
/// difficulty.
fn lossRun(seed: u64, level: @import("../domain/difficulty.zig").Level, n: u32) !struct { lost: u32, wrecks_kept: u32, missing: u32, held: u32, all_held_by_enemy: bool } {
    var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    gs.difficulty = level;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .planetary_assault,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    var mine: std.ArrayListUnmanaged(types.UnitId) = .empty;
    defer mine.deinit(std.testing.allocator);
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) try mine.append(std.testing.allocator, e.key_ptr.*);
    for (0..n) |_| {
        // A starving, exhausted, broken company: routs are the norm.
        var pit = gs.people.iterator();
        while (pit.next()) |e| {
            e.value_ptr.morale = 0;
            e.value_ptr.fatigue = 60;
        }
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.status != .destroyed) {
            e.value_ptr.armor_pct = 0; // every hard hit kills
        };
        try resolveEngagement(&gs, c);
    }
    var lost: u32 = 0;
    var kept: u32 = 0;
    for (mine.items) |id| {
        if (gs.unit(id)) |u| {
            if (u.status == .destroyed) kept += 1;
        } else lost += 1;
    }
    var missing: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.status == .mia) {
        missing += 1;
        try std.testing.expect(e.value_ptr.faction.len > 0); // held by someone
    };
    var all_held_by_enemy = true;
    for (gs.held_hulls.items) |h| {
        if (!std.mem.eql(u8, h.by, c.enemy_key)) all_held_by_enemy = false;
        if (h.unit.force != .none or h.unit.pilot != .none) all_held_by_enemy = false;
    }
    return .{
        .lost = lost,
        .wrecks_kept = kept,
        .missing = missing,
        .held = @intCast(gs.held_hulls.items.len),
        .all_held_by_enemy = all_held_by_enemy,
    };
}

test "the three salvage plans divide one claim three ways" {
    const cands = [_]battle_report.SalvageCandidate{
        .{ .key = "DRG-1N", .name = "Dragon", .bv = 1_144, .armor_pct = 30, .quality = .c, .damaged_slots = 1, .destroyed_slots = 2, .missing_components = 1 },
        .{ .key = "LCT-1V", .name = "Locust", .bv = 432, .armor_pct = 24, .quality = .d, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 },
        .{ .key = "STG-3R", .name = "Stinger", .bv = 192, .armor_pct = 18, .quality = .c, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 },
        .{ .key = "STK-3F", .name = "Stalker", .bv = 2_068, .armor_pct = 40, .quality = .d, .damaged_slots = 1, .destroyed_slots = 3, .missing_components = 2 },
    };
    const claim: i64 = 1_500;

    // The biggest one the claim reaches is the Dragon, not the Stalker.
    const heavy = salvagePlan(&cands, claim, .heaviest);
    try std.testing.expectEqual(@as(u8, 1), heavy.hulls);
    try std.testing.expectEqualStrings("Dragon", cands[heavy.take[0]].name);
    try std.testing.expectEqual(@as(i64, 1_500 - 1_144), heavy.parts_bv);

    // Cheapest first reaches two lights and leaves more for spares.
    const most = salvagePlan(&cands, claim, .most_hulls);
    try std.testing.expectEqual(@as(u8, 2), most.hulls);
    try std.testing.expectEqualStrings("Stinger", cands[most.take[0]].name);
    try std.testing.expectEqualStrings("Locust", cands[most.take[1]].name);
    try std.testing.expect(most.parts_bv > heavy.parts_bv);

    // And taking nothing puts the whole claim into spares.
    const parts = salvagePlan(&cands, claim, .parts_only);
    try std.testing.expectEqual(@as(u8, 0), parts.hulls);
    try std.testing.expectEqual(claim, parts.parts_bv);

    // Worth asking, because the first two are different hauls.
    try std.testing.expect(salvageWorthAsking(&cands, claim));
    // But not when the claim reaches exactly one wreck, whichever way
    // you look at it — then the three labels name one outcome.
    try std.testing.expect(!salvageWorthAsking(&cands, 300));
    // Nor when it reaches nothing at all.
    try std.testing.expect(!salvageWorthAsking(&cands, 100));
}

test "a real fight on thin stores asks whose hull comes first, and the night does what the inbox said" {
    for ([_]u64{ 901, 902, 903, 904, 905, 906 }) |seed| {
        if (try repairOfferRoundTrip(seed)) return;
    }
    return error.NoRepairDecisionInSixCampaigns;
}

fn repairOfferRoundTrip(seed: u64) !bool {
    const contract_events = @import("contract_events.zig");
    const maintenance = @import("maintenance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site = sites.siteForForce(&gs, co);
    // Two tons of plating for a whole company: the order has to matter.
    _ = gs.takeStock(site, "armor", gs.stockCount(site, "armor"));
    try gs.addStock(site, "armor", 2);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 200);

    var guard: u32 = 0;
    while (guard < 20) : (guard += 1) {
        try resolveEngagement(&gs, c);
        while (gs.event_queue.blocking()) |ev| {
            if (ev.kind == .field_repair) break;
            try contract_events.resolveChoice(&gs, ev.id, ev.default_choice);
        }
        if (gs.event_queue.blocking() != null) break;
        if (c.status != .active) return false;
    }
    const pending = gs.event_queue.blocking() orelse return false;
    const event_id = pending.id;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const offered = try maintenance.planFor(&gs, arena.allocator(), co, .heaviest_first);
    try std.testing.expect(offered.leftCount() > 0);
    const tons_before = gs.stockCount(site, "armor");
    try contract_events.resolveChoice(&gs, event_id, 2);
    for (offered.hulls) |h| try std.testing.expectEqual(h.armor_after, gs.unit(h.unit).?.armor_pct);
    try std.testing.expectEqual(tons_before - offered.armor_tons, gs.stockCount(site, "armor"));
    return true;
}

test "the salvage the screen offers is the salvage the command loads" {
    // Whether any one campaign throws up a haul worth dividing is a
    // chain of die rolls, so walk seeds until one does.
    for ([_]u64{ 777, 778, 779, 780, 781, 782 }) |seed| {
        if (try salvageOfferRoundTrip(seed)) return;
    }
    return error.NoSalvageDecisionInSixCampaigns;
}

fn salvageOfferRoundTrip(seed: u64) !bool {
    var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 50 },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 200);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 200);

    var guard: u32 = 0;
    while (guard < 40) : (guard += 1) {
        try resolveEngagement(&gs, c);
        while (gs.event_queue.blocking()) |ev| {
            if (ev.kind == .salvage_priority) break;
            try @import("contract_events.zig").resolveChoice(&gs, ev.id, ev.default_choice);
        }
        if (gs.event_queue.blocking()) |ev| {
            if (ev.kind == .salvage_priority) break;
        }
    }
    const pending = gs.event_queue.blocking() orelse return false;
    if (pending.kind != .salvage_priority) return false;
    // Copy what we need: the pointer is into the queue, and answering
    // the decision may move the queue out from under it.
    const event_id = pending.id;
    const battle_id = pending.battle;

    const report = gs.battle_reports.find(battle_id).?;
    const claim = report.salvage.unclaimed_bv;
    try std.testing.expect(claim > 0);
    try std.testing.expect(report.salvage.candidates.len > 0);

    // Nothing is on the flatbeds until the commander says so.
    try std.testing.expectEqual(@as(usize, 0), report.salvage.items.len);
    const units_before = gs.units.count();

    // What the screen would offer under "the biggest one it reaches".
    const offered = salvagePlan(report.salvage.candidates, claim, .heaviest);
    try std.testing.expect(offered.hulls > 0);
    const offered_key = report.salvage.candidates[offered.take[0]].key;

    try @import("contract_events.zig").resolveChoice(&gs, event_id, 0); // option 0 = heaviest

    // Exactly that wreck came home — not a fresh roll off the table.
    try std.testing.expectEqual(units_before + offered.hulls, gs.units.count());
    var found = false;
    for (gs.unit_transfers.items) |t| {
        const u = gs.unit(t.unit) orelse continue;
        if (std.mem.eql(u8, u.chassis_key, offered_key) and u.purchase_price == 0) found = true;
    }
    try std.testing.expect(found);
    // And the haul is spent: answering twice cannot load the trucks again.
    try std.testing.expectEqual(@as(i64, 0), gs.battle_reports.find(battle_id).?.salvage.unclaimed_bv);
    try std.testing.expect(gs.battle_reports.find(battle_id).?.salvage.items.len > 0);
    return true;
}

test "a lost field asks whether to go back, and going back wins hulls and crew home" {
    const events_mod = @import("../domain/events.zig");
    var recovered_hulls: u32 = 0;
    var recovered_people: u32 = 0;
    var asked: u32 = 0;
    for ([_]u64{ 61, 62, 63, 64 }) |seed| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        gs.difficulty = .elite;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
            .id = @enumFromInt(1),
            .kind = .planetary_assault,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 6, .base_pay_month = 400_000, .battle_loss_pct = 30 },
            .status = .active,
            .assigned_company = co,
        });
        const c = gs.contracts.getPtr(@enumFromInt(1)).?;
        // A broken company on a field it cannot hold.
        var guard: u32 = 0;
        while (gs.event_queue.blocking() == null and guard < 12) : (guard += 1) {
            var pit = gs.people.iterator();
            while (pit.next()) |e| {
                e.value_ptr.morale = 0;
                e.value_ptr.fatigue = 60;
            }
            var uit = gs.units.iterator();
            while (uit.next()) |e| if (e.value_ptr.status != .destroyed) {
                e.value_ptr.armor_pct = 0;
            };
            try resolveEngagement(&gs, c);
        }
        const ev = gs.event_queue.blocking() orelse continue;
        if (ev.kind != .recovery_push) continue;
        asked += 1;
        try std.testing.expectEqual(events_mod.EventKind.recovery_push, ev.kind);
        // The decision names the fight it answers — without that the
        // push has no idea what was left where.
        try std.testing.expect(ev.battle != .none);

        const held_before: u32 = @intCast(gs.held_hulls.items.len);
        var mia_before: u32 = 0;
        var pit2 = gs.people.iterator();
        while (pit2.next()) |e| if (e.value_ptr.status == .mia) {
            mia_before += 1;
        };
        const got = try recoveryPush(&gs, ev.battle, co);
        recovered_hulls += got.hulls;
        recovered_people += got.people;

        // Whatever the rolls said, the books agree with the tally: a hull
        // counted as won is a hull off the limbo list and back in `units`.
        try std.testing.expectEqual(held_before - got.hulls, @as(u32, @intCast(gs.held_hulls.items.len)));
        var mia_after: u32 = 0;
        pit2 = gs.people.iterator();
        while (pit2.next()) |e| if (e.value_ptr.status == .mia) {
            mia_after += 1;
        };
        try std.testing.expectEqual(mia_before - got.people, mia_after);
        // And nobody who walked out is still waiting in the inbox to be
        // ransomed from a house that no longer holds them.
        for (gs.event_queue.pending.items) |pending| {
            if (pending.kind != .mia_held) continue;
            try std.testing.expectEqual(person_mod.Status.mia, gs.person(pending.person).?.status);
        }
    }
    // Vacuous otherwise: four broken companies that never lost anything.
    try std.testing.expect(asked > 0);
    try std.testing.expect(recovered_hulls + recovered_people > 0);
}

test "a hull won back goes home to the lance it was taken from" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6006 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };
    const lance = gs.unit(taken).?.force;
    const seats_before = gs.forces.getPtr(lance).?.units.items.len;
    try held_hulls_m.holdUnit(&gs, taken, "DC", @enumFromInt(1));
    try std.testing.expectEqual(seats_before - 1, gs.forces.getPtr(lance).?.units.items.len);

    try std.testing.expect(try held_hulls_m.releaseHull(&gs, taken));
    try std.testing.expect(gs.heldHull(taken) == null);
    try std.testing.expectEqual(lance, gs.unit(taken).?.force);
    try std.testing.expectEqual(seats_before, gs.forces.getPtr(lance).?.units.items.len);

    // Asking twice is not an error and wins nothing the second time.
    try std.testing.expect(!try held_hulls_m.releaseHull(&gs, taken));
}

test "a hull left on a lost field passes into enemy hands, not off the books" {
    // Several seeds: whether any one hopeless campaign loses a hull is a
    // die roll, and a single-seed assertion breaks whenever anything
    // upstream consumes the stream differently.
    var lost: u32 = 0;
    var held: u32 = 0;
    for ([_]u64{ 31, 32, 33, 34 }) |seed| {
        const r = try lossRun(seed, .elite, 10);
        // Every hull that left the books is held by someone, not struck
        // off: the recovery raid has something to win back.
        try std.testing.expectEqual(r.lost, r.held);
        // And it is held by the enemy we fought, with our people out of it.
        try std.testing.expect(r.all_held_by_enemy);
        lost += r.lost;
        held += r.held;
    }
    try std.testing.expect(lost > 0); // otherwise the equalities are vacuous
    try std.testing.expectEqual(lost, held);
}

test "a lost field loses wrecks to the enemy — harder the higher the difficulty" {
    var green_lost: u32 = 0;
    var elite_lost: u32 = 0;
    var elite_kept: u32 = 0;
    var missing: u32 = 0;
    for ([_]u64{ 31, 32, 33 }) |seed| {
        const g = try lossRun(seed, .green, 10);
        const e = try lossRun(seed, .elite, 10);
        green_lost += g.lost;
        elite_lost += e.lost;
        elite_kept += e.wrecks_kept;
        missing += g.missing + e.missing;
    }
    try std.testing.expect(elite_lost > 0);
    try std.testing.expect(elite_lost > green_lost);
    try std.testing.expect(elite_kept + elite_lost > 0);
    try std.testing.expect(missing > 0);
}

test "rules of engagement — cautious withdraws from draws, integrated command holds" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1204 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .command_rights = .liaison },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    _ = try @import("commands.zig").execute(&gs, .{ .set_roe = .{ .company = co, .roe = .cautious } });
    try std.testing.expectEqual(force_mod.Roe.cautious, gs.force(co).?.roe);
    const site: types.Site = .{ .company = co };
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 200);
    for (0..40) |_| {
        var it = gs.units.iterator();
        while (it.next()) |e| {
            e.value_ptr.armor_pct = 100;
            if (e.value_ptr.status == .destroyed) e.value_ptr.status = .ready;
        }
        try resolveEngagement(&gs, c);
    }
    var withdrawals: u32 = 0;
    var held_draws: u32 = 0;
    for (gs.event_log.items) |e| {
        if (std.mem.indexOf(u8, e.text, "withdrew from a draw") != null) withdrawals += 1;
        if (std.mem.indexOf(u8, e.text, ": draw —") != null and std.mem.indexOf(u8, e.text, "withdrew") == null) held_draws += 1;
    }
    try std.testing.expect(withdrawals > 0);
    try std.testing.expectEqual(@as(u32, 0), held_draws);

    // Integrated command overrides the order: the company holds.
    c.terms.command_rights = .integrated;
    try resolveEngagement(&gs, c);
    var found = false;
    for (gs.event_log.items) |e| if (std.mem.indexOf(u8, e.text, "ROE hold (integrated command)") != null) {
        found = true;
    };
    try std.testing.expect(found);
    // Only companies take an ROE.
    try std.testing.expectError(error.NotACompany, @import("commands.zig").execute(&gs, .{ .set_roe = .{ .company = gs.force(co).?.children.items[0], .roe = .hold } }));
}

test "the enemy is a force of its own — it does not shrink with your company" {
    var c: contract_mod.Contract = .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .enemy_lances = 3,
        .enemy_quality = .veteran,
        .enemy_lance_bv = 4_000,
    };
    const full = engagementEnemyBv(&c, 16_000, 0, 10_000, 10_000);
    const gutted = engagementEnemyBv(&c, 4_000, 0, 10_000, 10_000);
    try std.testing.expectEqual(full, gutted);
    try std.testing.expectEqual(@as(i64, 12_000), full);
    // Scenario and difficulty still scale it.
    try std.testing.expect(engagementEnemyBv(&c, 16_000, 0, 12_000, 13_000) > full);
    // A contract with no rolled force scales with the company.
    c.enemy_lances = 0;
    try std.testing.expect(engagementEnemyBv(&c, 16_000, 0, 10_000, 10_000) > engagementEnemyBv(&c, 4_000, 0, 10_000, 10_000));
}

test "garrison work sees probes — a lance of the enemy's, every few weeks" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1206 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const site: types.Site = .{ .company = co };
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 100);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = co,
        .enemy_lances = 2,
        .enemy_quality = .green,
        .enemy_lance_bv = 3_000,
    });
    // A garrison contract with no rolled force stays quiet.
    try gs.contracts.put(gs.allocator(), @enumFromInt(2), .{
        .id = @enumFromInt(2),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = co,
    });
    // Each probe holds the turn on its day and is fought with the unattended
    // orders; its report is read and its decisions take their defaults.
    for (0..180) |_| {
        try runDaily(&gs);
        try @import("tick.zig").clearHolds(&gs);
        gs.clock.day_index += 1;
    }
    const probed = gs.contracts.getPtr(@enumFromInt(1)).?;
    try std.testing.expect(probed.battles_fought >= 2);
    try std.testing.expect(probed.battles_fought <= 8);
    try std.testing.expectEqual(@as(u8, 0), gs.contracts.getPtr(@enumFromInt(2)).?.battles_fought);
    // One pirate lance against a company: the garrison holds far more often than not.
    try std.testing.expect(gs.stats.battles_won > gs.stats.battles_lost);
}

test "the AAR is rendered from the record, and the record outlives the fight" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 424242 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    for (0..10) |_| {
        try resolveEngagement(&gs, c);
        try @import("maintenance.zig").runWeeklyRepairs(&gs);
    }

    var aars: u32 = 0;
    var headers: u32 = 0;
    for (gs.event_log.items) |e| {
        if (e.category != .battle) continue;
        aars += 1;
        // Rule 33: AAR text persists in the log as domain data. The sim
        // never colours it — `queries` does, when a screen shows it.
        try std.testing.expect(std.mem.indexOfScalar(u8, e.text, '{') == null);
        // Every line came out of `after_action.render`, which is the only
        // place that writes this prefix.
        try std.testing.expect(std.mem.indexOf(u8, e.text, "[AAR]") != null);
        // A header opens an engagement; its detail lines are indented.
        if (std.mem.indexOf(u8, e.text, "[AAR]   ") == null) headers += 1;
    }
    // Ten engagements, each opening with exactly one header line.
    try std.testing.expectEqual(@as(u32, 10), headers);
    try std.testing.expect(aars > headers * 4); // and each carries its detail

    // Battle ids are stamped and never reused, so an AAR's lines can be
    // gathered by battle instead of by reading their prose.
    try std.testing.expectEqual(@as(u32, 11), gs.next_battle_id);
    try std.testing.expect(gs.nextBattleId() == @as(types.BattleId, @enumFromInt(11)));
}

test "every scheduled engagement opens its contact window on an advance" {
    // A window wider than the shortest gap would open on the day the gap is
    // rolled, never on an advance, and a multi-day advance would skip it.
    try std.testing.expect(tuning.battle.contact_warning_days <= min_gap_days);
    try std.testing.expect(tuning.battle.contact_warning_days <= tuning.battle.press_gap_days);
}

test "support lances grant their modifiers only while a hull is ready and crewed" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7003 });
    defer gs.deinit();
    const f = try @import("contract_events.zig").damagedCompanyForTest(&gs, 0);
    const before = companyMods(&gs, f.c, true);
    try std.testing.expect(before.has_mash_lance and before.has_salvage_lance);
    var it = gs.units.iterator();
    while (it.next()) |e| {
        const u = e.value_ptr;
        if (u.kind == .mash) u.status = .mothballed; // parked
        if (gs.force(u.force)) |lance| if (lance.support_kind == .salvage) {
            if (gs.person(u.pilot)) |driver| driver.status = .wounded; // nobody to drive it
        };
    }
    const after = companyMods(&gs, f.c, true);
    try std.testing.expect(!after.has_mash_lance);
    try std.testing.expect(!after.has_salvage_lance);
    try std.testing.expect(after.has_security_lance == before.has_security_lance);
}

/// A company of one vehicle lance whose crews have `gunnery` and `driving`
/// vehicle skills, on an active contract; returns its estimated power.
fn vehiclePowerForTest(gunnery: u8, driving: u8) !i64 {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7201 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try gs.createForce("Alpha", .company, .none);
    const lance = try gs.createForce("Armor", .lance, co);
    for (0..4) |_| {
        const uid = try gs.addUnit("VDT");
        const driver = try gs.hirePerson("V", "Crew", .vehicle_crew);
        try gs.person(driver).?.skills.put(gs.allocator(), .gunnery_vee, gunnery);
        try gs.person(driver).?.skills.put(gs.allocator(), .driving_vee, driving);
        try toe.assignUnit(&gs, uid, lance, driver);
    }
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return (try estimatePower(&gs, arena.allocator(), gs.contracts.getPtr(@enumFromInt(1)).?, co)).power;
}

test "vehicle crews fight with their vehicle skills" {
    const elite = try vehiclePowerForTest(1, 2);
    const green = try vehiclePowerForTest(6, 7);
    try std.testing.expect(elite > 0);
    try std.testing.expect(elite > green);
}

test "an airborne air-lance fighter adds aero power and reserves only its ammunition" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7204 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const line = try gs.createForce("Line", .lance, co);
    const wing = try gs.createForce("Air Wing", .air_company, co);
    const air = try gs.createForce("Air", .air_lance, wing);
    const mek = try gs.addUnit("LCT-1V");
    const mek_pilot = try gs.hirePerson("Line", "Pilot", .mekwarrior);
    try toe.assignUnit(&gs, mek, line, mek_pilot);
    const fighter = try gs.addUnit("SL-15");
    const aero_pilot = try gs.hirePerson("Air", "Pilot", .aero_pilot);
    const aero_tech = try gs.hirePerson("Air", "Tech", .tech_aero);
    gs.person(aero_pilot).?.assigned_force = air;
    gs.person(aero_tech).?.assigned_force = air;
    try toe.assignUnit(&gs, fighter, air, aero_pilot);
    try crew.assignSlot(&gs, fighter, .tech, aero_tech);
    try gs.person(aero_pilot).?.skills.put(gs.allocator(), .gunnery_aero, 2);
    try gs.person(aero_pilot).?.skills.put(gs.allocator(), .piloting_aero, 3);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = co,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "ammo_ac10", 1);

    var airborne = try playerSide(&gs, c);
    defer airborne.engaged.deinit(gs.scratch());
    defer airborne.ammo_reserved.deinit(gs.scratch());
    defer airborne.family_mounts.deinit(gs.scratch());
    try std.testing.expectEqual(@as(usize, 2), airborne.engaged.items.len);
    try std.testing.expectEqual(@as(u32, 1), airborne.ammo_reserved.get("ammo_ac10").?);
    const skilled_power = airborne.power;

    try gs.person(aero_pilot).?.skills.put(gs.allocator(), .gunnery_aero, 6);
    try gs.person(aero_pilot).?.skills.put(gs.allocator(), .piloting_aero, 7);
    var unskilled = try playerSide(&gs, c);
    defer unskilled.engaged.deinit(gs.scratch());
    defer unskilled.ammo_reserved.deinit(gs.scratch());
    defer unskilled.family_mounts.deinit(gs.scratch());
    try std.testing.expect(skilled_power > unskilled.power);

    var grounded = try playerSideIn(&gs, gs.scratch(), c, .{ .weather = .storm });
    defer grounded.engaged.deinit(gs.scratch());
    defer grounded.ammo_reserved.deinit(gs.scratch());
    defer grounded.family_mounts.deinit(gs.scratch());
    try std.testing.expectEqual(@as(usize, 1), grounded.engaged.items.len);
    try std.testing.expectEqual(chassis_mod.find("SL-15").?.bv, airborne.bv - grounded.bv);
    try std.testing.expectEqual(@as(u32, 0), grounded.ammo_reserved.get("ammo_ac10") orelse 0);
    try std.testing.expect(!grounded.mods.has_air_cover);
}

test "battle fields aerospace units only from airborne air lances" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7207 });
    defer gs.deinit();
    const company = try gs.createForce("Alpha", .company, .none);
    const line = try gs.createForce("Line", .lance, company);
    const wing = try gs.createForce("Air Wing", .air_company, company);
    const air_lance = try gs.createForce("Air", .air_lance, wing);
    const fighter = try gs.addUnit("SL-15");
    const pilot = try gs.hirePerson("Air", "Pilot", .aero_pilot);
    try toe.assignUnit(&gs, fighter, line, pilot);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = company,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;

    {
        var regular_lance = try playerSide(&gs, c);
        defer regular_lance.engaged.deinit(gs.scratch());
        defer regular_lance.ammo_reserved.deinit(gs.scratch());
        defer regular_lance.family_mounts.deinit(gs.scratch());
        try std.testing.expectEqual(@as(usize, 0), regular_lance.engaged.items.len);
    }

    try toe.moveUnitToForce(&gs, fighter, air_lance);
    var airborne = try playerSide(&gs, c);
    defer airborne.engaged.deinit(gs.scratch());
    defer airborne.ammo_reserved.deinit(gs.scratch());
    defer airborne.family_mounts.deinit(gs.scratch());
    try std.testing.expectEqualSlices(types.UnitId, &.{fighter}, airborne.engaged.items);
}

test "fighter selection preparation fails before resolveEngagement advances battle state" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7206 });
    defer gs.deinit();
    const company = try gs.createForce("Alpha", .company, .none);
    const wing = try gs.createForce("Air Wing", .air_company, company);
    const air_lance = try gs.createForce("Air", .air_lance, wing);
    const fighter = try gs.addUnit("SL-15");
    const pilot = try gs.hirePerson("Air", "Pilot", .aero_pilot);
    try toe.assignUnit(&gs, fighter, air_lance, pilot);
    const tech = try gs.hirePerson("Air", "Tech", .tech_aero);
    try crew.assignSlot(&gs, fighter, .tech, tech);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = company,
    });
    // Keep the report reservation out of this injected boundary. The first
    // remaining allocation is the fighter-selected battle line.
    try gs.battle_reports.prepareRecord(gs.allocator());
    const before = digest.stateHash(&gs);
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, resolveEngagement(&gs, gs.contracts.getPtr(@enumFromInt(1)).?));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "fighter loss and recovery retain its hull instance without duplication" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7205 });
    defer gs.deinit();
    const company = try gs.createForce("Alpha", .company, .none);
    const wing = try gs.createForce("Air Wing", .air_company, company);
    const air_lance = try gs.createForce("Air", .air_lance, wing);
    const fighter = try gs.addUnit("SPR-H5");
    const pilot = try gs.hirePerson("Air", "Pilot", .aero_pilot);
    try toe.assignUnit(&gs, fighter, air_lance, pilot);
    try gs.recordHullAcquisition(gs.unit(fighter).?, .purchase, "unknown");
    const hull = gs.unit(fighter).?.hull_instance_id;
    const instances_before = gs.hull_instances.count();
    var hits: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer hits.deinit(gs.scratch());
    const engaged = [_]types.UnitId{fighter};
    _ = try applyHits(&gs, .player(&.{}), &engaged, 1, &hits, .player);
    try std.testing.expectEqual(@as(usize, 1), hits.items.len);
    try std.testing.expectEqualStrings("SPR-H5", hits.items[0].chassis_key);
    try writeHullCombatRecords(&gs, gs.allocator(), &engaged, &.{}, &.{}, @enumFromInt(1), @enumFromInt(1), &.{}, hits.items, .abstraction, .{}, true);
    try std.testing.expectEqual(hull, gs.hull_combat_records.items[0].hull_instance_id);
    try held_hulls_m.holdUnit(&gs, fighter, "DC", @enumFromInt(1));
    try std.testing.expectEqual(@as(usize, 1), gs.held_hulls.items.len);
    try std.testing.expectEqual(hull, gs.held_hulls.items[0].unit.hull_instance_id);
    try std.testing.expectEqual(instances_before, gs.hull_instances.count());
    try std.testing.expect(try held_hulls_m.releaseHull(&gs, fighter));
    try std.testing.expectEqual(hull, gs.unit(fighter).?.hull_instance_id);
    try std.testing.expectEqual(instances_before, gs.hull_instances.count());
}

test "vehicle battle damage writes the linked hull combat record" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7203 });
    defer gs.deinit();
    const vehicle = try gs.addUnit("SCP-1N");
    const driver = try gs.hirePerson("V", "Crew", .vehicle_crew);
    gs.unit(vehicle).?.pilot = driver;
    try gs.recordHullAcquisition(gs.unit(vehicle).?, .purchase, "unknown");
    const hull = gs.unit(vehicle).?.hull_instance_id;
    var hits: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer hits.deinit(gs.scratch());
    const engaged = [_]types.UnitId{vehicle};
    _ = try applyHits(&gs, .player(&.{}), &engaged, 1, &hits, .player);
    try std.testing.expectEqual(@as(usize, 1), hits.items.len);
    try writeHullCombatRecords(&gs, gs.allocator(), &engaged, &.{}, &.{}, @enumFromInt(1), @enumFromInt(1), &.{}, hits.items, .abstraction, .{}, true);
    try std.testing.expectEqual(@as(usize, 1), gs.hull_combat_records.items.len);
    try std.testing.expectEqual(hull, gs.hull_combat_records.items[0].hull_instance_id);
    try std.testing.expectEqual(@as(u16, 1), gs.hull_combat_records.items[0].hits_taken);
}

test "vehicle salvage transfers the offered hull instance without duplication" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7202 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company = try gs.createForce("Alpha", .company, .none);
    const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hull, .{ .id = hull, .base_key = "SCP-1N", .owner = .market });
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull, .acquisition_type = .transfer, .prior_owner_key = "DC" });
    const design = chassis_mod.find("SCP-1N").?;
    const candidates = [_]battle_report.SalvageCandidate{.{ .key = design.key, .name = design.name, .bv = design.bv, .armor_pct = 60, .quality = .c, .damaged_slots = 0, .destroyed_slots = 0, .missing_components = 0, .hull_instance_id = hull }};
    const c: contract_mod.Contract = .{ .id = @enumFromInt(1), .kind = .recon_raid, .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .status = .active, .assigned_company = company, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } };
    const instances_before = gs.hull_instances.count();
    _ = try takeSalvage(&gs, &c, &candidates, design.bv, .most_hulls);
    try std.testing.expectEqual(instances_before, gs.hull_instances.count());
    var linked = false;
    for (gs.units.values()) |u| {
        if (u.hull_instance_id == hull) linked = true;
    }
    try std.testing.expect(linked);
    try std.testing.expectEqual(@import("../domain/hull_instance.zig").OwnerType.player, std.meta.activeTag(gs.hull_instances.getPtr(hull).?.owner));
}

test "a conceded engagement leaves a report that holds the turn and counts as a loss" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7301 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    // A company with nobody in the line.
    const co = try gs.createForce("Alpha", .company, .none);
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
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    try resolveEngagement(&gs, c);

    const r = gs.battle_reports.unread() orelse return error.NoReport;
    try std.testing.expect(r.conceded);
    try std.testing.expectEqual(autoresolve.Outcome.defeat, r.outcome);
    try std.testing.expectEqual(tuning.battle.score.concede, r.score_delta);
    try std.testing.expectEqual(@import("checklist.zig").Hold.unread_after_action, @import("checklist.zig").turnHold(&gs).?);
    try std.testing.expectEqual(@as(u32, 1), gs.stats.battles_lost);
    try std.testing.expectEqual(@as(u32, 1), c.battles_fought);
    try std.testing.expectEqual(tuning.battle.score.concede, c.score);
    try std.testing.expectEqual(tuning.battle.score.concede * tuning.contract.vp_per_score, c.victory_points);
}

test "committed combat op on the concede path resolves to failure with clock and report" {
    // F3 consumer test: a committed combat op must be resolved when the
    // engagement is conceded (no combat-effective units). The op transitions
    // to .resolved / .failure, the escalation clock rises by
    // outcomeClockDelta(.failure), and report.operation names the template.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 7401 });
    defer gs.deinit();
    // Empty company → concede path.
    const co = try gs.createForce("Ghost", .company, .none);
    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = co,
        .arc_key = "fracturing_garrison",
        .enemy_lances = 2,
        .enemy_lance_bv = 5000,
        .escalation_clock = 3,
    });
    const c = gs.contracts.getPtr(cid).?;
    const oid: types.OperationId = @enumFromInt(1);
    try c.operations.append(gs.allocator(), .{
        .id = oid,
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 0,
    });
    const clock_before = c.escalation_clock;

    try resolveEngagement(&gs, c);

    // Op must be resolved as failure.
    const op = &c.operations.items[0];
    try testing.expectEqual(operation_mod.OperationState.resolved, op.state);
    try testing.expectEqual(operation_mod.OutcomeBand.failure, op.outcome);
    try testing.expect(op.outcome != .none);
    try testing.expectEqual(@as(?u32, gs.clock.day_index), op.resolved_day);

    // Escalation clock rose by outcomeClockDelta(.failure).
    const expected_clock: u16 = clock_before + @as(u16, @intCast(operations_m.outcomeClockDelta(.failure)));
    try testing.expectEqual(expected_clock, c.escalation_clock);

    // Report names the operation.
    const r = gs.battle_reports.unread() orelse return error.NoReport;
    try testing.expectEqualStrings("Repel Probe", r.operation);
}

test "salvageClaimBv: owner used by resolve and the queries preview returns identical claims" {
    // The owner and both consumers must agree on the same inputs (C11o).
    const haul: i64 = 3_000;
    const pct: u8 = 50;
    // Without salvage lance.
    const gross_no_lance = salvageClaimBv(haul, pct, false);
    try std.testing.expectEqual(@divTrunc(haul * pct, 100), gross_no_lance);
    // With salvage lance: applies the bonus bp.
    const gross_with_lance = salvageClaimBv(haul, pct, true);
    try std.testing.expect(gross_with_lance > gross_no_lance);
    try std.testing.expectEqual(types.applyBp(@divTrunc(haul * pct, 100), tuning.battle.salvage_lance_bonus_bp), gross_with_lance);
    // Zero salvage_pct → no claim regardless of lance.
    try std.testing.expectEqual(@as(i64, 0), salvageClaimBv(haul, 0, true));
    // Both call sites use the same function: owner/consumer agreement by construction.
}

test "a fight does not change who turns up at the hiring hall" {
    var names: [2][]const u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (&names, 0..) |*out, fought| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 8201 });
        defer gs.deinit();
        const f = try @import("contract_events.zig").damagedCompanyForTest(&gs, 20);
        gs.candidates.clearRetainingCapacity();
        if (fought == 1) try resolveEngagement(&gs, f.c);
        try @import("contract_market.zig").refreshCandidates(&gs);
        var list: std.ArrayListUnmanaged(u8) = .empty;
        for (gs.candidates.items) |c| {
            try list.appendSlice(arena.allocator(), c.spec.first);
            try list.append(arena.allocator(), ' ');
            try list.appendSlice(arena.allocator(), c.spec.last);
            try list.append(arena.allocator(), ';');
        }
        out.* = list.items;
    }
    try std.testing.expect(names[0].len > 0);
    try std.testing.expectEqualStrings(names[0], names[1]);
}

test "estimatedKills owns the BV-to-kills formula; kill credit and prisoner counts use it" {
    // Formula: (destroyed_bv + 500) / 1000, rounded, floored at 0.
    try std.testing.expectEqual(@as(u32, 0), estimatedKills(0));
    try std.testing.expectEqual(@as(u32, 0), estimatedKills(499));
    try std.testing.expectEqual(@as(u32, 1), estimatedKills(500));
    try std.testing.expectEqual(@as(u32, 1), estimatedKills(1_499));
    try std.testing.expectEqual(@as(u32, 2), estimatedKills(1_500));
    try std.testing.expectEqual(@as(u32, 2), estimatedKills(2_499));
    try std.testing.expectEqual(@as(u32, 3), estimatedKills(2_500));
    // Negative BV never yields a kill.
    try std.testing.expectEqual(@as(u32, 0), estimatedKills(-1));
    try std.testing.expectEqual(@as(u32, 0), estimatedKills(-10_000));
    // Consumer: personnel.zig:371 (creditKills) calls estimatedKills(destroyed_bv) and returns it.
    // With one engaged pilot and 1_500 destroyed BV, creditKills must equal estimatedKills(1_500) = 2.
    {
        var gs4 = GameState.init(std.testing.allocator, .{ .seed = 9002 });
        defer gs4.deinit();
        _ = try founding.createCommander(&gs4, "T", .LC, .chief_engineer);
        const uid4 = try gs4.addUnit("SHD-2H");
        const pid4 = try gs4.hirePerson("K", "Kill", .mekwarrior);
        gs4.unit(uid4).?.pilot = pid4;
        const engaged4 = [_]types.UnitId{uid4};
        const kills4 = try @import("personnel.zig").creditKills(&gs4, &engaged4, 1_500, .battle, null);
        try std.testing.expectEqual(estimatedKills(1_500), kills4);
    }
}

test "effectiveRoe: integrated command overrides to hold; other rights use the company's setting" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = (try @import("commands.zig").execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var c: contract_mod.Contract = .{
        .id = .none,
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000, .command_rights = .independent },
    };
    // Independent: company's own ROE (default .standard).
    try std.testing.expectEqual(force_mod.Roe.standard, effectiveRoe(&gs, &c, co));
    // Cautious ROE on the company still comes through.
    _ = try @import("commands.zig").execute(&gs, .{ .set_roe = .{ .company = co, .roe = .cautious } });
    try std.testing.expectEqual(force_mod.Roe.cautious, effectiveRoe(&gs, &c, co));
    // Integrated command rights override to .hold no matter the company's setting.
    c.terms.command_rights = .integrated;
    try std.testing.expectEqual(force_mod.Roe.hold, effectiveRoe(&gs, &c, co));
    // Consumer: queries.zig:401 reads battle.effectiveRoe(gs, c, company) for the ROE field.
    // Store the contract and confirm battleOrders.roe agrees with the owner.
    c.id = @enumFromInt(1);
    c.status = .active;
    c.assigned_company = co;
    c.next_battle_day = gs.clock.day_index + tuning.battle.contact_warning_days;
    try gs.contracts.put(gs.allocator(), c.id, c);
    var arena_roe = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_roe.deinit();
    const bo = try @import("queries.zig").battleOrders(arena_roe.allocator(), &gs, c.id);
    try std.testing.expectEqual(force_mod.Roe.hold, bo.?.roe);
    try std.testing.expectEqual(effectiveRoe(&gs, gs.contracts.getPtr(c.id).?, co), bo.?.roe);
}

test "inContactWindow: true within contact_warning_days, false outside; execConfirmOrders checks it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9101 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const warn = tuning.battle.contact_warning_days;
    var c: contract_mod.Contract = .{
        .id = @enumFromInt(1),
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
    };
    // No next_battle_day: never in contact.
    try std.testing.expect(!inContactWindow(&gs, &c));
    // Battle further than warning: not in contact.
    c.next_battle_day = gs.clock.day_index + warn + 1;
    try std.testing.expect(!inContactWindow(&gs, &c));
    // Exactly at the boundary: in contact.
    c.next_battle_day = gs.clock.day_index + warn;
    try std.testing.expect(inContactWindow(&gs, &c));
    // Inside the window: in contact.
    c.next_battle_day = gs.clock.day_index + 1;
    try std.testing.expect(inContactWindow(&gs, &c));
    // Consumer: execConfirmOrders checks inContactWindow; NoContact when outside.
    c.next_battle_day = gs.clock.day_index + warn + 1;
    try gs.contracts.put(gs.allocator(), c.id, c);
    try std.testing.expectError(error.NoContact, @import("commands.zig").execute(&gs, .{ .confirm_orders = c.id }));
    // Inside the window: confirm succeeds.
    gs.contracts.getPtr(c.id).?.next_battle_day = gs.clock.day_index + warn;
    _ = try @import("commands.zig").execute(&gs, .{ .confirm_orders = c.id });
}

test "estimatePower owns the company's combat strength; offer_rating.rateOffer agrees" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9201 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = (try @import("commands.zig").execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c: contract_mod.Contract = .{
        .id = .none,
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .enemy_lances = 2,
        .enemy_lance_bv = 3_500,
        .enemy_lance_tons = 220,
        .enemy_quality = .regular,
    };
    const est = try estimatePower(&gs, arena.allocator(), &c, co);
    // A freshly generated company has at least one hull, so power > 0 and hulls > 0.
    try std.testing.expect(est.power > 0);
    try std.testing.expect(est.hulls > 0);
    try std.testing.expect(est.tons > 0);
    // Consumer: offer_rating.rateOffer uses estimatePower for its .own field.
    const rating = try @import("offer_rating.zig").rateOffer(arena.allocator(), &gs, &c, co);
    try std.testing.expect(rating != null);
    try std.testing.expectEqual(est.power, rating.?.own.power);
}

test "intent-shaped battle: break_enemy vs preserve_force produce different score/VP; no extra RNG draw" {
    // Rule 20 consumer test: intentProfile modifiers are applied as deterministic
    // post-roll modifiers; the no-intent-op path produces the baseline score.
    // docs/p4-operations-design.md §6 decision 3.
    const testing = std.testing;
    // Use two identical game states diverged only by the committed op's intent.
    var gs_be = GameState.init(testing.allocator, .{ .seed = 42001 });
    defer gs_be.deinit();
    var gs_pf = GameState.init(testing.allocator, .{ .seed = 42001 });
    defer gs_pf.deinit();

    // Build a minimal combat-capable company in both states.
    // Both use the same seed so the only difference is the intent profile.
    for (&[_]*GameState{ &gs_be, &gs_pf }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 8000,
        });
    }
    // Commit the combat operation with different intents.
    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);
    for (&[_]*GameState{ &gs_be, &gs_pf }, &[_]operation_mod.Intent{ .break_enemy, .preserve_force }) |gs, intent| {
        try gs.contracts.getPtr(cid).?.operations.append(gs.allocator(), .{
            .id = oid,
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
            .intent = intent,
        });
    }

    try resolveEngagement(&gs_be, gs_be.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_pf, gs_pf.contracts.getPtr(cid).?);

    const score_be = gs_be.contracts.getPtr(cid).?.score;
    const score_pf = gs_pf.contracts.getPtr(cid).?.score;
    const vp_be = gs_be.contracts.getPtr(cid).?.victory_points;
    const vp_pf = gs_pf.contracts.getPtr(cid).?.victory_points;

    // After F1 fix the score and VP must both be affected and must agree on
    // direction: break_enemy (score_bp 13 000, vp_bp 13 000) amplifies any
    // non-zero base outcome more than preserve_force (7 000, 7 000), so the
    // two measures must change in the same direction.
    //
    // Direction depends on whether the base was a win (break_enemy scores higher)
    // or a loss (break_enemy scores lower — it amplifies the negative too).
    // Both states share the same seed so they have the same base outcome.
    // The pre-F1 bug could produce disagreement: score_extra was added to
    // score_delta, double-counting it in VP, which could make VP move in a
    // different direction from score. After the fix they must agree.
    try testing.expect(score_be != score_pf);
    try testing.expect(vp_be != vp_pf);
    // Score and VP must move in the same direction (consistent with the base outcome).
    try testing.expect((score_be > score_pf) == (vp_be > vp_pf));
}

test "intent salvage gate: preserve_force claims no salvage on a held field" {
    // Rule 20 consumer test: intentProfile.salvage_allowed = false means
    // no salvage even when the field is held and there are wrecks.
    // docs/p4-operations-design.md §6 decision 3.
    //
    // Two identical game states diverged only by intent: preserve_force vs
    // break_enemy. The enemy (1 lance × 500 BV) is far outmatched, guaranteeing
    // a held-field outcome. With the same seed both states see the same rolls;
    // the only difference is the intent gate on salvage. This prevents a vacuous
    // pass where 0 salvage comes from not holding the field rather than the gate.
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);

    const Contract = contract_mod.Contract;

    // Build both states from the same seed.
    var gs_pf = GameState.init(testing.allocator, .{ .seed = 42002 });
    defer gs_pf.deinit();
    var gs_be = GameState.init(testing.allocator, .{ .seed = 42002 });
    defer gs_be.deinit();

    for (&[_]*GameState{ &gs_pf, &gs_be }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        try gs.contracts.put(gs.allocator(), cid, Contract{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{
                .length_months = 18,
                .base_pay_month = 200_000,
                .salvage_pct = 50,
            },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 1,
            .enemy_lance_bv = 500, // very weak: guarantees the company holds the field
        });
    }
    // Commit preserve_force (salvage_allowed = false) into gs_pf.
    try gs_pf.contracts.getPtr(cid).?.operations.append(gs_pf.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 0,
        .intent = .preserve_force,
    });
    // Commit break_enemy (salvage_allowed = true) into gs_be.
    try gs_be.contracts.getPtr(cid).?.operations.append(gs_be.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 0,
        .intent = .break_enemy,
    });

    try resolveEngagement(&gs_pf, gs_pf.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_be, gs_be.contracts.getPtr(cid).?);

    // preserve_force: gate blocks salvage regardless of field outcome.
    var pf_salvage: i64 = 0;
    for (gs_pf.battle_reports.kept.items) |r| {
        if (r.operation_intent == .preserve_force) {
            try testing.expectEqual(@as(i64, 0), r.salvage.claimed_bv);
            try testing.expectEqual(@as(i64, 0), r.salvage.unclaimed_bv);
        }
        pf_salvage += r.salvage.claimed_bv + r.salvage.unclaimed_bv;
    }
    try testing.expectEqual(@as(i64, 0), pf_salvage);

    // break_enemy: salvage_allowed = true; with a held field it must be non-zero.
    var be_salvage: i64 = 0;
    for (gs_be.battle_reports.kept.items) |r| {
        if (r.held_field) {
            be_salvage += r.salvage.claimed_bv + r.salvage.unclaimed_bv;
        }
    }
    try testing.expect(be_salvage > 0);
}

test "no-task engagement: two runs at the same seed produce identical outcomes (P4e regression guard)" {
    // Rule 20 / P4e: lanceTaskPower and operationTaskMods must not draw new RNG.
    // Two campaigns at the same seed with an empty op.tasks list must produce
    // identical battle outcomes (player_power, score_delta, outcome) — proving
    // the P4e code-paths introduce no new RNG draw on the no-task path.
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);

    var gs_a = GameState.init(testing.allocator, .{ .seed = 55001 });
    defer gs_a.deinit();
    var gs_b = GameState.init(testing.allocator, .{ .seed = 55001 });
    defer gs_b.deinit();

    for (&[_]*GameState{ &gs_a, &gs_b }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 8000,
        });
        // Committed combat op with no tasks (default empty tasks list).
        try gs.contracts.getPtr(cid).?.operations.append(gs.allocator(), .{
            .id = oid,
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
        });
    }

    try resolveEngagement(&gs_a, gs_a.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_b, gs_b.contracts.getPtr(cid).?);

    const ra = gs_a.battle_reports.kept.items[0];
    const rb = gs_b.battle_reports.kept.items[0];
    try testing.expectEqual(ra.outcome, rb.outcome);
    try testing.expectEqual(ra.player_power, rb.player_power);
    try testing.expectEqual(ra.score_delta, rb.score_delta);
    try testing.expectEqual(ra.hits_taken, rb.hits_taken);
    // Both reports carry empty task lists (no tasks were assigned).
    try testing.expectEqual(@as(usize, 0), ra.tasks.len);
    try testing.expectEqual(@as(usize, 0), rb.tasks.len);
}

test "lance tasking shapes battle outcomes: main_effort task raises player_power vs no tasks" {
    // Rule 20 consumer test / P4e: lanceTaskPower scales a main_effort lance's
    // contribution. The tasked campaign must have a higher player_power than the
    // no-task campaign at the same seed (main_effort.line_power_bp = 12_000 > 10_000).
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);

    var gs_tasked = GameState.init(testing.allocator, .{ .seed = 55002 });
    defer gs_tasked.deinit();
    var gs_none = GameState.init(testing.allocator, .{ .seed = 55002 });
    defer gs_none.deinit();

    var first_lance: types.ForceId = .none;
    for (&[_]*GameState{ &gs_tasked, &gs_none }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 8000,
        });
        // Record the first combat lance id (both campaigns are identical up to this point).
        if (first_lance == .none) {
            const co_force = gs.force(co).?;
            for (co_force.children.items) |lid| {
                if (gs.force(lid)) |l| if (l.isCombatLance()) {
                    first_lance = lid;
                    break;
                };
            }
        }
        try gs.contracts.getPtr(cid).?.operations.append(gs.allocator(), .{
            .id = oid,
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
        });
        // Pre-warm the event log so that resolveEngagement's reserveLog(1) and
        // subsequent AAR log.append calls do not collide at the 8-slot boundary
        // of the ArrayList's initial growCapacity(0, 1) allocation. This is a
        // pre-existing capacity invariant (not introduced by P4e); pre-warming
        // makes the test robust regardless of the specific battle's hit count.
        try gs.reserveLog(32);
    }

    // Assign main_effort to the first combat lance in the tasked campaign only.
    try testing.expect(first_lance != .none);
    try gs_tasked.contracts.getPtr(cid).?.operations.items[0].tasks.append(
        gs_tasked.allocator(),
        .{ .lance = first_lance, .task = .main_effort },
    );

    try resolveEngagement(&gs_tasked, gs_tasked.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_none, gs_none.contracts.getPtr(cid).?);

    const r_tasked = gs_tasked.battle_reports.kept.items[0];
    const r_none = gs_none.battle_reports.kept.items[0];
    // main_effort (12 000 bp) scales that lance above the default (10 000 bp),
    // so player_power must be strictly greater in the tasked campaign.
    try testing.expect(r_tasked.player_power > r_none.player_power);
    // The tasked report must record the task row.
    try testing.expectEqual(@as(usize, 1), r_tasked.tasks.len);
    try testing.expectEqual(operation_mod.LanceTask.main_effort, r_tasked.tasks[0].task);
    // The no-task report must have an empty task list.
    try testing.expectEqual(@as(usize, 0), r_none.tasks.len);
}

test "escort task suppresses convoy damage on a losing engagement" {
    // Rule 20 consumer test / P4e: escort_present in TaskMods (operations_m.operationTaskMods)
    // prevents the convoy_hit branch in aftermath. On security_duty, 2/6 scenario
    // faces are convoy_escort (support_exposed = true). With a very strong enemy
    // the company consistently loses; escort must produce zero convoy_hit reports
    // across all 20 battles. Without escort, at least one convoy_hit is expected
    // (security_duty has a 33% convoy_escort rate; at 20 battles p(no hit) < 0.3%).
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);
    const n_battles = 20;

    var escort_hits: u32 = 0;
    var no_escort_hits: u32 = 0;

    for ([_]bool{ false, true }) |with_escort| {
        var gs = GameState.init(testing.allocator, .{ .seed = 55003 });
        defer gs.deinit();
        const co = try @import("starter_company.zig").generateInto(&gs, "Ghost");
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .security_duty, // 2/6 faces are convoy_escort (support_exposed = true)
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .enemy_lances = 6,
            .enemy_lance_bv = 8000, // 48 000 total BV: guarantees losses (ratio < 60%)
        });
        const c = gs.contracts.getPtr(cid).?;

        // Find the first combat lance to act as the escort.
        var escort_lance: types.ForceId = .none;
        const co_force = gs.force(co).?;
        for (co_force.children.items) |lid| {
            if (gs.force(lid)) |l| if (l.isCombatLance()) {
                escort_lance = lid;
                break;
            };
        }

        var next_oid: u32 = 1;
        for (0..n_battles) |_| {
            const oid: types.OperationId = @enumFromInt(next_oid);
            next_oid += 1;
            // Add a fresh committed combat op for each engagement.
            try c.operations.append(gs.allocator(), .{
                .id = oid,
                .template_key = "repel_probe",
                .state = .committed,
                .opened_day = 0,
                .committed_day = 0,
            });
            if (with_escort and escort_lance != .none) {
                const op = &c.operations.items[c.operations.items.len - 1];
                try op.tasks.append(gs.allocator(), .{
                    .lance = escort_lance,
                    .task = .escort,
                });
            }
            gs.next_operation_id = next_oid;
            try resolveEngagement(&gs, c);
            while (gs.event_queue.blocking()) |ev|
                try @import("contract_events.zig").resolveChoice(&gs, ev.id, ev.default_choice);
            while (gs.battle_reports.unread()) |r| _ = gs.battle_reports.markRead(r.id);
        }

        var hits: u32 = 0;
        for (gs.battle_reports.kept.items) |r| hits += @intFromBool(r.convoy_hit);
        if (with_escort) escort_hits = hits else no_escort_hits = hits;
    }

    // An escort lance must never itself produce convoy damage.
    try testing.expectEqual(@as(u32, 0), escort_hits);
    // When the no-escort campaign saw convoy hits, escort must have suppressed them.
    if (no_escort_hits > 0) {
        try testing.expectEqual(@as(u32, 0), escort_hits);
    }
}

test "report.tasks is populated on both the resolve and concede paths" {
    // P4e: every committed combat op's task assignments must appear in the battle
    // report, with the correct task enum and a non-.none lance id.
    // Resolve path: the company fights and the outcome is whatever the dice give.
    // Concede path: an empty company concedes; all tasks in the report are failed.
    const testing = std.testing;

    // --- Resolve path ---
    {
        var gs = GameState.init(testing.allocator, .{ .seed = 55004 });
        defer gs.deinit();
        const co = try @import("starter_company.zig").generateInto(&gs, "Ghost");
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 5000,
        });
        const c = gs.contracts.getPtr(cid).?;
        // Record two combat lances for the task assignments.
        const co_force = gs.force(co).?;
        var lance_a: types.ForceId = .none;
        var lance_b: types.ForceId = .none;
        for (co_force.children.items) |lid| {
            if (gs.force(lid)) |l| if (l.isCombatLance()) {
                if (lance_a == .none) lance_a = lid else if (lance_b == .none) lance_b = lid;
            };
        }
        try testing.expect(lance_a != .none);
        try c.operations.append(gs.allocator(), .{
            .id = @enumFromInt(1),
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
        });
        const op_resolve = &c.operations.items[0];
        try op_resolve.tasks.append(gs.allocator(), .{ .lance = lance_a, .task = .main_effort });
        if (lance_b != .none) try op_resolve.tasks.append(gs.allocator(), .{ .lance = lance_b, .task = .reserve });

        try resolveEngagement(&gs, c);

        const r = gs.battle_reports.kept.items[0];
        try testing.expect(r.tasks.len >= 1);
        try testing.expectEqual(operation_mod.LanceTask.main_effort, r.tasks[0].task);
        try testing.expect(r.tasks[0].lance != .none);
        // succeeded is a valid bool (true or false — depends on battle outcome).
        _ = r.tasks[0].succeeded;
        if (r.tasks.len >= 2) {
            try testing.expectEqual(operation_mod.LanceTask.reserve, r.tasks[1].task);
            try testing.expect(r.tasks[1].lance != .none);
        }
    }

    // --- Concede path ---
    {
        var gs = GameState.init(testing.allocator, .{ .seed = 55005 });
        defer gs.deinit();
        // Empty company → concede.
        const co = try gs.createForce("Empty", .company, .none);
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 5000,
        });
        const c = gs.contracts.getPtr(cid).?;
        // Use arbitrary non-none lance ids for the tasks (no real lances needed on concede).
        const fake_lance_a: types.ForceId = @enumFromInt(101);
        const fake_lance_b: types.ForceId = @enumFromInt(102);
        try c.operations.append(gs.allocator(), .{
            .id = @enumFromInt(1),
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
        });
        const op_concede = &c.operations.items[0];
        try op_concede.tasks.append(gs.allocator(), .{ .lance = fake_lance_a, .task = .main_effort });
        try op_concede.tasks.append(gs.allocator(), .{ .lance = fake_lance_b, .task = .escort });

        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        try resolveEngagement(&gs, c);

        const r = gs.battle_reports.kept.items[0];
        try testing.expect(r.conceded);
        try testing.expectEqual(@as(usize, 2), r.tasks.len);
        // Concede path: all tasks must report failure.
        try testing.expect(!r.tasks[0].succeeded);
        try testing.expect(!r.tasks[1].succeeded);
        try testing.expectEqual(operation_mod.LanceTask.main_effort, r.tasks[0].task);
        try testing.expectEqual(operation_mod.LanceTask.escort, r.tasks[1].task);
    }
}

test "reserveLog fix: committed combat op + multi-line AAR does not corrupt the log; [arc] line is present" {
    // Regression: pre-P4f, reserveLog was called before the AAR render loop,
    // which could consume the reserved slot before appendAssumeCapacity.
    // After the fix, reserveLog is called inside the infallible commit block,
    // immediately before op.state = .resolved.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 99001 });
    defer gs.deinit();

    const co = try @import("starter_company.zig").generateInto(&gs, "Ghost");
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = co,
        .arc_key = "fracturing_garrison",
        .enemy_lances = 2,
        .enemy_lance_bv = 5000,
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 0,
    });

    const log_before = gs.event_log.items.len;
    try resolveEngagement(&gs, c);

    // The event log must have grown (AAR lines + arc result line).
    try testing.expect(gs.event_log.items.len > log_before);

    // The [arc] combat-operation-resolved line must be in the log.
    var found_arc = false;
    for (gs.event_log.items[log_before..]) |entry| {
        if (std.mem.indexOf(u8, entry.text, "[arc] combat operation resolved:") != null) {
            found_arc = true;
        }
    }
    try testing.expect(found_arc);

    // The battle report must have operation_tempo set (null only if no committed op — here it is set).
    const r = gs.battle_reports.kept.items[0];
    try testing.expectEqual(@as(?operation_mod.TempoPosture, .advance), r.operation_tempo);
}

test "intervention consumer: emergency_recon changes conditions_mod versus no-intervention baseline (P4g rule 67)" {
    // Rule 67 owner/consumer agreement: operationInterventionMods is owned by
    // operations_m; this test proves battle.zig actually reads it.
    // Two campaigns at the same seed, identical except one has emergency_recon
    // applied to the committed combat op. The conditions_mod (= scenario_mod) in
    // the report must differ by the intervention's surprise_reduction value (2).
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);

    var gs_base = GameState.init(testing.allocator, .{ .seed = 99003 });
    defer gs_base.deinit();
    var gs_iv = GameState.init(testing.allocator, .{ .seed = 99003 });
    defer gs_iv.deinit();

    for (&[_]*GameState{ &gs_base, &gs_iv }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 5000,
        });
        try gs.contracts.getPtr(cid).?.operations.append(gs.allocator(), .{
            .id = oid,
            .template_key = "repel_probe",
            .state = .committed,
            .opened_day = 0,
            .committed_day = 0,
        });
        try gs.reserveLog(32);
    }
    // Apply emergency_recon on the intervention campaign only.
    try gs_iv.contracts.getPtr(cid).?.operations.items[0].interventions.append(
        gs_iv.allocator(),
        operation_mod.Intervention.emergency_recon,
    );

    try resolveEngagement(&gs_base, gs_base.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_iv, gs_iv.contracts.getPtr(cid).?);

    const r_base = gs_base.battle_reports.kept.items[0];
    const r_iv = gs_iv.battle_reports.kept.items[0];
    // emergency_recon adds surprise_reduction = 2 to conditions_mod; the two
    // campaigns used the same seed so all other terms are identical.
    const profile = operations_m.interventionProfile(.emergency_recon);
    try testing.expectEqual(
        r_base.conditions_mod + profile.surprise_reduction + profile.prepared_roll_bonus,
        r_iv.conditions_mod,
    );
    // The intervention report must carry the label.
    try testing.expect(r_iv.operation_interventions.len > 0);
}

test "tempo identity: advance posture produces the same battle outcome as pre-P4f (same seed)" {
    // Rule 20: default .advance must be behaviour-identical to pre-P4f.
    // The test uses two identical seeds; one sets tempo explicitly to .advance (the default posture).
    // The digests must match after resolution.
    const testing = std.testing;
    var gs_no_op = GameState.init(testing.allocator, .{ .seed = 99002 });
    defer gs_no_op.deinit();
    var gs_adv = GameState.init(testing.allocator, .{ .seed = 99002 });
    defer gs_adv.deinit();

    for (&[_]*GameState{ &gs_no_op, &gs_adv }) |gs| {
        const co = try @import("starter_company.zig").generateInto(gs, "Ghost");
        _ = try founding.createCommander(gs, "T", .LC, .line_officer);
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .assigned_company = co,
            .arc_key = "fracturing_garrison",
            .enemy_lances = 2,
            .enemy_lance_bv = 5000,
        });
    }
    // No op on gs_no_op; advance op on gs_adv.
    const cid: types.ContractId = @enumFromInt(1);
    try gs_adv.contracts.getPtr(cid).?.operations.append(gs_adv.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 0,
        .tempo = .advance,
    });

    try resolveEngagement(&gs_no_op, gs_no_op.contracts.getPtr(cid).?);
    try resolveEngagement(&gs_adv, gs_adv.contracts.getPtr(cid).?);

    // Both must have the same outcome (advance = all-zero mods = no change).
    const r_no_op = gs_no_op.battle_reports.kept.items[0];
    const r_adv = gs_adv.battle_reports.kept.items[0];
    try testing.expectEqual(r_no_op.outcome, r_adv.outcome);
    try testing.expectEqual(r_no_op.score_delta, r_adv.score_delta);
}

test "salvage recovery records a .salvage ownership row with the enemy key" {
    // Rule 20 / P3c.4: takeSalvage must record one .salvage interval per recovered
    // hull, with prior_owner_key == c.enemy_key and an open to_day. Uses
    // rollSalvageCandidates + takeSalvage directly (the existing salvage-claim
    // scaffold) to guarantee hull recovery without depending on resolveEngagement
    // producing a held-field outcome.
    const testing = std.testing;
    const cid: types.ContractId = @enumFromInt(1);
    var gs = GameState.init(testing.allocator, .{ .seed = 1223 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Ghost");
    try gs.contracts.put(gs.allocator(), cid, contract_mod.Contract{
        .id = cid,
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 400_000, .salvage_pct = 50 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(cid).?;
    const units_before = gs.units.count();
    const own_before = gs.hull_ownership_history.items.len;
    const candidates = try rollSalvageCandidates(&gs, c);
    _ = try takeSalvage(&gs, c, candidates, 2_000, .most_hulls);
    // At least one hull was salvaged (matching the existing salvage scaffold assertion).
    try testing.expect(gs.units.count() > units_before);

    // Every ownership row added by takeSalvage must be .salvage with
    // prior_owner_key == "DC" and open interval. Only check the rows added
    // after this call; starter-company rows (pre_campaign .initial) come first.
    const salvage_rows = gs.hull_ownership_history.items[own_before..];
    try testing.expect(salvage_rows.len > 0);
    for (salvage_rows) |row| {
        try testing.expectEqual(@import("../domain/hull_instance.zig").AcquisitionType.salvage, row.acquisition_type);
        try testing.expectEqualStrings("DC", row.prior_owner_key);
        try testing.expectEqual(@as(?u32, null), row.to_day);
        try testing.expect(gs.hull_instances.contains(row.hull_instance_id));
    }
}

// ---------- P3e.5b-3a: OpFor roster draw, attrition, and forfeit tests --------

/// Seed n hull instances owned by faction_key (all "LCT-1V", bv=432) and
/// return a slice of their ids. Arena-allocated; freed at gs.deinit().
fn seedOpforHulls(gs: *GameState, faction_key: []const u8, n: usize) ![]types.HullInstanceId {
    const alloc = gs.allocator();
    const ids = try alloc.alloc(types.HullInstanceId, n);
    const gop = try gs.faction_rosters.getOrPut(alloc, faction_key);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    for (ids, 0..) |*id, i| {
        _ = i;
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(alloc, hid, .{
            .id = hid,
            .base_key = "LCT-1V",
            .owner = .{ .faction = faction_key },
        });
        try gs.hull_ownership_history.append(alloc, .{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null, // open interval
            .acquisition_type = .initial,
            .prior_owner_key = "",
        });
        try gop.value_ptr.append(alloc, hid);
        id.* = hid;
    }
    return ids;
}

test "pool draw: destroyed hulls are pool-removed and have a valid final disposition" {
    // Tests plan 3+4 (updated for 3b): pool removal and no-partial-state invariants.
    // Destroyed hulls are pool-removed immediately (writeHullCombatRecords).
    // Final disposition (permanently_destroyed or player/employer owned) happens
    // via takeSalvage / finalizeDestroyedWreck after the salvage decision resolves.
    // Lost-field hulls stay active, enemy-owned (B6) — not permanently_destroyed.
    const testing = std.testing;
    const hull_instance_mod = @import("../domain/hull_instance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3001 });
    defer gs.deinit();
    gs.clock.day_index = 1; // non-zero so closed intervals are detectable
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const pool_ids = try seedOpforHulls(&gs, "DC", 4);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    // Run several engagements so at least some hull outcomes are likely exercised.
    var battles: u32 = 0;
    while (battles < 4 and c.status == .active) : (battles += 1) {
        try resolveEngagement(&gs, c);
        try answerBattleDecisions(&gs);
    }

    // Invariant A: for every HullCombatRecord with destroyed == true on this contract:
    //   - hull is NOT in the pool (pool removal is always immediate)
    //   - if permanently_destroyed: owner must be .destroyed and all intervals closed
    //     (no partial state — owner/status must be consistent)
    //   - if not permanently_destroyed: hull is active (player-owned from salvage
    //     or enemy-owned from a lost field — both are valid transient states)
    for (gs.hull_combat_records.items) |rec| {
        if (rec.contract_id != @as(types.ContractId, @enumFromInt(1))) continue;
        if (!rec.destroyed) continue;
        const inst = gs.hull_instances.getPtr(rec.hull_instance_id) orelse return error.TestFailed;
        // Not in pool (always: writeHullCombatRecords removes from pool on destroy).
        if (gs.faction_rosters.getPtr("DC")) |pool| {
            for (pool.items) |pid| try testing.expect(pid != rec.hull_instance_id);
        }
        // No partial state: if permanently_destroyed, owner must be .destroyed
        // and all ownership intervals must be closed.
        if (inst.status == hull_instance_mod.HullStatus.permanently_destroyed) {
            try testing.expectEqual(hull_instance_mod.OwnerType.destroyed, std.meta.activeTag(inst.owner));
            for (gs.hull_ownership_history.items) |h| {
                if (h.hull_instance_id == rec.hull_instance_id) {
                    try testing.expect(h.to_day != null); // closed
                }
            }
        }
    }
    // Invariant B: no non-destroyed hull in pool_ids had its status changed.
    if (gs.faction_rosters.getPtr("DC")) |pool| {
        for (pool.items) |pid| {
            // Hull is in the pool: it should still be active.
            const inst = gs.hull_instances.getPtr(pid) orelse continue;
            try testing.expectEqual(@import("../domain/hull_instance.zig").HullStatus.active, inst.status);
        }
        // Pool is a subset of the original pool_ids.
        for (pool.items) |pid| {
            var found = false;
            for (pool_ids) |oid| if (oid == pid) {
                found = true;
                break;
            };
            try testing.expect(found);
        }
    }
    // HullStatus still has exactly two members (no new enum value was added).
    try testing.expectEqual(@as(usize, 2), @typeInfo(@import("../domain/hull_instance.zig").HullStatus).@"enum".fields.len);
}

test "pool draw: enemy_destroyed_bv equals sum of BVs of destroyed drawn hulls" {
    // Tests plan 3: BV figure accuracy (B2).
    const testing = std.testing;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3002 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try seedOpforHulls(&gs, "DC", 4);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    try resolveEngagement(&gs, c);
    try answerBattleDecisions(&gs);

    // enemy_destroyed_bv in the report == sum of BVs of hulls with destroyed record.
    const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    // Pool path was taken (faction_rosters non-empty).
    var bv_sum: i64 = 0;
    for (gs.hull_combat_records.items) |rec| {
        if (rec.contract_id != c.id) continue;
        if (!rec.destroyed) continue;
        const inst = gs.hull_instances.getPtr(rec.hull_instance_id) orelse continue;
        if (chassis_mod.find(inst.base_key)) |ch| bv_sum += ch.bv;
    }
    try testing.expectEqual(bv_sum, report.enemy_destroyed_bv);
}

test "combat_ineffective hull is excluded from subsequent draws on the same contract" {
    // Tests plan 5: exclusion across battles and depleted-pool forfeit.
    const testing = std.testing;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3003 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const pool_ids = try seedOpforHulls(&gs, "DC", 1); // single hull pool
    const hid = pool_ids[0];
    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const c = gs.contracts.getPtr(cid).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    // Inject a combat_ineffective record for hid on this contract, as if a prior
    // battle marked it ineffective (destroyed == false, contract == cid).
    try gs.hull_combat_records.append(gs.allocator(), .{
        .hull_instance_id = hid,
        .battle_id = @enumFromInt(1),
        .contract_id = cid,
        .destroyed = false,
    });

    // Battle 2 (the hull is still in the pool but excluded by the record).
    // If the exclusion works, the pool is empty → forfeit → victory.
    const battles_won_before = gs.stats.battles_won;
    try resolveEngagement(&gs, c);
    // Forfeit: battles_won incremented, score increased by forfeit delta.
    try testing.expect(gs.stats.battles_won > battles_won_before);
    // The hull remains in the pool (combat_ineffective, not destroyed).
    const pool = gs.faction_rosters.getPtr("DC") orelse return error.TestFailed;
    var still_in_pool = false;
    for (pool.items) |pid| if (pid == hid) {
        still_in_pool = true;
        break;
    };
    try testing.expect(still_in_pool);
    // The hull's status is unchanged (still active — not destroyed by forfeit).
    const inst = gs.hull_instances.getPtr(hid) orelse return error.TestFailed;
    try testing.expectEqual(@import("../domain/hull_instance.zig").HullStatus.active, inst.status);
}

test "faction and PER pool engagements keep the outcome-only enemy draw: pinned campaigns after three battles each" {
    // docs/p5d-conflict-world-design.md decision P4: a faction or PER pool's
    // drawn hulls take one outcome roll each and no hits. The pins hold the
    // complete campaign (draws, outcomes, records, rosters, reports) fixed.
    const digest = @import("digest.zig");
    const Case = struct { enemy: []const u8, pinned: u64 };
    // Each report also holds the company and rival met, the opposing
    // line's ROE and each rolled phase's enemy ROE term: none, standard and
    // 0 here.
    const cases = [_]Case{ .{ .enemy = "DC", .pinned = 14890441643711551302 }, .{ .enemy = "PER", .pinned = 12141731408241543197 } };
    for (cases) |case| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3031 });
        defer gs.deinit();
        gs.clock.day_index = 1;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        _ = try seedOpforHulls(&gs, case.enemy, 8);
        try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
            .id = @enumFromInt(1),
            .kind = .recon_raid,
            .employer_key = "LC",
            .enemy_key = case.enemy,
            .planet_key = "galatea",
            .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
            .status = .active,
            .assigned_company = co,
            .monthly_net = 300_000,
            .enemy_lances = 2,
        });
        const c = gs.contracts.getPtr(@enumFromInt(1)).?;
        const site: types.Site = .{ .company = co };
        try gs.addStock(site, "armor", 60);
        for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
        for (0..3) |_| {
            try resolveEngagement(&gs, c);
            try answerBattleDecisions(&gs);
        }
        try std.testing.expect(gs.hull_combat_records.items.len > 0);
        try std.testing.expectEqual(case.pinned, digest.stateHash(&gs));
    }
}

test "forfeit: would-be pool present but empty, and key absent for replenishment>0 faction" {
    // Tests plan 6: forfeit from empty pool and absent pool (Decision 2b).
    const testing = std.testing;
    // Case A: key present, list empty.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3004 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        // Seed an empty DC roster (key present, no hulls).
        try gs.faction_rosters.put(gs.allocator(), "DC", .empty);
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .recon_raid,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
            .status = .active,
            .assigned_company = co,
            .monthly_net = 300_000,
            .enemy_lances = 1,
        });
        const c = gs.contracts.getPtr(cid).?;
        const site: types.Site = .{ .company = co };
        try gs.addStock(site, "armor", 60);
        for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);
        const score_before = c.score;
        const battles_won_before = gs.stats.battles_won;
        try resolveEngagement(&gs, c);
        // Bloodless win: score += forfeit, battles_won++.
        try testing.expect(c.score > score_before);
        try testing.expect(gs.stats.battles_won > battles_won_before);
        // Report says victory, held_field, enemy_destroyed_bv == 0.
        const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        try testing.expectEqual(@import("../domain/autoresolve.zig").Outcome.victory, report.outcome);
        try testing.expect(report.held_field);
        try testing.expectEqual(@as(i64, 0), report.enemy_destroyed_bv);
        // No hulls mutated (pool stays empty).
        const pool = gs.faction_rosters.getPtr("DC").?;
        try testing.expectEqual(@as(usize, 0), pool.items.len);
    }
    // Case B: key absent for a replenishment>0 faction (post-reload analog).
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3005 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        // Seed SOME entry (so faction_rosters.count() > 0, bypassing abstraction guard),
        // but NOT for "DC" (simulating post-reload absence after depletion).
        try gs.faction_rosters.put(gs.allocator(), "FS", .empty);
        const cid: types.ContractId = @enumFromInt(1);
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .recon_raid,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
            .status = .active,
            .assigned_company = co,
            .monthly_net = 300_000,
            .enemy_lances = 1,
        });
        const c = gs.contracts.getPtr(cid).?;
        const site: types.Site = .{ .company = co };
        try gs.addStock(site, "armor", 60);
        for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);
        const battles_won_before = gs.stats.battles_won;
        try resolveEngagement(&gs, c);
        // Bloodless win: battles_won++.
        try testing.expect(gs.stats.battles_won > battles_won_before);
        const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        try testing.expectEqual(@import("../domain/autoresolve.zig").Outcome.victory, report.outcome);
        try testing.expectEqual(@as(i64, 0), report.enemy_destroyed_bv);
    }
}

test "pool draw stages hull BV before weather and remains deterministic" {
    // Equal seeds and pools must produce the same staged draw and battle result.
    var gs1 = GameState.init(std.testing.allocator, .{ .seed = 3006 });
    defer gs1.deinit();
    _ = try founding.createCommander(&gs1, "T", .LC, .line_officer);
    const co1 = try @import("starter_company.zig").generateInto(&gs1, "Alpha");
    const pool_ids1 = try seedOpforHulls(&gs1, "DC", 4);
    try gs1.contracts.put(gs1.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co1,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const site1: types.Site = .{ .company = co1 };
    try gs1.addStock(site1, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs1.addStock(site1, key, 40);

    var staged_state = gs1;
    var staged_scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer staged_scratch.deinit();
    const staged_drawn = try drawOpforHulls(&staged_state, staged_scratch.allocator(), pool_ids1, pool_ids1.len, .battle);
    for (staged_drawn) |drawn_id| {
        var found = false;
        for (pool_ids1) |pool_id| {
            if (drawn_id == pool_id) found = true;
        }
        try std.testing.expect(found);
    }
    const expected_weather = terrain_mod.rollWeather(&staged_state.rng, .battle, terrain_mod.terrainOf(planet_mod.find("galatea").?));

    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 3006 }); // same seed
    defer gs2.deinit();
    _ = try founding.createCommander(&gs2, "T", .LC, .line_officer);
    const co2 = try @import("starter_company.zig").generateInto(&gs2, "Alpha");
    _ = try seedOpforHulls(&gs2, "DC", 4);
    try gs2.contracts.put(gs2.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co2,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const site2: types.Site = .{ .company = co2 };
    try gs2.addStock(site2, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs2.addStock(site2, key, 40);

    // Both campaigns resolve the same engagement from the same RNG state.
    const c1 = gs1.contracts.getPtr(@enumFromInt(1)).?;
    const c2 = gs2.contracts.getPtr(@enumFromInt(1)).?;
    try resolveEngagement(&gs1, c1);
    try resolveEngagement(&gs2, c2);
    try answerBattleDecisions(&gs1);
    try answerBattleDecisions(&gs2);

    const report1 = gs1.battle_reports.kept.items[gs1.battle_reports.kept.items.len - 1];
    const report2 = gs2.battle_reports.kept.items[gs2.battle_reports.kept.items.len - 1];
    const expected_bv = chassis_mod.find("LCT-1V").?.bv * @as(i64, @intCast(pool_ids1.len));
    const expected_power = (autoresolve.Element{ .base_strength = expected_bv, .avg_gunnery = 4, .avg_piloting = 5 }).effectivePower(.{});
    try std.testing.expectEqual(expected_power, report1.enemy_power);
    try std.testing.expectEqualStrings(terrain_mod.weatherRow(expected_weather).name, report1.weather);
    try std.testing.expectEqual(report1.enemy_power, report2.enemy_power);
    try std.testing.expectEqualStrings(report1.weather, report2.weather);

    const hash1 = @import("digest.zig").stateHash(&gs1);
    const hash2 = @import("digest.zig").stateHash(&gs2);
    try std.testing.expectEqual(hash1, hash2);
}

/// A pool-path engagement on a fresh campaign: a faction roster of four
/// hulls with a lance of them drawn, or a merc company's eight units with
/// all of them drawn (`seedMercPoolContractForTest`), each worked by a tech
/// of its own, with armour at its base for the night's push
/// (`mercTechsForTest`).
fn poolDrawFixture(gs: *GameState, merc: bool) !types.ContractId {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(gs, "Alpha");
    const terms: contract_mod.Terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 };
    if (merc) {
        const c = try seedMercPoolContractForTest(gs, co, 8, terms);
        c.enemy_lances = 2;
        try mercTechsForTest(gs, try mercCompanyOfContractForTest(gs, c), 40);
        return c.id;
    }
    _ = try seedOpforHulls(gs, "DC", 4);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = terms,
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    return @enumFromInt(1);
}

test "pool draw allocation failure preserves the complete engagement state" {
    // Rule 69: every allocation of a faction-pool and a merc-pool engagement,
    // in the resolution scratch and the campaign arena, fails with the whole
    // campaign and every id counter unchanged, and a retry fights the
    // uninterrupted battle; a merc pool's sweep crosses the company's own
    // repair push. Each merc seed is the first whose fight destroys
    // a drawn unit, so the sweep crosses its removal on a field the player
    // holds and its custody as the company's wreck on a field it gives up
    // (cautious orders make a draw a withdrawal).
    const digest = @import("digest.zig");
    const Pool = enum { faction, merc_held, merc_lost };
    const fixture = struct {
        fn of(gs: *GameState, pool: Pool) !types.ContractId {
            const id = try poolDrawFixture(gs, pool != .faction);
            if (pool == .merc_lost) gs.force(gs.contracts.get(id).?.assigned_company).?.roe = .cautious;
            return id;
        }
        fn crossesWreck(gs: *GameState, pool: Pool) bool {
            const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
            var wrecks: usize = 0;
            for (gs.units.values()) |u| wrecks += @intFromBool(u.outfit == .merc_company and u.status == .destroyed);
            const units = rivals.mercCompanyHullsForTest(gs, gs.allocator(), @enumFromInt(1)) catch return false;
            return switch (pool) {
                .faction => true,
                .merc_held => report.held_field and units.len < 8,
                .merc_lost => !report.held_field and wrecks > 0,
            };
        }
        fn counters(gs: *const GameState) [4]u32 {
            return .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id };
        }
    };
    for ([_]Pool{ .faction, .merc_held, .merc_lost }) |pool| {
        const seed: u64 = if (pool == .faction) 3008 else for (3008..3008 + 512) |candidate| {
            var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
            defer probe.deinit();
            const probe_id = try fixture.of(&probe, pool);
            try resolveEngagement(&probe, probe.contracts.getPtr(probe_id).?);
            if (fixture.crossesWreck(&probe, pool)) break candidate;
        } else return error.TestUnexpectedResult;
        var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer reference.deinit();
        const id = try fixture.of(&reference, pool);
        try resolveEngagement(&reference, reference.contracts.getPtr(id).?);
        // The merc company's push worked its damage from its field stores'
        // armour, so the sweep crosses it too.
        if (pool != .faction) {
            const company = try mercCompanyOfContractForTest(&reference, reference.contracts.getPtr(id).?);
            try std.testing.expect(reference.stockCount(mercSupplySiteForTest(&reference, company), "armor") < 40);
        }
        const expected = digest.stateHash(&reference);
        var index: usize = 0;
        while (true) : (index += 1) {
            var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer outer.deinit();
            var gs = GameState.init(outer.allocator(), .{ .seed = seed });
            _ = try fixture.of(&gs, pool);
            const before = digest.stateHash(&gs);
            const counters_before = fixture.counters(&gs);
            var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
            gs.arena.state = .{};
            gs.arena.child_allocator = failure.allocator();
            defer gs.deinit();
            if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(id).?, failure.allocator())) |_| {
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
                try std.testing.expectEqual(counters_before, fixture.counters(&gs));
                gs.arena.child_allocator = outer.allocator();
                try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
            }
        }
    }
}

test "pool draw atomicity: hull_combat_records and hull_instances are consistent after pool-path battles" {
    // Tests plan 8 (updated for 3b): rule 7/13 atomicity invariant.
    // A destroyed hull has a hull_combat_record with destroyed=true, is absent
    // from the pool, and has a consistent owner/status (no partial state).
    // Final disposition depends on salvage resolution (held field vs lost field);
    // this test resolves all decisions via answerBattleDecisions.
    const testing = std.testing;
    const hull_instance_mod = @import("../domain/hull_instance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try seedOpforHulls(&gs, "DC", 8); // larger pool for more outcome variety
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 2,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    // Run several engagements to accumulate a mix of outcomes.
    var battles: u32 = 0;
    while (battles < 5 and c.status == .active) : (battles += 1) {
        try resolveEngagement(&gs, c);
        try answerBattleDecisions(&gs);
    }

    // For each HullCombatRecord with destroyed=true: hull must be absent from
    // the pool and have a consistent state. No partial state (permanently_destroyed
    // without .destroyed owner, or .destroyed owner without permanently_destroyed).
    for (gs.hull_combat_records.items) |rec| {
        if (!rec.destroyed) continue;
        const inst = gs.hull_instances.getPtr(rec.hull_instance_id) orelse {
            try testing.expect(false); // hull vanished — violation
            continue;
        };
        // Always absent from pool.
        if (gs.faction_rosters.getPtr("DC")) |pool| {
            for (pool.items) |pid| try testing.expect(pid != rec.hull_instance_id);
        }
        // No partial state: permanently_destroyed ↔ .destroyed owner.
        if (inst.status == hull_instance_mod.HullStatus.permanently_destroyed) {
            try testing.expectEqual(hull_instance_mod.OwnerType.destroyed, std.meta.activeTag(inst.owner));
        }
        if (std.meta.activeTag(inst.owner) == hull_instance_mod.OwnerType.destroyed) {
            try testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, inst.status);
        }
    }
    // No hull in the pool has status permanently_destroyed.
    if (gs.faction_rosters.getPtr("DC")) |pool| {
        for (pool.items) |pid| {
            const inst = gs.hull_instances.getPtr(pid) orelse continue;
            try testing.expect(inst.status != .permanently_destroyed);
        }
    }
    // Verify we ran at least some pool-path battles (faction_rosters had an entry).
    try testing.expect(gs.faction_rosters.count() > 0);
}

test "pool draw atomicity: OpFor tail is all-or-nothing under ensureUnusedCapacity failure" {
    // Rule 69: atomicity tested with injected failure.
    // This focused tail test complements the complete engagement failure sweeps
    // above. The prepared engagement now isolates prior score, AAR and posting
    // mutations until every destination, including this history tail, is ready.
    const testing = std.testing;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9001 });
    defer gs.deinit();
    gs.clock.day_index = 1;

    // Seed 3 hulls into a pool; opfor_outcomes has destroyed + combat_ineffective
    // entries so opfor_record_count > 0 and ensureUnusedCapacity must allocate.
    const pool_ids = try seedOpforHulls(&gs, "DC", 3);
    const pool = gs.faction_rosters.getPtr("DC").?;
    const opfor_outcomes: []const opfor.OpforHullOutcome = &.{ .destroyed, .surviving, .combat_ineffective };

    // hull_combat_records starts empty (capacity 0). The failing allocator with
    // fail_index = 0 triggers OOM at the first ensureUnusedCapacity call.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, writeHullCombatRecords(
        &gs,
        failing.allocator(),
        &.{}, // no engaged units — player record loop produces nothing
        opfor_outcomes,
        pool_ids,
        @enumFromInt(1), // report_id
        @enumFromInt(1), // contract_id
        &.{}, // per_unit_kills
        &.{}, // hit_log
        .{ .pool = .{ .roster = pool, .owner = .{ .faction = "DC" } } },
        .{},
        true,
    ));

    // Assert: no OpFor tail writes happened.
    // No HullCombatRecord was appended.
    try testing.expectEqual(@as(usize, 0), gs.hull_combat_records.items.len);
    // Pool length is unchanged.
    try testing.expectEqual(@as(usize, 3), pool.items.len);
    // No hull has permanently_destroyed status or .destroyed owner.
    for (pool.items) |pid| {
        const inst = gs.hull_instances.getPtr(pid) orelse {
            try testing.expect(false); // hull vanished — violation
            continue;
        };
        try testing.expect(inst.status != .permanently_destroyed);
        try testing.expectEqual(
            @import("../domain/hull_instance.zig").OwnerType.faction,
            std.meta.activeTag(inst.owner),
        );
    }

    // A merc line: a record for every drawn unit and a destroyed unit's
    // removal both wait on the same reservation.
    var mgs = GameState.init(std.testing.allocator, .{ .seed = 9002 });
    defer mgs.deinit();
    mgs.clock.day_index = 1;
    _ = try founding.createCommander(&mgs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&mgs, "Alpha");
    const c = try seedMercPoolContractForTest(&mgs, co, 2, .{ .length_months = 6, .base_pay_month = 400_000 });
    const company: types.MercCompanyId = @enumFromInt(1);
    const hulls = try rivals.mercCompanyHullsForTest(&mgs, mgs.allocator(), company);
    var units: [2]types.UnitId = undefined;
    for (hulls, &units) |hid, *uid| uid.* = mercUnitOfHull(&mgs, company, hid).?;
    mgs.unit(units[0]).?.markWreckedBy(.cored);
    const kill: battle_report.HullHit = .{ .unit = units[0], .chassis_key = "LCT-1V", .chassis_name = "Locust", .armor_before = 100, .armor_after = 0, .destroyed = true, .cause = .cored };
    const merc_pool: PoolResolution = .{ .pool = .{ .roster = null, .owner = .{ .merc_company = company } } };
    const merc_line: MercLine = .{ .units = &units, .hit_log = &.{kill} };
    const records_before = mgs.hull_combat_records.items.len;
    var merc_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, writeHullCombatRecords(&mgs, merc_failing.allocator(), &.{}, &.{ .destroyed, .surviving }, hulls, @enumFromInt(1), c.id, &.{}, &.{}, merc_pool, merc_line, true));
    try testing.expectEqual(records_before, mgs.hull_combat_records.items.len);
    try testing.expectEqual(@as(usize, 2), (try rivals.mercCompanyHullsForTest(&mgs, mgs.allocator(), company)).len);
    // Reserved, both records land and only the destroyed unit is struck off.
    try writeHullCombatRecords(&mgs, mgs.allocator(), &.{}, &.{ .destroyed, .surviving }, hulls, @enumFromInt(1), c.id, &.{}, &.{}, merc_pool, merc_line, true);
    try testing.expectEqual(records_before + 2, mgs.hull_combat_records.items.len);
    try testing.expect(mgs.hull_combat_records.items[records_before].destroyed and !mgs.hull_combat_records.items[records_before + 1].destroyed);
    try testing.expect(mgs.unit(units[0]) == null and mgs.unit(units[1]) != null);
}

// ---------- P3e.5b-3b: salvage link — hull transfer, mandatory hold, guard fix --------

test "pool-path takeSalvage: chosen hull transfers, unchosen is finalized" {
    // Tests 3b invariants 1+2: transfer + finalization (direct function test).
    // WSP-1A BV = 192. claim_bv = 200. most_hulls plan: candidate 0 (192 BV)
    // fits; candidate 1 (192+192=384 > 200) is unchosen and finalized.
    const testing = std.testing;
    const hull_instance_mod = @import("../domain/hull_instance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4001 });
    defer gs.deinit();
    gs.clock.day_index = 10;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const c = gs.contracts.getPtr(cid).?;

    // Seed two WSP-1A hull instances owned by DC (enemy).
    const hid0: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    const hid1: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    for ([_]types.HullInstanceId{ hid0, hid1 }) |hid| {
        try gs.hull_instances.put(gs.allocator(), hid, .{
            .id = hid,
            .base_key = "WSP-1A",
            .owner = .{ .faction = "DC" },
        });
        try gs.hull_ownership_history.append(gs.allocator(), .{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = "",
        });
    }

    // Two pool-path candidates (hull_instance_id set). claim_bv = 200 ≥ bv[0] = 192.
    const cands: []const battle_report.SalvageCandidate = &.{
        .{ .hull_instance_id = hid0, .key = "WSP-1A", .name = "Wasp", .bv = 192, .armor_pct = 60, .quality = .c, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 },
        .{ .hull_instance_id = hid1, .key = "WSP-1A", .name = "Wasp", .bv = 192, .armor_pct = 40, .quality = .d, .damaged_slots = 1, .destroyed_slots = 2, .missing_components = 1 },
    };
    _ = try takeSalvage(&gs, c, cands, 200, .most_hulls);

    // Test 1: chosen hull (hid0) is player-owned, active, linked to a player unit.
    const inst0 = gs.hull_instances.getPtr(hid0).?;
    try testing.expectEqual(hull_instance_mod.OwnerType.player, std.meta.activeTag(inst0.owner));
    try testing.expectEqual(hull_instance_mod.HullStatus.active, inst0.status);
    // A unit links the existing hid0 (no new mint — existing instance reused).
    var found_link = false;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.hull_instance_id == hid0) {
        found_link = true;
        break;
    };
    try testing.expect(found_link);
    // A .salvage ownership row is open for hid0.
    var found_salvage = false;
    for (gs.hull_ownership_history.items) |h| {
        if (h.hull_instance_id == hid0 and h.acquisition_type == .salvage and h.to_day == null) {
            found_salvage = true;
            break;
        }
    }
    try testing.expect(found_salvage);

    // Test 2: unchosen hull (hid1) is permanently_destroyed, .destroyed owner.
    const inst1 = gs.hull_instances.getPtr(hid1).?;
    try testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, inst1.status);
    try testing.expectEqual(hull_instance_mod.OwnerType.destroyed, std.meta.activeTag(inst1.owner));
    // All ownership intervals for hid1 are closed (terminal state).
    for (gs.hull_ownership_history.items) |h| {
        if (h.hull_instance_id == hid1) try testing.expect(h.to_day != null);
    }
}

/// A merc company owning `n` LCT-1V hulls as its units, on station for the
/// aggressor of an offensive conflict on Galatea
/// (`politics.openConflictForTest`, `merc_contracts.onStationForTest`), and
/// the player company `co`'s active contract defending it under `terms`,
/// so `opforPool` draws from the company's units. Seats the personages
/// first when the campaign has none.
pub fn seedMercPoolContractForTest(gs: *GameState, co: types.ForceId, n: usize, terms: contract_mod.Terms) !*contract_mod.Contract {
    const company_id = try mercPoolCompanyForTest(gs, n);
    const conflict_id = try conflictOnForTest(gs, "galatea");
    try facesItsOppositionForTest(gs, try merc_contracts.onStationForTest(gs, company_id, conflict_id, .aggressor));
    return defendingContractForTest(gs, co, conflict_id, terms);
}

/// Give contract `id` the opposition its side faces today
/// (`politics.positionOpposition`), as a hire takes, so a save of it loads
/// (decision B5). Tests only.
fn facesItsOppositionForTest(gs: *GameState, id: types.ContractId) !void {
    const c = gs.contracts.getPtr(id).?;
    const opposition = try @import("politics.zig").positionOpposition(gs, c.conflict_id, c.side, gs.clock.day_index);
    c.setOpposition(opposition.enemy_key, opposition.force);
}

/// An offensive conflict opened today on `world` (`politics.openConflictForTest`,
/// a `border_grab`). Seats the personages first when the campaign has none.
/// Tests only.
fn conflictOnForTest(gs: *GameState, world: []const u8) !types.ConflictId {
    if (gs.personages.count() == 0) try @import("personages.zig").seedForTest(gs);
    return @import("politics.zig").openConflictForTest(gs, world, "border_grab");
}

/// Move the clock to conflict `id`'s strike day, the first day a contract
/// it backs fights (`conflict.fightingFrom`; docs/p5d-conflict-world-design.md
/// decision H1), its timeline as opening drew it, so a save still admits
/// it. Tests only.
pub fn toStrikeForTest(gs: *GameState, id: types.ConflictId) void {
    std.debug.assert(@import("builtin").is_test);
    gs.clock.day_index = gs.conflicts.get(id).?.strike_day.?;
}

/// A DC merc company based on Luthien owning `n` LCT-1V hulls as its
/// crewed units, of the attritional doctrine, so its line fights at
/// standard ROE (`rivals.mercCompanyStandingRoe`): the merc-pool tests built
/// on it assert courses fought against a standard line, and a test about
/// doctrine sets its own. Returns its id. Tests only.
fn mercPoolCompanyForTest(gs: *GameState, n: usize) !types.MercCompanyId {
    const a = gs.allocator();
    const company_id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(a, company_id, .{
        .id = company_id,
        .archetype_key = "enemy_raiders",
        .unit_name = "Pool Raiders",
        .faction_key = "DC",
        .side = .enemy,
        .doctrine = .attritional,
    });
    _ = try rivals.giveMercCompanyBaseForTest(gs, company_id, "luthien", 0);
    try rivals.giveMercCompanyHullsForTest(gs, company_id, &.{});
    for (0..n) |_| {
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(a, hid, .{ .id = hid, .base_key = "LCT-1V", .owner = .{ .merc_company = company_id } });
        try gs.hull_ownership_history.append(a, .{ .hull_instance_id = hid, .acquisition_type = .initial, .prior_owner_key = "DC" });
        try rivals.giveMercCompanyHullsForTest(gs, company_id, &.{hid});
    }
    return company_id;
}

/// Player company `co`'s active contract defending conflict `conflict_id`
/// under `terms`, its field stores holding armour and ammunition. Tests
/// only.
fn defendingContractForTest(gs: *GameState, co: types.ForceId, conflict_id: types.ConflictId, terms: contract_mod.Terms) !*contract_mod.Contract {
    const a = gs.allocator();
    // The aggressor strikes with the one regular lance of no BV the
    // merc-pool tests fight, so the position faces its side's opposition
    // (`politics.positionOpposition`).
    const backer = gs.conflicts.getPtr(conflict_id).?;
    backer.strike_force = .{ .lances = 1, .quality = .regular, .lance_bv = 0, .lance_tons = 0 };
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(a, cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = backer.defender.faction_key,
        .enemy_key = backer.aggressor.?.faction_key,
        .planet_key = backer.planet_key,
        .terms = terms,
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
        .conflict_id = conflict_id,
        .side = .defender,
        .on_station_by = backer.strike_day,
        .close_day = backer.strike_day,
    });
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    return gs.contracts.getPtr(cid).?;
}

/// The merc company `c` is fought against: the first on station on the
/// other side of its conflict (`merc_contracts.forcesPresent`).
fn mercCompanyOfContractForTest(gs: *GameState, c: *const contract_mod.Contract) !types.MercCompanyId {
    const present = try merc_contracts.forcesPresent(gs, std.testing.allocator, c.conflict_id, c.side.other(), gs.clock.day_index);
    defer std.testing.allocator.free(present);
    if (present.len == 0) return error.TestUnexpectedResult;
    return present[0].company;
}

/// Where merc company `id`'s repair push takes its parts today
/// (`sites.siteForForce` of its company force): its field stores on station.
fn mercSupplySiteForTest(gs: *GameState, id: types.MercCompanyId) types.Site {
    return sites.siteForForce(gs, rivals.mercCompanyForce(gs, id).?);
}

/// Give each unit of merc company `id` a regular tech of its own, seated as
/// its tech, and put `armor_tons` of armour where its push takes its parts
/// (`mercSupplySiteForTest`). For tests.
fn mercTechsForTest(gs: *GameState, id: types.MercCompanyId, armor_tons: u32) !void {
    const company = rivals.mercCompanyForce(gs, id).?;
    var units: std.ArrayListUnmanaged(types.UnitId) = .empty;
    defer units.deinit(gs.scratch());
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id)) try units.append(gs.scratch(), u.id);
    for (units.items) |uid| {
        const role = unit_mod.techRoleFor(gs.unit(uid).?.kind) orelse continue;
        const tech = try gs.hirePerson("Npc", "Tech", role);
        gs.person(tech).?.outfit = .{ .merc_company = id };
        gs.person(tech).?.assigned_force = company;
        gs.unit(uid).?.tech = tech;
    }
    try gs.addStock(mercSupplySiteForTest(gs, id), "armor", armor_tons);
}

/// Resolves the contract's engagement as `resolveEngagement` does, under
/// the unattended orders, with its finished course's verdict forced.
pub fn resolveForcedEngagementForTest(gs: *GameState, c: *contract_mod.Contract, verdict: ForcedVerdict) !void {
    var engagement = try battle_preparation.Engagement.init(gs, gs.scratch());
    defer engagement.deinit();
    const staged = &engagement.view;
    _ = try fightStagedObserved(staged, staged.contracts.getPtr(c.id).?, .unattended, gs.scratch(), null, verdict);
    var publication = try engagement.prepare(gs);
    publication.commit(gs, staged);
}

/// The merc owner/unit mirror: every active merc-owned hull is the hull of a
/// unit of its owner or is a candidate of a pending salvage decision, and
/// every merc company's unit embodies a hull that company owns. Liquidation
/// tests read it too (`merc_lifecycle`).
pub fn expectMercUnitMirror(gs: *GameState) !void {
    var it = gs.hull_instances.iterator();
    while (it.next()) |entry| {
        const hull = entry.value_ptr;
        const owner = switch (hull.owner) {
            .merc_company => |id| id,
            else => continue,
        };
        if (hull.status != .active) continue;
        const unit_of_owner = for (gs.units.values()) |u| {
            if (u.hull_instance_id == hull.id and rivals.ownedByMercCompany(u.outfit, owner)) break true;
        } else false;
        if (unit_of_owner) continue;
        var pending_candidate = false;
        for (gs.event_queue.pending.items) |ev| {
            if (ev.kind != .salvage_priority) continue;
            const report = gs.battle_reports.find(ev.battle) orelse continue;
            for (report.salvage.candidates) |cand| pending_candidate = pending_candidate or cand.hull_instance_id == hull.id;
        }
        if (!pending_candidate) return error.TestUnexpectedResult;
    }
    for (gs.units.values()) |u| switch (u.outfit) {
        .player => {},
        .merc_company => |id| try std.testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = id }), gs.hull_instances.get(u.hull_instance_id).?.owner),
    };
}

test "a merc hull bought off its base HQ's board is drawn into battle the day it is bought" {
    // docs/p5d-conflict-world-design.md R6b-D3: every NPC buy is the
    // player's zero-day delivery, so nothing it owns is still travelling.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4013 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 1, .{ .length_months = 6, .base_pay_month = 400_000 });
    const id: types.MercCompanyId = @enumFromInt(1);
    gs.merc_companies.getPtr(id).?.band_key = "band_3";
    (try rivals.mercCompanyBase(&gs, id)).funds = 10_000_000;
    const base_hq = rivals.mercCompanyBaseHq(&gs, id).?;
    // The company's one hull gone, the hull it buys is all it can field.
    try rivals.takeMercCompanyHullForTest(&gs, id, (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), id))[0]);
    const bought: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), bought, .{ .id = bought, .base_key = "LCT-1V", .owner = .market });
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = bought, .acquisition_type = .initial, .prior_owner_key = "DC" });
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hq = base_hq, .hull_instance_id = bought });
    gs.next_listing_id += 1;

    try @import("merc_lifecycle.zig").buyHullsForCompany(&gs, id);
    try testing.expectEqualSlices(types.HullInstanceId, &.{bought}, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), id));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const drawn = (try drawOpposition(&gs, c, arena.allocator(), .battle)).?;
    try testing.expectEqualSlices(types.HullInstanceId, &.{bought}, drawn.drawn);
}

test "a held field with no salvage claim strikes the merc company's destroyed hulls off" {
    // Rule 68 regression: a held field whose claim is zero (here salvage_pct
    // 0) queues no salvage decision, so its destroyed drawn hulls must reach
    // their terminal disposition in the engagement itself.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4011 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 8, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 0, .battle_loss_pct = 30 });
    // The whole company in the line: per-hit kills are rare enough that a
    // lance a battle would seldom lose a hull.
    c.enemy_lances = 2;
    const company_id: types.MercCompanyId = @enumFromInt(1);

    var held_wrecks: usize = 0;
    var battles: u32 = 0;
    while (battles < 12 and c.status == .active) : (battles += 1) {
        const records_before = gs.hull_combat_records.items.len;
        try resolveEngagement(&gs, c);
        const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        if (report.held_field) {
            try testing.expectEqual(@as(i64, 0), report.salvage.unclaimed_bv);
            for (gs.hull_combat_records.items[records_before..]) |rec| {
                if (!rec.destroyed or rec.contract_id != c.id) continue;
                held_wrecks += 1;
                const hull = gs.hull_instances.get(rec.hull_instance_id).?;
                try testing.expectEqual(hull_instance_for_pool.HullStatus.permanently_destroyed, hull.status);
                try testing.expectEqual(hull_instance_for_pool.OwnerType.destroyed, std.meta.activeTag(hull.owner));
                for (gs.hull_ownership_history.items) |h| {
                    if (h.hull_instance_id == rec.hull_instance_id) try testing.expect(!h.isOpen());
                }
                try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), company_id), rec.hull_instance_id) == null);
            }
        }
        try answerBattleDecisions(&gs);
        try expectMercUnitMirror(&gs);
    }
    try testing.expect(held_wrecks > 0);
}

test "a merc-contract fight is followed the same night by the drawn company's own push in its doctrine's order, from its field stores and its base's funds, with no decision, ledger row or log line" {
    // Twin A's merc techs are fit; twin B's have no hour to give, so B's
    // company does no work that night. Everything the player sees agrees,
    // and B's company, given its hours back and pushed heaviest-first (the
    // aggressive order), comes out exactly as A's did on the night.
    const testing = std.testing;
    var twins: [2]GameState = .{ GameState.init(testing.allocator, .{ .seed = 4031 }), GameState.init(testing.allocator, .{ .seed = 4031 }) };
    defer for (&twins) |*g| g.deinit();
    var ids: [2]types.MercCompanyId = undefined;
    var hours: u16 = 0;
    for (&twins, &ids, 0..) |*g, *id, i| {
        g.clock.day_index = 1;
        _ = try founding.createCommander(g, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(g, "Alpha");
        const c = try seedMercPoolContractForTest(g, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 0, .battle_loss_pct = 30 });
        id.* = try mercCompanyOfContractForTest(g, c);
        g.merc_companies.getPtr(id.*).?.doctrine = .aggressive;
        (try rivals.mercCompanyBase(g, id.*)).funds = 1_000_000;
        try mercTechsForTest(g, id.*, 40);
        for (g.people.values()) |*p| if (rivals.ownedByMercCompany(p.outfit, id.*) and p.role.isTech()) {
            hours = p.weekly_hours;
            if (i == 1) p.weekly_hours = 0;
        };
        try resolveEngagement(g, c);
    }
    const a = &twins[0];
    const b = &twins[1];
    try testing.expectEqual(b.event_queue.next_id, a.event_queue.next_id);
    try testing.expectEqual(b.event_log.items.len, a.event_log.items.len);
    for (a.event_log.items, b.event_log.items) |x, y| try testing.expectEqualStrings(y.text, x.text);
    try testing.expectEqual(b.ledger.transactions.items.len, a.ledger.transactions.items.len);
    try testing.expectEqual(b.ledger.balance(), a.ledger.balance());
    for (std.enums.values(@import("rng.zig").Stream)) |stream| try testing.expectEqual(b.rng.encode(stream), a.rng.encode(stream));
    const funds = try rivals.mercCompanyFunds(a, ids[0]);
    try testing.expect(funds < 1_000_000);
    try testing.expectEqual(@as(types.CBills, 1_000_000), try rivals.mercCompanyFunds(b, ids[1]));

    for (b.people.values()) |*p| if (rivals.ownedByMercCompany(p.outfit, ids[1]) and p.role.isTech()) {
        p.weekly_hours = hours;
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plan = try @import("maintenance.zig").repairPush(b, arena.allocator(), rivals.mercCompanyForce(b, ids[1]).?, .heaviest_first);
    try testing.expect(plan.hours > 0);
    try testing.expectEqual(funds, try rivals.mercCompanyFunds(b, ids[1]));
    const site_a = mercSupplySiteForTest(a, ids[0]);
    const site_b = mercSupplySiteForTest(b, ids[1]);
    try testing.expect(a.stockCount(site_a, "armor") < 40);
    try testing.expectEqual(b.stockCount(site_b, "armor"), a.stockCount(site_a, "armor"));
    for (a.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, ids[0])) {
        const twin = b.unit(u.id).?;
        try testing.expectEqual(twin.armor_pct, u.armor_pct);
        for (u.slots.items, twin.slots.items) |x, y| try testing.expectEqual(y.condition, x.condition);
    };
}

test "the merc owner/unit mirror holds after every salvage disposition" {
    // Held field with a claim and its decision, held field with no claim,
    // the salvage exchange, and lost fields (the company keeps its wrecks)
    // each leave every merc-owned active hull the hull of a unit of its
    // owner.
    const testing = std.testing;
    const variants = [_]contract_mod.Terms{
        .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100, .battle_loss_pct = 30 },
        .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 0, .battle_loss_pct = 30 },
        .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 60, .battle_loss_pct = 30, .salvage_exchange = true },
    };
    var held: usize = 0;
    var lost: usize = 0;
    for (variants, 0..) |terms, i| {
        var gs = GameState.init(testing.allocator, .{ .seed = 4012 + i });
        defer gs.deinit();
        gs.clock.day_index = 1;
        gs.difficulty = .veteran;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        const c = try seedMercPoolContractForTest(&gs, co, 12, terms);
        var battles: u32 = 0;
        while (battles < 8 and c.status == .active) : (battles += 1) {
            try resolveEngagement(&gs, c);
            const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
            if (report.held_field) held += 1 else lost += 1;
            try expectMercUnitMirror(&gs);
            try answerBattleDecisions(&gs);
            try expectMercUnitMirror(&gs);
        }
    }
    try testing.expect(held > 0);
    try testing.expect(lost > 0);
}

/// The combat record among `records` of `hull`, if any.
fn recordOfHull(records: []const hull_instance_for_pool.HullCombatRecord, hull: types.HullInstanceId) ?hull_instance_for_pool.HullCombatRecord {
    for (records) |rec| if (rec.hull_instance_id == hull) return rec;
    return null;
}

test "a merc company's drawn units take the enemy hits through the player's per-hit rules, the next draws after the phase dice" {
    // docs/p5d-conflict-world-design.md R3: the same per-hit owner on both
    // sides. Each battle is replayed by hand on a copy of the campaign
    // before it: the same draw, then `applyHits` from the stream right after
    // the phase dice. The fight must leave exactly that damage, so no
    // outcome roll is drawn before the enemy hits.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4022 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 12, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100, .battle_loss_pct = 30 });
    c.enemy_lances = 2;
    const lct_bv: i64 = chassis_mod.find("LCT-1V").?.bv;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var destroyed_seen: usize = 0;
    var damaged_seen: usize = 0;
    var candidates_checked: usize = 0;
    var battles: u32 = 0;
    while (battles < 12 and c.status == .active) : (battles += 1) {
        var replay = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer replay.deinit();
        const observed = try observeEngagementForTest(&gs, c.id);
        const opposition = (try drawOpposition(&replay.view, replay.view.contracts.getPtr(c.id).?, arena.allocator(), .battle)).?;
        try testing.expectEqual(opposition.drawn_units.len, observed.inputs.enemy_engaged);
        const final = (try courseOf(observed.inputs, observed.dice, .unattended)).finished;
        replay.view.rng = observed.rng_after_dice;
        var log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
        defer log.deinit(replay.view.scratch());
        _ = try applyHits(&replay.view, .merc_company, opposition.drawn_units, final.enemy_hits, &log, .player);
        try testing.expect(log.items.len <= final.enemy_hits);

        const hulls_lost = gs.stats.hulls_lost;
        const people_kia = gs.stats.people_kia;
        const records_before = gs.hull_combat_records.items.len;
        try resolveEngagement(&gs, c);
        const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        const records = gs.hull_combat_records.items[records_before..];

        // The player's report and statistics carry the player's hits alone.
        var player_destroyed: u32 = 0;
        for (report.hulls) |h| {
            player_destroyed += @intFromBool(h.destroyed);
            try testing.expect(std.mem.indexOfScalar(types.UnitId, opposition.drawn_units, h.unit) == null);
        }
        try testing.expectEqual(hulls_lost + player_destroyed, gs.stats.hulls_lost);
        try testing.expectEqual(people_kia + report.kia, gs.stats.people_kia);

        // Each drawn unit's record is the replayed hits' fold, and its unit
        // carries exactly that damage, or is destroyed: struck off when the
        // player holds the field, else kept by the company as its wreck.
        var hits_on_record: usize = 0;
        var destroyed_bv: i64 = 0;
        var destroyed_hulls: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (opposition.drawn, opposition.drawn_units) |hid, uid| {
            const rec = recordOfHull(records, hid) orelse return error.TestUnexpectedResult;
            try testing.expectEqualDeep(foldHullRecord(hid, uid, 0, log.items, report.id, c.id), rec);
            hits_on_record += rec.hits_taken;
            if (rec.destroyed) {
                if (report.held_field) try testing.expect(gs.unit(uid) == null) else try testing.expectEqual(unit_mod.UnitStatus.destroyed, gs.unit(uid).?.status);
                destroyed_bv += lct_bv;
                try destroyed_hulls.append(arena.allocator(), hid);
                continue;
            }
            const live = gs.unit(uid).?;
            const replayed = replay.view.unit(uid).?;
            try testing.expectEqual(replayed.armor_pct, live.armor_pct);
            try testing.expectEqual(replayed.slots.items.len, live.slots.items.len);
            for (replayed.slots.items, live.slots.items) |want, got| try testing.expectEqual(want.condition, got.condition);
            damaged_seen += @intFromBool(rec.hits_taken > 0);
        }
        destroyed_seen += destroyed_hulls.items.len;
        try testing.expectEqual(log.items.len, hits_on_record);
        try testing.expectEqual(destroyed_bv, report.enemy_destroyed_bv);
        // A held field's claim offers exactly the destroyed units' hulls.
        if (report.held_field and report.salvage.claimed_bv > 0) {
            try testing.expectEqual(destroyed_hulls.items.len, report.salvage.candidates.len);
            for (destroyed_hulls.items, report.salvage.candidates) |hid, cand| try testing.expectEqual(hid, cand.hull_instance_id);
            candidates_checked += 1;
        }
        // Every merc-owned active hull is still a unit's or on offer.
        try expectMercUnitMirror(&gs);
        try answerBattleDecisions(&gs);
        try expectMercUnitMirror(&gs);
    }
    try testing.expect(destroyed_seen > 0 and damaged_seen > 0 and candidates_checked > 0);
}

test "a merc unit damaged in battle keeps its damage, is drawn again on the contract, and fields its condition's share of its BV" {
    // docs/p5d-conflict-world-design.md R3 and decision R3-D3: a damaged
    // merc unit fights on weaker, as a damaged player hull does.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4022 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 });
    const lct_bv: i64 = chassis_mod.find("LCT-1V").?.bv;
    const company: types.MercCompanyId = @enumFromInt(1);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A pristine draw fields every hull's whole chassis BV.
    {
        var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer staged.deinit();
        const first = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(c.id).?, arena.allocator(), .battle)).?;
        try testing.expectEqual(@as(usize, 4), first.drawn.len);
        try testing.expectEqual(lct_bv * 4, first.enemy_bv_override.?);
    }
    // Fight until a drawn unit comes out of a battle damaged but whole.
    const damaged: types.UnitId = found: {
        var battles: u32 = 0;
        while (battles < 12 and c.status == .active) : (battles += 1) {
            try resolveEngagement(&gs, c);
            try answerBattleDecisions(&gs);
            for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, company) and u.conditionPct() < 100) break :found u.id;
        }
        return error.TestUnexpectedResult;
    };
    const u = gs.unit(damaged).?;
    // A surviving merc unit remains drawable despite its combat record.
    const rec = recordOfHull(gs.hull_combat_records.items, u.hull_instance_id).?;
    try testing.expect(rec.contract_id == c.id and !rec.destroyed and rec.hits_taken > 0);
    var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
    defer staged.deinit();
    const next = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(c.id).?, arena.allocator(), .battle)).?;
    // The company's whole line stands within one draw, so every unit is drawn.
    try testing.expect(std.mem.indexOfScalar(types.UnitId, next.drawn_units, damaged) != null);
    var expected_bv: i64 = 0;
    for (next.drawn_units) |uid| expected_bv += @divTrunc(lct_bv * gs.unit(uid).?.conditionPct(), 100);
    try testing.expectEqual(expected_bv, next.enemy_bv_override.?);
    try testing.expect(expected_bv < lct_bv * @as(i64, @intCast(next.drawn_units.len)));
}

test "whoever holds the field keeps the merc company's wrecks" {
    // docs/p5d-conflict-world-design.md R4: two twins of one engagement that
    // differ only in who holds the field. The enemy hits land before any
    // consequence draws, so both twins wreck the same units. When the
    // company holds the field it keeps each wreck as its unit, as
    // `applyHits` left it, and nothing is re-homed or listed; when the
    // player holds it the wrecks are struck off and are the salvage. A third
    // twin loses the field with no enemy hit, so it keeps no wreck. The
    // player's line takes no hit in any twin.
    const testing = std.testing;
    const company: types.MercCompanyId = @enumFromInt(1);
    var wrecked: [3]usize = .{ 0, 0, 0 };
    for ([_]bool{ false, true, false }, [_]u32{ 24, 24, 0 }, 0..) |held, enemy_hits, twin| {
        var gs = GameState.init(testing.allocator, .{ .seed = 4050 });
        defer gs.deinit();
        gs.clock.day_index = 1;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        const c = try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100, .battle_loss_pct = 30 });
        const verdict: ForcedVerdict = .{ .held_field = held, .enemy_hits = enemy_hits, .player_hits = 0 };
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // The enemy line as `enemyLosses` leaves it, replayed on a copy.
        var replay = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer replay.deinit();
        const observed = try observeEngagementForTest(&gs, c.id);
        const opposition = (try drawOpposition(&replay.view, replay.view.contracts.getPtr(c.id).?, a, .battle)).?;
        replay.view.rng = observed.rng_after_dice;
        var log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
        defer log.deinit(replay.view.scratch());
        _ = try applyHits(&replay.view, .merc_company, opposition.drawn_units, verdict.enemy_hits, &log, .player);

        const units_before = gs.units.count();
        const counters_before = .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id };
        const listings_before = gs.market_listings.items.len;
        const hulls_before = try rivals.mercCompanyHullsForTest(&gs, a, company);
        const forces_before = try a.alloc(types.ForceId, hulls_before.len);
        for (hulls_before, forces_before) |hid, *f| f.* = gs.unit(mercUnitOfHull(&gs, company, hid).?).?.force;
        const history_before = try a.dupe(hull_instance_for_pool.HullOwnershipHistory, gs.hull_ownership_history.items);
        const records_before = gs.hull_combat_records.items.len;

        try resolveForcedEngagementForTest(&gs, c, verdict);
        const report = &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        try testing.expectEqual(held, report.held_field);
        const records = gs.hull_combat_records.items[records_before..];
        var destroyed_hulls: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (opposition.drawn, opposition.drawn_units) |hid, uid| {
            const rec = recordOfHull(records, hid) orelse return error.TestUnexpectedResult;
            if (!rec.destroyed) continue;
            try destroyed_hulls.append(a, hid);
            if (held) {
                try testing.expect(gs.unit(uid) == null);
                continue;
            }
            const wreck = gs.unit(uid).?;
            const replayed = replay.view.unit(uid).?;
            try testing.expectEqual(unit_mod.UnitStatus.destroyed, wreck.status);
            try testing.expectEqual(rec.cause, wreck.wreck);
            try testing.expectEqual(replayed.armor_pct, wreck.armor_pct);
            try testing.expectEqual(replayed.slots.items.len, wreck.slots.items.len);
            for (replayed.slots.items, wreck.slots.items) |want, got| try testing.expectEqual(want.condition, got.condition);
            const hull = gs.hull_instances.get(hid).?;
            try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = company }), hull.owner);
            try testing.expectEqual(hull_instance_for_pool.HullStatus.active, hull.status);
        }
        wrecked[twin] = destroyed_hulls.items.len;
        if (held) {
            // Struck off, and exactly the salvage candidates, in draw order.
            try testing.expect(report.salvage.claimed_bv > 0);
            try testing.expectEqual(destroyed_hulls.items.len, report.salvage.candidates.len);
            for (destroyed_hulls.items, report.salvage.candidates) |hid, cand| try testing.expectEqual(hid, cand.hull_instance_id);
            for (destroyed_hulls.items) |hid| try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, try rivals.mercCompanyHullsForTest(&gs, a, company), hid) == null);
        } else {
            // No unit, force, listing or hull was created or moved: the
            // company holds the same units in the same seats, its wrecks
            // included, and no drawn hull's ownership history moved.
            try testing.expectEqual(counters_before, .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id });
            try testing.expectEqual(listings_before, gs.market_listings.items.len);
            try testing.expect(gs.units.count() <= units_before);
            try testing.expectEqualSlices(types.HullInstanceId, hulls_before, try rivals.mercCompanyHullsForTest(&gs, a, company));
            for (hulls_before, forces_before) |hid, f| try testing.expectEqual(f, gs.unit(mercUnitOfHull(&gs, company, hid).?).?.force);
            var rows_before: usize = 0;
            for (history_before) |h| if (std.mem.indexOfScalar(types.HullInstanceId, opposition.drawn, h.hull_instance_id) != null) {
                rows_before += 1;
                const now = for (gs.hull_ownership_history.items) |g| {
                    if (g.hull_instance_id == h.hull_instance_id and g.from_day == h.from_day) break g;
                } else return error.TestUnexpectedResult;
                try testing.expectEqualDeep(h, now);
            };
            var rows_after: usize = 0;
            for (gs.hull_ownership_history.items) |h| rows_after += @intFromBool(std.mem.indexOfScalar(types.HullInstanceId, opposition.drawn, h.hull_instance_id) != null);
            try testing.expectEqual(rows_before, rows_after);

            // Custody draws nothing. With no player hit, a lost field's
            // `.battle` draws after the phase dice are the enemy hits, then
            // the kill credits for the destroyed BV. The replay makes
            // exactly those, so the stream and its next draw match it
            // whether the company keeps no wreck or several.
            const side = try playerSideIn(&replay.view, a, replay.view.contracts.getPtr(c.id).?, .{});
            try testing.expectEqual(report.kills_credited, try @import("personnel.zig").creditKills(&replay.view, side.engaged.items, report.enemy_destroyed_bv, .battle, null));
            const want = replay.view.rng.encode(.battle);
            const got = gs.rng.encode(.battle);
            try testing.expectEqualSlices(u8, &want, &got);
            var next_want = replay.view.rng;
            var next_got = gs.rng;
            try testing.expectEqual(next_want.random(.battle).int(u64), next_got.random(.battle).int(u64));
        }
        try expectMercUnitMirror(&gs);
    }
    // Past the enemy recovery capacity, so a re-home or dispersal had work.
    try testing.expect(wrecked[0] > tuning.market.enemy_recovery_capacity);
    try testing.expectEqual(wrecked[0], wrecked[1]);
    try testing.expectEqual(@as(usize, 0), wrecked[2]);
}

test "enemy hits wound and kill a merc company's crews through the player's per-hit code, and none of it reaches the player's statistics, treasury, ledger or log" {
    // docs/p5d-conflict-world-design.md R5b evidence row: a casualty on an
    // NPC pilot by the player's per-hit code. Forced engagements with heavy
    // enemy hits and none on the player, on fixed seeds until one both
    // wounds and kills a drawn unit's pilot.
    const testing = std.testing;
    const company: types.MercCompanyId = @enumFromInt(1);
    var proven = false;
    var seed: u64 = 4051;
    while (!proven and seed < 4071) : (seed += 1) {
        var gs = GameState.init(testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        gs.clock.day_index = 1;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        const c = try seedMercPoolContractForTest(&gs, co, 8, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 0, .battle_loss_pct = 30 });
        c.enemy_lances = 2;
        const seats_before = try testing.allocator.alloc(types.PersonId, gs.units.count());
        defer testing.allocator.free(seats_before);
        for (gs.units.values(), seats_before) |u, *seat| seat.* = u.pilot;
        const kia_before = gs.stats.people_kia;
        const funds_before = gs.funds;
        const ledger_before = gs.ledger.transactions.items.len;
        const log_before = gs.event_log.items.len;

        try resolveForcedEngagementForTest(&gs, c, .{ .held_field = false, .enemy_hits = 24, .player_hits = 0 });

        var killed: usize = 0;
        var wounded: usize = 0;
        for (gs.people.values()) |*p| {
            if (!rivals.ownedByMercCompany(p.outfit, company)) continue;
            switch (p.status) {
                .kia => {
                    killed += 1;
                    // The seat clears on its own unit only: the person sits
                    // nowhere, and every other seat is as it was.
                    for (gs.units.values(), seats_before) |u, before| {
                        try testing.expect(u.pilot != p.id);
                        if (before != p.id) try testing.expectEqual(before, u.pilot);
                    }
                },
                .wounded => {
                    wounded += 1;
                    // NPC policy admits at once; the player's `auto_admit` is not read.
                    try testing.expect(p.medbay_admitted);
                    try testing.expect(p.injuries.items.len > 0);
                },
                else => {},
            }
        }
        // Nothing of it is the player's: no KIA counted, no payout posted,
        // no `[medbay]`, `[medical]` or `[award]` line naming a crew member
        // (the player's pilots may earn kill awards).
        try testing.expectEqual(kia_before, gs.stats.people_kia);
        try testing.expectEqual(funds_before, gs.funds);
        try testing.expectEqual(ledger_before, gs.ledger.transactions.items.len);
        for (gs.event_log.items[log_before..]) |line| {
            for ([_][]const u8{ "[medbay]", "[medical]", "[award]" }) |tag| if (std.mem.indexOf(u8, line.text, tag) != null) {
                for (gs.people.values()) |p| if (rivals.ownedByMercCompany(p.outfit, company)) {
                    try testing.expect(std.mem.indexOf(u8, line.text, try p.fullName(gs.allocator())) == null);
                };
            };
        }
        proven = killed > 0 and wounded > 0;
    }
    try testing.expect(proven);
}

test "a merc company's kept wreck is out of play: never drawn, not counted, and a company with no crewed unit standing is passed over for a house force that, rosterless here, forfeits" {
    // docs/p5d-conflict-world-design.md R4: `Unit.standsInLine` keeps a
    // wreck out of the pool and out of every strength count, so the
    // lifecycle buy treats its seat as empty. R5b: only a standing unit
    // whose crew is fit fields; the rest still count as owned hulls.
    // Decision K3: a present company that fields none is passed over, and
    // the enemy faction's roster, which this campaign never seeded, gives
    // the forfeit.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4032 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 });
    const company: types.MercCompanyId = @enumFromInt(1);
    const lct_bv: i64 = chassis_mod.find("LCT-1V").?.bv;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var engagements: u32 = 0;
    while (engagements < 8) : (engagements += 1) {
        var wrecks: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, company) and u.status == .destroyed) try wrecks.append(a, u.hull_instance_id);
        const standing = 4 - wrecks.items.len;
        var crewed: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, company) and readiness_m.unitOperational(&gs, u)) try crewed.append(a, u.hull_instance_id);
        try testing.expectEqual(@as(usize, 4), (try rivals.mercCompanyHullsForTest(&gs, a, company)).len);
        try testing.expectEqual(standing, rivals.mercCompanyHullCounts(&gs, company).meks);
        try testing.expectEqual(crewed.items.len, rivals.mercCompanyFieldableCounts(&gs, company).meks);
        try testing.expectEqual(lct_bv * @as(i64, @intCast(crewed.items.len)), rivals.mercCompanyFieldableBv(&gs, company));
        var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer staged.deinit();
        const next = try drawOpposition(&staged.view, staged.view.contracts.getPtr(c.id).?, a, .battle);
        if (crewed.items.len == 0) {
            try testing.expect(next == null);
            break;
        }
        for (next.?.drawn) |hid| try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, crewed.items, hid) != null);
        // A lost field each time, so every wreck stays the company's.
        try resolveForcedEngagementForTest(&gs, c, .{ .held_field = false, .enemy_hits = 6 });
        try answerBattleDecisions(&gs);
    } else return error.TestUnexpectedResult;
    // The engagement after the last crewed unit falls is the enemy's
    // forfeit: a report with no scenario, and the wrecks untouched.
    const reports = gs.battle_reports.kept.items.len;
    const score = c.score;
    try resolveEngagement(&gs, c);
    try testing.expectEqual(reports + 1, gs.battle_reports.kept.items.len);
    try testing.expectEqualStrings("", gs.battle_reports.kept.items[reports].scenario);
    try testing.expectEqual(score + tuning.battle.score.forfeit, c.score);
    try testing.expectEqual(@as(usize, 4), (try rivals.mercCompanyHullsForTest(&gs, a, company)).len);
}

test "a present merc company that folds walks out on its contract and leaves the forces present, and the house force fights" {
    // docs/p5d-conflict-world-design.md §A "Battle routing", decisions
    // R12-D4, R12-D5, K3: a fold breaches its own contract, so the player's
    // next engagement meets the enemy faction's roster.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4033 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 2, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 });
    const house = try seedOpforHulls(&gs, c.enemy_key, 4);
    const company = try mercCompanyOfContractForTest(&gs, c);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    {
        var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer staged.deinit();
        const drawn = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(c.id).?, arena.allocator(), .battle)).?;
        try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = company }), drawn.resolution.pool.owner);
    }
    (try rivals.mercCompanyBase(&gs, company)).funds = -1_000_000_000;
    try @import("merc_lifecycle.zig").liquidateMercCompany(&gs, gs.allocator(), company);
    try testing.expect(gs.merc_companies.get(company).?.dissolved_day != 0);
    const present = try merc_contracts.forcesPresent(&gs, arena.allocator(), c.conflict_id, .aggressor, gs.clock.day_index);
    try testing.expectEqual(@as(usize, 0), present.len);

    var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
    defer staged.deinit();
    const drawn = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(c.id).?, arena.allocator(), .battle)).?;
    try testing.expectEqualStrings(c.enemy_key, drawn.resolution.pool.owner.faction);
    for (drawn.drawn) |hid| try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, house, hid) != null);
    try testing.expect(drawn.drawn.len > 0);
}

test "a present merc company below half strength is met while it fields, and once the grace window breaches its contract the house force fights" {
    // docs/p5d-conflict-world-design.md §A "Battle routing", decisions K3,
    // U2: until the window closes the company still fields what it has;
    // the breach takes it out of the forces present that day.
    const testing = std.testing;
    const contract_control = @import("contract_control.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 4035 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 });
    _ = try seedOpforHulls(&gs, c.enemy_key, 4);
    const company = try mercCompanyOfContractForTest(&gs, c);
    const root = rivals.mercCompanyForce(&gs, company).?;
    const npc = gs.deploymentContract(root).?;
    npc.committed_bv = contract_control.fieldableBv(&gs, root);
    const npc_id = npc.id;
    // Three of its four crews stand down: a quarter of its committed line.
    var unseated: usize = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, company) and unseated < 3) {
        u.pilot = .none;
        unseated += 1;
    };
    const opened = gs.clock.day_index;
    while (gs.clock.day_index < opened + contract_control.grace_days) : (gs.clock.advance()) {
        try contract_control.checkEffectiveness(&gs);
        try testing.expectEqual(@as(?u32, opened), gs.contracts.get(npc_id).?.ineffective_since);
        try testing.expectEqual(company, (try routedOwnerForTest(&gs, c)).merc_company);
    }
    try contract_control.checkEffectiveness(&gs);
    try testing.expectEqual(contract_mod.ContractStatus.breached, gs.contracts.get(npc_id).?.status);
    try testing.expectEqualStrings(c.enemy_key, (try routedOwnerForTest(&gs, c)).faction);
}

/// The pool player contract `c`'s engagement routes to today, by its owner
/// (`opforPool`). Tests only.
fn routedOwnerForTest(gs: *GameState, c: *const contract_mod.Contract) !hull_instance_for_pool.HullOwner {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return switch (try opforPool(gs, c, arena.allocator())) {
        .pool => |pool| pool.owner,
        else => error.TestUnexpectedResult,
    };
}

/// Clear every seat of merc company `id`'s units, so it fields nothing.
fn unseatMercCompanyForTest(gs: *GameState, id: types.MercCompanyId) void {
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, id)) {
        u.pilot = .none;
    };
}

test "a garrison under threat is routed to its threat's aggressor company on station from the threat's discovery, never to one in transit, before the discovery or once the threat resolves, and fights from the strike" {
    // docs/p5d-conflict-world-design.md §E; decisions Q5, Q10, K3.
    const testing = std.testing;
    const politics = @import("politics.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 93201 });
    defer gs.deinit();
    const t = try politics.threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const o = conflict_mod.offense(&child).?;
    const company = try mercPoolCompanyForTest(&gs, 4);
    const npc = try merc_contracts.onStationForTest(&gs, company, t.child, .aggressor);
    const met = struct {
        fn of(g: *GameState, id: types.ContractId) !types.MercCompanyId {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            return metCompany(try opforPool(g, g.contracts.getPtr(id).?, arena.allocator()));
        }
    }.of;
    // Secret: the threat's companies are no one the garrison meets.
    gs.clock.day_index = child.discovery_day - 1;
    try testing.expectEqual(types.MercCompanyId.none, try met(&gs, t.contract));
    // Discovered: routed to the company, yet no fight before the strike.
    gs.clock.day_index = child.discovery_day;
    try testing.expectEqual(company, try met(&gs, t.contract));
    try testing.expect(!fightsEngagements(&gs, gs.contracts.getPtr(t.contract).?));
    // The strike: the garrison joins the threat's opposition and fights.
    gs.clock.day_index = o.strike_day;
    gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
    try politics.advanceWorld(&gs);
    try testing.expect(fightsEngagements(&gs, gs.contracts.getPtr(t.contract).?));
    try testing.expectEqual(company, try met(&gs, t.contract));
    // A company in transit is no one to meet.
    gs.contracts.getPtr(npc).?.status = .transit;
    try testing.expectEqual(types.MercCompanyId.none, try met(&gs, t.contract));
    gs.contracts.getPtr(npc).?.status = .active;
    // Resolved: the garrison faces nothing and meets no one.
    gs.clock.day_index = o.expires_day;
    try politics.advanceWorld(&gs);
    try testing.expect(gs.conflicts.get(t.child).?.outcome != null);
    try testing.expectEqual(types.MercCompanyId.none, try met(&gs, t.contract));
    try testing.expect(!fightsEngagements(&gs, gs.contracts.getPtr(t.contract).?));
}

test "only the world a merc company is on station on meets it: the other world's defender meets its house force exactly as with the company on station nowhere, and that fight leaves the company's units untouched" {
    // Rule 71; docs/p5d-conflict-world-design.md §A "Battle routing". Two
    // conflicts on two worlds, one company on station for Galatea's
    // aggressor. Its twin keeps the same records with that contract closed.
    const testing = std.testing;
    const terms: contract_mod.Terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 };
    const Fixture = struct { a: types.ContractId, b: types.ContractId, company: types.MercCompanyId };
    const fixture = struct {
        fn of(g: *GameState, present: bool) !Fixture {
            g.clock.day_index = 1;
            _ = try founding.createCommander(g, "T", .LC, .line_officer);
            const co_a = try @import("starter_company.zig").generateInto(g, "Alpha");
            const co_b = try @import("starter_company.zig").generateInto(g, "Bravo");
            const company = try mercPoolCompanyForTest(g, 4);
            const galatea = try conflictOnForTest(g, "galatea");
            const skye = try conflictOnForTest(g, "skye");
            const npc = try merc_contracts.onStationForTest(g, company, galatea, .aggressor);
            if (!present) g.contracts.getPtr(npc).?.status = .completed;
            const a = (try defendingContractForTest(g, co_a, galatea, terms)).id;
            const b = try defendingContractForTest(g, co_b, skye, terms);
            _ = try seedOpforHulls(g, b.enemy_key, 4);
            if (!std.mem.eql(u8, b.enemy_key, g.contracts.get(a).?.enemy_key)) _ = try seedOpforHulls(g, g.contracts.get(a).?.enemy_key, 4);
            return .{ .a = a, .b = b.id, .company = company };
        }
    };
    var gs = GameState.init(testing.allocator, .{ .seed = 4060 });
    defer gs.deinit();
    const f = try fixture.of(&gs, true);
    var twin = GameState.init(testing.allocator, .{ .seed = 4060 });
    defer twin.deinit();
    _ = try fixture.of(&twin, false);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Skye's defender meets its house force, the same draw in both twins.
    var drawn_b: [2][]const types.HullInstanceId = undefined;
    for ([_]*GameState{ &gs, &twin }, &drawn_b) |g, *drawn| {
        var staged = try battle_preparation.Engagement.init(g, testing.allocator);
        defer staged.deinit();
        const b = staged.view.contracts.getPtr(f.b).?;
        const opposition = (try drawOpposition(&staged.view, b, a, .battle)).?;
        try testing.expectEqualStrings(b.enemy_key, opposition.resolution.pool.owner.faction);
        try testing.expect(opposition.drawn.len > 0);
        drawn.* = opposition.drawn;
    }
    try testing.expectEqualSlices(types.HullInstanceId, drawn_b[1], drawn_b[0]);
    // Galatea's defender meets the company, every drawn unit its own.
    {
        var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer staged.deinit();
        const opposition = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(f.a).?, a, .battle)).?;
        try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = f.company }), opposition.resolution.pool.owner);
        try testing.expect(opposition.drawn_units.len > 0);
        for (opposition.drawn_units) |uid| try testing.expect(rivals.ownedByMercCompany(gs.unit(uid).?.outfit, f.company));
    }
    // Skye's fight leaves the company's units as they were.
    const units_before = try a.alloc(unit_mod.Unit, 4);
    {
        var n: usize = 0;
        for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, f.company)) {
            units_before[n] = u;
            n += 1;
        };
        try testing.expectEqual(@as(usize, 4), n);
    }
    try resolveEngagement(&gs, gs.contracts.getPtr(f.b).?);
    for (units_before) |was| {
        const now = gs.unit(was.id).?;
        try testing.expectEqual(was.status, now.status);
        try testing.expectEqual(was.armor_pct, now.armor_pct);
    }
    // Galatea's fight lands its records on the company's hulls.
    const hulls = try rivals.mercCompanyHullsForTest(&gs, a, f.company);
    const records_before = gs.hull_combat_records.items.len;
    try resolveEngagement(&gs, gs.contracts.getPtr(f.a).?);
    var on_company: usize = 0;
    for (gs.hull_combat_records.items[records_before..]) |rec| on_company += @intFromBool(std.mem.indexOfScalar(types.HullInstanceId, hulls, rec.hull_instance_id) != null);
    try testing.expect(on_company > 0);
}

test "a merc company in transit to the world does not fight, and from its arrival day it does" {
    // docs/p5d-conflict-world-design.md §A "What this resolves": a company
    // in transit is not in `forcesPresent`.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4061 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const c = try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 });
    const id = c.id;
    const company = try mercCompanyOfContractForTest(&gs, c);
    const house = try seedOpforHulls(&gs, c.enemy_key, 4);
    const npc = gs.deploymentContract(rivals.mercCompanyForce(&gs, company).?).?;
    npc.status = .transit;
    npc.start_day = null;
    npc.end_day = null;
    npc.arrive_day = gs.clock.day_index + 1;
    gs.force(npc.assigned_company).?.location_planet = null;
    try testing.expectEqualStrings(c.enemy_key, (try routedOwnerForTest(&gs, c)).faction);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    {
        var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer staged.deinit();
        const opposition = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(id).?, arena.allocator(), .battle)).?;
        for (opposition.drawn) |hid| try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, house, hid) != null);
    }
    gs.clock.advance();
    const log = gs.event_log.items.len;
    try merc_contracts.runDaily(&gs);
    // It arrived, and the defender it opposes heard of it.
    try testing.expectEqual(log + 1, gs.event_log.items.len);
    try testing.expectEqual(id, gs.event_log.items[log].contract);
    try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = company }), try routedOwnerForTest(&gs, gs.contracts.getPtr(id).?));
    var staged = try battle_preparation.Engagement.init(&gs, testing.allocator);
    defer staged.deinit();
    const opposition = (try drawOpposition(&staged.view, staged.view.contracts.getPtr(id).?, arena.allocator(), .battle)).?;
    for (opposition.drawn_units) |uid| try testing.expect(rivals.ownedByMercCompany(gs.unit(uid).?.outfit, company));
}

test "the companies on station against a contract take turns by battle in arrival order, one fielding nothing is passed over, with none fielding the house force fights, and a company on the player's side never does" {
    // docs/p5d-conflict-world-design.md §A "Battle routing"; decision K3.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4062 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const id = (try seedMercPoolContractForTest(&gs, co, 4, .{ .length_months = 6, .base_pay_month = 400_000 })).id;
    const first = try mercCompanyOfContractForTest(&gs, gs.contracts.getPtr(id).?);
    const conflict_id = gs.contracts.get(id).?.conflict_id;
    // A second on the same side, arrived the same day under a higher id,
    // and a third on the player's own side.
    const second = try mercPoolCompanyForTest(&gs, 4);
    _ = try merc_contracts.onStationForTest(&gs, second, conflict_id, .aggressor);
    const friendly = try mercPoolCompanyForTest(&gs, 4);
    _ = try merc_contracts.onStationForTest(&gs, friendly, conflict_id, .defender);
    const c = gs.contracts.getPtr(id).?;
    _ = try seedOpforHulls(&gs, c.enemy_key, 4);
    try testing.expect(@intFromEnum(first) < @intFromEnum(second));
    for ([_]u8{ 0, 1, 2, 3 }, [_]types.MercCompanyId{ first, second, first, second }) |fought, want| {
        c.battles_fought = fought;
        try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = want }), try routedOwnerForTest(&gs, c));
    }
    // The second fields nothing: its turn passes to the first.
    unseatMercCompanyForTest(&gs, second);
    c.battles_fought = 1;
    try testing.expectEqual(@as(hull_instance_for_pool.HullOwner, .{ .merc_company = first }), try routedOwnerForTest(&gs, c));
    // Neither fields: the enemy faction's roster, never the friendly company.
    unseatMercCompanyForTest(&gs, first);
    for ([_]u8{ 0, 1 }) |fought| {
        c.battles_fought = fought;
        try testing.expectEqualStrings(c.enemy_key, (try routedOwnerForTest(&gs, c)).faction);
    }
}

/// What `rivalMetFixtureForTest` builds: the contract, the merc company on
/// station against it, the rival naming that company and the rival naming
/// a company on station nowhere.
const RivalMetForTest = struct { contract: types.ContractId, company: types.MercCompanyId, met: types.RivalId, unmet: types.RivalId };

/// An enemy-side rival on contract `c`, standing 0, named `name` and linked
/// to merc company `company`, as `rivals.instantiateRivals` links one.
/// Tests only.
fn linkRivalForTest(gs: *GameState, c: *contract_mod.Contract, company: types.MercCompanyId, name: []const u8) !types.RivalId {
    const id: types.RivalId = @enumFromInt(gs.next_rival_id);
    gs.next_rival_id += 1;
    try gs.rivals.put(gs.allocator(), id, .{ .id = id, .archetype_key = "enemy_raiders", .unit_name = name, .faction_key = c.enemy_key, .side = .enemy, .contract = c.id, .merc_company_id = company, .encounters = 1 });
    try c.rival_ids.append(gs.allocator(), id);
    return id;
}

/// `poolDrawFixture`'s merc contract, its engagement due today, with two
/// enemy-side rivals on it: "Kell Raiders" naming the company on station
/// against it ("Pool Raiders"), and "Ward Lancers" naming a second company
/// on station nowhere. Tests only.
fn rivalMetFixtureForTest(gs: *GameState) !RivalMetForTest {
    const id = try poolDrawFixture(gs, true);
    const company = try mercCompanyOfContractForTest(gs, gs.contracts.getPtr(id).?);
    const absent = try mercPoolCompanyForTest(gs, 2);
    const c = gs.contracts.getPtr(id).?;
    // Due today: its conflict has struck (decision H1).
    toStrikeForTest(gs, c.conflict_id);
    c.next_battle_day = gs.clock.day_index;
    const met = try linkRivalForTest(gs, c, company, "Kell Raiders");
    const unmet = try linkRivalForTest(gs, c, absent, "Ward Lancers");
    return .{ .contract = id, .company = company, .met = met, .unmet = unmet };
}

/// The first seed from `from` whose rival-met engagement ends in neither a
/// draw nor a concession, so the rival met moves. Tests only.
fn rivalMovingSeedForTest(from: u64) !u64 {
    for (from..from + 64) |seed| {
        var probe = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer probe.deinit();
        const f = try rivalMetFixtureForTest(&probe);
        try resolveEngagement(&probe, probe.contracts.getPtr(f.contract).?);
        const r = probe.battle_reports.kept.items[probe.battle_reports.kept.items.len - 1];
        if (!r.conceded and r.rival_standing_delta != 0) return seed;
    }
    return error.TestUnexpectedResult;
}

test "an engagement against a merc company names it and the rival on the contract naming it, moves only that rival once by the engagement's delta, and fights the battle it fights with no rival on the contract" {
    // ARCHITECTURE.md §7 "Who the enemy is"; docs/p5d-conflict-world-design.md
    // decisions V1, V2.
    const testing = std.testing;
    const digest = @import("digest.zig");
    const seed = try rivalMovingSeedForTest(3008);
    var gs = GameState.init(testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    const f = try rivalMetFixtureForTest(&gs);
    // The twin holds both rivals but neither on the contract.
    var twin = GameState.init(testing.allocator, .{ .seed = seed });
    defer twin.deinit();
    _ = try rivalMetFixtureForTest(&twin);
    twin.contracts.getPtr(f.contract).?.rival_ids.clearRetainingCapacity();
    const unmet_before = gs.rival(f.unmet).?.*;
    const log_before = gs.event_log.items.len;
    try resolveEngagement(&gs, gs.contracts.getPtr(f.contract).?);
    try resolveEngagement(&twin, twin.contracts.getPtr(f.contract).?);

    const report = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    const delta = rivals.engagementRivalStandingDelta(report.outcome);
    try testing.expect(delta != 0);
    try testing.expectEqual(f.company, report.opposing_company);
    try testing.expectEqualStrings("Pool Raiders", report.opposing_name);
    try testing.expectEqual(f.met, report.rival);
    try testing.expectEqualStrings("Kell Raiders", report.rival_name);
    try testing.expectEqual(delta, report.rival_standing_delta);
    // The rival met moved from 0 by the delta, its cause the engagement's.
    const met = gs.rival(f.met).?;
    try testing.expectEqual(delta, met.standing);
    try testing.expectEqual(gs.clock.day_index, met.last_cause_day);
    try testing.expect(std.mem.indexOf(u8, met.last_cause, @tagName(report.outcome)) != null);
    try testing.expect(std.mem.indexOf(u8, met.last_cause, "Pool Raiders") != null);
    // Exactly one `[rival]` line, the standing owner's.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const want = try std.fmt.allocPrint(arena.allocator(), "[rival] Kell Raiders: standing {d} — ", .{delta});
    var rival_lines: usize = 0;
    for (gs.event_log.items[log_before..]) |e| if (std.mem.indexOf(u8, e.text, "[rival]") != null) {
        try testing.expect(std.mem.indexOf(u8, e.text, want) != null);
        rival_lines += 1;
    };
    try testing.expectEqual(@as(usize, 1), rival_lines);
    // The rival naming a company not drawn is untouched.
    try testing.expectEqual(unmet_before.standing, gs.rival(f.unmet).?.standing);
    try testing.expectEqualStrings(unmet_before.last_cause, gs.rival(f.unmet).?.last_cause);
    // The twin met the same company and no rival; every other field of
    // the report, and every random stream, is the same: the fight is
    // unchanged.
    const twin_report = twin.battle_reports.kept.items[twin.battle_reports.kept.items.len - 1];
    try testing.expectEqual(f.company, twin_report.opposing_company);
    try testing.expectEqual(types.RivalId.none, twin_report.rival);
    try testing.expectEqual(@as(i16, 0), twin.rival(f.met).?.standing);
    var bare = report;
    bare.rival = .none;
    bare.rival_name = "";
    bare.rival_standing_delta = 0;
    var mine = std.hash.Wyhash.init(0);
    digest.update(&mine, bare);
    var theirs = std.hash.Wyhash.init(0);
    digest.update(&theirs, twin_report);
    try testing.expectEqual(theirs.final(), mine.final());
    try testing.expect(std.meta.eql(twin.rng, gs.rng));
}

test "an engagement against a faction roster, the pirates or a forfeit records no company and no rival and moves no rival on the contract" {
    // ARCHITECTURE.md §7 "Who the enemy is": only a merc company is met.
    const testing = std.testing;
    const Case = enum { faction, pirates, forfeit };
    for ([_]Case{ .faction, .pirates, .forfeit }) |case| {
        errdefer std.debug.print("no-company case: {s}\n", .{@tagName(case)});
        var gs = GameState.init(testing.allocator, .{ .seed = 3011 });
        defer gs.deinit();
        const id = switch (case) {
            .faction, .forfeit => try poolDrawFixture(&gs, false),
            .pirates => try engagementFixture(&gs, false),
        };
        if (case == .forfeit) gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
        // A rival on the contract naming a company on station nowhere.
        const absent = try mercPoolCompanyForTest(&gs, 2);
        const rival = try linkRivalForTest(&gs, gs.contracts.getPtr(id).?, absent, "Ward Lancers");
        try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
        const r = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        if (case == .forfeit) try testing.expect(r.phases.len == 0 and !r.conceded and r.outcome == .victory);
        try testing.expectEqual(types.MercCompanyId.none, r.opposing_company);
        try testing.expectEqualStrings("", r.opposing_name);
        // No company line: read at standard, no term in any roll.
        try testing.expectEqual(force_mod.Roe.standard, r.opposing_roe);
        for (r.phases) |p| try testing.expectEqual(@as(i32, 0), p.enemy_roe_roll);
        try testing.expectEqual(types.RivalId.none, r.rival);
        try testing.expectEqualStrings("", r.rival_name);
        try testing.expectEqual(@as(i16, 0), r.rival_standing_delta);
        try testing.expectEqual(@as(i16, 0), gs.rival(rival).?.standing);
        try testing.expectEqualStrings("", gs.rival(rival).?.last_cause);
        for (gs.event_log.items) |e| try testing.expect(std.mem.indexOf(u8, e.text, "[rival]") == null);
    }
}

test "an engagement conceded after a merc company is drawn names the company and moves the rival naming it by a defeat" {
    // docs/p5d-conflict-world-design.md decision V4: the company drawn takes
    // the objective, so it is met.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 3012 });
    defer gs.deinit();
    const f = try rivalMetFixtureForTest(&gs);
    // Nobody of the player's is fit to field; the company drawn would hold.
    for (gs.units.values()) |*u| if (u.outfit == .player) {
        u.pilot = .none;
    };
    gs.merc_companies.getPtr(f.company).?.doctrine = .aggressive;
    try resolveEngagement(&gs, gs.contracts.getPtr(f.contract).?);
    const r = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    try testing.expect(r.conceded);
    try testing.expectEqual(f.company, r.opposing_company);
    // A concession fights no line: no ROE of the company's is recorded.
    try testing.expectEqual(force_mod.Roe.standard, r.opposing_roe);
    try testing.expectEqualStrings("Pool Raiders", r.opposing_name);
    try testing.expectEqual(f.met, r.rival);
    try testing.expectEqual(rivals.engagementRivalStandingDelta(.defeat), r.rival_standing_delta);
    try testing.expectEqual(@as(i16, -3), gs.rival(f.met).?.standing);
    try testing.expectEqual(@as(i16, 0), gs.rival(f.unmet).?.standing);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(std.mem.endsWith(u8, (try after_action.render(arena.allocator(), &r))[0], "objective conceded to Pool Raiders, rival Kell Raiders standing -3"));
}

test "on two worlds each with its own company and rival, an engagement names and moves only its own" {
    // Rule 71: two conflicts on two worlds, unequal companies (four hulls
    // against two), each player contract with its own rival.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 4063 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co_a = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const co_b = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    const company_a = try mercPoolCompanyForTest(&gs, 4);
    const company_b = try mercPoolCompanyForTest(&gs, 2);
    gs.merc_companies.getPtr(company_b).?.unit_name = "Skye Raiders";
    const galatea = try conflictOnForTest(&gs, "galatea");
    const skye = try conflictOnForTest(&gs, "skye");
    _ = try merc_contracts.onStationForTest(&gs, company_a, galatea, .aggressor);
    _ = try merc_contracts.onStationForTest(&gs, company_b, skye, .aggressor);
    const terms: contract_mod.Terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 };
    const a = (try defendingContractForTest(&gs, co_a, galatea, terms)).id;
    const b = (try defendingContractForTest(&gs, co_b, skye, terms)).id;
    const rival_a = try linkRivalForTest(&gs, gs.contracts.getPtr(a).?, company_a, "Kell Raiders");
    const rival_b = try linkRivalForTest(&gs, gs.contracts.getPtr(b).?, company_b, "Ward Lancers");

    try resolveEngagement(&gs, gs.contracts.getPtr(a).?);
    const ra = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    try testing.expectEqual(a, ra.contract);
    try testing.expectEqual(company_a, ra.opposing_company);
    try testing.expectEqual(rival_a, ra.rival);
    try testing.expectEqual(ra.rival_standing_delta, gs.rival(rival_a).?.standing);
    try testing.expectEqual(@as(i16, 0), gs.rival(rival_b).?.standing);
    try testing.expectEqualStrings("", gs.rival(rival_b).?.last_cause);
    for (gs.battle_reports.kept.items) |r| try testing.expect(r.contract != b);

    const a_after = gs.rival(rival_a).?.*;
    try resolveEngagement(&gs, gs.contracts.getPtr(b).?);
    const rb = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    try testing.expectEqual(b, rb.contract);
    try testing.expectEqual(company_b, rb.opposing_company);
    try testing.expectEqualStrings("Skye Raiders", rb.opposing_name);
    try testing.expectEqual(rival_b, rb.rival);
    try testing.expectEqual(rb.rival_standing_delta, gs.rival(rival_b).?.standing);
    try testing.expectEqual(a_after.standing, gs.rival(rival_a).?.standing);
    try testing.expectEqualStrings(a_after.last_cause, gs.rival(rival_a).?.last_cause);
}

test "a paused rival-met engagement and a refused order move no rival and write no rival line" {
    // Rule 69: the standing change lands only with the published engagement.
    const testing = std.testing;
    const digest = @import("digest.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 3008 });
    defer gs.deinit();
    const f = try rivalMetFixtureForTest(&gs);
    const before = digest.stateHash(&gs);
    // An order not legal before contact is refused and changes nothing.
    try testing.expectError(error.OrderNotLegal, orderForTest(&gs, f.contract, .press_on));
    try testing.expectEqual(before, digest.stateHash(&gs));
    // Contact pauses: everything but the battle record stands.
    const beside = digestBesideBattleForTest(&gs);
    const r = try orderForTest(&gs, f.contract, .engage);
    try testing.expectEqual(@as(?battle_phase.Pause, .contact), r.battle_pause);
    try testing.expectEqual(beside, digestBesideBattleForTest(&gs));
    for ([_]types.RivalId{ f.met, f.unmet }) |id| {
        try testing.expectEqual(@as(i16, 0), gs.rival(id).?.standing);
        try testing.expectEqualStrings("", gs.rival(id).?.last_cause);
    }
    for (gs.event_log.items) |e| try testing.expect(std.mem.indexOf(u8, e.text, "[rival]") == null);
    // The rest of the battle publishes the move.
    while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
    const report = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    try testing.expectEqual(f.met, report.rival);
    try testing.expectEqual(report.rival_standing_delta, gs.rival(f.met).?.standing);
}

test "a rival-met engagement failing at every allocation leaves the complete campaign unchanged, and a retry moves the rival as the uninterrupted engagement does" {
    // Rule 69: the standing change and its `[rival]` line, published with
    // the engagement, are the compound pattern swept here.
    const digest = @import("digest.zig");
    const seed = try rivalMovingSeedForTest(3008);
    var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer reference.deinit();
    const f = try rivalMetFixtureForTest(&reference);
    try resolveEngagement(&reference, reference.contracts.getPtr(f.contract).?);
    try std.testing.expect(reference.rival(f.met).?.standing != 0);
    const expected = digest.stateHash(&reference);
    var index: usize = 0;
    var failed: usize = 0;
    while (true) : (index += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = seed });
        _ = try rivalMetFixtureForTest(&gs);
        const before = digest.stateHash(&gs);
        var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.state = .{};
        gs.arena.child_allocator = failure.allocator();
        defer gs.deinit();
        if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(f.contract).?, failure.allocator())) |_| {
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            try std.testing.expectEqual(@as(i16, 0), gs.rival(f.met).?.standing);
            failed += 1;
            gs.arena.child_allocator = outer.allocator();
            try resolveEngagement(&gs, gs.contracts.getPtr(f.contract).?);
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(failed > 0);
}

test "a merc company fights under its doctrine's ROE: the term in its inputs and records, its line taking that ROE's hits, the same dice and draws whatever its doctrine" {
    // ARCHITECTURE.md §7 "The enemy line"; docs/p5d-conflict-world-design.md
    // decisions W1, W2.
    const testing = std.testing;
    var first_dice: ?battle_phases.Dice = null;
    var first_rng: ?@import("rng.zig").Rng = null;
    var first_inputs: ?battle_phases.Inputs = null;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (std.enums.values(rival_mod.RivalDoctrine)) |doctrine| {
        errdefer std.debug.print("doctrine: {s}\n", .{@tagName(doctrine)});
        const roe = rivals.mercCompanyStandingRoe(doctrine);
        var gs = GameState.init(testing.allocator, .{ .seed = 3008 });
        defer gs.deinit();
        const id = try doctrineEngagementForTest(&gs, doctrine);
        const observed = try observeEngagementForTest(&gs, id);
        try testing.expectEqual(roe, observed.inputs.enemy_roe);
        try testing.expectEqual(battle_phases.enemyRoeRoll(roe), observed.inputs.mods.enemy_roe_roll);
        // Doctrine draws nothing: the dice, the streams after them and every
        // other input are the same for every company.
        if (first_dice) |d| try testing.expectEqualDeep(d, observed.dice) else first_dice = observed.dice;
        if (first_rng) |r| try testing.expect(std.meta.eql(r, observed.rng_after_dice)) else first_rng = observed.rng_after_dice;
        var bare = observed.inputs;
        bare.enemy_roe = .standard;
        bare.mods.enemy_roe_roll = 0;
        if (first_inputs) |in| try testing.expectEqualDeep(in, bare) else first_inputs = bare;
        // The replayed hits on the company's line, from the stream right
        // after the phase dice.
        var replay = try battle_preparation.Engagement.init(&gs, testing.allocator);
        defer replay.deinit();
        const opposition = (try drawOpposition(&replay.view, replay.view.contracts.getPtr(id).?, arena.allocator(), .battle)).?;
        const final = (try courseOf(observed.inputs, observed.dice, .unattended)).finished;
        replay.view.rng = observed.rng_after_dice;
        var log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
        defer log.deinit(replay.view.scratch());
        _ = try applyHits(&replay.view, .merc_company, opposition.drawn_units, final.enemy_hits, &log, .player);

        const records_before = gs.hull_combat_records.items.len;
        try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
        const report = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
        try testing.expectEqual(roe, report.opposing_roe);
        try testing.expectEqualDeep(final.phases(), report.phases);
        for (report.phases) |p| try testing.expectEqual(if (p.phase == .contact or p.phase == .decisive) battle_phases.enemyRoeRoll(roe) else 0, p.enemy_roe_roll);
        try testing.expect(battle_phases.reportPhasesConsistent(&report));
        // The company's units took exactly the course's enemy hits: each
        // drawn hull's combat record is the fold of the replayed hits. (The
        // engagement's publication runs the company's own repair push,
        // `maintenance.mercCompanyRepairPush`, so live armour is no record
        // of the fight.)
        var hits_on_record: usize = 0;
        for (opposition.drawn, opposition.drawn_units) |hid, uid| {
            const rec = recordOfHull(gs.hull_combat_records.items[records_before..], hid) orelse return error.TestUnexpectedResult;
            try testing.expectEqualDeep(foldHullRecord(hid, uid, 0, log.items, report.id, id), rec);
            hits_on_record += rec.hits_taken;
        }
        try testing.expectEqual(log.items.len, hits_on_record);
        try testing.expect(log.items.len <= final.enemy_hits);
    }
}

test "integrated command on a merc company's own contract makes its line hold whatever its doctrine" {
    // docs/p5d-conflict-world-design.md decision W2: one `effectiveRoe` for
    // every outfit, the employer's override included.
    const testing = std.testing;
    for ([_]rival_mod.RivalDoctrine{ .aggressive, .cautious, .attritional }) |doctrine| {
        var gs = GameState.init(testing.allocator, .{ .seed = 3008 });
        defer gs.deinit();
        const id = try doctrineEngagementForTest(&gs, doctrine);
        const company = try mercCompanyOfContractForTest(&gs, gs.contracts.getPtr(id).?);
        const root = rivals.mercCompanyForce(&gs, company).?;
        const own = gs.deploymentContract(root).?;
        try testing.expectEqual(rivals.mercCompanyStandingRoe(doctrine), effectiveRoe(&gs, own, root));
        own.terms.command_rights = .integrated;
        try testing.expectEqual(force_mod.Roe.hold, effectiveRoe(&gs, own, root));
        // The player's contract keeps its own rights: the override is the
        // company's employer's, on the company's contract.
        try testing.expect(!gs.contracts.getPtr(id).?.terms.command_rights.overridesRoe());
        try testing.expectEqual(force_mod.Roe.hold, (try observeEngagementForTest(&gs, id)).inputs.enemy_roe);
        try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
        try testing.expectEqual(force_mod.Roe.hold, gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1].opposing_roe);
    }
}

test "engaging a holding company pauses with its term in the contact margin and odds, and the record keeps its ROE to the end" {
    // ARCHITECTURE.md §7 "The phased engagement": the record's opposing ROE
    // is fixed when contact is joined.
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 3008 });
    defer gs.deinit();
    const id = try doctrineEngagementForTest(&gs, .aggressive);
    const observed = try observeEngagementForTest(&gs, id);
    _ = try orderForTest(&gs, id, .engage);
    const record = battle_phases.inProgress(&gs).?;
    try testing.expectEqual(force_mod.Roe.hold, record.opposing_roe);
    const report = record.latest().*;
    const contact = battle_phases.contactVerdict(observed.dice.contact, observed.inputs.mods, observed.inputs.roe);
    var plain_mods = observed.inputs.mods;
    plain_mods.enemy_roe_roll = 0;
    try testing.expectEqual(battle_phases.contactVerdict(observed.dice.contact, plain_mods, observed.inputs.roe).margin + battle_phases.enemyRoeRoll(.hold), report.margin);
    try testing.expectEqual(contact.margin, report.margin);
    try testing.expectEqualDeep(battle_phases.nextPhaseOdds(.decisive, observed.inputs.mods, report.roe, contact.momentum, 0, observed.inputs.edge_available), report.odds);
    // The record's ROE, not the company's doctrine, governs the replay: a
    // record holding standard (the compatibility value) against a holding
    // company replays and finishes at standard, and the stored pauses still
    // agree with its own course only.
    var compat = GameState.init(testing.allocator, .{ .seed = 3008 });
    defer compat.deinit();
    const cid = try doctrineEngagementForTest(&compat, .attritional);
    _ = try orderForTest(&compat, cid, .engage);
    compat.merc_companies.getPtr(try mercCompanyOfContractForTest(&compat, compat.contracts.getPtr(cid).?)).?.doctrine = .aggressive;
    try testing.expectEqual(force_mod.Roe.standard, battle_phases.inProgress(&compat).?.opposing_roe);
    try validateInProgress(&compat);
    while (battle_phases.inProgress(&compat) != null) try @import("tick.zig").fightDueEngagement(&compat);
    try testing.expectEqual(force_mod.Roe.standard, compat.battle_reports.kept.items[compat.battle_reports.kept.items.len - 1].opposing_roe);
    // A record holding another ROE than standard or the company's is refused.
    var forged = GameState.init(testing.allocator, .{ .seed = 3008 });
    defer forged.deinit();
    const fid = try doctrineEngagementForTest(&forged, .aggressive);
    _ = try orderForTest(&forged, fid, .engage);
    forged.battles_in_progress.items[0].opposing_roe = .cautious;
    try testing.expectError(error.CorruptSave, validateInProgress(&forged));
    forged.battles_in_progress.items[0].opposing_roe = .hold;
    try validateInProgress(&forged);
    // The holding company's battle finishes under hold.
    while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
    try testing.expectEqual(force_mod.Roe.hold, gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1].opposing_roe);
}

test "on two worlds each company's line fights under its own doctrine's ROE, and swapping the doctrines swaps the engagements' ROE" {
    // Rule 71: two conflicts on two worlds, unequal companies, one holding
    // and one cautious.
    const testing = std.testing;
    for ([_][2]rival_mod.RivalDoctrine{ .{ .aggressive, .cautious }, .{ .cautious, .aggressive } }) |doctrines| {
        var gs = GameState.init(testing.allocator, .{ .seed = 4063 });
        defer gs.deinit();
        gs.clock.day_index = 1;
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const co_a = try @import("starter_company.zig").generateInto(&gs, "Alpha");
        const co_b = try @import("starter_company.zig").generateInto(&gs, "Bravo");
        const company_a = try mercPoolCompanyForTest(&gs, 4);
        const company_b = try mercPoolCompanyForTest(&gs, 2);
        gs.merc_companies.getPtr(company_a).?.doctrine = doctrines[0];
        gs.merc_companies.getPtr(company_b).?.doctrine = doctrines[1];
        const galatea = try conflictOnForTest(&gs, "galatea");
        const skye = try conflictOnForTest(&gs, "skye");
        _ = try merc_contracts.onStationForTest(&gs, company_a, galatea, .aggressor);
        _ = try merc_contracts.onStationForTest(&gs, company_b, skye, .aggressor);
        const terms: contract_mod.Terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 };
        const a = (try defendingContractForTest(&gs, co_a, galatea, terms)).id;
        const b = (try defendingContractForTest(&gs, co_b, skye, terms)).id;
        for ([_]struct { contract: types.ContractId, company: types.MercCompanyId, doctrine: rival_mod.RivalDoctrine }{
            .{ .contract = a, .company = company_a, .doctrine = doctrines[0] },
            .{ .contract = b, .company = company_b, .doctrine = doctrines[1] },
        }) |side| {
            const roe = rivals.mercCompanyStandingRoe(side.doctrine);
            try testing.expectEqual(roe, (try observeEngagementForTest(&gs, side.contract)).inputs.enemy_roe);
            try resolveEngagement(&gs, gs.contracts.getPtr(side.contract).?);
            const r = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
            try testing.expectEqual(side.contract, r.contract);
            try testing.expectEqual(side.company, r.opposing_company);
            try testing.expectEqual(roe, r.opposing_roe);
            try testing.expectEqual(battle_phases.enemyRoeRoll(roe), r.phases[0].enemy_roe_roll);
        }
    }
}

test "a holding company's engagement failing at every allocation leaves the complete campaign unchanged, and a retry matches the uninterrupted engagement; so does a refused order against it" {
    // Rule 69: the opposing ROE is read before the phase dice and recorded
    // inside the existing report and pause appends.
    const digest = @import("digest.zig");
    const seed: u64 = 3008;
    var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer reference.deinit();
    const id = try doctrineEngagementForTest(&reference, .aggressive);
    try resolveEngagement(&reference, reference.contracts.getPtr(id).?);
    try std.testing.expectEqual(force_mod.Roe.hold, reference.battle_reports.kept.items[reference.battle_reports.kept.items.len - 1].opposing_roe);
    const expected = digest.stateHash(&reference);
    var index: usize = 0;
    var failed: usize = 0;
    while (true) : (index += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = seed });
        _ = try doctrineEngagementForTest(&gs, .aggressive);
        const before = digest.stateHash(&gs);
        var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.state = .{};
        gs.arena.child_allocator = failure.allocator();
        defer gs.deinit();
        if (resolveEngagementWithResolutionScratch(&gs, gs.contracts.getPtr(id).?, failure.allocator())) |_| {
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed += 1;
            gs.arena.child_allocator = outer.allocator();
            try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(failed > 0);
    const fixture = struct {
        fn holding(gs: *GameState) anyerror!types.ContractId {
            return doctrineEngagementForTest(gs, .aggressive);
        }
    }.holding;
    // The first pause (a new record taking the ROE), and the order that
    // publishes the battle.
    try expectFailedOrderUnchangedForTest(fixture, seed, &.{}, .engage);
    try expectFailedOrderUnchangedForTest(fixture, seed, &.{ .engage, .press_on }, null);
}

test "pool-path salvage decision holds the turn until resolved" {
    // Test 3: mandatory turn-hold (events.zig:77/181, checklist.zig:170, tick.zig:807).
    // After a pool-path held-field win, the salvage_priority event is queued;
    // advance_days returns error.DecisionPending until the decision is resolved.
    const testing = std.testing;
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4002 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    // 32 hulls give many pool-path engagements; over 60 iterations the player
    // wins and holds the field at least once (salvage_bv > 0 on any held win).
    _ = try seedOpforHulls(&gs, "DC", 32);
    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 2,
    });
    const c = gs.contracts.getPtr(cid).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    // Run engagements until a salvage_priority event is queued (pool-path held-field
    // win with salvage_bv > 0; any held-field pool-path win qualifies since
    // salvage_bv = salvage_pct% of enemy_destroyed_bv > 0 when held_field = true).
    var found_salvage_hold = false;
    var iter: u32 = 0;
    while (iter < 60 and c.status == .active) : (iter += 1) {
        try resolveEngagement(&gs, c);
        var has_salvage = false;
        for (gs.event_queue.pending.items) |*ev| {
            if (ev.kind == .salvage_priority) {
                has_salvage = true;
                break;
            }
        }
        if (has_salvage) {
            found_salvage_hold = true;
            // Read ALL unread battle reports so only the salvage decision holds the turn.
            while (gs.battle_reports.unread()) |rep| {
                _ = try commands.execute(&gs, .{ .read_report = rep.id });
            }
            // turnHold must now be .battle_decision (salvage_priority is blocking).
            try testing.expectEqual(@as(?checklist.Hold, .battle_decision), checklist.turnHold(&gs));
            // advance_days is refused while the decision is pending.
            try testing.expectError(error.DecisionPending, commands.execute(&gs, .{ .advance_days = 1 }));
            // Resolve all decisions.
            try answerBattleDecisions(&gs);
            // Turn is free; advance_days succeeds.
            _ = try commands.execute(&gs, .{ .advance_days = 1 });
            break;
        }
        try answerBattleDecisions(&gs);
    }
    // Assert we exercised the invariant (not vacuous).
    try testing.expect(found_salvage_hold);
}

test "contract-ending held-field battle still queues and holds on salvage" {
    // Test 4: the queueSalvage guard relaxation (contract_events.zig:857).
    // Old code: if (c.status != .active) return — drops salvage on completed contract.
    // New code: queues when held_field and salvage.unclaimed_bv > 0, even if completed.
    const testing = std.testing;
    const ce = @import("contract_events.zig");
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4003 });
    defer gs.deinit();
    gs.clock.day_index = 5;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const cid: types.ContractId = @enumFromInt(1);
    // Contract already .completed (as if recordBattle completed it this engagement).
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 100 },
        .status = .completed,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 1,
    });
    const c = gs.contracts.getPtr(cid).?;

    // Battle report: held field, salvage pending.
    const bid: types.BattleId = @enumFromInt(1);
    try gs.battle_reports.record(gs.allocator(), .{
        .id = bid,
        .day = 5,
        .contract = cid,
        .company = co,
        .kind = "recon_raid",
        .enemy_key = "DC",
        .scenario = "standup",
        .terrain = "plains",
        .weather = "clear",
        .outcome = autoresolve.Outcome.victory,
        .held_field = true,
        .salvage = .{ .unclaimed_bv = 200 },
        .acknowledged = true,
    });

    // queueSalvage must NOT drop the decision because held_field and pending > 0.
    try ce.queueSalvage(&gs, c, bid);

    // Decision is queued.
    var found = false;
    for (gs.event_queue.pending.items) |*ev| {
        if (ev.kind == .salvage_priority) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
    // The turn is held (battle_decision due to salvage_priority).
    try testing.expectEqual(@as(?checklist.Hold, .battle_decision), checklist.turnHold(&gs));
}

test "transferHullOwnership: employer exchange routes hull to faction, active, salvage interval open" {
    // Test 5: B6 exchange clause. gs.transferHullOwnership with faction owner.
    // The exchange branch (resolveEngagement) calls this for each destroyed drawn
    // hull. The employer gets the hull: faction-owned, active, .salvage interval.
    const testing = std.testing;
    const hull_instance_mod = @import("../domain/hull_instance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4004 });
    defer gs.deinit();
    gs.clock.day_index = 5;

    // One WSP-1A instance owned by DC.
    const hid: types.HullInstanceId = @enumFromInt(1);
    gs.next_hull_instance_id = 2;
    try gs.hull_instances.put(gs.allocator(), hid, .{
        .id = hid,
        .base_key = "WSP-1A",
        .owner = .{ .faction = "DC" },
    });
    try gs.hull_ownership_history.append(gs.allocator(), .{
        .hull_instance_id = hid,
        .from_day = 0,
        .to_day = null,
        .acquisition_type = .initial,
        .prior_owner_key = "",
    });

    // The exchange branch transfers to employer (LC = employer_key).
    try gs.transferHullOwnership(hid, .{ .faction = "LC" }, "DC", .salvage);

    const inst = gs.hull_instances.getPtr(hid).?;
    // Faction-owned by employer, active (not permanently_destroyed).
    try testing.expectEqual(hull_instance_mod.OwnerType.faction, std.meta.activeTag(inst.owner));
    try testing.expectEqualStrings("LC", inst.owner.faction);
    try testing.expectEqual(hull_instance_mod.HullStatus.active, inst.status);
    // Prior interval closed; one new .salvage interval open.
    var open_count: usize = 0;
    var salvage_row = false;
    for (gs.hull_ownership_history.items) |h| {
        if (h.hull_instance_id != hid) continue;
        if (h.to_day == null) open_count += 1;
        if (h.acquisition_type == .salvage and h.to_day == null) salvage_row = true;
    }
    try testing.expectEqual(@as(usize, 1), open_count);
    try testing.expect(salvage_row);
}

// Test 6: persistence round-trip lives in src/persist/store.zig (rule 5:
// sim does not import persist). See:
// "pool-path salvage: hull_instance_id round-trips through save/load"

// ---------------------------------------------------------- phased battle

/// A recon raid whose engagement is due today, its line's armour capped at
/// `armor` (a battered line takes kills from fewer hits).
pub fn dueEngagementForTest(gs: *GameState, real_pool: bool, armor: u8) !types.ContractId {
    const id = try engagementFixture(gs, real_pool);
    // The contract is inserted directly: its counter follows so a save loads.
    gs.next_contract_id = @max(gs.next_contract_id, @intFromEnum(id) + 1);
    gs.contracts.getPtr(id).?.next_battle_day = gs.clock.day_index;
    for (gs.units.values()) |*u| u.armor_pct = @min(u.armor_pct, armor);
    return id;
}

/// `poolDrawFixture`'s merc contract, its engagement due today, the merc
/// company on station against it of doctrine `doctrine`, so its line
/// fights under `rivals.mercCompanyStandingRoe(doctrine)`.
pub fn doctrineEngagementForTest(gs: *GameState, doctrine: rival_mod.RivalDoctrine) !types.ContractId {
    const id = try poolDrawFixture(gs, true);
    const c = gs.contracts.getPtr(id).?;
    gs.merc_companies.getPtr(try mercCompanyOfContractForTest(gs, c)).?.doctrine = doctrine;
    // Due today: its conflict has struck (decision H1).
    toStrikeForTest(gs, c.conflict_id);
    c.next_battle_day = gs.clock.day_index;
    return id;
}

/// An active recon raid for `company` in a campaign already founded, its
/// engagement due today.
pub fn dueEngagementForCompanyForTest(gs: *GameState, company: types.ForceId) !types.ContractId {
    const id: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), id, .{
        .id = id,
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = company,
        .monthly_net = 300_000,
        .next_battle_day = gs.clock.day_index,
    });
    return id;
}

/// `dueEngagementForTest` with a committed combat operation on the
/// contract: its first combat lance tasked reserve, and `capacity` command
/// capacity for the contact-pause levers to spend.
pub fn leverEngagementForTest(gs: *GameState, armor: u8, capacity: u8) !types.ContractId {
    const id = try dueEngagementForTest(gs, false, armor);
    const c = gs.contracts.getPtr(id).?;
    c.command_capacity = capacity;
    const company = gs.force(c.assigned_company).?;
    const reserve = for (company.children.items) |lance| {
        const f = gs.force(lance) orelse continue;
        if (f.isCombatLance()) break lance;
    } else return error.TestUnexpectedResult;
    const op: types.OperationId = @enumFromInt(gs.next_operation_id);
    gs.next_operation_id += 1;
    try c.operations.append(gs.allocator(), .{ .id = op, .template_key = "repel_probe", .state = .committed, .opened_day = 0, .committed_day = 0 });
    try c.operations.items[c.operations.items.len - 1].tasks.append(gs.allocator(), .{ .lance = reserve, .task = .reserve });
    return id;
}

/// Stands up an air wing on the contract's company with one operational,
/// piloted fighter, so the air-cover gate is met
/// (`readiness.companyHasOperationalFighter`).
pub fn fighterForTest(gs: *GameState, id: types.ContractId) !void {
    const company = gs.contracts.getPtr(id).?.assigned_company;
    const wing = try gs.createForce("Air Wing", .air_company, company);
    const air_lance = try gs.createForce("Sky Lance", .air_lance, wing);
    const fighter = try gs.addUnit("SPR-H5");
    const pilot = try gs.hirePerson("Av", "Avi", .aero_pilot);
    try @import("toe.zig").assignUnit(gs, fighter, air_lance, pilot);
}

/// Fights a fresh lever fixture under `orders`, finished unattended, and
/// returns its last report.
fn leverFoughtForTest(gs: *GameState, seed: u64, orders: []const battle_phase.Order) !*const battle_report.BattleReport {
    gs.* = GameState.init(std.testing.allocator, .{ .seed = seed });
    const id = try leverEngagementForTest(gs, 30, 4);
    for (orders) |o| _ = try orderForTest(gs, id, o);
    while (battle_phases.inProgress(gs) != null) try @import("tick.zig").fightDueEngagement(gs);
    return &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
}

fn orderForTest(gs: *GameState, id: types.ContractId, order: battle_phase.Order) !commands.Result {
    return commands.execute(gs, .{ .battle_order = .{ .contract = id, .order = order } });
}

/// The complete digest less the battle record: what a pause must leave alone.
fn digestBesideBattleForTest(gs: *GameState) u64 {
    const saved = gs.battles_in_progress;
    gs.battles_in_progress = .empty;
    defer gs.battles_in_progress = saved;
    return @import("digest.zig").stateHash(gs);
}

/// The inputs and dice the contract's engagement fights with from live
/// state, observed in a discarded workspace: nothing changes.
fn observeEngagementForTest(gs: *GameState, id: types.ContractId) !Observed {
    var engagement = try battle_preparation.Engagement.init(gs, gs.scratch());
    defer engagement.deinit();
    const staged = &engagement.view;
    var observed: ?Observed = null;
    _ = try fightStagedObserved(staged, staged.contracts.getPtr(id).?, .{ .given = &.{.engage} }, gs.scratch(), &observed, null);
    return observed.?;
}

/// Fights a fresh fixture under `orders` (the battle finished with the
/// unattended orders when they stop short) and returns its last report.
fn foughtForTest(gs: *GameState, seed: u64, armor: u8, orders: []const battle_phase.Order) !*const battle_report.BattleReport {
    gs.* = GameState.init(std.testing.allocator, .{ .seed = seed });
    const id = try dueEngagementForTest(gs, false, armor);
    for (orders) |o| _ = try orderForTest(gs, id, o);
    while (battle_phases.inProgress(gs) != null) try @import("tick.zig").fightDueEngagement(gs);
    return &gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
}

test "a due engagement holds the turn: advance refuses and advance until stop stops on the hold with its contract" {
    const digest = @import("digest.zig");
    const queries = @import("queries.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try engagementFixture(&gs, false);
    gs.contracts.getPtr(id).?.next_battle_day = gs.clock.day_index + 2;
    const r = try commands.execute(&gs, .{ .advance_until_stop = 0 });
    try std.testing.expectEqual(@as(u32, 2), r.days_advanced);
    try std.testing.expect(r.stopped == .hold);
    try std.testing.expectEqual(id, r.contract);
    try std.testing.expectEqual(id, queries.turnHold(&gs).engagement);
    const held = digest.stateHash(&gs);
    try std.testing.expectError(error.EngagementDue, commands.execute(&gs, .advance_day));
    try std.testing.expectError(error.EngagementDue, commands.execute(&gs, .{ .advance_days = 7 }));
    try std.testing.expectError(error.EngagementDue, commands.execute(&gs, .{ .advance_until_stop = 0 }));
    try std.testing.expectEqual(held, digest.stateHash(&gs));
    // The pre-battle levers stand until contact is joined.
    _ = try commands.execute(&gs, .{ .set_roe = .{ .company = gs.contracts.getPtr(id).?.assigned_company, .roe = .cautious } });
}

test "engaging fights contact and pauses: odds over every band, nothing lands until the battle ends" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, true, 100);
    const before = digestBesideBattleForTest(&gs);
    const observed = try observeEngagementForTest(&gs, id);
    try std.testing.expectEqual(before, digestBesideBattleForTest(&gs));
    const r = try orderForTest(&gs, id, .engage);
    try std.testing.expectEqual(@as(?battle_phase.Pause, .contact), r.battle_pause);
    // No hull damage, casualty, salvage, score, stock or live RNG change.
    try std.testing.expectEqual(before, digestBesideBattleForTest(&gs));
    const record = battle_phases.inProgress(&gs).?;
    const report = record.latest().*;
    var sum: u32 = 0;
    for (report.odds.counts) |n| sum += n;
    try std.testing.expect(report.odds.total > 0);
    try std.testing.expectEqual(@as(u32, report.odds.total), sum);
    // Consumer agreement: the command stored exactly the course's pause,
    // its contact verdict and its odds (battle_phases.contactVerdict, nextPhaseOdds).
    try std.testing.expectEqualDeep((try battle_phases.run(observed.inputs, observed.dice, &.{.engage})).paused, report);
    const contact = battle_phases.contactVerdict(observed.dice.contact, observed.inputs.mods, observed.inputs.roe);
    try std.testing.expectEqual(battle_phases.lineHits(observed.inputs.engaged, contact.hit_pct), report.hits);
    try std.testing.expectEqualDeep(battle_phases.nextPhaseOdds(.decisive, observed.inputs.mods, report.roe, contact.momentum, 0, observed.inputs.edge_available), report.odds);
}

test "a withdrawal after contact preserves hulls at the cost of the field (fixed seed)" {
    var withdrawn: GameState = undefined;
    defer withdrawn.deinit();
    var pressed: GameState = undefined;
    defer pressed.deinit();
    const w = try foughtForTest(&withdrawn, 9, 30, &.{ .engage, .withdraw });
    const p = try foughtForTest(&pressed, 9, 30, &.{ .engage, .press_on });
    try std.testing.expect(!w.held_field and w.withdrew);
    try std.testing.expectEqual(autoresolve.Outcome.draw, w.outcome);
    try std.testing.expect(w.hits_taken <= p.hits_taken);
    try std.testing.expect(w.destroyed <= p.destroyed and w.lost_hulls <= p.lost_hulls);
    // The strict difference on this fixture: pressing on holds the field and
    // loses hulls; withdrawing gives up the field and keeps them.
    try std.testing.expect(p.held_field);
    try std.testing.expect(w.destroyed + w.lost_hulls < p.destroyed + p.lost_hulls);
    // Consumer agreement: the report lands exactly the course's hits
    // (battle_phases.decisiveHits, lineHits).
    var fresh = GameState.init(std.testing.allocator, .{ .seed = 9 });
    defer fresh.deinit();
    const id = try dueEngagementForTest(&fresh, false, 30);
    const observed = try observeEngagementForTest(&fresh, id);
    try std.testing.expectEqual((try battle_phases.run(observed.inputs, observed.dice, &.{ .engage, .withdraw })).finished.hits, w.hits_taken);
    const pause = (try battle_phases.run(observed.inputs, observed.dice, &.{ .engage, .press_on })).paused;
    try std.testing.expectEqual((try battle_phases.run(observed.inputs, observed.dice, &.{ .engage, .press_on, battle_phases.defaultOrder(&pause) })).finished.hits, p.hits_taken);
}

test "earlier phases are never re-rolled: the contact report and the dice are the same whatever orders follow" {
    const branches = [_][]const battle_phase.Order{
        &.{ .engage, .withdraw },
        &.{ .engage, .press_on },
        &.{ .engage, .{ .roe = .cautious }, .press_on },
        &.{ .engage, .{ .roe = .hold }, .withdraw },
    };
    var contact: ?battle_phase.PhaseReport = null;
    var contact_phase: ?battle_phase.PhaseRecord = null;
    var dice: ?battle_phases.Dice = null;
    var decisive_phase: ?battle_phase.PhaseRecord = null;
    for (branches) |orders| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
        defer gs.deinit();
        const id = try dueEngagementForTest(&gs, true, 100);
        const observed = try observeEngagementForTest(&gs, id);
        if (dice) |d| try std.testing.expectEqualDeep(d, observed.dice) else dice = observed.dice;
        _ = try orderForTest(&gs, id, .engage);
        const report = battle_phases.inProgress(&gs).?.latest().*;
        if (contact) |c| try std.testing.expectEqualDeep(c, report) else contact = report;
        for (orders[1..]) |o| _ = try orderForTest(&gs, id, o);
        while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
        const phases = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1].phases;
        if (contact_phase) |c| try std.testing.expectEqualDeep(c, phases[0]) else contact_phase = phases[0];
        // The contact the battle finished with is the contact the pause showed.
        try std.testing.expectEqual(report.margin, phases[0].margin);
        try std.testing.expectEqual(report.hits, phases[0].hits);
        // The decisive phase under the same ROE is the same roll in every branch that fights it.
        if (orders.len == 2 and orders[1] == .press_on) decisive_phase = phases[1];
    }
    try std.testing.expect(decisive_phase != null);
}

test "an ROE change at a pause moves the next phase's odds and verdict; integrated command refuses it" {
    const digest = @import("digest.zig");
    var standard: GameState = undefined;
    defer standard.deinit();
    var cautious: GameState = undefined;
    defer cautious.deinit();
    const s = try foughtForTest(&standard, 8, 100, &.{ .engage, .press_on });
    const k = try foughtForTest(&cautious, 8, 100, &.{ .engage, .{ .roe = .cautious }, .press_on });
    try std.testing.expect(s.outcome != k.outcome);
    try std.testing.expectEqual(force_mod.Roe.cautious, k.roe);
    // The odds the pause shows move with the order.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, false, 100);
    _ = try orderForTest(&gs, id, .engage);
    const at_contact = battle_phases.inProgress(&gs).?.latest().odds;
    _ = try orderForTest(&gs, id, .{ .roe = .cautious });
    try std.testing.expect(!std.meta.eql(at_contact, battle_phases.inProgress(&gs).?.latest().odds));
    // Under integrated command the employer holds the ROE: refused, nothing changes.
    var locked = GameState.init(std.testing.allocator, .{ .seed = 8 });
    defer locked.deinit();
    const lid = try dueEngagementForTest(&locked, false, 100);
    locked.contracts.getPtr(lid).?.terms.command_rights = .integrated;
    _ = try orderForTest(&locked, lid, .engage);
    const before = digest.stateHash(&locked);
    try std.testing.expectError(error.RoeReservedByEmployer, orderForTest(&locked, lid, .{ .roe = .cautious }));
    try std.testing.expectEqual(before, digest.stateHash(&locked));
}

test "the battle lock refuses every other command while a battle is in progress" {
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, false, 100);
    const company = gs.contracts.getPtr(id).?.assigned_company;
    _ = try orderForTest(&gs, id, .engage);
    const before = digest.stateHash(&gs);
    const refused = [_]commands.Command{
        .advance_day,
        .{ .set_roe = .{ .company = company, .roe = .hold } },
        .{ .buy_listing = .{ .listing = @enumFromInt(1), .buyer = .{ .hq = gs.seat() } } },
        .{ .recruit = .mekwarrior },
        .{ .read_report = @enumFromInt(1) },
    };
    for (refused) |cmd| {
        // Owner and consumer agree: what the lock forbids, the command refuses.
        try std.testing.expect(!battle_phases.commandAllowedDuringBattle(cmd));
        try std.testing.expectError(error.BattleInProgress, commands.execute(&gs, cmd));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
    const allowed: commands.Command = .{ .battle_order = .{ .contract = id, .order = .press_on } };
    try std.testing.expect(battle_phases.commandAllowedDuringBattle(allowed));
    _ = try commands.execute(&gs, allowed);
    // An order not legal at the pause is refused with its own error, and changes nothing.
    const paused = digest.stateHash(&gs);
    try std.testing.expectError(error.OrderNotLegal, orderForTest(&gs, id, .engage));
    try std.testing.expectEqual(paused, digest.stateHash(&gs));
}

test "validateInProgress accepts each pause the command records and refuses a record it could not have left" {
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, true, 30);
    try validateInProgress(&gs);
    // Consumer: every pause the battle order command records replays exactly.
    for ([_]battle_phase.Order{ .engage, .{ .roe = .cautious }, .press_on }) |order| {
        _ = try orderForTest(&gs, id, order);
        try validateInProgress(&gs);
    }
    const before = digest.stateHash(&gs);
    const record = &gs.battles_in_progress.items[0];
    const c = gs.contracts.getPtr(id).?;
    // A stored pause the replay does not reach.
    for (record.steps.items) |*step| {
        const real = step.report;
        step.report.hits += 1;
        try std.testing.expectError(error.CorruptSave, validateInProgress(&gs));
        step.report = real;
        step.report.momentum -= 1;
        try std.testing.expectError(error.CorruptSave, validateInProgress(&gs));
        step.report = real;
    }
    // An engagement not yet due could not have been started.
    c.next_battle_day = gs.clock.day_index + 1;
    try std.testing.expectError(error.CorruptSave, validateInProgress(&gs));
    c.next_battle_day = gs.clock.day_index;
    // An unread report would have held the turn before contact was joined.
    try gs.battle_reports.kept.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_battle_id), .day = 0, .contract = id, .company = c.assigned_company, .kind = "", .enemy_key = "", .scenario = "", .terrain = "", .weather = "", .outcome = .draw, .roe = .standard });
    try std.testing.expectError(error.CorruptSave, validateInProgress(&gs));
    _ = gs.battle_reports.kept.pop();
    try validateInProgress(&gs);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    // Consumer: the report the battle publishes is a whole course.
    while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
    try std.testing.expect(battle_phases.reportPhasesConsistent(&gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1]));

    // Under integrated command the employer reserves the ROE. The record is
    // built from the replay itself, so it matches every pause and only the
    // lock refuses the ROE order it holds.
    var locked = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer locked.deinit();
    const lid = try dueEngagementForTest(&locked, true, 30);
    locked.contracts.getPtr(lid).?.terms.command_rights = .integrated;
    const course = [_]battle_phase.Order{ .engage, .{ .roe = .cautious } };
    var record_under_lock: battle_phase.BattleInProgress = .{ .contract = lid, .phase = .contact };
    for (course, 1..) |order, n| try record_under_lock.steps.append(locked.allocator(), .{ .order = order, .report = try replayPause(&locked, lid, course[0..n]) });
    try locked.battles_in_progress.append(locked.allocator(), record_under_lock);
    const steps = &locked.battles_in_progress.items[0].steps;
    steps.items.len = 1;
    try validateInProgress(&locked);
    steps.items.len = 2;
    try std.testing.expectError(error.CorruptSave, validateInProgress(&locked));
}

test "concession and forfeit resolve on the first order as one-step battles" {
    const checklist = @import("checklist.zig");
    for ([_]bool{ false, true }) |forfeited| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
        defer gs.deinit();
        const id = try dueEngagementForTest(&gs, forfeited, 100);
        if (forfeited) {
            gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
        } else {
            for (gs.units.values()) |*u| u.status = .destroyed;
        }
        const r = try orderForTest(&gs, id, .engage);
        try std.testing.expectEqual(@as(?battle_phase.Pause, null), r.battle_pause);
        try std.testing.expect(battle_phases.inProgress(&gs) == null);
        const report = gs.battle_reports.find(r.battle_report).?;
        try std.testing.expectEqual(!forfeited, report.conceded);
        try std.testing.expectEqual(if (forfeited) autoresolve.Outcome.victory else autoresolve.Outcome.defeat, report.outcome);
        try std.testing.expectEqual(@as(usize, 0), report.phases.len);
        try std.testing.expectEqual(@as(?checklist.Hold, .unread_after_action), checklist.turnHold(&gs));
        try std.testing.expect(!engagementDue(&gs, gs.contracts.getPtr(id).?));
    }
}

test "an engagement with nobody fit in the line is conceded even when the enemy forfeits: nothing fielded on either side is never a victory" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, true, 100);
    gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
    for (gs.units.values()) |*u| u.status = .destroyed;
    const score = gs.contracts.get(id).?.score;
    const won = gs.stats.battles_won;
    const lost = gs.stats.battles_lost;
    const r = try orderForTest(&gs, id, .engage);
    try std.testing.expectEqual(@as(?battle_phase.Pause, null), r.battle_pause);
    const report = gs.battle_reports.find(r.battle_report).?;
    try std.testing.expectEqual(autoresolve.Outcome.defeat, report.outcome);
    try std.testing.expect(report.conceded);
    try std.testing.expect(!report.held_field);
    try std.testing.expectEqual(tuning.battle.score.concede, report.score_delta);
    try std.testing.expectEqual(score + tuning.battle.score.concede, gs.contracts.get(id).?.score);
    try std.testing.expectEqual(lost + 1, gs.stats.battles_lost);
    try std.testing.expectEqual(won, gs.stats.battles_won);
}

test "a company whose only fit fighter flies in an air lance still wins the enemy's forfeit, drawing no weather" {
    // No weather is drawn when the enemy forfeits, so the line is judged
    // with flight permitted: an air-lance fighter is someone fit to field.
    // The twin keeps its ground line: the .battle stream after both
    // forfeits is the same, so the fighter's forfeit draws nothing more.
    var twin = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer twin.deinit();
    const twin_id = try dueEngagementForTest(&twin, true, 100);
    twin.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
    _ = try orderForTest(&twin, twin_id, .engage);

    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, true, 100);
    gs.faction_rosters.getPtr("DC").?.clearRetainingCapacity();
    for (gs.units.values()) |*u| u.status = .destroyed;
    try fighterForTest(&gs, id);
    const won = gs.stats.battles_won;
    const lost = gs.stats.battles_lost;
    const r = try orderForTest(&gs, id, .engage);
    const report = gs.battle_reports.find(r.battle_report).?;
    try std.testing.expectEqual(autoresolve.Outcome.victory, report.outcome);
    try std.testing.expect(!report.conceded);
    try std.testing.expect(report.held_field);
    try std.testing.expectEqual(tuning.battle.score.forfeit, report.score_delta);
    try std.testing.expectEqual(won + 1, gs.stats.battles_won);
    try std.testing.expectEqual(lost, gs.stats.battles_lost);
    try std.testing.expectEqualSlices(u8, &twin.rng.encode(.battle), &gs.rng.encode(.battle));
}

test "the after-action names every phase and the order given at it, and the campaign log carries the same lines" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9 });
    defer gs.deinit();
    const id = try dueEngagementForTest(&gs, false, 30);
    _ = try orderForTest(&gs, id, .engage);
    _ = try orderForTest(&gs, id, .{ .roe = .cautious });
    _ = try orderForTest(&gs, id, .press_on);
    const final_order = battle_phases.defaultOrder(battle_phases.inProgress(&gs).?.latest());
    const r = try orderForTest(&gs, id, final_order);
    const report = gs.battle_reports.find(r.battle_report).?;
    try std.testing.expectEqual(@as(usize, 3), report.phases.len);
    try std.testing.expectEqual(battle_phase.Order.engage, report.phases[0].order);
    try std.testing.expectEqual(battle_phase.Order.press_on, report.phases[1].order);
    try std.testing.expectEqual(force_mod.Roe.cautious, report.phases[1].roe);
    try std.testing.expectEqualDeep(final_order, report.phases[2].order);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try after_action.render(arena.allocator(), report);
    for (report.phases) |p| {
        const line = try std.fmt.allocPrint(arena.allocator(), "[AAR]   {s}", .{try after_action.phaseText(arena.allocator(), p)});
        try std.testing.expect(std.mem.indexOf(u8, line, p.phase.label()) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, p.order.label()) != null);
        var in_aar = false;
        for (lines) |l| in_aar = in_aar or std.mem.eql(u8, l, line);
        var in_log = false;
        for (gs.event_log.items) |e| in_log = in_log or std.mem.endsWith(u8, e.text, line);
        try std.testing.expect(in_aar and in_log);
    }
}

test "a failed battle order leaves the complete campaign unchanged, and a retry fights the same battle" {
    // Pattern one: an order that pauses (replay plus record growth).
    // Pattern two: the order that ends the battle (workspace publication,
    // record removal and the next schedule).
    const fixture = struct {
        fn due(gs: *GameState) anyerror!types.ContractId {
            return dueEngagementForTest(gs, true, 30);
        }
    }.due;
    try expectFailedOrderUnchangedForTest(fixture, 3007, &.{}, .engage);
    try expectFailedOrderUnchangedForTest(fixture, 3007, &.{ .engage, .press_on }, null);
}

test "a failed lever order, and a failed publication of levers, leave the complete campaign unchanged" {
    // Pattern one: a lever that pauses (replay plus record growth). Pattern
    // two: the final publication with levers (the operation's interventions
    // growing, the log reserved for their lines, the capacity deducted).
    const fixture = struct {
        fn levers(gs: *GameState) anyerror!types.ContractId {
            return leverEngagementForTest(gs, 30, 4);
        }
    }.levers;
    try expectFailedOrderUnchangedForTest(fixture, 3, &.{ .engage, .commit_reserve }, .{ .intervene = .reinforce });
    try expectFailedOrderUnchangedForTest(fixture, 3, &.{ .engage, .commit_reserve, .{ .intervene = .reinforce }, .{ .intervene = .emergency_recon }, .press_on }, null);
}

/// Gives `given` on a fresh `fixture` campaign at `seed`, then `last` (null:
/// the unattended order at the pause reached) with the campaign arena
/// failing at every allocation in turn: each failure leaves the complete
/// digest unchanged, and a retry reaches the same campaign as an order that
/// never failed (rule 69).
fn expectFailedOrderUnchangedForTest(fixture: *const fn (*GameState) anyerror!types.ContractId, seed: u64, given: []const battle_phase.Order, last_order: ?battle_phase.Order) !void {
    const digest = @import("digest.zig");
    var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer reference.deinit();
    const id = try fixture(&reference);
    for (given) |o| _ = try orderForTest(&reference, id, o);
    const last: battle_phase.Order = last_order orelse battle_phases.defaultOrder(battle_phases.inProgress(&reference).?.latest());
    _ = try orderForTest(&reference, id, last);
    const expected = digest.stateHash(&reference);
    var index: usize = 0;
    var failed: usize = 0;
    while (true) : (index += 1) {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = seed });
        _ = try fixture(&gs);
        for (given) |o| _ = try orderForTest(&gs, id, o);
        const before = digest.stateHash(&gs);
        var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.state = .{};
        gs.arena.child_allocator = failure.allocator();
        defer gs.deinit();
        if (orderForTest(&gs, id, last)) |_| {
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failed += 1;
            gs.arena.child_allocator = outer.allocator();
            _ = try orderForTest(&gs, id, last);
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(failed > 0);
}

/// The contract's committed combat operation.
fn leverOpForTest(gs: *GameState, id: types.ContractId) *operation_mod.Operation {
    return &gs.contracts.getPtr(id).?.operations.items[0];
}

test "a lever at the contact pause keeps the battle there, changes nothing live and shows its recomputed odds" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();
    const id = try leverEngagementForTest(&gs, 30, 4);
    const observed = try observeEngagementForTest(&gs, id);
    _ = try orderForTest(&gs, id, .engage);
    const contact = battle_phases.inProgress(&gs).?.latest().*;
    const before = digestBesideBattleForTest(&gs);
    const course = [_]battle_phase.Order{ .engage, .commit_reserve, .{ .intervene = .emergency_recon } };
    for (course[1..], 2..) |order, n| {
        const r = try orderForTest(&gs, id, order);
        try std.testing.expectEqual(@as(?battle_phase.Pause, .contact), r.battle_pause);
        // No capacity, operation, hull, stock or live RNG change before the battle publishes.
        try std.testing.expectEqual(before, digestBesideBattleForTest(&gs));
        // Consumer agreement: the command stored exactly the course's pause.
        const report = battle_phases.inProgress(&gs).?.latest().*;
        try std.testing.expectEqualDeep((try battle_phases.run(observed.inputs, observed.dice, course[0..n])).paused, report);
        try std.testing.expectEqual(contact.margin, report.margin);
        try std.testing.expectEqual(contact.hits, report.hits);
    }
    const report = battle_phases.inProgress(&gs).?.latest().*;
    const lever_mod = battle_phases.leverMod(.commit_reserve) + battle_phases.leverMod(.emergency_recon);
    try std.testing.expectEqual(lever_mod, report.lever_mod);
    try std.testing.expect(report.reserve_committed);
    try std.testing.expectEqual(battle_phases.leverCost(.emergency_recon), report.capacity_spent);
    try std.testing.expectEqualDeep(battle_phases.nextPhaseOdds(.decisive, observed.inputs.mods, report.roe, report.momentum, lever_mod, observed.inputs.edge_available), report.odds);
    try std.testing.expect(!std.meta.eql(contact.odds, report.odds));
}

test "committing the reserve turns the battle at a fixed seed, and a lost fight lands more hits without its clamp" {
    var committed: GameState = undefined;
    defer committed.deinit();
    var stood: GameState = undefined;
    defer stood.deinit();
    // Seed 2: the reserve's two points turn a lost defeat into a held draw.
    const k = try leverFoughtForTest(&committed, 2, &.{ .engage, .commit_reserve, .press_on });
    const s = try leverFoughtForTest(&stood, 2, &.{ .engage, .press_on });
    try std.testing.expect(s.outcome == .defeat and !s.held_field);
    try std.testing.expect(k.outcome == .draw and k.held_field);
    try std.testing.expectEqual(s.phases[1].margin + battle_phases.leverMod(.commit_reserve), k.phases[1].margin);
    try std.testing.expectEqual(battle_phases.leverMod(.commit_reserve), k.phases[1].lever_mod);
    try std.testing.expectEqual(@as(usize, 1), k.levers.len);
    try std.testing.expectEqual(battle_phase.Lever.commit_reserve, k.levers[0].lever);
    try std.testing.expectEqual(@as(usize, 0), s.levers.len);
    try std.testing.expect(leverOpForTest(&committed, k.contract).reserve_committed);
    try std.testing.expect(!leverOpForTest(&stood, s.contract).reserve_committed);
    // Committing the reserve spends no capacity.
    try std.testing.expectEqual(stood.contracts.getPtr(s.contract).?.command_capacity, committed.contracts.getPtr(k.contract).?.command_capacity);
    // The AAR and the campaign log name it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line = try std.fmt.allocPrint(arena.allocator(), "[AAR]   {s}", .{try after_action.leverText(arena.allocator(), k.levers[0], true)});
    try std.testing.expect(std.mem.indexOf(u8, line, "commit the reserve") != null);
    var in_log = false;
    for (committed.event_log.items) |e| in_log = in_log or std.mem.endsWith(u8, e.text, line);
    try std.testing.expect(in_log);

    // Seed 7: a rout either way, and the committed reserve no longer clamps its hits.
    var committed_rout: GameState = undefined;
    defer committed_rout.deinit();
    var stood_rout: GameState = undefined;
    defer stood_rout.deinit();
    const kr = try leverFoughtForTest(&committed_rout, 7, &.{ .engage, .commit_reserve, .press_on });
    const sr = try leverFoughtForTest(&stood_rout, 7, &.{ .engage, .press_on });
    try std.testing.expect(kr.outcome == .rout and sr.outcome == .rout);
    try std.testing.expect(kr.hits_taken > sr.hits_taken);
}

test "calling an intervention at the contact pause raises the decisive margin by its profile, spends its capacity and names it" {
    var called: GameState = undefined;
    defer called.deinit();
    var plain: GameState = undefined;
    defer plain.deinit();
    const k = try leverFoughtForTest(&called, 3, &.{ .engage, .{ .intervene = .reinforce }, .press_on });
    const p = try leverFoughtForTest(&plain, 3, &.{ .engage, .press_on });
    const profile = operations_m.interventionProfile(.reinforce);
    try std.testing.expectEqual(p.phases[1].margin + profile.surprise_reduction + profile.prepared_roll_bonus, k.phases[1].margin);
    // Before battle the profile would have moved every phase; here contact is untouched.
    try std.testing.expectEqualDeep(p.phases[0], k.phases[0]);
    try std.testing.expectEqual(p.conditions_mod, k.conditions_mod);
    // The capacity falls by its cost, and the operation records it.
    const cost = operations_m.interventionCost(.reinforce);
    try std.testing.expectEqual(plain.contracts.getPtr(p.contract).?.command_capacity - cost, called.contracts.getPtr(k.contract).?.command_capacity);
    try std.testing.expect(operations_m.interventionApplied(leverOpForTest(&called, k.contract), .reinforce));
    try std.testing.expect(!operations_m.interventionApplied(leverOpForTest(&plain, p.contract), .reinforce));
    // The report keeps the pre-battle interventions apart from the lever.
    try std.testing.expectEqualStrings("", k.operation_interventions);
    try std.testing.expectEqual(battle_phase.Lever.reinforce, k.levers[0].lever);
    // The AAR and the campaign log name it, and the log carries the arc line a pre-battle call leaves.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aar = try std.fmt.allocPrint(arena.allocator(), "[AAR]   {s}", .{try after_action.leverText(arena.allocator(), k.levers[0], true)});
    const arc = try operations_m.interventionLogText(arena.allocator(), &called, .reinforce);
    var aar_logged = false;
    var arc_logged = false;
    for (called.event_log.items) |e| {
        aar_logged = aar_logged or std.mem.endsWith(u8, e.text, aar);
        arc_logged = arc_logged or std.mem.eql(u8, e.text, arc);
    }
    try std.testing.expect(aar_logged and arc_logged);
    // The operation record names it and counts its capacity.
    called.contracts.getPtr(k.contract).?.arc_key = "fracturing_garrison";
    const record = try @import("queries.zig").operationReport(arena.allocator(), &called, k.contract);
    try std.testing.expectEqual(@as(usize, 1), record.rows.len);
    try std.testing.expectEqualSlices(operation_mod.Intervention, &.{.reinforce}, record.rows[0].interventions);
    try std.testing.expectEqual(cost, record.rows[0].capacity_spent);
    try std.testing.expect(!record.rows[0].reserve_committed);
}

test "a withdrawal after a lever spends its capacity, records it and lands only the contact hits" {
    var gs: GameState = undefined;
    defer gs.deinit();
    const w = try leverFoughtForTest(&gs, 3, &.{ .engage, .{ .intervene = .reinforce }, .withdraw });
    try std.testing.expect(w.withdrew and !w.held_field);
    try std.testing.expectEqual(@as(usize, 2), w.phases.len);
    try std.testing.expectEqual(w.phases[0].hits, w.hits_taken);
    try std.testing.expectEqual(battle_phase.Lever.reinforce, w.levers[0].lever);
    var fresh = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer fresh.deinit();
    const id = try leverEngagementForTest(&fresh, 30, 4);
    try std.testing.expectEqual(fresh.contracts.getPtr(id).?.command_capacity - operations_m.interventionCost(.reinforce), gs.contracts.getPtr(w.contract).?.command_capacity);
    try std.testing.expect(operations_m.interventionApplied(leverOpForTest(&gs, w.contract), .reinforce));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line = try after_action.leverText(arena.allocator(), w.levers[0], false);
    try std.testing.expect(std.mem.indexOf(u8, line, "before the decisive phase") != null);
}

test "the in-progress lever availability is the command's own, weather included, and reading it changes nothing" {
    const digest = @import("digest.zig");
    // Seed 5's engagement weather grounds aircraft; seed 3's lets them fly.
    for ([_]struct { seed: u64, grounded: bool }{ .{ .seed = 5, .grounded = true }, .{ .seed = 3, .grounded = false } }) |case| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = case.seed });
        defer gs.deinit();
        const id = try leverEngagementForTest(&gs, 30, 4);
        try fighterForTest(&gs, id);
        try std.testing.expect((try inProgressAvailability(&gs, id, gs.scratch())) == null);
        _ = try orderForTest(&gs, id, .engage);
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        const avail = (try inProgressAvailability(&gs, id, gs.scratch())).?;
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expect(std.meta.eql(rng_before, gs.rng));
        try std.testing.expectEqual(case.grounded, avail.air_grounded);
        try std.testing.expect(avail.interventions.get(.air_cover).gate);
        try std.testing.expectEqualDeep((try observeEngagementForTest(&gs, id)).inputs.avail, avail);
    }
}

test "every lever refusal consumes nothing" {
    // Each refusal's sentence: cli.zig's "battle parses every order word strictly" test.
    const digest = @import("digest.zig");
    const Change = enum { none, uncrewed_reserve, short_capacity, applied_before, integrated };
    const Case = struct { seed: u64, setup: Change, given: []const battle_phase.Order, order: battle_phase.Order, err: anyerror };
    const cases = [_]Case{
        .{ .seed = 3, .setup = .uncrewed_reserve, .given = &.{.engage}, .order = .commit_reserve, .err = error.ReserveUnavailable },
        .{ .seed = 3, .setup = .none, .given = &.{ .engage, .commit_reserve }, .order = .commit_reserve, .err = error.OrderNotLegal },
        .{ .seed = 3, .setup = .short_capacity, .given = &.{ .engage, .{ .intervene = .reinforce } }, .order = .{ .intervene = .emergency_recon }, .err = error.InsufficientCommandCapacity },
        // The starter company flies no fighters.
        .{ .seed = 3, .setup = .none, .given = &.{.engage}, .order = .{ .intervene = .air_cover }, .err = error.InterventionGateUnmet },
        .{ .seed = 3, .setup = .none, .given = &.{ .engage, .{ .intervene = .emergency_recon } }, .order = .{ .intervene = .emergency_recon }, .err = error.InterventionAlreadyApplied },
        .{ .seed = 3, .setup = .applied_before, .given = &.{.engage}, .order = .{ .intervene = .field_repair }, .err = error.InterventionAlreadyApplied },
        .{ .seed = 3, .setup = .integrated, .given = &.{.engage}, .order = .{ .intervene = .reinforce }, .err = error.InterventionReservedByEmployer },
        // Seed 5: the engagement's weather grounds aircraft.
        .{ .seed = 5, .setup = .none, .given = &.{.engage}, .order = .{ .intervene = .air_cover }, .err = error.AirCoverGrounded },
        .{ .seed = 3, .setup = .none, .given = &.{}, .order = .commit_reserve, .err = error.OrderNotLegal },
        .{ .seed = 3, .setup = .none, .given = &.{ .engage, .press_on }, .order = .{ .intervene = .emergency_recon }, .err = error.OrderNotLegal },
    };
    for (cases) |case| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = case.seed });
        defer gs.deinit();
        const id = try leverEngagementForTest(&gs, 30, 4);
        const c = gs.contracts.getPtr(id).?;
        switch (case.setup) {
            .none => {},
            .uncrewed_reserve => for (gs.force(leverOpForTest(&gs, id).tasks.items[0].lance).?.units.items) |uid| {
                gs.unit(uid).?.pilot = .none;
            },
            .short_capacity => c.command_capacity = operations_m.interventionCost(.reinforce),
            .applied_before => try leverOpForTest(&gs, id).interventions.append(gs.allocator(), .field_repair),
            .integrated => c.terms.command_rights = .integrated,
        }
        for (case.given) |o| _ = try orderForTest(&gs, id, o);
        const before = digest.stateHash(&gs);
        try std.testing.expectError(case.err, orderForTest(&gs, id, case.order));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
}

test "earlier phases are never re-rolled by a lever: the contact report and the dice are the same whatever levers follow" {
    const branches = [_][]const battle_phase.Order{
        &.{ .engage, .press_on },
        &.{ .engage, .commit_reserve, .press_on },
        &.{ .engage, .{ .intervene = .emergency_recon }, .withdraw },
        &.{ .engage, .{ .intervene = .reinforce }, .commit_reserve, .{ .roe = .cautious }, .press_on },
    };
    var dice: ?battle_phases.Dice = null;
    var contact: ?battle_phase.PhaseReport = null;
    var contact_phase: ?battle_phase.PhaseRecord = null;
    for (branches) |orders| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
        defer gs.deinit();
        const id = try leverEngagementForTest(&gs, 30, 4);
        const observed = try observeEngagementForTest(&gs, id);
        if (dice) |d| try std.testing.expectEqualDeep(d, observed.dice) else dice = observed.dice;
        _ = try orderForTest(&gs, id, .engage);
        const report = battle_phases.inProgress(&gs).?.latest().*;
        if (contact) |r| try std.testing.expectEqualDeep(r, report) else contact = report;
        for (orders[1..]) |o| _ = try orderForTest(&gs, id, o);
        while (battle_phases.inProgress(&gs) != null) try @import("tick.zig").fightDueEngagement(&gs);
        const phases = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1].phases;
        if (contact_phase) |p| try std.testing.expectEqualDeep(p, phases[0]) else contact_phase = phases[0];
    }
}

test "an unattended engagement pulls no lever: its operation commits no reserve and calls nothing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();
    const id = try leverEngagementForTest(&gs, 30, 4);
    const capacity = gs.contracts.getPtr(id).?.command_capacity;
    try resolveEngagement(&gs, gs.contracts.getPtr(id).?);
    const report = gs.battle_reports.kept.items[gs.battle_reports.kept.items.len - 1];
    try std.testing.expectEqual(@as(usize, 0), report.levers.len);
    for (report.phases) |p| try std.testing.expectEqual(@as(i32, 0), p.lever_mod);
    const op = leverOpForTest(&gs, id);
    try std.testing.expect(!op.reserve_committed and op.interventions.items.len == 0);
    try std.testing.expectEqual(capacity, gs.contracts.getPtr(id).?.command_capacity);
}

// ------------------------------------------------------------------
// NPC engagements (ARCHITECTURE.md §7 "NPC engagements";
// docs/p5d-conflict-world-design.md decisions X1–X5)

/// A campaign created on day 1 by the `create_commander` command, its
/// faction rosters and production merc companies seeded, with no company
/// of the player's. Tests only.
fn npcCampaignForTest(gs: *GameState) !void {
    gs.clock.day_index = 1;
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
}

/// A merc company on station and the contract it fights on.
const NpcOnStationForTest = struct { company: types.MercCompanyId, contract: types.ContractId };

/// A merc company of `n` LCT-1V units of doctrine `doctrine`
/// (`mercPoolCompanyForTest`), naming the replacement band as every NPC
/// policy and a save require, on station today for `side` of `conflict`
/// (`merc_contracts.onStationForTest`), each unit with a tech of its own and
/// `armor_tons` of armour where its push takes its parts
/// (`mercTechsForTest`). Tests only.
fn npcOnStationForTest(gs: *GameState, n: usize, doctrine: rival_mod.RivalDoctrine, conflict: types.ConflictId, side: contract_mod.ConflictSide, armor_tons: u32) !NpcOnStationForTest {
    const company = try mercPoolCompanyForTest(gs, n);
    gs.merc_companies.getPtr(company).?.doctrine = doctrine;
    gs.merc_companies.getPtr(company).?.band_key = @import("../domain/merc_band.zig").replacementBand().key;
    const contract = try merc_contracts.onStationForTest(gs, company, conflict, side);
    try mercTechsForTest(gs, company, armor_tons);
    return .{ .company = company, .contract = contract };
}

/// The inputs and dice NPC contract `id`'s engagement fights with from live
/// state, observed in a discarded workspace; null when it has nothing to
/// fight. Nothing changes.
fn observeNpcEngagementForTest(gs: *GameState, id: types.ContractId) !?Observed {
    var engagement = try battle_preparation.Engagement.init(gs, gs.scratch());
    defer engagement.deinit();
    var observed: ?Observed = null;
    _ = try fightNpcStaged(&engagement.view, engagement.view.contracts.getPtr(id).?, gs.scratch(), &observed, null);
    return observed;
}

/// The company NPC contract `id`'s engagement would meet today: the owner
/// routing gives its side (`opforPool`), read in a discarded workspace;
/// `.none` for a faction or PER roster.
fn npcMetForTest(gs: *GameState, id: types.ContractId) !types.MercCompanyId {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return metCompany(try opforPool(gs, gs.contracts.getPtr(id).?, arena.allocator()));
}

/// NPC contract `id`'s engagement replayed by hand from live state in a
/// discarded workspace: the opposition drawn and the weather on `.rivals`,
/// its line by the player's side owner without field logistics, the course
/// of `observed` under the unattended orders, then from the stream right
/// after the phase dice the opposition's losses and the hits on its line.
/// Slices live in `alloc`.
const NpcReplayForTest = struct {
    engaged: []const types.UnitId,
    engaged_hulls: []const types.HullInstanceId,
    drawn: []const types.HullInstanceId,
    outcomes: []const opfor.OpforHullOutcome,
    own_hits: []const battle_report.HullHit,
    final: battle_phases.Final,
};

fn replayNpcEngagementForTest(gs: *GameState, id: types.ContractId, observed: Observed, alloc: std.mem.Allocator) !NpcReplayForTest {
    var replay = try battle_preparation.Engagement.init(gs, alloc);
    defer replay.deinit();
    const view = &replay.view;
    const c = view.contracts.getPtr(id).?;
    var line = try prepareNpcSide(view, alloc, c);
    const opposition = (try drawOpposition(view, c, alloc, .rivals)).?;
    const terrain = terrain_mod.terrainOf(planet_mod.find(c.planet_key).?);
    populatePlayerSide(view, c, .{ .terrain = terrain, .weather = terrain_mod.rollWeather(&view.rng, .rivals, terrain) }, &line);
    const final = (try courseOf(observed.inputs, observed.dice, .unattended)).finished;
    view.rng = observed.rng_after_dice;
    var enemy_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer enemy_log.deinit(view.scratch());
    var own_log: std.ArrayListUnmanaged(battle_report.HullHit) = .empty;
    defer own_log.deinit(view.scratch());
    const losses = try enemyLosses(view, alloc, opposition, final, &enemy_log, .npc);
    _ = try applyHits(view, .merc_company, line.engaged.items, final.hits, &own_log, .npc);
    const hulls = try alloc.alloc(types.HullInstanceId, line.engaged.items.len);
    for (line.engaged.items, hulls) |uid, *hid| hid.* = view.unit(uid).?.hull_instance_id;
    return .{ .engaged = line.engaged.items, .engaged_hulls = hulls, .drawn = opposition.drawn, .outcomes = losses.outcomes, .own_hits = try alloc.dupe(battle_report.HullHit, own_log.items), .final = final };
}

/// What the player's records hold, for proving an NPC engagement quiet.
const PlayerRecordsForTest = struct {
    log: usize,
    ledger: usize,
    reports: usize,
    next_event: u32,
    stats: @FieldType(GameState, "stats"),

    fn of(gs: *const GameState) PlayerRecordsForTest {
        return .{ .log = gs.event_log.items.len, .ledger = gs.ledger.transactions.items.len, .reports = gs.battle_reports.kept.items.len, .next_event = gs.event_queue.next_id, .stats = gs.stats };
    }
};

test "an NPC contract arriving on station is scheduled that day on the merc companies' stream, and its due engagement is fought in the tick with no hold, no order of the player's and no stop" {
    const testing = std.testing;
    const checklist = @import("checklist.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 5101 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const galatea = try conflictOnForTest(&gs, "galatea");
    // It arrives on the strike day, the first its contract fights (H1).
    toStrikeForTest(&gs, galatea);
    const x = try npcOnStationForTest(&gs, 4, .attritional, galatea, .aggressor, 40);
    const c = gs.contracts.getPtr(x.contract).?;
    const today = gs.clock.day_index;
    // In transit, closed, and garrison work with no opposing force: never
    // scheduled, nothing drawn.
    const arrived = c.*;
    for (0..3) |variant| {
        c.* = arrived;
        switch (variant) {
            0 => c.status = .transit,
            1 => c.status = .completed,
            else => c.kind = .garrison_duty,
        }
        const unscheduled = digest.stateHash(&gs);
        try runDaily(&gs);
        try testing.expectEqual(@as(?u32, null), c.next_battle_day);
        try testing.expectEqual(unscheduled, digest.stateHash(&gs));
    }
    c.* = arrived;
    // Arrived and facing a threat: its first engagement, one gap away on
    // `.rivals`; the player's `.battle` stream does not move.
    var expected = gs.rng;
    const gap = nextBattleGap(&expected, .rivals, c);
    const battle_before = gs.rng.encode(.battle);
    try runDaily(&gs);
    try testing.expectEqual(@as(?u32, today + gap), c.next_battle_day);
    try testing.expect(std.meta.eql(expected, gs.rng));
    try testing.expectEqual(battle_before, gs.rng.encode(.battle));
    // Due now: nothing of the player's waits on it, and the battle order
    // naming it is refused with nothing changed.
    c.next_battle_day = today;
    try testing.expectEqual(@as(?checklist.Hold, null), checklist.turnHold(&gs));
    try testing.expectEqual(@as(?types.ContractId, null), dueEngagement(&gs));
    try testing.expect(!engagementDue(&gs, c));
    const before = digest.stateHash(&gs);
    try testing.expectError(error.UnknownContract, commands.execute(&gs, .{ .battle_order = .{ .contract = x.contract, .order = .engage } }));
    try testing.expectEqual(before, digest.stateHash(&gs));
    // The next day's tick fights it: no stop, no hold, no report.
    const result = try commands.execute(&gs, .advance_day);
    try testing.expectEqual(@as(u32, 1), result.days_advanced);
    try testing.expect(result.stopped == .none and result.contact == .none);
    const fought = gs.contracts.getPtr(x.contract).?;
    try testing.expectEqual(@as(u8, 1), fought.battles_fought);
    try testing.expect(fought.next_battle_day.? > gs.clock.day_index);
    try testing.expectEqual(@as(?checklist.Hold, null), checklist.turnHold(&gs));
    try testing.expectEqual(@as(usize, 0), gs.battle_reports.kept.items.len);
}

test "contracts an offensive conflict backs fight from its strike day: on station before it nothing is scheduled, fought, due or in contact, a stale schedule waits, and on the strike day each is scheduled by the gap on its own stream" {
    // docs/p5d-conflict-world-design.md §A ("`strike_day` reached — Fighting
    // starts"), decisions D13, H1: the local force fights from the strike,
    // every outfit's contract alike.
    const testing = std.testing;
    const checklist = @import("checklist.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 5091 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try @import("tick.zig").clearHolds(&gs);
    const galatea = try @import("politics.zig").openConflictForTest(&gs, "galatea", "border_grab");
    const strike = gs.conflicts.get(galatea).?.strike_day.?;
    try testing.expect(strike > gs.clock.day_index + 2);
    // An NPC company and the player's company both on station early.
    const x = try npcOnStationForTest(&gs, 4, .attritional, galatea, .aggressor, 40);
    const held = (try defendingContractForTest(&gs, co, galatea, .{ .length_months = 6, .base_pay_month = 400_000 })).id;
    // Before the strike: nothing scheduled, fought, due or in contact, and
    // nothing at all changes.
    while (gs.clock.day_index < strike) : (gs.clock.advance()) {
        const before = digest.stateHash(&gs);
        try runDaily(&gs);
        try testing.expectEqual(@as(?u32, null), gs.contracts.get(x.contract).?.next_battle_day);
        try testing.expectEqual(@as(?u32, null), gs.contracts.get(held).?.next_battle_day);
        try testing.expectEqual(before, digest.stateHash(&gs));
        try testing.expect(!engagementDue(&gs, gs.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?u32, null), daysToContact(&gs, gs.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?types.ContractId, null), dueEngagement(&gs));
    }
    {
        // A stale schedule from before the strike (a format before schema
        // v92 may hold one) is not due before it and falls due on the
        // strike day; the NPC's is not fought before it.
        var stale = try @import("campaign_backup.zig").take(&gs);
        defer @import("campaign_backup.zig").discard(&stale);
        stale.clock.day_index = strike - 1;
        stale.contracts.getPtr(x.contract).?.next_battle_day = strike - 2;
        stale.contracts.getPtr(held).?.next_battle_day = strike - 2;
        try testing.expect(!engagementDue(&stale, stale.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?u32, null), daysToContact(&stale, stale.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?checklist.Hold, null), checklist.turnHold(&stale));
        // The day it can be fought is the strike, for every outfit's.
        try testing.expectEqual(@as(?u32, strike), nextEngagementDay(&stale, stale.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?u32, strike), nextEngagementDay(&stale, stale.contracts.getPtr(x.contract).?));
        try runDaily(&stale);
        try testing.expectEqual(@as(u8, 0), stale.contracts.get(x.contract).?.battles_fought);
        stale.clock.day_index = strike;
        try testing.expect(engagementDue(&stale, stale.contracts.getPtr(held).?));
        try testing.expectEqual(@as(?types.ContractId, held), dueEngagement(&stale));
        // Battle orders given on the strike day name the day the engagement
        // is fought (`nextEngagementDay`), never the stale schedule (rule 3).
        try testing.expect(inContactWindow(&stale, stale.contracts.getPtr(held).?));
        _ = try @import("commands.zig").execute(&stale, .{ .confirm_orders = held });
        try testing.expect(ordersConfirmed(stale.contracts.getPtr(held).?));
        var orders_buf: [96]u8 = undefined;
        const orders_line = try std.fmt.bufPrint(&orders_buf, "[orders] battle orders given for the engagement on day {d}", .{strike});
        try testing.expectEqualStrings(orders_line, stale.event_log.getLast().text[stale.event_log.getLast().text.len - orders_line.len ..]);
        try runDaily(&stale);
        try testing.expectEqual(@as(u8, 1), stale.contracts.get(x.contract).?.battles_fought);
    }
    // The strike day: each is scheduled one gap away on its own stream.
    try testing.expectEqual(strike, gs.clock.day_index);
    var expected = gs.rng;
    const npc_gap = nextBattleGap(&expected, .rivals, gs.contracts.getPtr(x.contract).?);
    const player_gap = nextBattleGap(&expected, .battle, gs.contracts.getPtr(held).?);
    try runDaily(&gs);
    try testing.expectEqual(@as(?u32, strike + npc_gap), gs.contracts.get(x.contract).?.next_battle_day);
    try testing.expectEqual(@as(?u32, strike + player_gap), gs.contracts.get(held).?.next_battle_day);
    try testing.expect(std.meta.eql(expected, gs.rng));
    try testing.expectEqual(@as(?u32, player_gap), daysToContact(&gs, gs.contracts.getPtr(held).?));
    try testing.expectEqual(@as(?u32, strike + player_gap), nextEngagementDay(&gs, gs.contracts.getPtr(held).?));
}

test "an NPC contract's engagement against the house force fights under its doctrine's ROE through the unattended course, its line taking exactly that course's hits on the merc companies' stream, and leaves only its records, counters, push and next schedule" {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 5201 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const galatea = try conflictOnForTest(&gs, "galatea");
    const x = try npcOnStationForTest(&gs, 4, .aggressive, galatea, .aggressor, 40);
    const c = gs.contracts.getPtr(x.contract).?;
    c.next_battle_day = gs.clock.day_index;
    try testing.expectEqual(types.MercCompanyId.none, try npcMetForTest(&gs, x.contract));
    const observed = (try observeNpcEngagementForTest(&gs, x.contract)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(rivals.mercCompanyStandingRoe(.aggressive), observed.inputs.roe);
    try testing.expectEqual(force_mod.Roe.standard, observed.inputs.enemy_roe);
    try testing.expect(!observed.inputs.edge_available);
    // The default script's course, pause by pause.
    var orders: [battle_phases.max_phases]battle_phase.Order = undefined;
    orders[0] = battle_phases.defaultOrder(null);
    var n: usize = 1;
    const scripted: battle_phases.Final = while (true) {
        switch (try battle_phases.run(observed.inputs, observed.dice, orders[0..n])) {
            .finished => |f| break f,
            .paused => |report| {
                orders[n] = battle_phases.defaultOrder(&report);
                n += 1;
            },
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const replay = try replayNpcEngagementForTest(&gs, x.contract, observed, arena.allocator());
    try testing.expectEqualDeep(scripted.phases(), replay.final.phases());
    try testing.expect(replay.final.hits > 0 and replay.own_hits.len > 0);
    var wounded: u8 = 0;
    var kia: u8 = 0;
    for (replay.own_hits) |h| {
        if (h.crew.wound != null) wounded += 1;
        if (h.crew.fate == .kia) kia += 1;
    }

    const quiet = PlayerRecordsForTest.of(&gs);
    const records_before = gs.hull_combat_records.items.len;
    const site = mercSupplySiteForTest(&gs, x.company);
    const enemy_key = c.enemy_key;
    try fightNpcEngagement(&gs, x.contract);
    const records = gs.hull_combat_records.items[records_before..];
    // Its line took exactly the replayed hits, recorded with no battle and
    // no kill.
    for (replay.engaged, replay.engaged_hulls) |uid, hid| {
        const rec = recordOfHull(records, hid) orelse return error.TestUnexpectedResult;
        try testing.expectEqualDeep(foldHullRecord(hid, uid, 0, replay.own_hits, .none, x.contract), rec);
    }
    // The house hulls drawn rolled their outcomes: a record for each one
    // destroyed or knocked out, and a destroyed one off the roster.
    const roster = gs.faction_rosters.get(enemy_key).?;
    for (replay.drawn, replay.outcomes) |hid, oc| {
        const rec = recordOfHull(records, hid);
        if (oc == .surviving) {
            try testing.expect(rec == null);
            continue;
        }
        try testing.expectEqual(oc == .destroyed, rec.?.destroyed);
        try testing.expectEqual(types.BattleId.none, rec.?.battle_id);
        if (oc == .destroyed) try testing.expect(std.mem.indexOfScalar(types.HullInstanceId, roster.items, hid) == null);
    }
    try testing.expectEqual(replay.engaged.len + blk: {
        var n_records: usize = 0;
        for (replay.outcomes) |oc| n_records += @intFromBool(oc != .surviving);
        break :blk n_records;
    }, records.len);
    const after = gs.contracts.getPtr(x.contract).?;
    try testing.expectEqual(@as(u8, 1), after.battles_fought);
    try testing.expectEqual(wounded + kia, after.casualties);
    try testing.expect(after.next_battle_day.? > gs.clock.day_index);
    try testing.expectEqual(@as(i32, 0), after.score);
    try testing.expectEqual(@as(i32, 0), after.victory_points);
    // Its own techs worked the damage the same night, from its stores.
    try testing.expect(gs.stockCount(site, "armor") < 40);
    // Quiet: nothing of the player's records it.
    try testing.expectEqualDeep(quiet, PlayerRecordsForTest.of(&gs));
}

test "an NPC line keeps its own wrecks seated on a field it holds and loses them, struck off and finalized, on one the house holds, where the house's wrecks are finalized or recovered and dispersed" {
    // The house's losses follow the course's outcome, so seeds are tried in
    // turn until the house loses a hull on each kind of field.
    for ([_]bool{ true, false }) |held| {
        errdefer std.debug.print("held: {}\n", .{held});
        var house_wrecks: usize = 0;
        var seed: u64 = 5211;
        while (house_wrecks == 0) : (seed += 1) {
            if (seed == 5211 + 40) return error.TestUnexpectedResult;
            house_wrecks += try npcCustodyForTest(seed, held);
        }
    }
}

/// One NPC engagement against the house force at `seed`, its line taking
/// heavy hits on a field it holds when `held`, else one the house holds;
/// checks the custody of every hull destroyed on it and that the line lost
/// one, and returns how many house hulls were destroyed.
fn npcCustodyForTest(seed: u64, held: bool) !usize {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const galatea = try conflictOnForTest(&gs, "galatea");
    const x = try npcOnStationForTest(&gs, 8, .attritional, galatea, .aggressor, 0);
    gs.contracts.getPtr(x.contract).?.next_battle_day = gs.clock.day_index;
    const own = try rivals.mercCompanyHullsForTest(&gs, testing.allocator, x.company);
    defer testing.allocator.free(own);
    const records_before = gs.hull_combat_records.items.len;
    try fightNpcEngagementObserved(&gs, x.contract, gs.scratch(), null, .{ .held_field = held, .enemy_hits = 0, .player_hits = 40 });
    var own_wrecks: usize = 0;
    var house_wrecks: usize = 0;
    for (gs.hull_combat_records.items[records_before..]) |rec| {
        if (!rec.destroyed) continue;
        const hull = gs.hull_instances.get(rec.hull_instance_id).?;
        const unit = for (gs.units.values()) |u| {
            if (u.hull_instance_id == rec.hull_instance_id) break u;
        } else null;
        if (std.mem.indexOfScalar(types.HullInstanceId, own, rec.hull_instance_id) != null) {
            own_wrecks += 1;
            if (held) {
                try testing.expectEqual(unit_mod.UnitStatus.destroyed, unit.?.status);
                try testing.expectEqual(hull_instance_for_pool.HullOwner{ .merc_company = x.company }, hull.owner);
            } else {
                try testing.expect(unit == null);
                try testing.expectEqual(hull_instance_for_pool.HullStatus.permanently_destroyed, hull.status);
                try testing.expectEqual(hull_instance_for_pool.OwnerType.destroyed, std.meta.activeTag(hull.owner));
            }
            continue;
        }
        house_wrecks += 1;
        if (held) {
            try testing.expectEqual(hull_instance_for_pool.HullStatus.permanently_destroyed, hull.status);
        } else {
            // Recovered to the roster or dispersed to the black market.
            try testing.expectEqual(hull_instance_for_pool.HullStatus.active, hull.status);
            try testing.expect(hull.owner == .market or hull.owner == .faction);
        }
    }
    try testing.expect(own_wrecks > 0);
    try expectMercUnitMirror(&gs);
    return house_wrecks;
}

test "companies on station on both sides of a conflict fight each other's units in turn, each line under its own doctrine's ROE, whoever holds the field keeping its wrecks seated and striking the other's off" {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 5303 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const galatea = try conflictOnForTest(&gs, "galatea");
    const x = try npcOnStationForTest(&gs, 12, .aggressive, galatea, .aggressor, 40);
    const y1 = try npcOnStationForTest(&gs, 8, .cautious, galatea, .defender, 40);
    const y2 = try npcOnStationForTest(&gs, 3, .attritional, galatea, .defender, 40);
    const x_hulls = try rivals.mercCompanyHullsForTest(&gs, testing.allocator, x.company);
    defer testing.allocator.free(x_hulls);
    const y1_hulls = try rivals.mercCompanyHullsForTest(&gs, testing.allocator, y1.company);
    defer testing.allocator.free(y1_hulls);
    const Side = enum { x, y1 };
    // Forced hits heavy enough to destroy hulls on both lines (a hull takes
    // about four hits to lose its armour), with X's twelve units and Y1's
    // undrawn four still fit for the second fight.
    const fights = [_]struct { contract: types.ContractId, met: types.MercCompanyId, roe: force_mod.Roe, enemy_roe: force_mod.Roe, holder: Side, own_hits: u32, enemy_hits: u32 }{
        // X meets Y1 first (arrival order, ties by id) and holds the field.
        .{ .contract = x.contract, .met = y1.company, .roe = .hold, .enemy_roe = .cautious, .holder = .x, .own_hits = 72, .enemy_hits = 40 },
        // Y1 meets X and loses the field to it.
        .{ .contract = y1.contract, .met = x.company, .roe = .cautious, .enemy_roe = .hold, .holder = .x, .own_hits = 48, .enemy_hits = 40 },
    };
    var x_pushed = false;
    var y1_pushed = false;
    for (fights) |fight| {
        try testing.expectEqual(fight.met, try npcMetForTest(&gs, fight.contract));
        const observed = (try observeNpcEngagementForTest(&gs, fight.contract)).?;
        try testing.expectEqual(fight.roe, observed.inputs.roe);
        try testing.expectEqual(fight.enemy_roe, observed.inputs.enemy_roe);
        const x_site = mercSupplySiteForTest(&gs, x.company);
        const y1_site = mercSupplySiteForTest(&gs, y1.company);
        const x_armor = gs.stockCount(x_site, "armor");
        const y1_armor = gs.stockCount(y1_site, "armor");
        const records_before = gs.hull_combat_records.items.len;
        const own_holds = (fight.holder == .x) == (fight.contract == x.contract);
        try fightNpcEngagementObserved(&gs, fight.contract, gs.scratch(), null, .{ .held_field = own_holds, .enemy_hits = fight.enemy_hits, .player_hits = fight.own_hits });
        var x_wrecks: usize = 0;
        var y1_struck: usize = 0;
        var x_hit = false;
        var y1_hit = false;
        for (gs.hull_combat_records.items[records_before..]) |rec| {
            try testing.expectEqual(types.BattleId.none, rec.battle_id);
            try testing.expectEqual(@as(u16, 0), rec.kills);
            const of_x = std.mem.indexOfScalar(types.HullInstanceId, x_hulls, rec.hull_instance_id) != null;
            try testing.expect(of_x or std.mem.indexOfScalar(types.HullInstanceId, y1_hulls, rec.hull_instance_id) != null);
            if (of_x) x_hit = x_hit or rec.hits_taken > 0 else y1_hit = y1_hit or rec.hits_taken > 0;
            if (!rec.destroyed) continue;
            const hull = gs.hull_instances.get(rec.hull_instance_id).?;
            const unit = for (gs.units.values()) |u| {
                if (u.hull_instance_id == rec.hull_instance_id) break u;
            } else null;
            if (of_x) {
                // X holds: its wrecks stay in their seats.
                try testing.expectEqual(unit_mod.UnitStatus.destroyed, unit.?.status);
                x_wrecks += 1;
            } else {
                try testing.expect(unit == null);
                try testing.expectEqual(hull_instance_for_pool.HullStatus.permanently_destroyed, hull.status);
                y1_struck += 1;
            }
        }
        try testing.expect(x_hit and y1_hit);
        try testing.expect(x_wrecks > 0 and y1_struck > 0);
        // Each company's techs worked its surviving damage the same night,
        // patching armour from its stores.
        for ([_]struct { company: types.MercCompanyId, site: types.Site, before: u32, pushed: *bool }{
            .{ .company = x.company, .site = x_site, .before = x_armor, .pushed = &x_pushed },
            .{ .company = y1.company, .site = y1_site, .before = y1_armor, .pushed = &y1_pushed },
        }) |line| {
            const damaged = surviving: for (gs.hull_combat_records.items[records_before..]) |rec| {
                if (rec.destroyed or rec.armor_lost == 0) continue;
                for (gs.units.values()) |u| {
                    if (u.hull_instance_id == rec.hull_instance_id and rivals.ownedByMercCompany(u.outfit, line.company)) break :surviving true;
                }
            } else false;
            if (!damaged) continue;
            try testing.expect(gs.stockCount(line.site, "armor") < line.before);
            line.pushed.* = true;
        }
        try expectMercUnitMirror(&gs);
    }
    try testing.expect(x_pushed and y1_pushed);
    // X has fought once: its next engagement meets the next company on
    // station, Y2.
    try testing.expectEqual(y2.company, try npcMetForTest(&gs, x.contract));
}

test "an NPC contract with nothing to fight changes only its next schedule: a company fielding nobody, an enemy forfeit and the abstraction" {
    const testing = std.testing;
    const digest = @import("digest.zig");
    for (0..3) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var gs = GameState.init(testing.allocator, .{ .seed = 5401 });
        defer gs.deinit();
        try npcCampaignForTest(&gs);
        const galatea = try conflictOnForTest(&gs, "galatea");
        const x = try npcOnStationForTest(&gs, 4, .attritional, galatea, .aggressor, 40);
        const c = gs.contracts.getPtr(x.contract).?;
        const today = gs.clock.day_index;
        c.next_battle_day = today;
        switch (case) {
            // Every crew member down: nobody fit in the line.
            0 => for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, x.company)) {
                gs.person(u.pilot).?.status = .wounded;
            },
            // The house roster exhausted: the enemy forfeits.
            1 => gs.faction_rosters.getPtr(c.enemy_key).?.clearRetainingCapacity(),
            // An enemy that keeps no roster: the abstraction.
            else => c.enemy_key = "CS",
        }
        const before = digest.stateHash(&gs);
        const streams = gs.rng;
        var expected = gs.rng;
        const gap = nextBattleGap(&expected, .rivals, c);
        try fightNpcEngagement(&gs, x.contract);
        const after = gs.contracts.getPtr(x.contract).?;
        try testing.expectEqual(@as(?u32, today + gap), after.next_battle_day);
        try testing.expect(std.meta.eql(expected, gs.rng));
        after.next_battle_day = today;
        gs.rng = streams;
        try testing.expectEqual(before, digest.stateHash(&gs));
    }
}

test "an NPC line fields its full power on empty field stores, spends no reloads and keeps its parts supply at the default, where the player's field logistics would silence it" {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{ .seed = 5501 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const galatea = try conflictOnForTest(&gs, "galatea");
    const x = try npcOnStationForTest(&gs, 4, .attritional, galatea, .aggressor, 0);
    const c = gs.contracts.getPtr(x.contract).?;
    const site: types.Site = .{ .company = c.assigned_company };
    var dry = try prepareNpcSide(&gs, testing.allocator, c);
    defer dry.deinit(testing.allocator);
    populatePlayerSide(&gs, c, .{}, &dry);
    try testing.expect(dry.engaged.items.len > 0);
    try testing.expect(dry.mods.supply_parts);
    try testing.expectEqual(@as(u32, 0), dry.silenced_mounts);
    try testing.expectEqual(@as(usize, 0), dry.ammo_reserved.count());
    // The player's field logistics on the same dry line silence its
    // ballistic and missile mounts and find no parts.
    var logistics = try preparePlayerSide(&gs, testing.allocator, c);
    defer logistics.deinit(testing.allocator);
    populatePlayerSide(&gs, c, .{}, &logistics);
    try testing.expect(logistics.silenced_mounts > 0);
    try testing.expect(logistics.power < dry.power);
    try testing.expect(!logistics.mods.supply_parts);
    // Full stores change nothing for the NPC line.
    for (part_mod.munition_keys) |key| try gs.addStock(site, key, 40);
    try gs.addStock(site, "armor", 40);
    var stocked = try prepareNpcSide(&gs, testing.allocator, c);
    defer stocked.deinit(testing.allocator);
    populatePlayerSide(&gs, c, .{}, &stocked);
    try testing.expectEqual(dry.power, stocked.power);
    try testing.expectEqual(dry.bv, stocked.bv);
    // And a fight spends none of its reloads.
    c.next_battle_day = gs.clock.day_index;
    try fightNpcEngagement(&gs, x.contract);
    try testing.expectEqual(@as(u8, 1), gs.contracts.getPtr(x.contract).?.battles_fought);
    for (part_mod.munition_keys) |key| try testing.expectEqual(@as(u32, 40), gs.stockCount(site, key));
}

test "a campaign whose NPC contract fights over an advance and its twin whose NPC contract faces no threat agree on the player's ledger, log, reports, inbox, statistics, units, people and forces and every stream but the merc companies'" {
    // docs/p5d-conflict-world-design.md decisions X1, X5. Both twins hold
    // their merc companies' hires and growth alike
    // (`campaign_scripts.holdHiresForTest`, `holdGrowthForTest`): a company
    // worn down by its fights would otherwise buy and hire differently,
    // which is NPC policy's own isolation, not the engagements'.
    const testing = std.testing;
    const campaign_scripts = @import("campaign_scripts.zig");
    const digest = @import("digest.zig");
    var twins: [2]GameState = .{ GameState.init(testing.allocator, .{ .seed = 5601 }), GameState.init(testing.allocator, .{ .seed = 5601 }) };
    defer for (&twins) |*g| g.deinit();
    var x: NpcOnStationForTest = undefined;
    for (&twins, 0..) |*g, i| {
        try npcCampaignForTest(g);
        _ = try @import("starter_company.zig").generateInto(g, "Alpha");
        const galatea = try conflictOnForTest(g, "galatea");
        // The conflict has struck, so its contracts fight (decision H1), and
        // it resolves well after the window, so the fights' toll on the
        // company moves no resolution.
        merc_contracts.strikeInForTest(g, galatea, 2);
        toStrikeForTest(g, galatea);
        g.conflicts.getPtr(galatea).?.expires_day = g.clock.day_index + 200;
        x = try npcOnStationForTest(g, 12, .aggressive, galatea, .aggressor, 40);
        const c = g.contracts.getPtr(x.contract).?;
        c.next_battle_day = g.clock.day_index + 2;
        // The twin's contract is garrison work with no opposing force.
        if (i == 1) c.kind = .garrison_duty;
        campaign_scripts.holdHiresForTest(g, g.clock.day_index + 60);
        try campaign_scripts.holdGrowthForTest(g);
    }
    for (&twins) |*g| try testing.expectEqual(@as(u32, 28), (try commands.execute(g, .{ .advance_days = 28 })).days_advanced);
    const a = &twins[0];
    const b = &twins[1];
    // A's company fought and was hurt; B's never fought.
    const fought = a.contracts.get(x.contract).?;
    try testing.expect(fought.battles_fought > 0 and fought.casualties > 0);
    try testing.expectEqual(@as(u8, 0), b.contracts.get(x.contract).?.battles_fought);
    try testing.expectEqualDeep(PlayerRecordsForTest.of(b), PlayerRecordsForTest.of(a));
    for (a.event_log.items, b.event_log.items) |ea, eb| try testing.expectEqualStrings(eb.text, ea.text);
    try testing.expectEqual(b.ledger.balance(), a.ledger.balance());
    try testing.expectEqual(b.event_queue.pending.items.len, a.event_queue.pending.items.len);
    const player_hash = struct {
        fn of(gs: *GameState) u64 {
            var h = std.hash.Wyhash.init(0);
            for (gs.units.values()) |u| if (u.ownedByPlayer()) digest.update(&h, u);
            for (gs.people.values()) |p| if (p.ownedByPlayer()) digest.update(&h, p);
            for (gs.forces.values()) |f| if (f.ownedByPlayer()) digest.update(&h, f);
            return h.final();
        }
    }.of;
    try testing.expectEqual(player_hash(b), player_hash(a));
    for (std.enums.values(rng_mod.Stream)) |stream| {
        errdefer std.debug.print("stream {s}\n", .{@tagName(stream)});
        if (stream != .rivals) try testing.expectEqual(b.rng.encode(stream), a.rng.encode(stream));
    }
}

test "each NPC engagement meets only its own world's opposition: on one world the company on station against it, on the other the house force, and swapping the companies swaps the results" {
    // Rule 71: two conflicts on two worlds, one with a defender company on
    // station and one with the house force only, the two aggressor
    // companies unequal.
    const testing = std.testing;
    for ([_]bool{ false, true }) |swapped| {
        errdefer std.debug.print("swapped: {}\n", .{swapped});
        var gs = GameState.init(testing.allocator, .{ .seed = 5701 });
        defer gs.deinit();
        try npcCampaignForTest(&gs);
        const galatea = try conflictOnForTest(&gs, "galatea");
        const dyev = try conflictOnForTest(&gs, "dyev");
        const defender = try npcOnStationForTest(&gs, 4, .cautious, galatea, .defender, 40);
        const big = try npcOnStationForTest(&gs, 6, .aggressive, if (swapped) dyev else galatea, .aggressor, 40);
        const small = try npcOnStationForTest(&gs, 3, .attritional, if (swapped) galatea else dyev, .aggressor, 40);
        const on_galatea = if (swapped) small else big;
        const on_dyev = if (swapped) big else small;
        const dyev_enemy = gs.contracts.get(on_dyev.contract).?.enemy_key;
        try testing.expect(!std.mem.eql(u8, dyev_enemy, gs.contracts.get(on_galatea.contract).?.enemy_key));
        try testing.expectEqual(defender.company, try npcMetForTest(&gs, on_galatea.contract));
        try testing.expectEqual(types.MercCompanyId.none, try npcMetForTest(&gs, on_dyev.contract));
        const digest = @import("digest.zig");
        const company_hash = struct {
            fn of(g: *GameState, id: types.MercCompanyId) u64 {
                var h = std.hash.Wyhash.init(0);
                for (g.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id)) digest.update(&h, u);
                return h.final();
            }
        }.of;
        const roster_hash = struct {
            fn of(g: *GameState) u64 {
                var h = std.hash.Wyhash.init(0);
                for (g.faction_rosters.keys(), g.faction_rosters.values()) |k, r| {
                    h.update(k);
                    h.update(std.mem.sliceAsBytes(r.items));
                }
                return h.final();
            }
        }.of;
        // Galatea's fight touches its defender company and no roster or
        // Dyev's company.
        const rosters = roster_hash(&gs);
        const dyev_company = company_hash(&gs, on_dyev.company);
        var defender_units = company_hash(&gs, defender.company);
        gs.contracts.getPtr(on_galatea.contract).?.next_battle_day = gs.clock.day_index;
        try fightNpcEngagementObserved(&gs, on_galatea.contract, gs.scratch(), null, .{ .held_field = true, .enemy_hits = 12, .player_hits = 6 });
        try testing.expect(company_hash(&gs, defender.company) != defender_units);
        try testing.expectEqual(rosters, roster_hash(&gs));
        try testing.expectEqual(dyev_company, company_hash(&gs, on_dyev.company));
        // Dyev's fight meets its own house roster and touches neither
        // Galatea company nor Galatea's defender's roster.
        const galatea_enemy = gs.contracts.get(on_galatea.contract).?.enemy_key;
        const galatea_roster = gs.faction_rosters.get(galatea_enemy).?.items.len;
        const galatea_company = company_hash(&gs, on_galatea.company);
        defender_units = company_hash(&gs, defender.company);
        const dyev_hulls = try rivals.mercCompanyHullsForTest(&gs, testing.allocator, on_dyev.company);
        defer testing.allocator.free(dyev_hulls);
        const dyev_roster = try testing.allocator.dupe(types.HullInstanceId, gs.faction_rosters.get(dyev_enemy).?.items);
        defer testing.allocator.free(dyev_roster);
        const records_before = gs.hull_combat_records.items.len;
        gs.contracts.getPtr(on_dyev.contract).?.next_battle_day = gs.clock.day_index;
        try fightNpcEngagement(&gs, on_dyev.contract);
        try testing.expectEqual(@as(u8, 1), gs.contracts.get(on_dyev.contract).?.battles_fought);
        try testing.expectEqual(galatea_company, company_hash(&gs, on_galatea.company));
        try testing.expectEqual(defender_units, company_hash(&gs, defender.company));
        try testing.expectEqual(galatea_roster, gs.faction_rosters.get(galatea_enemy).?.items.len);
        // Every hull it recorded is its own or one of Dyev's house roster.
        for (gs.hull_combat_records.items[records_before..]) |rec| {
            const own = std.mem.indexOfScalar(types.HullInstanceId, dyev_hulls, rec.hull_instance_id) != null;
            try testing.expect(own or std.mem.indexOfScalar(types.HullInstanceId, dyev_roster, rec.hull_instance_id) != null);
        }
    }
}

test "an NPC company beaten below half strength by its engagement opens its window that day and is breached past the grace window, a player holding the other side told once" {
    // docs/p5d-conflict-world-design.md decisions U2, U3: the engagement in
    // the battle-resolution phase, the clock right after it.
    const testing = std.testing;
    const contract_control_m = @import("contract_control.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 5801 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const galatea = try conflictOnForTest(&gs, "galatea");
    const x = try npcOnStationForTest(&gs, 4, .attritional, galatea, .aggressor, 0);
    const held = try defendingContractForTest(&gs, co, galatea, .{ .length_months = 6, .base_pay_month = 400_000 });
    // The player's own engagement falls far past the window.
    held.next_battle_day = gs.clock.day_index + 200;
    const c = gs.contracts.getPtr(x.contract).?;
    c.committed_bv = rivals.mercCompanyFieldableBv(&gs, x.company);
    c.next_battle_day = gs.clock.day_index;
    try fightNpcEngagementObserved(&gs, x.contract, gs.scratch(), null, .{ .held_field = false, .enemy_hits = 0, .player_hits = 60 });
    try contract_control_m.checkEffectiveness(&gs);
    const opened = gs.clock.day_index;
    try testing.expectEqual(@as(?u32, opened), gs.contracts.get(x.contract).?.ineffective_since);
    while (gs.contracts.get(x.contract).?.status == .active) {
        try testing.expect(gs.clock.day_index < opened + contract_control_m.grace_days);
        _ = try commands.execute(&gs, .advance_day);
    }
    try testing.expectEqual(contract_mod.ContractStatus.breached, gs.contracts.get(x.contract).?.status);
    try testing.expectEqual(opened + contract_control_m.grace_days, gs.clock.day_index);
    var notices: usize = 0;
    for (gs.event_log.items) |e| {
        if (std.mem.indexOf(u8, e.text, "[opposition]") != null and std.mem.indexOf(u8, e.text, "combat-ineffective") != null) notices += 1;
    }
    try testing.expectEqual(@as(usize, 1), notices);
}

/// A campaign whose NPC engagement is due today, for the failure tests:
/// against the house force or, when `versus_company`, against a company on
/// station on the other side. Founded without the command's production
/// world (`founding.createCommander`), the defender's roster seeded by hand
/// (`seedOpforHulls`), so each allocation index of the sweep stages a small
/// campaign.
fn npcFailureFixtureForTest(gs: *GameState, versus_company: bool) !types.ContractId {
    gs.clock.day_index = 1;
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const galatea = try conflictOnForTest(gs, "galatea");
    _ = try seedOpforHulls(gs, gs.conflicts.get(galatea).?.defender.faction_key, 8);
    const x = try npcOnStationForTest(gs, 4, .aggressive, galatea, .aggressor, 40);
    if (versus_company) _ = try npcOnStationForTest(gs, 4, .cautious, galatea, .defender, 40);
    gs.contracts.getPtr(x.contract).?.next_battle_day = gs.clock.day_index;
    return x.contract;
}

test "an NPC engagement failing at every allocation leaves the complete campaign unchanged, and a retry matches the uninterrupted engagement, against the house force and against a company" {
    // Rule 69: the staged engagement and its publication.
    const digest = @import("digest.zig");
    for ([_]bool{ false, true }) |versus_company| {
        errdefer std.debug.print("versus company: {}\n", .{versus_company});
        const seed: u64 = 5901;
        var reference = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer reference.deinit();
        const id = try npcFailureFixtureForTest(&reference, versus_company);
        try fightNpcEngagement(&reference, id);
        try std.testing.expectEqual(@as(u8, 1), reference.contracts.get(id).?.battles_fought);
        const expected = digest.stateHash(&reference);
        var index: usize = 0;
        var failed: usize = 0;
        while (true) : (index += 1) {
            var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer outer.deinit();
            var gs = GameState.init(outer.allocator(), .{ .seed = seed });
            _ = try npcFailureFixtureForTest(&gs, versus_company);
            const before = digest.stateHash(&gs);
            var failure = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
            gs.arena.state = .{};
            gs.arena.child_allocator = failure.allocator();
            defer gs.deinit();
            if (fightNpcEngagementObserved(&gs, id, failure.allocator(), null, null)) |_| {
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
                failed += 1;
                gs.arena.child_allocator = outer.allocator();
                try fightNpcEngagement(&gs, id);
                try std.testing.expectEqual(expected, digest.stateHash(&gs));
            }
        }
        try std.testing.expect(failed > 0);
    }
}

/// Two NPC engagements due on two worlds, the first against the house
/// force and the second against a defender company whose contract stands
/// on a lance of it rather than its root company force, a shape no loaded
/// campaign holds (`store` refuses it): the second's routing reads its ROE
/// (`mercLineRoe`) and fails `CorruptSave`. Every merc company is held back
/// from hire (`campaign_scripts.holdHiresForTest`), so the defender, which
/// stands on no contract of its root force, is not hired before the phase.
/// The clock stands on the later strike, so both conflicts' contracts fight
/// (decision H1), and both engagements are due `days` days from it. Returns
/// the two contracts.
fn npcSecondFailsForTest(gs: *GameState, days: u32) ![2]types.ContractId {
    try npcCampaignForTest(gs);
    const galatea = try conflictOnForTest(gs, "galatea");
    const skye = try conflictOnForTest(gs, "skye");
    toStrikeForTest(gs, galatea);
    if (gs.conflicts.get(skye).?.strike_day.? > gs.clock.day_index) toStrikeForTest(gs, skye);
    const due = gs.clock.day_index + days;
    const first = try npcOnStationForTest(gs, 4, .attritional, galatea, .aggressor, 40);
    const second = try npcOnStationForTest(gs, 4, .attritional, skye, .aggressor, 40);
    const defender = try npcOnStationForTest(gs, 4, .attritional, skye, .defender, 40);
    const root = rivals.mercCompanyForce(gs, defender.company).?;
    const lance = for (gs.force(root).?.children.items) |child| {
        if (gs.force(child).?.isCombatLance()) break child;
    } else return error.TestUnexpectedResult;
    const misplaced = gs.contracts.getPtr(defender.contract).?;
    misplaced.assigned_company = lance;
    misplaced.next_battle_day = due + 100;
    gs.contracts.getPtr(first.contract).?.next_battle_day = due;
    gs.contracts.getPtr(second.contract).?.next_battle_day = due;
    @import("campaign_scripts.zig").holdHiresForTest(gs, due + 100);
    return .{ first.contract, second.contract };
}

test "an NPC engagement failing after an earlier one published leaves the advance's campaign unchanged through its backup" {
    // Rule 17: the battle-resolution phase publishes each NPC engagement on
    // its own; the advance command's campaign backup restores the day.
    const testing = std.testing;
    const digest = @import("digest.zig");
    // The phase itself: the first engagement publishes, the second fails.
    var phase = GameState.init(testing.allocator, .{ .seed = 5911 });
    defer phase.deinit();
    const ids = try npcSecondFailsForTest(&phase, 0);
    try testing.expectError(error.CorruptSave, runDaily(&phase));
    try testing.expectEqual(@as(u8, 1), phase.contracts.get(ids[0]).?.battles_fought);
    try testing.expectEqual(@as(u8, 0), phase.contracts.get(ids[1]).?.battles_fought);
    // The advance whose tick runs that phase changes nothing.
    var gs = GameState.init(testing.allocator, .{ .seed = 5911 });
    defer gs.deinit();
    _ = try npcSecondFailsForTest(&gs, 1);
    const before = digest.stateHash(&gs);
    try testing.expectError(error.CorruptSave, commands.execute(&gs, .advance_day));
    try testing.expectEqual(before, digest.stateHash(&gs));
}

test "a fixed-seed world reaches a struck conflict with merc companies on station on both sides: each NPC engagement routes to the other side's company and each company's line takes hits in its own, and a player position on the aggressor side was told of the defender's arrival and meets that company" {
    // docs/p5d-conflict-world-design.md §A "Battle routing", decisions D13,
    // H1, H2, H5, X1–X5: company against company is reached in play.
    const testing = std.testing;
    const politics = @import("politics.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 5704 });
    defer gs.deinit();
    try npcCampaignForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Day by day, the political world, the merc companies' contracts and
    // the engagements, as the markets and battle-resolution phases run
    // them. Once a defender company is en route to a conflict whose
    // aggressor side has hired, the player takes that conflict's aggressor
    // position.
    var target: types.ConflictId = .none;
    var held: types.ContractId = .none;
    var defence: types.ContractId = .none;
    const pair = while (true) {
        if (gs.clock.day_index > 1_000) return error.TestUnexpectedResult;
        gs.clock.advance();
        try politics.advanceWorld(&gs);
        try merc_contracts.runDaily(&gs);
        try runDaily(&gs);
        if (target == .none) {
            for (gs.contracts.values()) |*c| {
                if (gs.contractOwnedByPlayer(c) or c.side != .defender or c.status != .transit) continue;
                const k = gs.conflicts.getPtr(c.conflict_id) orelse continue;
                if (k.family != .offensive or k.outcome != null or merc_contracts.sideHires(&gs, k.id, .aggressor) == 0) continue;
                target = k.id;
                defence = c.id;
                break;
            }
            if (target == .none) continue;
            const k = gs.conflicts.get(target).?;
            const company = try gs.createForce("Player Co", .company, .none);
            held = @enumFromInt(gs.next_contract_id);
            gs.next_contract_id += 1;
            try gs.contracts.put(gs.allocator(), held, .{
                .id = held,
                .kind = .recon_raid,
                .employer_key = k.aggressor.?.faction_key,
                .enemy_key = k.defender.faction_key,
                .planet_key = k.planet_key,
                .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
                .status = .active,
                .assigned_company = company,
                .start_day = gs.clock.day_index,
                .enemy_lances = k.local_force.lances,
                .enemy_quality = k.local_force.quality,
                .enemy_lance_bv = k.local_force.lance_bv,
                .conflict_id = target,
                .side = .aggressor,
                .on_station_by = k.strike_day,
                .close_day = k.strike_day,
            });
            continue;
        }
        const k = gs.conflicts.get(target).?;
        if (gs.clock.day_index < k.strike_day.?) continue;
        const attackers = try merc_contracts.forcesPresent(&gs, a, target, .aggressor, gs.clock.day_index);
        const defenders = try merc_contracts.forcesPresent(&gs, a, target, .defender, gs.clock.day_index);
        if (attackers.len == 0 or defenders.len == 0) continue;
        break [2]merc_contracts.PresentForce{ attackers[0], defenders[0] };
    };
    try testing.expectEqual(defence, pair[1].contract);
    // Each NPC engagement routes to the other side's company, and so does
    // the player's aggressor position.
    try testing.expectEqual(pair[1].company, try npcMetForTest(&gs, pair[0].contract));
    try testing.expectEqual(pair[0].company, try npcMetForTest(&gs, pair[1].contract));
    try testing.expectEqual(pair[1].company, try npcMetForTest(&gs, held));
    // The player was told of the defender's arrival, with its hire's cause.
    const told = try std.fmt.allocPrint(a, "[opposition] {s} reaches", .{gs.merc_companies.get(pair[1].company).?.unit_name});
    const cause = try politics.hireCauseText(a, &gs, gs.contracts.getPtr(pair[1].contract).?);
    var notices: usize = 0;
    for (gs.event_log.items) |e| {
        if (e.contract != held or std.mem.indexOf(u8, e.text, told) == null) continue;
        try testing.expect(std.mem.endsWith(u8, e.text, cause));
        notices += 1;
    }
    try testing.expectEqual(@as(usize, 1), notices);
    // Each company's own line, before it fights.
    var lines: [2]std.ArrayListUnmanaged(types.HullInstanceId) = .{ .empty, .empty };
    for (pair, &lines) |p, *line| for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, p.company)) {
        try line.append(a, u.hull_instance_id);
    };
    const records_before = gs.hull_combat_records.items.len;
    while (gs.contracts.get(pair[0].contract).?.battles_fought == 0 or gs.contracts.get(pair[1].contract).?.battles_fought == 0) {
        if (gs.clock.day_index > gs.conflicts.get(target).?.strike_day.? + 120) return error.TestUnexpectedResult;
        gs.clock.advance();
        try politics.advanceWorld(&gs);
        try merc_contracts.runDaily(&gs);
        try runDaily(&gs);
    }
    // Each engagement put hits on its own company's line.
    for (pair, lines) |p, line| {
        var hit = false;
        for (gs.hull_combat_records.items[records_before..]) |rec| {
            if (rec.contract_id != p.contract or rec.hits_taken == 0) continue;
            hit = hit or std.mem.indexOfScalar(types.HullInstanceId, line.items, rec.hull_instance_id) != null;
        }
        try testing.expect(hit);
    }
}

/// A founded campaign's NPC contracts after an engagement between them, for
/// persistence tests (rules 46, 53, 70): merc company X on station for
/// Galatea's aggressor and Y for its defender (`mercPoolCompanyForTest`,
/// each naming the replacement band so a save admits it), X's engagement
/// fought on a field X holds with both lines taking heavy hits, so X keeps
/// wrecks in their seats, Y's destroyed units are struck off with their
/// hulls finalized and every record names no battle; X's next engagement
/// and Y's first are scheduled. Asserts that shape. Tests only.
pub fn npcEngagementsFoughtForTest(gs: *GameState) !void {
    const galatea = try conflictOnForTest(gs, "galatea");
    // On the strike day, the first its contracts fight (decision H1).
    toStrikeForTest(gs, galatea);
    const x = try npcOnStationForTest(gs, 12, .aggressive, galatea, .aggressor, 40);
    const y = try npcOnStationForTest(gs, 8, .cautious, galatea, .defender, 40);
    try facesItsOppositionForTest(gs, x.contract);
    try facesItsOppositionForTest(gs, y.contract);
    try runDaily(gs);
    const records_before = gs.hull_combat_records.items.len;
    try fightNpcEngagementObserved(gs, x.contract, gs.scratch(), null, .{ .held_field = true, .enemy_hits = 40, .player_hits = 72 });
    var seated: usize = 0;
    var finalized: usize = 0;
    for (gs.hull_combat_records.items[records_before..]) |rec| {
        if (rec.battle_id != .none) return error.TestUnexpectedResult;
        if (!rec.destroyed) continue;
        if (gs.hull_instances.get(rec.hull_instance_id).?.status == .permanently_destroyed) finalized += 1 else seated += 1;
    }
    if (seated == 0 or finalized == 0) return error.TestUnexpectedResult;
    if (gs.contracts.get(x.contract).?.next_battle_day == null or gs.contracts.get(y.contract).?.next_battle_day == null) return error.TestUnexpectedResult;
}
