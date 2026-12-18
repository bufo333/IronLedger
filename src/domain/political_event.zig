//! Political event templates: the data rows every political happening is an
//! instance of (docs/p5d-conflict-world-design.md §K "One event
//! architecture"). The `opening` family is the §C scheme templates: each
//! names who may instigate it, what it targets, which side the instigator
//! takes, the strike force's kind, the kinds of position the aggressor
//! posts and one cause sentence. The `standing` family is §E's `stability`
//! templates: a ruler's standing garrison or training need on its own
//! seat, posting only garrison and cadre positions. The `beat` family is the
//! `beats` list: what may happen to an offensive conflict on a beat day
//! while its fighting runs, each row naming the side it touches, what it
//! does to that side's force and one sentence (§K; decisions B3, B4). The
//! `intrigue` family is the `intrigues` list: the non-violent happenings a
//! 1st may draw between personages, each row naming who may act, its one
//! effect and one sentence (§K; decision N7). Data in
//! data/tables/political_events.zon; `sim/politics.zig` opens conflicts
//! from it and applies its beats, `sim/intrigue.zig` its intrigues.
//! No MekHQ counterpart: MekHQ has no political events (docs/mekhq-map.md).

const std = @import("std");
const personage = @import("personage.zig");
const contract = @import("contract.zig");
const opfor = @import("opfor.zig");

/// §K's template families. `events` holds `opening` and `standing` rows and
/// the build refuses any other family there; the `beat` family is the
/// `beats` list (`BeatRow`) and the `intrigue` family the `intrigues` list
/// (`IntrigueRow`); `resolution` has no producer: a resolution's
/// consequences are code rules (`sim/politics.zig`).
pub const Family = enum { opening, standing, beat, resolution, intrigue };

/// What a scheme targets (§C producer). `sim/politics.zig` owns each rule's
/// test.
pub const TargetRule = enum {
    /// A hiring world of a faction hostile to the instigator's, in reach.
    hostile_world,
    /// A world of a faction that recently beat the instigator's, in reach.
    recent_victor_world,
    /// The seat of a personage the instigator bears a grudge.
    grudge_seat,
    /// The seat of the instigator's rival.
    rival_seat,
    /// A world hostile to an ally's faction, in reach of the ally's seat.
    ally_foe_world,
    /// The instigator's own seat: for an `opening` row, in revolt against a
    /// liege it is not loyal to; for a `standing` row, the ruler's own
    /// world, with no loyalty bound.
    own_seat,

    /// Whether `min_industry` applies: only `hostile_world` reads it.
    pub fn industryGated(self: TargetRule) bool {
        return self == .hostile_world;
    }
};

/// Which side of the conflict the instigator takes.
pub const Side = contract.ConflictSide;

/// The kinds every offensive conflict's defender posts (decision D3:
/// relief, security and riot duty), whatever its template.
pub const defender_kinds = [_]contract.ContractKind{ .relief_duty, .security_duty, .riot_duty };

/// The kinds a standing row may post: §E's garrison and cadre.
pub fn standingKind(kind: contract.ContractKind) bool {
    return kind == .garrison_duty or kind == .cadre_duty;
}

/// Whether a row may open a threat against a garrisoned or trained world
/// (docs/p5d-conflict-world-design.md §E "Threat emergence": "a pirate
/// organization ... or an NPC company hired by a personage with a grudge
/// against the ruler"; decision Q3): an `opening` row whose instigator is a
/// pirate or that targets a grudge seat. The one quiet-threat template
/// rule; `sim/politics.zig` reads it. Pure.
pub fn quietThreat(row: *const Row) bool {
    return row.family == .opening and (row.pirate or row.target == .grudge_seat);
}

/// The placeholders a cause sentence may hold: the instigator's and the
/// target personage's title and name, the world's name, and the two sides'
/// faction names.
pub const Placeholder = enum { instigator, target, world, aggressor, defender };

