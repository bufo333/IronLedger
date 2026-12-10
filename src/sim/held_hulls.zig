//! Hull custody: enemy capture and recovery, sale, stripping and cold storage (ARCH section 4, section 9.8).
//! MekHQ counterpart: battle salvage and hull recovery (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const unit_mod = @import("../domain/unit.zig");
const hull_instance_mod = @import("../domain/hull_instance.zig");
const chassis_mod = @import("../domain/chassis.zig");
const posture = @import("posture.zig");
const market_mod = @import("../econ/market.zig");
const commands = @import("commands.zig");

/// The enemy dragged this hull off a field we lost: it leaves
/// the books exactly as `removeUnit` would — no bill, no bay, no
/// lance, invisible to every walker over `units` — but the hull
/// itself is kept in `held_hulls`, because a recovery raid can win it
/// back. The crew slots are cleared: our
/// people are not in it any more, whatever became of them.
pub fn holdUnit(gs: *GameState, unit_id: types.UnitId, by: []const u8, battle: types.BattleId) !void {
    // -- prepare: reserve capacity in the destination --
    try gs.held_hulls.ensureUnusedCapacity(gs.allocator(), 1);

    // -- commit: no allocation can fail past this point --
    gs.detachUnit(unit_id);
    var entry = gs.units.fetchOrderedRemove(unit_id) orelse return;
    const from_force = entry.value.force;
    entry.value.force = .none;
    entry.value.pilot = .none;
    entry.value.tech = .none;
    gs.held_hulls.appendAssumeCapacity(.{
        .unit = entry.value,
        .by = by,
        .day = gs.clock.day_index,
        .battle = battle,
        .from_force = from_force,
    });
}

/// Won back: the hull comes off the limbo list and onto the
/// books, back in the lance it was taken from if that lance still
/// exists. It comes back as it left — a wreck for the depot, not a
/// runner. Returns false if nobody holds that hull.
pub fn releaseHull(gs: *GameState, unit_id: types.UnitId) !bool {
    const i = blk: {
        for (gs.held_hulls.items, 0..) |h, n| if (h.unit.id == unit_id) break :blk n;
        return false;
    };

    // -- prepare: reserve capacity in every destination --
    try gs.units.ensureUnusedCapacity(gs.allocator(), 1);
    const from_force = gs.held_hulls.items[i].from_force;
    if (gs.forces.getPtr(from_force)) |f| try f.units.ensureUnusedCapacity(gs.allocator(), 1);

    // -- commit: no allocation can fail past this point --
    var held = gs.held_hulls.orderedRemove(i);
    if (gs.forces.getPtr(held.from_force)) |f| {
        held.unit.force = held.from_force;
        f.units.appendAssumeCapacity(unit_id);
    }
    gs.units.putAssumeCapacity(unit_id, held.unit);
    return true;
}

test "holding removes the hull from its lance and live unit map" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6006 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };
    const lance = gs.unit(taken).?.force;
    const seats_before = gs.forces.getPtr(lance).?.units.items.len;
    try holdUnit(&gs, taken, "DC", @enumFromInt(1));
    // Hull is gone from the live map and the lance.
    try std.testing.expect(gs.unit(taken) == null);
    try std.testing.expectEqual(seats_before - 1, gs.forces.getPtr(lance).?.units.items.len);
    try std.testing.expect(gs.heldHull(taken) != null);
}

test "release restores the hull to the original surviving lance" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6006 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };
    const lance = gs.unit(taken).?.force;
    const seats_before = gs.forces.getPtr(lance).?.units.items.len;
    try holdUnit(&gs, taken, "DC", @enumFromInt(1));
    try std.testing.expect(try releaseHull(&gs, taken));
    try std.testing.expect(gs.heldHull(taken) == null);
    try std.testing.expectEqual(lance, gs.unit(taken).?.force);
    try std.testing.expectEqual(seats_before, gs.forces.getPtr(lance).?.units.items.len);
}

