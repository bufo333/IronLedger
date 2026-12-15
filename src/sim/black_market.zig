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
const contract_market = @import("contract_market.zig");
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
        if (hq.ownedByPlayer() and std.mem.eql(u8, hq.planet_key, listing.planet_key) and
            (result == .none or @intFromEnum(id) < @intFromEnum(result))) result = id;
    }
    return result;
}

/// Returns the active contract that gives the player local access to a
/// dispersed listing, or null when no deployed company is present there.
/// The listing must pass the black-market availability and world checks.
/// Another outfit's contract gives the player no access
/// (`GameState.contractOwnedByPlayer`).
pub fn playerDeploymentAt(gs: *const GameState, listing: market.Listing, current_day: u32) ?types.ContractId {
    if (!listing.black_market or listing.available_after > current_day) return null;
    _ = planet_mod.find(listing.planet_key) orelse return null;
    for (gs.contracts.values()) |*c| {
        if (c.status == .active and c.assigned_company != .none and gs.contractOwnedByPlayer(c) and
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
/// wrecks of a faction or `PER` pool (docs/p3f-faction-loop-design.md §3,
/// design §8 invariants; rule 20/76). A merc company that holds the field
/// keeps its destroyed units as wrecks (ARCHITECTURE.md §5 "Ownership"), so
/// its source is not representable here.
///
/// Called by the battle's conclusion, the player's engagement's or an NPC
/// contract's (ARCHITECTURE.md §7 "NPC engagements"), after
/// writeHullCombatRecords, only on a faction or `PER` pool and only on a
/// field the house holds. At that point each hull
/// in `wrecks` is pool-removed, `.active`, owned by faction `source_faction`,
/// and in no roster — the limbo state §3.1 describes. This function gives
/// every such hull exactly one terminal disposition:
///   - The first `min(len, enemy_recovery_capacity)` hulls re-home to the
///     faction's roster.
///   - The remainder transfer to `.market` and surface as dispersed
///     black-market listings on worlds other than the battle world.
///
/// Draw order (rule 6), on the stream the battle's caller selects (rule
/// 57; `.battle` for the player's engagement, `.rivals` for an NPC
/// contract's): recovery split is in pool order (no draw); for each
/// dispersed hull in order: (a) draw world index, then (b) draw delay.
///
/// Reserve every destination the rule can touch for up to `max_wrecks`
/// hulls. The faction's roster must already exist for a pool-path battle.
/// This changes no gameplay value and consumes no RNG.
pub fn prepareEnemyWreckDispersal(
    gs: *GameState,
    alloc: std.mem.Allocator,
    max_wrecks: usize,
    source_faction: []const u8,
) !void {
    if (max_wrecks == 0) return;

    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, max_wrecks);
    try gs.market_listings.ensureUnusedCapacity(alloc, max_wrecks);
    try gs.faction_rosters.getPtr(source_faction).?.ensureUnusedCapacity(alloc, max_wrecks);
}

/// Give each lost-field wreck exactly one terminal disposition. Callers must
/// first reserve destinations with `prepareEnemyWreckDispersal`; this commit
/// consumes draws on `stream` only for dispersed hulls and cannot allocate.
pub fn commitEnemyWreckDispersal(
    gs: *GameState,
    wrecks: []const types.HullInstanceId,
    source_faction: []const u8,
    battle_day: u32,
    battle_planet_key: []const u8,
    rng: *rng_mod.Rng,
    stream: rng_mod.Stream,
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

    const effective_cap: usize = if (worlds_len == 0) wrecks.len else recovered_n;
    const dispersed = wrecks[effective_cap..];
    const recovered = wrecks[0..effective_cap];

    var next_listing: u32 = gs.next_listing_id;

    // Recovery returns wrecks to their source faction's roster.
    for (recovered) |hid| {
        const inst = gs.hull_instances.getPtr(hid).?;
        inst.owner = .{ .faction = source_faction };
        inst.status = .active;
        for (gs.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == hid and h.isOpen()) h.close(battle_day);
        }
        gs.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = hid,
            .from_day = battle_day,
            .to_day = null,
            .acquisition_type = .transfer,
            .prior_owner_key = source_faction,
        });
        gs.faction_rosters.getPtr(source_faction).?.appendAssumeCapacity(hid);
    }

    // Dispersal: transfer to .market and build a black-market listing.
    for (dispersed) |hid| {
        // Draw: world index, then delay (documented draw order — rule 6).
        const widx = rng.random(stream).uintLessThan(usize, worlds_len);
        const delay = rng.random(stream).intRangeAtMost(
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
            .prior_owner_key = source_faction,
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
    source_faction: []const u8,
    battle_day: u32,
    battle_planet_key: []const u8,
    rng: *rng_mod.Rng,
    stream: rng_mod.Stream,
) !void {
    try prepareEnemyWreckDispersal(gs, alloc, wrecks.len, source_faction);
    commitEnemyWreckDispersal(gs, wrecks, source_faction, battle_day, battle_planet_key, rng, stream);
}

/// Single owner of the monthly pirate black-market draw (rule 20/76/77;
/// docs/p3f-faction-loop-design.md §4.1).
///
/// Called from tick.zig runMarkets on day == 1, after
/// faction_surplus.runMonthly (so the pirates see freshly minted listings).
/// The pirates (PER) take up to `npc_black_market_draws_per_month`
/// dispersed listings they can reach (`buyerEligible(.pirate)`: PER worlds
/// only), each chosen by a `.market` draw over the remaining eligible set
/// (`planPirateDraws`), into the PER roster; they pay nothing. Only unit
/// listings with a hull instance are taken, which excludes legacy
/// abstraction black-market offers and part listings (rule 1). A merc
/// company's black-market buy is one of its hull buys
/// (`rivals.mercCompanyHullPick`; docs/p5d-conflict-world-design.md R9-D3).
/// Asset-safety: no player funds, forces, or units are touched. gs.rng
/// committed only on success (rules 7/11-13).
pub fn runNpcBlackMarketDraw(gs: *GameState) !void {
    const day = gs.clock.day_index;
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    // Locate the PER faction key (fail-closed if absent).
    const per_row = faction_mod.find("PER") orelse return;
    const per_key = per_row.key; // static catalogue memory

    // ---- Prepare (fallible; no logical gs mutation) ----
    var rng_copy = gs.rng;
    const takes = try planPirateDraws(scratch, gs, day, &rng_copy);
    if (takes.len == 0) return;

    // Stage the faction roster map in one reclaimable owner, replaced only
    // after it is ready, so an OOM retains no staging data.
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
    const gop = try staged_faction_rosters.getOrPut(faction_alloc, per_key);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.ensureUnusedCapacity(faction_alloc, takes.len);

    // This is the final fallible operation. Map entries are staged above, so
    // preparation never mutates a campaign map.
    try gs.hull_ownership_history.ensureUnusedCapacity(gs.allocator(), takes.len);

    // ---- Commit (infallible: no allocation past this point) ----
    for (takes) |listing_idx| {
        const hid = gs.market_listings.items[listing_idx].hull_instance_id;
        const inst = gs.hull_instances.getPtr(hid).?;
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
    }

    // Remove consumed listings infallibly: sort by index descending so each
    // orderedRemove does not shift any remaining consumed index.
    std.mem.sort(usize, takes, {}, std.sort.desc(usize));
    for (takes) |listing_idx| {
        _ = gs.market_listings.orderedRemove(listing_idx);
    }

    gs.faction_rosters = staged_faction_rosters;
    gs.replaceFactionRosterLifecycleArena(faction_lifecycle);
    gs.rng = rng_copy;
}

/// Plan the pirates' monthly draws (docs/p3f-faction-loop-design.md §4.1):
/// the eligible set is the unit listings with a hull instance the pirates
/// can reach (`buyerEligible(.pirate)`), in board order. Each of up to
/// `npc_black_market_draws_per_month` draws takes one `.market` index over
/// the remaining set and swap-removes it; an empty set ends the turn
/// without a draw. Returns the taken listing indices in draw order, in
/// `scratch`.
fn planPirateDraws(scratch: std.mem.Allocator, gs: *const GameState, day: u32, rng: *rng_mod.Rng) ![]usize {
    var elig: std.ArrayListUnmanaged(usize) = .empty;
    for (gs.market_listings.items, 0..) |l, i| {
        if (!buyerEligible(gs, l, .pirate, day)) continue;
        if (l.kind != .unit) continue;
        if (l.hull_instance_id == .none) continue;
        try elig.append(scratch, i);
    }
    var takes: std.ArrayListUnmanaged(usize) = .empty;
    for (0..tuning.market.npc_black_market_draws_per_month) |_| {
        if (elig.items.len == 0) break;
        const pick = rng.random(.market).uintLessThan(usize, elig.items.len);
        try takes.append(scratch, elig.items[pick]);
        _ = elig.swapRemove(pick);
    }
    return takes.items;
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
    try disperseEnemyWrecks(&gs, gs.allocator(), buf[0..n], faction_key, battle_day, battle_planet, &rng, .battle);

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
    try disperseEnemyWrecks(&gs, gs.allocator(), wrecks, faction_key, battle_day, battle_planet, &rng, .battle);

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
        if (disperseEnemyWrecks(&gs, gs.allocator(), wrecks, faction_key, battle_day, battle_planet, &rng, .battle)) |_| {
            // Success: state must have changed.
            try testing.expect(digest.stateHash(&gs) != before);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, digest.stateHash(&gs));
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
    // world → true; unrelated world → false; transit contract (non-active) → false;
    // another outfit's active contract → false.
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
    // The same active contract on a merc company's force is that outfit's
    // (`GameState.contractOwnedByPlayer`): no player reach.
    const npc_force = try gs.createForce("Raiders", .company, .none);
    gs.force(npc_force).?.outfit = .{ .merc_company = @enumFromInt(1) };
    gs.contracts.getPtr(contract_id).?.assigned_company = npc_force;
    try std.testing.expect(!buyerEligible(&gs, mkL("solaris7"), .player, current_day));
}

test "runNpcBlackMarketDraw: pirates consume only PER-world listings and a merc company none; asset-safety" {
    // Rule 67: consumer-agreement test. Seed 2 PER-world listings (antallos)
    // and 2 non-PER listings (galatea, a merc company's base world). Only the
    // pirates draw here, and only PER-world listings; a merc company's
    // black-market buy is its lifecycle buy (docs/p5d-conflict-world-design.md
    // R9-D3). Asset-safety: player funds unchanged (P3f.3 §7).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57103 });
    defer gs.deinit();

    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC" });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, merc_id, merc_test_base, 10_000_000);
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
    const merc_funds_before = try rivals.mercCompanyFunds(&gs, merc_id);

    try runNpcBlackMarketDraw(&gs);

    try std.testing.expectEqual(funds_before, gs.funds);
    // Both PER-world hulls went to the pirates; both Galatea listings stand.
    const per_roster = gs.faction_rosters.get("PER").?;
    try std.testing.expectEqual(@as(usize, 2), per_roster.items.len);
    for (per_roster.items) |hid| try std.testing.expect(hid == hull_ids[0] or hid == hull_ids[1]);
    try std.testing.expectEqual(@as(usize, 2), gs.market_listings.items.len);
    for (gs.market_listings.items) |l| try std.testing.expectEqualStrings("galatea", l.planet_key);
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)).len);
    try std.testing.expectEqual(merc_funds_before, try rivals.mercCompanyFunds(&gs, merc_id));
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
        .prior_owner_key = "DC",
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

