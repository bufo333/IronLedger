//! Campaign-start hull-pool seeding: faction pools (P3e.4) and world merc
//! company pools (P3e.5a), docs/p3c-economy-design.md §2/§3/§4/§8.D.
//! Single owner of "a manufactured hull enters a faction or merc-company pool"
//! (rule 20/3): owner tag, hull_instances entry, hull_ownership_history
//! interval, and roster membership or the merc company's unit are written
//! together in one infallible commit per function.
//! No MekHQ counterpart: campaign-start roster seeding is specific to this
//! implementation (docs/mekhq-map.md).

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const faction = @import("../domain/faction.zig");
const chassis_mod = @import("../domain/chassis.zig");
const hull_mod = @import("../domain/hull_instance.zig");
const rival_mod = @import("../domain/rival.zig");
const merc_company_mod = @import("../domain/merc_company.zig");
const merc_band = @import("../domain/merc_band.zig");
const roster_gen = @import("../gen/roster_gen.zig");
const logo = @import("../domain/logo.zig");
const merc_lifecycle = @import("merc_lifecycle.zig");
const merc_identity = @import("merc_identity.zig");
const npc_base = @import("npc_base.zig");
const toe = @import("toe.zig");
const rivals = @import("rivals.zig");
const hq_mod = @import("../domain/hq.zig");
const GameState = @import("state.zig").GameState;

/// Maximum entries in faction.table; used for fixed stack arrays.
const max_factions = 32;

/// Upper bound for merc-company stack arrays; `merc_band.seedTotal()` must not
/// exceed this (the comptime sanity check below enforces it).
const max_merc_companies: usize = 256;
comptime {
    if (merc_band.seedTotal() > max_merc_companies)
        @compileError("data/tables/merc_bands.zon: seed_companies sum exceeds max_merc_companies; raise the constant");
}

/// Seed every manufacturing faction's hull pool at campaign creation.
/// Failure-atomic (rules 7, 11–13):
///   Prepare  — count needed capacity; no gs.* mutation.
///   Reserve  — ensureUnusedCapacity on all three collections, pre-build
///              per-faction roster ID lists, and construct every HullInstance
///              value (including its loadout) into a flat arena slice; all
///              fallible; on any error gs.* entries are unchanged.
///   Commit   — insert pre-built records into gs.* (infallible); gs.rng and
///              gs.next_hull_instance_id updated last.
///
/// Factions with replenishment_hulls_per_year == 0 are skipped (rule 4,
/// docs/p3c-economy-design.md §4 "empty manufacturing = no roster").
pub fn seedFactionRosters(gs: *GameState) !void {
    const alloc = gs.allocator();
    const tg = tuning.generation;

    // ---- Prepare ----
    // Count capacity needed; no gs.* mutation.
    var total_hulls: u32 = 0;
    var num_seeded: usize = 0;
    // Indices into faction.table for manufacturing factions, stack-local.
    var seeded_idx: [max_factions]usize = undefined;
    var seeded_counts: [max_factions]u32 = undefined;
    for (faction.table, 0..) |*f, i| {
        if (f.replenishment_hulls_per_year == 0) continue;
        const count: u32 = @as(u32, f.replenishment_hulls_per_year) *
            @as(u32, tg.faction_roster_seed_years);
        seeded_idx[num_seeded] = i;
        seeded_counts[num_seeded] = count;
        num_seeded += 1;
        total_hulls += count;
    }
    if (num_seeded == 0) return; // nothing to do

    // ---- Reserve ----
    // All fallible touches happen here, before any gs.* entry is written.
    // A failure here leaves gs.hull_instances, gs.hull_ownership_history,
    // gs.faction_rosters, gs.rng, and gs.next_hull_instance_id unchanged.
    try gs.hull_instances.ensureUnusedCapacity(alloc, total_hulls);
    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, total_hulls);
    try gs.faction_rosters.ensureUnusedCapacity(alloc, num_seeded);

    // Pre-build per-faction roster ID lists; capacity reserved above.
    // On failure, partially-reserved lists are orphaned arena memory —
    // harmless (arena lifetime = campaign lifetime).
    var roster_lists: [max_factions]std.ArrayListUnmanaged(types.HullInstanceId) =
        .{std.ArrayListUnmanaged(types.HullInstanceId).empty} ** max_factions;
    for (0..num_seeded) |ri| {
        try roster_lists[ri].ensureTotalCapacity(alloc, seeded_counts[ri]);
    }

    // Draw from a rng copy so gs.rng is only updated on success.
    var rng_copy = gs.rng;
    var next_id = gs.next_hull_instance_id;
    const year = gs.clock.date.year;

    // Pre-build every HullInstance value — including its loadout — before
    // touching gs.*.  Loadout append is fallible; placing it here (Reserve)
    // ensures a failure leaves gs.* untouched (rules 7, 11–13, 1).
    const built_hulls = try alloc.alloc(hull_mod.HullInstance, total_hulls);
    var hull_idx: usize = 0;
    for (0..num_seeded) |ri| {
        const f = &faction.table[seeded_idx[ri]];
        const count = seeded_counts[ri];
        for (0..count) |_| {
            const hid: types.HullInstanceId = @enumFromInt(next_id);
            next_id += 1;

            const ch = roster_gen.rollFactionPoolOne(&rng_copy, .rosters, f.key, year);
            var inst: hull_mod.HullInstance = .{
                .id = hid,
                .base_key = ch.key, // static catalogue memory
                .status = .active,
                .intro_year = ch.intro_year,
                .pre_campaign = true,
                .owner = .{ .faction = f.key }, // static catalogue key
            };
            // Copy design loadout (docs/p3c-economy-design.md §2).
            // f.key is static catalogue memory — no dupe needed.
            for (ch.loadout) |slot| {
                try inst.loadout.append(alloc, .{ .part_key = slot.part });
            }
            roster_lists[ri].appendAssumeCapacity(hid);
            built_hulls[hull_idx] = inst;
            hull_idx += 1;
        }
    }

    // ---- Commit ----
    // All operations here are infallible; gs.* is only mutated in this phase.
    hull_idx = 0;
    for (0..num_seeded) |ri| {
        const f = &faction.table[seeded_idx[ri]];
        for (roster_lists[ri].items) |hid| {
            gs.hull_instances.putAssumeCapacity(hid, built_hulls[hull_idx]);
            hull_idx += 1;

            // Open one .initial ownership interval (rule 1 — owner without
            // interval is partial truth).
            gs.hull_ownership_history.appendAssumeCapacity(.{
                .hull_instance_id = hid,
                .from_day = 0,
                .to_day = null,
                .acquisition_type = .initial,
                .prior_owner_key = f.key, // static catalogue memory
            });
        }

        // Insert the roster list under the faction's stable key.
        gs.faction_rosters.putAssumeCapacity(f.key, roster_lists[ri]);
    }

    // Update counters last (infallible).
    gs.next_hull_instance_id = next_id;
    gs.rng = rng_copy;
}

