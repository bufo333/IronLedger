//! Black-market dispersed listing placement: eligibility predicate, listing
//! constructor, and lost-field wreck dispersal. MekHQ counterpart: AtB black
//! market / `market/UnitMarket` grey-market offers (docs/mekhq-map.md).
//! Design: docs/p3f-faction-loop-design.md §2.3, §3.
//! Pure: no I/O, no wall clock, no global state (ARCH rule 2).

const std = @import("std");
const types = @import("../domain/types.zig");
const market = @import("../econ/market.zig");
const GameState = @import("state.zig").GameState;
const rng_mod = @import("rng.zig");
const chassis_mod = @import("../domain/chassis.zig");
const part_mod = @import("../domain/part.zig");
const planet_mod = @import("../domain/planet.zig");
const tuning = @import("../domain/tuning.zig").t;
const hull_instance_mod = @import("../domain/hull_instance.zig");
const merc_company_mod = @import("../domain/merc_company.zig");
const merc_band = @import("../domain/merc_band.zig");
const roster_gen = @import("../gen/roster_gen.zig");
const faction_mod = @import("../domain/faction.zig");
const rivals = @import("rivals.zig");
const npc_base = @import("npc_base.zig");
const toe = @import("toe.zig");
const unit_mod = @import("../domain/unit.zig");

/// Who is evaluating a black-market listing offer.
pub const BuyerKind = enum { player, pirate, merc_company };

/// Single owner of the "can buyer X take listing Y" rule (rule 20/3).
/// Returns true iff: (1) the listing is a black-market offer, (2) its
/// visibility window has opened (`available_after <= current_day`), AND
/// (3) `buyer` can reach `listing.planet_key`.
///
/// Reach rules (docs/p3f-faction-loop-design.md §2.3, §4; shipped P3f.3
/// per owner decision):
///   .pirate       — reaches worlds whose faction == "PER" only.
///   .merc_company — reaches worlds whose faction != "PER" only.
///   .player       — reaches a world that is one of its HQ worlds, or a
///                   world where one of its companies is deployed on an
///                   active contract.
/// Gates (1) and (2) are buyer-independent. An empty or unknown
/// `listing.planet_key` (HQ-board/abstraction black-market offers) is
/// unreachable by any buyer. `gs` is read only for the `.player` branch.
pub fn buyerEligible(gs: *const GameState, listing: market.Listing, buyer: BuyerKind, current_day: u32) bool {
    if (!listing.black_market) return false;
    if (listing.available_after > current_day) return false;
    const planet = planet_mod.find(listing.planet_key) orelse return false;
    switch (buyer) {
        // "PER" literal: precedent at contract_market.zig:1131.
        .pirate => return std.mem.eql(u8, planet.faction, "PER"),
        .merc_company => return !std.mem.eql(u8, planet.faction, "PER"),
        .player => {
            return playerHqAt(gs, listing) != .none or playerDeploymentAt(gs, listing, current_day) != null;
        },
    }
}

/// Return the player's lowest-ID HQ at a dispersed listing's world, or `.none`.
/// This is the treasury and delivery site for a purchase made through local HQ
/// presence; a board selection must not silently use the outfit seat.
pub fn playerHqAt(gs: *const GameState, listing: market.Listing) types.HqId {
    if (!listing.black_market or planet_mod.find(listing.planet_key) == null) return .none;
    var result: types.HqId = .none;
    for (gs.hqs.keys()) |id| {
        const hq = gs.hqs.getPtr(id).?;
        if (std.mem.eql(u8, hq.planet_key, listing.planet_key) and
            (result == .none or @intFromEnum(id) < @intFromEnum(result))) result = id;
    }
    return result;
}

/// Returns the active contract that gives the player local access to a
/// dispersed listing, or null when no deployed company is present there.
/// The listing must pass the black-market availability and world checks.
pub fn playerDeploymentAt(gs: *const GameState, listing: market.Listing, current_day: u32) ?types.ContractId {
    if (!listing.black_market or listing.available_after > current_day) return null;
    _ = planet_mod.find(listing.planet_key) orelse return null;
    for (gs.contracts.values()) |c| {
        if (c.status == .active and c.assigned_company != .none and
            std.mem.eql(u8, c.planet_key, listing.planet_key)) return c.id;
    }
    return null;
}

/// Single owner of dispersed black-market listing construction (rule 20).
/// Prices the wreck at factory-fresh hullPrice (deterministic — no RNG draw;
/// docs/p3f-faction-loop-design.md §3.4 // TUNE).  `gs` is read-only for
/// the hull lookup.
pub fn makeDispersedListing(
    gs: *const GameState,
    hull_instance_id: types.HullInstanceId,
    listing_id: types.ListingId,
    planet_key: []const u8,
    battle_day: u32,
    delay_days: u32,
) market.Listing {
    const inst = gs.hull_instances.getPtr(hull_instance_id).?;
    const ch = chassis_mod.find(inst.base_key).?; // static catalogue — always present for a pool hull
    // Compute avg weapon cost from chassis loadout (design §3.4 pricing // TUNE).
    var weapon_value: types.CBills = 0;
    var weapon_count: u32 = 0;
    for (ch.loadout) |slot| if (slot.class == .weapon) {
        weapon_value += part_mod.cost(slot.part);
        weapon_count += 1;
    };
    const avg_weapon: types.CBills = if (weapon_count > 0)
        @divTrunc(weapon_value, weapon_count)
    else
        50_000;
    // Factory-fresh hull: no degradation shown in the listing (condition null).
    // Price computed from a perfect-condition hull (armor 100%, quality F, no damage).
    const factory_cond: market.HullCondition = .{
        .armor_pct = 100,
        .quality = .f,
        .damaged_slots = 0,
        .destroyed_slots = 0,
        .missing_components = 0,
    };
    return market.Listing{
        .kind = .unit,
        .item_key = ch.key, // static catalogue memory
        .rarity = ch.rarity,
        .price = market.hullPrice(ch.cost, avg_weapon, factory_cond, 10_000),
        .id = listing_id,
        .listed_day = battle_day,
        .expires_day = battle_day + delay_days + tuning.market.faction_surplus_listing_days,
        .black_market = true,
        .planet_key = planet_key,
        .available_after = battle_day + delay_days,
        .hull_instance_id = hull_instance_id,
        .company = .none,
        .hq = .none,
        .condition = null,
    };
}

/// Single owner of the lost-field terminal-disposition rule for drawn enemy
/// wrecks (docs/p3f-faction-loop-design.md §3, design §8 invariants; rule 20/76).
///
/// Called by battle.resolveEngagement after writeHullCombatRecords, only on
/// the pool path and only on a lost field (`pool_path and !held_field`). At
/// that point each hull in `wrecks` is pool-removed, `.active`, enemy-owned,
/// and in no roster and the hull of no unit — the limbo state §3.1
/// describes. This function gives every such hull exactly one terminal
/// disposition:
///   - The first `min(len, enemy_recovery_capacity)` hulls re-home to their
///     explicit source: a faction's roster, or a new pristine `.ready` unit
///     of the merc company placed in its company by
///     `toe.placementDestination`.
///   - The remainder transfer to `.market` and surface as dispersed
///     black-market listings on worlds other than the battle world.
///
/// Draw order (rule 6 / .battle stream): recovery split is in pool order
/// (no draw); for each dispersed hull in order: (a) draw world index, then
/// (b) draw delay.
///
/// What a lost-field disposition needs before its commit: for a merc source,
/// its company force and one prepared unit per candidate hull
/// (`candidates[i]`'s is `units[i]`); empty for a faction source.
pub const PreparedWreckDispersal = struct {
    company: types.ForceId = .none,
    candidates: []const types.HullInstanceId = &.{},
    units: []unit_mod.Unit = &.{},
};