/// Advance `gs`'s `.rivals` stream until the fence's next 2d6 roll on it is
/// a fraud (`fraud`) or a clean take, so a merc company's next dispersed buy
/// has that outcome.
fn steerMercFenceRoll(gs: *GameState, fraud: bool) void {
    while (true) {
        var probe = gs.rng;
        if ((probe.roll2d6(.rivals) <= tuning.market.black_market_fraud_target) == fraud) return;
        _ = gs.rng.random(.rivals).int(u32);
    }
}

/// A band_3 merc company based on Galatea holding `cash`, with its skeleton
/// and no hull.
fn putMercBuyer(gs: *GameState, cash: types.CBills) !types.MercCompanyId {
    const merc_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), merc_id, .{ .id = merc_id, .band_key = merc_test_band, .faction_key = "LC", .unit_name = "Fence Co" });
    _ = try rivals.giveMercCompanyBaseForTest(gs, merc_id, merc_test_base, cash);
    try rivals.giveMercCompanyHullsForTest(gs, merc_id, &.{});
    gs.next_merc_company_id = 2;
    gs.clock.day_index = 30;
    return merc_id;
}

test "a merc company's clean black-market take is the player's dispersed buy: listing price off its base, the hull its own in its first lance, quietly" {
    // docs/p5d-conflict-world-design.md R9-D2, R9-D3, R9-D4.
    const merc_lifecycle = @import("merc_lifecycle.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 57108 });
    defer gs.deinit();
    gs.difficulty = .veteran;
    try testing.expect(gs.diff().purchase_bp != 10_000);
    const cash: types.CBills = 3_000_000;
    const price: types.CBills = 1_000_000;
    const merc_id = try putMercBuyer(&gs, cash);
    const hid = try addMercDrawListing(&gs, "LCT-1V", price);
    steerMercFenceRoll(&gs, false);
    const ledger_before = gs.ledger.transactions.items.len;
    const log_before = gs.event_log.items.len;
    const standings_before = .{ gs.faction_standing.count(), gs.standing("LC"), gs.standing("PER") };
    const market_before = gs.rng;

    try merc_lifecycle.buyHullsForCompany(&gs, merc_id);

    try testing.expectEqualSlices(types.HullInstanceId, &.{hid}, try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id));
    try testing.expectEqual(cash - price, try rivals.mercCompanyFunds(&gs, merc_id));
    try testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = merc_id }, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    var u: ?*unit_mod.Unit = null;
    for (gs.units.values()) |*candidate| if (candidate.hull_instance_id == hid) {
        u = candidate;
    };
    try testing.expectEqual(unit_mod.UnitStatus.ready, u.?.status);
    const first_lance = gs.force(rivals.mercCompanyForce(&gs, merc_id).?).?.children.items[0];
    try testing.expectEqual(first_lance, u.?.force);
    // Quiet: no ledger row, no line, no standing; the fence rolled on
    // `.rivals`, the pick alone on `.market`.
    try testing.expectEqual(ledger_before, gs.ledger.transactions.items.len);
    try testing.expectEqual(log_before, gs.event_log.items.len);
    try testing.expectEqual(standings_before, .{ gs.faction_standing.count(), gs.standing("LC"), gs.standing("PER") });
    var one_pick = market_before;
    _ = one_pick.random(.market).uintLessThan(usize, 1);
    try testing.expectEqual(one_pick.encode(.market), gs.rng.encode(.market));
}

