//! The after-action record renderer (Stage 12G): turns a `BattleReport`
//! into the `[AAR]` lines the campaign log carries. Record types now live
//! in `domain/battle_report.zig`; rendering stays here because it uses
//! sim-level imports (`medical`, `part`).
//!
//! A report **outlives the hulls and the people it names**: a wreck left
//! on the field is struck off the books the same day and a KIA
//! pilot leaves the roster. So the names it shows are captured at
//! resolution time rather than looked up later — a rank earned next year
//! must not rewrite last year's AAR.
//!
//! Rule 33: nothing here emits markup. `gs.log` text is domain data; the
//! screens colour it in `queries`.
//!
//! MekHQ counterpart: the scenario resolution step after a battle writes
//! campaign-report entries (MekHQ keeps the narrative only; this module
//! renders the structured record into `[AAR]` prose). See docs/mekhq-map.md.

const std = @import("std");
const battle_report = @import("../domain/battle_report.zig");
const battle_phase = @import("../domain/battle_phase.zig");
const BattleReport = battle_report.BattleReport;
const HullHit = battle_report.HullHit;
const SlotResult = battle_report.SlotResult;
const part_mod = @import("../domain/part.zig");
const medical = @import("medical.zig");
const operations_m = @import("operations.zig");

test "terminal artillery and mixed captured hull losses are truthful in narrative and both views" {
    const GameState = @import("state.zig").GameState;
    const queries = @import("queries.zig");
    const table = @import("table.zig");
    const combat = @import("../domain/artillery_combat.zig");
    const digest = @import("digest.zig");
    const hulls = [_]HullHit{.{ .unit = @enumFromInt(1), .chassis_key = "LCT-1V", .chassis_name = "Locust", .armor_before = 20, .armor_after = 0, .destroyed = true, .lost = true, .crew = .{ .fate = .missing } }};
    for ([_]struct { held: bool, damage: combat.DamageOutcome, ordinary: bool, missing: u32 }{
        .{ .held = true, .damage = .permanently_destroyed, .ordinary = false, .missing = 0 },
        .{ .held = false, .damage = .scuttled, .ordinary = false, .missing = 2 },
        .{ .held = false, .damage = .scuttled, .ordinary = true, .missing = 3 },
    }) |case| {
        var gs = GameState.init(std.testing.allocator, .{});
        defer gs.deinit();
        const r: BattleReport = .{
            .id = @enumFromInt(1),
            .day = 0,
            .contract = @enumFromInt(1),
            .company = .none,
            .kind = "recon raid",
            .enemy_key = "DC",
            .scenario = "",
            .terrain = "",
            .weather = "",
            .outcome = if (case.held) .victory else .defeat,
            .held_field = case.held,
            .lost_hulls = 1 + @as(u32, @intFromBool(case.ordinary)),
            .missing = case.missing,
            .hulls = if (case.ordinary) &hulls else &.{},
            .artillery = .{
                .formation = @enumFromInt(1),
                .hull = @enumFromInt(1),
                .catalogue_key = "LT-MOB-25",
                .catalogue_name = "Mobile Long Tom",
                .damage = case.damage,
                .slots_before = @splat(.{}),
                .slots_after = @splat(.{}),
                .rounds_before = @splat(0),
                .rounds_after = @splat(0),
                .armor_before = 100,
                .armor_after = 0,
            },
        };
        try gs.battle_reports.record(gs.allocator(), r);
        const before = digest.stateHash(&gs);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const al = arena.allocator();
        const narrative = try render(al, &r);
        const view = (try queries.afterAction(al, &gs, r.id)).?;
        const flat = (try queries.battleReport(al, &gs, r.id)).?;
        for ([_][]const []const u8{ narrative, view.fight, view.flat, flat }) |lines| {
            var captured = false;
            var terminal = false;
            var missing = false;
            for (lines) |shown| {
                const line = if (lines.ptr == narrative.ptr) shown else try table.plainText(al, shown);
                if (std.mem.indexOf(u8, line, "left to DC") != null) {
                    try std.testing.expect(std.mem.indexOf(u8, line, "1 hull left to DC") != null);
                    captured = true;
                }
                if (std.mem.indexOf(u8, line, @tagName(case.damage)) != null) terminal = true;
                if (std.mem.indexOf(u8, line, "people missing") != null) {
                    try std.testing.expect(std.mem.indexOf(u8, line, try std.fmt.allocPrint(al, "{d} people missing", .{case.missing})) != null);
                    missing = true;
                }
                try std.testing.expect(std.mem.indexOf(u8, line, "pilot(s) missing") == null);
                if (case.held) try std.testing.expect(std.mem.indexOf(u8, line, "field lost") == null);
            }
            try std.testing.expectEqual(case.ordinary, captured);
            try std.testing.expect(terminal);
            try std.testing.expectEqual(case.missing > 0, missing);
        }
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
}

/// The `[AAR]` lines for a report, in log order. The one place a battle
/// becomes prose: `battle.zig` logs what this returns and nothing else, so
/// a field added above shows up in the narrative by changing one function.
pub fn render(alloc: std.mem.Allocator, r: *const BattleReport) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    if (r.conceded) {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR] {s}: no combat-effective units — objective conceded{s}{s}", .{
            r.kind,
            if (r.opposing_company != .none) " to " else "",
            try opponentText(alloc, r),
        }));
        try out.appendSlice(alloc, try artilleryLines(alloc, r));
        return out.toOwnedSlice(alloc);
    }

    try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR] {s} vs {s}{s} — {s} on {s}, {s}: {s} — power {d} vs {d} (recon {d}, fatigue {d}, morale {d}{s}{s}{s}){s}{s}{s}{s}", .{
        r.kind,                                                                                                                                                            r.enemy_key,                                                  if (r.opposing_company != .none) try std.fmt.allocPrint(alloc, " ({s})", .{try opponentText(alloc, r)}) else "",
        r.scenario,                                                                                                                                                        r.terrain,                                                    r.weather,
        @tagName(r.outcome),                                                                                                                                               r.player_power,                                               r.enemy_power,
        r.recon_quality,                                                                                                                                                   r.avg_fatigue,                                                r.avg_morale,
        if (r.conditions_mod != 0) try std.fmt.allocPrint(alloc, ", conditions {s}{d} to the roll", .{ if (r.conditions_mod > 0) "+" else "", r.conditions_mod }) else "", if (r.close_terrain) ", close terrain caps the odds" else "", if (r.air_grounded) ", fighters grounded" else "",
        if (r.convoy_hit) " · the convoy was hit — support train damaged" else "",
        if (r.roe == .standard) "" else try std.fmt.allocPrint(alloc, " · ROE {s}{s}{s}", .{ @tagName(r.roe), if (r.roe_overridden) " (integrated command)" else "", if (r.withdrew) " — withdrew from a draw, field given up" else "" }),
        if (r.edge_spent_by.len > 0) try std.fmt.allocPrint(alloc, " · {s} spent Edge to re-roll a lost engagement", .{r.edge_spent_by}) else "",
        if (r.operation.len > 0) try std.fmt.allocPrint(alloc, " · operation: {s}{s}{s}{s}", .{
            r.operation,
            if (r.operation_intent) |intent| try std.fmt.allocPrint(alloc, " (intent: {s} — {s})", .{
                intent.label(),
                if (operations_m.operationSucceeded(intent, operations_m.combatBand(r.outcome))) "mission success" else "mission failed",
            }) else "",
            if (r.operation_tempo) |tempo| try std.fmt.allocPrint(alloc, " [tempo: {s}]", .{tempo.label()}) else "",
            if (r.operation_interventions.len > 0) try std.fmt.allocPrint(alloc, " [interventions: {s}]", .{r.operation_interventions}) else "",
        }) else "",
    }));

    for (r.phases) |p| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   {s}", .{try phaseText(alloc, p)}));
    const decisive_fought = for (r.phases) |p| {
        if (p.phase == .decisive) break true;
    } else false;
    for (r.levers) |l| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   {s}", .{try leverText(alloc, l, decisive_fought)}));

    try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   losses: {d} hit / {d} destroyed, {d} wounded, {d} KIA | enemy losses {d} BV ≈ {d} kill{s} credited{s} | salvage {d} BV claimed | comp {d} | score {d}", .{
        r.hits_taken,         r.destroyed,        r.wounded,                              r.kia,
        r.enemy_destroyed_bv, r.kills_credited,   if (r.kills_credited == 1) "" else "s", if (r.prisoners > 0) try std.fmt.allocPrint(alloc, ", {d} prisoner{s} taken (inbox)", .{ r.prisoners, if (r.prisoners == 1) "" else "s" }) else "",
        r.salvage.claimed_bv, r.battle_loss_comp, r.score_after,
    }));

    try out.appendSlice(alloc, try artilleryLines(alloc, r));

    for (r.hulls) |*h| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   #{d} {s} {s}: {s}armor {d}%→{d}%{s}{s}{s}{s}", .{
            @intFromEnum(h.unit),                                                h.chassis_key, h.chassis_name,
            if (h.destroyed) try std.fmt.allocPrint(alloc, "DESTROYED ({s}) · ", .{h.cause.label()}) else "",
            h.armor_before,                                                      h.armor_after,
            if (h.slot) |sk| try std.fmt.allocPrint(alloc, " · {s} ({s}) {s}{s}", .{ sk, h.slot_part, h.slot_result.label(), try recoveryText(alloc, h) }) else try recoveryText(alloc, h),
            if (h.crew.untouched()) "" else " · ",
            if (h.crew.untouched()) "" else try crewText(alloc, h, r.enemy_key),
            if (h.armorOnly()) " · armor only" else "",
        }));
    }

    if (r.salvage.items.len > 0) {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   salvage: {s}{s}", .{
            r.salvage.items,
            if (r.salvage.liaison_cut > 0) try std.fmt.allocPrint(alloc, " (the employer's liaison claimed {d} BV under {s} command rights)", .{ r.salvage.liaison_cut, r.command_rights }) else "",
        }));
    } else if (r.held_field) {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   salvage: field held, nothing worth hauling ({d} BV destroyed, {d} haulable, {d}% rights)", .{ r.enemy_destroyed_bv, r.salvage.haulable_bv, r.salvage_pct }));
    } else {
        try out.append(alloc, "[AAR]   salvage: none — the field was not held");
    }

    try out.appendSlice(alloc, try fieldLossLines(alloc, r));

    // Per-lance task results (P4e). One line per assigned lance.
    for (r.tasks) |lt| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   task {s}: {s} — {s}", .{
            lt.task.label(),
            lt.lance_name,
            lt.note,
        }));
    }

    var spent: std.ArrayListUnmanaged(u8) = .empty;
    var left: std.ArrayListUnmanaged(u8) = .empty;
    for (r.ammo, 0..) |a, i| {
        if (i > 0) {
            try spent.appendSlice(alloc, ", ");
            try left.appendSlice(alloc, ", ");
        }
        try spent.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}t {s}", .{ a.burned, part_mod.munitionLabel(a.key) }));
        try left.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}t {s}", .{ a.left, part_mod.munitionLabel(a.key) }));
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   expended: {s} | {d} mounts silenced (dry) | left in the trucks: {s}, {d}t armor", .{
        spent.items, r.silenced_mounts, left.items, r.armor_left,
    }));

    return out.toOwnedSlice(alloc);
}