/// Reserve every destination the lost-field terminal-disposition rule can
/// touch for up to `max_wrecks` hulls drawn from `candidates`, and for a
/// merc source prepare one unit per candidate (its list in `list_alloc`).
/// The source roster or company force must already exist for a pool-path
/// battle; a merc company without its force is `CorruptSave`. This changes
/// no gameplay value and consumes no RNG.
pub fn prepareEnemyWreckDispersal(
    gs: *GameState,
    alloc: std.mem.Allocator,
    list_alloc: std.mem.Allocator,
    max_wrecks: usize,
    source_owner: hull_instance_mod.HullOwner,
    candidates: []const types.HullInstanceId,
) !PreparedWreckDispersal {
    if (max_wrecks == 0) return .{};

    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, max_wrecks);
    try gs.market_listings.ensureUnusedCapacity(alloc, max_wrecks);
    switch (source_owner) {
        .faction => |key| {
            try gs.faction_rosters.getPtr(key).?.ensureUnusedCapacity(alloc, max_wrecks);
            return .{};
        },
        .merc_company => |id| {
            const company = rivals.mercCompanyForce(gs, id) orelse return error.CorruptSave;
            try toe.reserveCompanyPlacements(&gs.forces, gs.allocator(), company, max_wrecks);
            const keys = try list_alloc.alloc([]const u8, candidates.len);
            for (candidates, keys) |hid, *key| key.* = gs.hull_instances.get(hid).?.base_key;
            const batch = try gs.prepareUnitBatch(list_alloc, keys);
            for (batch.units, candidates) |*u, hid| {
                u.outfit = .{ .merc_company = id };
                u.hull_instance_id = hid;
            }
            return .{ .company = company, .candidates = try list_alloc.dupe(types.HullInstanceId, candidates), .units = batch.units };
        },
        else => unreachable,
    }
}

/// Give each lost-field wreck exactly one terminal disposition. Callers must
/// first reserve destinations with `prepareEnemyWreckDispersal`; this commit
/// consumes `.battle` draws only for dispersed hulls and cannot allocate.
pub fn commitEnemyWreckDispersal(
    gs: *GameState,
    prepared: PreparedWreckDispersal,
    wrecks: []const types.HullInstanceId,
    source_owner: hull_instance_mod.HullOwner,
    battle_day: u32,
    battle_planet_key: []const u8,
    rng: *rng_mod.Rng,
) void {
    if (wrecks.len == 0) return;

    const cap: usize = tuning.market.enemy_recovery_capacity;
    const recovered_n = @min(wrecks.len, cap);

    // Build eligible-world list into a fixed stack buffer (no allocation needed).
    var worlds: [planet_mod.catalog.len][]const u8 = undefined;
    var worlds_len: usize = 0;
    for (planet_mod.catalog) |*p| {
        if (p.black_market and !std.mem.eql(u8, p.key, battle_planet_key)) {
            worlds[worlds_len] = p.key;
            worlds_len += 1;
        }
    }

    const prior_owner_key = switch (source_owner) {
        .faction => |key| key,
        .merc_company => |id| gs.merc_companies.getPtr(id).?.faction_key,
        else => unreachable,
    };
    const effective_cap: usize = if (worlds_len == 0) wrecks.len else recovered_n;
    const dispersed = wrecks[effective_cap..];
    const recovered = wrecks[0..effective_cap];

    var next_listing: u32 = gs.next_listing_id;

    // Recovery returns wrecks to their explicit source owner, not merely its faction.
    for (recovered) |hid| {
        const inst = gs.hull_instances.getPtr(hid).?;
        inst.owner = source_owner;
        inst.status = .active;
        for (gs.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == hid and h.isOpen()) h.close(battle_day);
        }
        gs.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = hid,
            .from_day = battle_day,
            .to_day = null,
            .acquisition_type = .transfer,
            .prior_owner_key = prior_owner_key,
        });
        switch (source_owner) {
            .faction => |key| gs.faction_rosters.getPtr(key).?.appendAssumeCapacity(hid),
            .merc_company => {
                const at = std.mem.indexOfScalar(types.HullInstanceId, prepared.candidates, hid).?;
                const uid = gs.commitNextUnit(prepared.units[at]);
                toe.commitPlacementInCompany(gs, uid, prepared.company);
            },
            else => unreachable,
        }
    }

    // Dispersal: transfer to .market and build a black-market listing.
    for (dispersed) |hid| {
        // Draw: world index, then delay (documented draw order — rule 6 / .battle stream).
        const widx = rng.random(.battle).uintLessThan(usize, worlds_len);
        const delay = rng.random(.battle).intRangeAtMost(
            u32,
            tuning.market.black_market_delay_days_min,
            tuning.market.black_market_delay_days_max,
        );
        const lid: types.ListingId = @enumFromInt(next_listing);
        next_listing += 1;

        const inst = gs.hull_instances.getPtr(hid).?;
        inst.owner = .market;
        inst.status = .active;
        // Close the open ownership interval.
        for (gs.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == hid and h.isOpen()) h.close(battle_day);
        }
        // Open a transfer interval naming the original source affiliation.
        gs.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = hid,
            .from_day = battle_day,
            .to_day = null,
            .acquisition_type = .transfer,
            .prior_owner_key = prior_owner_key,
        });

        const listing = makeDispersedListing(gs, hid, lid, worlds[widx], battle_day, delay);
        gs.market_listings.appendAssumeCapacity(listing);
    }

    gs.next_listing_id = next_listing;
    // gs.rng is NOT written here — the caller commits it.
}

/// Prepare and commit the lost-field terminal disposition as one operation.
/// Direct callers receive failure atomicity; battle resolution stages the
/// preparation before its first gameplay mutation and calls the commit later.
pub fn disperseEnemyWrecks(
    gs: *GameState,
    alloc: std.mem.Allocator,
    wrecks: []const types.HullInstanceId,
    source_owner: hull_instance_mod.HullOwner,
    battle_day: u32,
    battle_planet_key: []const u8,
    rng: *rng_mod.Rng,
) !void {
    var list_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer list_arena.deinit();
    const prepared = try prepareEnemyWreckDispersal(gs, alloc, list_arena.allocator(), wrecks.len, source_owner, wrecks);
    commitEnemyWreckDispersal(gs, prepared, wrecks, source_owner, battle_day, battle_planet_key, rng);
}