test "a merc company's defrauded black-market buy loses the price and the listing, returns the hull to its faction, makes no unit and moves no standing" {
    // docs/p5d-conflict-world-design.md R9-D3: the player's fence, rolled on
    // `.rivals`. The fraud takes the only listing, so the company stops.
    const merc_lifecycle = @import("merc_lifecycle.zig");
    var gs = GameState.init(testing.allocator, .{ .seed = 57109 });
    defer gs.deinit();
    const cash: types.CBills = 3_000_000;
    const price: types.CBills = 1_000_000;
    const merc_id = try putMercBuyer(&gs, cash);
    const hid = try addMercDrawListing(&gs, "LCT-1V", price);
    // The hull's origin faction holds its roster, as every seeded faction does.
    try gs.faction_rosters.put(gs.allocator(), "DC", .empty);
    steerMercFenceRoll(&gs, true);
    const units_before = gs.units.count();
    const log_before = gs.event_log.items.len;
    const standings_before = .{ gs.faction_standing.count(), gs.standing("LC"), gs.standing("PER") };

    try merc_lifecycle.buyHullsForCompany(&gs, merc_id);

    try testing.expectEqual(cash - price, try rivals.mercCompanyFunds(&gs, merc_id));
    try testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    try testing.expectEqual(units_before, gs.units.count());
    try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), merc_id)).len);
    try testing.expectEqual(hull_instance_mod.OwnerType.faction, std.meta.activeTag(gs.hull_instances.get(hid).?.owner));
    try testing.expectEqualStrings("DC", gs.hull_instances.get(hid).?.owner.faction);
    try testing.expectEqualSlices(types.HullInstanceId, &.{hid}, gs.faction_rosters.get("DC").?.items);
    try testing.expectEqual(log_before, gs.event_log.items.len);
    try testing.expectEqual(standings_before, .{ gs.faction_standing.count(), gs.standing("LC"), gs.standing("PER") });
}