pub const Row = struct {
    /// Stable key a save stores in `conflict.template_key`; never renamed.
    key: []const u8,
    /// Short display label, such as "Border grab".
    name: []const u8,
    family: Family,
    /// The instigator holds one of these roles…
    instigator_roles: []const personage.Role,
    /// …and at least one of these motives.
    motives: []const personage.Motive,
    /// The instigator's faction is the catch-all pirate bucket when true,
    /// and any other faction when false.
    pirate: bool,
    target: TargetRule,
    /// The target world's least industry; 0 for every rule but
    /// `hostile_world`.
    min_industry: u8,
    instigator_side: Side,
    /// The kind whose `opfor.zon` row sizes the strike force; null for a
    /// `standing` row, which has none.
    strike_kind: ?contract.ContractKind,
    /// The kinds of position the row's poster offers (decision F3): an
    /// `opening` row's aggressor, a `standing` row's defender. An
    /// `opening` row's defender posts `defender_kinds`.
    position_kinds: []const contract.ContractKind,
    /// Relative draw weight, before the instigator's ambition.
    weight: u32,
    /// One sentence; `{…}` holds a `Placeholder` name.
    cause: []const u8,
    /// Whether an `aggressor_won` resolution deposes the defender personage
    /// when it is the world's active ruler (decisions N1, N2). Never set on
    /// a `standing` row.
    deposes: bool = false,
};

/// What an intrigue does, each one rule owner in `sim/intrigue.zig`
/// (decision N7).
pub const IntrigueEffect = enum {
    /// The subject ruler swears a grudge against the object ruler.
    swear_grudge,
    /// Two rulers become allies.
    form_alliance,
    /// Two allied rulers end their alliance.
    break_alliance,
    /// A faction leader deposes a vassal governor of low loyalty, and a
    /// successor is seated.
    depose_vassal,

    /// The one role a subject of this effect may hold: a leader removes a
    /// governor, every other effect joins two rulers.
    pub fn subjectRole(self: IntrigueEffect) personage.Role {
        return switch (self) {
            .depose_vassal => .faction_leader,
            .swear_grudge, .form_alliance, .break_alliance => .planetary_ruler,
        };
    }
};

/// One `intrigue` template (§K "One event architecture"; decision N7).
pub const IntrigueRow = struct {
    /// Stable key a save stores in `intrigue.template_key`; never renamed,
    /// and never a key of `events` or `beats`.
    key: []const u8,
    /// Short display label, such as "Grudge sworn".
    name: []const u8,
    effect: IntrigueEffect,
    /// The subject holds one of these roles…
    subject_roles: []const personage.Role,
    /// …and at least one of these motives.
    motives: []const personage.Motive,
    /// Relative draw weight, before the subject's ambition.
    weight: u32,
    /// One sentence; `{instigator}` is the subject, `{target}` the object
    /// and `{world}` the record's world; no other placeholder.
    sentence: []const u8,
};

/// What a beat does to the force of the side it names (decision B3). A
/// side's force is the aggressor's `strike_force` or the defender's
/// `local_force`; `conflict.beatApplicable` and `conflict.applyBeat` own the
/// rule.
pub const BeatEffect = enum {
    /// The side's force gains one lance.
    reinforce,
    /// The side's force loses one lance.
    attrit,
    /// One lance of the side's force goes over to the other side's.
    defect,
};

/// One `beat` template (§K "One event architecture"; decisions B3, B4).
pub const BeatRow = struct {
    /// Stable key a save stores in `conflict_beat.template_key`; never
    /// renamed, and never a key of `events`.
    key: []const u8,
    /// Short display label, such as "Reinforcements land".
    name: []const u8,
    effect: BeatEffect,
    /// The side whose force the effect changes.
    side: Side,
    /// Relative draw weight among the rows applicable on a beat day.
    weight: u32,
    /// One sentence; `{…}` holds a `Placeholder` name, as a cause does.
    sentence: []const u8,
};

pub const Table = struct {
    events: []const Row,
    beats: []const BeatRow,
    intrigues: []const IntrigueRow,
};

pub const table: Table = @import("political_events_zon");

/// The row with this key, or null. The row lives in static table memory.
pub fn find(key: []const u8) ?*const Row {
    for (table.events) |*row| {
        if (std.mem.eql(u8, row.key, key)) return row;
    }
    return null;
}

/// The `beat` row with this key, or null. The row lives in static table
/// memory.
pub fn findBeat(key: []const u8) ?*const BeatRow {
    for (table.beats) |*row| {
        if (std.mem.eql(u8, row.key, key)) return row;
    }
    return null;
}

