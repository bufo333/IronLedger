//! Conflicts: the persisted record of one political war over a world, or
//! of a standing garrison or training need on one
//! (docs/p5d-conflict-world-design.md §C, §E, §K; P5d.1e, P5d.1f,
//! P5d.1n.1). Who backs each side, the §A timeline fixed at opening, the
//! rolled defender and aggressor forces as its beats leave them, its next
//! beat day, and the outcome once resolved; the status is derived from the
//! days. A beat that happened is a `Beat` record. Every contract position
//! is posted by one (§C "Offers come from conflicts"). The pure rules every
//! conflict obeys live here; opening, progression, beats and resolution are
//! `sim/politics.zig`'s, posting `sim/contract_market.zig`'s.
//! No MekHQ counterpart: MekHQ has no persistent political conflicts
//! (docs/mekhq-map.md).

const std = @import("std");
const types = @import("types.zig");
const tuning = @import("tuning.zig").t;
const opfor = @import("opfor.zig");
const ConflictSide = @import("contract.zig").ConflictSide;
const BeatEffect = @import("political_event.zig").BeatEffect;

/// A party backing one side (§B "Power"): a faction and the personage acting
/// for it.
pub const Power = struct {
    /// A `factions.zon` key.
    faction_key: []const u8,
    personage: types.PersonageId,
};

/// A side's rolled force (§A "The opposing force is built from records").
pub const Force = opfor.Force;

/// How a resolved conflict ended. Persisted by tag name. An offensive
/// conflict ends `aggressor_won` or `defender_held`; a standing one only
/// `stood_down`.
pub const Outcome = enum {
    aggressor_won,
    defender_held,
    /// A standing need lapsed: its lifetime passed with no running contract
    /// it backs (`politics.standDownDue`).
    stood_down,
};

/// The two shapes of conflict (§C, §E). Persisted by tag name.
pub const Family = enum {
    /// A war: an aggressor strikes a defender's world on the §A timeline.
    offensive,
    /// A standing garrison or training need (§E "stability"): a defender
    /// and no aggressor, threat, strike or end day.
    standing,
};

/// Where a conflict stands on a day (§A timeline). Derived by `status`,
/// never stored.
pub const Status = enum {
    /// Opened and secret: the defender does not know.
    preparing,
    /// Discovered: the defender knows a strike is coming.
    threatened,
    /// The strike has landed and the fighting runs.
    open,
    /// A standing need, open until it stands down.
    standing,
    resolved,
};

pub const Conflict = struct {
    id: types.ConflictId,
    family: Family = .offensive,
    /// The `political_events.zon` row that opened it.
    template_key: []const u8,
    /// The `planets.zon` key of the world fought over.
    planet_key: []const u8,
    /// Null exactly for a standing conflict.
    aggressor: ?Power,
    defender: Power,
    /// The personage whose scheme opened it: the aggressor's or the
    /// defender's personage, as its template's side names.
    instigator: types.PersonageId,
    /// The aggressor faction's world nearest the target, which the strike
    /// force leaves from (§A, D19). Null exactly for a standing conflict.
    staging_planet_key: ?[]const u8,
    /// The §A days. Offensive: `opened_day < discovery_day < strike_day <
    /// expires_day`. Standing: `discovery_day = opened_day` (the need is
    /// known from the start) and no strike or end day.
    opened_day: u32,
    discovery_day: u32,
    strike_day: ?u32,
    expires_day: ?u32,
    /// The defender's garrison, rolled at opening (§A local forces).
    local_force: Force,
    /// The aggressor's house force (§A, D19). Null exactly for a standing
    /// conflict.
    strike_force: ?Force,
    /// Null until resolution.
    outcome: ?Outcome = null,
    /// The standing need this conflict threatens (§E "Threat emergence";
    /// decision Q1): set only on an offensive child conflict opened against
    /// a garrisoned or trained world, `.none` on every other conflict. The
    /// parent is a standing conflict on the same world with a lower id.
    parent_conflict: types.ConflictId = .none,
    /// The day of the conflict's next beat (§K "Progression"; decision B2):
    /// set only on an unresolved offensive conflict, strictly between its
    /// `strike_day` and `expires_day`, `beat_gap_days_min` to
    /// `beat_gap_days_max` days after the later of its strike and its last
    /// beat (`nextBeatDay`). Null once no further beat falls before the
    /// resolution, on a standing conflict, and on a conflict schema v93 held
    /// (decision B8).
    next_beat_day: ?u32 = null,
};

/// One beat that happened to an offensive conflict (§K "One event
/// architecture", "Persistence and digest"; decisions B3, B7): the
/// persisted record of a `beat` template applied on a day, holding the
/// sentence rendered then. Stored text is reloaded, never regenerated.
pub const Beat = struct {
    conflict: types.ConflictId,
    /// The beat's place among its conflict's beats, from 1.
    seq: u32,
    /// The day it happened, strictly between the strike and the resolution.
    day: u32,
    /// The `political_events.zon` `beats` row applied.
    template_key: []const u8,
    /// The sentence as rendered on its day: plain text, never markup (rule
    /// 41); screens escape it.
    text: []const u8,
};

/// The beat record `seq` of conflict `id` in `beats`, or null. Pure.
pub fn findBeat(beats: []const Beat, id: types.ConflictId, seq: u32) ?*const Beat {
    for (beats) |*b| if (b.conflict == id and b.seq == seq) return b;
    return null;
}

/// Conflict `id`'s latest beat in `beats` (records go in day order), or
/// null when it has had none. Pure.
pub fn latestBeat(beats: []const Beat, id: types.ConflictId) ?*const Beat {
    var i = beats.len;
    while (i > 0) {
        i -= 1;
        if (beats[i].conflict == id) return &beats[i];
    }
    return null;
}

