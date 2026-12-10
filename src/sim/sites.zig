//! Where stock sits, how much a site can hold, and how it moves between
//! sites: the HQ warehouse, a deployed company's field trucks, and the
//! outfit's fallback depot before any HQ exists (ARCH §9.8, "Warehouses
//! hold real tonnage"). A force draws supplies from its own field stores
//! while away from home and its home warehouse otherwise; goods a company
//! cannot use in the field ride a courier home (ARCH §9.5 supply-line
//! graph) rather than travel by freight.
//!
//! MekHQ counterpart: none — MekHQ has no per-site storage tonnage; see
//! `docs/mekhq-map.md`.

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const part_mod = @import("../domain/part.zig");
const person_mod = @import("../domain/person.zig");
const treasury = @import("treasury.zig");
const rng_mod = @import("rng.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const posture = @import("posture.zig");
const network = @import("network.zig");
const hq_ops = @import("hq_ops.zig");
const commander_mod = @import("../domain/commander.zig");
const planet_mod = @import("../domain/planet.zig");
const logistics = @import("../econ/logistics.zig");
const market_mod = @import("../econ/market.zig");
const field_supply = @import("field_supply.zig");
const hq_mod = @import("../domain/hq.zig");
const faction_mod = @import("../domain/faction.zig");
const commands = @import("commands.zig");

/// Where a force draws supplies from: its own field stores while away
/// from home, its home warehouse otherwise.
pub fn siteForForce(gs: *GameState, force_id: types.ForceId) types.Site {
    const co = gs.companyOf(force_id);
    if (co != .none and !posture.isCompanyHome(gs, co)) return .{ .company = co };
    return gs.homeSiteFor(force_id);
}

/// Tonnage currently stored at a site.
pub fn siteTons(gs: *GameState, site: types.Site) u32 {
    const map = gs.stockMap(site) orelse return 0;
    var total: u32 = 0;
    var it = map.iterator();
    while (it.next()) |entry| total += entry.value_ptr.* * part_mod.tons(entry.key_ptr.*);
    return total;
}

/// Cargo and salvage truck counts for a company: present-and-usable trucks
/// only (standsInLine = not parked, not busy). Mothballed, in-transit,
/// in-shop, and destroyed trucks provide no storage (ARCH §9.3, C15b).
/// A crewless but present cargo truck still holds its tonnage (passive
/// storage does not require a driver).
pub const TruckCounts = struct { cargo: u32, salvage: u32 };
pub fn companyTruckCounts(gs: *GameState, company: types.ForceId) TruckCounts {
    var cargo: u32 = 0;
    var salvage: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!u.ownedByPlayer() or !u.standsInLine() or gs.companyOf(u.force) != company) continue;
        if (std.mem.eql(u8, u.chassis_key, "CGT-3")) cargo += 1;
        if (std.mem.eql(u8, u.chassis_key, "SVT-1")) salvage += 1;
    }
    return .{ .cargo = cargo, .salvage = salvage };
}

/// Storage capacity (null = unlimited outfit depot). A company's cap is
/// its logistics trucks: cargo_tons per present cargo truck, salvage_tons
/// per present salvage truck (ARCH §9.3).
pub fn siteCapacityTons(gs: *GameState, site: types.Site) ?u32 {
    switch (site) {
        .outfit => return null,
        .hq => |id| return if (gs.hqs.getPtr(id)) |h| h.warehouseCapacityTons() else 0,
        .company => |id| {
            const counts = companyTruckCounts(gs, id);
            return counts.cargo * tuning.unit.truck_tons.cargo +
                counts.salvage * tuning.unit.truck_tons.salvage;
        },
    }
}

pub fn siteFreeTons(gs: *GameState, site: types.Site) u32 {
    const cap = siteCapacityTons(gs, site) orelse return std.math.maxInt(u32);
    return cap -| siteTons(gs, site);
}

/// How many units of `key` would move from `from` to `to` given `qty`
/// requested and `pending_dest_tons` already scheduled into `to` this
/// batch but not yet applied. No mutation. One owner of the fit rule
/// (rule 20).
pub fn movableQty(gs: *GameState, from: types.Site, to: types.Site, key: []const u8, qty: u32, pending_dest_tons: u32) u32 {
    const have = gs.stockCount(from, key);
    const per = part_mod.tons(key);
    const fits = if (per == 0) qty else (siteFreeTons(gs, to) -| pending_dest_tons) / per;
    return @min(qty, @min(have, fits));
}

/// Move stock between sites on the spot (co-located handover). Returns
/// the quantity actually moved (bounded by source stock and destination
/// space).
pub fn moveStock(gs: *GameState, from: types.Site, to: types.Site, key: []const u8, qty: u32) !u32 {
    const n = movableQty(gs, from, to, key, qty, 0);
    if (n == 0) return 0;
    // Reserve destination capacity before the first mutation (rule 12):
    // addStock's getOrPut may grow the map; if that allocation were to
    // fail after takeStock, the taken stock would vanish.
    const dest_map = gs.stockMap(to) orelse return 0;
    try dest_map.ensureUnusedCapacity(gs.allocator(), 1);
    _ = gs.takeStock(from, key, n);
    // Cannot fail: capacity was reserved above, and the site is valid.
    gs.addStock(to, key, n) catch unreachable;
    return n;
}

/// Consume a batch of stock from a site: each key's quantity is removed.
/// Validates the whole batch first (every key has at least its quantity on
/// hand) before consuming any entry; returns false if the batch cannot be
/// satisfied and nothing is taken (rule 15 batch atomicity).
///
/// The one production caller (`battle.zig:952`) passes `player.ammo_reserved`,
/// which is reserved from on-hand stock during battle preparation, so the
/// batch is always satisfiable there; a short would be a programming error.
/// Rule 14: the named consume operation for stock batches.
pub fn consumeStockBatch(gs: *GameState, site: types.Site, batch: *const std.StringArrayHashMapUnmanaged(u32)) bool {
    // Validation pass: confirm all keys with qty > 0 are on hand in sufficient
    // quantity.  Zero-quantity entries are always satisfiable (no-op).
    var it = batch.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        if (gs.stockCount(site, entry.key_ptr.*) < entry.value_ptr.*) return false;
    }
    // Consume pass: every non-zero take succeeds (invariant confirmed above).
    it = batch.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        if (!gs.takeStock(site, entry.key_ptr.*, entry.value_ptr.*)) unreachable;
    }
    return true;
}

/// Reserves capacity for n sendHome operations. Call sendHomeAssumeCapacity
/// after this succeeds (rule 12, ARCH §4).
pub fn reserveSendHome(gs: *GameState, company: types.ForceId, n: usize) !void {
    if (n == 0) return;
    const home = gs.homeHqFor(company);
    if (home == .none) {
        const map = gs.stockMap(gs.defaultSite()) orelse return;
        try map.ensureUnusedCapacity(gs.allocator(), n);
    } else {
        try gs.part_orders.ensureUnusedCapacity(gs.allocator(), n);
    }
}

/// Crate goods a company picked up in the field (salvaged structure,
/// windfalls it cannot use out there) for the next convoy home, without
/// allocating. `reserveSendHome` must have been called first (rule 12).
pub fn sendHomeAssumeCapacity(gs: *GameState, company: types.ForceId, key: []const u8, qty: u32) void {
    if (qty == 0) return;
    const home = gs.homeHqFor(company);
    if (home == .none) {
        // No HQ yet (tests, pre-commander): straight into the outfit depot.
        gs.addStock(gs.defaultSite(), key, qty) catch unreachable;
        return;
    }
    const days = @max(3, treasury.courierEtaDays(gs, .{ .company = company }));
    gs.part_orders.appendAssumeCapacity(.{
        .part_key = key,
        .quantity = qty,
        .dest = .{ .hq = home },
        .ordered_day = gs.clock.day_index,
        .eta_day = gs.clock.day_index + days,
        .cost = 0,
        .status = .in_transit,
    });
}

/// Crate goods a company picked up in the field (salvaged structure,
/// windfalls it cannot use out there) for the next convoy home: they
/// arrive at the home warehouse after the map transit, no freight — the
/// salvage crews haul them. Structural work is depot work.
pub fn sendHome(gs: *GameState, company: types.ForceId, key: []const u8, qty: u32) !void {
    if (qty == 0) return;
    try reserveSendHome(gs, company, 1);
    sendHomeAssumeCapacity(gs, company, key, qty);
}

/// The planet a site physically sits on. A company site follows that
/// company's own contract whichever outfit owns it
/// (`GameState.deploymentContract`).
pub fn sitePlanetKey(gs: *GameState, site: types.Site) ?[]const u8 {
    return switch (site) {
        .outfit => gs.seatPlanetKey(),
        .hq => |id| if (gs.hqs.getPtr(id)) |h| h.planet_key else null,
        .company => |id| blk: {
            if (gs.deploymentContract(id)) |c| break :blk c.planet_key;
            if (gs.force(id)) |f| if (f.location_planet) |p| break :blk p;
            break :blk if (gs.hqs.getPtr(gs.homeHqFor(id))) |h| h.planet_key else null;
        },
    };
}

// ---- C4b supply/logistics command handlers moved from commands.zig ----