/// The `intrigue` row with this key, or null. The row lives in static table
/// memory.
pub fn findIntrigue(key: []const u8) ?*const IntrigueRow {
    for (table.intrigues) |*row| {
        if (std.mem.eql(u8, row.key, key)) return row;
    }
    return null;
}

/// Whether an intrigue sentence may hold `ph` (decision N7): the subject,
/// the object and the world; an intrigue has no sides.
pub fn intriguePlaceholder(ph: Placeholder) bool {
    return switch (ph) {
        .instigator, .target, .world => true,
        .aggressor, .defender => false,
    };
}

/// One piece of a cause sentence: literal text or a placeholder.
pub const CausePart = union(enum) {
    text: []const u8,
    placeholder: Placeholder,
};

/// Splits a cause sentence into its literal and placeholder parts in order.
pub const CauseParts = struct {
    rest: []const u8,

    pub fn init(cause: []const u8) CauseParts {
        return .{ .rest = cause };
    }

    /// The next part; `error.UnknownPlaceholder` for a `{…}` that names no
    /// `Placeholder` or never closes.
    pub fn next(self: *CauseParts) error{UnknownPlaceholder}!?CausePart {
        if (self.rest.len == 0) return null;
        const open = std.mem.indexOfScalar(u8, self.rest, '{') orelse {
            defer self.rest = "";
            return .{ .text = self.rest };
        };
        if (open > 0) {
            defer self.rest = self.rest[open..];
            return .{ .text = self.rest[0..open] };
        }
        const close = std.mem.indexOfScalar(u8, self.rest, '}') orelse return error.UnknownPlaceholder;
        const name = self.rest[1..close];
        self.rest = self.rest[close + 1 ..];
        return .{ .placeholder = std.meta.stringToEnum(Placeholder, name) orelse return error.UnknownPlaceholder };
    }
};

fn keyShaped(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_')) return false;
    return true;
}

fn hasOpforRow(kind: contract.ContractKind) bool {
    for (opfor.table.by_kind) |r| if (std.mem.eql(u8, r.kind, @tagName(kind))) return true;
    return false;
}

