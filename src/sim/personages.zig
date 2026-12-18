//! World personages at campaign creation (docs/p5d-conflict-world-design.md
//! §B, P5d.1a, P5d.1d): one planetary ruler per hiring world and one leader
//! per leader-bearing faction, each the `personages.zon` row whose era
//! window holds the start year or else a procedural draw, plus every other
//! in-window data row. In play (P5d.1n.2): a ruler's deposition and its
//! procedural successor (decisions N1, N3, N13), and the player's standing
//! with each personage (decision N5). And the load-time check that a
//! campaign holds exactly such a set.
//! No MekHQ counterpart: MekHQ has no persistent political figures
//! (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const planet = @import("../domain/planet.zig");
const faction = @import("../domain/faction.zig");
const personage = @import("../domain/personage.zig");
const personage_data = @import("../domain/personage_data.zig");
const personage_gen = @import("../gen/personage_gen.zig");
const names = @import("../gen/person_gen.zig").names;
const personage_relations = @import("personage_relations.zig");
const table = @import("table.zig");
const rng_mod = @import("rng.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;

/// Rulers seeded: one per world `personage.worldHasRuler` accepts.
pub const ruler_count: usize = blk: {
    @setEvalBranchQuota(200_000);
    var n: usize = 0;
    for (planet.catalog) |*world| {
        if (personage.worldHasRuler(world)) n += 1;
    }
    break :blk n;
};

/// Leaders seeded: one per faction `personage.factionHasLeader` accepts.
pub const leader_count: usize = blk: {
    @setEvalBranchQuota(20_000);
    var n: usize = 0;
    for (faction.table) |*f| {
        if (personage.factionHasLeader(f)) n += 1;
    }
    break :blk n;
};

/// Ruler and leader seats: every campaign with a commander fills each once.
pub const seed_count = ruler_count + leader_count;

/// Data rows whose role holds no ruler or leader seat; a campaign seats
/// those in its start year's window in addition to the seats.
pub const extra_row_count: usize = blk: {
    var n: usize = 0;
    for (personage_data.table.rows) |row| {
        if (!holdsSeat(row.role)) n += 1;
    }
    break :blk n;
};

/// The most personages a new campaign seats (`Seeding`): every seat and
/// every extra row. Successors seated at a deposition (decisions N1, N3)
/// come in addition, so a campaign in play may hold more.
pub const max_count = seed_count + extra_row_count;

/// Whether a role fills a ruler or leader seat that a procedural draw
/// fills when no data row does.
fn holdsSeat(role: personage.Role) bool {
    return switch (role) {
        .planetary_ruler, .faction_leader => true,
        .heir, .family, .intelligence_chief => false,
    };
}

// Every build checks what the data table shares with the procedural
// generator and the display (rules 33, 58, 80): names and titles are
// markup-safe, no data full name is one the names.zon pools can draw, no
// two data rows share a full name, and the pools cover every seat a
// procedural draw may fill.
comptime {
    @setEvalBranchQuota(2_000_000);
    if (seed_count > personage_gen.name_space)
        @compileError("data/tables/names.zon: first × last names are fewer than the personages seeded; every personage needs a distinct name");
    const file = "data/tables/personages.zon: ";
    for (personage_data.table.rows, 0..) |row, i| {
        for ([_][]const u8{ row.first_name, row.last_name, row.title }) |text| {
            if (!table.markupSafe(text)) @compileError(file ++ "a name or title is not markup-safe: " ++ row.key);
        }
        if (inPool(names.first, row.first_name) and inPool(names.last, row.last_name))
            @compileError(file ++ "the names.zon pools can draw this full name: " ++ row.key);
        for (personage_data.table.rows[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.first_name, row.first_name) and std.mem.eql(u8, earlier.last_name, row.last_name))
                @compileError(file ++ "two rows share a full name: " ++ earlier.key ++ ", " ++ row.key);
        }
    }
}