/// Seed world merc companies and their hull pools at campaign creation (P3e.5a,
/// docs/p3c-economy-design.md §8.D).
/// Failure-atomic (rules 7, 11–13):
///   Prepare  — count needed capacity; draw identities and hull pools from
///              rng_copy; allocate unit_names and pre-build every HullInstance
///              (including loadout) into a flat arena slice; pre-build roster
///              ID lists. No gs.* mutation.
///   Reserve  — ensureUnusedCapacity on all four affected collections, then
///              prepare the founding log lines; all fallible; on any error
///              gs.* entries are unchanged.
///   Commit   — insert pre-built records and the log lines into gs.*
///              (infallible); gs.rng, gs.next_merc_company_id, and
///              gs.next_hull_instance_id updated last.
///
/// Seeds `merc_band.seedTotal()` companies in the band table's fixed mix
/// (docs/p5d-conflict-world-design.md §L8, D23–D25): each company's band is
/// drawn without replacement from the multiset of every row's
/// `seed_companies` slots, and the company is founded with that band's
/// `capital_cbills` and `merc_band.lineTarget` active mek hulls.
///
/// Draw order: per-company, archetype (.rivals), hiring faction (.rivals),
/// identity (.rivals), logo (.rivals), band (.rivals), then pool hulls
/// (.rosters stream). Within a company, identity/logo/band draws precede all
/// pool draws, so the stream-consumption order is fixed for any given seed:
/// company 0 identity, company 0 logo, company 0 band, company 0 pool hull
/// 0..N-1, company 1 identity, … After every company, a second pass draws
/// each company's base world in company-id order (`npc_base.drawBase`,
/// .rivals; docs/p5d-conflict-world-design.md §L1), so identities, bands and
/// pools do not depend on it. Each company's base HQ stands there
/// (`rivals.prepareMercCompanyBaseHq`, R6b-D1), under the next HQ ids in
/// company-id order, holding its band's `capital_cbills` (R6b-D4). Every
/// seeded company's `ready_day` is 0. The eligible
/// logo pool is the sorted catalog minus gs.player_logo_key (if any).
/// Each unit_name is `merc_identity.unitName` over the names seeded before it,
/// so seeded names are distinct (ignoring ASCII case) without an extra draw.
/// This order is documented here so any change to it requires a deliberate
/// re-pin of the golden digest (and the stream-isolation test will catch it).
///
/// Every seeded company gets its skeleton (`toe.npcCompanySkeleton`) and one
/// pristine `.ready` unit of its outfit per pool hull, placed in pool order
/// by `toe.placementDestination`; they draw no RNG. Then every company
/// hires its crews, techs and medical staff and seats its units, then every
/// company staffs its base HQ's desks (`merc_lifecycle.prepareCrews`;
/// docs/p5d-conflict-world-design.md R5b, R6b-D2): on .rivals after the
/// bases pass, in company-id order, each company's manning rows and desks
/// in table order. Each company's founding
/// line is logged in company-id order (`merc_lifecycle.foundingLine`).
pub fn seedMercCompanies(gs: *GameState) !void {
    const alloc = gs.allocator();
    const count = merc_band.seedTotal();
    if (count == 0) return;

    // ---- Prepare ----
    // Collect hiring factions (static catalog, stack-local).
    var hiring_faction_idx: [max_factions]usize = undefined;
    var num_hiring: usize = 0;
    for (faction.table, 0..) |*f, i| {
        if (f.hires) {
            hiring_faction_idx[num_hiring] = i;
            num_hiring += 1;
        }
    }
    if (num_hiring == 0) return;

    // One slot per seeded company, `seed_companies` slots per band; the hull
    // total is fixed by the mix whatever order the draw assigns it in.
    var band_slots: [max_merc_companies]*const merc_band.Band = undefined;
    var slots_len: usize = 0;
    var total_hulls: usize = 0;
    for (merc_band.table.bands) |*band| {
        for (0..band.seed_companies) |_| {
            band_slots[slots_len] = band;
            slots_len += 1;
        }
        total_hulls += @as(usize, band.seed_companies) * merc_band.lineTarget(band);
    }

    // Pools, holdings and founding lines are this operation's scratch.
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    // Draw from a rng copy so gs.rng is only updated on success.
    var rng_copy = gs.rng;
    var next_mid = gs.next_merc_company_id;
    var next_hid = gs.next_hull_instance_id;
    const year = gs.clock.date.year;

    // Build eligible logo pool: sorted catalog minus the player's reserved key.
    var pool: [logo.all_keys.len][]const u8 = undefined;
    var pool_len: usize = 0;
    for (logo.all_keys) |k| {
        if (gs.player_logo_key.len > 0 and std.mem.eql(u8, k, gs.player_logo_key)) continue;
        pool[pool_len] = k; // static catalog memory
        pool_len += 1;
    }

    // Pre-build per-company data into stack-local arrays.
    // Draw order: per-company, identity (on .rivals) then pool (on .rosters).
    var built_companies: [max_merc_companies]merc_company_mod.MercCompany = undefined;
    var seeded_names: [max_merc_companies][]const u8 = undefined;
    var roster_lists: [max_merc_companies]std.ArrayListUnmanaged(types.HullInstanceId) =
        .{std.ArrayListUnmanaged(types.HullInstanceId).empty} ** max_merc_companies;
    const built_hulls = try alloc.alloc(hull_mod.HullInstance, total_hulls);
    var hull_idx: usize = 0;

    for (0..count) |ci| {
        const mid: types.MercCompanyId = @enumFromInt(next_mid);
        next_mid += 1;

        // Choose archetype deterministically on .rivals stream.
        const archetype_idx = rng_copy.random(.rivals).uintLessThan(usize, rival_mod.table.archetypes.len);
        const archetype = &rival_mod.table.archetypes[archetype_idx];

        // Choose hiring faction deterministically on .rivals stream.
        const fi = hiring_faction_idx[rng_copy.random(.rivals).uintLessThan(usize, num_hiring)];
        const f = &faction.table[fi];

        // Draw identity (pure, no allocation, on .rivals stream).
        const identity = roster_gen.rollMercCompanyIdentity(&rng_copy, .rivals, archetype, f.key);

        // Draw logo without replacement from the eligible pool (on .rivals stream).
        const logo_j = rng_copy.random(.rivals).uintLessThan(usize, pool_len);
        const chosen_logo = pool[logo_j];
        pool[logo_j] = pool[pool_len - 1];
        pool_len -= 1;

        // Draw the band without replacement from the remaining slots (on .rivals stream).
        const band_j = rng_copy.random(.rivals).uintLessThan(usize, slots_len);
        const band = band_slots[band_j];
        band_slots[band_j] = band_slots[slots_len - 1];
        slots_len -= 1;

        // Allocate unit_name (fallible, arena lifetime = campaign lifetime),
        // distinct from every name seeded before it (merc_identity.unitName).
        const unit_name = try merc_identity.unitName(alloc, seeded_names[0..ci], identity.last, archetype.unit_noun);
        seeded_names[ci] = unit_name;

        built_companies[ci] = .{
            .id = mid,
            .archetype_key = archetype.key, // static catalog memory
            .commander_first = identity.first, // static names table memory
            .commander_last = identity.last, // static names table memory
            .unit_name = unit_name,
            .faction_key = f.key, // static catalog memory
            .side = identity.side,
            .doctrine = identity.doctrine,
            .founded_day = 0,
            .dissolved_day = 0,
            .logo_key = chosen_logo,
            .band_key = band.key, // static table memory
        };

        // Roll this company's hull pool on .rosters stream.
        const hulls_each = merc_band.lineTarget(band);
        try roster_lists[ci].ensureTotalCapacity(scratch, hulls_each);
        for (0..hulls_each) |_| {
            const hid: types.HullInstanceId = @enumFromInt(next_hid);
            next_hid += 1;

            const ch = roster_gen.rollFactionPoolOne(&rng_copy, .rosters, f.key, year);
            var inst: hull_mod.HullInstance = .{
                .id = hid,
                .base_key = ch.key, // static catalog memory
                .status = .active,
                .intro_year = ch.intro_year,
                .pre_campaign = true,
                .owner = .{ .merc_company = mid },
            };
            // Copy design loadout (docs/p3c-economy-design.md §2).
            for (ch.loadout) |slot| {
                try inst.loadout.append(alloc, .{ .part_key = slot.part });
            }
            roster_lists[ci].appendAssumeCapacity(hid);
            built_hulls[hull_idx] = inst;
            hull_idx += 1;
        }
    }

    // Bases (.rivals), in company-id order, after every company's identity,
    // logo, band and pool draws (docs/p5d-conflict-world-design.md §L1):
    // each company's base HQ on the world drawn, under the next HQ ids.
    try gs.checkNextHqId();
    if (gs.next_hq_id > std.math.maxInt(u32) - count) return error.HqIdExhausted;
    var base_hqs: [max_merc_companies]hq_mod.Hq = undefined;
    for (built_companies[0..count], base_hqs[0..count], 0..) |mc, *hq, ci| {
        const base = npc_base.drawBase(&rng_copy, mc.faction_key) orelse return error.CorruptSave;
        const band = merc_band.find(mc.band_key).?;
        hq.* = try rivals.prepareMercCompanyBaseHq(alloc, mc.id, band, base, band.capital_cbills);
        hq.id = @enumFromInt(gs.next_hq_id + @as(u32, @intCast(ci)));
    }

    // ---- Reserve ----
    // All gs.* capacity reservations happen here, before any gs.* count changes.
    // A failure here leaves gs.merc_companies, gs.units, gs.forces,
    // gs.hull_instances, gs.hull_ownership_history, gs.event_log, gs.rng and
    // every id counter unchanged.
    try gs.merc_companies.ensureUnusedCapacity(alloc, count);
    try gs.hqs.ensureUnusedCapacity(alloc, count);
    try gs.hull_instances.ensureUnusedCapacity(alloc, total_hulls);
    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, total_hulls);
    const holdings = try prepareNpcHoldings(gs, scratch, built_companies[0..count], roster_lists[0..count], built_hulls);
    // Crews, then desks (.rivals), after every other draw
    // (`merc_lifecycle.prepareCrews`): company-id order, then each company's
    // manning rows and desks in table order.
    var company_ids: [max_merc_companies]types.MercCompanyId = undefined;
    for (built_companies[0..count], company_ids[0..count]) |company, *id| id.* = company.id;
    // The HQs the commit leaves, for the desks the crew pass staffs.
    var seeded_hqs = try gs.hqs.clone(scratch);
    try seeded_hqs.ensureUnusedCapacity(scratch, count);
    for (base_hqs[0..count]) |hq| seeded_hqs.putAssumeCapacity(hq.id, hq);
    const crews = try merc_lifecycle.prepareCrews(gs, scratch, alloc, .{
        .units = &gs.units,
        .forces = &gs.forces,
        .new_forces = holdings.forces.forces,
        .new_units = holdings.units.units,
        .unit_companies = holdings.company_forces,
        .hqs = &seeded_hqs,
    }, &rng_copy, company_ids[0..count], &.{});
    try gs.people.ensureUnusedCapacity(alloc, crews.hires.len);
    var founding_lines: [max_merc_companies][]const u8 = undefined;
    for (built_companies[0..count], founding_lines[0..count]) |company, *line| {
        line.* = try merc_lifecycle.foundingLine(scratch, company);
    }
    const log = try gs.prepareLogBatch(.market, .{}, founding_lines[0..count]);

    // ---- Commit ----
    // All operations here are infallible; gs.* is only mutated in this phase.
    hull_idx = 0;
    for (0..count) |ci| {
        const mc = &built_companies[ci];
        gs.merc_companies.putAssumeCapacity(mc.id, mc.*);

        for (roster_lists[ci].items) |hid| {
            gs.hull_instances.putAssumeCapacity(hid, built_hulls[hull_idx]);
            hull_idx += 1;

            // Open one .initial ownership interval per hull (rule 1).
            gs.hull_ownership_history.appendAssumeCapacity(.{
                .hull_instance_id = hid,
                .from_day = 0,
                .to_day = null,
                .acquisition_type = .initial,
                .prior_owner_key = mc.faction_key, // static catalog memory
            });
        }
    }

    commitNpcHoldings(gs, holdings);
    for (base_hqs[0..count]) |hq| gs.hqs.putAssumeCapacity(hq.id, hq);
    gs.next_hq_id += @intCast(count);
    merc_lifecycle.commitCrews(gs, crews);
    gs.commitLogBatch(log);

    // Update counters last (infallible).
    gs.next_merc_company_id = next_mid;
    gs.next_hull_instance_id = next_hid;
    gs.rng = rng_copy;
}

