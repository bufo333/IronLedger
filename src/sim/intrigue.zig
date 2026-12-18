//! Intrigue: the `intrigue` event family (docs/p5d-conflict-world-design.md
//! §K "One event architecture", step 3; P5d.1n.2; decisions N7-N10). On
//! each 1st, after the schemes and threats, up to `intrigues_per_month`
//! non-violent happenings are drawn by personage from the
//! `political_events.zon` `intrigues` rows: a grudge sworn, an alliance
//! formed or broken, a governor removed by its liege. Each acts through
//! the owners of what it changes (`personage_relations`, `personages`),
//! is one persisted `personage.Intrigue` record holding its rendered
//! sentence, and, when a presence hears it (`news.newsReach`), one
//! `[politics]` line and one personage-only news item (decision G1).
//! Progression reads no player state, presence, visibility or standing;
//! reach decides only news. Also the load-time check every campaign's
//! intrigue records and depositions keep.
//! No MekHQ counterpart: MekHQ has no political intrigue
//! (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const planet = @import("../domain/planet.zig");
const personage = @import("../domain/personage.zig");
const political_event = @import("../domain/political_event.zig");
const conflict = @import("../domain/conflict.zig");
const news_dom = @import("../domain/news.zig");
const news = @import("news.zig");
const personages = @import("personages.zig");
const personage_relations = @import("personage_relations.zig");
const politics = @import("politics.zig");
const rng_mod = @import("rng.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;

const Personage = personage.Personage;
const IntrigueRow = political_event.IntrigueRow;

// ---------------------------------------------------------------- the rules

/// Whether `p` may act in an intrigue of `row` (§K; decision N7): it is
/// active (decision N13), holds one of the row's subject roles and at least
/// one of its motives. Pure.
pub fn subjectEligible(p: *const Personage, row: *const IntrigueRow) bool {
    if (!personage.active(p)) return false;
    const role_ok = std.mem.indexOfScalar(personage.Role, row.subject_roles, p.role) != null;
    const motive_ok = for (row.motives) |m| {
        if (p.motives.contains(m)) break true;
    } else false;
    return role_ok and motive_ok;
}

/// Whether two distinct active planetary rulers sit within
/// `relation_reach_ly` of each other (`personage.inRelationReach`;
/// decision R1 (relations)). False when a seat does not resolve. Pure.
fn rulersInReach(a: *const Personage, b: *const Personage) bool {
    if (a.id == b.id or !personage.active(a) or !personage.active(b)) return false;
    if (a.role != .planetary_ruler or b.role != .planetary_ruler) return false;
    const seat_a = planet.find(a.seat_planet_key) orelse return false;
    const seat_b = planet.find(b.seat_planet_key) orelse return false;
    return personage.inRelationReach(seat_a, seat_b);
}

const no_changes: personage_relations.Changes = .{};

/// `swear_grudge` (decision N7): the subject and object are active rulers
/// in reach (`rulersInReach`), their factions allow a grudge
/// (`personage.drawnRelationFactionsAllowed`), and the subject holds no
/// grudge toward the object yet. Pure.
pub fn swearGrudgeAllowed(gs: *const GameState, subject: *const Personage, object: *const Personage) bool {
    if (!rulersInReach(subject, object)) return false;
    if (!personage.drawnRelationFactionsAllowed(.grudge, subject.faction_key, object.faction_key)) return false;
    return !personage_relations.holds(gs, &no_changes, subject.id, object.id, .grudge);
}

/// `form_alliance` (decision N7): the subject and object are active rulers
/// in reach, their factions allow an ally, and the pair holds neither an
/// ally nor a rival relation. Pure.
pub fn formAllianceAllowed(gs: *const GameState, subject: *const Personage, object: *const Personage) bool {
    if (!rulersInReach(subject, object)) return false;
    if (!personage.drawnRelationFactionsAllowed(.ally, subject.faction_key, object.faction_key)) return false;
    if (personage_relations.holds(gs, &no_changes, subject.id, object.id, .ally)) return false;
    return !personage_relations.holds(gs, &no_changes, subject.id, object.id, .rival);
}

/// `break_alliance` (decision N7): the subject and object are distinct,
/// both active, and the pair holds an ally relation. Pure.
pub fn breakAllianceAllowed(gs: *const GameState, subject: *const Personage, object: *const Personage) bool {
    if (subject.id == object.id or !personage.active(subject) or !personage.active(object)) return false;
    return personage_relations.holds(gs, &no_changes, subject.id, object.id, .ally);
}

/// `depose_vassal` (decisions N7, N9): the subject is an active faction
/// leader, the object an active planetary ruler whose liege it is, with a
/// loyalty (the liege relation's weight) of at most
/// `intrigue_depose_loyalty_max`, and the object is neither a side
/// personage nor the instigator of an unresolved offensive conflict. Pure.
pub fn deposeVassalAllowed(gs: *const GameState, subject: *const Personage, object: *const Personage) bool {
    if (subject.role != .faction_leader or !personage.active(subject)) return false;
    if (object.role != .planetary_ruler or !personage.active(object)) return false;
    const loyalty = for (gs.personage_relations.items) |rel| {
        if (rel.kind == .liege and rel.from == object.id and rel.to == subject.id) break rel.weight;
    } else return false;
    if (loyalty > tuning.politics.intrigue_depose_loyalty_max) return false;
    return !partyToUnresolved(gs, object.id);
}

/// Whether `id` is a side personage or the instigator of an unresolved
/// offensive conflict. Pure.
fn partyToUnresolved(gs: *const GameState, id: types.PersonageId) bool {
    for (gs.conflicts.values()) |*c| {
        if (c.family != .offensive or c.outcome != null) continue;
        if (c.instigator == id or c.defender.personage == id) return true;
        if (c.aggressor) |a| if (a.personage == id) return true;
    }
    return false;
}

/// Whether `effect` admits `subject` acting on `object`: the one dispatch
/// to the effect rules. Pure.
pub fn effectAllowed(gs: *const GameState, effect: political_event.IntrigueEffect, subject: *const Personage, object: *const Personage) bool {
    return switch (effect) {
        .swear_grudge => swearGrudgeAllowed(gs, subject, object),
        .form_alliance => formAllianceAllowed(gs, subject, object),
        .break_alliance => breakAllianceAllowed(gs, subject, object),
        .depose_vassal => deposeVassalAllowed(gs, subject, object),
    };
}

/// The world an intrigue is heard from (decision N10): the object's seat
/// for `depose_vassal`, the subject's otherwise. Pure.
pub fn worldOf(effect: political_event.IntrigueEffect, subject: *const Personage, object: *const Personage) []const u8 {
    return if (effect == .depose_vassal) object.seat_planet_key else subject.seat_planet_key;
}

// ---------------------------------------------------------------- the draw

/// One intrigue a month may draw: who acts on whom by which row, and its
/// draw weight. Indices into `gs.personages` and `intrigues`.
pub const Candidate = struct {
    subject: u32,
    template: u16,
    object: u32,
    weight: u64,
};

/// Every intrigue the campaign admits today (§K step 3; decision N8), in
/// subject `PersonageId` order, then `intrigues` file order, then object
/// `PersonageId` order: a subject `subjectEligible` for the row and an
/// object the row's effect admits (`effectAllowed`), weighted by
/// `personage.ambitionWeight` of the row's weight and the subject. `alloc`
/// owns the result.
pub fn candidates(alloc: std.mem.Allocator, gs: *const GameState) error{OutOfMemory}![]Candidate {
    const people = gs.personages.values();
    var out: std.ArrayListUnmanaged(Candidate) = .empty;
    errdefer out.deinit(alloc);
    // Objects an effect bound to a relation can take: the subject's allies
    // or vassals, marked by position so the scan keeps id order.
    const related = try alloc.alloc(bool, people.len);
    defer alloc.free(related);
    // Seats resolved once, so the reach pre-filter below is cheap; the
    // effect rule still decides.
    const seats = try alloc.alloc(?*const planet.Planet, people.len);
    defer alloc.free(seats);
    for (people, seats) |*p, *seat| seat.* = planet.find(p.seat_planet_key);
    for (people, 0..) |*s, si| {
        for (political_event.table.intrigues, 0..) |*row, ti| {
            if (!subjectEligible(s, row)) continue;
            const bound: ?personage.RelationKind = switch (row.effect) {
                .break_alliance => .ally,
                .depose_vassal => .liege,
                .swear_grudge, .form_alliance => null,
            };
            if (bound) |kind| {
                @memset(related, false);
                for (gs.personage_relations.items) |rel| {
                    if (rel.kind != kind) continue;
                    const other = if (kind == .liege) (if (rel.to == s.id) rel.from else continue) else if (rel.from == s.id) rel.to else if (rel.to == s.id) rel.from else continue;
                    related[gs.personages.getIndex(other) orelse continue] = true;
                }
            }
            for (people, 0..) |*o, oi| {
                if (bound != null and !related[oi]) continue;
                if (bound == null) {
                    const a = seats[si] orelse continue;
                    const b = seats[oi] orelse continue;
                    if (o.role != .planetary_ruler or !personage.inRelationReach(a, b)) continue;
                }
                if (!effectAllowed(gs, row.effect, s, o)) continue;
                try out.append(alloc, .{ .subject = @intCast(si), .template = @intCast(ti), .object = @intCast(oi), .weight = personage.ambitionWeight(row.weight, s) });
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// One drawn intrigue, prepared: its record (key, world and text in the
/// campaign arena) and, when a presence hears it, its `[politics]` line and
/// news item.
const Prepared = struct {
    record: personage.Intrigue,
    log: ?state_mod.LogEntry = null,
    item: ?news_dom.NewsItem = null,
};

/// Run this month's intrigues (§K step 3; decisions N7-N10). The caller,
/// `politics.advanceWorld`, runs it on the 1st of the month after
/// `threatEmerges`. In order, on `.politics`:
/// 1. every `candidates` entry is an intrigue the month may draw;
/// 2. up to `intrigues_per_month` weighted draws, each removing the
///    candidates that share either of its personages, so no personage
///    appears in two intrigues a month;
/// 3. for each drawn intrigue in draw order its effect through its owner:
///    `swear_grudge` adds the subject's grudge toward the object and
///    `form_alliance` the pair's ally relation, each one weight draw
///    (`personage_relations.drawWeight`); `break_alliance` removes the
///    pair's ally relation; `depose_vassal` deposes the object today and
///    seats its successor (`personages.prepareDeposition`, its draws).
/// Each takes the next `IntrigueId` as one record holding its sentence
/// (`politics.templateText`: the subject as `{instigator}`, the object as
/// `{target}`, its world as `{world}`). Each one a presence hears
/// (`news.newsReach` on its world, `worldOf`) is news: one `[politics]` line
/// and one `notable` item of kind `intrigue` naming its record, no
/// conflict, taking the next `NewsId`s in draw order; one out of reach
/// still happens and is recorded. Validates and prepares everything before
/// the first mutation (rules 12, 16): on `OutOfMemory` or `CorruptSave` (a
/// broken reference, or a counter of 0 or that cannot hold the new ids) the
/// campaign is unchanged.
pub fn runMonthly(gs: *GameState) error{ OutOfMemory, CorruptSave }!void {
    const scratch = gs.scratch();
    if (gs.next_intrigue_id == 0 or gs.next_news_id == 0) return error.CorruptSave;
    const pool = try candidates(scratch, gs);
    defer scratch.free(pool);
    const live = try scratch.alloc(bool, pool.len);
    defer scratch.free(live);
    @memset(live, true);

    var rng = gs.rng;
    const r = rng.random(.politics);
    var chosen: [tuning.politics.intrigues_per_month]usize = undefined;
    var n: usize = 0;
    var total: u64 = 0;
    for (pool) |c| total += c.weight;
    while (n < chosen.len and total > 0) : (n += 1) {
        var pick = r.uintLessThan(u64, total);
        const at = for (pool, live, 0..) |c, alive, i| {
            if (!alive) continue;
            if (pick < c.weight) break i;
            pick -= c.weight;
        } else unreachable;
        chosen[n] = at;
        const drawn = pool[at];
        for (pool, live) |c, *alive| if (alive.* and (c.subject == drawn.subject or c.subject == drawn.object or c.object == drawn.subject or c.object == drawn.object)) {
            alive.* = false;
            total -= c.weight;
        };
    }
    // No candidate draws nothing.
    if (n == 0) return;
    if (@as(u64, gs.next_intrigue_id) + n >= std.math.maxInt(u32)) return error.CorruptSave;
    if (@as(u64, gs.next_news_id) + n >= std.math.maxInt(u32)) return error.CorruptSave;

    var consequences: personages.Consequences = .{};
    defer consequences.deinit(scratch);
    var text = std.heap.ArenaAllocator.init(scratch);
    defer text.deinit();
    const ta = text.allocator();
    const alloc = gs.allocator();
    const today = gs.clock.day_index;
    try gs.intrigues.ensureUnusedCapacity(alloc, n);
    try gs.news_items.ensureUnusedCapacity(alloc, n);
    try gs.reserveLog(n);

    var prepared: [tuning.politics.intrigues_per_month]Prepared = undefined;
    var news_count: u32 = 0;
    for (chosen[0..n], prepared[0..n], 0..) |at, *p, k| {
        const cand = pool[at];
        const row = &political_event.table.intrigues[cand.template];
        // Copies: a deposition may grow the personage map.
        const subject = gs.personages.values()[cand.subject];
        const object = gs.personages.values()[cand.object];
        const world_key = worldOf(row.effect, &subject, &object);
        _ = planet.find(world_key) orelse return error.CorruptSave;
        const sentence = try politics.templateText(ta, gs, .{ .instigator = subject.id, .target = object.id, .world_key = world_key }, row.sentence);
        switch (row.effect) {
            .swear_grudge => try personage_relations.prepareAdd(gs, scratch, &consequences.relations, .{ .from = subject.id, .to = object.id, .kind = .grudge, .weight = personage_relations.drawWeight(r) }),
            .form_alliance => try personage_relations.prepareAdd(gs, scratch, &consequences.relations, personage_relations.oriented(.ally, subject.id, object.id, personage_relations.drawWeight(r))),
            .break_alliance => {
                const index = for (gs.personage_relations.items, 0..) |rel, i| {
                    if (rel.kind == .ally and ((rel.from == subject.id and rel.to == object.id) or (rel.from == object.id and rel.to == subject.id))) break i;
                } else return error.CorruptSave;
                try personage_relations.prepareRemove(gs, scratch, &consequences.relations, index);
            },
            .depose_vassal => _ = try personages.prepareDeposition(gs, scratch, &consequences.successions, &consequences.relations, &rng, object.id, today),
        }
        p.* = .{ .record = .{
            .id = @enumFromInt(gs.next_intrigue_id + @as(u32, @intCast(k))),
            .day = today,
            .template_key = try alloc.dupe(u8, row.key),
            .subject = subject.id,
            .object = object.id,
            .world_key = try alloc.dupe(u8, world_key),
            .text = try alloc.dupe(u8, sentence),
        } };
        if (try news.newsReach(gs, world_key)) |reach| {
            p.log = try gs.prepareLog(.politics, .{}, "[politics] {s}", .{sentence});
            p.item = .{
                .id = @enumFromInt(gs.next_news_id + news_count),
                .kind = .intrigue,
                .conflict = .none,
                .reach_from = reach.from,
                .reach_from_planet_key = try alloc.dupe(u8, reach.from_planet_key),
                .text = p.record.text,
                .intrigue = p.record.id,
            };
            news_count += 1;
        }
    }

    for (prepared[0..n]) |p| {
        gs.intrigues.putAssumeCapacity(p.record.id, p.record);
        if (p.log) |entry| gs.commitLog(entry);
        if (p.item) |item| gs.news_items.putAssumeCapacity(item.id, item);
    }
    consequences.commit(gs);
    gs.next_intrigue_id += @intCast(n);
    gs.next_news_id += news_count;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng.prngs[@intFromEnum(rng_mod.Stream.politics)];
}

// ---------------------------------------------------------------- loading

/// A loaded campaign's intrigue records and depositions keep every
/// invariant `runMonthly` and resolution keep (rule 47; decisions N1, N7,
/// N10). Runs after `politics.validate`, before `news.validate`.
/// `CorruptSave` for: a counter of 0; a record id that is none, differs
/// from its key, is not above the one before it or is at or past
/// `next_intrigue_id`; a day after today or not the 1st of a month
/// (`Clock.dateOf`); a template that is no `intrigues` row; a subject or
/// object the campaign does not hold, or one personage as both; a world
/// other than `worldOf` its row's effect and personages; empty text or
/// text that is not UTF-8; a `depose_vassal` record whose object is not
/// deposed on its day. And every deposed personage has exactly one source:
/// a conflict whose resolution deposed it on its deposition day
/// (`politics.resolutionDeposed`), or a `depose_vassal` record whose
/// object it is on that day.
pub fn validate(gs: *const GameState) error{CorruptSave}!void {
    if (gs.next_intrigue_id == 0) return error.CorruptSave;
    var previous: u32 = @intFromEnum(types.IntrigueId.none);
    for (gs.intrigues.keys(), gs.intrigues.values()) |id, *rec| {
        if (rec.id != id or @intFromEnum(id) <= previous or @intFromEnum(id) >= gs.next_intrigue_id) return error.CorruptSave;
        previous = @intFromEnum(id);
        const date = gs.clock.dateOf(rec.day) catch return error.CorruptSave;
        if (date.day != 1) return error.CorruptSave;
        const row = political_event.findIntrigue(rec.template_key) orelse return error.CorruptSave;
        if (rec.subject == rec.object) return error.CorruptSave;
        const subject = gs.personages.getPtr(rec.subject) orelse return error.CorruptSave;
        const object = gs.personages.getPtr(rec.object) orelse return error.CorruptSave;
        if (planet.find(rec.world_key) == null) return error.CorruptSave;
        if (!std.mem.eql(u8, rec.world_key, worldOf(row.effect, subject, object))) return error.CorruptSave;
        if (rec.text.len == 0 or !std.unicode.utf8ValidateSlice(rec.text)) return error.CorruptSave;
        if (row.effect == .depose_vassal and (object.status != .deposed or object.deposed_day != rec.day)) return error.CorruptSave;
    }
    for (gs.personages.values()) |*p| {
        const day = p.deposed_day orelse continue;
        var sources: usize = 0;
        for (gs.conflicts.values()) |*c| sources += @intFromBool(try politics.resolutionDeposed(c, p.id, day));
        for (gs.intrigues.values()) |*rec| {
            if (rec.object != p.id or rec.day != day) continue;
            const row = political_event.findIntrigue(rec.template_key) orelse return error.CorruptSave;
            sources += @intFromBool(row.effect == .depose_vassal);
        }
        if (sources != 1) return error.CorruptSave;
    }
}

// ---- Tests ----

const commands = @import("commands.zig");
const digest = @import("digest.zig");
const campaign_backup = @import("campaign_backup.zig");

fn createdForTest(gs: *GameState) !void {
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
}

/// Step the calendar to the next 1st of the month, running no phase.
fn toMonthStartForTest(gs: *GameState) void {
    gs.clock.advance();
    while (gs.clock.date.day != 1) gs.clock.advance();
}

/// Two active rulers whose seats lie within `relation_reach_ly` and whose
/// factions `kind` allows, holding neither an ally nor a rival relation and
/// no grudge either way, plus a third ruler `kind` allows toward the first
/// beyond reach. Tests only.
const PairForTest = struct { a: *Personage, b: *Personage, far: *Personage };

fn pairForTest(gs: *GameState, kind: personage.RelationKind) !PairForTest {
    const people = gs.personages.values();
    for (people) |*a| {
        if (a.role != .planetary_ruler) continue;
        const seat_a = planet.find(a.seat_planet_key).?;
        var near: ?*Personage = null;
        var far: ?*Personage = null;
        for (people) |*b| {
            if (b.id == a.id or b.role != .planetary_ruler) continue;
            if (!personage.drawnRelationFactionsAllowed(kind, a.faction_key, b.faction_key)) continue;
            if (personage_relations.holds(gs, &no_changes, a.id, b.id, .ally) or personage_relations.holds(gs, &no_changes, a.id, b.id, .rival)) continue;
            if (personage_relations.holds(gs, &no_changes, a.id, b.id, .grudge) or personage_relations.holds(gs, &no_changes, b.id, a.id, .grudge)) continue;
            const reach = personage.inRelationReach(seat_a, planet.find(b.seat_planet_key).?);
            if (reach and near == null) near = b;
            if (!reach and far == null) far = b;
        }
        if (near != null and far != null) return .{ .a = a, .b = near.?, .far = far.? };
    }
    return error.TestNoPair;
}

test "swear_grudge admits two active rulers in reach whose factions allow a grudge and no grudge yet, and refuses each precondition failing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95001 });
    defer gs.deinit();
    try createdForTest(&gs);
    const pair = try pairForTest(&gs, .grudge);
    try std.testing.expect(swearGrudgeAllowed(&gs, pair.a, pair.b));
    // Out of reach, the same personage, or an object that is no ruler.
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, pair.far));
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, pair.a));
    const leader = for (gs.personages.values()) |*p| {
        if (p.role == .faction_leader) break p;
    } else unreachable;
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, leader));
    // A grudge already held that way; the other way does not count.
    try gs.personage_relations.append(gs.allocator(), .{ .from = pair.b.id, .to = pair.a.id, .kind = .grudge, .weight = 5 });
    try std.testing.expect(swearGrudgeAllowed(&gs, pair.a, pair.b));
    try gs.personage_relations.append(gs.allocator(), .{ .from = pair.a.id, .to = pair.b.id, .kind = .grudge, .weight = 5 });
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, pair.b));
    gs.personage_relations.items.len -= 2;
    // A deposed subject or object.
    pair.b.status = .deposed;
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, pair.b));
    pair.b.status = .active;
    pair.a.status = .deposed;
    try std.testing.expect(!swearGrudgeAllowed(&gs, pair.a, pair.b));
    pair.a.status = .active;
    // Factions that allow no grudge: an ally pair in reach.
    const allies = try pairForTest(&gs, .ally);
    try std.testing.expect(!swearGrudgeAllowed(&gs, allies.a, allies.b));
}

