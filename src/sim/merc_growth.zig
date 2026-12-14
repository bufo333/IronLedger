//! Merc-company growth and pressure policy: the cash-pressure ladder, the
//! one-for-one upgrade and the band rule, each a choice the player makes by
//! hand, every effect worked by the player's buy and sale owners.
//! Design: docs/p5d-conflict-world-design.md §L principle 5, §L7, §L8, §L9,
//! Increments R13, decisions R13-D1 to R13-D10.
//! No MekHQ counterpart (docs/mekhq-map.md).
//! Pure: no I/O, no wall clock, no global state (ARCH rule 2).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const market = @import("../econ/market.zig");
const chassis_mod = @import("../domain/chassis.zig");
const force = @import("../domain/force.zig");
const unit = @import("../domain/unit.zig");
const merc_band = @import("../domain/merc_band.zig");
const rivals = @import("rivals.zig");
const contract_market = @import("contract_market.zig");
const held_hulls = @import("held_hulls.zig");
const hq_ops = @import("hq_ops.zig");
const toe = @import("toe.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;

// ---- The cash-pressure ladder (§L7, R13-D3) ---------------------------------

/// The step of the cash-pressure ladder a sale is taken from, in the order
/// the ladder works them (`ladderPick`).
pub const LadderStep = enum {
    /// A fighter, or a vehicle in a band whose line takes none.
    reserve,
    /// A wreck the company keeps for its bay (`rivals.mercCompanyKeepsWreck`).
    kept_wreck,
    /// A line unit: a mek, or a vehicle in a band whose line takes vehicles.
    line,
};

/// The ladder's next sale: the unit, its step and its sale value
/// (`market.unitSaleValue`).
pub const LadderSale = struct { unit: types.UnitId, step: LadderStep, value: types.CBills };

/// Single owner of the cash-pressure ladder's next sale for merc company
/// `id` (docs/p5d-conflict-world-design.md §L7, R13-D3; rule 20), or null
/// when it sells nothing. It sells only while undissolved, its base HQ's
/// funds are below zero, and it is not out on its own contract
/// (`rivals.mercCompanyOnContract`; the sale owner refuses a deployed
/// company's unit, so it waits for its return). Never a unit on the bench
/// (`Unit.inShop`) or with a bay job (`hq_ops.hasJobForUnit`). Steps in
/// order: `reserve`, then `kept_wreck`, then `line` while its line units,
/// wrecks excepted, exceed `npc_min_viable_lances` lances of
/// `force.lance_size`; within a step the lowest sale value, ties in campaign
/// unit order. Sale values are reckoned in `alloc`. Draws nothing and
/// changes nothing. `CorruptSave` for an unknown company or band or no base
/// HQ.
pub fn ladderPick(alloc: std.mem.Allocator, gs: *GameState, id: types.MercCompanyId) !?LadderSale {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    if (company.dissolved_day != 0) return null;
    if (try rivals.mercCompanyFunds(gs, id) >= 0) return null;
    if (rivals.mercCompanyOnContract(gs, id)) return null;
    const band = try rivals.mercCompanyBand(company);
    var line_units: usize = 0;
    for (gs.units.values()) |*u| {
        if (rivals.ownedByMercCompany(u.outfit, id) and u.status != .destroyed and isLineUnit(band, u)) line_units += 1;
    }
    const line_floor = @as(usize, tuning.generation.npc_min_viable_lances) * force.lance_size;
    for (std.enums.values(LadderStep)) |step| {
        if (step == .line and line_units <= line_floor) continue;
        var best: ?LadderSale = null;
        for (gs.units.values()) |*u| {
            if (!rivals.ownedByMercCompany(u.outfit, id) or u.inShop() or hq_ops.hasJobForUnit(gs, u.id)) continue;
            if (stepOf(gs, band, u) != step) continue;
            const value = try market.unitSaleValue(alloc, u);
            // Strictly lower only, so a tie keeps the earlier unit.
            if (best == null or value < best.?.value) best = .{ .unit = u.id, .step = step, .value = value };
        }
        if (best) |sale| return sale;
    }
    return null;
}

/// What a company's ladder sold in one pass (`runLadder`).
pub const LadderResult = struct {
    sales: usize = 0,
    /// A line unit was sold, which demotes the company
    /// (`bandChange`; R13-D6).
    sold_line: bool = false,
};

/// Run the cash-pressure ladder for merc company `id`
/// (docs/p5d-conflict-world-design.md §L7, R13-D3): while `ladderPick`
/// names a sale, the player's sale owner sells it
/// (`held_hulls.prepareSale` / `commitSale`): its sale value credited
/// quietly to its base HQ's funds, an intact hull passed to the market and a
/// wreck's hull finalized (R10-D1–D4), so it stops the first time its funds
/// reach zero, or when nothing is left to sell. Each sale prepares before it
/// commits; a failure leaves the earlier sales committed and returns its
/// error, for the daily tick's backup to restore (rule 17). Draws nothing.
pub fn runLadder(gs: *GameState, id: types.MercCompanyId) !LadderResult {
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    var result: LadderResult = .{};
    while (true) {
        _ = arena.reset(.retain_capacity);
        const sale = (try ladderPick(arena.allocator(), gs, id)) orelse return result;
        held_hulls.commitSale(gs, try held_hulls.prepareSale(gs, sale.unit));
        result.sales += 1;
        if (sale.step == .line) result.sold_line = true;
    }
}

/// A unit of a company of `band` that holds a line position: a mek, or a
/// vehicle when the band's line takes vehicles.
fn isLineUnit(band: *const merc_band.Band, u: *const unit.Unit) bool {
    return u.kind == .mek or (u.kind == .vehicle and band.vehicles_fill_line);
}

/// The ladder step `u` sells from, or null for a unit no step sells: a wreck
/// its company writes off rather than keeps, or a kind it never procures.
fn stepOf(gs: *GameState, band: *const merc_band.Band, u: *const unit.Unit) ?LadderStep {
    if (u.status == .destroyed) return if (rivals.mercCompanyKeepsWreck(gs, u)) .kept_wreck else null;
    if (isLineUnit(band, u)) return .line;
    if (u.kind == .aerospace or u.kind == .vehicle) return .reserve;
    return null;
}

// ---- Upgrades (§L8, R13-D4) -------------------------------------------------

/// An upgrade's choice (`upgradePick`): the mek it replaces and the listings
/// it may buy in its place, as indices into `gs.market_listings` in board
/// order.
pub const UpgradePick = struct { replaced: types.UnitId, candidates: []const usize };

/// Single owner of merc company `id`'s upgrade choice on `day`
/// (docs/p5d-conflict-world-design.md §L8, R13-D4; rule 20), or null when it
/// upgrades nothing. It upgrades only while undissolved, at its line target by
/// owned meks (`rivals.mercCompanyHullCounts`), `whole`
/// (`rivals.mercCompanyRepairState`) and not out on its own contract. It
/// replaces its weakest standing mek (`Unit.standsInLine`): the lowest
/// chassis BV, ties in campaign unit order. A candidate is a mek listing its
/// base HQ's board shows (`contract_market.listingOnHqBoard`, black market
/// included), available by `day`, of chassis BV strictly greater than the
/// weakest's, whose quote (`contract_market.listingPrice`) leaves its funds
/// at least `npc_upgrade_margin_cbills` above its reserve floor
/// (`rivals.mercCompanyReserveFloor`); null when none qualifies. Candidates
/// and ledger rows are allocated in `alloc`. Draws nothing and changes
/// nothing. `CorruptSave` for an unknown company or band or no base HQ.
pub fn upgradePick(alloc: std.mem.Allocator, gs: *GameState, id: types.MercCompanyId, day: u32) !?UpgradePick {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    if (company.dissolved_day != 0) return null;
    const band = try rivals.mercCompanyBand(company);
    if (rivals.mercCompanyUnderstrength(band, rivals.mercCompanyHullCounts(gs, id))) return null;
    if (rivals.mercCompanyOnContract(gs, id)) return null;
    if (try rivals.mercCompanyRepairState(alloc, gs, id) != .whole) return null;
    var weakest: ?types.UnitId = null;
    var weakest_bv: u32 = 0;
    for (gs.units.values()) |*u| {
        if (!rivals.ownedByMercCompany(u.outfit, id) or u.kind != .mek or !u.standsInLine()) continue;
        const bv = (chassis_mod.find(u.chassis_key) orelse continue).bv;
        if (weakest == null or bv < weakest_bv) {
            weakest = u.id;
            weakest_bv = bv;
        }
    }
    const replaced = weakest orelse return null;
    const board = contract_market.hqBoard(gs, rivals.mercCompanyBaseHq(gs, id) orelse return error.CorruptSave).?;
    const budget = try rivals.mercCompanyFunds(gs, id) - try rivals.mercCompanyReserveFloor(gs, id) - tuning.generation.npc_upgrade_margin_cbills;
    var candidates: std.ArrayListUnmanaged(usize) = .empty;
    for (gs.market_listings.items, 0..) |listing, i| {
        if (listing.kind != .unit or listing.available_after > day) continue;
        const chassis = chassis_mod.find(listing.item_key) orelse continue;
        if (chassis.kind != .mek or chassis.bv <= weakest_bv) continue;
        if (!contract_market.listingOnHqBoard(gs, listing, board, day)) continue;
        if (contract_market.listingPrice(gs, listing, board.outfit) > budget) continue;
        try candidates.append(alloc, i);
    }
    if (candidates.items.len == 0) return null;
    return .{ .replaced = replaced, .candidates = candidates.items };
}

/// Make merc company `id`'s next upgrade on `day`, if `upgradePick` names
/// one (docs/p5d-conflict-world-design.md §L8, R13-D4): one `.market` draw
/// over its candidates chooses a listing; the weakest mek's sale is prepared
/// (`held_hulls.prepareSale`), with room for it and for the buy in the
/// ownership history, and room for one placement reserved in its company
/// force's tree (`toe.reserveCompanyPlacements`); then the player's buy owner
/// buys the listing for its company force (`contract_market.buyHullFor`, its
/// condition and a fence's fraud rolled on `.rivals`). A hull acquired, the
/// prepared sale commits (its value credited quietly to its base) and the new
/// mek is placed by the TO&E rule into the seat the sale freed
/// (`toe.commitPlacementInCompany`); defrauded, the price is lost and nothing
/// is sold. No fallible step follows the buy. Returns whether a buy was made,
/// fraud included. A failure before or in the buy leaves the campaign and its
/// streams unchanged.
pub fn upgradeOnce(gs: *GameState, id: types.MercCompanyId, day: u32) !bool {
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const pick = (try upgradePick(arena.allocator(), gs, id, day)) orelse return false;
    const company_force = rivals.mercCompanyForce(gs, id) orelse return error.CorruptSave;
    const sale = try held_hulls.prepareSale(gs, pick.replaced);
    // The buy reserves and takes one ownership row of its own; the sale's
    // row must survive it.
    try gs.hull_ownership_history.ensureUnusedCapacity(gs.allocator(), 2);
    try toe.reserveCompanyPlacements(&gs.forces, gs.allocator(), company_force, 1);
    const before = gs.rng;
    const listing = pick.candidates[gs.rng.random(.market).uintLessThan(usize, pick.candidates.len)];
    const bought = contract_market.buyHullFor(gs, listing, company_force, .none) catch |err| {
        gs.rng = before;
        return err;
    };
    if (bought.unit == .none) return true;
    held_hulls.commitSale(gs, sale);
    // A buy off its own base's board joins at once; one still travelling is
    // placed on arrival by the transfer that carries it.
    if (bought.eta_days == 0) toe.commitPlacementInCompany(gs, bought.unit, company_force);
    return true;
}

/// Merc company `id`'s upgrades in one monthly pass, after its line buys
/// (docs/p5d-conflict-world-design.md R13-D4): `upgradeOnce` until it makes
/// none or has made `npc_upgrades_per_month`. Returns the upgrades made,
/// frauds included. An error leaves the earlier upgrades committed, for the
/// daily tick's backup to restore (rule 17).
pub fn upgradeCompany(gs: *GameState, id: types.MercCompanyId, day: u32) !usize {
    var made: usize = 0;
    while (made < tuning.generation.npc_upgrades_per_month) : (made += 1) {
        if (!try upgradeOnce(gs, id, day)) break;
    }
    return made;
}

// ---- Promotion and demotion (§L8, R13-D6) -----------------------------------

/// A band change a monthly pass makes (`bandChange`): the band the company
/// moves to and which way.
pub const BandStep = struct { band: *const merc_band.Band, direction: Direction };

pub const Direction = enum { promoted, demoted };

/// Single owner of merc company `id`'s band change in a monthly pass
/// (docs/p5d-conflict-world-design.md §L8, R13-D6; rule 20), or null when it
/// keeps its band. Demoted one row (`merc_band.demotionBand`), none below
/// the first, when its ladder sold a line unit this pass (`sold_line`).
/// Otherwise promoted one row (`merc_band.promotionBand`), none above the
/// last, when every one holds: it has held its band at least
/// `npc_promotion_min_days` (from `band_since_day`); at least
/// `npc_promotion_contracts` contracts of its outfit are `.completed` with an
/// end day on or after `band_since_day`, and none is `.breached` with a
/// breach day on or after it; it is not under strength
/// (`rivals.mercCompanyBelowLine`); and its funds are at least its reserve
/// floor (`rivals.mercCompanyReserveFloor`). Reads the campaign day; changes
/// nothing and draws nothing. Null for a dissolved company. `CorruptSave`
/// for an unknown company or band or no base HQ.
pub fn bandChange(gs: *GameState, id: types.MercCompanyId, sold_line: bool) !?BandStep {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    if (company.dissolved_day != 0) return null;
    const band = try rivals.mercCompanyBand(company);
    if (sold_line) {
        const down = merc_band.demotionBand(band) orelse return null;
        return .{ .band = down, .direction = .demoted };
    }
    const up = merc_band.promotionBand(band) orelse return null;
    if (gs.clock.day_index -| company.band_since_day < tuning.generation.npc_promotion_min_days) return null;
    var completed: usize = 0;
    for (gs.contracts.values()) |*c| {
        if (!rivals.ownedByMercCompany(gs.contractOutfit(c), id)) continue;
        switch (c.status) {
            .completed => if ((c.end_day orelse continue) >= company.band_since_day) {
                completed += 1;
            },
            .breached => if ((c.breach_day orelse continue) >= company.band_since_day) return null,
            else => {},
        }
    }
    if (completed < tuning.generation.npc_promotion_contracts) return null;
    if (rivals.mercCompanyBelowLine(gs, id)) return null;
    if (try rivals.mercCompanyFunds(gs, id) < try rivals.mercCompanyReserveFloor(gs, id)) return null;
    return .{ .band = up, .direction = .promoted };
}

// ---- Tests -----------------------------------------------------------------

const digest = @import("digest.zig");
const founding = @import("founding.zig");
const contract_mod = @import("../domain/contract.zig");
const hull_instance_mod = @import("../domain/hull_instance.zig");
const part_mod = @import("../domain/part.zig");

/// A campaign of the player's with an empty market, ten days in.
fn campaignForTest(gs: *GameState) !void {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    for (0..10) |_| gs.clock.advance();
}

/// A DC merc company of band `band_key` under `id`, based on the world
/// keyed `world_key` with its desks staffed by its own admins, holding one
/// crewed, pristine unit per key of `chassis` in that order, each hull's
/// open interval naming DC, its funds 0.
fn companyForTest(gs: *GameState, id: u32, band_key: []const u8, world_key: []const u8, chassis: []const []const u8) !types.MercCompanyId {
    const a = gs.allocator();
    const company: types.MercCompanyId = @enumFromInt(id);
    try gs.merc_companies.put(a, company, .{ .id = company, .archetype_key = "enemy_raiders", .unit_name = try std.fmt.allocPrint(a, "Growth Co {d}", .{id}), .faction_key = "DC", .band_key = band_key });
    gs.next_merc_company_id = @max(gs.next_merc_company_id, id + 1);
    const base = try rivals.giveMercCompanyBaseForTest(gs, company, world_key, 0);
    for (gs.hqs.getPtr(base).?.staffRequired().hiringPlan()) |desk| for (0..desk.need) |_| {
        const admin = try gs.hirePerson("Npc", "Admin", desk.role);
        gs.person(admin).?.outfit = .{ .merc_company = company };
        gs.person(admin).?.posted_hq = base;
    };
    hq_ops.refreshHqStaffing(gs);
    try rivals.giveMercCompanyHullsForTest(gs, company, &.{});
    for (chassis) |key| {
        const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(a, hull, .{ .id = hull, .base_key = key, .owner = .{ .merc_company = company } });
        try gs.hull_ownership_history.append(a, .{ .hull_instance_id = hull, .acquisition_type = .initial, .prior_owner_key = "DC" });
        try rivals.giveMercCompanyHullsForTest(gs, company, &.{hull});
    }
    return company;
}

/// Merc company `id`'s units in campaign unit order, into `out`.
fn unitsOfForTest(gs: *GameState, id: types.MercCompanyId, out: []types.UnitId) ![]types.UnitId {
    var n: usize = 0;
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id)) {
        if (n == out.len) return error.TestUnexpectedResult;
        out[n] = u.id;
        n += 1;
    };
    return out[0..n];
}