// A broken row fails the build with the table's name (rule 58). Markup
// safety of names and cause text is checked where the sim reads the table
// (`sim/politics.zig`).
comptime {
    @setEvalBranchQuota(1_000_000);
    const file = "data/tables/political_events.zon: ";
    if (table.events.len == 0) @compileError(file ++ "the table holds no template");
    var total: u64 = 0;
    for (table.events, 0..) |row, i| {
        const k = row.key;
        if (!keyShaped(k)) @compileError(file ++ "a key is empty or not lowercase [a-z0-9_]: '" ++ k ++ "'");
        for (table.events[0..i]) |earlier| {
            if (std.mem.eql(u8, k, earlier.key)) @compileError(file ++ "duplicate key: " ++ k);
        }
        if (row.instigator_roles.len == 0) @compileError(file ++ "no instigator role: " ++ k);
        if (row.motives.len == 0) @compileError(file ++ "no motive: " ++ k);
        if (row.min_industry != 0 and !row.target.industryGated()) @compileError(file ++ "min_industry is set on a rule other than hostile_world: " ++ k);
        if (row.position_kinds.len == 0) @compileError(file ++ "no position kind: " ++ k);
        switch (row.family) {
            .opening => {
                const strike = row.strike_kind orelse @compileError(file ++ "an opening row names no strike_kind: " ++ k);
                if (!hasOpforRow(strike)) @compileError(file ++ "strike_kind has no opfor.zon row: " ++ k);
            },
            .standing => {
                if (row.strike_kind != null) @compileError(file ++ "a standing row names a strike_kind: " ++ k);
                if (row.deposes) @compileError(file ++ "a standing row deposes: " ++ k);
                for (row.position_kinds) |kind| {
                    if (!standingKind(kind)) @compileError(file ++ "a standing row posts a kind other than garrison_duty or cadre_duty: " ++ k);
                }
                if (row.target != .own_seat) @compileError(file ++ "a standing row targets a world other than own_seat: " ++ k);
                var cause_parts = CauseParts.init(row.cause);
                while (cause_parts.next() catch @compileError(file ++ "a cause holds an unknown placeholder: " ++ k)) |part| switch (part) {
                    .placeholder => |ph| if (ph == .aggressor) @compileError(file ++ "a standing row's cause names {aggressor}: " ++ k),
                    .text => {},
                };
            },
            .beat, .resolution, .intrigue => @compileError(file ++ "only the opening and standing families are accepted: " ++ k),
        }
        if (row.weight == 0) @compileError(file ++ "weight must be positive: " ++ k);
        total += row.weight;
        if (row.name.len == 0) @compileError(file ++ "empty name: " ++ k);
        if (row.cause.len == 0) @compileError(file ++ "empty cause: " ++ k);
        var parts = CauseParts.init(row.cause);
        while (parts.next() catch @compileError(file ++ "a cause holds an unknown placeholder: " ++ k)) |_| {}
        const side_wanted: Side = if (row.target == .own_seat) .defender else .aggressor;
        if (row.instigator_side != side_wanted)
            @compileError(file ++ "own_seat rows take the defender side and every other row the aggressor side: " ++ k);
    }
    if (total == 0) @compileError(file ++ "the total weight is zero");
    // The beats: keys unique across both lists, and a `reinforce` and an
    // `attrit` row for each side, so every beat day has an applicable row
    // (`conflict.beatApplicable`: a force of 1..255 lances can always gain
    // or lose one).
    var reinforce = [_]bool{false} ** 2;
    var attrit = [_]bool{false} ** 2;
    for (table.beats, 0..) |row, i| {
        const k = row.key;
        if (!keyShaped(k)) @compileError(file ++ "a beat key is empty or not lowercase [a-z0-9_]: '" ++ k ++ "'");
        for (table.beats[0..i]) |earlier| {
            if (std.mem.eql(u8, k, earlier.key)) @compileError(file ++ "duplicate key: " ++ k);
        }
        for (table.events) |event| {
            if (std.mem.eql(u8, k, event.key)) @compileError(file ++ "a beat key is also an event key: " ++ k);
        }
        if (row.weight == 0) @compileError(file ++ "weight must be positive: " ++ k);
        if (row.name.len == 0) @compileError(file ++ "empty name: " ++ k);
        if (row.sentence.len == 0) @compileError(file ++ "empty sentence: " ++ k);
        var parts = CauseParts.init(row.sentence);
        while (parts.next() catch @compileError(file ++ "a sentence holds an unknown placeholder: " ++ k)) |_| {}
        switch (row.effect) {
            .reinforce => reinforce[@intFromEnum(row.side)] = true,
            .attrit => attrit[@intFromEnum(row.side)] = true,
            .defect => {},
        }
    }
    for (std.enums.values(Side)) |side| {
        if (!reinforce[@intFromEnum(side)]) @compileError(file ++ "no reinforce beat for the " ++ @tagName(side));
        if (!attrit[@intFromEnum(side)]) @compileError(file ++ "no attrit beat for the " ++ @tagName(side));
    }
    // The intrigues (decision N7): keys unique across every list, each row
    // usable by its effect, and sentences that name only an intrigue's own
    // placeholders.
    for (table.intrigues, 0..) |row, i| {
        const k = row.key;
        if (!keyShaped(k)) @compileError(file ++ "an intrigue key is empty or not lowercase [a-z0-9_]: '" ++ k ++ "'");
        for (table.intrigues[0..i]) |earlier| {
            if (std.mem.eql(u8, k, earlier.key)) @compileError(file ++ "duplicate key: " ++ k);
        }
        for (table.events) |event| {
            if (std.mem.eql(u8, k, event.key)) @compileError(file ++ "an intrigue key is also an event key: " ++ k);
        }
        for (table.beats) |beat| {
            if (std.mem.eql(u8, k, beat.key)) @compileError(file ++ "an intrigue key is also a beat key: " ++ k);
        }
        if (row.subject_roles.len == 0) @compileError(file ++ "no subject role: " ++ k);
        if (row.motives.len == 0) @compileError(file ++ "no motive: " ++ k);
        for (row.subject_roles) |role| {
            if (role != row.effect.subjectRole()) @compileError(file ++ "a subject role its effect cannot use: " ++ k);
        }
        if (row.weight == 0) @compileError(file ++ "weight must be positive: " ++ k);
        if (row.name.len == 0) @compileError(file ++ "empty name: " ++ k);
        if (row.sentence.len == 0) @compileError(file ++ "empty sentence: " ++ k);
        var parts = CauseParts.init(row.sentence);
        while (parts.next() catch @compileError(file ++ "a sentence holds an unknown placeholder: " ++ k)) |part| switch (part) {
            .placeholder => |ph| if (!intriguePlaceholder(ph)) @compileError(file ++ "an intrigue sentence names a side: " ++ k),
            .text => {},
        };
    }
}