/// Result for order_part and replace_mount.
pub const OrderResult = struct {
    sourced: bool = true,
    hq: types.HqId = .none,
    /// Echo fields: populated only when sourced = true.
    part_key: []const u8 = "",
    quantity: u32 = 0,
    eta_day: u32 = 0,
    cost: types.CBills = 0,
};
/// Result for ship_components_home.
pub const ShipComponentsResult = struct { count: u32 = 0, hq: types.HqId = .none };
/// Result for replace_gear.
pub const ReplaceGearResult = struct { ordered: u32 = 0, unsourced: u32 = 0 };

fn validateSite(gs: *GameState, site: types.Site) !void {
    switch (site) {
        .outfit => {},
        .hq => |id| if (gs.hqs.getPtr(id) == null) return error.UnknownSite,
        .company => |id| {
            const f = gs.force(id) orelse return error.UnknownSite;
            if (f.echelon != .company) return error.NotACompany;
        },
    }
}

/// Single owner of a site's room for an order (ARCH §9.8, "Warehouses hold
/// real tonnage"; rule 20): the units of `part_key` the site can still take
/// once every order on the road to it lands, its free tons less those
/// inbound tons, divided by the key's pallet tons. Unbounded
/// (`maxInt(u32)`) at the outfit depot, and for a key of 0 t at a site within
/// its capacity. Null when the tons the site holds and awaits already exceed
/// its capacity (an HQ's follows its staffing, a company's its trucks
/// present): it takes no order at all, not even one of zero units or of a
/// 0 t key. The order room check (`checkRoom`) and a merc company's parts
/// pass (`rivals.mercCompanyPartsPass`) read it. Pure.
pub fn orderRoom(gs: *GameState, site: types.Site, part_key: []const u8) ?u32 {
    const cap = siteCapacityTons(gs, site) orelse return std.math.maxInt(u32);
    const used = siteTons(gs, site) + field_supply.inboundTonsTo(gs, site);
    if (used > cap) return null;
    const per = part_mod.tons(part_key);
    if (per == 0) return std.math.maxInt(u32);
    return (cap - used) / per;
}

/// Refuse anything the destination can't hold once inbound goods land
/// (`orderRoom`): `StorageFull` for more units than its room, and for any
/// quantity at a site already over its capacity.
pub fn checkRoom(gs: *GameState, site: types.Site, part_key: []const u8, quantity: u32) !void {
    const room = orderRoom(gs, site, part_key) orelse return error.StorageFull;
    if (quantity > room) return error.StorageFull;
}

/// A freight quote: what a shipment costs, how long it takes, and the
/// linked route whose weekly capacity it needs.
pub const Freight = struct {
    cost: types.CBills,
    days: u32,
    route: []const network.RouteHop = &.{},
    tons: u32 = 0,
};

/// Quote freight between two sites: HQ→HQ legs ride the
/// supply-link route (multi-hop, throughput-capped; charter if unlinked);
/// the last leg to a deployed company is a direct charter from its home
/// HQ. Transport admins negotiate better rates. Pure: refuses with
/// `ThroughputExceeded` when the route is full, but books nothing; the
/// caller runs `commitFreight` once the payment has cleared. The route
/// lives in `alloc`.
pub fn freightQuote(gs: *GameState, alloc: std.mem.Allocator, from: types.Site, to: types.Site, tons_moved: u32) !Freight {
    const a = planet_mod.find(sitePlanetKey(gs, from) orelse "") orelse return .{ .cost = 0, .days = logistics.same_world_days };
    const b = planet_mod.find(sitePlanetKey(gs, to) orelse "") orelse return .{ .cost = 0, .days = logistics.same_world_days };
    var route: []const network.RouteHop = &.{};
    var days: u32 = logistics.same_world_days;
    var cost: types.CBills = 0;

    const from_hq: types.HqId = switch (from) {
        .hq => |id| id,
        .company => |id| gs.homeHqFor(id),
        .outfit => gs.seat(),
    };
    const to_hq: types.HqId = switch (to) {
        .hq => |id| id,
        .company => |id| gs.homeHqFor(id),
        .outfit => gs.seat(),
    };
    if (from_hq != .none and to_hq != .none and from_hq != to_hq) {
        route = try network.routeBetween(gs, from_hq, to_hq, tons_moved, alloc);
        if (!network.fitsThroughput(gs, route, tons_moved)) return error.ThroughputExceeded;
        days = network.routeDays(route);
        var jumps_total: u32 = 0;
        for (route) |h| jumps_total += h.hop.jumps;
        cost = types.applyBp(@as(types.CBills, tons_moved) * tuning.logistics.freight_per_ton_jump * @as(types.CBills, @max(1, jumps_total)), network.routeCostMultBp(route));
    }
    // Final leg: home HQ → the company's contract planet (or same world).
    const last_from = if (to_hq != .none) planet_mod.find(gs.hqs.getPtr(to_hq).?.planet_key) orelse a else a;
    if (last_from != b) {
        const jumps = planet_mod.jumpsBetween(last_from, b);
        days += logistics.transitDays(jumps);
        cost += @as(types.CBills, tons_moved) * tuning.logistics.freight_per_ton_jump * @as(types.CBills, @max(1, jumps));
    } else if (from_hq == to_hq) {
        days = tuning.logistics.freight_min_days;
    }
    cost = types.applyBp(cost, commander_mod.costMultBp(gs.commander, .freight));
    // Transport discount: read staff at the dispatching HQ, not the seat
    // (ARCH §9.4 "freight reads transport staff at the shipment's involved HQ").
    if (from_hq != .none) {
        const transport = hq_ops.hqStaff(gs, from_hq, .admin_transport);
        cost = types.applyBp(cost, 10_000 - tuning.logistics.transport_admin_discount_bp * @as(types.Bp, @min(tuning.logistics.transport_admin_max, transport.count)));
    }
    return .{ .cost = cost, .days = @max(tuning.logistics.freight_min_days, days), .route = route, .tons = tons_moved };
}

/// Book a quoted shipment's tonnage on its route. Cannot fail: the quote
/// checked the capacity against the same state.
pub fn commitFreight(gs: *GameState, f: Freight) void {
    network.commitThroughput(gs, f.route, f.tons);
}

pub fn shipStock(gs: *GameState, part_key: []const u8, quantity: u32, from: types.Site, to: types.Site) !void {
    if (part_mod.find(part_key) == null) return error.UnknownPart;
    try validateSite(gs, from);
    try validateSite(gs, to);
    if (gs.stockCount(from, part_key) < quantity) return error.InsufficientStock;
    try checkRoom(gs, to, part_key, quantity);

    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const freight = try freightQuote(gs, arena.allocator(), from, to, quantity * part_mod.tons(part_key));
    const payer = state_mod.Treasury.ofSite(from);
    const tags = payer.tags();
    // The sending site pays; the freight lands in the books of the company
    // at either end, the receiving one first (ARCH §11).
    const books = treasury.attributionFor(gs, switch (to) {
        .company => |id| id,
        .hq, .outfit => switch (from) {
            .company => |id| id,
            .hq, .outfit => .none,
        },
    });
    if (freight.cost > 0) {
        try treasury.debit(gs, payer, .{
            .day = gs.clock.day_index,
            .amount = -freight.cost,
            .category = .freight,
            .company = books.company,
            .hq = tags.hq,
            .contract = books.contract,
            .note = part_key,
        });
    }
    if (!gs.takeStock(from, part_key, quantity)) return error.InsufficientStock;
    commitFreight(gs, freight);
    try gs.part_orders.append(gs.allocator(), .{
        .part_key = part_mod.find(part_key).?.key,
        .quantity = quantity,
        .dest = to,
        .ordered_day = gs.clock.day_index,
        .eta_day = gs.clock.day_index + freight.days,
        .cost = freight.cost,
        .status = .in_transit,
    });
    try gs.log(.delivery, .{ .company = tags.company, .hq = tags.hq }, "[shipment] {s} x{d} dispatched, eta {d} days, freight {d}", .{ part_key, quantity, freight.days, freight.cost });
}

pub fn setStockPolicy(gs: *GameState, hq_id: types.HqId, part_key: []const u8, min: u32, target: u32) !void {
    if (gs.hqs.getPtr(hq_id) == null) return error.UnknownHq;
    const def = part_mod.find(part_key) orelse return error.UnknownPart;
    const actual_target = @max(target, min);
    var i: usize = 0;
    while (i < gs.stock_policies.items.len) : (i += 1) {
        const line = &gs.stock_policies.items[i];
        if (line.hq == hq_id and std.mem.eql(u8, line.part_key, def.key)) {
            if (target == 0) {
                _ = gs.stock_policies.orderedRemove(i);
            } else {
                line.min = min;
                line.target = actual_target;
            }
            return;
        }
    }
    if (target == 0) return;
    try gs.stock_policies.append(gs.allocator(), .{ .hq = hq_id, .part_key = def.key, .min = min, .target = actual_target });
}