test "form_alliance admits two active rulers in reach whose factions allow an ally and that hold no ally or rival, and refuses each precondition failing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95002 });
    defer gs.deinit();
    try createdForTest(&gs);
    const pair = try pairForTest(&gs, .ally);
    try std.testing.expect(formAllianceAllowed(&gs, pair.a, pair.b));
    try std.testing.expect(formAllianceAllowed(&gs, pair.b, pair.a));
    try std.testing.expect(!formAllianceAllowed(&gs, pair.a, pair.far));
    try std.testing.expect(!formAllianceAllowed(&gs, pair.a, pair.a));
    for ([_]personage.RelationKind{ .ally, .rival }) |kind| {
        try gs.personage_relations.append(gs.allocator(), personage_relations.oriented(kind, pair.a.id, pair.b.id, 5));
        try std.testing.expect(!formAllianceAllowed(&gs, pair.a, pair.b));
        gs.personage_relations.items.len -= 1;
    }
    pair.b.status = .deposed;
    try std.testing.expect(!formAllianceAllowed(&gs, pair.a, pair.b));
    pair.b.status = .active;
    const foes = try pairForTest(&gs, .grudge);
    try std.testing.expect(!formAllianceAllowed(&gs, foes.a, foes.b));
}

test "break_alliance admits an allied pair of active personages either way and refuses a pair without an ally relation or with a deposed member" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95003 });
    defer gs.deinit();
    try createdForTest(&gs);
    const pair = try pairForTest(&gs, .ally);
    try std.testing.expect(!breakAllianceAllowed(&gs, pair.a, pair.b));
    try gs.personage_relations.append(gs.allocator(), personage_relations.oriented(.ally, pair.a.id, pair.b.id, 5));
    try std.testing.expect(breakAllianceAllowed(&gs, pair.a, pair.b));
    try std.testing.expect(breakAllianceAllowed(&gs, pair.b, pair.a));
    try std.testing.expect(!breakAllianceAllowed(&gs, pair.a, pair.a));
    pair.a.status = .deposed;
    try std.testing.expect(!breakAllianceAllowed(&gs, pair.a, pair.b));
    try std.testing.expect(!breakAllianceAllowed(&gs, pair.b, pair.a));
}