/// Who was met, in words, as the AAR headline, the concession line and the
/// after-action sheet name it (ARCHITECTURE.md §7 "Who the enemy is"):
/// "Hale's Lancers" for the merc company met, with ", ROE hold" when its
/// line fought under an ROE other than standard (decision W3), and ",
/// rival Kerensky Raiders standing +3" when a rival on the contract names
/// it, the standing change it took; "" when no company was met, so a report
/// without one reads as it always has. Captured names, no markup.
pub fn opponentText(alloc: std.mem.Allocator, r: *const BattleReport) ![]const u8 {
    if (r.opposing_company == .none) return "";
    if (r.rival == .none and r.opposing_roe == .standard) return r.opposing_name;
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{
        r.opposing_name,
        if (r.opposing_roe == .standard) "" else try std.fmt.allocPrint(alloc, ", ROE {s}", .{@tagName(r.opposing_roe)}),
        if (r.rival == .none) "" else try std.fmt.allocPrint(alloc, ", rival {s} standing {s}{d}", .{
            r.rival_name,
            if (r.rival_standing_delta > 0) "+" else "",
            r.rival_standing_delta,
        }),
    });
}

/// One fought phase in words: the phase, the order given at it, its margin
/// and die-free modifiers where a roll decided it, and the hits it added.
/// "decisive — press on: margin +2 (ratio +1, conditions +0, ROE standard
/// +0, enemy ROE -1, momentum -1), 2 hits"; the enemy ROE term shows only
/// on a phase that carries one. The AAR and the after-action sheet both use it.
pub fn phaseText(alloc: std.mem.Allocator, p: battle_phase.PhaseRecord) ![]const u8 {
    const sign = struct {
        fn of(v: i32) []const u8 {
            return if (v >= 0) "+" else "";
        }
    };
    const rolled = switch (p.phase) {
        .contact, .decisive => true,
        .pursuit => p.order == .pursue,
        .withdrawal => p.order == .cover_recovery,
    };
    const hits = try std.fmt.allocPrint(alloc, "{d} hit{s}", .{ p.hits, if (p.hits == 1) "" else "s" });
    if (!rolled) return std.fmt.allocPrint(alloc, "{s} — {s}: {s}", .{ p.phase.label(), p.order.label(), switch (p.phase) {
        .withdrawal => "the field given up, no further hits",
        else => "the battle ends as it stands",
    } });
    if (p.phase == .pursuit or p.phase == .withdrawal) return std.fmt.allocPrint(alloc, "{s} — {s}: margin {s}{d}, {s}", .{ p.phase.label(), p.order.label(), sign.of(p.margin), p.margin, hits });
    const enemy_roe = if (p.enemy_roe_roll != 0) try std.fmt.allocPrint(alloc, ", enemy ROE {s}{d}", .{ sign.of(p.enemy_roe_roll), p.enemy_roe_roll }) else "";
    const momentum = if (p.phase == .decisive) try std.fmt.allocPrint(alloc, ", momentum {s}{d}{s}", .{ sign.of(p.momentum), p.momentum, if (p.lever_mod != 0) try std.fmt.allocPrint(alloc, ", levers {s}{d}", .{ sign.of(p.lever_mod), p.lever_mod }) else "" }) else "";
    return std.fmt.allocPrint(alloc, "{s} — {s}: margin {s}{d} (ratio {s}{d}, conditions {s}{d}, ROE {s} {s}{d}{s}{s}), {s}", .{
        p.phase.label(),        p.order.label(),     sign.of(p.margin),       p.margin,
        sign.of(p.ratio_bonus), p.ratio_bonus,       sign.of(p.scenario_mod), p.scenario_mod,
        @tagName(p.roe),        sign.of(p.roe_roll), p.roe_roll,              enemy_roe,
        momentum,               hits,
    });
}