fn inPool(pool: []const []const u8, name: []const u8) bool {
    for (pool) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

/// How many personages a campaign starting in `start_year` seats: every
/// seat, and every extra data row whose window holds the year.
pub fn seatedCount(start_year: u16) usize {
    var n: usize = seed_count;
    for (personage_data.table.rows) |*row| {
        if (!holdsSeat(row.role) and personage_data.inWindow(row, start_year)) n += 1;
    }
    return n;
}

/// Every personage of a new campaign and their relations, drawn and with
/// `personages` and `personage_relations` capacity reserved, but not yet on
/// the books. `deinit` releases it, committed or not.
pub const Seeding = struct {
    /// The first `len` entries are the personages, in ID order.
    rows: [max_count]personage.Personage,
    len: usize,
    /// `personage_relations.generate`'s rows, in operation scratch memory
    /// (rule 78).
    relations: []personage.Relation,
    /// `next_personage_id` before and after the seeded IDs.
    first_id: u32,
    next_id: u32,
    /// The `.politics` stream after every draw.
    politics: std.Random.DefaultPrng,

    pub fn deinit(self: *const Seeding, gs: *GameState) void {
        gs.scratch().free(self.relations);
    }

    /// The seated personages, in ID order.
    pub fn seated(self: *const Seeding) []const personage.Personage {
        return self.rows[0..self.len];
    }

    /// Seat `p`, whose id is `next_id`, and advance `next_id`.
    fn append(self: *Seeding, p: personage.Personage) void {
        std.debug.assert(@intFromEnum(p.id) == self.next_id);
        self.rows[self.len] = p;
        self.len += 1;
        self.next_id += 1;
    }
};

/// Seat every personage of a campaign starting in `start_year`, draw their
/// relations, and reserve room for them; `commitSeeding` puts them on the
/// books. Nothing in `gs` changes except `personages` and
/// `personage_relations` capacity, so campaign creation prepares this
/// before its first mutation and commits it after its last fallible step.
///
/// Seating order: one ruler per hiring world in `planets.zon` catalogue
/// order, then one leader per leader-bearing faction in `factions.zon`
/// order, each the data row for that seat whose window holds `start_year`
/// (`personage_data.inWindow`) or else a procedural row drawing
/// `personage_gen.generate`'s sequence on `.politics`; then every other
/// in-window data row in `personages.zon` order; then, after the last
/// personage, `personage_relations.generate`'s sequence. IDs follow that
/// order from `next_personage_id`. A start year no data row's window holds
/// draws, seats and numbers exactly the procedural set. A change to this
/// order changes every campaign and needs a deliberate re-pin.
///
/// `CorruptSave` when the ID counter cannot hold the seeded IDs;
/// `OutOfMemory` when a relation allocation or a reservation fails.
pub fn prepareSeeding(gs: *GameState, start_year: u16) error{ CorruptSave, OutOfMemory }!Seeding {
    if (gs.next_personage_id > std.math.maxInt(u32) - seatedCount(start_year)) return error.CorruptSave;

    var rng_copy = gs.rng;
    var name_buf: [seed_count]u32 = undefined;
    var drawn = personage_gen.NameDraw.init(&name_buf);
    var s: Seeding = .{ .rows = undefined, .len = 0, .relations = &.{}, .first_id = gs.next_personage_id, .next_id = gs.next_personage_id, .politics = undefined };
    for (planet.catalog) |*world| {
        if (!personage.worldHasRuler(world)) continue;
        s.append(if (dataRowFor(.planetary_ruler, world.key, start_year)) |row|
            fromData(row, @enumFromInt(s.next_id))
        else
            procedural(&rng_copy, &drawn, @enumFromInt(s.next_id), .planetary_ruler, world.faction, world.key));
    }
    for (faction.table) |*f| {
        if (!personage.factionHasLeader(f)) continue;
        s.append(if (dataRowFor(.faction_leader, f.key, start_year)) |row|
            fromData(row, @enumFromInt(s.next_id))
        else
            procedural(&rng_copy, &drawn, @enumFromInt(s.next_id), .faction_leader, f.key, f.capital));
    }
    for (personage_data.table.rows) |*row| {
        if (holdsSeat(row.role) or !personage_data.inWindow(row, start_year)) continue;
        s.append(fromData(row, @enumFromInt(s.next_id)));
    }
    std.debug.assert(s.len == seatedCount(start_year));
    s.relations = try personage_relations.generate(gs.scratch(), &rng_copy, s.seated());
    errdefer s.deinit(gs);
    s.politics = rng_copy.prngs[@intFromEnum(rng_mod.Stream.politics)];

    try gs.personages.ensureUnusedCapacity(gs.allocator(), s.len);
    try gs.personage_relations.ensureUnusedCapacity(gs.allocator(), s.relations.len);
    return s;
}

/// Put a prepared seeding on the books: the rows and their relations, then
/// `next_personage_id` and the `.politics` stream. Infallible. Steps
/// between preparing and committing may draw other streams but must leave
/// `.politics`, `next_personage_id`, `personages` and `personage_relations`
/// alone.
pub fn commitSeeding(gs: *GameState, s: *const Seeding) void {
    std.debug.assert(gs.next_personage_id == s.first_id and gs.personages.count() == 0 and gs.personage_relations.items.len == 0);
    for (s.seated()) |p| gs.personages.putAssumeCapacity(p.id, p);
    gs.personage_relations.appendSliceAssumeCapacity(s.relations);
    gs.next_personage_id = s.next_id;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = s.politics;
}

/// Seat the personages of a campaign whose commander already exists, as
/// `create_commander` does, for the clock's year as its start year. Tests
/// only.
pub fn seedForTest(gs: *GameState) error{ CorruptSave, OutOfMemory }!void {
    std.debug.assert(@import("builtin").is_test);
    const s = try prepareSeeding(gs, gs.clock.date.year);
    defer s.deinit(gs);
    commitSeeding(gs, &s);
}

/// The data row of `role` for one seat — a ruler's world or a leader's
/// faction — whose window holds `start_year`, or null. The build allows at
/// most one per seat among overlapping windows.
fn dataRowFor(role: personage.Role, seat_key: []const u8, start_year: u16) ?*const personage_data.Row {
    for (personage_data.table.rows) |*row| {
        if (row.role != role or !personage_data.inWindow(row, start_year)) continue;
        const key = if (role == .planetary_ruler) row.seat_planet_key else row.faction_key;
        if (std.mem.eql(u8, key, seat_key)) return row;
    }
    return null;
}

/// One data row as a personage; every string is static table memory.
fn fromData(row: *const personage_data.Row, id: types.PersonageId) personage.Personage {
    return .{
        .id = id,
        .role = row.role,
        .first_name = row.first_name,
        .last_name = row.last_name,
        .faction_key = row.faction_key,
        .seat_planet_key = row.seat_planet_key,
        .motives = personage_data.motiveSet(row),
        .ambition = row.ambition,
        .provenance = row.provenance,
        .generator_version = 0,
        .key = row.key,
        .family_key = row.family_key,
    };
}

/// One procedural row; every string is static catalogue or names-table memory.
fn procedural(rng: *rng_mod.Rng, drawn: *personage_gen.NameDraw, id: types.PersonageId, role: personage.Role, faction_key: []const u8, seat: []const u8) personage.Personage {
    const g = personage_gen.generate(rng, .politics, drawn);
    return .{
        .id = id,
        .role = role,
        .first_name = g.first,
        .last_name = g.last,
        .faction_key = faction_key,
        .seat_planet_key = seat,
        .motives = g.motives,
        .ambition = g.ambition,
        .provenance = .procedural,
        .generator_version = personage_gen.version,
        .key = "",
        .family_key = "",
    };
}

/// Whether a keyed personage holds exactly its data row's identity and
/// character: role, names, faction, seat, family, motives, ambition and
/// provenance.
fn matchesData(p: *const personage.Personage, row: *const personage_data.Row) bool {
    return p.role == row.role and p.provenance == row.provenance and p.ambition == row.ambition and
        p.motives.eql(personage_data.motiveSet(row)) and
        std.mem.eql(u8, p.first_name, row.first_name) and std.mem.eql(u8, p.last_name, row.last_name) and
        std.mem.eql(u8, p.faction_key, row.faction_key) and std.mem.eql(u8, p.seat_planet_key, row.seat_planet_key) and
        std.mem.eql(u8, p.family_key, row.family_key);
}

/// A loaded campaign's personages are a seated set and its deposed rulers
/// (rule 47; docs/p5d-conflict-world-design.md §J "dangling refs"):
/// every key and seat resolves, a ruler sits on a hiring world of its own
/// faction, a leader on its leader-bearing faction's capital, no world or
/// faction has two active ones, every character value is in range, and a
/// campaign with a commander covers every world and faction with an active
/// one while one without holds none. A procedural row has no key or family,
/// `generator_version` `personage_gen.version`, and a ruler or leader role;
/// a keyed row names a `personages.zon` row no other personage names,
/// matches it (`matchesData`), and has `generator_version` 0. A deposed
/// personage is a planetary ruler with a deposition day not after today; an
/// active one has none (decisions N6, N13). Ids ascend in map order
/// (successors take the next id). Every standing entry names a loaded
/// personage and lies within `types.standing_max` of 0 (decision N5). Which
/// data rows a campaign holds is not checked: the start year is not saved.
/// Where each deposition came from is `intrigue.validate`'s. `CorruptSave`
/// otherwise.
pub fn validate(gs: *const GameState) error{CorruptSave}!void {
    if (gs.commander == null and gs.personages.count() > 0) return error.CorruptSave;
    var ruled = [_]bool{false} ** planet.catalog.len;
    var led = [_]bool{false} ** faction.table.len;
    var keyed = [_]bool{false} ** personage_data.table.rows.len;
    var previous: u32 = 0;
    var it = gs.personages.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (p.id != entry.key_ptr.* or p.id == .none) return error.CorruptSave;
        if (@intFromEnum(p.id) <= previous) return error.CorruptSave;
        previous = @intFromEnum(p.id);
        switch (p.status) {
            .active => if (p.deposed_day != null) return error.CorruptSave,
            .deposed => {
                const day = p.deposed_day orelse return error.CorruptSave;
                if (p.role != .planetary_ruler or day > gs.clock.day_index) return error.CorruptSave;
            },
        }
        if (p.first_name.len == 0 or p.last_name.len == 0) return error.CorruptSave;
        if (!table.markupSafe(p.first_name) or !table.markupSafe(p.last_name)) return error.CorruptSave;
        if (!personage.motivesValid(p.motives) or p.ambition > tuning.politics.ambition_max) return error.CorruptSave;
        if (p.key.len == 0) {
            if (p.provenance != .procedural or p.generator_version != personage_gen.version) return error.CorruptSave;
            if (p.family_key.len != 0 or !holdsSeat(p.role)) return error.CorruptSave;
        } else {
            const at = dataIndex(p.key) orelse return error.CorruptSave;
            if (keyed[at]) return error.CorruptSave;
            keyed[at] = true;
            if (p.provenance == .procedural or p.generator_version != 0) return error.CorruptSave;
            if (!matchesData(p, &personage_data.table.rows[at])) return error.CorruptSave;
        }
        switch (p.role) {
            .planetary_ruler => {
                const at = worldIndex(p.seat_planet_key) orelse return error.CorruptSave;
                const world = &planet.catalog[at];
                if (!personage.worldHasRuler(world) or !std.mem.eql(u8, p.faction_key, world.faction)) return error.CorruptSave;
                if (personage.active(p)) {
                    if (ruled[at]) return error.CorruptSave;
                    ruled[at] = true;
                }
            },
            .faction_leader => {
                const at = factionIndex(p.faction_key) orelse return error.CorruptSave;
                const f = &faction.table[at];
                if (!personage.factionHasLeader(f) or !std.mem.eql(u8, p.seat_planet_key, f.capital)) return error.CorruptSave;
                if (led[at]) return error.CorruptSave;
                led[at] = true;
            },
            // A keyed row's seat and faction are its data row's, which the
            // build resolves.
            .heir, .family, .intelligence_chief => {},
        }
    }
    for (gs.personage_standing.keys(), gs.personage_standing.values()) |id, value| {
        if (!gs.personages.contains(id) or value < -types.standing_max or value > types.standing_max) return error.CorruptSave;
    }
    if (gs.commander == null) return;
    for (planet.catalog, ruled) |*world, has| if (personage.worldHasRuler(world) and !has) return error.CorruptSave;
    for (faction.table, led) |*f, has| if (personage.factionHasLeader(f) and !has) return error.CorruptSave;
}