/// A faction leader, one of its vassals and the index of that vassal's
/// liege relation. Tests only.
fn vassalForTest(gs: *GameState) !struct { leader: *Personage, vassal: *Personage, liege: usize } {
    for (gs.personage_relations.items, 0..) |rel, i| {
        if (rel.kind != .liege) continue;
        return .{ .leader = gs.personages.getPtr(rel.to).?, .vassal = gs.personages.getPtr(rel.from).?, .liege = i };
    }
    return error.TestNoLiege;
}

test "depose_vassal admits a leader over its vassal of loyalty at most 25 and refuses 26, another leader's vassal, a deposed vassal, a ruler as subject and a party to an unresolved conflict" {
    // Decisions N7, N9.
    try std.testing.expectEqual(@as(u8, 25), tuning.politics.intrigue_depose_loyalty_max);
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95004 });
    defer gs.deinit();
    try createdForTest(&gs);
    const v = try vassalForTest(&gs);
    gs.personage_relations.items[v.liege].weight = 25;
    try std.testing.expect(deposeVassalAllowed(&gs, v.leader, v.vassal));
    gs.personage_relations.items[v.liege].weight = 26;
    try std.testing.expect(!deposeVassalAllowed(&gs, v.leader, v.vassal));
    gs.personage_relations.items[v.liege].weight = 1;
    try std.testing.expect(deposeVassalAllowed(&gs, v.leader, v.vassal));
    // Another leader, or the vassal acting on its leader.
    const other = for (gs.personages.values()) |*p| {
        if (p.role == .faction_leader and p.id != v.leader.id) break p;
    } else unreachable;
    try std.testing.expect(!deposeVassalAllowed(&gs, other, v.vassal));
    try std.testing.expect(!deposeVassalAllowed(&gs, v.vassal, v.leader));
    v.vassal.status = .deposed;
    v.vassal.deposed_day = 0;
    try std.testing.expect(!deposeVassalAllowed(&gs, v.leader, v.vassal));
    v.vassal.status = .active;
    v.vassal.deposed_day = null;
    // An unresolved offensive conflict naming it as defender: refused while
    // it runs, admitted once it is resolved.
    const id = try politics.openConflictForTest(&gs, v.vassal.seat_planet_key, "border_grab");
    try std.testing.expect(!deposeVassalAllowed(&gs, v.leader, v.vassal));
    gs.conflicts.getPtr(id).?.outcome = .defender_held;
    try std.testing.expect(deposeVassalAllowed(&gs, v.leader, v.vassal));
    // As its instigator.
    gs.conflicts.getPtr(id).?.outcome = null;
    gs.conflicts.getPtr(id).?.defender.personage = v.leader.id;
    gs.conflicts.getPtr(id).?.instigator = v.vassal.id;
    try std.testing.expect(!deposeVassalAllowed(&gs, v.leader, v.vassal));
}