/// Single owner of the monthly NPC black-market consumption rule
/// (rule 20/76/77; docs/p3f-faction-loop-design.md §4.1).
///
/// Called from tick.zig runMarkets on day == 1, after faction_surplus.runMonthly
/// (so NPCs see freshly minted listings). Draw order: pirates (PER) first, then
/// each active merc company in gs.merc_companies.keys() order (insertion order ==
/// MercCompanyId order);
/// within each buyer the listing is chosen by a .market draw over the remaining
/// eligible set (`planNpcBuyerDraws`). A merc company pays the listing price,
/// debited in the same commit as the hull transfer, and takes only a known
/// chassis it still needs (`rivals.mercCompanyNeedsHull`) priced within its
/// remaining C-bills, so the draw never spends it below zero. Pirates pay
/// nothing. Asset-safety: no player funds, forces, or units are touched.
/// gs.rng committed only on success (rules 7/11-13).
/// Each NPC buyer is evaluated with its own BuyerKind, so per-buyer reach
/// gating applies (pirates→PER worlds, mercs→non-PER worlds within their
/// base's market reach); the kind==.unit and hull_instance_id!=.none guard
/// excludes legacy abstraction black-market offers and part listings
/// (rule 1). A merc take becomes a pristine `.ready` unit of the company,
/// placed by `toe.placementDestination` in take order, and a take off its
/// base world is recorded in `GameState.merc_hull_arrivals`, both in the
/// same commit. A merc buyer without its company force is `CorruptSave`.
pub fn runNpcBlackMarketDraw(gs: *GameState) !void {
    const day = gs.clock.day_index;
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const alloc = gs.allocator();

    // Locate the PER faction key (fail-closed if absent).
    const per_row = faction_mod.find("PER") orelse return;
    const per_key = per_row.key; // static catalogue memory

    // Build the ordered buyer list on a fixed stack buffer:
    // entry 0 = pirate (PER), then one active merc company in insertion order.
    const max_buyers: usize = 256 + 1;
    const BuyerEntry = struct {
        kind: BuyerKind,
        merc_id: types.MercCompanyId, // .none for pirate
    };
    var buyers_buf: [max_buyers]BuyerEntry = undefined;
    var buyers_len: usize = 0;
    buyers_buf[buyers_len] = .{ .kind = .pirate, .merc_id = .none };
    buyers_len += 1;
    const merc_keys = gs.merc_companies.keys();
    var mercs_count: usize = 0;
    for (merc_keys) |merc_id| {
        if (mercs_count == max_buyers - 1) break;
        const company = gs.merc_companies.getPtr(merc_id) orelse unreachable;
        if (company.dissolved_day != 0) continue;
        buyers_buf[buyers_len] = .{ .kind = .merc_company, .merc_id = merc_id };
        buyers_len += 1;
        mercs_count += 1;
    }

    // ---- Prepare (fallible; no logical gs mutation) ----
    var rng_copy = gs.rng;

    // Consumed marker: one bool per listing, prevents two buyers from
    // taking the same hull (rule 1).
    const consumed = try scratch.alloc(bool, gs.market_listings.items.len);
    @memset(consumed, false);

    // Build the consumption plan buyer by buyer, in buyer order.
    var plan: std.ArrayListUnmanaged(NpcDrawTake) = .empty;
    for (buyers_buf[0..buyers_len], 0..) |buyer, bi| {
        try planNpcBuyerDraws(scratch, gs, buyer.kind, buyer.merc_id, bi, day, consumed, &rng_copy, &plan);
    }

    if (plan.items.len == 0) return;

    // Count per-buyer takes from the plan.
    var pirate_take: usize = 0;
    var merc_takes_buf: [max_buyers - 1]usize = [_]usize{0} ** (max_buyers - 1);
    for (plan.items) |entry| {
        if (entry.buyer_idx == 0) {
            pirate_take += 1;
        } else {
            merc_takes_buf[entry.buyer_idx - 1] += 1;
        }
    }
    // Stage the faction roster and merc arrival maps in one reclaimable
    // owner, replaced only after both are ready, so an OOM retains no
    // staging data. The arena this commit replaces may own the current
    // arrival map, so it is always restaged here.
    const faction_lifecycle = try gs.lifecycleArena();
    errdefer gs.discardLifecycleArena(faction_lifecycle);
    const faction_alloc = faction_lifecycle.arena.allocator();
    var staged_faction_rosters = std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(types.HullInstanceId)).empty;
    try staged_faction_rosters.ensureTotalCapacity(faction_alloc, gs.faction_rosters.count());
    for (gs.faction_rosters.keys(), gs.faction_rosters.values()) |key, roster| {
        var replacement: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        try replacement.appendSlice(faction_alloc, roster.items);
        staged_faction_rosters.putAssumeCapacity(key, replacement);
    }
    var arrivals: usize = 0;
    for (plan.items) |entry| arrivals += @intFromBool(entry.arrive_day != null);
    var staged_arrivals = try gs.merc_hull_arrivals.clone(faction_alloc);
    try staged_arrivals.ensureUnusedCapacity(faction_alloc, arrivals);

    if (pirate_take > 0) {
        const gop = try staged_faction_rosters.getOrPut(faction_alloc, per_key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.ensureUnusedCapacity(faction_alloc, pirate_take);
    }

    // One pristine `.ready` unit per merc take, in plan order, placed in its
    // company (`toe.placementDestination`).
    const merc_keys_taken = try scratch.alloc([]const u8, plan.items.len - pirate_take);
    const merc_takes = try scratch.alloc(NpcDrawTake, merc_keys_taken.len);
    var taken: usize = 0;
    for (plan.items) |entry| {
        if (entry.buyer_idx == 0) continue;
        merc_keys_taken[taken] = gs.hull_instances.get(gs.market_listings.items[entry.listing_idx].hull_instance_id).?.base_key;
        merc_takes[taken] = entry;
        taken += 1;
    }
    const company_forces = try scratch.alloc(types.ForceId, mercs_count);
    for (0..mercs_count) |mi| {
        if (merc_takes_buf[mi] == 0) continue;
        const merc_id = buyers_buf[mi + 1].merc_id;
        company_forces[mi] = rivals.mercCompanyForce(gs, merc_id) orelse return error.CorruptSave;
        try toe.reserveCompanyPlacements(&gs.forces, gs.allocator(), company_forces[mi], merc_takes_buf[mi]);
    }
    const units = try gs.prepareUnitBatch(scratch, merc_keys_taken);
    for (units.units, merc_takes) |*u, entry| {
        u.outfit = .{ .merc_company = buyers_buf[entry.buyer_idx].merc_id };
        u.hull_instance_id = gs.market_listings.items[entry.listing_idx].hull_instance_id;
    }

    // This is the final fallible operation. Map entries are staged above, so
    // preparation never mutates a campaign map.
    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, plan.items.len);

    // ---- Commit (infallible: no allocation past this point) ----
    for (plan.items) |entry| {
        const l = gs.market_listings.items[entry.listing_idx];
        const hid = l.hull_instance_id;
        const inst = gs.hull_instances.getPtr(hid).?;

        if (entry.buyer_idx == 0) {
            // Pirate (PER) acquisition.
            inst.owner = .{ .faction = per_key };
            inst.status = .active;
            for (gs.hull_ownership_history.items) |*h| {
                if (h.hull_instance_id == hid and h.isOpen()) h.close(day);
            }
            gs.hull_ownership_history.appendAssumeCapacity(.{
                .hull_instance_id = hid,
                .from_day = day,
                .to_day = null,
                .acquisition_type = .transfer,
                .prior_owner_key = "market", // static string literal — no dupe needed
            });
            staged_faction_rosters.getPtr(per_key).?.appendAssumeCapacity(hid);
        } else {
            // Merc company acquisition.
            const merc_id = buyers_buf[entry.buyer_idx].merc_id;
            inst.owner = .{ .merc_company = merc_id };
            inst.status = .active;
            for (gs.hull_ownership_history.items) |*h| {
                if (h.hull_instance_id == hid and h.isOpen()) h.close(day);
            }
            gs.hull_ownership_history.appendAssumeCapacity(.{
                .hull_instance_id = hid,
                .from_day = day,
                .to_day = null,
                .acquisition_type = .transfer,
                .prior_owner_key = "market",
            });
            if (entry.arrive_day) |arrive_day| staged_arrivals.putAssumeCapacity(hid, arrive_day);
            gs.merc_companies.getPtr(merc_id).?.cbills -= entry.price;
        }
    }
    gs.commitUnitBatch(units);
    for (units.units, merc_takes) |u, entry| toe.commitPlacementInCompany(gs, u.id, company_forces[entry.buyer_idx - 1]);

    // Remove consumed listings infallibly: sort by listing_idx descending so
    // each orderedRemove does not shift any remaining consumed index.
    std.mem.sort(NpcDrawTake, plan.items, {}, struct {
        fn desc(_: void, a: NpcDrawTake, b: NpcDrawTake) bool {
            return a.listing_idx > b.listing_idx;
        }
    }.desc);
    for (plan.items) |entry| {
        _ = gs.market_listings.orderedRemove(entry.listing_idx);
    }

    gs.faction_rosters = staged_faction_rosters;
    gs.merc_hull_arrivals = staged_arrivals;
    gs.replaceFactionRosterLifecycleArena(faction_lifecycle);
    gs.rng = rng_copy;
}

/// One planned NPC black-market take; a merc buyer pays `price`, a pirate 0.
/// `arrive_day` is a merc take's `npc_base.deliveryArrival` to its base, null
/// on the base world and for a pirate.
const NpcDrawTake = struct { buyer_idx: usize, listing_idx: usize, price: types.CBills, arrive_day: ?u32 = null };