/// One contact-pause lever in words: the order, what it cost and what it did
/// to the decisive roll, or that the battle ended before the decisive phase
/// it was pulled for. "contact pause — call reinforce: 2 capacity, decisive
/// roll +2".
pub fn leverText(alloc: std.mem.Allocator, l: battle_report.BattleLever, decisive_fought: bool) ![]const u8 {
    const order = l.lever.order();
    const cost = if (l.cost > 0) try std.fmt.allocPrint(alloc, "{d} capacity, ", .{l.cost}) else "";
    const effect = if (!decisive_fought)
        "the field given up before the decisive phase it was for"
    else
        try std.fmt.allocPrint(alloc, "decisive roll {s}{d}{s}", .{ if (l.roll_mod >= 0) "+" else "", l.roll_mod, if (order == .commit_reserve) ", the reserve's clamp on a lost fight given up" else "" });
    return std.fmt.allocPrint(alloc, "contact pause — {s}: {s}{s}", .{ order.label(), cost, effect });
}

/// Conventional lost hulls alone are enemy-held; terminal artillery has its own
/// typed damage narrative. Missing people include ordinary and artillery crew.
/// Source: artillery combat design, Recovery and existing views. Caller owns memory.
pub fn fieldLossLines(alloc: std.mem.Allocator, r: *const BattleReport) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var captured: usize = 0;
    for (r.hulls) |h| captured += @intFromBool(h.lost);
    if (captured > 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   field lost: {d} hull{s} left to {s}{s} — battle-loss comp covers {d}% under the terms", .{
        captured,                                                                                                                                                            if (captured == 1) "" else "s", r.enemy_key,
        if (r.artillery == null and r.missing > 0) try std.fmt.allocPrint(alloc, ", {d} pilot{s} missing (inbox)", .{ r.missing, if (r.missing == 1) "" else "s" }) else "", r.battle_loss_pct,
    }));
    if (r.artillery != null and r.missing > 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   {d} people missing (inbox)", .{r.missing}));
    return out.toOwnedSlice(alloc);
}