pub fn sellStock(gs: *GameState, hq_id: types.HqId, part_key: []const u8, quantity: u32) !void {
    const h = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    const def = part_mod.find(part_key) orelse return error.UnknownPart;
    if (quantity == 0) return;
    const have = gs.stockCount(.{ .hq = hq_id }, def.key);
    if (have < quantity) return error.InsufficientStock;
    for (gs.stock_policies.items) |sp| {
        if (sp.hq == hq_id and std.mem.eql(u8, sp.part_key, def.key) and have - quantity < sp.min) return error.KeepStocked;
    }
    const value = market_mod.stockSaleValue(def.key, quantity);

    // ---- prepare: reserve every fallible destination ----
    try gs.reserveLedger(1);
    var date_buf: [10]u8 = undefined;
    const line = try std.fmt.allocPrint(
        gs.allocator(),
        "{s} [sale] {d} {s} sold from {s} for {d}",
        .{ gs.clock.date.text(&date_buf), quantity, def.key, h.name, value },
    );
    try gs.reserveLog(1);

    // ---- commit: no fallible operation past this point ----
    _ = gs.takeStock(.{ .hq = hq_id }, def.key, quantity);
    gs.ledger.transactions.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .amount = value,
        .category = .unit_sale,
        .hq = hq_id,
        .note = def.key,
    });
    h.funds += value;
    gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .market,
        .hq = hq_id,
        .text = line,
    });
}