/// Plan one buyer's monthly draws into `plan` (docs/p3f-faction-loop-design.md
/// §4.1). The eligible set is the not-yet-consumed unit listings with a hull
/// instance that `buyer` can reach (`buyerEligible`; pirates and mercs reach
/// disjoint worlds), and for a merc buyer only listings its base reaches
/// (`npc_base.listingReachable`; docs/p5d-conflict-world-design.md D21).
/// `CorruptSave` for a merc company with an unknown band or base. Before each
/// of up to `npc_black_market_draws_per_month`
/// draws, a merc buyer's set narrows to known chassis the company still needs
/// for its band (`rivals.mercCompanyNeedsHull`) priced within its remaining
/// C-bills; each take spends the price and counts the kind. An empty set ends the buyer's
/// turn without a draw. The `.market` draw and swap-remove order match a
/// buyer whose set never narrows.
fn planNpcBuyerDraws(
    scratch: std.mem.Allocator,
    gs: *GameState,
    buyer: BuyerKind,
    merc_id: types.MercCompanyId,
    buyer_idx: usize,
    day: u32,
    consumed: []bool,
    rng: *rng_mod.Rng,
    plan: *std.ArrayListUnmanaged(NpcDrawTake),
) !void {
    const pays = buyer == .merc_company;
    const company: ?merc_company_mod.MercCompany = if (pays) gs.merc_companies.get(merc_id).? else null;
    const band: ?*const merc_band.Band = if (company) |c| try rivals.mercCompanyBand(c) else null;
    const base: ?*const planet_mod.Planet = if (company) |c| try npc_base.companyBase(c) else null;

    var elig: std.ArrayListUnmanaged(usize) = .empty;
    for (gs.market_listings.items, 0..) |l, i| {
        if (consumed[i]) continue;
        if (!buyerEligible(gs, l, buyer, day)) continue;
        if (l.kind != .unit) continue;
        if (l.hull_instance_id == .none) continue;
        if (base) |b| if (!try npc_base.listingReachable(gs, b, l, null)) continue;
        try elig.append(scratch, i);
    }

    var cash: types.CBills = if (company) |c| c.cbills else 0;
    var counts: rivals.MercHullCounts = if (pays) rivals.mercCompanyHullCounts(gs, merc_id) else .{};
    var candidates: std.ArrayListUnmanaged(usize) = .empty;
    for (0..tuning.market.npc_black_market_draws_per_month) |_| {
        candidates.clearRetainingCapacity();
        for (elig.items) |i| {
            const l = gs.market_listings.items[i];
            if (band) |b| {
                const chassis = chassis_mod.find(l.item_key) orelse continue;
                if (!rivals.mercCompanyNeedsHull(b, counts, chassis.kind) or l.price > cash) continue;
            }
            try candidates.append(scratch, i);
        }
        if (candidates.items.len == 0) return;

        const idx = candidates.items[rng.random(.market).uintLessThan(usize, candidates.items.len)];
        const l = gs.market_listings.items[idx];
        const arrive_day: ?u32 = if (base) |b| npc_base.deliveryArrival((try npc_base.listingSource(gs, l, null)).origin(), b, day) else null;
        try plan.append(scratch, .{ .buyer_idx = buyer_idx, .listing_idx = idx, .price = if (pays) l.price else 0, .arrive_day = arrive_day });
        consumed[idx] = true;
        _ = elig.swapRemove(std.mem.indexOfScalar(usize, elig.items, idx).?);
        if (pays) {
            cash -= l.price;
            counts.add(chassis_mod.find(l.item_key).?.kind);
        }
    }
}

/// Single owner of the monthly pirate-pool trickle rule (rule 20/76/77;
/// docs/p3f-faction-loop-design.md §2.6, §7 delivery table).
///
/// Called from tick.zig runMarkets on day == 1, after runNpcBlackMarketDraw.
/// Mints a fractional monthly share of tuning.generation.pirate_replenishment_hulls_per_year
/// new hulls into faction_rosters["PER"] via the PER RAT, advancing the .rosters
/// stream. Independent of the market (does not consume listings; creates fresh hulls).
/// gs.rng committed only on success (rules 7/11-13).
pub fn runPirateReplenishment(gs: *GameState) !void {
    const day = gs.clock.day_index;
    const from_day = day -| types.days_per_month;
    const year = gs.clock.date.year;
    const alloc = gs.allocator();

    // Locate PER; fail-closed if absent (matches seedPirateRoster).
    const per_row = faction_mod.find("PER") orelse return;
    const per_key = per_row.key; // static catalogue memory

    const output = market.factionManufacturedBetween(
        from_day,
        day,
        tuning.generation.pirate_replenishment_hulls_per_year,
    );
    if (output == 0) return; // no draw, no rng commit, no mutation

    // ---- Prepare (fallible) ----
    var rng_copy = gs.rng;
    var next_id = gs.next_hull_instance_id;

    // Pre-build HullInstance values (loadout appends are fallible — must happen here
    // in the prepare phase, before any gs mutation).
    const built = try alloc.alloc(hull_instance_mod.HullInstance, output);
    for (built) |*inst| inst.* = hull_instance_mod.HullInstance{};
    for (0..output) |idx| {
        const hid: types.HullInstanceId = @enumFromInt(next_id);
        next_id += 1;
        const ch = roster_gen.rollFactionPoolOne(&rng_copy, .rosters, per_key, year);
        var inst: hull_instance_mod.HullInstance = .{
            .id = hid,
            .base_key = ch.key, // static catalogue memory
            .status = .active,
            .intro_year = ch.intro_year,
            .pre_campaign = false, // minted during the campaign (unlike seedPirateRoster)
            .owner = .{ .faction = per_key }, // static catalogue key
        };
        for (ch.loadout) |slot| {
            try inst.loadout.append(alloc, .{ .part_key = slot.part });
        }
        built[idx] = inst;
    }

    // Stage the PER roster entry in reclaimable storage before touching campaign
    // state. Every roster buffer moves into the replacement owner before its
    // predecessor can be released.
    const faction_lifecycle = try gs.lifecycleArena();
    errdefer gs.discardLifecycleArena(faction_lifecycle);
    const faction_alloc = faction_lifecycle.arena.allocator();
    var staged_faction_rosters = std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(types.HullInstanceId)).empty;
    try staged_faction_rosters.ensureTotalCapacity(faction_alloc, gs.faction_rosters.count());
    for (gs.faction_rosters.keys(), gs.faction_rosters.values()) |key, roster| {
        var replacement: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        try replacement.appendSlice(faction_alloc, roster.items);
        staged_faction_rosters.putAssumeCapacity(key, replacement);
    }
    const roster_gop = try staged_faction_rosters.getOrPut(faction_alloc, per_key);
    if (!roster_gop.found_existing) roster_gop.value_ptr.* = .empty;
    try roster_gop.value_ptr.ensureUnusedCapacity(faction_alloc, output);

    // These are the final fallible reservations. The roster map entry remains
    // staged until both succeed.
    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, output);
    try gs.hull_instances.ensureUnusedCapacity(alloc, output);

    // ---- Commit (infallible: no allocation past this point) ----
    const roster = staged_faction_rosters.getPtr(per_key).?;
    for (built) |inst| {
        gs.hull_instances.putAssumeCapacity(inst.id, inst);
        gs.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = inst.id,
            .from_day = day,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = per_key, // static catalogue key — no dupe needed
        });
        roster.appendAssumeCapacity(inst.id);
    }
    gs.faction_rosters = staged_faction_rosters;
    gs.replaceFactionRosterLifecycleArena(faction_lifecycle);
    gs.next_hull_instance_id = next_id;
    gs.rng = rng_copy;
}

// ---- Tests ---------------------------------------------------------------

const testing = std.testing;
const digest = @import("digest.zig");
const force = @import("../domain/force.zig");

/// Seed N hull instances into a faction limbo state: owner = .{ .faction = key },
/// status = .active, open ownership interval (to_day = 0), NOT in any roster.
/// Returns a slice of the seeded HullInstanceIds (arena-owned by the caller's alloc).
fn seedLimboWrecks(
    gs: *GameState,
    alloc: std.mem.Allocator,
    faction_key: []const u8,
    n: u32,
    base_key: []const u8,
) ![]types.HullInstanceId {
    const ids = try alloc.alloc(types.HullInstanceId, n);
    for (0..n) |i| {
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), hid, .{
            .id = hid,
            .base_key = base_key,
            .owner = .{ .faction = faction_key },
            .status = .active,
        });
        try gs.hull_ownership_history.append(gs.allocator(), .{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = faction_key,
        });
        ids[i] = hid;
    }
    return ids;
}

