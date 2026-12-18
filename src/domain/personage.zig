//! Personages: the persisted figures of the political world, a world's
//! ruler, a power's leader, and the heirs, family and officials of the
//! data table (docs/p5d-conflict-world-design.md §B, P5d.1a, P5d.1d).
//! Distinct from the contract-scoped `Actor`. This record holds §B's
//! identity, motive, ambition, provenance and status (`active` or
//! `deposed`, P5d.1n.2), §B's relations between personages (P5d.1c), whose
//! liege weight is loyalty, and the `Intrigue` record of one `intrigue`
//! happening (§K). Standing with the player is `GameState.personage_standing`
//! (`sim/personages.zig`); backstory and flags belong to later increments.
//! No MekHQ counterpart: MekHQ has no persistent political figures
//! (docs/mekhq-map.md).

const std = @import("std");
const types = @import("types.zig");
const tuning = @import("tuning.zig").t;
const planet = @import("planet.zig");
const faction = @import("faction.zig");
const personage_data = @import("personage_data.zig");

/// The role a personage holds (§B). Persisted by tag name. Only data rows
/// hold `heir`, `family` and `intelligence_chief`.
pub const Role = enum {
    planetary_ruler,
    faction_leader,
    heir,
    family,
    intelligence_chief,
};

/// §B's closed motive set. Each value is the motive's bit in the persisted
/// motive mask (`motivesMask`), so a value never changes once saved.
pub const Motive = enum(u4) {
    expansion = 0,
    dynastic_security = 1,
    secession = 2,
    revenge = 3,
    profit = 4,
    honor = 5,
    reform = 6,
    survival = 7,
    ambition = 8,
};

pub const Motives = std.EnumSet(Motive);

/// Where a personage's row comes from (§B). Persisted by tag name. Internal
/// metadata for tests and save validation; no display shows it
/// (docs/p5d-conflict-world-design.md §F).
pub const Provenance = enum {
    /// Generated at campaign creation; `generator_version` names the generator.
    procedural,
    /// A `personages.zon` row restating setting facts.
    canon,
    /// A `personages.zon` row of project fiction.
    authored,
};

/// Whether a personage still holds its place (§B `status`; decision N6).
/// Persisted by tag name. Only a planetary ruler is ever deposed: by an
/// `aggressor_won` resolution of a `deposes` template or by its liege's
/// `depose_vassal` intrigue (decisions N1, N7).
pub const Status = enum { active, deposed };

pub const Personage = struct {
    id: types.PersonageId,
    role: Role,
    first_name: []const u8,
    last_name: []const u8,
    /// `factions.zon` key: the ruler's world's faction, or the leader's faction.
    faction_key: []const u8,
    /// `planets.zon` key: the world ruled, or the leader's capital.
    seat_planet_key: []const u8,
    motives: Motives,
    /// 0..`tuning.politics.ambition_max`.
    ambition: u8,
    provenance: Provenance,
    /// `personage_gen.version` for a procedural row, 0 for a data row.
    generator_version: u16,
    /// The `personages.zon` row this personage is, or "" for a procedural one.
    key: []const u8,
    /// The data row's family, or "" for none and for every procedural row.
    family_key: []const u8,
    status: Status = .active,
    /// The day it was deposed: set exactly when `status` is `deposed`.
    deposed_day: ?u32 = null,
};

/// Whether a personage still holds its place (decision N13): a deposed one
/// keeps its record, role, seat key, title, relations and standing, and
/// stays a party to every conflict already naming it, but never instigates,
/// is never a target or an intrigue object and holds no seat. Pure.
pub fn active(p: *const Personage) bool {
    return p.status == .active;
}

/// Whether `p` rules world `planet_key` (§B; decision N13): an active
/// planetary ruler seated there. The one ruler predicate: the scheme and
/// threat targets, the standing needs, the who's-who and the loader read
/// it. Pure.
pub fn rulesWorld(p: *const Personage, planet_key: []const u8) bool {
    return active(p) and p.role == .planetary_ruler and std.mem.eql(u8, p.seat_planet_key, planet_key);
}

/// A candidate's draw weight for a scheme or an intrigue (§C producer, §K):
/// the template's weight times one plus the instigator's ambition. The one
/// weight owner. Pure.
pub fn ambitionWeight(weight: u32, instigator: *const Personage) u64 {
    return @as(u64, weight) * (1 + @as(u64, instigator.ambition));
}