/// Wreck unit `uid` (its centre torso cored) and stock its base with the
/// component its rebuild takes, so its company keeps it.
fn keptWreckForTest(gs: *GameState, id: types.MercCompanyId, uid: types.UnitId) !void {
    const u = gs.unit(uid).?;
    u.markWrecked();
    try gs.addStock(.{ .hq = rivals.mercCompanyBaseHq(gs, id).? }, part_mod.componentFor("ct.structure", u.chassis_key), 1);
    try std.testing.expect(rivals.mercCompanyKeepsWreck(gs, u));
}

fn saleValueForTest(gs: *GameState, uid: types.UnitId) !types.CBills {
    return market.unitSaleValue(gs.scratch(), gs.unit(uid).?);
}

/// A contract of merc company `id`'s root company force in `status`, its
/// end day (`.completed`), breach day (`.breached`) or term (`.active`) on
/// `day`. Returns its id.
fn ownContractForTest(gs: *GameState, id: types.MercCompanyId, status: contract_mod.ContractStatus, day: u32) !types.ContractId {
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = status,
        .assigned_company = rivals.mercCompanyForce(gs, id).?,
        .start_day = if (status == .active) day else null,
        .end_day = if (status == .completed or status == .active) day else null,
        .breach_day = if (status == .breached) day else null,
    });
    return cid;
}