// ---------------------------------------------------------------- deposition

/// One deposition, prepared (decisions N1, N3, N7): the ruler deposed, the
/// day, and the procedural successor seated on its world under the next
/// `PersonageId`. The successor's liege is in the batch's relation changes.
pub const Succession = struct {
    deposed: types.PersonageId,
    day: u32,
    successor: personage.Personage,
};

/// Depositions prepared against the campaign as it stands, in order,
/// committed together. Its list lives in the scratch allocator the
/// preparation passes; `deinit` releases it, committed or not.
pub const Successions = struct {
    items: std.ArrayListUnmanaged(Succession) = .empty,

    pub fn deinit(self: *Successions, alloc: std.mem.Allocator) void {
        self.items.deinit(alloc);
    }

    /// Whether `id` is deposed in this batch.
    pub fn holds(self: *const Successions, id: types.PersonageId) bool {
        for (self.items.items) |s| if (s.deposed == id) return true;
        return false;
    }
};

/// Prepare ruler `deposed`'s deposition on `day` and seat its successor
/// (decisions N1, N3, N7; docs/p5d-conflict-world-design.md §B, §C): a
/// procedural planetary ruler of its world's faction on its world, taking
/// `next_personage_id` plus the depositions already in `successions`,
/// drawn on `rng`'s `.politics` by `personage_gen.generate` (the current
/// generator version): its name rank among the full names no personage
/// holds, the depositions already in the batch included, while any is left,
/// else among every name (names may then repeat); its motives and ambition.
/// Then, when the faction has a leader (none for the catch-all bucket, as
/// at creation), one draw of the successor's loyalty on the relation weight
/// scale (`personage_relations.drawWeight`), its liege relation added to
/// `relations`. No kin, rival, ally or grudge is drawn. Reserves room in
/// `gs.personages` for the batch; changes nothing else in `gs`.
/// `CorruptSave` when `deposed` is not an active planetary ruler, is
/// already in the batch, its world does not resolve, or the id counter
/// cannot hold the new id.
pub fn prepareDeposition(gs: *GameState, alloc: std.mem.Allocator, successions: *Successions, relations: *personage_relations.Changes, rng: *rng_mod.Rng, deposed: types.PersonageId, day: u32) error{ OutOfMemory, CorruptSave }!*const Succession {
    const p = gs.personages.getPtr(deposed) orelse return error.CorruptSave;
    if (p.role != .planetary_ruler or !personage.active(p) or successions.holds(deposed)) return error.CorruptSave;
    const world = planet.find(p.seat_planet_key) orelse return error.CorruptSave;
    const pending = successions.items.items.len;
    if (gs.next_personage_id == 0 or @as(u64, gs.next_personage_id) + pending >= std.math.maxInt(u32)) return error.CorruptSave;
    const id: types.PersonageId = @enumFromInt(gs.next_personage_id + @as(u32, @intCast(pending)));

    // Every full name held, the batch's successors included, ascending and
    // distinct, with room for the one drawn.
    const buf = try alloc.alloc(u32, gs.personages.count() + pending + 1);
    defer alloc.free(buf);
    var held: usize = 0;
    for (gs.personages.values()) |*q| if (personage_gen.nameIndex(q.first_name, q.last_name)) |index| {
        buf[held] = index;
        held += 1;
    };
    for (successions.items.items) |*s| if (personage_gen.nameIndex(s.successor.first_name, s.successor.last_name)) |index| {
        buf[held] = index;
        held += 1;
    };
    std.mem.sort(u32, buf[0..held], {}, std.sort.asc(u32));
    var distinct: usize = 0;
    for (buf[0..held]) |index| {
        if (distinct > 0 and buf[distinct - 1] == index) continue;
        buf[distinct] = index;
        distinct += 1;
    }
    var drawn = if (distinct < personage_gen.name_space) personage_gen.NameDraw.initHeld(buf, distinct) else personage_gen.NameDraw.init(buf);
    const successor = procedural(rng, &drawn, id, .planetary_ruler, world.faction, world.key);

    try successions.items.append(alloc, .{ .deposed = deposed, .day = day, .successor = successor });
    errdefer _ = successions.items.pop();
    try gs.personages.ensureUnusedCapacity(gs.allocator(), successions.items.items.len);
    if (leaderOf(gs, world.faction)) |leader| {
        try personage_relations.prepareAdd(gs, alloc, relations, .{ .from = id, .to = leader, .kind = .liege, .weight = personage_relations.drawWeight(rng.random(.politics)) });
    }
    return &successions.items.items[successions.items.items.len - 1];
}