test "holding and releasing a vehicle preserves its linked hull instance" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6010 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    const lance = try gs.createForce("Armor", .lance, .none);
    const vehicle = try gs.addUnit("SCP-1N");
    try @import("toe.zig").assignUnit(&gs, vehicle, lance, .none);
    try gs.recordHullAcquisition(gs.unit(vehicle).?, .purchase, "unknown");
    const hull = gs.unit(vehicle).?.hull_instance_id;
    try holdUnit(&gs, vehicle, "DC", @enumFromInt(1));
    try std.testing.expectEqual(hull, gs.heldHull(vehicle).?.unit.hull_instance_id);
    try std.testing.expect(try releaseHull(&gs, vehicle));
    try std.testing.expectEqual(hull, gs.unit(vehicle).?.hull_instance_id);
}

test "a second release returns false" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6006 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };
    try holdUnit(&gs, taken, "DC", @enumFromInt(1));
    try std.testing.expect(try releaseHull(&gs, taken));
    // Asking twice is not an error and wins nothing the second time.
    try std.testing.expect(!try releaseHull(&gs, taken));
}

test "a failed holdUnit allocation leaves state unchanged" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 6007 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };

    const before = digest.stateHash(&gs);

    // Block every further allocation. held_hulls is empty (zero capacity),
    // so ensureUnusedCapacity(1) must allocate and fails.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, holdUnit(&gs, taken, "DC", @enumFromInt(1)));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "a failed releaseHull allocation leaves state unchanged" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 6008 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek and e.value_ptr.force != .none) break :blk e.value_ptr.id;
        unreachable;
    };
    try holdUnit(&gs, taken, "DC", @enumFromInt(1));

    // Point the held hull at a fresh empty force whose units list has
    // zero capacity: ensureUnusedCapacity(1) on it must allocate.
    const empty_force = try gs.createForce("Recovery", .lance, .none);
    gs.held_hulls.items[0].from_force = empty_force;

    const before = digest.stateHash(&gs);

    // Block every further allocation. The units map has spare capacity
    // (one entry was removed by holdUnit), so its reservation succeeds.
    // But the empty force's units list has zero capacity, forcing an
    // allocation that fails.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, releaseHull(&gs, taken));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

// ---- C4b assets command handlers moved from commands.zig ----

const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execMothball(gs: *GameState, unit_id: @FieldType(Command, "mothball")) Error!Result {
    const u = gs.unit(unit_id) orelse return Error.UnknownUnit;
    if (u.status == .mothballed) return Error.AlreadyMothballed;
    if (posture.isCompanyDeployed(gs, gs.companyOf(u.force))) return Error.UnitDeployed;
    u.status = .mothballed;
    return .{};
}

pub fn execToggleMothball(gs: *GameState, unit_id: @FieldType(Command, "toggle_mothball")) Error!Result {
    const u = gs.unit(unit_id) orelse return Error.UnknownUnit;
    if (u.status == .mothballed) {
        _ = try commands.execute(gs, .{ .reactivate = unit_id });
        return .{ .mothballed = false };
    }
    _ = try commands.execute(gs, .{ .mothball = unit_id });
    return .{ .mothballed = true };
}

pub fn execSellUnit(gs: *GameState, unit_id: @FieldType(Command, "sell_unit")) Error!Result {
    commitSale(gs, try prepareSale(gs, unit_id));
    return .{};
}

/// A sold hull's disposition, prepared before the sale commits
/// (`prepareHullSales`, `prepareSale`; docs/p5d-conflict-world-design.md
/// R10-D2).
pub const HullSale = union(enum) {
    /// The unit has no hull instance: nothing is recorded.
    none,
    /// An intact hull passes to the market with a `.transfer` interval
    /// naming its seller.
    market: GameState.PreparedHullTransfer,
    /// A wreck's hull is finalized on the sale day.
    finalize: types.HullInstanceId,
};

/// The seller a sold hull's `.transfer` interval names
/// (docs/p5d-conflict-world-design.md R10-D2): `"player"` for the player's
/// hull, as the artillery carrier sale names it (`artillery.sell`), and a
/// merc company's faction key for its hull. `CorruptSave` for a merc
/// company no record holds.
fn saleSeller(gs: *const GameState, outfit: types.Outfit) error{CorruptSave}![]const u8 {
    return switch (outfit) {
        .player => "player",
        .merc_company => |id| (gs.merc_companies.get(id) orelse return error.CorruptSave).faction_key,
    };
}