/// The day of the beat `gap_days` after `from_day` (decision B2): that day
/// when it falls before `expires_day`, null when it falls on or after it
/// (the fighting has ended; no further beat). Days are campaign days; the
/// sum is taken in u64, so no day overflows. Pure.
pub fn nextBeatDay(from_day: u32, gap_days: u32, expires_day: u32) ?u32 {
    const day = @as(u64, from_day) + gap_days;
    if (day >= expires_day) return null;
    return @intCast(day);
}

/// The force of `side` of offensive conflict `c` (decision B3): the
/// aggressor's `strike_force` or the defender's `local_force`; null for a
/// side the conflict does not have.
fn sideForce(c: *const Conflict, side: ConflictSide) ?Force {
    return switch (side) {
        .aggressor => c.strike_force,
        .defender => c.local_force,
    };
}

/// Whether a beat of `effect` on `side` can happen to conflict `c`
/// (decision B3): an offensive conflict with both forces, where
/// `reinforce` needs the side's force below 255 lances, `attrit` at least
/// two, and `defect` at least two with the other side's below 255. Conflict
/// state only: no player state is read. The one beat-applicability rule.
/// Pure.
pub fn beatApplicable(c: *const Conflict, effect: BeatEffect, side: ConflictSide) bool {
    if (offense(c) == null) return false;
    const own = (sideForce(c, side) orelse return false).lances;
    const other = (sideForce(c, side.other()) orelse return false).lances;
    return switch (effect) {
        .reinforce => own < std.math.maxInt(u8),
        .attrit => own >= 2,
        .defect => own >= 2 and other < std.math.maxInt(u8),
    };
}

/// Apply a beat of `effect` on `side` to conflict `c`'s forces (decision
/// B3): `reinforce` adds one lance to the side's force, `attrit` takes one,
/// and `defect` moves one from the side's force to the other side's. Each
/// force keeps its quality, lance BV and lance tons. Asserts
/// `beatApplicable`. Mutates only `c`'s forces.
pub fn applyBeat(c: *Conflict, effect: BeatEffect, side: ConflictSide) void {
    std.debug.assert(beatApplicable(c, effect, side));
    const own = switch (side) {
        .aggressor => &c.strike_force.?.lances,
        .defender => &c.local_force.lances,
    };
    const other = switch (side) {
        .aggressor => &c.local_force.lances,
        .defender => &c.strike_force.?.lances,
    };
    switch (effect) {
        .reinforce => own.* += 1,
        .attrit => own.* -= 1,
        .defect => {
            own.* -= 1;
            other.* += 1;
        },
    }
}

/// What a standing need's positions face while a threat to it is open
/// (§E; decisions Q5, F4): the threat's aggressor faction and its strike
/// force.
pub const Threat = struct {
    /// A `factions.zon` key: the threat's aggressor faction.
    enemy_key: []const u8,
    force: Force,
};

/// What the positions of child conflict `child`'s parent face on `day`
/// (§E "Threat emergence"; decisions Q5, F4): the child's aggressor faction
/// and strike force while the child is unresolved and `open` (from its
/// strike day), null before the strike, once resolved, and for a conflict
/// with no aggressor side. The one owner of a threat's opposition. Pure.
pub fn threatFacing(child: *const Conflict, day: u32) ?Threat {
    const o = offense(child) orelse return null;
    if (status(child, day) != .open) return null;
    return .{ .enemy_key = o.aggressor.faction_key, .force = o.strike_force };
}

/// An offensive conflict's aggressor-side parts, all present together.
pub const Offense = struct {
    aggressor: Power,
    staging_planet_key: []const u8,
    strike_day: u32,
    expires_day: u32,
    strike_force: Force,
};

/// The aggressor-side parts of an offensive conflict; null for a standing
/// one, and for an offensive one missing any part (a malformed record,
/// which `politics.validate` refuses at load).
pub fn offense(c: *const Conflict) ?Offense {
    if (c.family != .offensive) return null;
    return .{
        .aggressor = c.aggressor orelse return null,
        .staging_planet_key = c.staging_planet_key orelse return null,
        .strike_day = c.strike_day orelse return null,
        .expires_day = c.expires_day orelse return null,
        .strike_force = c.strike_force orelse return null,
    };
}

/// A conflict's status on `day` (§A timeline): `resolved` once it has an
/// outcome; a standing conflict is otherwise `standing`; an offensive one
/// `preparing` before `discovery_day`, `threatened` before `strike_day`,
/// and `open` from it. The one status owner.
pub fn status(c: *const Conflict, day: u32) Status {
    if (c.outcome != null) return .resolved;
    const strike = c.strike_day orelse return .standing;
    if (day < c.discovery_day) return .preparing;
    if (day < strike) return .threatened;
    return .open;
}

/// The first day a side of an unresolved conflict posts positions (§A
/// "Player offers per side", D15): the aggressor's from `opened_day` (T0),
/// the defender's from `discovery_day`. A standing conflict's defender posts
/// from `opened_day`, which is its `discovery_day`; it has no aggressor
/// side (null). Pure.
pub fn postsFrom(c: *const Conflict, side: ConflictSide) ?u32 {
    return switch (side) {
        .aggressor => if (c.family == .offensive) c.opened_day else null,
        .defender => c.discovery_day,
    };
}

/// The day a side's positions want the company on the world (§A
/// `on_station_by`): the strike day, for either side of an offensive
/// conflict; null for a standing conflict, which has no strike. Pure.
pub fn onStationBy(c: *const Conflict) ?u32 {
    return c.strike_day;
}

/// The first day a contract conflict `c` backs may fight an engagement
/// (§A "`strike_day` reached — Fighting starts"; decisions D13, H1): the
/// strike day of an offensive conflict, for every outfit's position on
/// either side, so a company on station before it holds its position and
/// the local force stands to from discovery; null for a standing conflict,
/// whose positions fight from arrival. A resolved conflict is past its
/// strike. Pure.
pub fn fightingFrom(c: *const Conflict) ?u32 {
    return if (c.family == .offensive) c.strike_day else null;
}