/// One `intrigue` happening (docs/p5d-conflict-world-design.md §K "One
/// event architecture"; decisions N7, N8): the persisted record of an
/// `intrigues` template applied on a 1st, holding the sentence rendered
/// then. Stored text is reloaded, never regenerated.
pub const Intrigue = struct {
    id: types.IntrigueId,
    /// The 1st of the month it happened.
    day: u32,
    /// The `political_events.zon` `intrigues` row applied.
    template_key: []const u8,
    /// Who acted (`{instigator}`) and on whom (`{target}`); distinct.
    subject: types.PersonageId,
    object: types.PersonageId,
    /// The `planets.zon` key the happening is heard from (decision N10):
    /// the object's seat for `depose_vassal`, the subject's otherwise.
    world_key: []const u8,
    /// The sentence as rendered on its day: plain text, never markup (rule
    /// 41); screens escape it.
    text: []const u8,
};

/// The faction key that is a catch-all bucket rather than a polity: it has
/// worlds and hires, but no leader (design decision P1, §B "Power").
pub const catch_all_faction_key = "PER";

/// Whether a world gets a planetary ruler: its faction hires (§B coverage
/// target). A world whose faction is unknown gets none.
pub fn worldHasRuler(world: *const planet.Planet) bool {
    const f = faction.find(world.faction) orelse return false;
    return f.hires;
}

/// Whether a faction gets a leader: it hires and is not the catch-all
/// bucket (§B coverage target; decision P1). The leader sits on its capital.
pub fn factionHasLeader(f: *const faction.FactionRow) bool {
    return f.hires and !std.mem.eql(u8, f.key, catch_all_faction_key);
}

/// Whether a motive set holds the number of motives §B allows.
pub fn motivesValid(m: Motives) bool {
    const n = m.count();
    return n >= tuning.politics.motive_count_min and n <= tuning.politics.motive_count_max;
}

/// The persisted motive mask: bit `@intFromEnum(m)` set for each motive held.
pub fn motivesMask(m: Motives) u16 {
    var mask: u16 = 0;
    var it = m.iterator();
    while (it.next()) |motive| mask |= @as(u16, 1) << @intFromEnum(motive);
    return mask;
}

/// The motive set a persisted mask names; null when it sets a bit that is
/// no motive.
pub fn motivesFromMask(mask: u16) ?Motives {
    var m = Motives.initEmpty();
    var rest = mask;
    for (std.enums.values(Motive)) |motive| {
        const bit = @as(u16, 1) << @intFromEnum(motive);
        if (rest & bit != 0) m.insert(motive);
        rest &= ~bit;
    }
    return if (rest == 0) m else null;
}

/// §B's relation kinds. Persisted by tag name.
pub const RelationKind = enum {
    /// Vassal → liege: a ruler's fealty to its faction's leader.
    liege,
    kin,
    rival,
    ally,
    /// Holder → target.
    grudge,

    /// Whether the relation reads the same from either end. A symmetric
    /// relation is stored once, with `from < to`; a directed one runs
    /// `from` → `to`.
    pub fn symmetric(self: RelationKind) bool {
        return switch (self) {
            .kin, .rival, .ally => true,
            .liege, .grudge => false,
        };
    }
};

/// One relation between two personages (§B `personage_relation`). Its
/// identity is `(from, to, kind)`.
pub const Relation = struct {
    from: types.PersonageId,
    to: types.PersonageId,
    kind: RelationKind,
    /// `tuning.politics.relation_weight_min..relation_weight_max`. A liege
    /// relation's weight is the vassal's loyalty to its liege (§B: `loyalty`
    /// (to liege) on a 0–100 scale), so loyalty exists exactly where a liege
    /// does.
    weight: u8,
};

/// Whether two factions are hostile: either lists the other in
/// `factions.zon` `foes`. Symmetric although `foes` is not (TC lists FS,
/// FS does not list TC). The one hostility test for ally and grudge
/// relations (docs/p5d-conflict-world-design.md §B, decision R1 (relations)). An
/// unknown key is no faction and hostile to none.
pub fn factionsHostile(a: []const u8, b: []const u8) bool {
    const fa = faction.find(a) orelse return false;
    const fb = faction.find(b) orelse return false;
    for (fa.foes) |foe| if (std.mem.eql(u8, foe, fb.key)) return true;
    for (fb.foes) |foe| if (std.mem.eql(u8, foe, fa.key)) return true;
    return false;
}

/// Whether two rulers' seats are close enough for a rival, ally or grudge
/// relation drawn at campaign creation: within
/// `tuning.politics.relation_reach_ly` (§B, decision R1 (relations)).
pub fn inRelationReach(seat_a: *const planet.Planet, seat_b: *const planet.Planet) bool {
    return planet.distanceLy(seat_a, seat_b) <= tuning.politics.relation_reach_ly;
}