/// One unit's hull disposition with its provenance text owned and one
/// ownership-history row reserved. `CorruptSave` for a hull id no instance
/// holds.
fn prepareHullSale(gs: *GameState, u: *const unit_mod.Unit) !HullSale {
    if (u.hull_instance_id == .none) return .none;
    if (!gs.hull_instances.contains(u.hull_instance_id)) return error.CorruptSave;
    if (u.status == .destroyed) return .{ .finalize = u.hull_instance_id };
    return .{ .market = try gs.prepareHullTransfer(u.hull_instance_id, .market, try saleSeller(gs, u.outfit), .transfer) };
}

/// Single owner of a sold hull's disposition (docs/p5d-conflict-world-design.md
/// R10-D2, R10-D3; rule 3), for every sale of a unit, the player's and an
/// NPC's: an intact hull passes to the market with a `.transfer` interval
/// naming its seller (`saleSeller`) and reaches no board (R10-D1); a wreck's
/// hull is finalized (`GameState.finalizeDestroyedWreck`); a unit with no
/// hull instance has none. Prepares the disposition of each of `units`, in
/// order, into `alloc`, with room in the ownership history for all of them,
/// so `commitHullSale` cannot fail. Changes no gameplay value.
/// `UnknownUnit` for an id that names no unit, `CorruptSave` as for
/// `saleSeller` or for a hull id no instance holds. Draws nothing.
pub fn prepareHullSales(gs: *GameState, alloc: std.mem.Allocator, units: []const types.UnitId) ![]HullSale {
    const sales = try alloc.alloc(HullSale, units.len);
    errdefer alloc.free(sales);
    var transfers: usize = 0;
    for (units, sales) |id, *sale| {
        sale.* = try prepareHullSale(gs, gs.unit(id) orelse return error.UnknownUnit);
        transfers += @intFromBool(sale.* == .market);
    }
    try gs.hull_ownership_history.ensureUnusedCapacity(gs.allocator(), transfers);
    return sales;
}

/// Commit a prepared hull disposition (`prepareHullSales`) on the campaign
/// day. Cannot fail.
pub fn commitHullSale(gs: *GameState, sale: HullSale) void {
    switch (sale) {
        .none => {},
        .market => |transfer| gs.commitHullTransfer(transfer),
        .finalize => |hull| gs.finalizeDestroyedWreck(hull, gs.clock.day_index),
    }
}

/// A unit sale made ready to commit (`prepareSale`).
pub const PreparedSale = struct {
    unit: types.UnitId,
    hull: HullSale,
    payment: Payment,
    /// The player's `[sale]` line, its log slot reserved; null for another
    /// outfit's unit, whose sale is quiet (R10-D4).
    log: ?state_mod.LogEntry,

    const Payment = union(enum) {
        /// The player's `.unit_sale` posting to the outfit treasury, its
        /// note the chassis key.
        posting: GameState.PreparedTreasuryPosting,
        /// A merc company's one credit to its seat, its base HQ, with no
        /// ledger row (R6b-D4).
        funds: struct { hq: types.HqId, amount: types.CBills },
    };
};