test "disperseEnemyWrecks: recovers up to capacity, disperses the remainder to other black-market worlds" {
    // Rule 67: split/placement/window invariants.
    // N = enemy_recovery_capacity + 3 wrecks; battle world = "solaris7" (a black-market world).
    // Expect: exactly enemy_recovery_capacity hulls recovered into faction roster;
    // the remaining 3 get market listings on a black-market world != "solaris7",
    // available_after in [battle_day+min, battle_day+max], expiry after its
    // availability window, hull_instance_id set.
    var gs = GameState.init(testing.allocator, .{ .seed = 7201 });
    defer gs.deinit();

    const faction_key = "DC";
    const battle_day: u32 = 100;
    const battle_planet = "solaris7";
    const cap: u32 = tuning.market.enemy_recovery_capacity;
    const n: u32 = cap + 3;

    // Pre-insert enemy faction roster entry so getOrPut never needs to grow the map.
    {
        const gop = try gs.faction_rosters.getOrPut(gs.allocator(), faction_key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
    }

    var buf: [32]types.HullInstanceId = undefined;
    const wrecks = try seedLimboWrecks(&gs, testing.allocator, faction_key, n, "LCT-1V");
    defer testing.allocator.free(wrecks);
    std.mem.copyForwards(types.HullInstanceId, buf[0..n], wrecks[0..n]);

    var rng = rng_mod.Rng.init(7201);
    try disperseEnemyWrecks(&gs, gs.allocator(), buf[0..n], .{ .faction = faction_key }, battle_day, battle_planet, &rng);

    // Check recovered hulls.
    const roster = gs.faction_rosters.get(faction_key).?;
    try testing.expectEqual(cap, @as(u32, @intCast(roster.items.len)));
    for (buf[0..cap]) |hid| {
        const inst = gs.hull_instances.getPtr(hid).?;
        try testing.expectEqual(hull_instance_mod.OwnerType.faction, std.meta.activeTag(inst.owner));
        var found = false;
        for (roster.items) |rid| if (rid == hid) {
            found = true;
            break;
        };
        try testing.expect(found);
    }

    // Check dispersed listings.
    try testing.expectEqual(@as(u32, 3), @as(u32, @intCast(gs.market_listings.items.len)));
    for (buf[cap..n], gs.market_listings.items) |hid, listing| {
        const inst = gs.hull_instances.getPtr(hid).?;
        try testing.expectEqual(hull_instance_mod.OwnerType.market, std.meta.activeTag(inst.owner));
        try testing.expect(listing.black_market);
        try testing.expect(!std.mem.eql(u8, listing.planet_key, battle_planet));
        try testing.expect(listing.available_after >= battle_day + tuning.market.black_market_delay_days_min);
        try testing.expect(listing.available_after <= battle_day + tuning.market.black_market_delay_days_max);
        try testing.expectEqual(listing.available_after + tuning.market.faction_surplus_listing_days, listing.expires_day);
        try testing.expectEqual(hid, listing.hull_instance_id);
        // Verify planet_key is a known black-market world.
        var is_bm_world = false;
        for (planet_mod.catalog) |*p| {
            if (p.black_market and std.mem.eql(u8, p.key, listing.planet_key)) {
                is_bm_world = true;
                break;
            }
        }
        try testing.expect(is_bm_world);
    }
    // next_listing_id advanced by 3.
    try testing.expectEqual(@as(u32, 1 + 3), gs.next_listing_id);
    _ = &gs; // suppress unused warning
}

test "disperseEnemyWrecks: every pool wreck reaches exactly one terminal disposition (rule 1 regression)" {
    // Rule 68: the rule-1 leak regression. Reconstruct the exact limbo state,
    // call, then assert no hull is owner==.faction while absent from the roster,
    // and every input wreck is either recovered (in roster) or dispersed
    // (owner==.market with a matching listing).
    var gs = GameState.init(testing.allocator, .{ .seed = 7202 });
    defer gs.deinit();

    const faction_key = "LC";
    const battle_day: u32 = 200;
    const battle_planet = "galatea";
    const n: u32 = tuning.market.enemy_recovery_capacity + 2;

    {
        const gop = try gs.faction_rosters.getOrPut(gs.allocator(), faction_key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
    }

    const wrecks = try seedLimboWrecks(&gs, testing.allocator, faction_key, n, "LCT-1V");
    defer testing.allocator.free(wrecks);

    var rng = rng_mod.Rng.init(7202);
    try disperseEnemyWrecks(&gs, gs.allocator(), wrecks, .{ .faction = faction_key }, battle_day, battle_planet, &rng);

    // Verify: no hull in the input is still owner==.faction while absent from roster.
    const roster = gs.faction_rosters.get(faction_key).?;
    for (wrecks) |hid| {
        const inst = gs.hull_instances.getPtr(hid).?;
        switch (inst.owner) {
            .faction => {
                // Must be present in roster.
                var found = false;
                for (roster.items) |rid| if (rid == hid) {
                    found = true;
                    break;
                };
                try testing.expect(found);
            },
            .market => {
                // Must have a matching listing.
                var found = false;
                for (gs.market_listings.items) |l| {
                    if (l.hull_instance_id == hid) {
                        found = true;
                        break;
                    }
                }
                try testing.expect(found);
            },
            else => try testing.expect(false), // unexpected owner type
        }
    }
}

test "disperseEnemyWrecks: each recovered merc-company wreck becomes a pristine unit placed in its company" {
    var gs = GameState.init(testing.allocator, .{ .seed = 7204 });
    defer gs.deinit();

    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const faction_key = "DC";
    const battle_day: u32 = 300;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{
        .id = merc_id,
        .faction_key = faction_key,
    });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});

    const n: u32 = tuning.market.enemy_recovery_capacity;
    const wrecks = try testing.allocator.alloc(types.HullInstanceId, n);
    defer testing.allocator.free(wrecks);
    for (wrecks, 0..) |*hid, i| {
        hid.* = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), hid.*, .{
            .id = hid.*,
            .base_key = "LCT-1V",
            .owner = .{ .merc_company = merc_id },
            .status = .active,
        });
        try gs.hull_ownership_history.append(gs.allocator(), .{
            .hull_instance_id = hid.*,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = faction_key,
        });
        _ = i;
    }

    var rng = rng_mod.Rng.init(7204);
    try disperseEnemyWrecks(&gs, gs.allocator(), wrecks, .{ .merc_company = merc_id }, battle_day, "galatea", &rng);

    try testing.expectEqualSlices(types.HullInstanceId, wrecks, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id));
    const first_lance = gs.force(rivals.mercCompanyForce(&gs, merc_id).?).?.children.items[0];
    for (wrecks) |hid| {
        const inst = gs.hull_instances.getPtr(hid).?;
        try testing.expectEqual(hull_instance_mod.OwnerType.merc_company, std.meta.activeTag(inst.owner));
    }
    for (gs.units.values()) |u| {
        try testing.expectEqual(unit_mod.UnitStatus.ready, u.status);
        try testing.expectEqual(@as(u8, 100), u.armor_pct);
        for (u.slots.items) |slot| try testing.expectEqual(unit_mod.PartCondition.ok, slot.condition);
        try testing.expectEqual(first_lance, u.force);
    }
    try testing.expect(gs.faction_rosters.get(faction_key) == null);
}