/// The active leader of faction `faction_key`, or null when it has none.
fn leaderOf(gs: *const GameState, faction_key: []const u8) ?types.PersonageId {
    for (gs.personages.values()) |*q| {
        if (q.role == .faction_leader and personage.active(q) and std.mem.eql(u8, q.faction_key, faction_key)) return q.id;
    }
    return null;
}

/// Put prepared depositions on the books, in order: each ruler deposed on
/// its day, each successor seated, then `next_personage_id` past them.
/// Infallible; the relation changes commit separately.
pub fn commitSuccessions(gs: *GameState, successions: *const Successions) void {
    for (successions.items.items) |s| {
        const p = gs.personages.getPtr(s.deposed).?;
        p.status = .deposed;
        p.deposed_day = s.day;
        std.debug.assert(@intFromEnum(s.successor.id) == gs.next_personage_id);
        gs.personages.putAssumeCapacity(s.successor.id, s.successor);
        gs.next_personage_id += 1;
    }
}

/// Undo a `commitSuccessions` (rule 12's rollback guard): the successors
/// (last first), the counter, and each deposed ruler active again.
pub fn rollbackSuccessions(gs: *GameState, successions: *const Successions) void {
    var i = successions.items.items.len;
    while (i > 0) {
        i -= 1;
        const s = successions.items.items[i];
        _ = gs.personages.pop().?;
        gs.next_personage_id -= 1;
        const p = gs.personages.getPtr(s.deposed).?;
        p.status = .active;
        p.deposed_day = null;
    }
}

/// The personage changes one political step prepares (a day's resolutions,
/// a month's intrigues), committed and undone together (rule 14): the
/// depositions and successors, the relation changes, and the standing
/// changes. Its lists live in the scratch allocator the preparation
/// passes; `deinit` releases them, committed or not.
pub const Consequences = struct {
    successions: Successions = .{},
    relations: personage_relations.Changes = .{},
    standing: StandingChanges = .{},

    pub fn deinit(self: *Consequences, alloc: std.mem.Allocator) void {
        self.standing.deinit(alloc);
        self.relations.deinit(alloc);
        self.successions.deinit(alloc);
    }

    /// Put every prepared change on the books: depositions and successors,
    /// then relations, then standing. Infallible.
    pub fn commit(self: *const Consequences, gs: *GameState) void {
        commitSuccessions(gs, &self.successions);
        personage_relations.commit(gs, &self.relations);
        commitStanding(gs, &self.standing);
    }

    /// Undo a `commit` (rule 12's rollback guard), in reverse.
    pub fn rollback(self: *const Consequences, gs: *GameState) void {
        rollbackStanding(gs, &self.standing);
        personage_relations.rollback(gs, &self.relations);
        rollbackSuccessions(gs, &self.successions);
    }
};

// ---------------------------------------------------------------- standing

/// The player's standing with personage `id` (§B `standing_with_player`;
/// decision N5): its entry, or 0 when it has none. Pure.
pub fn standingWith(gs: *const GameState, id: types.PersonageId) i32 {
    return gs.personage_standing.get(id) orelse 0;
}

/// One standing change, prepared: the personage, the nominal delta, the
/// value before and after (clamped), and whether its entry is new.
pub const StandingChange = struct {
    personage: types.PersonageId,
    delta: i32,
    from: i32,
    to: i32,
    new_entry: bool,
};

/// Standing changes prepared against the campaign as it stands, in order,
/// committed together; a personage changed twice in one batch moves from
/// its first change's value. Its list lives in the scratch allocator the
/// preparation passes; `deinit` releases it, committed or not.
pub const StandingChanges = struct {
    items: std.ArrayListUnmanaged(StandingChange) = .empty,

    pub fn deinit(self: *StandingChanges, alloc: std.mem.Allocator) void {
        self.items.deinit(alloc);
    }
};

/// Prepare moving the player's standing with `id` by `delta` (decision
/// N5): from its value after the batch's earlier changes, clamped by the
/// one standing clamp (`GameState.adjustedStandingValue`). Appends the
/// change and reserves `personage_standing` room for the batch's new
/// entries; changes nothing else. `CorruptSave` for a personage the
/// campaign does not hold.
pub fn prepareStanding(gs: *GameState, alloc: std.mem.Allocator, changes: *StandingChanges, id: types.PersonageId, delta: i32) error{ OutOfMemory, CorruptSave }!StandingChange {
    if (!gs.personages.contains(id)) return error.CorruptSave;
    var from = standingWith(gs, id);
    var new_entry = !gs.personage_standing.contains(id);
    for (changes.items.items) |c| {
        if (c.personage != id) continue;
        from = c.to;
        new_entry = false;
    }
    const change: StandingChange = .{ .personage = id, .delta = delta, .from = from, .to = GameState.adjustedStandingValue(from, delta), .new_entry = new_entry };
    try changes.items.append(alloc, change);
    errdefer _ = changes.items.pop();
    var needed: usize = 0;
    for (changes.items.items) |c| needed += @intFromBool(c.new_entry);
    try gs.personage_standing.ensureUnusedCapacity(gs.allocator(), needed);
    return change;
}