/// Why an NPC company holds a side's position (docs/p5d-conflict-world-design.md
/// §D, §K "beat cause"; decision H4), derived from the contract's side and
/// station day (`hireKind`), never stored.
pub const HireKind = enum {
    /// The aggressor's hire for the strike: the conflict's own cause.
    recruitment,
    /// The defender's hire to hold the world by the strike (D13, H2).
    defence,
    /// A losing side's hire while the fighting runs (D14, H3).
    escalation,
};

/// The day a merc company `side` of conflict `c` hires on `day` must be on
/// the world (§A `on_station_by`; decisions R11b-D3, D13, D14, H2, H3): the
/// strike day for the aggressor while `preparing` or `threatened` and for
/// the defender while `threatened`; the conflict's `expires_day`, its
/// resolution, for either side while `open` (an escalation). Null when the
/// side offers no NPC position that day: a standing or resolved conflict,
/// the defender before discovery, or a day before the conflict opened.
/// The hire command's one position rule (`contract_control.hireMercCompany`).
/// Pure.
pub fn hireStationDay(c: *const Conflict, side: ConflictSide, day: u32) ?u32 {
    const o = offense(c) orelse return null;
    if (day < c.opened_day) return null;
    return switch (status(c, day)) {
        .preparing => if (side == .aggressor) o.strike_day else null,
        .threatened => o.strike_day,
        .open => o.expires_day,
        .standing, .resolved => null,
    };
}

/// Why a position on `side` of conflict `c` that wants its company on the
/// world by `on_station_by` is held (decision H4): `recruitment` for the
/// aggressor's and `defence` for the defender's strike-day positions,
/// `escalation` for either side's position on the conflict's `expires_day`.
/// Null for a standing conflict, a record missing an aggressor-side part,
/// or any other station day. Pure.
pub fn hireKind(c: *const Conflict, side: ConflictSide, on_station_by: ?u32) ?HireKind {
    const o = offense(c) orelse return null;
    const day = on_station_by orelse return null;
    if (day == o.strike_day) return switch (side) {
        .aggressor => .recruitment,
        .defender => .defence,
    };
    if (day == o.expires_day) return .escalation;
    return null;
}

/// A pending NPC bid on one side of an offensive conflict
/// (docs/p5d-conflict-world-design.md §G "Competition for positions";
/// decisions O1-O3): on `fill_day` the best eligible merc company takes that
/// side's strike-day position as a contract (`competition.runDaily`). Kept
/// in `GameState.position_bids`, one per side at most, in (`ConflictId`,
/// side) order (`bidBefore`).
pub const PositionBid = struct {
    conflict: types.ConflictId,
    side: ConflictSide,
    fill_day: u32,
};

/// Whether bid `a` comes before bid `b` in the bids' order: lower
/// `ConflictId` first, then the aggressor's before the defender's. Pure.
pub fn bidBefore(a: PositionBid, b: PositionBid) bool {
    if (a.conflict != b.conflict) return @intFromEnum(a.conflict) < @intFromEnum(b.conflict);
    return @intFromEnum(a.side) < @intFromEnum(b.side);
}

/// The day a bid rolled on its side's posting day `posting_day` with a drawn
/// offset of `offset_days` fills (decision O2): `posting_day + offset_days`
/// when that day falls before `strike_day`, so every fill takes a
/// strike-day position (`hireStationDay`) and none is an escalation; null on
/// or after it (no bid). The sum is taken in u64, so no day overflows. Pure.
pub fn bidFillDay(posting_day: u32, offset_days: u32, strike_day: u32) ?u32 {
    const day = @as(u64, posting_day) + offset_days;
    if (day >= strike_day) return null;
    return @intCast(day);
}

/// The side losing an offensive conflict at the aggressor's chance
/// `aggressor_chance_bp` (decision H3): the side whose share of the
/// resolution chance (`aggressorWinChanceBp`, of the forces and each side's
/// present companies) is below half, the aggressor's being the chance and
/// the defender's the rest of `types.full_bp`. At exactly half neither side
/// is losing (null). Pure.
pub fn losingSide(aggressor_chance_bp: types.Bp) ?ConflictSide {
    const half = @divTrunc(types.full_bp, 2);
    if (aggressor_chance_bp < half) return .aggressor;
    if (aggressor_chance_bp > half) return .defender;
    return null;
}

/// The faction a side's positions hire for (§C "The posting faction is that
/// side's faction"); null for a standing conflict's aggressor side.
pub fn sideFaction(c: *const Conflict, side: ConflictSide) ?[]const u8 {
    return switch (side) {
        .aggressor => if (c.aggressor) |a| a.faction_key else null,
        .defender => c.defender.faction_key,
    };
}

/// The force a side's positions fight (§A "The opposing force is built from
/// records"; decision F4): the defender's `local_force` for the aggressor's
/// positions, the aggressor's `strike_force` for the defender's, and none
/// for a standing conflict's ("no named threat", §E). Pure.
pub fn opposition(c: *const Conflict, side: ConflictSide) ?Force {
    if (c.family == .standing) return null;
    return switch (side) {
        .aggressor => c.local_force,
        .defender => c.strike_force,
    };
}

/// The aggressor's chance to win an NPC-only resolution, in basis points
/// (§C resolution; decision E4 with its commitment term, R11b-D10): the
/// aggressor's strength `strike BV + aggressor_present_bv` over both
/// sides' `strike BV + aggressor_present_bv + local BV +
/// defender_present_bv`, of `types.full_bp`, rounded down. Each present
/// term is the fieldable BV of the merc companies on station for that side
/// on the resolution day (`merc_contracts.forcesPresent`); a negative term
/// counts as none, and with both zero the chance is the two forces' alone.
/// Certain when only the defender's side has no BV, nil when only the
/// aggressor's has none, and even when neither has any. Exact over every
/// force a save holds (lance BV up to the i64 maximum, up to 255 lances)
/// and any present sum of i64 company BVs: the sums are taken in i128, so
/// no BV overflows. Pure.
pub fn aggressorWinChanceBp(strike: Force, local: Force, aggressor_present_bv: i128, defender_present_bv: i128) types.Bp {
    const s = forceBv(strike) + @max(0, aggressor_present_bv);
    const l = forceBv(local) + @max(0, defender_present_bv);
    if (s == 0 and l == 0) return @divTrunc(types.full_bp, 2);
    return @intCast(@divTrunc(s * types.full_bp, s + l));
}