/// A campaign founded in 3020, so every personage is procedural and its
/// motives may be set, at its first 1st, whose only intrigue candidate is
/// `leader` removing `vassal`: every ruler holds no grudge, alliance or
/// break motive, every other leader no removal motive, and every other
/// liege a loyalty above the bound. Tests only.
pub fn onlyRemovalForTest(gs: *GameState) !struct { leader: types.PersonageId, vassal: types.PersonageId } {
    std.debug.assert(@import("builtin").is_test);
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer, .start_year = 3020 } });
    toMonthStartForTest(gs);
    const v = try vassalForTest(gs);
    const leader = v.leader.id;
    const vassal = v.vassal.id;
    var quiet = personage.Motives.initEmpty();
    quiet.insert(.profit);
    quiet.insert(.secession);
    for (gs.personages.values()) |*p| {
        if (p.id == leader) {
            var m = personage.Motives.initEmpty();
            m.insert(.reform);
            m.insert(.profit);
            p.motives = m;
        } else p.motives = quiet;
    }
    for (gs.personage_relations.items, 0..) |*rel, i| if (rel.kind == .liege) {
        rel.weight = if (i == v.liege) 20 else 100;
    };
    const pool = try candidates(std.testing.allocator, gs);
    defer std.testing.allocator.free(pool);
    try std.testing.expectEqual(@as(usize, 1), pool.len);
    return .{ .leader = leader, .vassal = vassal };
}