/// Seeded companies' units and forces, prepared: one skeleton per company
/// (`toe.npcCompanySkeleton`) and one pristine `.ready` unit per pool hull,
/// in company order and pool order.
const NpcHoldings = struct {
    forces: GameState.PreparedForceBatch,
    units: GameState.PreparedUnitBatch,
    /// Each unit's company force, by batch index.
    company_forces: []const types.ForceId,
};

/// Prepare every seeded company's skeleton and its units, its hulls'
/// chassis in pool order, with room for all of them in its forces. Lists
/// live in `scratch`; nothing in the campaign changes.
fn prepareNpcHoldings(gs: *GameState, scratch: std.mem.Allocator, companies: []const merc_company_mod.MercCompany, pools: []const std.ArrayListUnmanaged(types.HullInstanceId), hulls: []const hull_mod.HullInstance) !NpcHoldings {
    const specs = try scratch.alloc(GameState.ForceSpec, companies.len * toe.max_npc_skeleton_forces);
    const keys = try scratch.alloc([]const u8, hulls.len);
    const company_forces = try scratch.alloc(types.ForceId, hulls.len);
    var spec_len: usize = 0;
    var hull_idx: usize = 0;
    for (companies, pools) |company, pool| {
        const band = merc_band.find(company.band_key).?;
        const company_force: types.ForceId = @enumFromInt(gs.next_force_id + @as(u32, @intCast(spec_len)));
        spec_len += toe.npcCompanySkeleton(specs, spec_len, company.id, company.unit_name, band).len;
        for (pool.items) |_| {
            keys[hull_idx] = hulls[hull_idx].base_key;
            company_forces[hull_idx] = company_force;
            hull_idx += 1;
        }
    }
    const forces = try gs.prepareForceBatch(scratch, specs[0..spec_len]);
    for (forces.forces) |*f| {
        var seats: usize = 0;
        for (company_forces) |co| seats += @intFromBool(co == f.id or co == f.parent);
        try f.units.ensureTotalCapacityPrecise(gs.allocator(), seats);
    }
    const units = try gs.prepareUnitBatch(scratch, keys);
    hull_idx = 0;
    for (companies, pools) |company, pool| {
        for (pool.items) |hid| {
            const u = &units.units[hull_idx];
            u.outfit = .{ .merc_company = company.id };
            u.hull_instance_id = hid;
            hull_idx += 1;
        }
    }
    return .{ .forces = forces, .units = units, .company_forces = company_forces };
}