const LadderCase = struct { deficit_steps: usize, extra: types.CBills, sold: usize };

test "the cash-pressure ladder sells the fighter, then the kept wreck, then the cheapest line unit, each at its sale value, stopping the first time funds reach zero" {
    // docs/p5d-conflict-world-design.md §L7, R13-D3, R10-D1–D4: a deficit
    // equal to the first sale's value stops after it; one C-bill more takes
    // the next. The Wasp is the cheapest line unit, after nine LCT-1Vs in
    // unit order.
    for ([_]LadderCase{
        .{ .deficit_steps = 1, .extra = 0, .sold = 1 },
        .{ .deficit_steps = 1, .extra = 1, .sold = 2 },
        .{ .deficit_steps = 2, .extra = 1, .sold = 3 },
    }) |case| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 13101 });
        defer gs.deinit();
        try campaignForTest(&gs);
        const id = try companyForTest(&gs, 1, "band_3", "luthien", &(.{"LCT-1V"} ** 10 ++ .{ "WSP-1A", "TR-7" }));
        var buf: [12]types.UnitId = undefined;
        const units = try unitsOfForTest(&gs, id, &buf);
        try keptWreckForTest(&gs, id, units[0]);
        const order = [_]types.UnitId{ units[11], units[0], units[10] };
        var values: [3]types.CBills = undefined;
        for (order, &values) |uid, *v| v.* = try saleValueForTest(&gs, uid);
        try std.testing.expect(values[2] < try saleValueForTest(&gs, units[1]));
        var deficit: types.CBills = case.extra;
        for (values[0..case.deficit_steps]) |v| deficit += v;
        const base = try rivals.mercCompanyBase(&gs, id);
        base.funds = -deficit;
        const ledger = gs.ledger.transactions.items.len;
        const log = gs.event_log.items.len;
        const player_funds = gs.funds;
        const rng = gs.rng;
        const hulls = [_]types.HullInstanceId{ gs.unit(order[0]).?.hull_instance_id, gs.unit(order[1]).?.hull_instance_id, gs.unit(order[2]).?.hull_instance_id };

        const result = try runLadder(&gs, id);

        try std.testing.expectEqual(case.sold, result.sales);
        try std.testing.expectEqual(case.sold == 3, result.sold_line);
        var credited: types.CBills = 0;
        for (values[0..case.sold]) |v| credited += v;
        try std.testing.expectEqual(credited - deficit, try rivals.mercCompanyFunds(&gs, id));
        try std.testing.expect(try rivals.mercCompanyFunds(&gs, id) >= 0);
        for (order, hulls, 0..) |uid, hull, i| {
            try std.testing.expectEqual(i >= case.sold, gs.unit(uid) != null);
            if (i >= case.sold) continue;
            // An intact hull passes to the market; the wreck's is finalized.
            if (i == 1) {
                try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, gs.hull_instances.get(hull).?.status);
            } else try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hull).?.owner);
        }
        // Quiet: no ledger row, no line, no draw, the player untouched.
        try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
        try std.testing.expectEqual(log, gs.event_log.items.len);
        try std.testing.expectEqual(player_funds, gs.funds);
        try std.testing.expectEqual(rng, gs.rng);
    }
}