test "a governor removed by its liege is deposed today, its successor seated, and the record holds the rendered sentence and the object's world" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95005 });
    defer gs.deinit();
    const only = try onlyRemovalForTest(&gs);
    const vassal = gs.personages.get(only.vassal).?;
    const next_personage = gs.next_personage_id;
    const expected_text = try politics.templateText(std.testing.allocator, &gs, .{ .instigator = only.leader, .target = only.vassal, .world_key = vassal.seat_planet_key }, political_event.findIntrigue("governor_removed").?.sentence);
    defer std.testing.allocator.free(expected_text);
    try runMonthly(&gs);
    try std.testing.expectEqual(@as(usize, 1), gs.intrigues.count());
    const rec = gs.intrigues.values()[0];
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(rec.id));
    try std.testing.expectEqual(@as(u32, 2), gs.next_intrigue_id);
    try std.testing.expectEqual(gs.clock.day_index, rec.day);
    try std.testing.expectEqualStrings("governor_removed", rec.template_key);
    try std.testing.expectEqual(only.leader, rec.subject);
    try std.testing.expectEqual(only.vassal, rec.object);
    try std.testing.expectEqualStrings(vassal.seat_planet_key, rec.world_key);
    try std.testing.expectEqualStrings(expected_text, rec.text);
    const deposed = gs.personages.get(only.vassal).?;
    try std.testing.expectEqual(personage.Status.deposed, deposed.status);
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index), deposed.deposed_day);
    const successor = gs.personages.get(@enumFromInt(next_personage)).?;
    try std.testing.expect(personage.rulesWorld(&successor, vassal.seat_planet_key));
    try std.testing.expectEqual(next_personage + 1, gs.next_personage_id);
    try validate(&gs);
    try personages.validate(&gs);
    try personage_relations.validate(&gs);
    // The deposed governor is never drawn again.
    for (try candidates(gs.allocator(), &gs)) |c| {
        try std.testing.expect(c.object != gs.personages.getIndex(only.vassal).? and c.subject != gs.personages.getIndex(only.vassal).?);
    }
}