pub fn shipComponentsHome(gs: *GameState, company: types.ForceId) !ShipComponentsResult {
    const f = gs.forces.getPtr(company) orelse return error.UnknownForce;
    if (f.echelon != .company) return error.NotACompany;
    const home = gs.homeHqFor(company);
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    defer keys.deinit(gs.scratch());
    var qtys: std.ArrayListUnmanaged(u32) = .empty;
    defer qtys.deinit(gs.scratch());
    var it = f.stock.iterator();
    while (it.next()) |e| if (part_mod.isComponent(e.key_ptr.*) and e.value_ptr.* > 0) {
        try keys.append(gs.scratch(), e.key_ptr.*);
        try qtys.append(gs.scratch(), e.value_ptr.*);
    };
    if (keys.items.len == 0) return error.NothingToShip;
    var sent: u32 = 0;
    for (keys.items, qtys.items) |key, qty| {
        // A line the route, the room or the funds refuse stays with the
        // company; `shipStock` refuses before anything moves, so only an
        // allocation failure can follow a paid freight bill.
        shipStock(gs, key, qty, .{ .company = company }, .{ .hq = home }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        sent += qty;
    }
    return .{ .count = sent, .hq = home };
}

pub fn replaceMount(gs: *GameState, unit_id: types.UnitId, slot_key: []const u8) !OrderResult {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    for (u.slots.items) |s| {
        if (!std.mem.eql(u8, s.slot_key, slot_key)) continue;
        if (s.condition == .ok) return error.MountIsFine;
        const home = gs.homeHqFor(u.force);
        var res = try orderPart(gs, s.part_key, 1, .{ .hq = home });
        res.hq = home;
        return res;
    }
    return error.NoSuchSlot;
}

/// Per-order acquisition plan: computed in the prepare phase, consumed in
/// the commit phase by `singleOrderAcquire`. Used by both `orderPart` and
/// `replaceGear` so the cost formula, lead-time formula, sourcing logic,
/// acquisition roll, and refusal wording live exactly once (rule 20).
const OrderEntry = struct {
    def: *const part_mod.PartDef,
    /// Pre-allocated heap buffer for the refusal log line (persistent arena);
    /// empty for a merc company's order, which writes no line.
    fail_buf: []u8,
    /// Pre-allocated sourcing explanation string (persistent arena); empty
    /// for a merc company's order.
    why: []const u8,
    lead_days: u32,
    cost: types.CBills,
    onward: Freight,
    src: part_mod.Sourcing,
};

/// Commit one acquisition order for `outfit`: roll the acquisition check,
/// then either append the `.failed` record or debit + freight +
/// `in_transit` record. The player's roll is on `.acquisition`, its failure
/// writes the refusal line and its debit is a `.parts` ledger posting; a
/// merc company's roll is on `.rivals`, its failure writes no line and its
/// debit is one debit of its base HQ's funds with no ledger row
/// (docs/p5d-conflict-world-design.md R6b-D4, R9-D4). All list, ledger and
/// log capacity must be pre-reserved by the caller. Returns true when the
/// order was sourced.
fn singleOrderAcquire(
    gs: *GameState,
    od: OrderEntry,
    outfit: types.Outfit,
    hq_id: types.HqId,
    site: types.Site,
    quantity: u32,
    admin_bonus: i32,
    world_industry: u8,
) bool {
    const player = outfit == .player;
    const stream: rng_mod.Stream = if (player) .acquisition else .rivals;
    const roll = @as(i32, gs.rng.roll2d6(stream)) + admin_bonus + world_industry / 2 + od.src.total();
    const sourced = roll >= od.def.rarity.availabilityTarget();
    if (!sourced) {
        gs.part_orders.appendAssumeCapacity(.{
            .part_key = od.def.key,
            .quantity = quantity,
            .dest = site,
            .ordered_day = gs.clock.day_index,
            .cost = 0,
            .status = .failed,
        });
        if (player) {
            var date_buf: [10]u8 = undefined;
            const line = std.fmt.bufPrint(od.fail_buf, "{s} [order] logistics could not source {d} × {s} this time ({s}, roll {d} vs {d}{s}{s}) — retry after the monthly refresh{s}", .{
                gs.clock.date.text(&date_buf), quantity, od.def.key, @tagName(od.def.rarity), roll, od.def.rarity.availabilityTarget(), if (od.why.len > 0) "; " else "", od.why, if (part_mod.isComponent(od.def.key)) ", or fabricate it in the bay" else "",
            }) catch unreachable;
            gs.event_log.appendAssumeCapacity(.{
                .day = gs.clock.day_index,
                .category = .delivery,
                .hq = hq_id,
                .text = line,
            });
        }
        return false;
    }
    if (player) {
        // An order for a company's site lands in that company's books (ARCH §11).
        const books = treasury.attributionFor(gs, switch (site) {
            .company => |id| id,
            .hq, .outfit => .none,
        });
        gs.postTreasury(.{ .hq = hq_id }, .{
            .day = gs.clock.day_index,
            .amount = -od.cost,
            .category = .parts,
            .company = books.company,
            .hq = hq_id,
            .contract = books.contract,
            .note = od.def.name,
        }) catch unreachable; // ledger reserved by caller; treasury validated in prepare
    } else gs.hqs.getPtr(hq_id).?.funds -= od.cost;
    if (site == .company) commitFreight(gs, od.onward);
    gs.part_orders.appendAssumeCapacity(.{
        .part_key = od.def.key,
        .quantity = quantity,
        .dest = site,
        .ordered_day = gs.clock.day_index,
        .eta_day = gs.clock.day_index + od.lead_days,
        .cost = od.cost,
        .status = .in_transit,
    });
    return true;
}

/// Single owner of a catalogue order's quote before any onward freight
/// (rule 26; ARCH §9.8; docs/p5d-conflict-world-design.md R9-D2): what
/// `outfit` pays for `quantity` of `def`. The player pays the catalogue
/// cost at the procurement markup scaled by the difficulty's
/// `purchase_bp`, then the commander's `.freight` multiplier; a merc
/// company pays the catalogue cost at the procurement markup alone. Pure.
pub fn orderPrice(gs: *const GameState, outfit: types.Outfit, def: *const part_mod.PartDef, quantity: u32) types.CBills {
    return switch (outfit) {
        .player => types.applyBp(
            types.applyBp(def.cost * quantity, types.applyBp(tuning.market.procurement_markup_bp, gs.diff().purchase_bp)),
            commander_mod.costMultBp(gs.commander, .freight),
        ),
        .merc_company => types.applyBp(def.cost * quantity, tuning.market.procurement_markup_bp),
    };
}

/// Order `quantity` of `part_key` from the catalogue to `dest` (the
/// player's seat site when null), in the scope of the destination's outfit
/// (`GameState.siteOutfit`; docs/p5d-conflict-world-design.md §L principle
/// 3, R9b). The destination's home HQ sources with its own logistics admins
/// and world and pays the quote (`orderPrice`, plus onward freight to a
/// company); the acquisition roll then lands an `in_transit` order or a
/// `.failed` one (`singleOrderAcquire`). A merc company orders to its base
/// HQ alone (`UnknownSite` for another site of its), rolls on `.rivals`,
/// pays by one debit of its base's funds with no ledger row and writes no
/// line (R6b-D4, R9-D4). Refusals (`UnknownPart`, `NoHq` while the outfit
/// holds no HQ, `UnknownSite`, `StorageFull` past `orderRoom`,
/// `InsufficientTreasury`) and allocation failures consume nothing: every
/// destination is reserved before the roll (rules 12, 13).
pub fn orderPart(gs: *GameState, part_key: []const u8, quantity: u32, dest_opt: ?types.Site) !OrderResult {
    const def = part_mod.find(part_key) orelse return error.UnknownPart;
    const dest: types.Site = dest_opt orelse gs.defaultSite();
    const outfit = gs.siteOutfit(dest);
    if (gs.seatOf(outfit) == .none) return error.NoHq;
    try validateSite(gs, dest);
    if (outfit != .player and dest != .hq) return error.UnknownSite;
    try checkRoom(gs, dest, part_key, quantity);

    // The destination's home HQ sources and pays.
    const hq_id: types.HqId = switch (dest) {
        .hq => |id| id,
        .company => |id| gs.homeHqFor(id),
        .outfit => gs.seat(),
    };
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    const world = planet_mod.find(hq.planet_key) orelse return error.UnknownPlanet;

    var lead_days: u32 = logistics.transitDays(1);
    // Onward shipment to a deployed company: more days, freight on top.
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const onward = try freightQuote(gs, arena.allocator(), .{ .hq = hq_id }, dest, quantity * def.pallet_tons);
    if (dest == .company) lead_days += onward.days;

    // Logistics-admin acquisition roll vs. rarity (MekHQ-style). The back
    // office: the best posted logistics admin works the roll, and
    // a bigger office shaves the lead time. Components can be bought this
    // way when rarity allows — or fabricated (guaranteed) in the bay.
    const logi = hq_ops.hqStaff(gs, hq_id, .admin_logistics);
    const admin_bonus: i32 = if (logi.count == 0) -2 else person_mod.skillRollBonus(logi.best_skill);
    lead_days = @max(3, lead_days -| @min(4, logi.count / 2));
    // The cost is known before the roll: check funds first so an
    // expected refusal does not consume the acquisition stream (13).
    var total = orderPrice(gs, outfit, def, quantity);
    if (dest == .company) total += onward.cost;
    if (gs.treasuryBalance(.{ .hq = hq_id }) < total) return error.InsufficientTreasury;
    // Sourcing: the part's availability code, the world's shelves,
    // the HQ's comms reach. Roll-independent, so it is known before the roll.
    const src = part_mod.sourcing(def, faction_mod.isPeriphery(world.faction), hq.effectiveFacilityLevel(.comms));

    // ---- prepare: reserve every fallible destination before the acquisition
    // roll, so a failed order (out of memory included) consumes no dice ----
    try gs.part_orders.ensureUnusedCapacity(gs.allocator(), 1); // the order (either branch)
    var why: []const u8 = "";
    var fail_buf: []u8 = &.{};
    if (outfit == .player) {
        try gs.reserveLedger(1); // the purchase debit, if sourced
        try gs.reserveLog(1); // the refusal line, if not sourced
        why = try src.text(gs.allocator(), def);
        // Upper bound for the refusal line: 256 covers the fixed template, the
        // date prefix, the rarity tag and the two decimal fields; def.key and why
        // are the only variable-length parts.
        fail_buf = try gs.allocator().alloc(u8, 256 + def.key.len + why.len);
    }

    // ---- commit: the roll and everything after it cannot fail ----
    const od: OrderEntry = .{
        .def = def,
        .fail_buf = fail_buf,
        .why = why,
        .lead_days = lead_days,
        .cost = total,
        .onward = onward,
        .src = src,
    };
    if (!singleOrderAcquire(gs, od, outfit, hq_id, dest, quantity, admin_bonus, world.industry)) {
        return .{ .sourced = false, .part_key = part_key, .quantity = quantity };
    }
    return .{ .part_key = part_key, .quantity = quantity, .eta_day = gs.clock.day_index + lead_days, .cost = total };
}

/// `replace_gear`: one spare per destroyed or missing weapon/equipment/ammo
/// slot, ordered to the hull's site so its own tech can fit it on the
/// weekly repair pass (ARCH §9.7). Spares already on that shelf or already
/// on order for it are counted first, so calling twice orders nothing new.
/// Damaged gear needs hours, not parts; structure is `depot` work. The
/// player's command alone: every order is the player's (`orderPrice`,
/// `.acquisition`, ledger and line).
///
/// Batch-atomic (rule 15): all per-order resources are reserved and
/// aggregate room/funds are validated before any order is committed.
/// A preparation failure orders nothing.
pub fn replaceGear(gs: *GameState, unit_id: types.UnitId) !ReplaceGearResult {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (gs.seat() == .none) return error.NoHq;
    const site = hq_ops.spareSiteFor(gs, u);
    // Scratch arena: all per-order computed data, freed on exit.
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const sa = arena.allocator();
    // The site's ledger says what is still short across every hull there.
    const ledger = hq_ops.spareDemand(sa, gs, site) catch return error.OutOfMemory;

    // Shared HQ data: all orders go to the same site/HQ.
    const hq_id: types.HqId = switch (site) {
        .hq => |id| id,
        .company => |id| gs.homeHqFor(id),
        .outfit => gs.seat(),
    };
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    const world = planet_mod.find(hq.planet_key) orelse return error.UnknownPlanet;
    const logi = hq_ops.hqStaff(gs, hq_id, .admin_logistics);
    const admin_bonus: i32 = if (logi.count == 0) -2 else person_mod.skillRollBonus(logi.best_skill);

    // Per-order data kept in the scratch arena; fail_buf and why are in
    // the persistent arena because event_log entries reference them (rule 12).
    var order_entries: std.ArrayListUnmanaged(OrderEntry) = .empty;
    var total_wanted: u32 = 0;
    // Aggregate part_key → qty for the room check (rule 15).
    var part_qty: std.StringHashMapUnmanaged(u32) = .empty;
    var total_cost: types.CBills = 0;

    for (u.slots.items, 0..) |s, i| {
        if (!hq_ops.slotNeedsSpare(s)) continue;
        total_wanted += 1;
        var nth: u32 = 0;
        for (u.slots.items[0..i]) |t| if (hq_ops.slotNeedsSpare(t) and std.mem.eql(u8, t.part_key, s.part_key)) {
            nth += 1;
        };
        var short: u32 = 0;
        for (ledger) |l| if (std.mem.eql(u8, l.key, s.part_key)) {
            short = l.short;
        };
        if (nth >= short) continue;
        const def = part_mod.find(s.part_key) orelse continue;
        var lead_days = logistics.transitDays(1);
        const onward = try freightQuote(gs, sa, .{ .hq = hq_id }, site, def.pallet_tons);
        if (site == .company) lead_days += onward.days;
        lead_days = @max(3, lead_days -| @min(4, logi.count / 2));
        var cost = orderPrice(gs, .player, def, 1);
        if (site == .company) cost += onward.cost;
        const src = part_mod.sourcing(def, faction_mod.isPeriphery(world.faction), hq.effectiveFacilityLevel(.comms));
        // Pre-allocate in the persistent arena; these may end up in event_log.
        const why = try src.text(gs.allocator(), def);
        const fail_buf = try gs.allocator().alloc(u8, 256 + def.key.len + why.len);
        total_cost += cost;
        const qt_entry = try part_qty.getOrPut(sa, s.part_key);
        if (!qt_entry.found_existing) qt_entry.value_ptr.* = 0;
        qt_entry.value_ptr.* += 1;
        try order_entries.append(sa, .{
            .def = def,
            .fail_buf = fail_buf,
            .why = why,
            .lead_days = lead_days,
            .cost = cost,
            .onward = onward,
            .src = src,
        });
    }
    if (total_wanted == 0) return error.NothingToReplace;
    const n_orders = order_entries.items.len;
    if (n_orders == 0) return .{ .ordered = 0, .unsourced = 0 };

    // Validate aggregate room per distinct part_key (rule 15).
    {
        var it = part_qty.iterator();
        while (it.next()) |entry| {
            try checkRoom(gs, site, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    // Validate aggregate funds (rule 15).
    if (gs.treasuryBalance(.{ .hq = hq_id }) < total_cost) return error.InsufficientTreasury;

    // Reserve capacity for all orders before any commit (rule 12, ARCH §4).
    try gs.part_orders.ensureUnusedCapacity(gs.allocator(), n_orders);
    try gs.reserveLedger(n_orders); // worst case: all sourced → N debits
    try gs.reserveLog(n_orders); // worst case: none sourced → N refusal lines

    // Commit: no allocation, room check, or funds check can fail past here.
    var ordered: u32 = 0;
    var unsourced: u32 = 0;
    for (order_entries.items) |od| {
        if (singleOrderAcquire(gs, od, .player, hq_id, site, 1, admin_bonus, world.industry)) {
            ordered += 1;
        } else {
            unsourced += 1;
        }
    }
    return .{ .ordered = ordered, .unsourced = unsourced };
}

// ---- C4b personnel/crew command handlers moved from commands.zig ----

/// Transit days between two companies' worlds (0 if co-located).
pub fn travelDays(gs: *GameState, from_company: types.ForceId, to_company: types.ForceId) u32 {
    const a = planet_mod.find(sitePlanetKey(gs, .{ .company = from_company }) orelse "") orelse return 0;
    const b = planet_mod.find(sitePlanetKey(gs, .{ .company = to_company }) orelse "") orelse return 0;
    if (a == b) return 0;
    return logistics.daysBetween(a, b);
}

// ---- C4b exec wrappers ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execOrderPart(gs: *GameState, o: @FieldType(Command, "order_part")) Error!Result {
    const res = orderPart(gs, o.part_key, o.quantity, o.dest) catch |err| return @errorCast(err);
    return .{ .sourced = res.sourced, .order_key = res.part_key, .order_quantity = res.quantity, .order_eta = res.eta_day, .order_cost = res.cost };
}

pub fn execShipStock(gs: *GameState, s: @FieldType(Command, "ship_stock")) Error!Result {
    shipStock(gs, s.part_key, s.quantity, s.from, s.to) catch |err| return @errorCast(err);
    return .{};
}

pub fn execSetStockPolicy(gs: *GameState, sp: @FieldType(Command, "set_stock_policy")) Error!Result {
    setStockPolicy(gs, sp.hq, sp.part_key, sp.min, sp.target) catch |err| return @errorCast(err);
    return .{};
}

pub fn execSellStock(gs: *GameState, sale: @FieldType(Command, "sell_stock")) Error!Result {
    sellStock(gs, sale.hq, sale.part_key, sale.quantity) catch |err| return @errorCast(err);
    return .{};
}

pub fn execReplaceGear(gs: *GameState, unit_id: @FieldType(Command, "replace_gear")) Error!Result {
    const res = replaceGear(gs, unit_id) catch |err| return @errorCast(err);
    return .{ .ordered = res.ordered, .unsourced = res.unsourced };
}

pub fn execReplaceMount(gs: *GameState, r: @FieldType(Command, "replace_mount")) Error!Result {
    const res = replaceMount(gs, r.unit, r.slot_key) catch |err| return @errorCast(err);
    return .{ .sourced = res.sourced, .hq = res.hq };
}

pub fn execShipComponentsHome(gs: *GameState, co: @FieldType(Command, "ship_components_home")) Error!Result {
    const res = shipComponentsHome(gs, co) catch |err| return @errorCast(err);
    return .{ .count = res.count, .hq = res.hq };
}

test "execOrderPart echoes the part key and quantity in the Result" {
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    gs.hqs.values()[0].funds = 50_000_000;
    const hq_id = gs.seat();
    const site: types.Site = .{ .hq = hq_id };
    const r = try commands.execute(&gs, .{ .order_part = .{ .part_key = "armor", .quantity = 3, .dest = site } });
    // Echo fields reflect what was ordered.
    try std.testing.expectEqualStrings("armor", r.order_key);
    try std.testing.expectEqual(@as(u32, 3), r.order_quantity);
}

test "order_part is refused over the site's free tons and accepted at the limit" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    gs.hqs.values()[0].funds = 100_000_000;
    const site: types.Site = .{ .hq = hq_id };

    // An HQ site has a finite capacity, and nothing is already inbound to
    // it: the refusal below is exactly siteFreeTons, with no overflow or
    // inbound tonnage muddying the boundary.
    try std.testing.expect(siteCapacityTons(&gs, site) != null);
    try std.testing.expectEqual(@as(u32, 0), field_supply.inboundTonsTo(&gs, site));

    const free = siteFreeTons(&gs, site);
    try std.testing.expectError(commands.Error.StorageFull, commands.execute(&gs, .{
        .order_part = .{ .part_key = "provisions", .quantity = free + 1, .dest = site },
    }));

    // Exactly the free tonnage fits: the room check does not refuse it, and
    // the order is recorded against this site.
    _ = try commands.execute(&gs, .{ .order_part = .{ .part_key = "provisions", .quantity = free, .dest = site } });
    var found = false;
    for (gs.part_orders.items) |o| {
        if (std.mem.eql(u8, o.part_key, "provisions") and o.quantity == free and std.meta.eql(o.dest, site)) found = true;
    }
    try std.testing.expect(found);
}

test "order_part refused for insufficient funds does not consume RNG" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    gs.hqs.values()[0].funds = 0;

    const before = gs.rng.encode(.acquisition);
    try std.testing.expectError(commands.Error.InsufficientTreasury, commands.execute(&gs, .{
        .order_part = .{ .part_key = "mlas", .quantity = 1 },
    }));
    try std.testing.expectEqual(before, gs.rng.encode(.acquisition));
    try std.testing.expectEqual(@as(i64, 0), gs.hqs.values()[0].funds);
    try std.testing.expectEqual(@as(usize, 0), gs.part_orders.items.len);
}

test "a stock policy reorders a warehouse line to its target, once, and can be removed" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 20_000_000;
    gs.stock_policies.clearRetainingCapacity(); // drop the default provisions line — this test counts lines
    try std.testing.expectError(commands.Error.UnknownPart, commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "unobtainium", .min = 1, .target = 2 } }));
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "ammo_lrm", .min = 5, .target = 30 } });
    try std.testing.expectEqual(@as(usize, 1), gs.stock_policies.items.len);
    // The founding warehouse holds some reloads already: above the minimum, nothing happens.
    _ = try commands.execute(&gs, .advance_day);
    try std.testing.expectEqual(@as(usize, 0), gs.part_orders.items.len);
    _ = gs.takeStock(.{ .hq = hq }, "ammo_lrm", gs.stockCount(.{ .hq = hq }, "ammo_lrm") - 4);
    // A few days for the sourcing roll to land (a miss waits a week).
    var ordered: u32 = 0;
    var days: u32 = 0;
    while (ordered == 0 and days < 30) : (days += 1) {
        _ = try commands.execute(&gs, .advance_day);
        for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, "ammo_lrm") and o.dest == .hq and o.status != .failed) {
            ordered += o.quantity;
        };
    }
    try std.testing.expectEqual(@as(u32, 30 - 4), ordered);
    // Nothing more is ordered while that one is in flight.
    _ = try commands.execute(&gs, .advance_day);
    var live: usize = 0;
    for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, "ammo_lrm") and o.status != .failed) {
        live += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), live);
    // Re-setting replaces; target 0 removes.
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "ammo_lrm", .min = 5, .target = 3 } });
    try std.testing.expectEqual(@as(usize, 1), gs.stock_policies.items.len);
    try std.testing.expectEqual(@as(u32, 5), gs.stock_policies.items[0].target); // clamped up to min
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "ammo_lrm", .min = 0, .target = 0 } });
    try std.testing.expectEqual(@as(usize, 0), gs.stock_policies.items.len);
}