/// Put prepared standing changes on the books, in order. Infallible.
pub fn commitStanding(gs: *GameState, changes: *const StandingChanges) void {
    for (changes.items.items) |c| gs.personage_standing.putAssumeCapacity(c.personage, c.to);
}

/// Undo a `commitStanding` (rule 12's rollback guard), last first: a new
/// entry is removed (it was the last added), any other set back.
pub fn rollbackStanding(gs: *GameState, changes: *const StandingChanges) void {
    var i = changes.items.items.len;
    while (i > 0) {
        i -= 1;
        const c = changes.items.items[i];
        if (c.new_entry) {
            const removed = gs.personage_standing.pop().?;
            std.debug.assert(removed.key == c.personage);
        } else gs.personage_standing.getPtr(c.personage).?.* = c.from;
    }
}

/// The `[standing]` line of one change (decision N11; rule 28: the one
/// personage-standing line), tagged with `ctx`: "[standing] <First Last>
/// +10 → 10", the nominal delta signed with "+" or "−" as the faction
/// standing lines are. Formats and reserves the entry; changes nothing
/// else. `CorruptSave` for a personage the campaign does not hold.
pub fn prepareStandingLog(gs: *GameState, change: StandingChange, ctx: state_mod.LogCtx) error{ OutOfMemory, CorruptSave }!state_mod.LogEntry {
    const p = gs.personages.get(change.personage) orelse return error.CorruptSave;
    return gs.prepareLog(.contract, ctx, "[standing] {s} {s} {s}{d} → {d}", .{ p.first_name, p.last_name, if (change.delta < 0) "−" else "+", @abs(change.delta), change.to });
}

fn dataIndex(key: []const u8) ?usize {
    for (personage_data.table.rows, 0..) |row, i| if (std.mem.eql(u8, row.key, key)) return i;
    return null;
}

fn worldIndex(key: []const u8) ?usize {
    for (planet.catalog, 0..) |w, i| if (std.mem.eql(u8, w.key, key)) return i;
    return null;
}

fn factionIndex(key: []const u8) ?usize {
    for (faction.table, 0..) |f, i| if (std.mem.eql(u8, f.key, key)) return i;
    return null;
}

// ---- Tests ----

const digest = @import("digest.zig");
const commands = @import("commands.zig");

const create_for_test: commands.Command = .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } };

fn createdForTest(gs: *GameState) !void {
    _ = try commands.execute(gs, create_for_test);
}

/// The stock data row expected in one seat in `year`, found by a plain
/// scan of the table: a ruler's world or a leader's faction.
fn expectedDataRowForTest(role: personage.Role, seat_key: []const u8, year: u16) ?*const personage_data.Row {
    var found: ?*const personage_data.Row = null;
    for (personage_data.table.rows) |*row| {
        if (row.role != role or year < row.era_from_year or year > row.era_to_year) continue;
        if (std.mem.eql(u8, if (role == .planetary_ruler) row.seat_planet_key else row.faction_key, seat_key)) found = row;
    }
    return found;
}

fn expectDataPersonageForTest(p: personage.Personage, row: *const personage_data.Row) !void {
    try std.testing.expectEqualStrings(row.key, p.key);
    try std.testing.expectEqualStrings(row.family_key, p.family_key);
    try std.testing.expectEqualStrings(row.first_name, p.first_name);
    try std.testing.expectEqualStrings(row.last_name, p.last_name);
    try std.testing.expectEqual(row.role, p.role);
    try std.testing.expectEqual(row.provenance, p.provenance);
    try std.testing.expectEqual(row.ambition, p.ambition);
    try std.testing.expectEqual(@as(u16, 0), p.generator_version);
    try std.testing.expectEqual(row.motives.len, p.motives.count());
    for (row.motives) |m| try std.testing.expect(p.motives.contains(m));
}

test "creation seats every seat once, in-window data rows in their seats and the rest procedural" {
    // Expected sets come from the static tables, not from literals. 3020
    // holds no stock data row's window; 3025 holds every one.
    for ([_]u16{ 3020, 3025 }) |year| {
        errdefer std.debug.print("start year {d}\n", .{year});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 70101 });
        defer gs.deinit();
        _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer, .start_year = year } });

        var hiring_worlds: usize = 0;
        var data_rows: usize = 0;
        for (planet.catalog) |*world| {
            var rulers: usize = 0;
            for (gs.personages.values()) |p| {
                if (p.role != .planetary_ruler or !std.mem.eql(u8, p.seat_planet_key, world.key)) continue;
                rulers += 1;
                try std.testing.expectEqualStrings(world.faction, p.faction_key);
                if (expectedDataRowForTest(.planetary_ruler, world.key, year)) |row| {
                    try expectDataPersonageForTest(p, row);
                    data_rows += 1;
                } else {
                    try std.testing.expectEqual(personage.Provenance.procedural, p.provenance);
                    try std.testing.expectEqualStrings("", p.key);
                }
            }
            const hires = faction.find(world.faction).?.hires;
            try std.testing.expectEqual(@as(usize, if (hires) 1 else 0), rulers);
            if (hires) hiring_worlds += 1;
        }
        var leader_factions: usize = 0;
        for (faction.table) |*f| {
            var leaders: usize = 0;
            for (gs.personages.values()) |p| {
                if (p.role != .faction_leader or !std.mem.eql(u8, p.faction_key, f.key)) continue;
                leaders += 1;
                try std.testing.expectEqualStrings(f.capital, p.seat_planet_key);
                if (expectedDataRowForTest(.faction_leader, f.key, year)) |row| {
                    try expectDataPersonageForTest(p, row);
                    data_rows += 1;
                } else {
                    try std.testing.expectEqual(personage.Provenance.procedural, p.provenance);
                }
            }
            const expected: usize = if (f.hires and !std.mem.eql(u8, f.key, "PER")) 1 else 0;
            try std.testing.expectEqual(expected, leaders);
            leader_factions += expected;
        }
        // Every other in-window data row is seated exactly once, after the
        // seats, in table order.
        var extra: usize = 0;
        for (personage_data.table.rows) |*row| {
            if (row.role == .planetary_ruler or row.role == .faction_leader) continue;
            if (year < row.era_from_year or year > row.era_to_year) continue;
            var held: usize = 0;
            for (gs.personages.values(), 0..) |p, at| if (std.mem.eql(u8, p.key, row.key)) {
                held += 1;
                try std.testing.expectEqual(hiring_worlds + leader_factions + extra, at);
                try expectDataPersonageForTest(p, row);
            };
            try std.testing.expectEqual(@as(usize, 1), held);
            extra += 1;
        }
        // The ComStar world gets no ruler and the catch-all bucket no leader;
        // every procedural row has no key and the generator's version.
        for (gs.personages.values()) |p| {
            try std.testing.expect(!std.mem.eql(u8, p.faction_key, "CS"));
            if (p.role == .faction_leader) try std.testing.expect(!std.mem.eql(u8, p.faction_key, "PER"));
            if (p.provenance == .procedural) {
                try std.testing.expectEqual(personage_gen.version, p.generator_version);
                try std.testing.expectEqualStrings("", p.key);
                try std.testing.expectEqualStrings("", p.family_key);
            }
        }
        try std.testing.expectEqual(hiring_worlds + leader_factions + extra, gs.personages.count());
        try std.testing.expectEqual(seatedCount(year), gs.personages.count());
        if (year == personage_data.reference_year) {
            try std.testing.expectEqual(personage_data.table.rows.len, data_rows + extra);
        } else try std.testing.expectEqual(@as(usize, 0), data_rows + extra);
        // IDs run 1..N in seating order: rulers, leaders, then the rest.
        for (gs.personages.keys(), gs.personages.values(), 1..) |id, p, want| {
            try std.testing.expectEqual(@as(u32, @intCast(want)), @intFromEnum(id));
            try std.testing.expectEqual(want > hiring_worlds and want <= hiring_worlds + leader_factions, p.role == .faction_leader);
        }
        try std.testing.expectEqual(@as(u32, @intCast(gs.personages.count() + 1)), gs.next_personage_id);
        try validate(&gs);
        try personage_relations.validate(&gs);
    }
}