/// Insert prepared holdings and place each unit in its company
/// (`toe.commitPlacementInCompany`). Cannot fail.
fn commitNpcHoldings(gs: *GameState, holdings: NpcHoldings) void {
    gs.commitForceBatch(holdings.forces);
    gs.commitUnitBatch(holdings.units);
    for (holdings.units.units, holdings.company_forces) |u, company_force| toe.commitPlacementInCompany(gs, u.id, company_force);
}

// ---- Tests ----

const digest = @import("digest.zig");
const planet_mod = @import("../domain/planet.zig");

test "seedFactionRosters: each manufacturing faction gets the expected roster size" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7001 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    try seedFactionRosters(&gs);

    const tg = tuning.generation;
    for (faction.table) |*f| {
        if (f.replenishment_hulls_per_year == 0) {
            try std.testing.expect(gs.faction_rosters.get(f.key) == null);
            continue;
        }
        const expected: usize = @as(usize, f.replenishment_hulls_per_year) *
            @as(usize, tg.faction_roster_seed_years);
        const roster = gs.faction_rosters.get(f.key) orelse {
            std.debug.print("seedFactionRosters: no roster for {s}\n", .{f.key});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(expected, roster.items.len);

        // Every member id resolves in hull_instances with correct fields.
        for (roster.items) |hid| {
            const inst = gs.hull_instances.getPtr(hid) orelse {
                std.debug.print("seedFactionRosters: hull {d} not in hull_instances\n", .{@intFromEnum(hid)});
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqualStrings(f.key, switch (inst.owner) {
                .faction => |k| k,
                else => return error.TestUnexpectedResult,
            });
            try std.testing.expect(inst.pre_campaign);
            try std.testing.expectEqual(hull_mod.HullStatus.active, inst.status);
            // Exactly one open .initial interval.
            var found: usize = 0;
            for (gs.hull_ownership_history.items) |h| {
                if (h.hull_instance_id != hid) continue;
                found += 1;
                try std.testing.expectEqual(hull_mod.AcquisitionType.initial, h.acquisition_type);
                try std.testing.expectEqual(@as(u32, 0), h.from_day);
                try std.testing.expectEqual(@as(?u32, null), h.to_day);
                try std.testing.expectEqualStrings(f.key, h.prior_owner_key);
            }
            try std.testing.expectEqual(@as(usize, 1), found);
        }
    }
    // next_hull_instance_id is past all seeded ids.
    var max_id: u32 = 0;
    var hit = gs.hull_instances.iterator();
    while (hit.next()) |e| {
        const raw: u32 = @intFromEnum(e.key_ptr.*);
        if (raw > max_id) max_id = raw;
    }
    try std.testing.expect(gs.next_hull_instance_id > max_id);
}

test "seedFactionRosters: determinism and stream isolation" {
    // Two same-seed campaigns produce identical stateHash after seeding.
    var gs1 = GameState.init(std.testing.allocator, .{ .seed = 7002 });
    defer gs1.deinit();
    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 7002 });
    defer gs2.deinit();

    _ = try @import("founding.zig").createCommander(&gs1, "T", .LC, .line_officer);
    _ = try @import("founding.zig").createCommander(&gs2, "T", .LC, .line_officer);
    gs1.clock.date.year = 3025;
    gs2.clock.date.year = 3025;

    // Sample the .generation stream on both before seeding.
    const gen_before_1 = gs1.rng.random(.generation).int(u64);
    const gen_before_2 = gs2.rng.random(.generation).int(u64);
    try std.testing.expectEqual(gen_before_1, gen_before_2);

    // Resync: reset both prngs to same state for generation stream
    // (the sample above advanced both identically, so they remain equal).

    try seedFactionRosters(&gs1);
    try seedFactionRosters(&gs2);

    try std.testing.expectEqual(digest.stateHash(&gs1), digest.stateHash(&gs2));

    // Stream isolation: seeding must not perturb .generation draws.
    // Sample .generation draws after seeding on both (should still match).
    for (0..10) |_| {
        try std.testing.expectEqual(
            gs1.rng.random(.generation).int(u64),
            gs2.rng.random(.generation).int(u64),
        );
    }
}