test "a merc company buys a dispersed listing only on its own base world, never one within 60 ly of it or on a PER world" {
    // docs/p5d-conflict-world-design.md R6b-D3; rule 71: two companies on
    // unequal bases, a band_4 one on another LC world within 60 ly of
    // Galatea (decision D21's ring) and a band_1_2 one on Galatea, with
    // equal cash and need, and a listing on Galatea.
    const merc_lifecycle = @import("merc_lifecycle.zig");
    const ring_ly: u32 = 60;
    var gs = GameState.init(testing.allocator, .{ .seed = 57114 });
    defer gs.deinit();
    const elsewhere: types.MercCompanyId = @enumFromInt(1);
    const on_world: types.MercCompanyId = @enumFromInt(2);
    const cash: types.CBills = 10_000_000;
    const galatea = planet_mod.find(merc_test_base).?;
    const near_world = for (planet_mod.catalog) |*p| {
        if (p != galatea and std.mem.eql(u8, p.faction, "LC") and planet_mod.distanceLy(galatea, p) <= ring_ly) break p;
    } else return error.TestUnexpectedResult;
    try gs.merc_companies.put(gs.allocator(), elsewhere, .{ .id = elsewhere, .band_key = "band_4", .faction_key = "LC", .unit_name = "Elsewhere Co" });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, elsewhere, near_world.key, cash);
    try rivals.giveMercCompanyHullsForTest(&gs, elsewhere, &.{});
    try gs.merc_companies.put(gs.allocator(), on_world, .{ .id = on_world, .band_key = "band_1_2", .faction_key = "LC", .unit_name = "On World Co" });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, on_world, merc_test_base, cash);
    try rivals.giveMercCompanyHullsForTest(&gs, on_world, &.{});
    gs.next_merc_company_id = 3;
    gs.clock.day_index = 30;
    const hid = try addMercDrawListing(&gs, "LCT-1V", 1);

    // The company based elsewhere never sees it: no buy and no draw.
    try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, elsewhere, 30)).len);
    const before = digest.stateHash(&gs);
    try merc_lifecycle.buyHullsForCompany(&gs, elsewhere);
    try testing.expectEqual(before, digest.stateHash(&gs));

    // The company based on its world buys it, a clean take.
    steerMercFenceRoll(&gs, false);
    try merc_lifecycle.buyHullsForCompany(&gs, on_world);
    try testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = on_world }, gs.hull_instances.get(hid).?.owner);
    try testing.expectEqual(cash, try rivals.mercCompanyFunds(&gs, elsewhere));

    // A dispersed listing on a PER world is never a merc company's, even
    // one based there.
    const per_world = for (planet_mod.catalog) |*p| {
        if (std.mem.eql(u8, p.faction, "PER")) break p;
    } else return error.TestUnexpectedResult;
    (try rivals.mercCompanyBase(&gs, on_world)).planet_key = per_world.key;
    _ = try addMercDrawListing(&gs, "LCT-1V", 1);
    gs.market_listings.items[gs.market_listings.items.len - 1].planet_key = per_world.key;
    try testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, on_world, 30)).len);
}