/// A force's whole BV, `Force.bv` widened to i128 so the largest saved
/// force (i64 maximum × 255 lances) and the chance's scaled sum fit.
/// Negative lance BV counts as none.
fn forceBv(f: Force) i128 {
    return @as(i128, @max(0, f.lance_bv)) * f.lances;
}

/// The day the defender learns of a conflict (§A discovery, D12; decision
/// E6): the earlier of the intelligence day, `opened + intel_lag −
/// chief_cut`, and the detection day, `strike − detection_lead_days`. All
/// in days; `chief_cut` is 0 without a defender intelligence chief. Pure.
pub fn discoveryDay(opened: u32, intel_lag: u32, chief_cut: u32, strike: u32) u32 {
    const intelligence = (opened + intel_lag) -| chief_cut;
    const detection = strike -| tuning.politics.detection_lead_days;
    return @min(intelligence, detection);
}

/// The defender's local-force lances (§A local forces): the rolled lances
/// plus one per `local_force_security_per_lance` points of world security,
/// toward zero, never below one. `security` is the world's
/// `world_states` security, 0 for a world without a row. Pure.
pub fn localForceLances(rolled: u8, security: i16) u8 {
    const per_lance: i32 = tuning.politics.local_force_security_per_lance;
    const lances: i32 = @as(i32, rolled) + @divTrunc(@as(i32, security), per_lance);
    return @intCast(std.math.clamp(lances, 1, std.math.maxInt(u8)));
}

// The timeline bounds every draw keeps: with these, `opened < discovery <
// strike < expires` holds for every conflict `politics.runSchemes` opens.
// A chance is a share of 10 000 bp and loyalty sits on the 1–100 scale. A
// preparing aggressor side hires at least one merc company, and the
// escalation and quiet-threat chances are shares of the whole.
comptime {
    const pol = tuning.politics;
    const file = "data/tables/tuning.zon: politics.";
    if (pol.scheme_prep_days_min > pol.scheme_prep_days_max) @compileError(file ++ "scheme_prep_days_min must not exceed scheme_prep_days_max");
    if (pol.intel_lag_days_min > pol.intel_lag_days_max) @compileError(file ++ "intel_lag_days_min must not exceed intel_lag_days_max");
    if (pol.fight_days_min > pol.fight_days_max) @compileError(file ++ "fight_days_min must not exceed fight_days_max");
    if (!(pol.scheme_prep_days_min > pol.detection_lead_days and pol.detection_lead_days >= 1))
        @compileError(file ++ "scheme_prep_days_min must exceed detection_lead_days, which must be at least 1");
    if (!(pol.intel_lag_days_min > pol.intel_chief_cut_days)) @compileError(file ++ "intel_lag_days_min must exceed intel_chief_cut_days");
    if (pol.fight_days_min < 1) @compileError(file ++ "fight_days_min must be at least 1");
    if (pol.local_force_security_per_lance == 0) @compileError(file ++ "local_force_security_per_lance must be positive");
    if (pol.secession_loyalty_max < 1 or pol.secession_loyalty_max > 100) @compileError(file ++ "secession_loyalty_max must lie in 1..100");
    if (pol.schemes_per_month < 1 or pol.max_open_conflicts < 1) @compileError(file ++ "schemes_per_month and max_open_conflicts must be positive");
    if (pol.standing_lifetime_days < 1) @compileError(file ++ "standing_lifetime_days must be positive");
    if (pol.npc_hires_per_side < 1) @compileError(file ++ "npc_hires_per_side must be positive");
    if (pol.npc_escalation_chance_bp < 0 or pol.npc_escalation_chance_bp > types.full_bp) @compileError(file ++ "npc_escalation_chance_bp must lie in 0..10000");
    if (pol.quiet_threat_chance_bp < 0 or pol.quiet_threat_chance_bp > types.full_bp) @compileError(file ++ "quiet_threat_chance_bp must lie in 0..10000");
    // A beat falls strictly after the strike or the beat before it.
    if (pol.beat_gap_days_min < 1) @compileError(file ++ "beat_gap_days_min must be at least 1");
    if (pol.beat_gap_days_min > pol.beat_gap_days_max) @compileError(file ++ "beat_gap_days_min must not exceed beat_gap_days_max");
    // A bid is a share of the hiring sides, and fills strictly after the
    // day it is rolled.
    if (pol.bid_chance_bp < 0 or pol.bid_chance_bp > types.full_bp) @compileError(file ++ "bid_chance_bp must lie in 0..10000");
    if (pol.bid_fill_days_min < 1) @compileError(file ++ "bid_fill_days_min must be at least 1");
    if (pol.bid_fill_days_min > pol.bid_fill_days_max) @compileError(file ++ "bid_fill_days_min must not exceed bid_fill_days_max");
}

test "a bid fills its offset after its posting day while that is before the strike, none on or after it, and bids order by conflict then side" {
    // Decision O2.
    try std.testing.expectEqual(@as(?u32, 17), bidFillDay(10, 7, 50));
    try std.testing.expectEqual(@as(?u32, 49), bidFillDay(30, 19, 50));
    try std.testing.expectEqual(@as(?u32, null), bidFillDay(30, 20, 50));
    try std.testing.expectEqual(@as(?u32, null), bidFillDay(30, 21, 50));
    try std.testing.expectEqual(@as(?u32, null), bidFillDay(std.math.maxInt(u32), 1, std.math.maxInt(u32)));
    const a: types.ConflictId = @enumFromInt(1);
    const b: types.ConflictId = @enumFromInt(2);
    try std.testing.expect(bidBefore(.{ .conflict = a, .side = .defender, .fill_day = 90 }, .{ .conflict = b, .side = .aggressor, .fill_day = 1 }));
    try std.testing.expect(bidBefore(.{ .conflict = a, .side = .aggressor, .fill_day = 90 }, .{ .conflict = a, .side = .defender, .fill_day = 1 }));
    try std.testing.expect(!bidBefore(.{ .conflict = a, .side = .defender, .fill_day = 1 }, .{ .conflict = a, .side = .aggressor, .fill_day = 90 }));
    try std.testing.expect(!bidBefore(.{ .conflict = a, .side = .aggressor, .fill_day = 1 }, .{ .conflict = a, .side = .aggressor, .fill_day = 1 }));
}