test "the cash-pressure ladder never sells below its viable lances, nor a unit on the bench or with a bay job, and a company at the limit stays below zero" {
    // docs/p5d-conflict-world-design.md R13-D3: `npc_min_viable_lances`
    // lances of line units are never sold.
    const floor_units = @as(usize, tuning.generation.npc_min_viable_lances) * force.lance_size;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13102 });
    defer gs.deinit();
    try campaignForTest(&gs);
    // One line unit over the limit: a Wasp, the cheapest, on the bench, and
    // an LCT-1V with a bay job, so the first other LCT-1V is the one sold.
    const id = try companyForTest(&gs, 1, "band_3", "luthien", &(.{"LCT-1V"} ** (floor_units - 1) ++ .{"WSP-1A"} ++ .{"LCT-1V"}));
    var buf: [16]types.UnitId = undefined;
    const units = try unitsOfForTest(&gs, id, &buf);
    try std.testing.expectEqual(floor_units + 1, units.len);
    gs.unit(units[floor_units - 1]).?.status = .repairing;
    const jobbed = units[0];
    {
        const u = gs.unit(jobbed).?;
        for (u.slots.items) |*s| if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, "la.")) {
            s.condition = .destroyed;
            try gs.addStock(.{ .hq = rivals.mercCompanyBaseHq(&gs, id).? }, part_mod.componentFor(s.slot_key, u.chassis_key), 1);
            break;
        };
        try std.testing.expect(try hq_ops.queueDepotRepair(&gs, jobbed));
        try std.testing.expect(hq_ops.hasJobForUnit(&gs, jobbed));
    }
    (try rivals.mercCompanyBase(&gs, id)).funds = -1_000_000_000;
    const result = try runLadder(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), result.sales);
    try std.testing.expect(gs.unit(units[1]) == null);
    try std.testing.expect(gs.unit(jobbed) != null and gs.unit(units[floor_units - 1]) != null);
    // At the limit it sells nothing more and stays below zero, for the fold
    // to judge at the next pass.
    const before = digest.stateHash(&gs);
    try std.testing.expectEqual(@as(?LadderSale, null), try ladderPick(gs.scratch(), &gs, id));
    try std.testing.expectEqual(@as(usize, 0), (try runLadder(&gs, id)).sales);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expect(try rivals.mercCompanyFunds(&gs, id) < 0);
}