test "the month draws at most intrigues_per_month, no personage twice, each effect through its owner and each record its own id" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95006 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    const pool = try candidates(std.testing.allocator, &gs);
    defer std.testing.allocator.free(pool);
    try std.testing.expect(pool.len > tuning.politics.intrigues_per_month);
    const relations_before = try std.testing.allocator.dupe(personage.Relation, gs.personage_relations.items);
    defer std.testing.allocator.free(relations_before);
    try runMonthly(&gs);
    try std.testing.expectEqual(@as(usize, tuning.politics.intrigues_per_month), gs.intrigues.count());
    var seen: std.ArrayListUnmanaged(types.PersonageId) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (gs.intrigues.values(), 1..) |rec, want| {
        try std.testing.expectEqual(@as(u32, @intCast(want)), @intFromEnum(rec.id));
        for (seen.items) |id| try std.testing.expect(id != rec.subject and id != rec.object);
        try seen.append(std.testing.allocator, rec.subject);
        try seen.append(std.testing.allocator, rec.object);
        const row = political_event.findIntrigue(rec.template_key).?;
        const was = struct {
            fn held(list: []const personage.Relation, a: types.PersonageId, b: types.PersonageId, kind: personage.RelationKind) bool {
                for (list) |rel| if (rel.kind == kind and ((rel.from == a and rel.to == b) or (kind.symmetric() and rel.from == b and rel.to == a))) return true;
                return false;
            }
        };
        switch (row.effect) {
            .swear_grudge => {
                try std.testing.expect(!was.held(relations_before, rec.subject, rec.object, .grudge));
                try std.testing.expect(was.held(gs.personage_relations.items, rec.subject, rec.object, .grudge));
            },
            .form_alliance => {
                try std.testing.expect(!was.held(relations_before, rec.subject, rec.object, .ally));
                try std.testing.expect(was.held(gs.personage_relations.items, rec.subject, rec.object, .ally));
            },
            .break_alliance => {
                try std.testing.expect(was.held(relations_before, rec.subject, rec.object, .ally));
                try std.testing.expect(!was.held(gs.personage_relations.items, rec.subject, rec.object, .ally));
            },
            .depose_vassal => try std.testing.expectEqual(personage.Status.deposed, gs.personages.get(rec.object).?.status),
        }
    }
    try validate(&gs);
    try personages.validate(&gs);
    try personage_relations.validate(&gs);
}

