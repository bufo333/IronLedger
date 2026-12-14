//! NPC merc-company bands: the intrinsic company tier that sets a company's
//! line target, founding capital, vehicle substitution, earned air and base
//! HQ, and the ladder a company is promoted and demoted along
//! (docs/p5d-conflict-world-design.md §L8, decisions D23–D26, P3, P7,
//! R6b-D1, R13-D5, R13-D6). Distinct from
//! the per-contract skull rating in `skulls.zig`. Data in
//! data/tables/merc_bands.zon. No MekHQ counterpart (docs/mekhq-map.md).

const std = @import("std");
const types = @import("types.zig");
const force = @import("force.zig");
const logo = @import("logo.zig");
const hq = @import("hq.zig");
const tuning = @import("tuning.zig").t;

/// One band row from merc_bands.zon.
pub const Band = struct {
    /// Stable key a save stores in `merc_company.band_key`.
    key: []const u8,
    /// Display text (markup-safe).
    label: []const u8,
    /// Companies of this band seeded at campaign creation.
    seed_companies: u16,
    /// Line target in lances of `force.lance_size` meks.
    line_lances: u8,
    /// C-bills a company of this band is founded with.
    capital_cbills: types.CBills,
    /// Whether vehicles may fill line positions meks leave open.
    vehicles_fill_line: bool,
    /// Tier of the company's base HQ.
    base_tier: hq.HqTier,
    /// Built levels of the base HQ's facilities, each 1..`hq.max_facility_level`.
    base_mek_bay_level: u8,
    base_warehouse_level: u8,
    base_spaceport_level: u8,
    /// Fighter lances of `force.lance_size` a company of this band buys once
    /// its line is full (`airTarget`; D26, R13-D5),
    /// 0..`force.max_lances_per_company`.
    air_lances: u8,
};

/// The facility kinds a band's base HQ is built with, in the order
/// `baseFacilities` lists them. No other kind stands at an NPC base: NPC
/// facility construction is not modelled (docs/p5d-conflict-world-design.md
/// P3).
pub const base_facility_kinds = [_]hq.FacilityKind{ .mek_bay, .warehouse, .spaceport };

/// Single owner of a band's base HQ facilities (P3, P7, R6b-D1): one per
/// `base_facility_kinds` entry, at the band's level for it.
pub fn baseFacilities(band: *const Band) [base_facility_kinds.len]hq.Facility {
    return .{
        .{ .kind = .mek_bay, .level = band.base_mek_bay_level },
        .{ .kind = .warehouse, .level = band.base_warehouse_level },
        .{ .kind = .spaceport, .level = band.base_spaceport_level },
    };
}

pub const Table = struct { bands: []const Band };

pub const table: Table = @import("merc_bands_zon");

/// The band row with this key, or null. The row lives in static table memory.
pub fn find(key: []const u8) ?*const Band {
    for (table.bands) |*band| {
        if (std.mem.eql(u8, band.key, key)) return band;
    }
    return null;
}

/// Single owner of a band's line and mek target: `line_lances` lances of
/// `force.lance_size` meks (§L8, D23).
pub fn lineTarget(band: *const Band) usize {
    return @as(usize, band.line_lances) * force.lance_size;
}

/// Single owner of a band's earned-air target (D26, R13-D5): `air_lances`
/// lances of `force.lance_size` fighters, which a company buys only once its
/// line is full (`rivals.mercCompanyNeedsHull`).
pub fn airTarget(band: *const Band) usize {
    return @as(usize, band.air_lances) * force.lance_size;
}

/// The band a promotion takes a company of `band` to (§L8, R13-D6): the
/// next row of the table, which ascends in tier; null for the last row.
/// `band` is a row of the table.
pub fn promotionBand(band: *const Band) ?*const Band {
    const i = rowIndex(band);
    return if (i + 1 < table.bands.len) &table.bands[i + 1] else null;
}

/// The band a demotion takes a company of `band` to (§L8, R13-D6): the
/// previous row of the table; null for the first row. `band` is a row of
/// the table.
pub fn demotionBand(band: *const Band) ?*const Band {
    const i = rowIndex(band);
    return if (i > 0) &table.bands[i - 1] else null;
}

fn rowIndex(band: *const Band) usize {
    for (table.bands, 0..) |*row, i| if (row == band) return i;
    unreachable;
}

/// Companies seeded at campaign creation: the sum of every row's
/// `seed_companies` (D25).
pub fn seedTotal() usize {
    var total: usize = 0;
    for (table.bands) |band| total += band.seed_companies;
    return total;
}

/// The band a replacement company is founded at: the first, lowest row.
pub fn replacementBand() *const Band {
    return &table.bands[0];
}