/// Single owner of selling a unit (docs/p5d-conflict-world-design.md R10,
/// R10-D1–D4; rules 3, 20), for any outfit: the player's `sell_unit` and
/// every NPC sale, a liquidation's included. Refuses an id that names no
/// unit (`UnknownUnit`) and a unit whose company is deployed
/// (`UnitDeployed`). Quotes the unit as it stands, `market.unitSaleValue`
/// (an intact hull by condition and quality, a wreck at its strip value),
/// in `gs.scratch()` (rule 78). Prepares its hull disposition (as
/// `prepareHullSales`) and its outfit's payment: for the player, the
/// `.unit_sale` posting to the outfit treasury and the `[sale] <key> #<id>
/// sold for <value>` line; for a merc company, one credit to its seat
/// (`GameState.seatOf`), quiet. Changes no gameplay value and draws no RNG;
/// `commitSale` cannot fail after it. `CorruptSave` for a merc company with
/// no record or no seat, or a hull id no instance holds.
pub fn prepareSale(gs: *GameState, unit_id: types.UnitId) !PreparedSale {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (posture.isCompanyDeployed(gs, gs.companyOf(u.force))) return error.UnitDeployed;
    const value = try market_mod.unitSaleValue(gs.scratch(), u);
    const hull = try prepareHullSale(gs, u);
    return switch (u.outfit) {
        .player => .{
            .unit = unit_id,
            .hull = hull,
            .payment = .{ .posting = try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = value, .category = .unit_sale, .note = u.chassis_key }) },
            .log = try gs.prepareLog(.market, .{}, "[sale] {s} #{d} sold for {d}", .{ u.chassis_key, @intFromEnum(unit_id), value }),
        },
        .merc_company => .{
            .unit = unit_id,
            .hull = hull,
            .payment = .{ .funds = .{ .hq = seat: {
                const seat = gs.seatOf(u.outfit);
                if (seat == .none) return error.CorruptSave;
                break :seat seat;
            }, .amount = value } },
            .log = null,
        },
    };
}

/// Commit a prepared sale: the hull's disposition, the unit struck off
/// (`GameState.removeUnit`), the payment, then the player's line. Cannot
/// fail.
pub fn commitSale(gs: *GameState, prepared: PreparedSale) void {
    commitHullSale(gs, prepared.hull);
    gs.removeUnit(prepared.unit);
    switch (prepared.payment) {
        .posting => |posting| gs.commitTreasuryPosting(posting),
        .funds => |funds| gs.hqs.getPtr(funds.hq).?.funds += funds.amount,
    }
    if (prepared.log) |entry| gs.commitLog(entry);
}

pub fn execStripUnit(gs: *GameState, unit_id: @FieldType(Command, "strip_unit")) Error!Result {
    const u = gs.unit(unit_id) orelse return Error.UnknownUnit;
    const company = gs.companyOf(u.force);
    if (posture.isCompanyDeployed(gs, company)) return Error.UnitDeployed;
    if (u.status == .in_transit or (company != .none and !posture.isCompanyHome(gs, company))) return Error.UnitAway;
    const hq_id = gs.homeHqFor(u.force);
    if (gs.hqs.getPtr(hq_id) == null) return Error.NoHq;
    commitStrip(gs, try prepareStrip(gs, unit_id, hq_id));
    return .{};
}

/// A strip made ready to commit (`prepareStrip`): what the hull crates, where,
/// and the player's `[strip]` line.
pub const PreparedStrip = struct {
    unit: types.UnitId,
    hq: types.HqId,
    /// Operation storage from `GameState.scratch` (rule 78), released by
    /// `commitStrip` or `deinit`.
    lines: []const market_mod.StripLine,
    /// The `[strip]` line, campaign storage the event log keeps; null for
    /// another outfit's hull, whose strip is quiet
    /// (docs/p5d-conflict-world-design.md R8-D5).
    log_line: ?[]const u8,

    /// Release a strip that will not be committed. The stock-map room and the
    /// log slot stay reserved, which a digest does not see.
    pub fn deinit(self: PreparedStrip, gs: *GameState) void {
        gs.scratch().free(self.lines);
    }
};