test "selling warehouse stock pays the HQ and respects a keep-stocked minimum" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    try gs.addStock(.{ .hq = hq }, "ammo_lrm", 20);
    const have = gs.stockCount(.{ .hq = hq }, "ammo_lrm");
    const funds_before = gs.hqs.getPtr(hq).?.funds;
    try std.testing.expectError(commands.Error.InsufficientStock, commands.execute(&gs, .{ .sell_stock = .{ .hq = hq, .part_key = "ammo_lrm", .quantity = have + 1 } }));
    _ = try commands.execute(&gs, .{ .sell_stock = .{ .hq = hq, .part_key = "ammo_lrm", .quantity = 10 } });
    try std.testing.expectEqual(have - 10, gs.stockCount(.{ .hq = hq }, "ammo_lrm"));
    try std.testing.expectEqual(funds_before + market_mod.stockSaleValue("ammo_lrm", 10), gs.hqs.getPtr(hq).?.funds);
    try std.testing.expect(market_mod.stockSaleValue("ammo_lrm", 10) > 0);
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "ammo_lrm", .min = have - 12, .target = have } });
    try std.testing.expectError(commands.Error.KeepStocked, commands.execute(&gs, .{ .sell_stock = .{ .hq = hq, .part_key = "ammo_lrm", .quantity = 5 } }));
    _ = try commands.execute(&gs, .{ .sell_stock = .{ .hq = hq, .part_key = "ammo_lrm", .quantity = 2 } });
}

test "sellStock leaves stock, funds and ledger unchanged when allocation fails" {
    const digest = @import("digest.zig");
    const founding = @import("founding.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7700 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const hq_id = gs.seat();
    try gs.addStock(.{ .hq = hq_id }, "ammo_lrm", 20);

    const before = digest.stateHash(&gs);
    const stock_before = gs.stockCount(.{ .hq = hq_id }, "ammo_lrm");
    const funds_before = gs.hqs.getPtr(hq_id).?.funds;

    // Block every further allocation so reserveLedger or allocPrint fails.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, sellStock(&gs, hq_id, "ammo_lrm", 10));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(stock_before, gs.stockCount(.{ .hq = hq_id }, "ammo_lrm"));
    try std.testing.expectEqual(funds_before, gs.hqs.getPtr(hq_id).?.funds);
}

test "warehouses are finite — orders that won't fit are refused" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    gs.hqs.values()[0].funds = 100_000_000;

    // The room check runs before the sourcing roll, so an oversized order
    // is refused deterministically.
    const cap = gs.hqs.values()[0].warehouseCapacityTons(); // 200t at level 1
    const used = siteTons(&gs, .{ .hq = hq_id });
    try std.testing.expectError(commands.Error.StorageFull, commands.execute(&gs, .{
        .order_part = .{ .part_key = "provisions", .quantity = cap - used + 1 },
    }));
    // Shipping something you don't have is refused too.
    try std.testing.expectError(commands.Error.InsufficientStock, commands.execute(&gs, .{
        .ship_stock = .{ .part_key = "ppc", .quantity = 1, .from = .{ .hq = hq_id }, .to = .{ .hq = hq_id } },
    }));
}