/// Recorded artillery detail shared by plain narrative and existing query panes.
/// Captured names remain plain data; markup consumers escape every returned line.
/// Source: artillery combat design, Records and existing views. Caller owns memory.
pub fn artilleryLines(alloc: std.mem.Allocator, r: *const BattleReport) ![]const []const u8 {
    const a = r.artillery orelse return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery #{d} {s}: {s}{s} · {s} · armor {d}%→{d}%", .{
        @intFromEnum(a.formation),                           a.catalogue_name,
        if (a.fire == .not_fired) "no fire: " else "salvo ", if (a.fire == .not_fired) @tagName(a.no_fire) else @tagName(a.fire),
        @tagName(a.damage),                                  a.armor_before,
        a.armor_after,
    }));
    if (a.readiness) |reason| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery unavailable: {s} · physically present: {s}", .{ @tagName(reason), if (a.physical_participation) "yes" else "no" }));
    if (a.accuracy_roll) |roll| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery accuracy {d} vs {d} · enemy power {d}−{d}={d} (temporary suppression)", .{ roll, a.target.?, a.enemy_power_before.?, a.suppressed_power, a.enemy_power_after.? }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery rounds: Long Tom {d} before / {d} fired / {d} lost / {d} left; MG {d} before / {d} fired / {d} lost / {d} left · compensation basis {d}", .{
        a.rounds_before[0], a.fired_rounds[0], a.lost_rounds[0], a.rounds_after[0], a.rounds_before[1], a.fired_rounds[1], a.lost_rounds[1], a.rounds_after[1], a.compensation_basis,
    }));
    if (a.exposure_percent) |pct| try out.append(alloc, if (a.exposure_roll) |roll|
        try std.fmt.allocPrint(alloc, "[AAR]   artillery exposure {d}% · roll {d}{s}", .{ pct, roll, if (a.severity) |severity| try std.fmt.allocPrint(alloc, " · severity {d}", .{severity}) else " · no hit" })
    else
        try std.fmt.allocPrint(alloc, "[AAR]   artillery exposure {d}% · no roll", .{pct}));
    if (a.recovery) |roll| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery recovery {d} vs {d}: {s}", .{ roll.roll, roll.target, @tagName(a.damage) }));
    if (a.struck_slot) |slot| try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery slot {s}: {s}→{s}", .{ @tagName(slot), @tagName(a.slots_before[@intFromEnum(slot)].condition), @tagName(a.slots_after[@intFromEnum(slot)].condition) }));
    for (a.seats) |seat| {
        if (seat.person == .none) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[AAR]   artillery {s}: {s} · {s}{s}{s}{s}", .{
            @tagName(seat.seat), seat.name, @tagName(seat.outcome.fate),
            if (seat.outcome.wound) |w| try std.fmt.allocPrint(alloc, " · wounded ({s} {s})", .{ medical.severityLabel(w.severity), @tagName(w.location) }) else "",
            if (seat.escape) |roll| try std.fmt.allocPrint(alloc, " · escape {d} vs {d}", .{ roll.roll, roll.target }) else "",
            if (seat.xp_participation) " · battle XP" else "",
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// " · field lost · recovery 6 vs 7 — LEFT TO THE ENEMY".
fn recoveryText(alloc: std.mem.Allocator, h: *const HullHit) ![]const u8 {
    const rec = h.recovery orelse return "";
    return try std.fmt.allocPrint(alloc, " · field lost · recovery {d} vs {d} — {s}", .{ rec.roll, rec.target, if (h.lost) "LEFT TO THE ENEMY" else "dragged off" });
}

/// "Lori Kalmar wounded (serious torso)" / "… KIA" / "… MIA (held by DC)",
/// and the wounded-then-taken pair joined with "; ". The one place a
/// `CrewOutcome` becomes words.
fn crewText(alloc: std.mem.Allocator, h: *const HullHit, enemy_key: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (h.crew.wound) |w| {
        try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} wounded ({s} {s}{s})", .{ h.crew_name, medical.severityLabel(w.severity), @tagName(w.location), if (w.permanent) ", permanent" else "" }));
    }
    switch (h.crew.fate) {
        .unhurt => {},
        .kia => try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} KIA", .{h.crew_name})),
        .missing => {
            if (out.items.len > 0) try out.appendSlice(alloc, "; ");
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} MIA (held by {s})", .{ h.crew_name, enemy_key }));
        },
    }
    return out.items;
}