/// Prepare stripping unit `unit_id` into HQ `hq_id`'s warehouse
/// (ARCHITECTURE.md §9.8): its `market.stripParts` lines, room in the HQ's
/// stock map for each new key, every count checked against overflow
/// (`StockOverflow`), and, for the player's hull, the `[strip]` line with its
/// log slot. Changes nothing; `commitStrip` cannot fail after it. On error
/// its operation storage is already released.
/// `UnknownUnit` / `UnknownSite` for an id or HQ that names nothing.
pub fn prepareStrip(gs: *GameState, unit_id: types.UnitId, hq_id: types.HqId) !PreparedStrip {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    const stock = gs.stockMap(.{ .hq = hq_id }) orelse return error.UnknownSite;
    const scratch = gs.scratch();
    const lines = try market_mod.stripParts(scratch, u);
    errdefer scratch.free(lines);
    var new_keys: usize = 0;
    for (lines) |l| {
        const have = stock.get(l.key) orelse {
            new_keys += 1;
            continue;
        };
        _ = std.math.add(u32, have, l.qty) catch return error.StockOverflow;
    }
    try stock.ensureUnusedCapacity(gs.allocator(), new_keys);
    if (!u.ownedByPlayer()) return .{ .unit = unit_id, .hq = hq_id, .lines = lines, .log_line = null };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(scratch);
    for (lines, 0..) |l, i| try text.print(scratch, "{s}{d}× {s}", .{ if (i > 0) ", " else "", l.qty, l.key });
    try gs.reserveLog(1);
    var date_buf: [10]u8 = undefined;
    const line = try std.fmt.allocPrint(gs.allocator(), "{s} [strip] {s} #{d} stripped for parts into the warehouse: {s}", .{
        gs.clock.date.text(&date_buf), u.chassis_key, @intFromEnum(unit_id), if (lines.len == 0) "nothing worth keeping" else text.items,
    });
    return .{ .unit = unit_id, .hq = hq_id, .lines = lines, .log_line = line };
}

/// Commit a prepared strip: the crates into the HQ's warehouse, the hull
/// struck off (`GameState.removeUnit`), and the player's line; then its
/// operation storage is released. Cannot fail.
pub fn commitStrip(gs: *GameState, prepared: PreparedStrip) void {
    defer prepared.deinit(gs);
    const stock = gs.stockMap(.{ .hq = prepared.hq }).?;
    for (prepared.lines) |l| {
        const entry = stock.getOrPutAssumeCapacity(l.key);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += l.qty;
    }
    gs.removeUnit(prepared.unit);
    if (prepared.log_line) |text| gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .market,
        .hq = prepared.hq,
        .text = text,
    });
}

test "a strip's operation storage is released when it commits, when it is dropped, and at every allocation failure" {
    // Rule 78: `prepareStrip`'s lines and text are scratch, not campaign
    // memory; the leak-checking allocator fails the test on any not released.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6012 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const home = gs.seat();
    const uid = try gs.addUnit("SHD-2H");
    gs.unit(uid).?.markWreckedBy(.scrap);
    gs.unit(uid).?.armor_pct = 50;

    // Dropped uncommitted: nothing a digest sees changes.
    const before = digest.stateHash(&gs);
    const dropped = try prepareStrip(&gs, uid, home);
    try std.testing.expect(dropped.lines.len >= 2);
    dropped.deinit(&gs);
    try std.testing.expectEqual(before, digest.stateHash(&gs));

    var index: usize = 0;
    while (true) : (index += 1) {
        const prior = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .{ .strip_unit = uid });
        gs.arena.child_allocator = std.testing.allocator;
        if (result) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(prior, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
    try std.testing.expect(gs.unit(uid) == null);
}

/// The player's starter company on `gs`, with two of its meks at home made
/// sale cases: one intact but worn (armour at 60%, a destroyed weapon,
/// quality B) and one a wreck. Each has its hull instance.
fn saleCasesForTest(gs: *GameState) !struct { intact: types.UnitId, wreck: types.UnitId } {
    _ = try @import("founding.zig").createCommander(gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(gs, "Alpha");
    var picked: [2]types.UnitId = undefined;
    var n: usize = 0;
    for (gs.units.values()) |u| if (u.kind == .mek and u.hull_instance_id != .none and n < picked.len) {
        picked[n] = u.id;
        n += 1;
    };
    if (n < picked.len) return error.TestUnexpectedResult;
    const worn = gs.unit(picked[0]).?;
    worn.armor_pct = 60;
    worn.quality = .b;
    for (worn.slots.items) |*s| if (s.class == .weapon) {
        s.condition = .destroyed;
        break;
    };
    gs.unit(picked[1]).?.markWreckedBy(.scrap);
    return .{ .intact = picked[0], .wreck = picked[1] };
}

/// Run `sale` against every allocation failure in turn, each with the
/// campaign arena's free memory hidden so every allocation reaches the
/// failing allocator (as "a failed holdUnit allocation leaves state
/// unchanged" does): each failure must leave the complete digest unchanged,
/// and the unfailed run must succeed. `outer` owns the hidden memory.
fn expectSaleAtomicForTest(gs: *GameState, outer: std.mem.Allocator, context: anytype, comptime sale: fn (*GameState, @TypeOf(context)) anyerror!void) !void {
    const digest = @import("digest.zig");
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer, .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = sale(gs, context);
        gs.arena.child_allocator = outer;
        if (result) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(gs));
        }
    }
    try std.testing.expect(index > 0);
}