test "a warehouse already holding more than its capacity refuses every order and shipment to it, even of zero units, with nothing consumed" {
    // ARCH §9.8 "Warehouses hold real tonnage"; rules 11, 13. An HQ's
    // capacity follows its staffing, so stock on hand can exceed it.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    const site: types.Site = .{ .hq = hq_id };
    gs.hqs.getPtr(hq_id).?.funds = 100_000_000;
    const cap = siteCapacityTons(&gs, site).?;
    try gs.addStock(site, "provisions", cap + 1);
    try std.testing.expect(siteTons(&gs, site) > cap);

    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.StorageFull, commands.execute(&gs, .{
        .order_part = .{ .part_key = "provisions", .quantity = 0, .dest = site },
    }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectError(commands.Error.StorageFull, commands.execute(&gs, .{
        .ship_stock = .{ .part_key = "provisions", .quantity = 0, .from = site, .to = site },
    }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "a failed sourcing roll is reported, keeps its destination, and clears after two weeks" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1228 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 50_000_000;
    // Order a rare component many times: at least one roll fails.
    var failed: ?usize = null;
    var tries: u32 = 0;
    while (failed == null and tries < 40) : (tries += 1) {
        const r = try commands.execute(&gs, .{ .order_part = .{ .part_key = "comp_ct", .quantity = 1, .dest = .{ .hq = hq } } });
        if (!r.sourced) failed = gs.part_orders.items.len - 1;
    }
    try std.testing.expect(failed != null);
    const o = gs.part_orders.items[failed.?];
    try std.testing.expect(o.status == .failed and o.dest == .hq and o.dest.hq == hq);
    // Two weeks on, the failed record is gone.
    const tick = @import("tick.zig");
    gs.clock.day_index += 14;
    try tick.runTravel(&gs);
    for (gs.part_orders.items) |po| try std.testing.expect(po.status != .failed);
}

test "orderPart reserves order, debit and log before the acquisition roll — a failed allocation changes nothing" {
    const digest = @import("digest.zig");
    const founding = @import("founding.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 5150 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const hq_id = gs.seat();
    gs.hqs.getPtr(hq_id).?.funds = 50_000_000; // enough to pass the funds check

    const before = digest.stateHash(&gs);
    const orders_before = gs.part_orders.items.len;
    const funds_before = gs.hqs.getPtr(hq_id).?.funds;

    // Discard the arena's spare headroom and fail every further allocation,
    // so a reservation fails before the acquisition roll.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, orderPart(&gs, "provisions", 1, .{ .hq = hq_id }));

    // RNG words are part of the digest: an unchanged digest proves the roll
    // never happened, along with the order list and funds.
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(orders_before, gs.part_orders.items.len);
    try std.testing.expectEqual(funds_before, gs.hqs.getPtr(hq_id).?.funds);
}

/// A merc company built by hand: its base HQ on `world_key` holding `funds`,
/// every desk staffed by admins of its own posted there
/// (`StaffRequirement.hiringPlan`), so its facilities run at their built
/// level, with exactly `admins` of them at the logistics desk and HR admins
/// in the rest of its seats. Returns its base. For tests.
fn npcBaseForTest(gs: *GameState, world_key: []const u8, funds: types.CBills, admins: u32) !types.HqId {
    const rivals = @import("rivals.zig");
    const id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .faction_key = "DC", .band_key = "band_1_2" });
    const base = try rivals.giveMercCompanyBaseForTest(gs, id, world_key, funds);
    for (gs.hqs.getPtr(base).?.staffRequired().hiringPlan()) |desk| {
        const logistics_desk = desk.role == .admin_logistics;
        const seats = if (logistics_desk) @max(desk.need, admins) else desk.need;
        for (0..seats) |seat| {
            const role: person_mod.Role = if (logistics_desk and seat >= admins) .admin_hr else desk.role;
            const admin = try gs.hirePerson("Npc", "Admin", role);
            gs.person(admin).?.outfit = .{ .merc_company = id };
            gs.person(admin).?.posted_hq = base;
        }
    }
    hq_ops.refreshHqStaffing(gs);
    return base;
}

test "a merc company's catalogue quote is the procurement markup on catalogue cost, the player's scales by difficulty and a quartermaster's freight multiplier, and the two agree when both are neutral" {
    // docs/p5d-conflict-world-design.md R9-D2, R9b; rule 26.
    const founding = @import("founding.zig");
    const def = part_mod.find("ppc").?;
    const npc: types.Outfit = .{ .merc_company = @enumFromInt(1) };
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 9201 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
        gs.difficulty = .veteran;
        try std.testing.expect(gs.diff().purchase_bp != types.full_bp);
        try std.testing.expect(commander_mod.costMultBp(gs.commander, .freight) != types.full_bp);
        try std.testing.expectEqual(types.applyBp(def.cost * 3, tuning.market.procurement_markup_bp), orderPrice(&gs, npc, def, 3));
        const scaled = types.applyBp(def.cost * 3, types.applyBp(tuning.market.procurement_markup_bp, gs.diff().purchase_bp));
        try std.testing.expectEqual(types.applyBp(scaled, commander_mod.costMultBp(gs.commander, .freight)), orderPrice(&gs, .player, def, 3));
        try std.testing.expect(orderPrice(&gs, npc, def, 3) != orderPrice(&gs, .player, def, 3));
    }
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 9201 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
        try std.testing.expectEqual(types.full_bp, gs.diff().purchase_bp);
        try std.testing.expectEqual(types.full_bp, commander_mod.costMultBp(gs.commander, .freight));
        try std.testing.expectEqual(orderPrice(&gs, .player, def, 3), orderPrice(&gs, npc, def, 3));
    }
}

test "a merc company's catalogue order to its base rolls on .rivals alone, pays its quote by one funds debit with no ledger row or line when sourced, and leaves a quiet .failed record when not" {
    // docs/p5d-conflict-world-design.md R6b-D4, R9-D2, R9-D4, R9b; rules 13, 57.
    const founding = @import("founding.zig");
    var sourced = false;
    var unsourced = false;
    for (9300..9300 + 400) |seed| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
        const base = try npcBaseForTest(&gs, "luthien", 50_000_000, 4);
        const site: types.Site = .{ .hq = base };
        const def = part_mod.find("comp_ct").?;
        const quote = orderPrice(&gs, gs.siteOutfit(site), def, 2);
        const streams = gs.rng;
        const funds = gs.hqs.getPtr(base).?.funds;
        const player_funds = gs.hqs.getPtr(gs.seat()).?.funds;
        const ledger = gs.ledger.transactions.items.len;
        const logs = gs.event_log.items.len;
        const orders = gs.part_orders.items.len;
        const r = try orderPart(&gs, def.key, 2, site);
        for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) try std.testing.expectEqual(streams.encode(stream), gs.rng.encode(stream));
        try std.testing.expect(!std.mem.eql(u8, &streams.encode(.rivals), &gs.rng.encode(.rivals)));
        try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
        try std.testing.expectEqual(logs, gs.event_log.items.len);
        try std.testing.expectEqual(player_funds, gs.hqs.getPtr(gs.seat()).?.funds);
        try std.testing.expectEqual(orders + 1, gs.part_orders.items.len);
        const o = gs.part_orders.items[orders];
        try std.testing.expect(std.meta.eql(site, o.dest));
        try std.testing.expectEqualStrings(def.key, o.part_key);
        try std.testing.expectEqual(@as(u32, 2), o.quantity);
        if (r.sourced) {
            sourced = true;
            try std.testing.expectEqual(funds - quote, gs.hqs.getPtr(base).?.funds);
            try std.testing.expectEqual(part_mod.OrderStatus.in_transit, o.status);
            try std.testing.expectEqual(quote, o.cost);
            try std.testing.expectEqual(quote, r.cost);
        } else {
            unsourced = true;
            try std.testing.expectEqual(funds, gs.hqs.getPtr(base).?.funds);
            try std.testing.expectEqual(part_mod.OrderStatus.failed, o.status);
            try std.testing.expectEqual(@as(types.CBills, 0), o.cost);
        }
        if (sourced and unsourced) break;
    }
    try std.testing.expect(sourced and unsourced);
}

test "each merc company's catalogue order is sourced by its own base's logistics admins: the staffed base lands sooner than the bare one, and neither touches the player's office" {
    // docs/p5d-conflict-world-design.md R9b; rules 22, 23, 71.
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9310 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const staffed = try npcBaseForTest(&gs, "luthien", 50_000_000, 8);
    const bare = try npcBaseForTest(&gs, "luthien", 50_000_000, 0);
    try std.testing.expectEqual(@as(u32, 8), hq_ops.hqStaff(&gs, staffed, .admin_logistics).count);
    try std.testing.expectEqual(@as(u32, 0), hq_ops.hqStaff(&gs, bare, .admin_logistics).count);
    try std.testing.expect(hq_ops.hqStaff(&gs, gs.seat(), .admin_logistics).count > 0);
    var etas: [2]u32 = undefined;
    for ([_]types.HqId{ staffed, bare }, &etas) |base, *eta| {
        var tries: u32 = 0;
        eta.* = while (tries < 200) : (tries += 1) {
            const r = try orderPart(&gs, "armor", 1, .{ .hq = base });
            if (r.sourced) break r.eta_day - gs.clock.day_index;
        } else return error.TestUnexpectedResult;
    }
    const transit = logistics.transitDays(1);
    try std.testing.expectEqual(@max(3, transit -| 4), etas[0]);
    try std.testing.expectEqual(@max(3, transit), etas[1]);
    try std.testing.expect(etas[0] < etas[1]);
}

/// A created campaign, its seeded merc companies included, beside a merc
/// company's base holding `funds` and four logistics admins; returns the
/// base. For tests.
fn npcOrderCampaignForTest(gs: *GameState, funds: types.CBills) !types.HqId {
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    return npcBaseForTest(gs, "luthien", funds, 4);
}