/// Whether a ruler of `faction_a` may draw `kind` toward a ruler of
/// `faction_b` at campaign creation (§B, decision R1 (relations)): a rival is of the
/// same faction, an ally of a faction neither side lists as a foe, a
/// grudge's target of a faction either side does. Only rulers within
/// reach (`inRelationReach`) draw these; `liege` and `kin` are never drawn
/// this way.
pub fn drawnRelationFactionsAllowed(kind: RelationKind, faction_a: []const u8, faction_b: []const u8) bool {
    return switch (kind) {
        .rival => std.mem.eql(u8, faction_a, faction_b),
        .ally => !factionsHostile(faction_a, faction_b),
        .grudge => factionsHostile(faction_a, faction_b),
        .liege, .kin => false,
    };
}

/// Whether two distinct personages are kin at campaign creation (§B,
/// decisions K1 and K2): two data rows when they share a non-empty
/// `family_key`; two procedural rows when they share a faction and a last
/// name; a data row and a procedural row never.
pub fn kinAtCreation(a: *const Personage, b: *const Personage) bool {
    if (a.id == b.id) return false;
    const a_data = a.key.len > 0;
    const b_data = b.key.len > 0;
    if (a_data != b_data) return false;
    if (a_data) return a.family_key.len > 0 and std.mem.eql(u8, a.family_key, b.family_key);
    return std.mem.eql(u8, a.faction_key, b.faction_key) and std.mem.eql(u8, a.last_name, b.last_name);
}

/// Whether a relation weight is on the tuned scale.
pub fn relationWeightValid(weight: u8) bool {
    return weight >= tuning.politics.relation_weight_min and weight <= tuning.politics.relation_weight_max;
}

pub const TitleError = error{ UnknownSeat, UnknownKey } || std.mem.Allocator.Error;

/// A personage's title (rule 28: the one formatter; decision T1): a data
/// row's own `personages.zon` title; for a procedural row, "Governor of
/// <world>" for a ruler and "Leader, <faction>" for a leader, generic
/// project labels. `UnknownKey` when a key names no data row,
/// `UnknownSeat` when a procedural row's seat or faction names no row or
/// its role is one only data rows hold. The returned text is `alloc`'s.
pub fn titleText(alloc: std.mem.Allocator, p: *const Personage) TitleError![]const u8 {
    if (p.key.len > 0) return alloc.dupe(u8, (personage_data.find(p.key) orelse return error.UnknownKey).title);
    return switch (p.role) {
        .planetary_ruler => std.fmt.allocPrint(alloc, "Governor of {s}", .{(planet.find(p.seat_planet_key) orelse return error.UnknownSeat).name}),
        .faction_leader => std.fmt.allocPrint(alloc, "Leader, {s}", .{(faction.find(p.faction_key) orelse return error.UnknownSeat).name}),
        .heir, .family, .intelligence_chief => error.UnknownSeat,
    };
}

// The design bounds are §B's: a motive set holds two or three of the nine
// motives, and ambition is on a 0–100 scale. The save schema's checks hold
// these bounds, so tuning may narrow them but never widen them.
comptime {
    const pol = tuning.politics;
    if (pol.motive_count_min < 2 or pol.motive_count_min > pol.motive_count_max or pol.motive_count_max > 3)
        @compileError("data/tables/tuning.zon: politics motive counts must satisfy 2 <= min <= max <= 3 (§B)");
    if (pol.ambition_max > 100)
        @compileError("data/tables/tuning.zon: politics.ambition_max must not exceed 100 (§B)");
    // A relation weight is on §B's 1–100 scale, which the save schema's
    // `weight BETWEEN 1 AND 100` check holds; a chance is a share of 10 000 bp.
    if (pol.relation_weight_min < 1 or pol.relation_weight_min > pol.relation_weight_max or pol.relation_weight_max > 100)
        @compileError("data/tables/tuning.zon: politics relation weights must satisfy 1 <= min <= max <= 100 (§B)");
    for (.{ pol.rival_chance_bp, pol.ally_chance_bp, pol.grudge_chance_bp }) |chance| {
        if (chance < 0 or chance > types.full_bp)
            @compileError("data/tables/tuning.zon: politics relation chances must lie in 0..10000 bp");
    }
    // The governor-removal bound is a loyalty, on the relation-weight scale;
    // a standing step moves standing within the standing scale
    // (`types.standing_max`); the monthly intrigue count sizes a fixed array.
    if (pol.intrigue_depose_loyalty_max < pol.relation_weight_min or pol.intrigue_depose_loyalty_max > pol.relation_weight_max)
        @compileError("data/tables/tuning.zon: politics.intrigue_depose_loyalty_max must lie on the relation weight scale (§B)");
    if (pol.personage_standing_step < 1 or pol.personage_standing_step > types.standing_max)
        @compileError("data/tables/tuning.zon: politics.personage_standing_step must lie in 1..standing_max (types.standing_max)");
    if (pol.intrigues_per_month < 1 or pol.intrigues_per_month > 16)
        @compileError("data/tables/tuning.zon: politics.intrigues_per_month must lie in 1..16");
}