test "disperseEnemyWrecks: a failing allocator leaves stateHash unchanged" {
    // Rule 69: failure-atomicity. Sweep fail_index from 0; every OOM must leave
    // stateHash unchanged. First success must change the hash.
    // Pattern from faction_surplus.zig atomicity test (contract rule 69).
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();

    const faction_key = "DC";
    const battle_day: u32 = 50;
    const battle_planet = "antallos";
    const n: u32 = tuning.market.enemy_recovery_capacity + 1;

    var gs = GameState.init(outer.allocator(), .{ .seed = 7203 });
    gs.clock.day_index = battle_day;

    // Pre-insert the enemy roster entry so getOrPut never creates a new key.
    {
        const gop = try gs.faction_rosters.getOrPut(gs.allocator(), faction_key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
    }

    // Seed wrecks using the outer arena allocator.
    const wrecks = try seedLimboWrecks(&gs, outer.allocator(), faction_key, n, "LCT-1V");

    // Pre-reserve capacity on all arrays disperseEnemyWrecks will touch, so
    // ensureUnusedCapacity inside the call is a no-op and only the fresh
    // alloc paths go through the failing allocator.
    try gs.hull_ownership_history.ensureUnusedCapacity(gs.allocator(), n * 2 + 4);
    try gs.market_listings.ensureUnusedCapacity(gs.allocator(), n + 4);
    try gs.faction_rosters.getPtr(faction_key).?.ensureUnusedCapacity(gs.allocator(), n + 4);

    const before = digest.stateHash(&gs);

    var i: usize = 0;
    while (true) : (i += 1) {
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();

        var rng = rng_mod.Rng.init(7203 + @as(u64, i));
        if (disperseEnemyWrecks(&gs, gs.allocator(), wrecks, .{ .faction = faction_key }, battle_day, battle_planet, &rng)) |_| {
            // Success: state must have changed.
            try testing.expect(digest.stateHash(&gs) != before);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, digest.stateHash(&gs));
        }
    }

    // A merc company's lost field: each recovered wreck becomes a unit placed
    // in its company, so a failure also leaves units, forces and every id
    // counter as they were.
    gs.arena.child_allocator = outer.allocator();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .faction_key = faction_key, .band_key = "band_3" });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    const merc_wrecks = try outer.allocator().alloc(types.HullInstanceId, n);
    for (merc_wrecks) |*hid| {
        hid.* = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), hid.*, .{ .id = hid.*, .base_key = "LCT-1V", .owner = .{ .merc_company = merc_id } });
        try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hid.*, .acquisition_type = .initial, .prior_owner_key = faction_key });
    }
    const merc_before = digest.stateHash(&gs);
    const counters_before = .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id };
    i = 0;
    while (true) : (i += 1) {
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();

        var rng = rng_mod.Rng.init(7203 + @as(u64, i));
        if (disperseEnemyWrecks(&gs, gs.allocator(), merc_wrecks, .{ .merc_company = merc_id }, battle_day, battle_planet, &rng)) |_| {
            try testing.expectEqual(@min(n, tuning.market.enemy_recovery_capacity), (try rivals.mercCompanyHullsForTest(&gs, outer.allocator(), merc_id)).len);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(merc_before, digest.stateHash(&gs));
            try testing.expectEqual(counters_before, .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id });
        }
    }
}

test "buyerEligible: black_market flag and available_after window gates (buyer-independent)" {
    // Rule 67: buyerEligible gates (1) black_market flag and (2) available_after
    // window are buyer-independent and evaluated before reach. Table exercises
    // each gate independently. The reach dimension is covered by the dedicated
    // reach tests below.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57100 });
    defer gs.deinit();

    const current_day: u32 = 50;

    const Case = struct {
        black_market: bool,
        available_after: u32,
        want: bool,
    };
    const cases = [_]Case{
        .{ .black_market = true, .available_after = 0, .want = true },
        .{ .black_market = true, .available_after = 50, .want = true },
        .{ .black_market = true, .available_after = 51, .want = false },
        .{ .black_market = false, .available_after = 0, .want = false },
        .{ .black_market = false, .available_after = 50, .want = false },
    };

    for (cases) |c| {
        if (c.want) {
            // want=true: use a PER world with .pirate buyer so reach is satisfied.
            // Isolates gates (1) and (2) from the reach dimension.
            const listing = market.Listing{
                .kind = .unit,
                .item_key = "SHD-2H",
                .rarity = .common,
                .price = 0,
                .black_market = c.black_market,
                .available_after = c.available_after,
                .planet_key = "antallos",
            };
            try std.testing.expectEqual(c.want, buyerEligible(&gs, listing, .pirate, current_day));
        } else {
            // want=false: these rows fail at gate (1) or (2), before reach.
            // Buyer-independent: verify all three buyer kinds return false.
            const buyers = [_]BuyerKind{ .player, .pirate, .merc_company };
            const listing = market.Listing{
                .kind = .unit,
                .item_key = "SHD-2H",
                .rarity = .common,
                .price = 0,
                .black_market = c.black_market,
                .available_after = c.available_after,
            };
            for (buyers) |buyer| {
                try std.testing.expectEqual(c.want, buyerEligible(&gs, listing, buyer, current_day));
            }
        }
    }
}

test "buyerEligible: pirate reaches PER worlds, merc companies reach non-PER worlds" {
    // Rule 67: reach-rule table. For each of the eight black-market worlds,
    // pirate→PER only; merc_company→non-PER only (disjoint sets). One invariant,
    // one table (test proportionality). gs not needed for these two buyer kinds.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57101 });
    defer gs.deinit();

    const current_day: u32 = 100;
    const Row = struct { key: []const u8, is_per: bool };
    const worlds = [_]Row{
        .{ .key = "antallos", .is_per = true },
        .{ .key = "tortuga_prime", .is_per = true },
        .{ .key = "star_s_end", .is_per = true },
        .{ .key = "herotitus", .is_per = true },
        .{ .key = "galatea", .is_per = false },
        .{ .key = "solaris7", .is_per = false },
        .{ .key = "outreach", .is_per = false },
        .{ .key = "canopus4", .is_per = false },
    };

    for (worlds) |w| {
        const listing = market.Listing{
            .kind = .unit,
            .item_key = "SHD-2H",
            .rarity = .common,
            .price = 0,
            .black_market = true,
            .available_after = 0,
            .planet_key = w.key,
        };
        try std.testing.expectEqual(w.is_per, buyerEligible(&gs, listing, .pirate, current_day));
        try std.testing.expectEqual(!w.is_per, buyerEligible(&gs, listing, .merc_company, current_day));
    }
}

test "buyerEligible: player reaches HQ worlds and active-contract worlds only" {
    // Rule 67: player reach branches. HQ world → true; active-contract deployed
    // world → true; unrelated world → false; transit contract (non-active) → false.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57102 });
    defer gs.deinit();

    const current_day: u32 = 100;
    const hq_id: types.HqId = @enumFromInt(1);
    const contract_id: types.ContractId = @enumFromInt(1);
    const transit_id: types.ContractId = @enumFromInt(2);
    const force_id: types.ForceId = @enumFromInt(1);

    // HQ on galatea.
    try gs.hqs.put(gs.allocator(), hq_id, .{
        .id = hq_id,
        .name = "Test HQ",
        .tier = .field,
        .planet_key = "galatea",
    });
    // Active contract with a deployed company on solaris7.
    try gs.contracts.put(gs.allocator(), contract_id, .{
        .id = contract_id,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "Bandits",
        .planet_key = "solaris7",
        .terms = .{ .length_months = 6, .base_pay_month = 0 },
        .status = .active,
        .assigned_company = force_id,
    });
    // Transit contract on outreach: transit != active → no reach.
    try gs.contracts.put(gs.allocator(), transit_id, .{
        .id = transit_id,
        .kind = .garrison_duty,
        .employer_key = "FWL",
        .enemy_key = "Bandits",
        .planet_key = "outreach",
        .terms = .{ .length_months = 6, .base_pay_month = 0 },
        .status = .transit,
        .assigned_company = force_id,
    });

    const mkL = struct {
        fn f(pk: []const u8) market.Listing {
            return .{ .kind = .unit, .item_key = "SHD-2H", .rarity = .common, .price = 0, .black_market = true, .available_after = 0, .planet_key = pk };
        }
    }.f;

    // HQ world: reachable.
    try std.testing.expect(buyerEligible(&gs, mkL("galatea"), .player, current_day));
    // Active-contract deployed world: reachable.
    try std.testing.expect(buyerEligible(&gs, mkL("solaris7"), .player, current_day));
    // Unrelated world: not reachable.
    try std.testing.expect(!buyerEligible(&gs, mkL("antallos"), .player, current_day));
    // Transit contract world (non-active): not reachable.
    try std.testing.expect(!buyerEligible(&gs, mkL("outreach"), .player, current_day));
}