fn sellUnitForTest(gs: *GameState, unit_id: types.UnitId) anyerror!void {
    _ = try commands.execute(gs, .{ .sell_unit = unit_id });
}

fn sellThroughOwnerForTest(gs: *GameState, unit_id: types.UnitId) anyerror!void {
    commitSale(gs, try prepareSale(gs, unit_id));
}

/// A DC merc company of band 3 under the next id, based on Luthien holding
/// `funds`, with one LCT-1V hull instance first sold by DC and its unit,
/// worn (armour at 60%, a destroyed weapon, quality B). Returns the company
/// and the unit.
fn npcSaleCaseForTest(gs: *GameState, funds: types.CBills) !struct { company: types.MercCompanyId, unit: types.UnitId } {
    const rivals = @import("rivals.zig");
    const id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .archetype_key = "enemy_raiders", .unit_name = "Selling Co", .faction_key = "DC", .band_key = "band_3" });
    _ = try rivals.giveMercCompanyBaseForTest(gs, id, "luthien", funds);
    const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hull, .{ .id = hull, .base_key = "LCT-1V", .owner = .{ .merc_company = id } });
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull, .acquisition_type = .initial, .prior_owner_key = "DC" });
    try rivals.giveMercCompanyHullsForTest(gs, id, &.{hull});
    const u = for (gs.units.values()) |*u| {
        if (u.hull_instance_id == hull) break u;
    } else return error.TestUnexpectedResult;
    u.armor_pct = 60;
    u.quality = .b;
    for (u.slots.items) |*s| if (s.class == .weapon) {
        s.condition = .destroyed;
        break;
    };
    return .{ .company = id, .unit = u.id };
}

test "selling a unit leaves the campaign unchanged at every allocation failure, intact or wrecked, the player's or an NPC's" {
    // Rules 11, 12, 69: the sale's removal, payment, hull disposition and
    // line commit together or not at all.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 6013 });
    const cases = try saleCasesForTest(&gs);
    for ([_]types.UnitId{ cases.intact, cases.wreck }) |uid| {
        const funds = gs.funds;
        const value = try market_mod.unitSaleValue(outer.allocator(), gs.unit(uid).?);
        try expectSaleAtomicForTest(&gs, outer.allocator(), uid, sellUnitForTest);
        try std.testing.expect(gs.unit(uid) == null);
        try std.testing.expectEqual(funds + value, gs.funds);
    }
    const npc = try npcSaleCaseForTest(&gs, 0);
    const base = gs.seatOf(.{ .merc_company = npc.company });
    const value = try market_mod.unitSaleValue(outer.allocator(), gs.unit(npc.unit).?);
    try expectSaleAtomicForTest(&gs, outer.allocator(), npc.unit, sellThroughOwnerForTest);
    try std.testing.expect(gs.unit(npc.unit) == null);
    try std.testing.expectEqual(value, gs.hqs.get(base).?.funds);
}

/// The ownership intervals of `hull`: how many, how many are open, and the
/// open one when there is exactly one.
fn hullIntervalsForTest(gs: *const GameState, hull: types.HullInstanceId) struct { rows: usize, open: usize, last_open: ?hull_instance_mod.HullOwnershipHistory } {
    var rows: usize = 0;
    var open: usize = 0;
    var last_open: ?hull_instance_mod.HullOwnershipHistory = null;
    for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == hull) {
        rows += 1;
        if (h.isOpen()) {
            open += 1;
            last_open = h;
        }
    };
    return .{ .rows = rows, .open = open, .last_open = last_open };
}