test "a company out on its own contract or at or above zero sells nothing and draws nothing" {
    // docs/p5d-conflict-world-design.md R13-D3: the sale owner refuses a
    // deployed company's unit, so a company on its contract waits.
    for ([_]bool{ true, false }) |on_contract| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 13103 });
        defer gs.deinit();
        try campaignForTest(&gs);
        const id = try companyForTest(&gs, 1, "band_3", "luthien", &(.{"LCT-1V"} ** 12 ++ .{"TR-7"}));
        (try rivals.mercCompanyBase(&gs, id)).funds = if (on_contract) -1_000_000 else 0;
        if (on_contract) {
            _ = try ownContractForTest(&gs, id, .active, gs.clock.day_index);
            try std.testing.expect(rivals.mercCompanyOnContract(&gs, id));
        }
        const before = digest.stateHash(&gs);
        try std.testing.expectEqual(@as(usize, 0), (try runLadder(&gs, id)).sales);
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
}

test "two companies on unequal bases, one below zero: only its units are sold and only its base is credited" {
    // Rule 71; docs/p5d-conflict-world-design.md R13-D3.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13104 });
    defer gs.deinit();
    try campaignForTest(&gs);
    const pressed = try companyForTest(&gs, 1, "band_3", "luthien", &(.{"LCT-1V"} ** 9 ++ .{"TR-7"}));
    const flush = try companyForTest(&gs, 2, "band_4", "dieron", &(.{"LCT-1V"} ** 9 ++ .{"TR-7"}));
    try std.testing.expect((try rivals.mercCompanyBase(&gs, pressed)).facilityLevel(.mek_bay) < (try rivals.mercCompanyBase(&gs, flush)).facilityLevel(.mek_bay));
    (try rivals.mercCompanyBase(&gs, pressed)).funds = -1;
    (try rivals.mercCompanyBase(&gs, flush)).funds = 5_000_000;
    var buf: [10]types.UnitId = undefined;
    const fighter = (try unitsOfForTest(&gs, pressed, &buf))[9];
    const value = try saleValueForTest(&gs, fighter);
    const flush_units = (try unitsOfForTest(&gs, flush, &buf)).len;
    const player_funds = gs.funds;
    for ([_]types.MercCompanyId{ pressed, flush }) |id| _ = try runLadder(&gs, id);
    try std.testing.expect(gs.unit(fighter) == null);
    try std.testing.expectEqual(value - 1, try rivals.mercCompanyFunds(&gs, pressed));
    try std.testing.expectEqual(@as(types.CBills, 5_000_000), try rivals.mercCompanyFunds(&gs, flush));
    try std.testing.expectEqual(flush_units, (try unitsOfForTest(&gs, flush, &buf)).len);
    try std.testing.expectEqual(player_funds, gs.funds);
}