/// A hash of what a start year without data rows seats, over the fields
/// and encodings a campaign without data rows has always held: every
/// personage's id, role, names, faction, seat, motive mask, ambition,
/// provenance and generator version, the counter, every relation, and the
/// `.politics` stream. Keys and families are left out; the test asserts
/// them empty.
fn seatedWorldHashForTest(gs: *const GameState) u64 {
    var h = std.hash.Wyhash.init(0);
    const Put = struct {
        fn int(hh: *std.hash.Wyhash, comptime T: type, v: T) void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .little);
            hh.update(&b);
        }
        fn text(hh: *std.hash.Wyhash, s: []const u8) void {
            int(hh, u32, @intCast(s.len));
            hh.update(s);
        }
    };
    Put.int(&h, u32, @intCast(gs.personages.count()));
    for (gs.personages.values()) |p| {
        Put.int(&h, u32, @intFromEnum(p.id));
        Put.text(&h, @tagName(p.role));
        Put.text(&h, p.first_name);
        Put.text(&h, p.last_name);
        Put.text(&h, p.faction_key);
        Put.text(&h, p.seat_planet_key);
        Put.int(&h, u16, personage.motivesMask(p.motives));
        Put.int(&h, u8, p.ambition);
        Put.text(&h, @tagName(p.provenance));
        Put.int(&h, u16, p.generator_version);
    }
    Put.int(&h, u32, gs.next_personage_id);
    Put.int(&h, u32, @intCast(gs.personage_relations.items.len));
    for (gs.personage_relations.items) |rel| {
        Put.int(&h, u32, @intFromEnum(rel.from));
        Put.int(&h, u32, @intFromEnum(rel.to));
        Put.text(&h, @tagName(rel.kind));
        Put.int(&h, u8, rel.weight);
    }
    const politics = gs.rng.encode(.politics);
    h.update(&politics);
    return h.final();
}

test "a start year no data row's window holds seats exactly the procedural world" {
    // The pinned value is `seatedWorldHashForTest` of this campaign as the
    // procedural-only seeding made it (244 personages, 493 relations), so
    // data rows outside their window change no draw, row, id, relation or
    // stream state. The seating is `create_commander`'s, before the
    // standing needs it draws next.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 72001 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommanderAt(&gs, "T", .LC, .line_officer, 3020);
    try seedForTest(&gs);
    for (gs.personages.values()) |p| {
        try std.testing.expectEqualStrings("", p.key);
        try std.testing.expectEqualStrings("", p.family_key);
    }
    try std.testing.expectEqual(@as(usize, 244), gs.personages.count());
    try std.testing.expectEqual(@as(usize, 493), gs.personage_relations.items.len);
    try std.testing.expectEqual(@as(u64, 14122909925932871157), seatedWorldHashForTest(&gs));
}

test "one seed seats the same personages and another seed different ones" {
    var a = GameState.init(std.testing.allocator, .{ .seed = 70102 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 70102 });
    defer b.deinit();
    var c = GameState.init(std.testing.allocator, .{ .seed = 70103 });
    defer c.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    try createdForTest(&c);

    var h_a = std.hash.Wyhash.init(0);
    var h_b = std.hash.Wyhash.init(0);
    var h_c = std.hash.Wyhash.init(0);
    digest.update(&h_a, a.personages);
    digest.update(&h_b, b.personages);
    digest.update(&h_c, c.personages);
    try std.testing.expectEqual(h_a.final(), h_b.final());
    try std.testing.expect(h_a.final() != h_c.final());

    const ps = a.personages.values();
    for (ps, 0..) |p, i| {
        const q = b.personages.values()[i];
        try std.testing.expectEqual(p.id, q.id);
        try std.testing.expectEqualStrings(p.first_name, q.first_name);
        try std.testing.expectEqualStrings(p.last_name, q.last_name);
        try std.testing.expect(p.motives.eql(q.motives));
        try std.testing.expectEqual(p.ambition, q.ambition);
        // Full names are pairwise distinct; character values stay in range.
        for (ps[0..i]) |earlier| try std.testing.expect(!(std.mem.eql(u8, p.first_name, earlier.first_name) and std.mem.eql(u8, p.last_name, earlier.last_name)));
        try std.testing.expect(p.motives.count() >= 2 and p.motives.count() <= 3);
        try std.testing.expect(p.ambition <= 100);
    }
}