test "the player's sale pays a unit's sale value with its ledger row and line, passes an intact hull to the market and finalizes a wreck's, and each refusal changes nothing" {
    // docs/p5d-conflict-world-design.md R10, R10-D2, R10-D3; rules 13, 26.
    const digest = @import("digest.zig");
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 6014 });
    defer gs.deinit();
    const cases = try saleCasesForTest(&gs);

    // An intact worn hull: its condition-scaled value, one row, one line,
    // and its instance passed to the market, the player named as seller.
    {
        const u = gs.unit(cases.intact).?;
        const hull = u.hull_instance_id;
        const key = u.chassis_key;
        const value = try market_mod.unitSaleValue(a, u);
        try std.testing.expect(value > 0);
        const funds = gs.funds;
        const rows = gs.ledger.transactions.items.len;
        const lines = gs.event_log.items.len;
        const intervals = hullIntervalsForTest(&gs, hull);
        try std.testing.expectEqual(@as(usize, 1), intervals.open);
        _ = try commands.execute(&gs, .{ .sell_unit = cases.intact });
        try std.testing.expect(gs.unit(cases.intact) == null);
        try std.testing.expectEqual(funds + value, gs.funds);
        try std.testing.expectEqual(rows + 1, gs.ledger.transactions.items.len);
        const row = gs.ledger.transactions.items[rows];
        try std.testing.expectEqual(.unit_sale, row.category);
        try std.testing.expectEqual(value, row.amount);
        try std.testing.expectEqualStrings(key, row.note);
        try std.testing.expectEqual(lines + 1, gs.event_log.items.len);
        const line = try std.fmt.allocPrint(a, "[sale] {s} #{d} sold for {d}", .{ key, @intFromEnum(cases.intact), value });
        defer a.free(line);
        try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[lines].text, line));
        const inst = gs.hull_instances.get(hull).?;
        try std.testing.expectEqual(hull_instance_mod.HullOwner.market, inst.owner);
        try std.testing.expectEqual(hull_instance_mod.HullStatus.active, inst.status);
        const after = hullIntervalsForTest(&gs, hull);
        try std.testing.expectEqual(intervals.rows + 1, after.rows);
        try std.testing.expectEqual(@as(usize, 1), after.open);
        try std.testing.expectEqual(hull_instance_mod.AcquisitionType.transfer, after.last_open.?.acquisition_type);
        try std.testing.expectEqualStrings("player", after.last_open.?.prior_owner_key);
        try std.testing.expectEqual(gs.clock.day_index, after.last_open.?.from_day);
    }

    // A wreck: its strip value, and its hull finalized, its interval closed.
    {
        const u = gs.unit(cases.wreck).?;
        const hull = u.hull_instance_id;
        const value = try market_mod.stripValue(a, u);
        try std.testing.expectEqual(value, try market_mod.unitSaleValue(a, u));
        const funds = gs.funds;
        const rows = hullIntervalsForTest(&gs, hull).rows;
        _ = try commands.execute(&gs, .{ .sell_unit = cases.wreck });
        try std.testing.expectEqual(funds + value, gs.funds);
        const inst = gs.hull_instances.get(hull).?;
        try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, inst.status);
        try std.testing.expectEqual(hull_instance_mod.HullOwner.destroyed, inst.owner);
        const after = hullIntervalsForTest(&gs, hull);
        try std.testing.expectEqual(rows, after.rows);
        try std.testing.expectEqual(@as(usize, 0), after.open);
    }

    // A unit with no hull instance sells with no disposition.
    {
        const bare = try gs.addUnit("SHD-2H");
        try std.testing.expectEqual(types.HullInstanceId.none, gs.unit(bare).?.hull_instance_id);
        const value = try market_mod.unitSaleValue(a, gs.unit(bare).?);
        const funds = gs.funds;
        const instances = gs.hull_instances.count();
        const history = gs.hull_ownership_history.items.len;
        _ = try commands.execute(&gs, .{ .sell_unit = bare });
        try std.testing.expect(gs.unit(bare) == null);
        try std.testing.expectEqual(funds + value, gs.funds);
        try std.testing.expectEqual(instances, gs.hull_instances.count());
        try std.testing.expectEqual(history, gs.hull_ownership_history.items.len);
    }

    // Refusals: an id naming nothing, and a unit of a deployed company.
    const deployed = for (gs.units.values()) |u| {
        if (u.ownedByPlayer() and gs.companyOf(u.force) != .none) break u.id;
    } else return error.TestUnexpectedResult;
    const contract: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), contract, .{ .id = contract, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .active, .assigned_company = gs.companyOf(gs.unit(deployed).?.force) });
    const before = digest.stateHash(&gs);
    try std.testing.expectError(Error.UnknownUnit, commands.execute(&gs, .{ .sell_unit = @enumFromInt(999_999) }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectError(Error.UnitDeployed, commands.execute(&gs, .{ .sell_unit = deployed }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "an NPC unit sells through the player's sale owner at its sale value, credited quietly to its base, its hull passed to the market in its faction's name" {
    // docs/p5d-conflict-world-design.md R10, R10-D2, R10-D4: the design's
    // evidence, "sale price equals `unitSaleValue`", on a hull with real
    // damage, and no ledger row, line or draw.
    const digest = @import("digest.zig");
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 6015 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    const funds: types.CBills = 1_000;
    const npc = try npcSaleCaseForTest(&gs, funds);
    const base = gs.seatOf(.{ .merc_company = npc.company });
    const u = gs.unit(npc.unit).?;
    const hull = u.hull_instance_id;
    try std.testing.expect(u.armor_pct < 100 and u.quality != .f);
    const value = try market_mod.unitSaleValue(a, u);
    // Real condition: the worn hull fetches less than the same chassis
    // whole at the best quality.
    try std.testing.expect(value > 0);
    try std.testing.expect(value < market_mod.intactHullSaleValue(chassis_mod.find(u.chassis_key).?.cost, 100, .f));
    const player_funds = gs.funds;
    var ledger_before = std.hash.Wyhash.init(0);
    digest.update(&ledger_before, gs.ledger);
    const lines = gs.event_log.items.len;
    const rng = gs.rng;

    commitSale(&gs, try prepareSale(&gs, npc.unit));

    try std.testing.expect(gs.unit(npc.unit) == null);
    try std.testing.expectEqual(funds + value, gs.hqs.get(base).?.funds);
    try std.testing.expectEqual(player_funds, gs.funds);
    var ledger_after = std.hash.Wyhash.init(0);
    digest.update(&ledger_after, gs.ledger);
    try std.testing.expectEqual(ledger_before.final(), ledger_after.final());
    try std.testing.expectEqual(lines, gs.event_log.items.len);
    try std.testing.expectEqual(rng, gs.rng);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hull).?.owner);
    const after = hullIntervalsForTest(&gs, hull);
    try std.testing.expectEqual(@as(usize, 1), after.open);
    try std.testing.expectEqual(hull_instance_mod.AcquisitionType.transfer, after.last_open.?.acquisition_type);
    try std.testing.expectEqualStrings("DC", after.last_open.?.prior_owner_key);

    // A merc company with no seat cannot be paid: refused unchanged.
    const second = try npcSaleCaseForTest(&gs, 0);
    const second_base = gs.seatOf(.{ .merc_company = second.company });
    gs.hqs.getPtr(second_base).?.outfit = .player;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.CorruptSave, prepareSale(&gs, second.unit));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "cold storage cuts the bill and takes real time to undo" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 56 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } }); // bays needed to wake hulls
    const uid = try gs.addUnit("AS7-D");
    gs.unit(uid).?.quality = .a; // neglected hull: slow wake-up

    _ = try commands.execute(&gs, .{ .mothball = uid });
    try std.testing.expectEqual(@as(i64, 400), gs.unit(uid).?.monthlyBill()); // 20% of the 2k mek rate
    try std.testing.expectError(Error.AlreadyMothballed, commands.execute(&gs, .{ .mothball = uid }));

    _ = try commands.execute(&gs, .{ .reactivate = uid });
    _ = try commands.execute(&gs, .{ .advance_days = 10 });
    try std.testing.expect(gs.unit(uid).?.status == .mothballed); // A-grade takes 22 bay-days
    _ = try commands.execute(&gs, .{ .advance_days = 16 });
    try std.testing.expect(gs.unit(uid).?.status == .ready);
}