test "seedFactionRosters: atomicity — reserve-phase failure leaves stateHash unchanged" {
    // Outer arena owns all pages; inner arena nulled after test so outer.deinit()
    // cleans up without leaks — the standard atomicity-test pattern (contract_market.zig).
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7003 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;

    const before = digest.stateHash(&gs);

    // Block all further allocations (the reserve phase fires first).
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, seedFactionRosters(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "seedFactionRosters: atomicity — any allocation failure leaves stateHash unchanged" {
    // Iterate fail_index from 0 upward, covering reserve-phase capacity
    // reservations AND prepare-phase loadout copies.  Every OOM must leave
    // gs.* bit-identical to the pre-call state; success must change it.
    // Pattern from src/sim/field_supply.zig.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7005 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;

    const before = digest.stateHash(&gs);

    var i: usize = 0;
    while (true) : (i += 1) {
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();

        if (seedFactionRosters(&gs)) |_| {
            // All allocations succeeded; state must have changed.
            try std.testing.expect(digest.stateHash(&gs) != before);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
}

/// The row index of the band named `key` in `merc_band.table`.
fn bandIndex(key: []const u8) !usize {
    for (merc_band.table.bands, 0..) |band, i| {
        if (std.mem.eql(u8, band.key, key)) return i;
    }
    return error.TestUnexpectedResult;
}

/// Each seeded company's band row index, in company-id order.
fn seededBandIndices(gs: *GameState, out: []usize) !void {
    for (gs.merc_companies.values(), out) |mc, *index| index.* = try bandIndex(mc.band_key);
}

test "seedMercCompanies: each band seeds its companies, line and capital, and the seed draws the assignment" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7010 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    try seedMercCompanies(&gs);

    try std.testing.expectEqual(@as(usize, 12), gs.merc_companies.count());

    var per_band = [_]usize{0} ** merc_band.table.bands.len;
    var it = gs.merc_companies.iterator();
    while (it.next()) |entry| {
        const mc = entry.value_ptr;
        const band = merc_band.find(mc.band_key) orelse return error.TestUnexpectedResult;
        per_band[try bandIndex(band.key)] += 1;
        try std.testing.expectEqual(band.capital_cbills, try rivals.mercCompanyFunds(&gs, mc.id));

        // One root company force named for the company, with the band's
        // line lances, the last the Recon Lance (toe.npcCompanySkeleton).
        const outfit: types.Outfit = .{ .merc_company = mc.id };
        const company_force = @import("rivals.zig").mercCompanyForce(&gs, mc.id) orelse return error.TestUnexpectedResult;
        var roots: usize = 0;
        for (gs.forces.values()) |f| roots += @intFromBool(f.parent == .none and std.meta.eql(f.outfit, outfit));
        try std.testing.expectEqual(@as(usize, 1), roots);
        const root = gs.forces.get(company_force).?;
        try std.testing.expectEqualStrings(mc.unit_name, root.name);
        try std.testing.expectEqual(@as(usize, 4), root.children.items.len);
        try std.testing.expectEqual(@as(usize, 0), root.units.items.len);
        for (root.children.items, 0..) |lance_id, i| {
            const lance = gs.forces.get(lance_id).?;
            try std.testing.expectEqual(@import("../domain/force.zig").Echelon.lance, lance.echelon);
            try std.testing.expect(std.meta.eql(outfit, lance.outfit));
            try std.testing.expectEqual(@as(usize, 4), lance.units.items.len);
            if (i == 3) try std.testing.expectEqualStrings("Recon Lance", lance.name);
        }

        // Campaign-start NPC pools are mek-only at the band's line target:
        // one `.ready` unit per pre-campaign hull it owns, each hull distinct.
        var units: usize = 0;
        var seen = std.AutoHashMap(types.HullInstanceId, void).init(std.testing.allocator);
        defer seen.deinit();
        for (gs.units.values()) |u| {
            if (!std.meta.eql(u.outfit, outfit)) continue;
            units += 1;
            try std.testing.expectEqual(@import("../domain/unit.zig").UnitStatus.ready, u.status);
            try std.testing.expectEqual(@import("../domain/unit.zig").UnitKind.mek, u.kind);
            try std.testing.expectEqual(company_force, gs.companyOf(u.force));
            try std.testing.expect(!(try seen.getOrPut(u.hull_instance_id)).found_existing);
            const hid = u.hull_instance_id;
            const inst = gs.hull_instances.getPtr(hid) orelse {
                std.debug.print("seedMercCompanies: hull {d} not in hull_instances\n", .{@intFromEnum(hid)});
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqualStrings(inst.base_key, u.chassis_key);
            try std.testing.expectEqual(mc.id, switch (inst.owner) {
                .merc_company => |id| id,
                else => return error.TestUnexpectedResult,
            });
            try std.testing.expect(inst.pre_campaign);
            try std.testing.expectEqual(hull_mod.HullStatus.active, inst.status);

            // Exactly one open .initial interval per hull.
            var found: usize = 0;
            for (gs.hull_ownership_history.items) |h| {
                if (h.hull_instance_id != hid) continue;
                found += 1;
                try std.testing.expectEqual(hull_mod.AcquisitionType.initial, h.acquisition_type);
                try std.testing.expectEqual(@as(u32, 0), h.from_day);
                try std.testing.expectEqual(@as(?u32, null), h.to_day);
                try std.testing.expectEqualStrings(mc.faction_key, h.prior_owner_key);
            }
            try std.testing.expectEqual(@as(usize, 1), found);
        }
        try std.testing.expectEqual(@as(usize, 16), units);
        try std.testing.expectEqual(merc_band.lineTarget(band), units);
    }
    // The table's mix, band by band.
    for (merc_band.table.bands, per_band) |band, seeded| {
        try std.testing.expectEqual(@as(usize, band.seed_companies), seeded);
    }

    // Another seed draws a different band-to-company assignment from the same mix.
    var other = GameState.init(std.testing.allocator, .{ .seed = 7016 });
    defer other.deinit();
    _ = try @import("founding.zig").createCommander(&other, "T", .LC, .line_officer);
    other.clock.date.year = 3025;
    try seedMercCompanies(&other);
    var first: [12]usize = undefined;
    var second: [12]usize = undefined;
    try seededBandIndices(&gs, &first);
    try seededBandIndices(&other, &second);
    try std.testing.expect(!std.mem.eql(usize, &first, &second));
    var sorted_first = first;
    var sorted_second = second;
    std.mem.sort(usize, &sorted_first, {}, std.sort.asc(usize));
    std.mem.sort(usize, &sorted_second, {}, std.sort.asc(usize));
    try std.testing.expectEqualSlices(usize, &sorted_first, &sorted_second);
    // next_merc_company_id is past all seeded ids.
    var max_mid: u32 = 0;
    var mit = gs.merc_companies.iterator();
    while (mit.next()) |e| {
        const raw: u32 = @intFromEnum(e.key_ptr.*);
        if (raw > max_mid) max_mid = raw;
    }
    try std.testing.expect(gs.next_merc_company_id > max_mid);
    // next_hull_instance_id is past all seeded hull ids.
    var max_hid: u32 = 0;
    var hit = gs.hull_instances.iterator();
    while (hit.next()) |e| {
        const raw: u32 = @intFromEnum(e.key_ptr.*);
        if (raw > max_hid) max_hid = raw;
    }
    try std.testing.expect(gs.next_hull_instance_id > max_hid);
}

test "seedMercCompanies founds each company's base HQ on the world its base draw gives, at its band's tier and facilities, holding its capital and staffed by its own admins, and leaves the player's HQ, people and ledger as they were" {
    // docs/p5d-conflict-world-design.md P3, R6b-D1, R6b-D2, R6b-D4; rules 2,
    // 67. The pinned worlds are seed 7020's base draws. Every base draw
    // precedes every admin draw, so the pinned worlds are independent of
    // admin hiring.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7020 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    const seat = gs.seat();
    var player_before = std.hash.Wyhash.init(0);
    digest.update(&player_before, gs.hqs.getPtr(seat).?.*);
    for (gs.people.values()) |p| digest.update(&player_before, p);
    digest.update(&player_before, gs.ledger);
    const first_hq = gs.next_hq_id;
    try seedMercCompanies(&gs);
    const pinned = [_][]const u8{ "samantha", "circinus", "circinus", "kathil", "new_vandenburg", "astrokaszy", "blackbone", "oberon6", "circinus", "taurus", "perdition", "indicass" };
    try std.testing.expectEqual(pinned.len, gs.merc_companies.count());
    var admins: usize = 0;
    for (gs.merc_companies.values(), pinned, 0..) |company, world_key, i| {
        var bases: usize = 0;
        for (gs.hqs.values()) |h| bases += @intFromBool(rivals.ownedByMercCompany(h.outfit, company.id));
        try std.testing.expectEqual(@as(usize, 1), bases);
        const base = try rivals.mercCompanyBase(&gs, company.id);
        try std.testing.expectEqual(first_hq + @as(u32, @intCast(i)), @intFromEnum(base.id));
        try std.testing.expectEqualStrings(world_key, base.planet_key);
        const band = merc_band.find(company.band_key).?;
        try std.testing.expectEqual(band.base_tier, base.tier);
        try std.testing.expectEqual(band.capital_cbills, base.funds);
        try std.testing.expectEqual(band.base_tier.monthlyUpkeep(), base.monthly_upkeep);
        try std.testing.expectEqual(@as(usize, 0), base.projects.items.len + base.stock.count());
        const built = merc_band.baseFacilities(band);
        try std.testing.expectEqual(built.len, base.facilities.items.len);
        for (built, base.facilities.items) |want, got| {
            try std.testing.expectEqual(want, got);
            try std.testing.expectEqual(want.level, base.effectiveFacilityLevel(want.kind));
        }
        var posted: u32 = 0;
        for (gs.people.values()) |p| if (p.posted_hq == base.id) {
            try std.testing.expectEqual(types.Outfit{ .merc_company = company.id }, p.outfit);
            try std.testing.expectEqual(types.ForceId.none, p.assigned_force);
            posted += 1;
        };
        try std.testing.expectEqual(base.staffRequired().total(), posted);
        try std.testing.expectEqual(posted, base.staff_assigned);
        admins += posted;
    }
    // The seed mix's desks: three band_1_2 bases of 22, four band_3 of 27,
    // three band_4 of 32 and two band_5 of 37.
    try std.testing.expectEqual(@as(usize, 344), admins);
    var player_after = std.hash.Wyhash.init(0);
    digest.update(&player_after, gs.hqs.getPtr(seat).?.*);
    for (gs.people.values()) |p| if (p.ownedByPlayer()) digest.update(&player_after, p);
    digest.update(&player_after, gs.ledger);
    try std.testing.expectEqual(player_before.final(), player_after.final());
    try std.testing.expectEqual(seat, gs.seat());
}

test "seedMercCompanies bases every company on a world of its own faction, Periphery included, fixed by the seed" {
    // docs/p5d-conflict-world-design.md §L1, decision M3. The base pass runs
    // after every identity, band and pool draw, so seeded names stay as the
    // seed gave them (the seed-26 names pinned in store.zig's tests).
    const Bases = [12][]const u8;
    const S = struct {
        fn seeded(seed: u64, periphery: *bool) !Bases {
            var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
            defer gs.deinit();
            _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
            gs.clock.date.year = 3025;
            try seedMercCompanies(&gs);
            var out: Bases = undefined;
            for (gs.merc_companies.values(), &out) |company, *key| {
                const world = try npc_base.companyBase(&gs, company.id);
                try std.testing.expectEqualStrings(company.faction_key, world.faction);
                try std.testing.expectEqual(@as(u32, 0), company.ready_day);
                if (std.mem.eql(u8, company.faction_key, "PER")) periphery.* = true;
                key.* = world.key; // static catalog memory
            }
            return out;
        }
    };
    var periphery = false;
    const first = try S.seeded(7020, &periphery);
    const again = try S.seeded(7020, &periphery);
    for (first, again) |a, b| try std.testing.expectEqualStrings(a, b);
    const other = try S.seeded(7021, &periphery);
    const differs = for (first, other) |a, b| {
        if (!std.mem.eql(u8, a, b)) break true;
    } else false;
    try std.testing.expect(differs);
    // Some seed founds a Periphery company; it too is based on a Periphery world.
    var seed: u64 = 7022;
    while (!periphery and seed < 7100) : (seed += 1) _ = try S.seeded(seed, &periphery);
    try std.testing.expect(periphery);
}

test "seedMercCompanies logs one founding line per company in company-id order" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7015 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    const log_before = gs.event_log.items.len;
    try seedMercCompanies(&gs);

    const lines = gs.event_log.items[log_before..];
    try std.testing.expectEqual(merc_band.seedTotal(), lines.len);
    // The log follows the map, and the map is in ascending company id.
    for (lines, gs.merc_companies.values()) |entry, company| {
        const expected = try merc_lifecycle.foundingLine(std.testing.allocator, company);
        defer std.testing.allocator.free(expected);
        try std.testing.expect(std.mem.endsWith(u8, entry.text, expected));
        try std.testing.expect(std.mem.startsWith(u8, entry.text, "3025-"));
        try std.testing.expect(std.mem.indexOf(u8, entry.text, company.unit_name) != null);
        try std.testing.expectEqual(@import("state.zig").LogCategory.market, entry.category);
        try std.testing.expectEqual(@as(u32, 0), entry.day);
    }
    for (gs.merc_companies.keys()[1..], gs.merc_companies.keys()[0 .. gs.merc_companies.count() - 1]) |id, prior| {
        try std.testing.expect(@intFromEnum(id) > @intFromEnum(prior));
    }
}

test "seedMercCompanies: determinism and stream isolation" {
    var gs1 = GameState.init(std.testing.allocator, .{ .seed = 7011 });
    defer gs1.deinit();
    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 7011 });
    defer gs2.deinit();

    _ = try @import("founding.zig").createCommander(&gs1, "T", .LC, .line_officer);
    _ = try @import("founding.zig").createCommander(&gs2, "T", .LC, .line_officer);
    gs1.clock.date.year = 3025;
    gs2.clock.date.year = 3025;

    // Sample .generation and .battle streams before seeding on both.
    const gen_before_1 = gs1.rng.random(.generation).int(u64);
    const gen_before_2 = gs2.rng.random(.generation).int(u64);
    try std.testing.expectEqual(gen_before_1, gen_before_2);
    const battle_before_1 = gs1.rng.random(.battle).int(u64);
    const battle_before_2 = gs2.rng.random(.battle).int(u64);
    try std.testing.expectEqual(battle_before_1, battle_before_2);

    const streams_before = gs1.rng;
    try seedMercCompanies(&gs1);
    try seedMercCompanies(&gs2);

    try std.testing.expectEqual(digest.stateHash(&gs1), digest.stateHash(&gs2));

    // Seeding, its crews included, draws on .rivals and .rosters alone.
    var crews: usize = 0;
    for (gs1.people.values()) |p| crews += @intFromBool(!p.ownedByPlayer());
    try std.testing.expect(crews > 0);
    for (std.enums.values(@import("rng.zig").Stream)) |stream| {
        if (stream == .rivals or stream == .rosters) continue;
        try std.testing.expectEqualSlices(u8, &streams_before.encode(stream), &gs1.rng.encode(stream));
    }

    // Stream isolation: seeding on .rivals and .rosters must not perturb
    // .generation or .battle draws.
    for (0..10) |_| {
        try std.testing.expectEqual(
            gs1.rng.random(.generation).int(u64),
            gs2.rng.random(.generation).int(u64),
        );
        try std.testing.expectEqual(
            gs1.rng.random(.battle).int(u64),
            gs2.rng.random(.battle).int(u64),
        );
    }
}

test "seedMercCompanies: atomicity — any allocation failure leaves stateHash unchanged" {
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7012 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;

    const before = digest.stateHash(&gs);

    var i: usize = 0;
    while (true) : (i += 1) {
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();

        if (seedMercCompanies(&gs)) |_| {
            // All allocations succeeded; state must have changed.
            try std.testing.expect(digest.stateHash(&gs) != before);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
}

test "seedMercCompanies: reserves the player's logo and assigns distinct catalog logos" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7013 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    gs.player_logo_key = logo.all_keys[0]; // reserve first key
    try seedMercCompanies(&gs);

    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    var it = gs.merc_companies.iterator();
    while (it.next()) |entry| {
        const mc = entry.value_ptr;
        // Must be a catalog key.
        var in_catalog = false;
        for (logo.all_keys) |k| {
            if (std.mem.eql(u8, mc.logo_key, k)) {
                in_catalog = true;
                break;
            }
        }
        try std.testing.expect(in_catalog);
        // Must not be the reserved player key.
        try std.testing.expect(!std.mem.eql(u8, mc.logo_key, logo.all_keys[0]));
        // Must be distinct across all seeded companies.
        try std.testing.expect(!seen.contains(mc.logo_key));
        try seen.put(mc.logo_key, {});
    }
}

test "seedMercCompanies: empty player_logo_key draws from the full catalog" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7014 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    // player_logo_key defaults to "" — full pool
    try seedMercCompanies(&gs);

    var seen = std.StringHashMap(void).init(std.testing.allocator);
    defer seen.deinit();
    var it = gs.merc_companies.iterator();
    while (it.next()) |entry| {
        const mc = entry.value_ptr;
        // Must be a catalog key.
        var in_catalog = false;
        for (logo.all_keys) |k| {
            if (std.mem.eql(u8, mc.logo_key, k)) {
                in_catalog = true;
                break;
            }
        }
        try std.testing.expect(in_catalog);
        // Must be distinct across all seeded companies.
        try std.testing.expect(!seen.contains(mc.logo_key));
        try seen.put(mc.logo_key, {});
    }
}

test "a campaign whose seeded base names collide founds every company under a distinct name" {
    // Seed 26 draws "Quintana Assault" for companies 6 and 11.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 26 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const companies = gs.merc_companies.values();
    try std.testing.expectEqual(merc_band.seedTotal(), companies.len);

    // Every identity field except the name, and every pool hull (the
    // company's units' chassis in unit order), is the seeding draw's; only
    // the name avoids earlier names.
    var fingerprint = std.hash.Wyhash.init(0);
    for (companies) |company| {
        for ([_][]const u8{ company.archetype_key, company.commander_first, company.commander_last, company.faction_key, company.logo_key, company.band_key, @tagName(company.side), @tagName(company.doctrine) }) |field| {
            fingerprint.update(field);
            fingerprint.update("\x00");
        }
        for (gs.units.values()) |u| if (std.meta.eql(u.outfit, types.Outfit{ .merc_company = company.id })) fingerprint.update(u.chassis_key);
    }
    try std.testing.expectEqual(@as(u64, 9167329222349959627), fingerprint.final());

    for (companies, 0..) |company, i| {
        for (companies[0..i]) |earlier| try std.testing.expect(!std.ascii.eqlIgnoreCase(company.unit_name, earlier.unit_name));
    }
    try std.testing.expectEqualStrings("Quintana Assault", gs.merc_companies.get(@enumFromInt(6)).?.unit_name);
    try std.testing.expectEqualStrings("Quintana Assault II", gs.merc_companies.get(@enumFromInt(11)).?.unit_name);
}

/// Seed the Periphery/pirates (PER) faction hull pool at campaign creation
/// (P3e.5b-1, docs/p3c-economy-design.md §8.C; owner decision 3).
/// Failure-atomic (rules 7, 11–13):
///   Prepare  — locate PER in faction.table; if absent, return without error.
///              If pirate_pool_hulls == 0, return without seeding.
///   Reserve  — ensureUnusedCapacity on hull_instances, hull_ownership_history,
///              and faction_rosters; pre-build roster ID list; construct every
///              HullInstance (including loadout) into a flat arena slice.
///              All fallible; on any error gs.* entries are unchanged.
///   Commit   — insert pre-built records into gs.* (infallible); gs.rng and
///              gs.next_hull_instance_id updated last.
///
/// Draws on the .rosters stream only; does not touch .rivals, .generation,
/// or .battle. Appended after seedMercCompanies to minimise golden-hash churn
/// (stream-consumption order is fixed: faction seeding, merc seeding, PER seeding).
pub fn seedPirateRoster(gs: *GameState) !void {
    const alloc = gs.allocator();
    const total: u32 = @as(u32, tuning.generation.pirate_pool_hulls);
    if (total == 0) return;

    // ---- Prepare ----
    // Locate PER in the static faction table.  If a mod removed PER, return
    // without seeding — fail-closed, matching seedFactionRosters' omit behaviour.
    const per_key: []const u8 = blk: {
        for (faction.table) |*f| {
            if (std.mem.eql(u8, f.key, "PER")) break :blk f.key;
        }
        return; // PER absent — no seeding, no error
    };

    // ---- Reserve ----
    // All fallible touches happen here, before any gs.* entry is written.
    try gs.hull_instances.ensureUnusedCapacity(alloc, total);
    try gs.hull_ownership_history.ensureUnusedCapacity(alloc, total);
    try gs.faction_rosters.ensureUnusedCapacity(alloc, 1);

    var roster_list = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    try roster_list.ensureTotalCapacity(alloc, total);

    // Draw from rng_copy so gs.rng is updated only on success.
    var rng_copy = gs.rng;
    var next_id = gs.next_hull_instance_id;
    const year = gs.clock.date.year;

    // Pre-build every HullInstance — loadout append is fallible, placed here.
    const built_hulls = try alloc.alloc(hull_mod.HullInstance, total);
    var hull_idx: usize = 0;
    for (0..total) |_| {
        const hid: types.HullInstanceId = @enumFromInt(next_id);
        next_id += 1;

        const ch = roster_gen.rollFactionPoolOne(&rng_copy, .rosters, per_key, year);
        var inst: hull_mod.HullInstance = .{
            .id = hid,
            .base_key = ch.key, // static catalogue memory
            .status = .active,
            .intro_year = ch.intro_year,
            .pre_campaign = true,
            .owner = .{ .faction = per_key }, // static catalogue key
        };
        // Copy design loadout (docs/p3c-economy-design.md §2).
        for (ch.loadout) |slot| {
            try inst.loadout.append(alloc, .{ .part_key = slot.part });
        }
        roster_list.appendAssumeCapacity(hid);
        built_hulls[hull_idx] = inst;
        hull_idx += 1;
    }

    // ---- Commit ----
    // All operations here are infallible; gs.* is only mutated in this phase.
    hull_idx = 0;
    for (roster_list.items) |hid| {
        gs.hull_instances.putAssumeCapacity(hid, built_hulls[hull_idx]);
        hull_idx += 1;

        // Open one .initial ownership interval per hull (rule 1 — owner without
        // interval is partial truth).
        gs.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = per_key, // static catalogue memory
        });
    }

    // Insert the roster list under PER's stable key.
    gs.faction_rosters.putAssumeCapacity(per_key, roster_list);

    // Update counters last (infallible).
    gs.next_hull_instance_id = next_id;
    gs.rng = rng_copy;
}