/// A band_3 company of sixteen whole LCT-1Vs on Luthien and a JR7-D, a mek
/// of higher BV, minted on its own board at `price`; its funds `above` over
/// price, reserve floor and upgrade margin.
fn upgradeFixtureForTest(gs: *GameState, price: types.CBills, above: types.CBills) !types.MercCompanyId {
    try campaignForTest(gs);
    const id = try companyForTest(gs, 1, "band_3", "luthien", &(.{"LCT-1V"} ** 16));
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = price, .hq = rivals.mercCompanyBaseHq(gs, id).? });
    gs.next_listing_id += 1;
    (try rivals.mercCompanyBase(gs, id)).funds = price + try rivals.mercCompanyReserveFloor(gs, id) + tuning.generation.npc_upgrade_margin_cbills + above;
    return id;
}

test "a whole company at its line with the price, its floor and the margin buys a higher-BV mek, sells its weakest at its sale value, and seats the new one in that lance seat" {
    // docs/p5d-conflict-world-design.md §L8, R13-D4.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13105 });
    defer gs.deinit();
    const price: types.CBills = 1_000_000;
    const id = try upgradeFixtureForTest(&gs, price, 0);
    try std.testing.expect(chassis_mod.find("JR7-D").?.bv > chassis_mod.find("LCT-1V").?.bv);
    var buf: [17]types.UnitId = undefined;
    const weakest = (try unitsOfForTest(&gs, id, &buf))[0];
    const weakest_hull = gs.unit(weakest).?.hull_instance_id;
    const seat = gs.unit(weakest).?.force;
    const value = try saleValueForTest(&gs, weakest);
    const funds = try rivals.mercCompanyFunds(&gs, id);
    const log = gs.event_log.items.len;

    try std.testing.expectEqual(@as(usize, 1), try upgradeCompany(&gs, id, gs.clock.day_index));

    try std.testing.expect(gs.unit(weakest) == null);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(weakest_hull).?.owner);
    try std.testing.expectEqual(funds - price + value, try rivals.mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(@as(usize, 16), rivals.mercCompanyHullCounts(&gs, id).meks);
    const bought = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, id) and std.mem.eql(u8, u.chassis_key, "JR7-D")) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(seat, bought.force);
    try std.testing.expect(std.mem.indexOfScalar(types.UnitId, gs.force(seat).?.units.items, bought.id) != null);
    try std.testing.expectEqual(@as(usize, force.lance_size), gs.force(seat).?.units.items.len);
    try std.testing.expectEqual(log, gs.event_log.items.len);
    try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
}