// Every rule above reads a non-empty, keyed and positive table: a broken row
// fails the build with the table's name (rule 58).
comptime {
    @setEvalBranchQuota(10_000);
    if (table.bands.len == 0) @compileError("data/tables/merc_bands.zon: `bands` is empty; replacements are founded at the first row");
    for (table.bands, 0..) |band, i| {
        if (band.key.len == 0) @compileError("data/tables/merc_bands.zon: a band has an empty key");
        for (table.bands[0..i]) |earlier| {
            if (std.mem.eql(u8, band.key, earlier.key)) @compileError("data/tables/merc_bands.zon: duplicate key: " ++ band.key);
        }
        if (band.line_lances == 0) @compileError("data/tables/merc_bands.zon: line_lances is zero: " ++ band.key);
        // A company's line lances are its company force's lances (sim/toe.zig `npcCompanySkeleton`).
        if (band.line_lances > force.max_lances_per_company) @compileError("data/tables/merc_bands.zon: line_lances exceeds a company's most lances: " ++ band.key);
        if (band.capital_cbills <= 0) @compileError("data/tables/merc_bands.zon: capital_cbills is not positive: " ++ band.key);
        for (baseFacilities(&band)) |facility| {
            if (facility.level < 1 or facility.level > hq.max_facility_level) @compileError("data/tables/merc_bands.zon: a base facility level is outside 1..hq.max_facility_level: " ++ band.key);
        }
        if (band.air_lances > force.max_lances_per_company) @compileError("data/tables/merc_bands.zon: air_lances exceeds a company's most lances: " ++ band.key);
        // A promoted or demoted company keeps the base HQ it was built with
        // (P3: no NPC construction), so every row's base is of one tier and
        // the loader's tier check holds whatever band a company reaches.
        if (band.base_tier != table.bands[0].base_tier) @compileError("data/tables/merc_bands.zon: base_tier differs from the first band's; every band shares one base tier: " ++ band.key);
        // The cash-pressure ladder never sells a line below this many lances
        // (`tuning.generation.npc_min_viable_lances`; R13-D3), which every
        // band's line must hold.
        if (tuning.generation.npc_min_viable_lances > band.line_lances) @compileError("data/tables/tuning.zon: generation.npc_min_viable_lances exceeds the line_lances of merc band " ++ band.key);
    }
    if (tuning.generation.npc_min_viable_lances == 0) @compileError("data/tables/tuning.zon: generation.npc_min_viable_lances is zero; the ladder keeps at least one lance");
    if (seedTotal() == 0) @compileError("data/tables/merc_bands.zon: seed_companies sums to zero; no company is seeded");
    // Every seeded company and the player draw distinct logos.
    if (seedTotal() + 1 > logo.all_keys.len) @compileError("data/tables/merc_bands.zon: seed_companies sum + 1 exceeds the data/logos catalog; add more PNG files to data/logos/");
}

// Not a `data:` test: a mod may retune every number checked here.
test "the stock band table seeds the D25 mix of four-lance bands, each based at a regional HQ, earning a fighter lance from band_4" {
    try std.testing.expectEqual(@as(usize, 4), table.bands.len);
    const expected = [_]struct { key: []const u8, seed: u16, capital: types.CBills, vehicles: bool, levels: [3]u8, air: u8 }{
        .{ .key = "band_1_2", .seed = 3, .capital = 20_000_000, .vehicles = true, .levels = .{ 1, 1, 2 }, .air = 0 },
        .{ .key = "band_3", .seed = 4, .capital = 35_000_000, .vehicles = true, .levels = .{ 2, 2, 2 }, .air = 0 },
        .{ .key = "band_4", .seed = 3, .capital = 50_000_000, .vehicles = false, .levels = .{ 3, 3, 2 }, .air = 1 },
        .{ .key = "band_5", .seed = 2, .capital = 75_000_000, .vehicles = false, .levels = .{ 4, 4, 2 }, .air = 1 },
    };
    for (table.bands, expected) |*band, want| {
        try std.testing.expectEqualStrings(want.key, band.key);
        try std.testing.expectEqual(want.seed, band.seed_companies);
        try std.testing.expectEqual(want.capital, band.capital_cbills);
        try std.testing.expectEqual(want.vehicles, band.vehicles_fill_line);
        try std.testing.expectEqual(hq.HqTier.regional, band.base_tier);
        for (baseFacilities(band), base_facility_kinds, want.levels) |facility, kind, level| {
            try std.testing.expectEqual(kind, facility.kind);
            try std.testing.expectEqual(level, facility.level);
        }
        try std.testing.expectEqual(@as(usize, 16), lineTarget(band));
        try std.testing.expectEqual(want.air, band.air_lances);
        try std.testing.expectEqual(@as(usize, want.air) * force.lance_size, airTarget(band));
        try std.testing.expectEqual(band, find(band.key).?);
    }
    try std.testing.expectEqual(@as(usize, 12), seedTotal());
    try std.testing.expectEqualStrings("band_1_2", replacementBand().key);
    try std.testing.expect(find("band_6") == null);
}

test "a band is promoted to the next row and demoted to the previous one, with none above the last or below the first" {
    const bands = table.bands;
    for (bands, 0..) |*band, i| {
        const up = promotionBand(band);
        const down = demotionBand(band);
        if (i + 1 < bands.len) try std.testing.expectEqual(&bands[i + 1], up.?) else try std.testing.expect(up == null);
        if (i > 0) try std.testing.expectEqual(&bands[i - 1], down.?) else try std.testing.expect(down == null);
    }
    try std.testing.expectEqualStrings("band_3", promotionBand(find("band_1_2").?).?.key);
    try std.testing.expectEqualStrings("band_4", demotionBand(find("band_5").?).?.key);
}