test "an active planetary ruler rules its seat; a deposed one, a ruler of another world and a leader do not" {
    var p: Personage = .{ .id = @enumFromInt(1), .role = .planetary_ruler, .first_name = "A", .last_name = "B", .faction_key = "LC", .seat_planet_key = "skye", .motives = .initEmpty(), .ambition = 0, .provenance = .procedural, .generator_version = 1, .key = "", .family_key = "" };
    try std.testing.expect(active(&p));
    try std.testing.expect(rulesWorld(&p, "skye"));
    try std.testing.expect(!rulesWorld(&p, "tharkad"));
    p.status = .deposed;
    p.deposed_day = 40;
    try std.testing.expect(!active(&p));
    try std.testing.expect(!rulesWorld(&p, "skye"));
    p.status = .active;
    p.deposed_day = null;
    p.role = .faction_leader;
    try std.testing.expect(!rulesWorld(&p, "skye"));
    // The weight is the row's weight times one plus ambition.
    p.ambition = 4;
    try std.testing.expectEqual(@as(u64, 50), ambitionWeight(10, &p));
    p.ambition = 0;
    try std.testing.expectEqual(@as(u64, 10), ambitionWeight(10, &p));
}

test "every hiring world gets a ruler and every hiring faction except the catch-all a leader" {
    for (planet.catalog) |*world| {
        try std.testing.expectEqual(faction.find(world.faction).?.hires, worldHasRuler(world));
    }
    try std.testing.expect(!worldHasRuler(&.{ .key = "x", .name = "X", .faction = "nobody", .x = 0, .y = 0, .industry = 0 }));
    try std.testing.expect(factionHasLeader(faction.find("LC").?));
    try std.testing.expect(!factionHasLeader(faction.find("CS").?));
    try std.testing.expect(!factionHasLeader(faction.find(catch_all_faction_key).?));
    try std.testing.expect(faction.find(catch_all_faction_key).?.hires);
}

test "a motive mask round-trips and refuses bits that are no motive" {
    var m = Motives.initEmpty();
    m.insert(.expansion);
    m.insert(.ambition);
    try std.testing.expectEqual(@as(u16, 0b1_0000_0001), motivesMask(m));
    try std.testing.expect(motivesFromMask(motivesMask(m)).?.eql(m));
    try std.testing.expectEqual(@as(?Motives, null), motivesFromMask(0b10_0000_0000));
    try std.testing.expect(motivesFromMask(0).?.count() == 0);
    try std.testing.expect(motivesValid(m));
    m.insert(.honor);
    try std.testing.expect(motivesValid(m));
    m.insert(.reform);
    try std.testing.expect(!motivesValid(m));
    try std.testing.expect(!motivesValid(Motives.initOne(.profit)));
}

test "hostility holds when either faction lists the other, so it is symmetric over one-sided foes" {
    // factions.zon: TC lists FS as a foe and FS does not list TC.
    const fs = faction.find("FS").?;
    for (fs.foes) |foe| try std.testing.expect(!std.mem.eql(u8, foe, "TC"));
    try std.testing.expect(factionsHostile("TC", "FS"));
    try std.testing.expect(factionsHostile("FS", "TC"));
    // PER lists itself; neither LC nor FS lists the other.
    try std.testing.expect(factionsHostile(catch_all_faction_key, catch_all_faction_key));
    try std.testing.expect(!factionsHostile("LC", "FS"));
    try std.testing.expect(!factionsHostile("LC", "LC"));
    try std.testing.expect(!factionsHostile("LC", "nobody"));
    for (faction.table) |a| for (faction.table) |b| {
        try std.testing.expectEqual(factionsHostile(a.key, b.key), factionsHostile(b.key, a.key));
    };
    // Ally and grudge partition every faction pair; rival needs one faction.
    try std.testing.expect(drawnRelationFactionsAllowed(.grudge, "FS", "TC") and !drawnRelationFactionsAllowed(.ally, "FS", "TC"));
    try std.testing.expect(drawnRelationFactionsAllowed(.ally, "LC", "FS") and !drawnRelationFactionsAllowed(.grudge, "LC", "FS"));
    try std.testing.expect(drawnRelationFactionsAllowed(.rival, "LC", "LC") and !drawnRelationFactionsAllowed(.rival, "LC", "FS"));
    try std.testing.expect(!drawnRelationFactionsAllowed(.liege, "LC", "LC") and !drawnRelationFactionsAllowed(.kin, "LC", "LC"));
    try std.testing.expect(RelationKind.kin.symmetric() and RelationKind.rival.symmetric() and RelationKind.ally.symmetric());
    try std.testing.expect(!RelationKind.liege.symmetric() and !RelationKind.grudge.symmetric());
}