test "a company makes at most its monthly upgrades whatever it could pay for" {
    // docs/p5d-conflict-world-design.md R13-D4: `npc_upgrades_per_month`.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13106 });
    defer gs.deinit();
    const id = try upgradeFixtureForTest(&gs, 1_000, 1_000_000_000);
    for (0..3) |_| {
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = 1_000, .hq = rivals.mercCompanyBaseHq(&gs, id).? });
        gs.next_listing_id += 1;
    }
    try std.testing.expectEqual(@as(usize, tuning.generation.npc_upgrades_per_month), try upgradeCompany(&gs, id, gs.clock.day_index));
    try std.testing.expectEqual(4 - @as(usize, tuning.generation.npc_upgrades_per_month), gs.market_listings.items.len);
}

test "no upgrade for an equal-BV mek only, a C-bill short of the margin, under its line, not whole or on its own contract, each drawing nothing and changing nothing" {
    // docs/p5d-conflict-world-design.md R13-D4.
    const Case = enum { equal_bv, short, under_line, not_whole, on_contract };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("upgrade case: {s}\n", .{@tagName(case)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 13107 });
        defer gs.deinit();
        const id = try upgradeFixtureForTest(&gs, 1_000_000, if (case == .short) -1 else 0);
        var buf: [17]types.UnitId = undefined;
        const units = try unitsOfForTest(&gs, id, &buf);
        switch (case) {
            .equal_bv => gs.market_listings.items[0].item_key = "LCT-1V",
            .short => {},
            .under_line => try rivals.takeMercCompanyHullForTest(&gs, id, gs.unit(units[15]).?.hull_instance_id),
            .not_whole => gs.unit(units[3]).?.armor_pct = 99,
            .on_contract => _ = try ownContractForTest(&gs, id, .active, gs.clock.day_index),
        }
        const before = digest.stateHash(&gs);
        try std.testing.expectEqual(@as(?UpgradePick, null), try upgradePick(gs.scratch(), &gs, id, gs.clock.day_index));
        try std.testing.expectEqual(@as(usize, 0), try upgradeCompany(&gs, id, gs.clock.day_index));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
}

test "a defrauded black-market upgrade loses its price and sells nothing" {
    // docs/p5d-conflict-world-design.md R13-D4, R9-D1, R9-D3: the fence's
    // roll on `.rivals` takes the price and the listing; its hull goes back
    // to DC's roster. Steer the roll with `.rivals` draws ahead of the buy.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    const Fixture = struct {
        fn make(gs: *GameState, burn: usize) !struct { id: types.MercCompanyId, hull: types.HullInstanceId } {
            const id = try upgradeFixtureForTest(gs, 1_000_000, 0);
            gs.market_listings.clearRetainingCapacity();
            try gs.faction_rosters.put(gs.allocator(), "DC", .empty);
            const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
            gs.next_hull_instance_id += 1;
            try gs.hull_instances.put(gs.allocator(), hull, .{ .id = hull, .base_key = "JR7-D", .owner = .market });
            try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull, .acquisition_type = .initial, .prior_owner_key = "DC" });
            try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = 1_000_000, .black_market = true, .planet_key = "luthien", .hull_instance_id = hull });
            gs.next_listing_id += 1;
            for (0..burn) |_| _ = gs.rng.random(.rivals).int(u32);
            return .{ .id = id, .hull = hull };
        }
    };
    const burn = for (0..64) |n| {
        var probe = GameState.init(outer.allocator(), .{ .seed = 13108 });
        const fx = try Fixture.make(&probe, n);
        _ = try upgradeCompany(&probe, fx.id, probe.clock.day_index);
        if (probe.hull_instances.get(fx.hull).?.owner == .faction) break n;
    } else return error.TestUnexpectedResult;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13108 });
    defer gs.deinit();
    const fx = try Fixture.make(&gs, burn);
    var buf: [17]types.UnitId = undefined;
    const units = try std.testing.allocator.dupe(types.UnitId, try unitsOfForTest(&gs, fx.id, &buf));
    defer std.testing.allocator.free(units);
    const funds = try rivals.mercCompanyFunds(&gs, fx.id);
    try std.testing.expectEqual(@as(usize, 1), try upgradeCompany(&gs, fx.id, gs.clock.day_index));
    try std.testing.expectEqual(funds - 1_000_000, try rivals.mercCompanyFunds(&gs, fx.id));
    try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    try std.testing.expect(std.mem.indexOfScalar(types.HullInstanceId, gs.faction_rosters.get("DC").?.items, fx.hull) != null);
    // Nothing sold: every mek it held still stands.
    for (units) |uid| try std.testing.expect(gs.unit(uid) != null);
    try std.testing.expectEqual(units.len, (try unitsOfForTest(&gs, fx.id, &buf)).len);
}