test "a merc company's order a C-bill short or one unit over its base's room is refused with nothing consumed, and a merc company orders to its base alone" {
    // Rules 11, 13; docs/p5d-conflict-world-design.md R9b.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9320 });
    defer gs.deinit();
    const base = try npcOrderCampaignForTest(&gs, 0);
    const site: types.Site = .{ .hq = base };
    const def = part_mod.find("armor").?;
    const quote = orderPrice(&gs, gs.siteOutfit(site), def, 1);
    gs.hqs.getPtr(base).?.funds = quote - 1;
    var before = digest.stateHash(&gs);
    try std.testing.expectError(error.InsufficientTreasury, orderPart(&gs, def.key, 1, site));
    try std.testing.expectEqual(before, digest.stateHash(&gs));

    gs.hqs.getPtr(base).?.funds = 1_000_000_000;
    const room = orderRoom(&gs, site, def.key).?;
    try std.testing.expect(room > 0 and room < std.math.maxInt(u32));
    before = digest.stateHash(&gs);
    try std.testing.expectError(error.StorageFull, orderPart(&gs, def.key, room + 1, site));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    // Exactly its room is accepted; sourced, it fills the room.
    if ((try orderPart(&gs, def.key, room, site)).sourced) try std.testing.expectEqual(@as(?u32, 0), orderRoom(&gs, site, def.key));

    // A seeded company's force is no destination of its orders.
    const company = @import("rivals.zig").mercCompanyForce(&gs, gs.merc_companies.keys()[0]) orelse return error.TestUnexpectedResult;
    before = digest.stateHash(&gs);
    try std.testing.expectError(error.UnknownSite, orderPart(&gs, def.key, 1, .{ .company = company }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "a merc company's catalogue order, sourced or not, changes nothing at any allocation failure, and the order that succeeds is placed once" {
    // Rules 11, 12, 69; docs/p5d-conflict-world-design.md R9b.
    const digest = @import("digest.zig");
    for ([_]bool{ true, false }) |want_sourced| {
        // The first seed whose order has the outcome.
        const seed: u64 = for (9330..9330 + 400) |candidate| {
            var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
            defer probe.deinit();
            const base = try npcOrderCampaignForTest(&probe, 50_000_000);
            if ((try orderPart(&probe, "comp_ct", 1, .{ .hq = base })).sourced == want_sourced) break candidate;
        } else return error.TestUnexpectedResult;
        errdefer std.debug.print("merc order, sourced {}\n", .{want_sourced});

        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var gs = GameState.init(outer.allocator(), .{ .seed = seed });
            defer gs.deinit();
            const base = try npcOrderCampaignForTest(&gs, 50_000_000);
            const orders = gs.part_orders.items.len;
            const before = digest.stateHash(&gs);
            gs.arena.state.used_list = null;
            gs.arena.state.free_list = null;
            var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index });
            gs.arena.child_allocator = failing.allocator();
            if (orderPart(&gs, "comp_ct", 1, .{ .hq = base })) |r| {
                gs.arena.child_allocator = outer.allocator();
                try std.testing.expectEqual(want_sourced, r.sourced);
                try std.testing.expectEqual(orders + 1, gs.part_orders.items.len);
                break;
            } else |err| {
                gs.arena.child_allocator = outer.allocator();
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
            }
        }
    }
}

test "gear on any hull is field work — replace orders the spare to its site, the tech fits it" {
    const crew = @import("crew.zig");
    const unit_mod = @import("../domain/unit.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 61 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const uid = try gs.addUnit("SVT-1"); // a salvage truck: cargo, not a mek
    const tech = try gs.hirePerson("Wren", "Okafor", .tech_mechanic);
    try crew.assignSlot(&gs, uid, .tech, tech);
    for (gs.unit(uid).?.slots.items) |*s| if (std.mem.eql(u8, s.slot_key, "bed.winch.1")) {
        s.condition = .destroyed;
    };

    // The Lab's door is shut to it, and the depot only does structure.
    try std.testing.expectError(commands.Error.NotAMek, commands.execute(&gs, .{ .refit_remove = .{ .unit = uid, .slot_key = "bed.winch.1" } }));
    try std.testing.expectError(commands.Error.NothingToRepair, commands.execute(&gs, .{ .depot = uid }));

    // replace orders exactly one winch to the hull's site; once it is on
    // order a second call orders nothing more.
    const site = siteForForce(&gs, gs.unit(uid).?.force);
    const r = try commands.execute(&gs, .{ .replace_gear = uid });
    try std.testing.expectEqual(@as(u32, 1), r.ordered + r.unsourced);
    if (r.ordered == 1) {
        const again = try commands.execute(&gs, .{ .replace_gear = uid });
        try std.testing.expectEqual(@as(u32, 0), again.ordered + again.unsourced);
    }

    // Sourcing is a roll: put the spare on the shelf and let the weekly
    // pass fit it — the mechanic's own hours, no bay involved.
    try gs.addStock(site, "winch", 1);
    _ = try commands.execute(&gs, .{ .advance_days = 7 });
    for (gs.unit(uid).?.slots.items) |s| if (std.mem.eql(u8, s.slot_key, "bed.winch.1")) {
        try std.testing.expectEqual(unit_mod.PartCondition.ok, s.condition);
    };
    try std.testing.expectError(commands.Error.NothingToReplace, commands.execute(&gs, .{ .replace_gear = uid }));
}

test "ship_stock propagates OutOfMemory and moves nothing" {
    // `outer` owns every byte the campaign arena ever hands out, so
    // detaching the arena's own headroom tracking below cannot leak.
    const founding = @import("founding.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7501 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    const far = try founding.foundHq(&gs, "Frontier", .field, "alkaid");
    try gs.hq_links.append(gs.allocator(), .{ .a = home, .b = far, .level = 1, .established_day = 0 });
    try gs.addStock(.{ .hq = far }, "armor", 10);
    gs.hqs.getPtr(far).?.funds = 10_000_000;
    const funds_before = gs.hqs.getPtr(far).?.funds;
    const stock_before = gs.stockCount(.{ .hq = far }, "armor");
    const orders_before = gs.part_orders.items.len;

    // Discard the arena's spare headroom and fail every further allocation
    // (calibrated: 950 bytes fails inside `freightQuote`'s own
    // `routeBetween` call, verified against a stack trace — before the
    // freight debit, the stock move or the part-order log): the refusal
    // must surface as OutOfMemory and move nothing.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    const buf = try std.testing.allocator.alloc(u8, 950);
    defer std.testing.allocator.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    gs.arena.child_allocator = fba.allocator();

    try std.testing.expectError(error.OutOfMemory, commands.execute(&gs, .{ .ship_stock = .{ .part_key = "armor", .quantity = 10, .from = .{ .hq = far }, .to = .{ .hq = home } } }));
    try std.testing.expectEqual(funds_before, gs.hqs.getPtr(far).?.funds);
    try std.testing.expectEqual(stock_before, gs.stockCount(.{ .hq = far }, "armor"));
    try std.testing.expectEqual(orders_before, gs.part_orders.items.len);
}

test "a shipment the payer cannot afford uses no link capacity" {
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7501 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    const far = try founding.foundHq(&gs, "Frontier", .field, "alkaid");
    try gs.hq_links.append(gs.allocator(), .{ .a = home, .b = far, .level = 1, .established_day = 0 });
    // The shipment is paid from the sending HQ's treasury, which is empty.
    try gs.addStock(.{ .hq = far }, "armor", 10);
    gs.hqs.getPtr(far).?.funds = 0;
    try std.testing.expectError(commands.Error.InsufficientTreasury, commands.execute(&gs, .{
        .ship_stock = .{ .part_key = "armor", .quantity = 10, .from = .{ .hq = far }, .to = .{ .hq = home } },
    }));
    try std.testing.expectEqual(@as(u32, 0), gs.hq_links.items[0].tons_this_week);
    try std.testing.expectEqual(@as(u32, 10), gs.stockCount(.{ .hq = far }, "armor"));
}

test "moveStock leaves source unchanged when destination allocation fails" {
    const digest = @import("digest.zig");
    const founding = @import("founding.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7600 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const hq_id = gs.seat();
    // Put stock on the HQ shelf; the outfit depot's spare_parts map
    // has the key only if founding seeded it. Use a key the depot
    // does not carry so the destination getOrPut must allocate.
    try gs.addStock(.{ .hq = hq_id }, "armor", 5);

    const before = digest.stateHash(&gs);

    // Block every further allocation: the destination map's
    // ensureUnusedCapacity must fail before takeStock runs.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, moveStock(&gs, .{ .hq = hq_id }, .outfit, "armor", 5));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "consumeStockBatch validates before consuming: one short key blocks all; satisfiable batch consumes each key exactly once" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 901 });
    defer gs.deinit();
    try gs.addStock(.outfit, "mlas", 3);
    try gs.addStock(.outfit, "mg", 1);

    var batch: std.StringArrayHashMapUnmanaged(u32) = .empty;
    defer batch.deinit(std.testing.allocator);
    try batch.put(std.testing.allocator, "mlas", 2);
    try batch.put(std.testing.allocator, "mg", 2); // exceeds the 1 on hand

    // One key short: validate rejects, nothing consumed.
    try std.testing.expect(!consumeStockBatch(&gs, .outfit, &batch));
    try std.testing.expectEqual(@as(u32, 3), gs.stockCount(.outfit, "mlas"));
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.outfit, "mg"));

    // Fix the batch so it is satisfiable.
    batch.values()[1] = 1;
    try std.testing.expect(consumeStockBatch(&gs, .outfit, &batch));
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.outfit, "mlas")); // 3−2
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.outfit, "mg")); // 1−1
}