test "render turns a report into the AAR lines, with no markup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const hulls = [_]HullHit{
        .{ .unit = @enumFromInt(14), .chassis_key = "SHD-2H", .chassis_name = "Shadow Hawk", .armor_before = 78, .armor_after = 31, .slot = "RT", .slot_part = "actuator", .slot_result = .destroyed },
        .{ .unit = @enumFromInt(17), .chassis_key = "LCT-1V", .chassis_name = "Locust", .armor_before = 44, .armor_after = 0, .destroyed = true, .cause = .ammo, .crew_name = "Cpl Petrov", .crew = .{ .fate = .kia } },
    };
    const ammo = [_]battle_report.AmmoLine{.{ .key = "ammo_lrm", .burned = 9, .left = 2 }};
    const r: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 412,
        .contract = @enumFromInt(3),
        .company = @enumFromInt(1),
        .kind = "objective raid",
        .enemy_key = "DC",
        .scenario = "breakthrough",
        .terrain = "urban",
        .weather = "clear",
        .outcome = .victory,
        .held_field = true,
        .player_power = 1840,
        .enemy_power = 1610,
        .hits_taken = 2,
        .destroyed = 1,
        .kia = 1,
        .enemy_destroyed_bv = 900,
        .kills_credited = 1,
        .hulls = &hulls,
        .ammo = &ammo,
        .silenced_mounts = 2,
        .armor_left = 7,
        .salvage = .{ .claimed_bv = 450, .items = "wreck #31 CN9-A Centurion" },
    };
    const lines = try render(al, &r);

    // Header, losses, one line per hull, salvage, ammo. No "field lost"
    // line: nothing was left behind.
    try std.testing.expectEqual(@as(usize, 6), lines.len);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "victory — power 1840 vs 1610") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[1], "1 kill credited") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[2], "#14 SHD-2H Shadow Hawk: armor 78%→31% · RT (actuator) destroyed") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[3], "DESTROYED (ammunition explosion)") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[3], "Cpl Petrov KIA") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[4], "salvage: wreck #31") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[5], "9t LRM") != null);

    // Rule 33: the sim never emits markup — the screens colour the line.
    for (lines) |l| try std.testing.expect(std.mem.indexOfScalar(u8, l, '{') == null);
}