test "the stock table holds both families, and every ruler's motives meet a standing row of its pirate kind" {
    var opening: usize = 0;
    var standing: usize = 0;
    for (table.events) |row| switch (row.family) {
        .opening => opening += 1,
        .standing => standing += 1,
        else => unreachable,
    };
    try std.testing.expect(opening > 0 and standing > 0);
    // Every motive a ruler may hold is named by a non-pirate standing row
    // and by a pirate one, so no hiring world is left without a standing
    // need (`sim/politics.zig` reads this).
    for (std.enums.values(personage.Motive)) |m| for ([_]bool{ false, true }) |pirate| {
        const met = for (table.events) |row| {
            if (row.family != .standing or row.pirate != pirate) continue;
            const has_role = std.mem.indexOfScalar(personage.Role, row.instigator_roles, .planetary_ruler) != null;
            if (has_role and std.mem.indexOfScalar(personage.Motive, row.motives, m) != null) break true;
        } else false;
        try std.testing.expect(met);
    };
}

test "the quiet-threat templates are the opening rows of a pirate or against a grudge seat, and the stock table holds one of each" {
    // Decision Q3.
    var pirate = false;
    var grudge = false;
    for (table.events) |*row| {
        const want = row.family == .opening and (row.pirate or row.target == .grudge_seat);
        try std.testing.expectEqual(want, quietThreat(row));
        pirate = pirate or (quietThreat(row) and row.pirate);
        grudge = grudge or (quietThreat(row) and row.target == .grudge_seat);
    }
    try std.testing.expect(pirate and grudge);
    try std.testing.expect(quietThreat(find("pirate_predation").?));
    try std.testing.expect(quietThreat(find("grudge_strike").?));
    try std.testing.expect(!quietThreat(find("border_grab").?));
    // A standing row is never a threat, its pirate's included.
    try std.testing.expect(!quietThreat(find("den_guard").?));
}

test "every stock row is found by its key, and its cause splits into known parts" {
    for (table.events) |*row| {
        try std.testing.expectEqual(row, find(row.key).?);
        var parts = CauseParts.init(row.cause);
        var n: usize = 0;
        while (try parts.next()) |_| n += 1;
        try std.testing.expect(n > 0);
    }
    try std.testing.expect(find("nosuchkey") == null);
}

test "every stock beat is found by its key and no event shares one, each side has a reinforce and an attrit row, and the stock rows are decision B4's" {
    var reinforce = [_]bool{false} ** 2;
    var attrit = [_]bool{false} ** 2;
    for (table.beats) |*row| {
        try std.testing.expectEqual(row, findBeat(row.key).?);
        try std.testing.expectEqual(@as(?*const Row, null), find(row.key));
        var parts = CauseParts.init(row.sentence);
        while (try parts.next()) |_| {}
        if (row.effect == .reinforce) reinforce[@intFromEnum(row.side)] = true;
        if (row.effect == .attrit) attrit[@intFromEnum(row.side)] = true;
    }
    try std.testing.expect(reinforce[0] and reinforce[1] and attrit[0] and attrit[1]);
    try std.testing.expectEqual(@as(?*const BeatRow, null), findBeat("border_grab"));
    // Decision B4's six rows, weight 10 each.
    const Want = struct { key: []const u8, effect: BeatEffect, side: Side };
    const want = [_]Want{
        .{ .key = "reinforcements_land", .effect = .reinforce, .side = .aggressor },
        .{ .key = "garrison_reinforced", .effect = .reinforce, .side = .defender },
        .{ .key = "supply_lines_cut", .effect = .attrit, .side = .aggressor },
        .{ .key = "garrison_losses", .effect = .attrit, .side = .defender },
        .{ .key = "garrison_turncoats", .effect = .defect, .side = .defender },
        .{ .key = "aggressor_deserters", .effect = .defect, .side = .aggressor },
    };
    try std.testing.expectEqual(want.len, table.beats.len);
    for (want) |w| {
        const row = findBeat(w.key).?;
        try std.testing.expectEqual(w.effect, row.effect);
        try std.testing.expectEqual(w.side, row.side);
        try std.testing.expectEqual(@as(u32, 10), row.weight);
    }
}