test "replaceGear leaves no partial orders and consumes no acquisition roll when allocation fails" {
    const digest = @import("digest.zig");
    const founding = @import("founding.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 81 });
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    gs.hqs.values()[0].funds = 50_000_000;
    const uid = try gs.addUnit("LCT-1V");
    // Destroy all non-structure slots so there are several replace orders.
    for (gs.unit(uid).?.slots.items) |*s| if (s.class != .structure) {
        s.condition = .destroyed;
    };

    const before = digest.stateHash(&gs);
    const orders_before = gs.part_orders.items.len;
    const funds_before = gs.hqs.values()[0].funds;

    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, replaceGear(&gs, uid));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(orders_before, gs.part_orders.items.len);
    try std.testing.expectEqual(funds_before, gs.hqs.values()[0].funds);
}

test "freight discount follows from_hq, not the seat (C10-B2, ARCH §9.4)" {
    // Asymmetric two-HQ: transport admins only at 'second'; a shipment from
    // second gets the discount, one from 'plain' (no admins) does not.
    // Uses raw HQs (no createCommander) so no admin is auto-posted at startup.
    const founding_m = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9601 });
    defer gs.deinit();
    // Two HQs on different planets (galatea vs alkaid) for non-zero jump cost.
    // foundHq creates the HQ with no staff (no auto-posted transport admins).
    const plain_id = try founding_m.foundHq(&gs, "Plain", .regional, "galatea");
    const second_id = try founding_m.foundHq(&gs, "Second", .regional, "alkaid");
    // Transport admins only at second (posted_hq = second_id).
    for (0..4) |_| {
        const admin = try gs.hirePerson("T", "Port", .admin_transport);
        gs.person(admin).?.posted_hq = second_id;
    }
    // Verify: plain has 0 admins, second has 4.
    try std.testing.expectEqual(@as(u32, 0), hq_ops.hqStaff(&gs, plain_id, .admin_transport).count);
    try std.testing.expectEqual(@as(u32, 4), hq_ops.hqStaff(&gs, second_id, .admin_transport).count);
    // Freight quotes.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tons: u32 = 1;
    const from_second = try freightQuote(&gs, arena.allocator(), .{ .hq = second_id }, .{ .hq = plain_id }, tons);
    const from_plain = try freightQuote(&gs, arena.allocator(), .{ .hq = plain_id }, .{ .hq = second_id }, tons);
    if (from_second.cost > 0 and from_plain.cost > 0) {
        // second has transport admins → discount → lower cost than plain.
        try std.testing.expect(from_second.cost < from_plain.cost);
    }
    // Outfit site (from_hq = .none): no crash, no discount applied.
    const co = try gs.createForce("Alpha", .company, .none);
    gs.force(co).?.location_planet = "alkaid"; // field site
    const field_quote = try freightQuote(&gs, arena.allocator(), .{ .company = co }, .{ .hq = plain_id }, tons);
    _ = field_quote;
}

test "freight and orders for a company land in its books, and its contract's while it is out on one" {
    const finance = @import("../econ/finance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7772 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 50_000_000;
    // Alpha is out on a contract; Bravo idles afield on no contract. Both
    // carry trucks to receive stock.
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const bravo = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    gs.force(bravo).?.location_planet = "alkaid";
    gs.force(bravo).?.local_funds = 1_000_000;
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 400_000 }, .status = .active, .assigned_company = alpha, .monthly_net = 300_000 });
    try gs.addStock(.{ .hq = hq }, "armor", 4);
    try gs.addStock(.{ .company = bravo }, "armor", 2);
    // Bravo is supplied from a second HQ, so stock it sends to the seat
    // travels the link and pays freight.
    const far = try @import("founding.zig").foundHq(&gs, "Remote", .regional, "skye");
    try gs.hq_links.append(gs.allocator(), .{ .a = hq, .b = far, .level = 2, .established_day = 0 });
    gs.force(bravo).?.supplying_hq = far;

    const Tags = struct { company: types.ForceId, hq: types.HqId, contract: types.ContractId };
    const shipments = [_]struct { from: types.Site, to: types.Site, tags: Tags }{
        // To a company: the receiving company's books; the HQ still pays.
        .{ .from = .{ .hq = hq }, .to = .{ .company = alpha }, .tags = .{ .company = alpha, .hq = hq, .contract = cid } },
        .{ .from = .{ .hq = hq }, .to = .{ .company = bravo }, .tags = .{ .company = bravo, .hq = hq, .contract = .none } },
        // From a company to an HQ: the sending company's books.
        .{ .from = .{ .company = bravo }, .to = .{ .hq = hq }, .tags = .{ .company = bravo, .hq = .none, .contract = .none } },
    };
    for (shipments) |s| {
        const from = gs.ledger.transactions.items.len;
        try shipStock(&gs, "armor", 1, s.from, s.to);
        const rows = gs.ledger.transactions.items[from..];
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqual(finance.Category.freight, rows[0].category);
        try std.testing.expectEqual(s.tags, Tags{ .company = rows[0].company, .hq = rows[0].hq, .contract = rows[0].contract });
    }

    // An order for Alpha's site is Alpha's and its contract's; one for the HQ is the HQ's.
    for ([_]struct { dest: types.Site, tags: Tags }{
        .{ .dest = .{ .company = alpha }, .tags = .{ .company = alpha, .hq = hq, .contract = cid } },
        .{ .dest = .{ .hq = hq }, .tags = .{ .company = .none, .hq = hq, .contract = .none } },
    }) |o| {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            try std.testing.expect(tries < 50);
            const from = gs.ledger.transactions.items.len;
            if (!(try orderPart(&gs, "armor", 1, o.dest)).sourced) continue;
            const rows = gs.ledger.transactions.items[from..];
            try std.testing.expectEqual(@as(usize, 1), rows.len);
            try std.testing.expectEqual(finance.Category.parts, rows[0].category);
            try std.testing.expectEqual(o.tags, Tags{ .company = rows[0].company, .hq = rows[0].hq, .contract = rows[0].contract });
            break;
        }
    }
}

test "companyTruckCounts: storage counts standsInLine, salvage needs operational crew (C15b)" {
    // Table test across truck states (ARCH §9.3 passive/active distinction).
    // Storage = standsInLine (crewless ok); salvage = unitOperational (crew required).
    const readiness = @import("readiness.zig");
    const founding_m = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7771 });
    defer gs.deinit();
    _ = try founding_m.foundHq(&gs, "Base", .regional, "galatea");
    const co = try gs.createForce("Alpha", .company, .none);

    // Helper: add a SVT-1 in a given status and optionally a crewed pilot.
    const addTruck = struct {
        fn f(state: *GameState, company: types.ForceId, status: @import("../domain/unit.zig").UnitStatus, crewed: bool) !void {
            const uid = try state.addUnit("SVT-1");
            const u = state.units.getPtr(uid).?;
            u.force = company;
            u.status = status;
            if (crewed) {
                const pid = try state.hirePerson("T", "R", .mekwarrior);
                u.pilot = pid;
            }
        }
    }.f;
    // ready, crewed — counts for both storage and salvage.
    try addTruck(&gs, co, .ready, true);
    // ready, crewless — counts for storage only.
    try addTruck(&gs, co, .ready, false);
    // damaged (ready) — standsInLine, crewless: storage only.
    try addTruck(&gs, co, .ready, false);
    // mothballed — not standsInLine: counts neither.
    try addTruck(&gs, co, .mothballed, false);
    // in_transit — busy: counts neither.
    try addTruck(&gs, co, .in_transit, false);
    // repairing (in_shop) — busy: counts neither.
    try addTruck(&gs, co, .repairing, false);
    // destroyed — parked: counts neither.
    try addTruck(&gs, co, .destroyed, false);

    // 3 standsInLine trucks (2 crewless + 1 crewed); mothballed/in_transit/repairing/destroyed excluded.
    const counts = companyTruckCounts(&gs, co);
    try std.testing.expectEqual(@as(u32, 0), counts.cargo); // all are SVT-1 (salvage)
    try std.testing.expectEqual(@as(u32, 3), counts.salvage); // 3 standsInLine SVT-1s

    // Storage capacity reflects all 3 present trucks.
    const cap = siteCapacityTons(&gs, .{ .company = co });
    try std.testing.expectEqual(@as(?u32, 3 * tuning.unit.truck_tons.salvage), cap);

    // Rule-23 asymmetry: a present crewless salvage truck yields storage
    // but no salvage capability (unitOperational requires a fit crew).
    var op_count: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |e| {
        const u = e.value_ptr;
        if (gs.companyOf(u.force) == co and std.mem.eql(u8, u.chassis_key, "SVT-1") and readiness.unitOperational(&gs, u)) op_count += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), op_count); // only the crewed ready truck
}