/// A band `band_key` company of sixteen crewed LCT-1Vs that took its band on
/// day 10, its funds at its reserve floor plus `above`, with
/// `npc_promotion_contracts` of its own contracts completed on day 20, and
/// the clock on day `today`.
fn promotionFixtureForTest(gs: *GameState, band_key: []const u8, today: u32, above: types.CBills) !types.MercCompanyId {
    try campaignForTest(gs);
    gs.clock.day_index = today;
    const id = try companyForTest(gs, 1, band_key, "luthien", &(.{"LCT-1V"} ** 16));
    gs.merc_companies.getPtr(id).?.band_since_day = 10;
    for (0..tuning.generation.npc_promotion_contracts) |_| _ = try ownContractForTest(gs, id, .completed, 20);
    (try rivals.mercCompanyBase(gs, id)).funds = try rivals.mercCompanyReserveFloor(gs, id) + above;
    return id;
}

test "a company is promoted one band after its days in band and completed contracts, whole of strength and at its floor, and not a day, a contract or a C-bill short" {
    // docs/p5d-conflict-world-design.md §L8, R13-D6.
    const due = 10 + tuning.generation.npc_promotion_min_days;
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 13109 });
        defer gs.deinit();
        const id = try promotionFixtureForTest(&gs, "band_3", due, 0);
        const step = (try bandChange(&gs, id, false)).?;
        try std.testing.expectEqual(Direction.promoted, step.direction);
        try std.testing.expectEqualStrings("band_4", step.band.key);
    }
    const Case = enum { a_day_early, a_contract_short, breached_since, completed_before, under_strength, a_cbill_short, last_band };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("promotion case: {s}\n", .{@tagName(case)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 13109 });
        defer gs.deinit();
        const id = try promotionFixtureForTest(&gs, if (case == .last_band) "band_5" else "band_3", if (case == .a_day_early) due - 1 else due, if (case == .a_cbill_short) -1 else 0);
        switch (case) {
            .a_contract_short => {
                const first = for (gs.contracts.values()) |c| {
                    if (rivals.ownedByMercCompany(gs.contractOutfit(&c), id)) break c.id;
                } else return error.TestUnexpectedResult;
                _ = gs.contracts.orderedRemove(first);
            },
            .breached_since => _ = try ownContractForTest(&gs, id, .breached, 10),
            // Its contracts ended the day before it took its band.
            .completed_before => for (gs.contracts.values()) |*c| {
                c.end_day = 9;
            },
            .under_strength => gs.unit(gs.units.keys()[gs.units.count() - 1]).?.pilot = .none,
            .a_day_early, .a_cbill_short, .last_band => {},
        }
        try std.testing.expectEqual(@as(?BandStep, null), try bandChange(&gs, id, false));
    }
}

test "a company whose ladder sold a line unit is demoted one band, never below the first" {
    // docs/p5d-conflict-world-design.md R13-D6.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13110 });
    defer gs.deinit();
    const id = try promotionFixtureForTest(&gs, "band_3", 10 + tuning.generation.npc_promotion_min_days, 0);
    // Demotion wins over a promotion it would otherwise have earned.
    const step = (try bandChange(&gs, id, true)).?;
    try std.testing.expectEqual(Direction.demoted, step.direction);
    try std.testing.expectEqualStrings("band_1_2", step.band.key);
    gs.merc_companies.getPtr(id).?.band_key = "band_1_2";
    try std.testing.expectEqual(@as(?BandStep, null), try bandChange(&gs, id, true));
}