test "runNpcBlackMarketDraw: pirates consume only PER-world listings, mercs only non-PER; asset-safety" {
    // Rule 67: consumer-agreement test. Seed 2 PER-world listings (antallos)
    // and 2 non-PER listings (galatea). Pirates (reach: PER only) take the
    // first; mercs (reach: non-PER only) take the second. Asset-safety: player
    // funds unchanged (rule 67, P3f.3 §7).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57103 });
    defer gs.deinit();

    // One merc company so buyers_buf includes a merc entry.
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});

    const day: u32 = 30;
    gs.clock.day_index = day;

    // Seed 4 hull instances: 0–1 will back PER listings, 2–3 non-PER.
    var hull_ids: [4]types.HullInstanceId = undefined;
    for (0..4) |i| {
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        hull_ids[i] = hid;
        try gs.hull_instances.put(gs.allocator(), hid, .{
            .id = hid,
            .base_key = "LCT-1V",
            .owner = .market,
            .status = .active,
        });
        try gs.hull_ownership_history.append(gs.allocator(), .{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .transfer,
            .prior_owner_key = "DC",
        });
    }

    // Build listings: hull_ids[0,1] on "antallos" (PER), hull_ids[2,3] on "galatea" (non-PER).
    for (0..4) |i| {
        const pk: []const u8 = if (i < 2) "antallos" else "galatea";
        const lid: types.ListingId = @enumFromInt(gs.next_listing_id);
        gs.next_listing_id += 1;
        try gs.market_listings.append(gs.allocator(), .{
            .kind = .unit,
            .item_key = "LCT-1V",
            .rarity = .common,
            .price = 0,
            .black_market = true,
            .available_after = 0,
            .planet_key = pk,
            .hull_instance_id = hull_ids[i],
            .id = lid,
        });
    }

    const funds_before = gs.funds;

    try runNpcBlackMarketDraw(&gs);

    // Asset-safety: player funds unchanged.
    try std.testing.expectEqual(funds_before, gs.funds);

    // Pirate (PER) roster: every hull came from a PER-world listing (hull_ids[0] or [1]).
    if (gs.faction_rosters.get("PER")) |per_roster| {
        for (per_roster.items) |hid| {
            try std.testing.expect(hid == hull_ids[0] or hid == hull_ids[1]);
        }
    }

    // Merc company roster: every hull came from a non-PER listing (hull_ids[2] or [3]).
    for (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)) |hid| {
        try std.testing.expect(hid == hull_ids[2] or hid == hull_ids[3]);
    }

    // No PER-world hull in merc roster; no non-PER hull in pirate roster.
    if (gs.faction_rosters.get("PER")) |per_roster| {
        for (per_roster.items) |hid| {
            try std.testing.expect(hid != hull_ids[2] and hid != hull_ids[3]);
        }
    }
    for (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)) |hid| {
        try std.testing.expect(hid != hull_ids[0] and hid != hull_ids[1]);
    }
}

test "runNpcBlackMarketDraw: dissolved merc companies do not buy listings" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57104 });
    defer gs.deinit();

    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .dissolved_day = 1 });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hid, .{ .id = hid, .base_key = "LCT-1V", .owner = .market });
    try gs.market_listings.append(gs.allocator(), .{
        .id = @enumFromInt(gs.next_listing_id),
        .kind = .unit,
        .item_key = "LCT-1V",
        .rarity = .common,
        .price = 0,
        .black_market = true,
        .planet_key = "galatea",
        .hull_instance_id = hid,
    });

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try testing.expectEqual(hull_instance_mod.OwnerType.market, std.meta.activeTag(gs.hull_instances.getPtr(hid).?.owner));
    try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)).len);
}

/// The band of the merc buyers below: one whose line takes vehicles.
const merc_test_band = "band_3";

/// The base of the merc buyers below, all of faction LC: Galatea, the world
/// their non-PER listings stand on, so every take is on their base world.
const merc_test_base = "galatea";

/// Add a market-owned hull and its merc-reachable (non-PER) black-market
/// listing at `price`.
fn addMercDrawListing(gs: *GameState, base_key: []const u8, price: types.CBills) !types.HullInstanceId {
    const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hid, .{ .id = hid, .base_key = base_key, .owner = .market });
    try gs.hull_ownership_history.append(gs.allocator(), .{
        .hull_instance_id = hid,
        .from_day = 0,
        .acquisition_type = .transfer,
        .prior_owner_key = "market",
    });
    try gs.market_listings.append(gs.allocator(), .{
        .id = @enumFromInt(gs.next_listing_id),
        .kind = .unit,
        .item_key = base_key,
        .rarity = .common,
        .price = price,
        .black_market = true,
        .planet_key = "galatea",
        .hull_instance_id = hid,
    });
    gs.next_listing_id += 1;
    return hid;
}

/// Give a merc company `n` units of active hulls of `base_key`.
fn addMercRosterHulls(gs: *GameState, merc_id: types.MercCompanyId, base_key: []const u8, n: usize) !void {
    for (0..n) |_| {
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), hid, .{ .id = hid, .base_key = base_key, .owner = .{ .merc_company = merc_id } });
        try rivals.giveMercCompanyHullsForTest(gs, merc_id, &.{hid});
    }
}

test "runNpcBlackMarketDraw: a merc take debits the listing price and becomes a pristine unit in the company's first lance" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57108 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const cash: types.CBills = 3_000_000;
    const price: types.CBills = 1_000_000;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    const hid = try addMercDrawListing(&gs, "LCT-1V", price);
    const next_unit = gs.next_unit_id;

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqualSlices(types.HullInstanceId, &.{hid}, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id));
    try testing.expectEqual(cash - price, gs.merc_companies.get(merc_id).?.cbills);
    const u = gs.unit(@enumFromInt(next_unit)).?;
    try testing.expectEqual(next_unit + 1, gs.next_unit_id);
    try testing.expectEqual(unit_mod.UnitStatus.ready, u.status);
    try testing.expectEqualStrings("LCT-1V", u.chassis_key);
    const first_lance = gs.force(rivals.mercCompanyForce(&gs, merc_id).?).?.children.items[0];
    try testing.expectEqual(first_lance, u.force);
    try testing.expectEqualSlices(types.UnitId, &.{u.id}, gs.force(first_lance).?.units.items);
}

test "runNpcBlackMarketDraw: an unaffordable listing is refused without a market draw" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57109 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const price: types.CBills = 1_000_000;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = price - 1 });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    const hid = try addMercDrawListing(&gs, "LCT-1V", price);
    const rng_before = gs.rng;

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(price - 1, gs.merc_companies.get(merc_id).?.cbills);
    try testing.expectEqual(rng_before, gs.rng);
}

test "runNpcBlackMarketDraw: a company at its procurement target refuses a mek" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57110 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const cash: types.CBills = 100_000_000;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    try addMercRosterHulls(&gs, merc_id, "LCT-1V", merc_band.lineTarget(merc_band.find(merc_test_band).?));
    try addMercRosterHulls(&gs, merc_id, "TR-7", @as(usize, tuning.generation.merc_company_air_reserve_lances) * force.lance_size);
    const hid = try addMercDrawListing(&gs, "LCT-1V", 1);
    const rng_before = gs.rng;

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(cash, gs.merc_companies.get(merc_id).?.cbills);
    try testing.expectEqual(rng_before, gs.rng);
}

test "runNpcBlackMarketDraw: remaining cash bounds a merc company's second take" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57111 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const price: types.CBills = 1_000_000;
    const cash: types.CBills = 2 * price - 1;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    _ = try addMercDrawListing(&gs, "LCT-1V", price);
    _ = try addMercDrawListing(&gs, "LCT-1V", price);

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(@as(usize, 1), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)).len);
    try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try testing.expectEqual(cash - price, gs.merc_companies.get(merc_id).?.cbills);
}

test "runNpcBlackMarketDraw: a merc company takes needed vehicles but no infantry" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57112 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const cash: types.CBills = 100_000_000;
    const price: types.CBills = 1_000_000;
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    const infantry = try addMercDrawListing(&gs, "SEC-PLT", price);
    const rng_before = gs.rng;

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(infantry).?.owner);
    try testing.expectEqual(cash, gs.merc_companies.get(merc_id).?.cbills);
    try testing.expectEqual(rng_before, gs.rng);

    // Meks + vehicles are below the line target, so a vehicle is wanted.
    const vehicle = try addMercDrawListing(&gs, "SCP-1N", price);
    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = merc_id }, gs.hull_instances.get(vehicle).?.owner);
    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(infantry).?.owner);
    try testing.expectEqual(cash - price, gs.merc_companies.get(merc_id).?.cbills);
}