test "status follows the days and the outcome" {
    var c: Conflict = .{
        .id = @enumFromInt(1),
        .template_key = "border_grab",
        .planet_key = "skye",
        .aggressor = .{ .faction_key = "FWL", .personage = @enumFromInt(1) },
        .defender = .{ .faction_key = "LC", .personage = @enumFromInt(2) },
        .instigator = @enumFromInt(1),
        .staging_planet_key = "atreus",
        .opened_day = 10,
        .discovery_day = 30,
        .strike_day = 50,
        .expires_day = 90,
        .local_force = .{ .lances = 1, .quality = .regular, .lance_bv = 1, .lance_tons = 1 },
        .strike_force = .{ .lances = 1, .quality = .regular, .lance_bv = 1, .lance_tons = 1 },
    };
    try std.testing.expectEqual(Status.preparing, status(&c, 10));
    try std.testing.expectEqual(Status.preparing, status(&c, 29));
    try std.testing.expectEqual(Status.threatened, status(&c, 30));
    try std.testing.expectEqual(Status.threatened, status(&c, 49));
    try std.testing.expectEqual(Status.open, status(&c, 50));
    try std.testing.expectEqual(Status.open, status(&c, 90));
    c.outcome = .defender_held;
    try std.testing.expectEqual(Status.resolved, status(&c, 10));
    try std.testing.expectEqual(Status.resolved, status(&c, 90));
}

test "a standing conflict stands until it stands down, posts only its defender's positions from opening, and names no threat" {
    const local: Force = .{ .lances = 2, .quality = .regular, .lance_bv = 900, .lance_tons = 150 };
    var c: Conflict = .{
        .id = @enumFromInt(1),
        .family = .standing,
        .template_key = "border_watch",
        .planet_key = "skye",
        .aggressor = null,
        .defender = .{ .faction_key = "LC", .personage = @enumFromInt(2) },
        .instigator = @enumFromInt(2),
        .staging_planet_key = null,
        .opened_day = 10,
        .discovery_day = 10,
        .strike_day = null,
        .expires_day = null,
        .local_force = local,
        .strike_force = null,
    };
    try std.testing.expectEqual(Status.standing, status(&c, 10));
    try std.testing.expectEqual(Status.standing, status(&c, 10_000));
    try std.testing.expectEqual(@as(?u32, null), postsFrom(&c, .aggressor));
    try std.testing.expectEqual(@as(?u32, 10), postsFrom(&c, .defender));
    try std.testing.expectEqual(@as(?u32, null), onStationBy(&c));
    try std.testing.expectEqual(@as(?Force, null), opposition(&c, .defender));
    try std.testing.expectEqual(@as(?[]const u8, null), sideFaction(&c, .aggressor));
    try std.testing.expectEqualStrings("LC", sideFaction(&c, .defender).?);
    try std.testing.expectEqual(@as(?Offense, null), offense(&c));
    c.outcome = .stood_down;
    try std.testing.expectEqual(Status.resolved, status(&c, 10));
}

test "an offensive conflict posts the aggressor's positions from opening and the defender's from discovery, each facing the other's force" {
    const local: Force = .{ .lances = 2, .quality = .green, .lance_bv = 900, .lance_tons = 150 };
    const strike: Force = .{ .lances = 3, .quality = .veteran, .lance_bv = 1_200, .lance_tons = 220 };
    var c: Conflict = .{
        .id = @enumFromInt(1),
        .template_key = "border_grab",
        .planet_key = "skye",
        .aggressor = .{ .faction_key = "FWL", .personage = @enumFromInt(1) },
        .defender = .{ .faction_key = "LC", .personage = @enumFromInt(2) },
        .instigator = @enumFromInt(1),
        .staging_planet_key = "atreus",
        .opened_day = 10,
        .discovery_day = 30,
        .strike_day = 50,
        .expires_day = 90,
        .local_force = local,
        .strike_force = strike,
    };
    try std.testing.expectEqual(@as(?u32, 10), postsFrom(&c, .aggressor));
    try std.testing.expectEqual(@as(?u32, 30), postsFrom(&c, .defender));
    try std.testing.expectEqual(@as(?u32, 50), onStationBy(&c));
    try std.testing.expectEqual(local, opposition(&c, .aggressor).?);
    try std.testing.expectEqual(strike, opposition(&c, .defender).?);
    try std.testing.expectEqualStrings("FWL", sideFaction(&c, .aggressor).?);
    try std.testing.expectEqualStrings("LC", sideFaction(&c, .defender).?);
    try std.testing.expectEqual(@as(u32, 90), offense(&c).?.expires_day);
    // A record missing any aggressor-side part has no offense.
    c.staging_planet_key = null;
    try std.testing.expectEqual(@as(?Offense, null), offense(&c));
}