test "a title names the world ruled or the faction led" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Personage = .{ .id = @enumFromInt(1), .role = .planetary_ruler, .first_name = "A", .last_name = "B", .faction_key = "LC", .seat_planet_key = "skye", .motives = .initEmpty(), .ambition = 0, .provenance = .procedural, .generator_version = 1, .key = "", .family_key = "" };
    try std.testing.expectEqualStrings("Governor of Skye", try titleText(a, &p));
    p.role = .faction_leader;
    try std.testing.expectEqualStrings("Leader, Lyran Commonwealth", try titleText(a, &p));
    p.faction_key = "nobody";
    try std.testing.expectError(error.UnknownSeat, titleText(a, &p));
    p.role = .heir;
    try std.testing.expectError(error.UnknownSeat, titleText(a, &p));
}

test "a keyed personage's title is its data row's, whatever its role and seat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (personage_data.table.rows) |*row| {
        var p: Personage = .{ .id = @enumFromInt(1), .role = .planetary_ruler, .first_name = row.first_name, .last_name = row.last_name, .faction_key = row.faction_key, .seat_planet_key = "skye", .motives = .initEmpty(), .ambition = 0, .provenance = row.provenance, .generator_version = 0, .key = row.key, .family_key = row.family_key };
        try std.testing.expectEqualStrings(row.title, try titleText(a, &p));
        p.role = row.role;
        try std.testing.expectEqualStrings(row.title, try titleText(a, &p));
    }
    var stray: Personage = .{ .id = @enumFromInt(1), .role = .heir, .first_name = "A", .last_name = "B", .faction_key = "LC", .seat_planet_key = "tharkad", .motives = .initEmpty(), .ambition = 0, .provenance = .authored, .generator_version = 0, .key = "nosuchkey", .family_key = "" };
    try std.testing.expectError(error.UnknownKey, titleText(a, &stray));
    stray.key = personage_data.table.rows[0].key;
    try std.testing.expectError(error.OutOfMemory, titleText(std.testing.failing_allocator, &stray));
}

test "data rows are kin by a shared family, procedural rows by faction and surname, and never each other" {
    const base: Personage = .{ .id = @enumFromInt(1), .role = .planetary_ruler, .first_name = "A", .last_name = "Davion", .faction_key = "FS", .seat_planet_key = "kathil", .motives = .initEmpty(), .ambition = 0, .provenance = .procedural, .generator_version = 1, .key = "", .family_key = "" };
    var other = base;
    other.id = @enumFromInt(2);
    // K1: procedural pairs.
    try std.testing.expect(kinAtCreation(&base, &other));
    try std.testing.expect(!kinAtCreation(&base, &base));
    other.faction_key = "LC";
    try std.testing.expect(!kinAtCreation(&base, &other));
    // A data row is never kin to a procedural row, even with its surname,
    // faction and a family key.
    var data_a = base;
    data_a.id = @enumFromInt(3);
    data_a.key = "a_row";
    data_a.family_key = "davion";
    data_a.provenance = .canon;
    data_a.generator_version = 0;
    try std.testing.expect(!kinAtCreation(&base, &data_a) and !kinAtCreation(&data_a, &base));
    // K2: data pairs share a non-empty family, whatever their names and factions.
    var data_b = data_a;
    data_b.id = @enumFromInt(4);
    data_b.key = "b_row";
    data_b.last_name = "Hasek-Davion";
    data_b.faction_key = "LC";
    try std.testing.expect(kinAtCreation(&data_a, &data_b));
    data_b.family_key = "steiner";
    try std.testing.expect(!kinAtCreation(&data_a, &data_b));
    data_a.family_key = "";
    data_b.family_key = "";
    data_b.last_name = data_a.last_name;
    data_b.faction_key = data_a.faction_key;
    try std.testing.expect(!kinAtCreation(&data_a, &data_b));
}