test "render includes a vehicle hull line from the shared report record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hulls = [_]HullHit{.{ .unit = @enumFromInt(9), .chassis_key = "SCP-1N", .chassis_name = "Scorpion", .armor_before = 100, .armor_after = 65, .slot = "turret.ac5", .slot_part = "ac5", .slot_result = .damaged }};
    const report: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 1,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "recon raid",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .hulls = &hulls,
    };
    const lines = try render(arena.allocator(), &report);
    var found = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "#9 SCP-1N Scorpion: armor 100%→65%") != null) found = true;
    }
    try std.testing.expect(found);
}

test "render includes a fighter hull line from the shared report record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hulls = [_]HullHit{.{ .unit = @enumFromInt(10), .chassis_key = "SPR-H5", .chassis_name = "Sparrowhawk", .armor_before = 100, .armor_after = 65, .slot = "nose.mlas.1", .slot_part = "mlas", .slot_result = .damaged, .crew_name = "Lt Vance", .crew = .{ .fate = .kia } }};
    const report: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 1,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "recon raid",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .hulls = &hulls,
    };
    const lines = try render(arena.allocator(), &report);
    var found = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "#10 SPR-H5 Sparrowhawk: armor 100%→65% · nose.mlas.1 (mlas) damaged · Lt Vance KIA") != null) found = true;
    }
    try std.testing.expect(found);
}

test "a conceded objective renders one line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 1,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "",
        .terrain = "",
        .weather = "",
        .outcome = .defeat,
        .conceded = true,
    };
    const lines = try render(arena.allocator(), &r);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expect(std.mem.endsWith(u8, lines[0], "no combat-effective units — objective conceded"));
}