test "seedPirateRoster: PER gets the flat pool, owner .faction PER, one open .initial interval each" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7020 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;
    try seedPirateRoster(&gs);

    const tg = tuning.generation;
    const roster = gs.faction_rosters.get("PER") orelse {
        std.debug.print("seedPirateRoster: no roster for PER\n", .{});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, tg.pirate_pool_hulls), roster.items.len);

    for (roster.items) |hid| {
        const inst = gs.hull_instances.getPtr(hid) orelse {
            std.debug.print("seedPirateRoster: hull {d} not in hull_instances\n", .{@intFromEnum(hid)});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings("PER", switch (inst.owner) {
            .faction => |k| k,
            else => return error.TestUnexpectedResult,
        });
        try std.testing.expect(inst.pre_campaign);
        try std.testing.expectEqual(hull_mod.HullStatus.active, inst.status);
        // Exactly one open .initial ownership interval.
        var found: usize = 0;
        for (gs.hull_ownership_history.items) |h| {
            if (h.hull_instance_id != hid) continue;
            found += 1;
            try std.testing.expectEqual(hull_mod.AcquisitionType.initial, h.acquisition_type);
            try std.testing.expectEqual(@as(u32, 0), h.from_day);
            try std.testing.expectEqual(@as(?u32, null), h.to_day);
            try std.testing.expectEqualStrings("PER", h.prior_owner_key);
        }
        try std.testing.expectEqual(@as(usize, 1), found);
    }
    // next_hull_instance_id is past all seeded ids.
    var max_id: u32 = 0;
    var hit = gs.hull_instances.iterator();
    while (hit.next()) |e| {
        const raw: u32 = @intFromEnum(e.key_ptr.*);
        if (raw > max_id) max_id = raw;
    }
    try std.testing.expect(gs.next_hull_instance_id > max_id);
}