test "the aggressor's chance is its share of the two forces' BV" {
    const lance = struct {
        fn of(lances: u8, bv: i64) Force {
            return .{ .lances = lances, .quality = .regular, .lance_bv = bv, .lance_tons = 0 };
        }
    }.of;
    try std.testing.expectEqual(@as(types.Bp, 5_000), aggressorWinChanceBp(lance(2, 3_000), lance(3, 2_000), 0, 0));
    // 1 × 1 000 against 3 × 1 000: a quarter.
    try std.testing.expectEqual(@as(types.Bp, 2_500), aggressorWinChanceBp(lance(1, 1_000), lance(3, 1_000), 0, 0));
    // Lopsided and rounded down: 1 000 against 2 000 is 3 333 bp.
    try std.testing.expectEqual(@as(types.Bp, 3_333), aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 0, 0));
    try std.testing.expectEqual(types.full_bp, aggressorWinChanceBp(lance(2, 1_000), lance(1, 0), 0, 0));
    try std.testing.expectEqual(@as(types.Bp, 0), aggressorWinChanceBp(lance(1, 0), lance(2, 1_000), 0, 0));
    try std.testing.expectEqual(@divTrunc(types.full_bp, 2), aggressorWinChanceBp(lance(1, 0), lance(1, 0), 0, 0));
}

test "the present companies' BV joins its side's share of the resolution chance" {
    // Decision E4's commitment term (R11b-D10).
    const lance = struct {
        fn of(lances: u8, bv: i64) Force {
            return .{ .lances = lances, .quality = .regular, .lance_bv = bv, .lance_tons = 0 };
        }
    }.of;
    // 1 000 strike + 1 000 present against 2 000 local: even.
    try std.testing.expectEqual(@as(types.Bp, 5_000), aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 1_000, 0));
    // 1 000 strike against 1 000 local + 2 000 present: a quarter.
    try std.testing.expectEqual(@as(types.Bp, 2_500), aggressorWinChanceBp(lance(1, 1_000), lance(1, 1_000), 0, 2_000));
    // Both sides: (1 000 + 3 000) / (4 000 + 2 000 + 2 000) = a half.
    try std.testing.expectEqual(@as(types.Bp, 5_000), aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 3_000, 2_000));
    // A present company alone carries a side with no force BV.
    try std.testing.expectEqual(types.full_bp, aggressorWinChanceBp(lance(1, 0), lance(1, 0), 500, 0));
    try std.testing.expectEqual(@as(types.Bp, 0), aggressorWinChanceBp(lance(1, 0), lance(1, 0), 0, 500));
    // A negative present term counts as none.
    try std.testing.expectEqual(aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 0, 0), aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), -5_000, -1));
    // The largest forces with the largest present sums keep their ratio.
    const max_bv = std.math.maxInt(i64);
    const max_present: i128 = @as(i128, max_bv) * std.math.maxInt(u32);
    try std.testing.expectEqual(@divTrunc(types.full_bp, 2), aggressorWinChanceBp(lance(255, max_bv), lance(255, max_bv), max_present, max_present));
}

test "the aggressor's chance keeps its ratio at the largest forces a save holds" {
    // Rules 25, 47: a save holds any lance BV from 0 to the i64 maximum and
    // 1–255 lances (the `conflict` table's checks).
    const max_bv = std.math.maxInt(i64);
    const max_lances = std.math.maxInt(u8);
    const lance = struct {
        fn of(lances: u8, bv: i64) Force {
            return .{ .lances = lances, .quality = .regular, .lance_bv = bv, .lance_tons = 0 };
        }
    }.of;
    try std.testing.expectEqual(@divTrunc(types.full_bp, 2), aggressorWinChanceBp(lance(max_lances, max_bv), lance(max_lances, max_bv), 0, 0));
    try std.testing.expectEqual(@divTrunc(types.full_bp, 2), aggressorWinChanceBp(lance(1, max_bv), lance(1, max_bv), 0, 0));
    // 255 equal lances against one: 255 / 256 of the whole, rounded down.
    try std.testing.expectEqual(@as(types.Bp, @divTrunc(max_lances * types.full_bp, max_lances + 1)), aggressorWinChanceBp(lance(max_lances, max_bv), lance(1, max_bv), 0, 0));
    try std.testing.expectEqual(types.full_bp, aggressorWinChanceBp(lance(max_lances, max_bv), lance(max_lances, 0), 0, 0));
    try std.testing.expectEqual(@as(types.Bp, 0), aggressorWinChanceBp(lance(max_lances, 0), lance(max_lances, max_bv), 0, 0));
    // A one-BV strike against the largest local force is not certain loss
    // by overflow but a share that rounds down to nil.
    try std.testing.expectEqual(@as(types.Bp, 0), aggressorWinChanceBp(lance(1, 1), lance(max_lances, max_bv), 0, 0));
}

/// An offensive conflict opened day 10, discovered day 30, striking day 50
/// and resolving day 90, from LC's Skye by the FWL. Tests only.
fn offensiveForTest() Conflict {
    const force: Force = .{ .lances = 1, .quality = .regular, .lance_bv = 1, .lance_tons = 1 };
    return .{
        .id = @enumFromInt(1),
        .template_key = "border_grab",
        .planet_key = "skye",
        .aggressor = .{ .faction_key = "FWL", .personage = @enumFromInt(1) },
        .defender = .{ .faction_key = "LC", .personage = @enumFromInt(2) },
        .instigator = @enumFromInt(1),
        .staging_planet_key = "atreus",
        .opened_day = 10,
        .discovery_day = 30,
        .strike_day = 50,
        .expires_day = 90,
        .local_force = force,
        .strike_force = force,
    };
}

test "the next beat falls its gap after the day it counts from while that is before the resolution, and none on or after it" {
    // Decision B2.
    try std.testing.expectEqual(@as(?u32, 70), nextBeatDay(50, 20, 90));
    // A gap landing on the day before the resolution, and on it.
    try std.testing.expectEqual(@as(?u32, 89), nextBeatDay(50, 39, 90));
    try std.testing.expectEqual(@as(?u32, null), nextBeatDay(50, 40, 90));
    try std.testing.expectEqual(@as(?u32, null), nextBeatDay(50, 41, 90));
    // No day overflows.
    try std.testing.expectEqual(@as(?u32, null), nextBeatDay(std.math.maxInt(u32), 1, std.math.maxInt(u32)));
}

