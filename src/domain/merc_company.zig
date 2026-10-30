//! Persistent world merc company: the identity entity for an independent
//! mercenary outfit operating in the same theatre as the player. Introduced
//! by the P3e entity split (docs/p3c-economy-design.md §8); first producer
//! is P3e.5. No MekHQ counterpart (docs/p3c-economy-design.md §8).

const std = @import("std");
const types = @import("types.zig");
const rival_mod = @import("rival.zig");

/// Re-export FactionSide and RivalDoctrine from rival.zig for consumers of
/// this module who need the enums without importing rival.zig directly.
pub const FactionSide = rival_mod.FactionSide;
pub const RivalDoctrine = rival_mod.RivalDoctrine;

/// A persistent world merc company (docs/p3c-economy-design.md §8).
/// Stored in GameState.merc_companies keyed by MercCompanyId. Its base, its
/// cash and its base world are its base HQ's (`rivals.mercCompanyBaseHq`;
/// docs/p5d-conflict-world-design.md §L1, R6b-D4).
pub const MercCompany = struct {
    id: types.MercCompanyId = .none,
    /// Key into rival_archetypes.zon.
    archetype_key: []const u8 = "",
    /// Commander name (generated).
    commander_first: []const u8 = "",
    commander_last: []const u8 = "",
    /// Unit name: display name for this merc company.
    unit_name: []const u8 = "",
    /// Faction key (side affiliation).
    faction_key: []const u8 = "",
    /// Which side of the conflict.
    side: FactionSide = .employer,
    /// Operational doctrine.
    doctrine: RivalDoctrine = .cautious,
    /// Campaign day this company was founded (0 = pre-campaign seed).
    founded_day: u32 = 0,
    /// Campaign day this company dissolved; 0 = active, nonzero = dissolved.
    dissolved_day: u32 = 0,
    /// Logo filename stem from data/logos/ (generated catalog); empty = no logo.
    logo_key: []const u8 = "",
    /// Key of the company's row in data/tables/merc_bands.zon (`merc_band.find`),
    /// held in static table memory. Set at seed and replacement; a loaded
    /// company's key always resolves. Empty names no band.
    band_key: []const u8 = "",
    /// Campaign day of the monthly lifecycle pass that first found the company
    /// below its band's line (`rivals.mercCompanyUnderstrength`); null while it
    /// is at its line. Only that pass writes it, after the month's buy, so
    /// battle losses and black-market draws between passes show up at the next
    /// pass: the granularity is one month. Never later than the campaign day
    /// (docs/p5d-conflict-world-design.md §L7, §J).
    understrength_since: ?u32 = null,
    /// First campaign day the company can muster: 0 for a seeded company, its
    /// founding day for a replacement; never before `founded_day`
    /// (docs/p5d-conflict-world-design.md §A "ready_day").
    ready_day: u32 = 0,
};

test "MercCompany defaults" {
    const mc: MercCompany = .{};
    try std.testing.expectEqual(types.MercCompanyId.none, mc.id);
    try std.testing.expectEqualStrings("", mc.archetype_key);
    try std.testing.expectEqualStrings("", mc.unit_name);
    try std.testing.expectEqual(FactionSide.employer, mc.side);
    try std.testing.expectEqual(RivalDoctrine.cautious, mc.doctrine);
    try std.testing.expectEqual(@as(u32, 0), mc.founded_day);
    try std.testing.expectEqual(@as(u32, 0), mc.dissolved_day);
    try std.testing.expectEqualStrings("", mc.logo_key);
    try std.testing.expectEqualStrings("", mc.band_key);
    try std.testing.expectEqual(@as(?u32, null), mc.understrength_since);
    try std.testing.expectEqual(@as(u32, 0), mc.ready_day);
}