test "seedPirateRoster: determinism and stream isolation" {
    var gs1 = GameState.init(std.testing.allocator, .{ .seed = 7021 });
    defer gs1.deinit();
    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 7021 });
    defer gs2.deinit();

    _ = try @import("founding.zig").createCommander(&gs1, "T", .LC, .line_officer);
    _ = try @import("founding.zig").createCommander(&gs2, "T", .LC, .line_officer);
    gs1.clock.date.year = 3025;
    gs2.clock.date.year = 3025;

    // Sample .generation and .battle streams before seeding on both.
    const gen_before_1 = gs1.rng.random(.generation).int(u64);
    const gen_before_2 = gs2.rng.random(.generation).int(u64);
    try std.testing.expectEqual(gen_before_1, gen_before_2);
    const battle_before_1 = gs1.rng.random(.battle).int(u64);
    const battle_before_2 = gs2.rng.random(.battle).int(u64);
    try std.testing.expectEqual(battle_before_1, battle_before_2);

    try seedPirateRoster(&gs1);
    try seedPirateRoster(&gs2);

    try std.testing.expectEqual(digest.stateHash(&gs1), digest.stateHash(&gs2));

    // Stream isolation: seeding on .rosters must not perturb .generation or .battle.
    for (0..10) |_| {
        try std.testing.expectEqual(
            gs1.rng.random(.generation).int(u64),
            gs2.rng.random(.generation).int(u64),
        );
        try std.testing.expectEqual(
            gs1.rng.random(.battle).int(u64),
            gs2.rng.random(.battle).int(u64),
        );
    }
}

test "seedPirateRoster: atomicity — any allocation failure leaves stateHash unchanged" {
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7022 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    gs.clock.date.year = 3025;

    const before = digest.stateHash(&gs);

    var i: usize = 0;
    while (true) : (i += 1) {
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();

        if (seedPirateRoster(&gs)) |_| {
            // All allocations succeeded; state must have changed.
            try std.testing.expect(digest.stateHash(&gs) != before);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
}

// Round-trip test lives in src/persist/store.zig (rule 5: sim does not import
// persist; the test is "seeded campaign round-trips with identical stateHash").