/// The pirates' atomicity fixture: one PER-world dispersed listing the
/// pirates take, and one on Galatea no draw takes.
fn seedNpcDrawAtomicityFixture(gs: *GameState) !void {
    gs.clock.day_index = 30;
    const listings = [_]struct { planet_key: []const u8, id: types.HullInstanceId }{
        .{ .planet_key = "antallos", .id = @enumFromInt(1) },
        .{ .planet_key = merc_test_base, .id = @enumFromInt(2) },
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
            .price = 1_000_000,
            .black_market = true,
            .planet_key = entry.planet_key,
            .hull_instance_id = entry.id,
        });
        gs.next_listing_id += 1;
    }
}

test "runNpcBlackMarketDraw: OOM preserves stateHash and creates no roster map entry" {
    // Rule 69: the pirate buyer requires an absent roster entry, exercising
    // the staged faction map insertion under every allocation failure.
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
            try testing.expectEqualSlices(types.HullInstanceId, &.{@enumFromInt(1)}, gs.faction_rosters.get("PER").?.items);
            try testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
            gs.deinit();
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, digest.stateHash(&gs));
            try testing.expect(gs.faction_rosters.get("PER") == null);
            try testing.expectEqual(counters_before, .{ gs.next_unit_id, gs.next_force_id, gs.next_listing_id, gs.next_hull_instance_id });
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
    try gs.market_listings.ensureUnusedCapacity(gs.allocator(), 1);

    // The pirates take the first listing; the second stands.
    const pirate_listing = gs.market_listings.items[0];

    try runNpcBlackMarketDraw(&gs);
    const bytes_after_first_pass = debug_alloc.total_requested_bytes;

    for (0..3) |_| {
        _ = gs.faction_rosters.orderedRemove("PER");
        for (gs.hull_instances.values()) |*inst| inst.owner = .market;
        _ = gs.hull_ownership_history.pop();
        for (gs.hull_ownership_history.items) |*entry| entry.to_day = null;
        gs.market_listings.insertAssumeCapacity(0, pirate_listing);

        try runNpcBlackMarketDraw(&gs);
        try std.testing.expectEqual(bytes_after_first_pass, debug_alloc.total_requested_bytes);
    }
}