test "a beat reinforces, attrits or moves one lance between the sides, keeping each force's quality, BV and tons, and only while its forces allow" {
    // Decision B3.
    const Case = struct { effect: BeatEffect, side: ConflictSide, local: u8, strike: u8 };
    const cases = [_]Case{
        .{ .effect = .reinforce, .side = .aggressor, .local = 2, .strike = 4 },
        .{ .effect = .reinforce, .side = .defender, .local = 3, .strike = 3 },
        .{ .effect = .attrit, .side = .aggressor, .local = 2, .strike = 2 },
        .{ .effect = .attrit, .side = .defender, .local = 1, .strike = 3 },
        .{ .effect = .defect, .side = .aggressor, .local = 3, .strike = 2 },
        .{ .effect = .defect, .side = .defender, .local = 1, .strike = 4 },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ @tagName(case.effect), @tagName(case.side) });
        var c = offensiveForTest();
        c.local_force = .{ .lances = 2, .quality = .green, .lance_bv = 900, .lance_tons = 150 };
        c.strike_force = .{ .lances = 3, .quality = .veteran, .lance_bv = 1_200, .lance_tons = 220 };
        const before = c;
        try std.testing.expect(beatApplicable(&c, case.effect, case.side));
        applyBeat(&c, case.effect, case.side);
        try std.testing.expectEqual(case.local, c.local_force.lances);
        try std.testing.expectEqual(case.strike, c.strike_force.?.lances);
        inline for (.{ "quality", "lance_bv", "lance_tons" }) |field| {
            try std.testing.expectEqual(@field(before.local_force, field), @field(c.local_force, field));
            try std.testing.expectEqual(@field(before.strike_force.?, field), @field(c.strike_force.?, field));
        }
    }
    // The bounds: a one-lance force neither attrits nor defects; a
    // 255-lance force is not reinforced and takes no defector.
    var c = offensiveForTest();
    c.local_force.lances = 1;
    c.strike_force.?.lances = 255;
    try std.testing.expect(!beatApplicable(&c, .attrit, .defender));
    try std.testing.expect(!beatApplicable(&c, .defect, .defender));
    try std.testing.expect(beatApplicable(&c, .reinforce, .defender));
    try std.testing.expect(!beatApplicable(&c, .reinforce, .aggressor));
    try std.testing.expect(beatApplicable(&c, .attrit, .aggressor));
    try std.testing.expect(beatApplicable(&c, .defect, .aggressor));
    c.local_force.lances = 255;
    try std.testing.expect(!beatApplicable(&c, .defect, .aggressor));
    c.local_force.lances = 2;
    c.strike_force.?.lances = 2;
    try std.testing.expect(beatApplicable(&c, .attrit, .defender) and beatApplicable(&c, .defect, .defender));
    // A standing conflict has no beat.
    c.family = .standing;
    try std.testing.expect(!beatApplicable(&c, .reinforce, .defender));
}

test "a conflict's beat records are found by sequence, and its latest is the last appended" {
    const a: types.ConflictId = @enumFromInt(1);
    const b: types.ConflictId = @enumFromInt(2);
    const beats = [_]Beat{
        .{ .conflict = a, .seq = 1, .day = 60, .template_key = "garrison_losses", .text = "x" },
        .{ .conflict = b, .seq = 1, .day = 61, .template_key = "garrison_losses", .text = "y" },
        .{ .conflict = a, .seq = 2, .day = 85, .template_key = "supply_lines_cut", .text = "z" },
    };
    try std.testing.expectEqual(&beats[2], findBeat(&beats, a, 2).?);
    try std.testing.expectEqual(@as(?*const Beat, null), findBeat(&beats, b, 2));
    try std.testing.expectEqual(&beats[2], latestBeat(&beats, a).?);
    try std.testing.expectEqual(&beats[1], latestBeat(&beats, b).?);
    try std.testing.expectEqual(@as(?*const Beat, null), latestBeat(&beats, @enumFromInt(3)));
}

test "an offensive conflict's contracts fight from its strike day, a standing conflict's from arrival" {
    // docs/p5d-conflict-world-design.md §A "`strike_day` reached — Fighting
    // starts"; decision H1.
    var c = offensiveForTest();
    try std.testing.expectEqual(@as(?u32, 50), fightingFrom(&c));
    c.outcome = .defender_held;
    try std.testing.expectEqual(@as(?u32, 50), fightingFrom(&c));
    c.family = .standing;
    c.aggressor = null;
    c.strike_day = null;
    c.expires_day = null;
    c.outcome = null;
    try std.testing.expectEqual(@as(?u32, null), fightingFrom(&c));
}

test "a threat faces its parent's positions with its aggressor faction and strike force only while it is open" {
    // docs/p5d-conflict-world-design.md §E; decisions Q5, F4.
    var c = offensiveForTest();
    c.strike_force = .{ .lances = 3, .quality = .veteran, .lance_bv = 1_200, .lance_tons = 220 };
    for ([_]u32{ 10, 29, 30, 49 }) |day| try std.testing.expectEqual(@as(?Threat, null), threatFacing(&c, day));
    for ([_]u32{ 50, 90 }) |day| {
        const t = threatFacing(&c, day).?;
        try std.testing.expectEqualStrings("FWL", t.enemy_key);
        try std.testing.expectEqual(c.strike_force.?, t.force);
    }
    c.outcome = .defender_held;
    try std.testing.expectEqual(@as(?Threat, null), threatFacing(&c, 60));
    // A standing conflict threatens nothing.
    c.outcome = null;
    c.family = .standing;
    try std.testing.expectEqual(@as(?Threat, null), threatFacing(&c, 60));
}