test "runNpcBlackMarketDraw: a merc company whose band fills its line with meks only refuses a vehicle" {
    var gs = GameState.init(testing.allocator, .{ .seed = 57113 });
    defer gs.deinit();
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    const cash: types.CBills = 100_000_000;
    const band = merc_band.find("band_4").?;
    try testing.expect(!band.vehicles_fill_line);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = band.key, .cbills = cash, .faction_key = "LC", .home_planet_key = merc_test_base });
    try rivals.giveMercCompanyHullsForTest(&gs, merc_id, &.{});
    gs.clock.day_index = 30;
    // Under its line target, with its air reserve full.
    try addMercRosterHulls(&gs, merc_id, "LCT-1V", merc_band.lineTarget(band) - 1);
    try addMercRosterHulls(&gs, merc_id, "TR-7", @as(usize, tuning.generation.merc_company_air_reserve_lances) * force.lance_size);
    const vehicle = try addMercDrawListing(&gs, "SCP-1N", 1);
    const rng_before = gs.rng;

    try runNpcBlackMarketDraw(&gs);

    try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(vehicle).?.owner);
    try testing.expectEqual(cash, gs.merc_companies.get(merc_id).?.cbills);
    try testing.expectEqual(rng_before, gs.rng);
}

test "runNpcBlackMarketDraw: only the merc company whose base reaches the listing's world takes it" {
    // docs/p5d-conflict-world-design.md D21; rule 71: two companies of one
    // band with equal cash and need, one on the listing's world, one beyond
    // 60 ly of it; the far one is the earlier buyer.
    var gs = GameState.init(testing.allocator, .{ .seed = 57114 });
    defer gs.deinit();
    const far: types.MercCompanyId = @enumFromInt(1);
    const near: types.MercCompanyId = @enumFromInt(2);
    const cash: types.CBills = 10_000_000;
    try testing.expect(planet_mod.distanceLy(planet_mod.find("tharkad").?, planet_mod.find(merc_test_base).?) > tuning.generation.npc_market_reach_ly);
    try gs.merc_companies.put(gs.allocator(), far, .{ .id = far, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = "tharkad", .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, far, &.{});
    gs.clock.day_index = 30;
    const hid = try addMercDrawListing(&gs, "LCT-1V", 1);

    // Alone, the far company cannot reach it: no take and no market draw.
    const rng_before = gs.rng;
    try runNpcBlackMarketDraw(&gs);
    try testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(rng_before, gs.rng);

    // With a company on its world, that company takes it, on its base world.
    try gs.merc_companies.put(gs.allocator(), near, .{ .id = near, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = cash });
    try rivals.giveMercCompanyHullsForTest(&gs, near, &.{});
    try runNpcBlackMarketDraw(&gs);
    try testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = near }, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(cash, gs.merc_companies.get(far).?.cbills);
    try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), far)).len);
    try testing.expectEqual(@as(usize, 0), gs.merc_hull_arrivals.count());
}

/// The atomicity fixture's merc company funds and listing price.
const npc_draw_fixture_cash: types.CBills = 10_000_000;
const npc_draw_fixture_price: types.CBills = 1_000_000;

fn seedNpcDrawAtomicityFixture(gs: *GameState) !void {
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .home_planet_key = merc_test_base, .cbills = npc_draw_fixture_cash });
    try rivals.giveMercCompanyHullsForTest(gs, merc_id, &.{});
    gs.clock.day_index = 30;

    // The merc take stands on Solaris VII, within reach of its Galatea base
    // but off it, so the draw also records its arrival.
    const listings = [_]struct { planet_key: []const u8, id: types.HullInstanceId }{
        .{ .planet_key = "antallos", .id = @enumFromInt(1) },
        .{ .planet_key = "solaris7", .id = @enumFromInt(2) },
    };
    for (listings) |entry| {
        try gs.hull_instances.put(gs.allocator(), entry.id, .{
            .id = entry.id,
            .base_key = "LCT-1V",
            .owner = .market,
        });
        try gs.hull_ownership_history.append(gs.allocator(), .{
            .hull_instance_id = entry.id,
            .from_day = 0,
            .acquisition_type = .transfer,
            .prior_owner_key = "market",
        });
        try gs.market_listings.append(gs.allocator(), .{
            .id = @enumFromInt(gs.next_listing_id),
            .kind = .unit,
            .item_key = "LCT-1V",
            .rarity = .common,
            .price = npc_draw_fixture_price,
            .black_market = true,
            .planet_key = entry.planet_key,
            .hull_instance_id = entry.id,
        });
        gs.next_listing_id += 1;
    }
}

test "runNpcBlackMarketDraw: OOM preserves stateHash and creates no roster map entry or unit" {
    // Rule 69: the pirate buyer requires an absent roster entry and the merc
    // take a new unit placed in its company, exercising the staged faction map
    // insertion and the unit reservations under every allocation failure.
    // The merc take is priced and off its base world, so the hash also covers
    // the C-bill debit and the recorded arrival.
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var gs = GameState.init(outer.allocator(), .{ .seed = 57105 });
        try seedNpcDrawAtomicityFixture(&gs);
        const before = digest.stateHash(&gs);
        const counters_before = .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id };
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index });
        gs.arena.child_allocator = failing.allocator();

        if (runNpcBlackMarketDraw(&gs)) |_| {
            try testing.expect(digest.stateHash(&gs) != before);
            try testing.expect(gs.faction_rosters.contains("PER"));
            try testing.expectEqualSlices(types.HullInstanceId, &.{@enumFromInt(2)}, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), @enumFromInt(1)));
            try testing.expectEqual(npc_draw_fixture_cash - npc_draw_fixture_price, gs.merc_companies.get(@enumFromInt(1)).?.cbills);
            const arrive_day = gs.clock.day_index + @import("../econ/logistics.zig").deliveryDays(planet_mod.find("solaris7").?, planet_mod.find(merc_test_base).?);
            try testing.expectEqual(arrive_day, gs.merc_hull_arrivals.get(@enumFromInt(2)).?);
            gs.deinit();
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, digest.stateHash(&gs));
            try testing.expect(gs.faction_rosters.get("PER") == null);
            try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), @enumFromInt(1))).len);
            try testing.expectEqual(counters_before, .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id });
            try testing.expectEqual(@as(usize, 0), gs.merc_hull_arrivals.count());
            gs.deinit();
        }
    }
}

test "runPirateReplenishment: OOM preserves stateHash and creates no PER roster entry" {
    // Rule 69: the fractional monthly output is one hull here, so the staged
    // absent PER roster entry and every persistent reservation are exercised.
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var gs = GameState.init(outer.allocator(), .{ .seed = 57106 });
        gs.clock.day_index = 183;
        const before = digest.stateHash(&gs);
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index });
        gs.arena.child_allocator = failing.allocator();

        if (runPirateReplenishment(&gs)) |_| {
            try testing.expect(digest.stateHash(&gs) != before);
            try testing.expect(gs.faction_rosters.contains("PER"));
            gs.deinit();
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, digest.stateHash(&gs));
            try testing.expect(gs.faction_rosters.get("PER") == null);
            gs.deinit();
        }
    }
}

test "monthly black-market passes reclaim replaced roster staging" {
    var debug_alloc = std.heap.DebugAllocator(.{ .enable_memory_limit = true }){};
    defer std.testing.expect(debug_alloc.deinit() == .ok) catch @panic("leak");
    var gs = GameState.init(debug_alloc.allocator(), .{ .seed = 57107 });
    defer gs.deinit();
    try seedNpcDrawAtomicityFixture(&gs);
    try gs.market_listings.ensureUnusedCapacity(gs.allocator(), 2);

    var listings: [2]market.Listing = undefined;
    std.mem.copyForwards(market.Listing, &listings, gs.market_listings.items);

    try runNpcBlackMarketDraw(&gs);
    const bytes_after_first_pass = debug_alloc.total_requested_bytes;

    for (0..3) |_| {
        _ = gs.faction_rosters.orderedRemove("PER");
        while (for (gs.units.values()) |u| {
            if (!u.ownedByPlayer()) break u.id;
        } else null) |id| gs.removeUnit(id);
        for (gs.hull_instances.values()) |*inst| inst.owner = .market;
        _ = gs.hull_ownership_history.pop();
        _ = gs.hull_ownership_history.pop();
        for (gs.hull_ownership_history.items) |*entry| entry.to_day = 0;
        gs.market_listings.appendAssumeCapacity(listings[0]);
        gs.market_listings.appendAssumeCapacity(listings[1]);

        try runNpcBlackMarketDraw(&gs);
        try std.testing.expectEqual(bytes_after_first_pass, debug_alloc.total_requested_bytes);
    }
}