test "the stock deposing rows are decision N2's seizures and claims, and no raid or standing row deposes" {
    const deposing = [_][]const u8{ "border_grab", "industrial_seizure", "secession_revolt", "sponsored_unrest", "dynastic_claim" };
    var n: usize = 0;
    for (table.events) |*row| {
        const want = for (deposing) |key| {
            if (std.mem.eql(u8, key, row.key)) break true;
        } else false;
        errdefer std.debug.print("row {s}\n", .{row.key});
        try std.testing.expectEqual(want, row.deposes);
        if (row.deposes) {
            n += 1;
            try std.testing.expectEqual(Family.opening, row.family);
            try std.testing.expect(row.strike_kind.? == .planetary_assault or row.strike_kind.? == .guerrilla_warfare);
        }
    }
    try std.testing.expectEqual(deposing.len, n);
}

test "the stock intrigues are decision N7's four rows, each found by its key, its subject role its effect's and its sentence an intrigue's" {
    const Want = struct { key: []const u8, effect: IntrigueEffect, role: personage.Role, motives: []const personage.Motive, sentence: []const u8 };
    const want = [_]Want{
        .{ .key = "grudge_sworn", .effect = .swear_grudge, .role = .planetary_ruler, .motives = &.{ .revenge, .honor, .ambition }, .sentence = "{instigator} swears a grudge against {target}." },
        .{ .key = "marriage_pact", .effect = .form_alliance, .role = .planetary_ruler, .motives = &.{ .dynastic_security, .ambition }, .sentence = "{instigator} seals a marriage pact with {target}." },
        .{ .key = "alliance_broken", .effect = .break_alliance, .role = .planetary_ruler, .motives = &.{ .ambition, .expansion, .survival }, .sentence = "{instigator} breaks the alliance with {target}." },
        .{ .key = "governor_removed", .effect = .depose_vassal, .role = .faction_leader, .motives = &.{ .dynastic_security, .reform, .survival }, .sentence = "{instigator} removes {target} from the rule of {world}." },
    };
    try std.testing.expectEqual(want.len, table.intrigues.len);
    for (want, table.intrigues) |w, *row| {
        try std.testing.expectEqualStrings(w.key, row.key);
        try std.testing.expectEqual(row, findIntrigue(w.key).?);
        try std.testing.expectEqual(w.effect, row.effect);
        try std.testing.expectEqualSlices(personage.Role, &.{w.role}, row.subject_roles);
        try std.testing.expectEqual(w.role, row.effect.subjectRole());
        try std.testing.expectEqualSlices(personage.Motive, w.motives, row.motives);
        try std.testing.expectEqual(@as(u32, 10), row.weight);
        try std.testing.expectEqualStrings(w.sentence, row.sentence);
        try std.testing.expectEqual(@as(?*const Row, null), find(row.key));
        try std.testing.expectEqual(@as(?*const BeatRow, null), findBeat(row.key));
        var parts = CauseParts.init(row.sentence);
        while (try parts.next()) |part| switch (part) {
            .placeholder => |ph| try std.testing.expect(intriguePlaceholder(ph)),
            .text => {},
        };
    }
    try std.testing.expectEqual(@as(?*const IntrigueRow, null), findIntrigue("border_grab"));
    try std.testing.expect(!intriguePlaceholder(.aggressor) and !intriguePlaceholder(.defender));
}

test "a cause splits into text and placeholders, and refuses an unknown or unclosed one" {
    var parts = CauseParts.init("{instigator} covets {world}.");
    try std.testing.expectEqual(Placeholder.instigator, (try parts.next()).?.placeholder);
    try std.testing.expectEqualStrings(" covets ", (try parts.next()).?.text);
    try std.testing.expectEqual(Placeholder.world, (try parts.next()).?.placeholder);
    try std.testing.expectEqualStrings(".", (try parts.next()).?.text);
    try std.testing.expectEqual(@as(?CausePart, null), try parts.next());
    var unknown = CauseParts.init("a {nobody} b");
    _ = try unknown.next();
    try std.testing.expectError(error.UnknownPlaceholder, unknown.next());
    var unclosed = CauseParts.init("{world");
    try std.testing.expectError(error.UnknownPlaceholder, unclosed.next());
}