test "a subject's object within relation reach is a candidate and the same object beyond it is not, and the far one is never drawn" {
    // Rules 22, 23, 71: an intrigue's locality is the seats' distance.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95007 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    const pair = try pairForTest(&gs, .grudge);
    // The subject swears grudges; nothing else acts.
    var quiet = personage.Motives.initEmpty();
    quiet.insert(.profit);
    quiet.insert(.secession);
    for (gs.personages.values()) |*p| p.motives = quiet;
    var revenge = quiet;
    revenge.insert(.revenge);
    revenge.remove(.secession);
    pair.a.motives = revenge;
    const pool = try candidates(std.testing.allocator, &gs);
    defer std.testing.allocator.free(pool);
    const a = gs.personages.getIndex(pair.a.id).?;
    const near = gs.personages.getIndex(pair.b.id).?;
    const far = gs.personages.getIndex(pair.far.id).?;
    var found_near = false;
    for (pool) |c| {
        try std.testing.expectEqual(a, c.subject);
        try std.testing.expect(c.object != far);
        found_near = found_near or c.object == near;
    }
    try std.testing.expect(found_near);
    try runMonthly(&gs);
    try std.testing.expectEqual(@as(usize, 1), gs.intrigues.count());
    try std.testing.expect(gs.intrigues.values()[0].object != pair.far.id);
}

/// A world no farther than news reach from none of `keys`. Tests only.
fn farFromForTest(keys: []const []const u8) []const u8 {
    for (planet.catalog) |*w| {
        const clear = for (keys) |k| {
            if (news.withinReach(planet.distanceLy(w, planet.find(k).?))) break false;
        } else true;
        if (clear) return w.key;
    }
    unreachable;
}

test "an intrigue a presence hears is one [politics] line and one notable intrigue item naming its record and no conflict, and out of reach neither, the intrigues alike" {
    // Decisions N10, G1, D11; rule 71.
    var probe = GameState.init(std.testing.allocator, .{ .seed = 95008 });
    defer probe.deinit();
    try createdForTest(&probe);
    toMonthStartForTest(&probe);
    try runMonthly(&probe);
    try std.testing.expect(probe.intrigues.count() > 0);
    const first_world = probe.intrigues.values()[0].world_key;
    var worlds: [tuning.politics.intrigues_per_month][]const u8 = undefined;
    for (probe.intrigues.values(), 0..) |rec, i| worlds[i] = rec.world_key;
    const far = farFromForTest(worlds[0..probe.intrigues.count()]);

    var heard = GameState.init(std.testing.allocator, .{ .seed = 95008 });
    defer heard.deinit();
    var unheard = GameState.init(std.testing.allocator, .{ .seed = 95008 });
    defer unheard.deinit();
    for ([_]*GameState{ &heard, &unheard }, [_][]const u8{ first_world, far }) |g, hq_world| {
        try createdForTest(g);
        toMonthStartForTest(g);
        g.hqs.getPtr(g.seat()).?.planet_key = hq_world;
        try runMonthly(g);
    }
    // The same intrigues, records and draws.
    try std.testing.expectEqual(heard.intrigues.count(), unheard.intrigues.count());
    for (heard.intrigues.values(), unheard.intrigues.values()) |h, u| try std.testing.expectEqualDeep(h, u);
    try std.testing.expectEqualSlices(u8, &heard.rng.encode(.politics), &unheard.rng.encode(.politics));
    var hp = std.hash.Wyhash.init(0);
    var up = std.hash.Wyhash.init(0);
    digest.update(&hp, heard.personages);
    digest.update(&hp, heard.personage_relations);
    digest.update(&up, unheard.personages);
    digest.update(&up, unheard.personage_relations);
    try std.testing.expectEqual(hp.final(), up.final());
    // News in reach only.
    try std.testing.expectEqual(@as(usize, 0), unheard.news_items.count());
    try std.testing.expect(heard.news_items.count() >= 1);
    const item = heard.news_items.values()[0];
    const rec = heard.intrigues.values()[0];
    try std.testing.expectEqual(news_dom.NewsKind.intrigue, item.kind);
    try std.testing.expectEqual(types.ConflictId.none, item.conflict);
    try std.testing.expectEqual(rec.id, item.intrigue);
    try std.testing.expectEqual(news_dom.Severity.notable, news_dom.severity(item.kind));
    try std.testing.expectEqualStrings(rec.text, item.text);
    try std.testing.expectEqualStrings(first_world, item.reach_from_planet_key);
    var lines: usize = 0;
    for (heard.event_log.items) |e| if (e.category == .politics) {
        lines += 1;
        try std.testing.expect(std.mem.endsWith(u8, e.text, try std.fmt.allocPrint(heard.allocator(), "[politics] {s}", .{heard.news_items.values()[lines - 1].text})));
    };
    try std.testing.expectEqual(heard.news_items.count(), lines);
    for (unheard.event_log.items) |e| try std.testing.expect(e.category != .politics);
    try news.validate(&heard);
    try news.validate(&unheard);
    try validate(&heard);
}

test "two campaigns on one seed draw the same intrigues, and a day other than the 1st draws none and leaves .politics unchanged" {
    var a = GameState.init(std.testing.allocator, .{ .seed = 95009 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 95009 });
    defer b.deinit();
    for ([_]*GameState{ &a, &b }) |g| {
        try createdForTest(g);
        // The 2nd: no due conflict, no month start.
        g.clock.advance();
        try std.testing.expect(g.clock.date.day != 1);
        const politics_before = g.rng.encode(.politics);
        try politics.advanceWorld(g);
        try std.testing.expectEqualSlices(u8, &politics_before, &g.rng.encode(.politics));
        try std.testing.expectEqual(@as(usize, 0), g.intrigues.count());
        toMonthStartForTest(g);
        try politics.advanceWorld(g);
    }
    try std.testing.expect(a.intrigues.count() > 0);
    try std.testing.expectEqual(digest.stateHash(&a), digest.stateHash(&b));
    for (a.intrigues.values(), b.intrigues.values()) |x, y| try std.testing.expectEqualDeep(x, y);
}