test "a side's NPC position wants its company by the strike while the conflict prepares or is threatened, by the resolution once open, and offers none for the defender before discovery or a standing or resolved conflict; its kind follows the side and station day" {
    // Decisions R11b-D3, D13, D14, H2, H3, H4.
    var c = offensiveForTest();
    const Case = struct { day: u32, aggressor: ?u32, defender: ?u32 };
    const cases = [_]Case{
        .{ .day = 9, .aggressor = null, .defender = null },
        .{ .day = 10, .aggressor = 50, .defender = null },
        .{ .day = 29, .aggressor = 50, .defender = null },
        .{ .day = 30, .aggressor = 50, .defender = 50 },
        .{ .day = 49, .aggressor = 50, .defender = 50 },
        .{ .day = 50, .aggressor = 90, .defender = 90 },
        .{ .day = 89, .aggressor = 90, .defender = 90 },
    };
    for (cases) |case| {
        errdefer std.debug.print("day {d}\n", .{case.day});
        try std.testing.expectEqual(case.aggressor, hireStationDay(&c, .aggressor, case.day));
        try std.testing.expectEqual(case.defender, hireStationDay(&c, .defender, case.day));
    }
    try std.testing.expectEqual(@as(?HireKind, .recruitment), hireKind(&c, .aggressor, 50));
    try std.testing.expectEqual(@as(?HireKind, .defence), hireKind(&c, .defender, 50));
    try std.testing.expectEqual(@as(?HireKind, .escalation), hireKind(&c, .aggressor, 90));
    try std.testing.expectEqual(@as(?HireKind, .escalation), hireKind(&c, .defender, 90));
    try std.testing.expectEqual(@as(?HireKind, null), hireKind(&c, .defender, 70));
    try std.testing.expectEqual(@as(?HireKind, null), hireKind(&c, .aggressor, null));
    c.outcome = .aggressor_won;
    try std.testing.expectEqual(@as(?u32, null), hireStationDay(&c, .aggressor, 60));
    try std.testing.expectEqual(@as(?u32, null), hireStationDay(&c, .defender, 60));
    c.outcome = null;
    c.family = .standing;
    c.aggressor = null;
    c.strike_day = null;
    c.expires_day = null;
    c.strike_force = null;
    c.discovery_day = c.opened_day;
    for ([_]ConflictSide{ .aggressor, .defender }) |side| {
        try std.testing.expectEqual(@as(?u32, null), hireStationDay(&c, side, 60));
        try std.testing.expectEqual(@as(?HireKind, null), hireKind(&c, side, null));
    }
}

test "the losing side is the one whose share of the resolution chance is below half, neither at exactly half, its present companies counted and negative present BV as none" {
    // Decision H3: the resolution chance's own strength sum (E4, R11b-D10).
    const lance = struct {
        fn of(lances: u8, bv: i64) Force {
            return .{ .lances = lances, .quality = .regular, .lance_bv = bv, .lance_tons = 0 };
        }
    }.of;
    try std.testing.expectEqual(@as(?ConflictSide, .aggressor), losingSide(4_999));
    try std.testing.expectEqual(@as(?ConflictSide, null), losingSide(5_000));
    try std.testing.expectEqual(@as(?ConflictSide, .defender), losingSide(5_001));
    try std.testing.expectEqual(@as(?ConflictSide, .aggressor), losingSide(0));
    try std.testing.expectEqual(@as(?ConflictSide, .defender), losingSide(types.full_bp));
    // 1 000 strike against 2 000 local: the aggressor loses; 1 000 present
    // on its side evens it; 2 000 more turns it.
    try std.testing.expectEqual(@as(?ConflictSide, .aggressor), losingSide(aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 0, 0)));
    try std.testing.expectEqual(@as(?ConflictSide, null), losingSide(aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 1_000, 0)));
    try std.testing.expectEqual(@as(?ConflictSide, .defender), losingSide(aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), 3_000, 0)));
    // A negative present term counts as none.
    try std.testing.expectEqual(@as(?ConflictSide, .aggressor), losingSide(aggressorWinChanceBp(lance(1, 1_000), lance(1, 2_000), -3_000, 0)));
    try std.testing.expectEqual(@as(?ConflictSide, .defender), losingSide(aggressorWinChanceBp(lance(1, 3_000), lance(1, 2_000), 0, -3_000)));
}

test "discovery is the earlier of intelligence and detection, and an intelligence chief brings it forward" {
    const lead = tuning.politics.detection_lead_days;
    const cut = tuning.politics.intel_chief_cut_days;
    // Intelligence wins: 100 + 20 is before 200 − lead.
    try std.testing.expectEqual(@as(u32, 120), discoveryDay(100, 20, 0, 200));
    // Detection wins: 100 + 90 is after 150 − lead.
    try std.testing.expectEqual(@as(u32, 150 - lead), discoveryDay(100, 90, 0, 150));
    // Rule 71: one plan, with and without a chief on the defender's side.
    // The chief's side learns `intel_chief_cut_days` sooner while
    // intelligence wins, and no sooner once detection already does.
    const without = discoveryDay(100, 20, 0, 200);
    const with = discoveryDay(100, 20, cut, 200);
    try std.testing.expectEqual(without - cut, with);
    try std.testing.expectEqual(discoveryDay(100, 90, 0, 150), discoveryDay(100, 90 + cut, cut, 150));
}

test "the local force gains a lance per security step, toward zero, and keeps at least one" {
    const per: i16 = @intCast(tuning.politics.local_force_security_per_lance);
    try std.testing.expectEqual(@as(u8, 3), localForceLances(3, 0));
    try std.testing.expectEqual(@as(u8, 3), localForceLances(3, per - 1));
    try std.testing.expectEqual(@as(u8, 4), localForceLances(3, per));
    try std.testing.expectEqual(@as(u8, 3), localForceLances(3, -(per - 1)));
    // The world-state range is ±100 (`world_state.world_min`, `world_max`).
    try std.testing.expectEqual(@as(u8, 3 + @as(u8, @intCast(@divTrunc(100, per)))), localForceLances(3, 100));
    try std.testing.expectEqual(@as(u8, @intCast(@max(1, 3 - @divTrunc(100, per)))), localForceLances(3, -100));
    try std.testing.expectEqual(@as(u8, 1), localForceLances(1, -100));
    try std.testing.expectEqual(@as(u8, 1), localForceLances(1, 0));
}