test "seeding personages advances only the politics stream" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70104 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    const before = gs.rng;
    const hash = digest.stateHash(&gs);
    const s = try prepareSeeding(&gs, personage_data.reference_year);
    defer s.deinit(&gs);
    try std.testing.expectEqual(hash, digest.stateHash(&gs));
    commitSeeding(&gs, &s);
    for (std.enums.values(rng_mod.Stream)) |stream| {
        const moved = !std.mem.eql(u8, &before.encode(stream), &gs.rng.encode(stream));
        try std.testing.expectEqual(stream == .politics, moved);
    }
}

test "drawing relations after the personages leaves every personage row as drawn without them" {
    // The personage map and counter of one seed equal what the personage
    // draws alone produce: relations draw only after the last personage.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70107 });
    defer gs.deinit();
    try createdForTest(&gs);
    var h = std.hash.Wyhash.init(0);
    digest.update(&h, gs.personages);
    digest.update(&h, gs.next_personage_id);
    try std.testing.expectEqual(@as(u64, 13841594616214134361), h.final());
}

test "a create_commander whose personage reservation fails leaves the campaign unchanged and can be retried" {
    // Rules 11, 12 and 69. Each attempt is a fresh campaign whose arena and
    // operation scratch take every allocation from an allocator failing at
    // index `i`, until an attempt gets every allocation it asks for. Which
    // index lands in which step depends on how the arena serves and grows
    // its blocks, so the sweep covers them all: every refused attempt, in
    // the relation scratch, a reservation or a step after them, leaves the
    // campaign as it was. The first attempt fails in the relation scratch,
    // the command's first allocation.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var fresh = GameState.init(outer.allocator(), .{ .seed = 70105 });
    const before = digest.stateHash(&fresh);

    var first_refused: ?*GameState = null;
    var i: usize = 0;
    while (true) : (i += 1) {
        const gs = try outer.allocator().create(GameState);
        gs.* = GameState.init(outer.allocator(), .{ .seed = 70105 });
        const failing = try outer.allocator().create(std.testing.FailingAllocator);
        failing.* = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
        gs.arena.child_allocator = failing.allocator();
        if (commands.execute(gs, create_for_test)) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(before, digest.stateHash(gs));
        if (first_refused == null) first_refused = gs;
    }
    const gs = first_refused orelse return error.TestExpectedRefusal;

    // The refused campaign creates cleanly once memory is available.
    gs.arena.child_allocator = outer.allocator();
    try createdForTest(gs);
    try std.testing.expectEqual(seatedCount(personage_data.reference_year), gs.personages.count());
    try std.testing.expect(gs.personage_relations.items.len > 0);
    try validate(gs);
    try personage_relations.validate(gs);
}

/// The first active planetary ruler of a leader-bearing faction, and of
/// the catch-all faction.
fn rulersForTest(gs: *const GameState) struct { vassal: types.PersonageId, catch_all: types.PersonageId } {
    var vassal: ?types.PersonageId = null;
    var catch_all: ?types.PersonageId = null;
    for (gs.personages.values()) |*p| {
        if (p.role != .planetary_ruler) continue;
        if (std.mem.eql(u8, p.faction_key, personage.catch_all_faction_key)) {
            if (catch_all == null) catch_all = p.id;
        } else if (vassal == null and personage.factionHasLeader(faction.find(p.faction_key).?)) vassal = p.id;
    }
    return .{ .vassal = vassal.?, .catch_all = catch_all.? };
}

test "a deposition seats a procedural successor of the world's faction under the next id, owing fealty to its leader, and rolls back whole" {
    // Decisions N1, N3, N13.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70108 });
    defer gs.deinit();
    try createdForTest(&gs);
    const r = rulersForTest(&gs);
    const deposed = gs.personages.get(r.vassal).?;
    const before = digest.stateHash(&gs);
    const next = gs.next_personage_id;
    var rng = gs.rng;
    var c: Consequences = .{};
    defer c.deinit(std.testing.allocator);
    const s = (try prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, r.vassal, 40)).*;
    // Preparation changes nothing in the campaign.
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(@as(u32, next), @intFromEnum(s.successor.id));
    try std.testing.expectEqual(personage.Role.planetary_ruler, s.successor.role);
    try std.testing.expectEqualStrings(deposed.seat_planet_key, s.successor.seat_planet_key);
    try std.testing.expectEqualStrings(deposed.faction_key, s.successor.faction_key);
    try std.testing.expectEqual(personage.Provenance.procedural, s.successor.provenance);
    try std.testing.expectEqual(personage_gen.version, s.successor.generator_version);
    try std.testing.expect(personage.motivesValid(s.successor.motives));
    // No personage holds the successor's full name.
    for (gs.personages.values()) |p| try std.testing.expect(!(std.mem.eql(u8, p.first_name, s.successor.first_name) and std.mem.eql(u8, p.last_name, s.successor.last_name)));
    // One liege relation to its faction's leader, and no other relation.
    try std.testing.expectEqual(@as(usize, 1), c.relations.adds.items.len);
    const liege = c.relations.adds.items[0];
    try std.testing.expectEqual(s.successor.id, liege.from);
    try std.testing.expectEqual(personage.RelationKind.liege, liege.kind);
    try std.testing.expectEqual(personage.Role.faction_leader, gs.personages.get(liege.to).?.role);
    try std.testing.expectEqualStrings(deposed.faction_key, gs.personages.get(liege.to).?.faction_key);
    try std.testing.expect(personage.relationWeightValid(liege.weight));
    // Deposing it twice in one batch, or a leader, is corrupt.
    try std.testing.expectError(error.CorruptSave, prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, r.vassal, 40));
    try std.testing.expectError(error.CorruptSave, prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, liege.to, 40));

    gs.clock.day_index = 40;
    c.commit(&gs);
    const p = gs.personages.get(r.vassal).?;
    try std.testing.expectEqual(personage.Status.deposed, p.status);
    try std.testing.expectEqual(@as(?u32, 40), p.deposed_day);
    try std.testing.expect(!personage.rulesWorld(&p, p.seat_planet_key));
    try std.testing.expect(personage.rulesWorld(gs.personages.getPtr(s.successor.id).?, p.seat_planet_key));
    try std.testing.expectEqual(next + 1, gs.next_personage_id);
    try validate(&gs);
    try personage_relations.validate(&gs);
    c.rollback(&gs);
    gs.clock.day_index = 0;
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "a catch-all world's successor owes no fealty, and a second deposition in one batch takes the next id and another name" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70109 });
    defer gs.deinit();
    try createdForTest(&gs);
    const r = rulersForTest(&gs);
    var rng = gs.rng;
    var c: Consequences = .{};
    defer c.deinit(std.testing.allocator);
    const first = (try prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, r.catch_all, 0)).*;
    try std.testing.expectEqual(@as(usize, 0), c.relations.adds.items.len);
    const second = (try prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, r.vassal, 0)).*;
    try std.testing.expectEqual(@intFromEnum(first.successor.id) + 1, @intFromEnum(second.successor.id));
    try std.testing.expect(!(std.mem.eql(u8, first.successor.first_name, second.successor.first_name) and std.mem.eql(u8, first.successor.last_name, second.successor.last_name)));
    c.commit(&gs);
    try validate(&gs);
    try personage_relations.validate(&gs);
}