test "an intrigue step that fails at any allocation leaves the campaign unchanged, and the retry is the unfailed step" {
    // Rules 12, 69: everything is prepared before the first mutation.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95010 });
    defer gs.deinit();
    const only = try onlyRemovalForTest(&gs);
    gs.hqs.getPtr(gs.seat()).?.planet_key = gs.personages.get(only.vassal).?.seat_planet_key;
    const before = digest.stateHash(&gs);
    var i: usize = 0;
    const retried = while (true) : (i += 1) {
        var copy = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&copy);
        var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
        const backing = copy.arena.child_allocator;
        copy.arena.child_allocator = failing.allocator();
        defer copy.arena.child_allocator = backing;
        if (runMonthly(&copy)) |_| {
            try std.testing.expect(i > 0);
            break digest.stateHash(&copy);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&copy));
        }
    };
    try runMonthly(&gs);
    try std.testing.expectEqual(@as(usize, 1), gs.intrigues.count());
    try std.testing.expectEqual(@as(usize, 1), gs.news_items.count());
    try std.testing.expectEqual(digest.stateHash(&gs), retried);
}

test "a counter of 0 refuses the step and changes nothing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95011 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    gs.next_intrigue_id = 0;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.CorruptSave, runMonthly(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "the loader refuses a malformed intrigue record, ids out of order, a deposition with no source or two, and a removal whose object is not deposed on its day" {
    // Rule 47; decisions N1, N7.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95012 });
    defer gs.deinit();
    const only = try onlyRemovalForTest(&gs);
    try runMonthly(&gs);
    try validate(&gs);
    const rec = gs.intrigues.getPtr(@enumFromInt(1)).?;
    const good = rec.*;
    const Mutation = struct { name: []const u8, apply: *const fn (*personage.Intrigue, *GameState) void };
    const mutations = [_]Mutation{
        .{ .name = "an id at the counter", .apply = struct {
            fn f(_: *personage.Intrigue, g: *GameState) void {
                g.next_intrigue_id = 1;
            }
        }.f },
        .{ .name = "a day after today", .apply = struct {
            fn f(r: *personage.Intrigue, g: *GameState) void {
                r.day = g.clock.day_index + 1;
            }
        }.f },
        .{ .name = "a day not on a 1st", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.day -= 1;
            }
        }.f },
        .{ .name = "an unknown template", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.template_key = "border_grab";
            }
        }.f },
        .{ .name = "a missing subject", .apply = struct {
            fn f(r: *personage.Intrigue, g: *GameState) void {
                r.subject = @enumFromInt(g.next_personage_id);
            }
        }.f },
        .{ .name = "one personage as both", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.subject = r.object;
            }
        }.f },
        .{ .name = "another world", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.world_key = if (std.mem.eql(u8, r.world_key, "skye")) "tharkad" else "skye";
            }
        }.f },
        .{ .name = "a world off the map", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.world_key = "nowhere";
            }
        }.f },
        .{ .name = "empty text", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.text = "";
            }
        }.f },
        .{ .name = "text that is not UTF-8", .apply = struct {
            fn f(r: *personage.Intrigue, _: *GameState) void {
                r.text = "\xff";
            }
        }.f },
        .{ .name = "a removal of a governor deposed another day", .apply = struct {
            fn f(r: *personage.Intrigue, g: *GameState) void {
                g.personages.getPtr(r.object).?.deposed_day = r.day - 1;
            }
        }.f },
    };
    for (mutations) |m| {
        errdefer std.debug.print("intrigue refusal: {s}\n", .{m.name});
        const next = gs.next_intrigue_id;
        const object = gs.personages.get(only.vassal).?;
        m.apply(rec, &gs);
        try std.testing.expectError(error.CorruptSave, validate(&gs));
        rec.* = good;
        gs.next_intrigue_id = next;
        gs.personages.getPtr(only.vassal).?.* = object;
        try validate(&gs);
    }
    // A deposition with no source: the record removed.
    _ = gs.intrigues.orderedRemove(rec.id);
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    try gs.intrigues.put(gs.allocator(), good.id, good);
    try validate(&gs);
    // Two sources: a resolved deposing conflict won against it on that day.
    const opened = try politics.openConflictForTest(&gs, gs.personages.get(only.vassal).?.seat_planet_key, "border_grab");
    var c = gs.conflicts.get(opened).?;
    c.defender.personage = only.vassal;
    c.outcome = .aggressor_won;
    c.expires_day = good.day;
    gs.conflicts.getPtr(c.id).?.* = c;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    gs.conflicts.getPtr(c.id).?.template_key = "supply_raid";
    try validate(&gs);
    // Ids out of map order: a second record, valid after the first, is
    // refused before it.
    const grudge = political_event.findIntrigue("grudge_sworn").?;
    const second: personage.Intrigue = .{
        .id = @enumFromInt(gs.next_intrigue_id),
        .day = good.day,
        .template_key = grudge.key,
        .subject = good.subject,
        .object = good.object,
        .world_key = worldOf(grudge.effect, gs.personages.getPtr(good.subject).?, gs.personages.getPtr(good.object).?),
        .text = good.text,
    };
    gs.next_intrigue_id += 1;
    try gs.intrigues.put(gs.allocator(), second.id, second);
    try validate(&gs);
    _ = gs.intrigues.orderedRemove(good.id);
    try gs.intrigues.put(gs.allocator(), good.id, good);
    try std.testing.expectEqual(second.id, gs.intrigues.keys()[0]);
    try std.testing.expectError(error.CorruptSave, validate(&gs));
    // A counter of 0.
    gs.next_intrigue_id = 0;
    try std.testing.expectError(error.CorruptSave, validate(&gs));
}