test "the AAR headline names the company met and the rival with its standing change, the company alone without a rival, and the concession line whom it conceded to" {
    // ARCHITECTURE.md §7 "Who the enemy is"; a report that met nobody
    // renders as it always has (the tests above).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const base: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 1,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "recon raid",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
    };
    var met = base;
    met.opposing_company = @enumFromInt(4);
    met.opposing_name = "Hale's Lancers";
    var rival = met;
    rival.rival = @enumFromInt(2);
    rival.rival_name = "Kell Raiders";
    rival.rival_standing_delta = 3;
    var lost = rival;
    lost.rival_standing_delta = -6;
    const plain = (try render(al, &base))[0];
    try std.testing.expect(std.mem.startsWith(u8, plain, "[AAR] recon raid vs DC — probe on open"));
    try std.testing.expect(std.mem.startsWith(u8, (try render(al, &met))[0], "[AAR] recon raid vs DC (Hale's Lancers) — probe on open"));
    try std.testing.expect(std.mem.startsWith(u8, (try render(al, &rival))[0], "[AAR] recon raid vs DC (Hale's Lancers, rival Kell Raiders standing +3) — probe on open"));
    try std.testing.expect(std.mem.indexOf(u8, (try render(al, &lost))[0], "rival Kell Raiders standing -6)") != null);
    // Only the headline changes.
    const plain_lines = try render(al, &base);
    const rival_lines = try render(al, &rival);
    try std.testing.expectEqual(plain_lines.len, rival_lines.len);
    for (plain_lines[1..], rival_lines[1..]) |a, b| try std.testing.expectEqualStrings(a, b);

    var conceded = rival;
    conceded.conceded = true;
    conceded.outcome = .defeat;
    conceded.rival_standing_delta = -3;
    try std.testing.expectEqualStrings("[AAR] recon raid: no combat-effective units — objective conceded to Hale's Lancers, rival Kell Raiders standing -3", (try render(al, &conceded))[0]);
    var conceded_plain = base;
    conceded_plain.conceded = true;
    try std.testing.expectEqualStrings("[AAR] recon raid: no combat-effective units — objective conceded", (try render(al, &conceded_plain))[0]);
}

test "the AAR names a company's ROE beside it and each rolled phase's enemy ROE term when it is not standard, and reads as before when it is" {
    // ARCHITECTURE.md §7 "The enemy line"; docs/p5d-conflict-world-design.md
    // decision W3.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const standard_phases = [_]battle_phase.PhaseRecord{
        .{ .phase = .contact, .order = .engage, .roe = .standard, .ratio_bonus = 1, .margin = 1, .hits = 1 },
        .{ .phase = .decisive, .order = .press_on, .roe = .standard, .ratio_bonus = 1, .momentum = 0, .margin = 2, .hits = 1 },
        .{ .phase = .pursuit, .order = .consolidate, .roe = .standard },
    };
    var hold_phases = standard_phases;
    hold_phases[0].enemy_roe_roll = -1;
    hold_phases[1].enemy_roe_roll = -1;
    const base: BattleReport = .{
        .id = @enumFromInt(1),
        .day = 1,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "recon raid",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .held_field = true,
        .opposing_company = @enumFromInt(4),
        .opposing_name = "Hale's Lancers",
        .phases = &standard_phases,
    };
    var hold = base;
    hold.opposing_roe = .hold;
    hold.phases = &hold_phases;
    var cautious_rival = base;
    cautious_rival.opposing_roe = .cautious;
    cautious_rival.rival = @enumFromInt(2);
    cautious_rival.rival_name = "Kell Raiders";
    cautious_rival.rival_standing_delta = 3;
    try std.testing.expectEqualStrings("Hale's Lancers", try opponentText(al, &base));
    try std.testing.expectEqualStrings("Hale's Lancers, ROE hold", try opponentText(al, &hold));
    try std.testing.expectEqualStrings("Hale's Lancers, ROE cautious, rival Kell Raiders standing +3", try opponentText(al, &cautious_rival));
    try std.testing.expect(std.mem.startsWith(u8, (try render(al, &hold))[0], "[AAR] recon raid vs DC (Hale's Lancers, ROE hold) — probe on open"));
    // The term shows on the contact and decisive lines, where it was rolled.
    try std.testing.expectEqualStrings("contact — engage: margin +1 (ratio +1, conditions +0, ROE standard +0, enemy ROE -1), 1 hit", try phaseText(al, hold_phases[0]));
    try std.testing.expectEqualStrings("decisive — press on: margin +2 (ratio +1, conditions +0, ROE standard +0, enemy ROE -1, momentum +0), 1 hit", try phaseText(al, hold_phases[1]));
    try std.testing.expectEqualStrings("contact — engage: margin +1 (ratio +1, conditions +0, ROE standard +0), 1 hit", try phaseText(al, standard_phases[0]));
    // A standard company's report names no ROE beside the company and no
    // term on any line.
    const standard_lines = try render(al, &base);
    const hold_lines = try render(al, &hold);
    try std.testing.expectEqual(standard_lines.len, hold_lines.len);
    for (standard_lines) |line| {
        try std.testing.expect(std.mem.indexOf(u8, line, "enemy ROE") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "Lancers, ROE") == null);
    }
    try std.testing.expectEqualStrings(standard_lines[3], hold_lines[3]);
}