test "a counter that cannot hold a successor's id refuses the deposition" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70110 });
    defer gs.deinit();
    try createdForTest(&gs);
    const r = rulersForTest(&gs);
    var rng = gs.rng;
    var c: Consequences = .{};
    defer c.deinit(std.testing.allocator);
    gs.next_personage_id = std.math.maxInt(u32);
    try std.testing.expectError(error.CorruptSave, prepareDeposition(&gs, std.testing.allocator, &c.successions, &c.relations, &rng, r.vassal, 0));
    try std.testing.expectEqual(@as(usize, 0), c.successions.items.items.len);
}

test "standing moves from its batch's last value, clamps at 100 either side, and rolls back a new entry and an old one" {
    // Decision N5: absent is 0, the clamp is `GameState.adjustedStandingValue`.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70111 });
    defer gs.deinit();
    try createdForTest(&gs);
    const ids = gs.personages.keys();
    try std.testing.expectEqual(@as(i32, 0), standingWith(&gs, ids[0]));
    try gs.personage_standing.put(gs.allocator(), ids[1], 95);
    const before = digest.stateHash(&gs);
    var c: StandingChanges = .{};
    defer c.deinit(std.testing.allocator);
    const a = try prepareStanding(&gs, std.testing.allocator, &c, ids[0], -10);
    try std.testing.expectEqual(StandingChange{ .personage = ids[0], .delta = -10, .from = 0, .to = -10, .new_entry = true }, a);
    const b = try prepareStanding(&gs, std.testing.allocator, &c, ids[1], 10);
    try std.testing.expectEqual(@as(i32, 100), b.to);
    try std.testing.expect(!b.new_entry);
    const again = try prepareStanding(&gs, std.testing.allocator, &c, ids[0], -100);
    try std.testing.expectEqual(@as(i32, -10), again.from);
    try std.testing.expectEqual(@as(i32, -100), again.to);
    try std.testing.expect(!again.new_entry);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    commitStanding(&gs, &c);
    try std.testing.expectEqual(@as(i32, -100), standingWith(&gs, ids[0]));
    try std.testing.expectEqual(@as(i32, 100), standingWith(&gs, ids[1]));
    try validate(&gs);
    rollbackStanding(&gs, &c);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectError(error.CorruptSave, prepareStanding(&gs, std.testing.allocator, &c, .none, 10));
    // The line names the personage and the nominal delta.
    var buf: [64]u8 = undefined;
    const p = gs.personages.get(ids[1]).?;
    const entry = try prepareStandingLog(&gs, b, .{});
    try std.testing.expect(std.mem.endsWith(u8, entry.text, try std.fmt.bufPrint(&buf, "[standing] {s} {s} +10 → 100", .{ p.first_name, p.last_name })));
    const minus = try prepareStandingLog(&gs, a, .{});
    try std.testing.expect(std.mem.endsWith(u8, minus.text, "−10 → -10"));
}

test "the loader refuses a deposed personage that is no ruler, has no day or one after today, an active one with a day, a second active ruler of a world, and a standing entry out of range or on no personage" {
    // Rule 47; decisions N5, N6, N13.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70112 });
    defer gs.deinit();
    try createdForTest(&gs);
    gs.clock.day_index = 10;
    const r = rulersForTest(&gs);
    const p = gs.personages.getPtr(r.vassal).?;
    try validate(&gs);
    p.deposed_day = 3;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    p.status = .deposed;
    try std.testing.expectError(error.CorruptSave, validate(&gs)); // its world has no active ruler
    p.deposed_day = 11;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    p.deposed_day = null;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    p.status = .active;
    // A deposed leader.
    const leader = for (gs.personages.values()) |*q| {
        if (q.role == .faction_leader) break q;
    } else unreachable;
    leader.status = .deposed;
    leader.deposed_day = 3;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    leader.status = .active;
    leader.deposed_day = null;
    try validate(&gs);
    // Standing on no personage, or past either bound.
    try gs.personage_standing.put(gs.allocator(), r.vassal, types.standing_max);
    try validate(&gs);
    gs.personage_standing.getPtr(r.vassal).?.* = types.standing_max + 1;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    gs.personage_standing.getPtr(r.vassal).?.* = -types.standing_max - 1;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    gs.personage_standing.getPtr(r.vassal).?.* = -types.standing_max;
    try validate(&gs);
    try gs.personage_standing.put(gs.allocator(), @enumFromInt(gs.next_personage_id), 5);
    try std.testing.expectError(error.CorruptSave, validate(&gs));
}

test "the loader refuses personage ids that do not ascend in map order" {
    // Rule 47: a successor takes the next id and is appended, so map order
    // is id order. The lowest-id personage re-added last breaks it.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70113 });
    defer gs.deinit();
    try createdForTest(&gs);
    try std.testing.expect(gs.personages.count() > 1);
    try validate(&gs);
    const first = gs.personages.keys()[0];
    const moved = gs.personages.get(first).?;
    try std.testing.expect(gs.personages.orderedRemove(first));
    try gs.personages.put(gs.allocator(), first, moved);
    try std.testing.expectError(error.CorruptSave, validate(&gs));
}

test "a create_commander whose personage counter cannot hold the seeded ids refuses without change" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70106 });
    defer gs.deinit();
    gs.next_personage_id = std.math.maxInt(u32) - @as(u32, @intCast(seatedCount(personage_data.reference_year))) + 1;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.CorruptSave, createdForTest(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    gs.next_personage_id -= 1;
    try createdForTest(&gs);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), gs.next_personage_id);
}