test "render: operation name appears in the AAR header when set" {
    // F3: consumer test — render must include the operation name in the
    // header line when BattleReport.operation is non-empty (rule 20).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ammo = [_]battle_report.AmmoLine{.{ .key = "ammo_lrm", .burned = 0, .left = 0 }};
    const r: BattleReport = .{
        .id = @enumFromInt(2),
        .day = 10,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .defeat,
        .operation = "Repel Probe",
        .ammo = &ammo,
    };
    const lines = try render(arena.allocator(), &r);
    // Header line (lines[0]) must contain the operation name.
    try std.testing.expect(lines.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "Repel Probe") != null);

    // When operation_tempo is set, the label appears in the header.
    const r_tempo: BattleReport = .{
        .id = @enumFromInt(6),
        .day = 15,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .operation = "Repel Probe",
        .operation_tempo = .recon,
        .ammo = &ammo,
    };
    const lines_tempo = try render(arena.allocator(), &r_tempo);
    try std.testing.expect(lines_tempo.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines_tempo[0], "[tempo: recon]") != null);
}

test "render: intent and success verdict appear in the AAR header when operation_intent is set" {
    // Rule 20 consumer test: render calls operationSucceeded and shows the verdict.
    // docs/p4-operations-design.md §6.
    const operation = @import("../domain/operation.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ammo = [_]battle_report.AmmoLine{.{ .key = "ammo_lrm", .burned = 0, .left = 0 }};
    // secure_objective + victory => "mission success"
    const r_ok: BattleReport = .{
        .id = @enumFromInt(3),
        .day = 11,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .operation = "Repel Probe",
        .operation_intent = .secure_objective,
        .ammo = &ammo,
    };
    const lines_ok = try render(arena.allocator(), &r_ok);
    try std.testing.expect(lines_ok.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines_ok[0], "intent: secure objective") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines_ok[0], "mission success") != null);

    // preserve_force + rout => "mission failed"
    const r_fail: BattleReport = .{
        .id = @enumFromInt(4),
        .day = 12,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .rout,
        .operation = "Repel Probe",
        .operation_intent = .preserve_force,
        .ammo = &ammo,
    };
    _ = operation;
    const lines_fail = try render(arena.allocator(), &r_fail);
    try std.testing.expect(lines_fail.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, lines_fail[0], "intent: preserve force") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines_fail[0], "mission failed") != null);
}

test "render: per-lance task lines appear in AAR for each assigned task (P4e)" {
    // Consumer test: render must produce one [AAR] task line per entry in report.tasks.
    const operation = @import("../domain/operation.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ammo = [_]battle_report.AmmoLine{.{ .key = "ammo_lrm", .burned = 0, .left = 0 }};
    const tasks = [_]battle_report.TaskedLance{
        .{ .lance = @enumFromInt(1), .lance_name = "Alpha Lance", .task = .main_effort, .succeeded = true, .note = "led the advance" },
        .{ .lance = @enumFromInt(2), .lance_name = "Beta Lance", .task = .reserve, .succeeded = false, .note = "line broke before reserve could act" },
    };
    const r: BattleReport = .{
        .id = @enumFromInt(5),
        .day = 20,
        .contract = @enumFromInt(1),
        .company = @enumFromInt(1),
        .kind = "garrison duty",
        .enemy_key = "DC",
        .scenario = "probe",
        .terrain = "open",
        .weather = "clear",
        .outcome = .victory,
        .tasks = &tasks,
        .ammo = &ammo,
    };
    _ = operation;
    const lines = try render(arena.allocator(), &r);
    // There must be two task lines.
    var task_lines: u32 = 0;
    for (lines) |line| if (std.mem.indexOf(u8, line, "[AAR]   task ") != null) {
        task_lines += 1;
    };
    try std.testing.expectEqual(@as(u32, 2), task_lines);
    // The first task line must mention the task label and lance name.
    var found_main = false;
    var found_note = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "main effort") != null and std.mem.indexOf(u8, line, "Alpha Lance") != null) found_main = true;
        if (std.mem.indexOf(u8, line, "led the advance") != null) found_note = true;
    }
    try std.testing.expect(found_main);
    try std.testing.expect(found_note);
}
