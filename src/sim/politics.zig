//! The political world's progression (docs/p5d-conflict-world-design.md §C,
//! §E, §K "Progression is independent of the player"; P5d.1e, P5d.1f,
//! P5d.1g, P5d.1m, P5d.1n.1, P5d.1n.2). `advanceWorld`, the markets-phase
//! owner, moves due conflicts through discovery, the strike and NPC-only
//! resolution, each one news when a presence hears it (`news.newsReach`),
//! a resolution with its personage consequences (deposition, grudge,
//! standing; `prepareResolution`), and on the 1st keeps every
//! hiring world's standing garrison or training need (`maintainStanding`),
//! has `runSchemes` open new offensive conflicts from the
//! `political_events.zon` opening templates, has `threatEmerges` open
//! threats to the needs a contract holds on station, and has
//! `intrigue.runMonthly` draw the month's intrigues; between an offensive
//! conflict's strike and its resolution its scheduled beats change its
//! forces, and the held positions they move follow (P5d.1n.1). Also the
//! one template-sentence formatter, the one position-opposition owner and
//! the load-time check every campaign's conflicts and beats keep. A
//! standing need stands down only once no contract it backs runs, and
//! draws a threat only while one holds
//! it on station; no other player state, presence or visibility is an
//! input to progression. The contract board posts its positions from these
//! conflicts (`contract_market.refresh`).
//! No MekHQ counterpart: MekHQ has no persistent political conflicts
//! (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const planet = @import("../domain/planet.zig");
const faction = @import("../domain/faction.zig");
const personage = @import("../domain/personage.zig");
const political_event = @import("../domain/political_event.zig");
const conflict = @import("../domain/conflict.zig");
const contract_mod = @import("../domain/contract.zig");
const opfor = @import("../domain/opfor.zig");
const world_state_dom = @import("../domain/world_state.zig");
const clock = @import("../domain/clock.zig");
const logistics = @import("../econ/logistics.zig");
const personages = @import("personages.zig");
const personage_relations = @import("personage_relations.zig");
const intrigue = @import("intrigue.zig");
const world_state = @import("world_state.zig");
const news_dom = @import("../domain/news.zig");
const news = @import("news.zig");
const merc_contracts = @import("merc_contracts.zig");
const table = @import("table.zig");
const rng_mod = @import("rng.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;

const Conflict = conflict.Conflict;
const Row = political_event.Row;

const world_count = planet.catalog.len;
const faction_count = faction.table.len;

comptime {
    std.debug.assert(world_count <= std.math.maxInt(u16));
    std.debug.assert(faction_count <= std.math.maxInt(u8));
    std.debug.assert(political_event.table.events.len <= std.math.maxInt(u16));
}

// Every build checks what the template table shows the player (rules 33,
// 58): each name and the literal text of each cause, beat and intrigue
// sentence is markup-safe.
comptime {
    @setEvalBranchQuota(1_000_000);
    const file = "data/tables/political_events.zon: ";
    for (political_event.table.events) |row| {
        if (!table.markupSafe(row.name)) @compileError(file ++ "a name is not markup-safe: " ++ row.key);
        var parts = political_event.CauseParts.init(row.cause);
        while (parts.next() catch unreachable) |part| switch (part) {
            .text => |text| if (!table.markupSafe(text)) @compileError(file ++ "a cause is not markup-safe: " ++ row.key),
            .placeholder => {},
        };
    }
    for (political_event.table.beats) |row| {
        if (!table.markupSafe(row.name)) @compileError(file ++ "a name is not markup-safe: " ++ row.key);
        var parts = political_event.CauseParts.init(row.sentence);
        while (parts.next() catch unreachable) |part| switch (part) {
            .text => |text| if (!table.markupSafe(text)) @compileError(file ++ "a beat sentence is not markup-safe: " ++ row.key),
            .placeholder => {},
        };
    }
    for (political_event.table.intrigues) |row| {
        if (!table.markupSafe(row.name)) @compileError(file ++ "a name is not markup-safe: " ++ row.key);
        var parts = political_event.CauseParts.init(row.sentence);
        while (parts.next() catch unreachable) |part| switch (part) {
            .text => |text| if (!table.markupSafe(text)) @compileError(file ++ "an intrigue sentence is not markup-safe: " ++ row.key),
            .placeholder => {},
        };
    }
}

// ---------------------------------------------------------------- reading

/// What `runSchemes` reads of a campaign, resolved once per call so the
/// candidate scan is indexed: personages by their position in
/// `gs.personages`, worlds by `planet.catalog` position, factions by
/// `faction.table` position. The per-personage slices are sized to the
/// campaign's personages from the caller's operation scratch (rule 78);
/// `deinit` frees them.
const Context = struct {
    gs: *const GameState,
    today: u32,
    people: []const personage.Personage,
    /// Per personage: its seat world and its faction.
    seat: []?u16,
    faction_of: []?u8,
    /// Per world: its ruler (`personage.rulesWorld`) and its faction.
    ruler: [world_count]?u32,
    world_faction: [world_count]?u8,
    /// Worlds with an unresolved offensive conflict, and personages who
    /// instigated one; standing conflicts bar no scheme.
    contested: [world_count]bool,
    busy: []bool,
    /// Unresolved offensive conflicts.
    unresolved: usize,
    /// `personage.factionsHostile` between every pair.
    hostile: [faction_count][faction_count]bool,
    /// `beat[loser][winner]`: `winner` won a conflict against `loser`
    /// resolved within `recent_defeat_lookback_days`.
    beat: [faction_count][faction_count]bool,
    /// Factions with an `intelligence_chief` personage (decision E6).
    has_chief: [faction_count]bool,

    fn build(alloc: std.mem.Allocator, gs: *const GameState) error{ OutOfMemory, CorruptSave }!Context {
        const people = gs.personages.values();
        if (people.len > std.math.maxInt(u32)) return error.CorruptSave;
        const seat = try alloc.alloc(?u16, people.len);
        errdefer alloc.free(seat);
        const faction_of = try alloc.alloc(?u8, people.len);
        errdefer alloc.free(faction_of);
        const busy = try alloc.alloc(bool, people.len);
        errdefer alloc.free(busy);
        @memset(busy, false);
        var ctx: Context = .{
            .gs = gs,
            .today = gs.clock.day_index,
            .people = people,
            .seat = seat,
            .faction_of = faction_of,
            .ruler = [_]?u32{null} ** world_count,
            .world_faction = [_]?u8{null} ** world_count,
            .contested = [_]bool{false} ** world_count,
            .busy = busy,
            .unresolved = 0,
            .hostile = undefined,
            .beat = [_][faction_count]bool{[_]bool{false} ** faction_count} ** faction_count,
            .has_chief = [_]bool{false} ** faction_count,
        };
        for (faction.table, 0..) |a, i| for (faction.table, 0..) |b, j| {
            ctx.hostile[i][j] = personage.factionsHostile(a.key, b.key);
        };
        for (planet.catalog, 0..) |*w, wi| ctx.world_faction[wi] = factionIndex(w.faction);
        for (people, 0..) |*p, pi| {
            ctx.seat[pi] = worldIndex(p.seat_planet_key);
            ctx.faction_of[pi] = factionIndex(p.faction_key);
            if (ctx.seat[pi]) |wi| if (personage.rulesWorld(p, planet.catalog[wi].key)) {
                ctx.ruler[wi] = @intCast(pi);
            };
            if (p.role == .intelligence_chief) if (ctx.faction_of[pi]) |fi| {
                ctx.has_chief[fi] = true;
            };
        }
        for (gs.conflicts.values()) |*c| {
            if (c.family == .standing) continue;
            const o = conflict.offense(c) orelse return error.CorruptSave;
            if (c.outcome) |outcome| {
                if (ctx.today -| o.expires_day > tuning.politics.recent_defeat_lookback_days) continue;
                const a = factionIndex(o.aggressor.faction_key) orelse return error.CorruptSave;
                const d = factionIndex(c.defender.faction_key) orelse return error.CorruptSave;
                switch (outcome) {
                    .aggressor_won => ctx.beat[d][a] = true,
                    .defender_held => ctx.beat[a][d] = true,
                    .stood_down => return error.CorruptSave,
                }
                continue;
            }
            ctx.unresolved += 1;
            ctx.contested[worldIndex(c.planet_key) orelse return error.CorruptSave] = true;
            ctx.busy[gs.personages.getIndex(c.instigator) orelse return error.CorruptSave] = true;
        }
        return ctx;
    }

    fn deinit(self: *const Context, alloc: std.mem.Allocator) void {
        alloc.free(self.busy);
        alloc.free(self.faction_of);
        alloc.free(self.seat);
    }
};

/// Whether world `wi` is within `scheme_reach_ly` of the seat `from`.
fn inReach(from: ?u16, wi: usize) bool {
    const at = from orelse return false;
    return planet.distanceLy(&planet.catalog[at], &planet.catalog[wi]) <= tuning.politics.scheme_reach_ly;
}

fn worldIndex(key: []const u8) ?u16 {
    for (planet.catalog, 0..) |w, i| if (std.mem.eql(u8, w.key, key)) return @intCast(i);
    return null;
}

fn factionIndex(key: []const u8) ?u8 {
    for (faction.table, 0..) |f, i| if (std.mem.eql(u8, f.key, key)) return @intCast(i);
    return null;
}

// ---------------------------------------------------------------- the rules

/// Whether a personage may instigate a template (§C producer): it holds one
/// of the template's roles and at least one of its motives, and its faction
/// is the catch-all pirate bucket exactly when the template is a pirate's.
pub fn instigatorEligible(p: *const personage.Personage, row: *const Row) bool {
    const role_ok = for (row.instigator_roles) |role| {
        if (role == p.role) break true;
    } else false;
    const motive_ok = for (row.motives) |m| {
        if (p.motives.contains(m)) break true;
    } else false;
    const pirate = std.mem.eql(u8, p.faction_key, personage.catch_all_faction_key);
    return role_ok and motive_ok and pirate == row.pirate;
}

/// A candidate's draw weight (§C producer): the template's weight times one
/// plus the instigator's ambition (`personage.ambitionWeight`, the one
/// weight owner).
pub fn schemeWeight(row: *const Row, instigator: *const personage.Personage) u64 {
    return personage.ambitionWeight(row.weight, instigator);
}

/// `hostile_world`: a hiring world of another faction hostile to the
/// instigator's (`personage.factionsHostile`), within `scheme_reach_ly` of
/// the instigator's seat, with at least `min_industry`. The target is its
/// ruler.
fn hostileWorld(ctx: *const Context, pi: usize, wi: usize, min_industry: u8) ?u32 {
    const ruler = ctx.ruler[wi] orelse return null;
    const wf = ctx.world_faction[wi] orelse return null;
    const pf = ctx.faction_of[pi] orelse return null;
    if (wf == pf or !ctx.hostile[pf][wf]) return null;
    if (planet.catalog[wi].industry < min_industry) return null;
    if (!inReach(ctx.seat[pi], wi)) return null;
    return ruler;
}

/// `recent_victor_world`: a hiring world of another faction that won a
/// conflict against the instigator's faction resolved within
/// `recent_defeat_lookback_days`, within `scheme_reach_ly` of the
/// instigator's seat. The target is its ruler.
fn recentVictorWorld(ctx: *const Context, pi: usize, wi: usize) ?u32 {
    const ruler = ctx.ruler[wi] orelse return null;
    const wf = ctx.world_faction[wi] orelse return null;
    const pf = ctx.faction_of[pi] orelse return null;
    if (wf == pf or !ctx.beat[pf][wf]) return null;
    if (!inReach(ctx.seat[pi], wi)) return null;
    return ruler;
}

/// `grudge_seat` and `rival_seat`: the seat of a personage among `related`
/// (those the instigator bears a grudge, or its rivals, in relation order).
/// The target is the first one seated there.
fn relatedSeat(ctx: *const Context, related: []const u32, wi: usize) ?u32 {
    for (related) |q| if (seatIs(ctx.seat[q], wi)) return q;
    return null;
}

fn seatIs(seat: ?u16, wi: usize) bool {
    const at = seat orelse return false;
    return at == wi;
}

/// `ally_foe_world`: a hiring world hostile to the faction of one of
/// `allies`, within `scheme_reach_ly` of that ally's seat. The target is its
/// ruler.
fn allyFoeWorld(ctx: *const Context, allies: []const u32, wi: usize) ?u32 {
    const ruler = ctx.ruler[wi] orelse return null;
    const wf = ctx.world_faction[wi] orelse return null;
    for (allies) |a| {
        const af = ctx.faction_of[a] orelse continue;
        if (ctx.hostile[af][wf] and inReach(ctx.seat[a], wi)) return ruler;
    }
    return null;
}

/// `own_seat`: the instigator's own seat, when its loyalty to its liege
/// (the liege relation's weight) is at most `secession_loyalty_max`. The
/// target is the instigator.
fn ownSeat(ctx: *const Context, pi: usize, liege: ?Liege, wi: usize) ?u32 {
    const l = liege orelse return null;
    if (!seatIs(ctx.seat[pi], wi) or l.loyalty > tuning.politics.secession_loyalty_max) return null;
    return @intCast(pi);
}

const Liege = struct { index: u32, loyalty: u8 };

fn liegeOf(ctx: *const Context, id: types.PersonageId) ?Liege {
    for (ctx.gs.personage_relations.items) |rel| if (rel.kind == .liege and rel.from == id) {
        return .{ .index = @intCast(ctx.gs.personages.getIndex(rel.to) orelse return null), .loyalty = rel.weight };
    };
    return null;
}

/// The active personages `id` holds `kind` toward, in relation order: a
/// grudge from `id`, or a symmetric relation from either end. A deposed one
/// holds no seat to strike or to strike for (decision N13).
fn relatedTo(alloc: std.mem.Allocator, ctx: *const Context, id: types.PersonageId, kind: personage.RelationKind) error{OutOfMemory}![]u32 {
    var out: std.ArrayListUnmanaged(u32) = .empty;
    errdefer out.deinit(alloc);
    for (ctx.gs.personage_relations.items) |rel| {
        if (rel.kind != kind) continue;
        const other = if (rel.from == id) rel.to else if (kind.symmetric() and rel.to == id) rel.from else continue;
        const at = ctx.gs.personages.getIndex(other) orelse continue;
        if (!personage.active(&ctx.people[at])) continue;
        try out.append(alloc, @intCast(at));
    }
    return out.toOwnedSlice(alloc);
}

/// The world a faction's strike force stages from against `target` (§A,
/// D19): the faction's world nearest it by `planet.distanceLy`, never
/// `target` itself, ties in catalogue order; null when the faction holds
/// no other world. The one staging owner.
pub fn stagingWorld(faction_key: []const u8, target: *const planet.Planet) ?*const planet.Planet {
    return stagingWorldIn(planet.catalog, faction_key, target);
}

fn stagingWorldIn(worlds: []const planet.Planet, faction_key: []const u8, target: *const planet.Planet) ?*const planet.Planet {
    var best: ?*const planet.Planet = null;
    var best_ly: u32 = std.math.maxInt(u32);
    for (worlds) |*w| {
        if (!std.mem.eql(u8, w.faction, faction_key) or std.mem.eql(u8, w.key, target.key)) continue;
        const ly = planet.distanceLy(w, target);
        if (ly < best_ly) {
            best = w;
            best_ly = ly;
        }
    }
    return best;
}

/// Days the strike force travels from its staging world to the target:
/// the shared travel rule (`logistics.daysForJumps`).
fn travelDays(staging: *const planet.Planet, target: *const planet.Planet) u32 {
    return logistics.daysForJumps(planet.jumpsBetween(staging, target));
}

// ---------------------------------------------------------------- opening

/// One scheme a month may open: who instigates which template against
/// which world, the target personage, and its draw weight.
const Candidate = struct {
    instigator: u32,
    template: u16,
    world: u16,
    target: u32,
    weight: u64,
};

/// Where `candidates` looks: every world and `opening` template for
/// `runSchemes`, or one guarded world and its quiet-threat templates
/// (`political_event.quietThreat`) for `threatEmerges` (decision Q3).
const Scope = union(enum) {
    schemes,
    /// A `planet.catalog` index.
    threat: u16,
};

/// Every candidate scheme in `scope`, in personage order, then `opening`
/// template-file order, then catalogue order (§K step 3). A candidate's
/// instigator is active (decision N13), meets `instigatorEligible` and
/// instigated no unresolved offensive conflict; its target world has no
/// unresolved offensive conflict, passes the template's rule (whose target
/// personage is active), and the aggressor's faction has a world to stage
/// from. `alloc` owns the result.
fn candidates(alloc: std.mem.Allocator, ctx: *const Context, scope: Scope) error{OutOfMemory}![]Candidate {
    var out: std.ArrayListUnmanaged(Candidate) = .empty;
    errdefer out.deinit(alloc);
    for (ctx.people, 0..) |*p, pi| {
        if (ctx.busy[pi] or !personage.active(p)) continue;
        for (political_event.table.events, 0..) |*row, ti| {
            if (row.family != .opening or !instigatorEligible(p, row)) continue;
            if (scope == .threat and !political_event.quietThreat(row)) continue;
            const related: []u32 = switch (row.target) {
                .grudge_seat => try relatedTo(alloc, ctx, p.id, .grudge),
                .rival_seat => try relatedTo(alloc, ctx, p.id, .rival),
                .ally_foe_world => try relatedTo(alloc, ctx, p.id, .ally),
                .hostile_world, .recent_victor_world, .own_seat => &.{},
            };
            defer alloc.free(related);
            const liege = if (row.target == .own_seat) liegeOf(ctx, p.id) else null;
            for (0..world_count) |wi| {
                if (ctx.contested[wi]) continue;
                switch (scope) {
                    .schemes => {},
                    .threat => |guarded| if (wi != guarded) continue,
                }
                const target = switch (row.target) {
                    .hostile_world => hostileWorld(ctx, pi, wi, row.min_industry),
                    .recent_victor_world => recentVictorWorld(ctx, pi, wi),
                    .grudge_seat, .rival_seat => relatedSeat(ctx, related, wi),
                    .ally_foe_world => allyFoeWorld(ctx, related, wi),
                    .own_seat => ownSeat(ctx, pi, liege, wi),
                } orelse continue;
                const sides = sidesOf(ctx, @intCast(pi), row, @intCast(wi), target) orelse continue;
                if (stagingWorld(sides.aggressor.faction_key, &planet.catalog[wi]) == null) continue;
                try out.append(alloc, .{ .instigator = @intCast(pi), .template = @intCast(ti), .world = @intCast(wi), .target = target, .weight = schemeWeight(row, p) });
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

const Sides = struct { aggressor: conflict.Power, defender: conflict.Power };

/// A scheme's sides (§C): on the aggressor side the instigator and its
/// faction attack the target personage and the world's faction; on the
/// defender side (`own_seat`) the instigator's liege and its faction come
/// to retake the world from the instigator. Null for a defender-side
/// scheme without a liege.
fn sidesOf(ctx: *const Context, pi: u32, row: *const Row, wi: u16, target: u32) ?Sides {
    const p = &ctx.people[pi];
    const world_faction = planet.catalog[wi].faction;
    return switch (row.instigator_side) {
        .aggressor => .{
            .aggressor = .{ .faction_key = p.faction_key, .personage = p.id },
            .defender = .{ .faction_key = world_faction, .personage = ctx.people[target].id },
        },
        .defender => blk: {
            const liege = liegeOf(ctx, p.id) orelse return null;
            const l = &ctx.people[liege.index];
            break :blk .{
                .aggressor = .{ .faction_key = l.faction_key, .personage = l.id },
                .defender = .{ .faction_key = world_faction, .personage = p.id },
            };
        },
    };
}

/// The ids `runSchemes` opened, in draw order (rule 16), and what
/// `rollbackSchemes` restores.
pub const Opened = struct {
    ids: [tuning.politics.schemes_per_month]types.ConflictId = undefined,
    len: usize = 0,
    /// The `.politics` stream before the draws.
    prior_politics: std.Random.DefaultPrng = undefined,

    pub fn slice(self: *const Opened) []const types.ConflictId {
        return self.ids[0..self.len];
    }
};

/// Open this month's conflicts (§C producer, §A timeline; decisions E1, E6).
/// The caller runs it on the 1st of the month, after the day's due
/// transitions. In order, on `.politics`:
/// 1. every `candidates` entry is a scheme the month may open;
/// 2. up to `min(schemes_per_month, max_open_conflicts − unresolved)`
///    weighted draws (`schemeWeight`), each removing the candidates that
///    share its instigator or its target world;
/// 3. for each drawn scheme in draw order: the preparation days; the
///    staging world (`stagingWorld`); `strike_day = today + preparation +`
///    the travel from staging to target; the intelligence lag, less
///    `intel_chief_cut_days` when the defender's faction has an
///    `intelligence_chief`; `discovery_day` (`conflict.discoveryDay`); the
///    fighting days and `expires_day`; the defender's garrison
///    (`opfor.roll` for `garrison_duty`, scaled by `conflict.localForceLances`
///    with the world's security); the strike force (`opfor.roll` for the
///    template's `strike_kind`); and the gap to the first beat
///    (`beat_gap_days_min..beat_gap_days_max`), whose day after the strike
///    is `next_beat_day` when before `expires_day` (`conflict.nextBeatDay`;
///    decision B2).
/// A change to this order changes every campaign and needs a deliberate
/// re-pin. Nothing is logged: an opening is secret (§A). Validates and
/// prepares everything before the first mutation (rules 12, 16), so on
/// `OutOfMemory` or `CorruptSave` (a broken reference, or an id counter
/// that cannot hold the new ids) the campaign is unchanged.
pub fn runSchemes(gs: *GameState) error{ OutOfMemory, CorruptSave }!Opened {
    const scratch = gs.scratch();
    const ctx = try Context.build(scratch, gs);
    defer ctx.deinit(scratch);
    const pool = try candidates(scratch, &ctx, .schemes);
    defer scratch.free(pool);
    const live = try scratch.alloc(bool, pool.len);
    defer scratch.free(live);
    @memset(live, true);

    var rng = gs.rng;
    const r = rng.random(.politics);
    const draws = @min(@as(usize, tuning.politics.schemes_per_month), @as(usize, tuning.politics.max_open_conflicts) -| ctx.unresolved);
    var chosen: [tuning.politics.schemes_per_month]usize = undefined;
    var n: usize = 0;
    var total: u64 = 0;
    for (pool) |c| total += c.weight;
    while (n < draws and total > 0) : (n += 1) {
        var pick = r.uintLessThan(u64, total);
        const at = for (pool, live, 0..) |c, alive, i| {
            if (!alive) continue;
            if (pick < c.weight) break i;
            pick -= c.weight;
        } else unreachable;
        chosen[n] = at;
        const drawn = pool[at];
        for (pool, live) |c, *alive| if (alive.* and (c.instigator == drawn.instigator or c.world == drawn.world)) {
            alive.* = false;
            total -= c.weight;
        };
    }

    if (gs.next_conflict_id == 0 or gs.next_conflict_id > std.math.maxInt(u32) - n) return error.CorruptSave;
    var planned: [tuning.politics.schemes_per_month]Conflict = undefined;
    for (chosen[0..n], planned[0..n], 0..) |at, *c, i| {
        c.* = try plan(&ctx, &rng, pool[at], @enumFromInt(gs.next_conflict_id + @as(u32, @intCast(i))));
    }

    const alloc = gs.allocator();
    try gs.conflicts.ensureUnusedCapacity(alloc, n);
    for (planned[0..n]) |*c| {
        c.template_key = try alloc.dupe(u8, c.template_key);
        c.planet_key = try alloc.dupe(u8, c.planet_key);
        c.aggressor.?.faction_key = try alloc.dupe(u8, c.aggressor.?.faction_key);
        c.defender.faction_key = try alloc.dupe(u8, c.defender.faction_key);
        c.staging_planet_key = try alloc.dupe(u8, c.staging_planet_key.?);
    }

    var opened: Opened = .{ .prior_politics = gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] };
    for (planned[0..n]) |c| {
        gs.conflicts.putAssumeCapacity(c.id, c);
        opened.ids[opened.len] = c.id;
        opened.len += 1;
    }
    gs.next_conflict_id += @intCast(n);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng.prngs[@intFromEnum(rng_mod.Stream.politics)];
    return opened;
}

/// Undo a `runSchemes` (rule 12's rollback guard): the conflicts it opened
/// (last first, at the end of `gs.conflicts`), the id counter and
/// `.politics`.
fn rollbackSchemes(gs: *GameState, opened: *const Opened) void {
    for (0..opened.len) |_| _ = gs.conflicts.pop().?;
    gs.next_conflict_id -= @intCast(opened.len);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = opened.prior_politics;
}

// ---------------------------------------------------------------- threats

/// The ids `threatEmerges` opened, in standing-need order (rule 16), and
/// what `rollbackThreats` restores.
pub const Threats = struct {
    ids: [tuning.politics.max_open_conflicts]types.ConflictId = undefined,
    len: usize = 0,
    /// The `.politics` stream before the draws.
    prior_politics: std.Random.DefaultPrng = undefined,

    pub fn slice(self: *const Threats) []const types.ConflictId {
        return self.ids[0..self.len];
    }
};

/// Undo a `threatEmerges` (rule 12's rollback guard): the threats it opened
/// (last first, at the end of `gs.conflicts`), the id counter and
/// `.politics`.
fn rollbackThreats(gs: *GameState, threats: *const Threats) void {
    for (0..threats.len) |_| _ = gs.conflicts.pop().?;
    gs.next_conflict_id -= @intCast(threats.len);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = threats.prior_politics;
}

/// Whether a contract of any outfit holds standing need `id`'s position on
/// station (`.active`): the one player-state input to threat emergence
/// (docs/p5d-conflict-world-design.md §E, §K; decision Q1). Only the
/// player's can, since no NPC hire takes a standing position
/// (`conflict.hireStationDay`). Pure.
fn heldOnStation(gs: *const GameState, id: types.ConflictId) bool {
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id == id and c.status == .active) return true;
    }
    return false;
}

/// Open this month's threats to garrisoned and trained worlds (§E "Threat
/// emergence"; decisions Q1–Q4). The caller runs it on the 1st of the
/// month, after `runSchemes`. On `.politics`, for each unresolved standing
/// conflict in `ConflictId` order whose position a contract holds on
/// station (`heldOnStation`), while the unresolved offensive conflicts are
/// below `max_open_conflicts` and its world has none: its candidates are
/// `candidates` restricted to its world and the quiet-threat templates
/// (`political_event.quietThreat`), with `runSchemes`'s instigator, target,
/// reach and staging rules; with none it draws nothing; else one draw below
/// `quiet_threat_chance_bp` is a threat, which picks a candidate by
/// `schemeWeight` and is planned by `runSchemes`'s step-3 rules (`plan`):
/// an offensive conflict on the need's world, opened today, whose
/// `parent_conflict` is the need, taking the next `ConflictId`. Each threat
/// bars its world and instigator, and counts toward the cap, for the needs
/// after it. Nothing is logged: an opening is secret (§A). Validates and
/// prepares everything before the first mutation (rules 12, 16), so on
/// `OutOfMemory` or `CorruptSave` (a broken reference, or an id counter
/// that cannot hold the new ids) the campaign is unchanged. Returns the
/// threats' ids.
pub fn threatEmerges(gs: *GameState) error{ OutOfMemory, CorruptSave }!Threats {
    const max = tuning.politics.max_open_conflicts;
    const scratch = gs.scratch();
    var ctx = try Context.build(scratch, gs);
    defer ctx.deinit(scratch);
    var rng = gs.rng;
    const r = rng.random(.politics);
    if (gs.next_conflict_id == 0) return error.CorruptSave;
    var planned: [max]Conflict = undefined;
    var n: usize = 0;
    for (gs.conflicts.values()) |*need| {
        if (need.family != .standing or need.outcome != null or !heldOnStation(gs, need.id)) continue;
        if (ctx.unresolved >= max) break;
        const wi = worldIndex(need.planet_key) orelse return error.CorruptSave;
        if (ctx.contested[wi]) continue;
        const pool = try candidates(scratch, &ctx, .{ .threat = wi });
        defer scratch.free(pool);
        if (pool.len == 0) continue;
        if (r.uintLessThan(u32, @intCast(types.full_bp)) >= tuning.politics.quiet_threat_chance_bp) continue;
        var total: u64 = 0;
        for (pool) |c| total += c.weight;
        var pick = r.uintLessThan(u64, total);
        const cand = for (pool) |c| {
            if (pick < c.weight) break c;
            pick -= c.weight;
        } else unreachable;
        if (@as(u64, gs.next_conflict_id) + n + 1 > std.math.maxInt(u32)) return error.CorruptSave;
        planned[n] = try plan(&ctx, &rng, cand, @enumFromInt(gs.next_conflict_id + @as(u32, @intCast(n))));
        planned[n].parent_conflict = need.id;
        n += 1;
        ctx.contested[wi] = true;
        ctx.busy[cand.instigator] = true;
        ctx.unresolved += 1;
    }

    const alloc = gs.allocator();
    try gs.conflicts.ensureUnusedCapacity(alloc, n);
    for (planned[0..n]) |*c| {
        c.template_key = try alloc.dupe(u8, c.template_key);
        c.planet_key = try alloc.dupe(u8, c.planet_key);
        c.aggressor.?.faction_key = try alloc.dupe(u8, c.aggressor.?.faction_key);
        c.defender.faction_key = try alloc.dupe(u8, c.defender.faction_key);
        c.staging_planet_key = try alloc.dupe(u8, c.staging_planet_key.?);
    }

    var threats: Threats = .{ .prior_politics = gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] };
    for (planned[0..n]) |c| {
        gs.conflicts.putAssumeCapacity(c.id, c);
        threats.ids[threats.len] = c.id;
        threats.len += 1;
    }
    gs.next_conflict_id += @intCast(n);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng.prngs[@intFromEnum(rng_mod.Stream.politics)];
    return threats;
}

/// The unresolved threat to standing need `standing_id`: the conflict whose
/// `parent_conflict` it is and that has no outcome (§E; decision Q5). At
/// most one, since a world holds at most one unresolved offensive
/// conflict. Null for any other id, `.none` included. Pure.
pub fn threatOf(gs: *const GameState, standing_id: types.ConflictId) ?*const Conflict {
    if (standing_id == .none) return null;
    for (gs.conflicts.values()) |*c| {
        if (c.parent_conflict == standing_id and c.outcome == null) return c;
    }
    return null;
}

/// The war conflict `id` belongs to for one side per war (§A "Both sides";
/// decisions D16, Q8): its parent for a threat to a standing need, else
/// itself, an unknown id included. Pure.
pub fn warOf(gs: *const GameState, id: types.ConflictId) types.ConflictId {
    const c = gs.conflicts.getPtr(id) orelse return id;
    return if (c.parent_conflict != .none) c.parent_conflict else id;
}

/// Who a position fights (§A "The opposing force is built from records").
pub const Opposition = struct {
    /// A `factions.zon` key.
    enemy_key: []const u8,
    /// Null for no opposing force.
    force: ?conflict.Force,
};

/// What a position on side `side` of conflict `conflict_id` faces on `day`
/// (decisions F4, Q5, B5): for an offensive conflict, the force facing that
/// side (`conflict.opposition`, as its beats leave it) and the other side's
/// faction; for a standing need, its open threat's aggressor faction and
/// strike force (`conflict.threatFacing` of `threatOf`), else no force and
/// the catch-all pirate bucket. The one opposition owner: posting,
/// acceptance, NPC hires, a threat's strike and resolution, a beat, and the
/// loader read it. Strings are the conflicts' or static. `CorruptSave` for
/// an unknown conflict or an offensive one with no faction on the other
/// side. Pure.
pub fn positionOpposition(gs: *const GameState, conflict_id: types.ConflictId, side: contract_mod.ConflictSide, day: u32) error{CorruptSave}!Opposition {
    const backer = gs.conflicts.getPtr(conflict_id) orelse return error.CorruptSave;
    return oppositionOf(backer, threatOf(gs, conflict_id), side, day);
}

/// `positionOpposition` of conflict `backer` whose unresolved threat, for a
/// standing need, is `threat` (null for none and for an offensive backer),
/// so a beat can ask what its holders face once its forces change before
/// it commits them. Pure.
fn oppositionOf(backer: *const Conflict, threat: ?*const Conflict, side: contract_mod.ConflictSide, day: u32) error{CorruptSave}!Opposition {
    switch (backer.family) {
        .offensive => return .{
            .enemy_key = conflict.sideFaction(backer, side.other()) orelse return error.CorruptSave,
            .force = conflict.opposition(backer, side),
        },
        .standing => {
            if (threat) |child| if (conflict.threatFacing(child, day)) |t| return .{ .enemy_key = t.enemy_key, .force = t.force };
            return .{ .enemy_key = personage.catch_all_faction_key, .force = null };
        },
    }
}

/// The `[threat]` notice's sentence (§E "a P5a stop and an inbox notice";
/// decision Q6): "<world> is threatened by <aggressor faction>: <cause>;
/// strike expected <eta>", the world and faction by name, the threat's cause
/// (`causeText`) and its strike day by `clock.etaText` from `day`. Plain
/// text, not escaped and not stored; `alloc` owns it. `CorruptSave` for a
/// world, faction or cause that does not resolve, or a conflict with no
/// aggressor side.
pub fn threatNoticeText(alloc: std.mem.Allocator, gs: *const GameState, child: *const Conflict, day: u32) CauseError![]const u8 {
    const o = conflict.offense(child) orelse return error.CorruptSave;
    const world = (planet.find(child.planet_key) orelse return error.CorruptSave).name;
    const aggressor = (faction.find(o.aggressor.faction_key) orelse return error.CorruptSave).name;
    const cause = try causeText(alloc, gs, child);
    defer alloc.free(cause);
    const eta = try clock.etaText(alloc, o.strike_day, day);
    defer alloc.free(eta);
    return std.fmt.allocPrint(alloc, "{s} is threatened by {s}: {s}; strike expected {s}", .{ world, aggressor, cause, eta });
}

/// One drawn scheme's conflict, its days and forces drawn on `rng`'s
/// `.politics` in `runSchemes`'s step-3 order. Its strings are static table
/// memory.
fn plan(ctx: *const Context, rng: *rng_mod.Rng, cand: Candidate, id: types.ConflictId) error{CorruptSave}!Conflict {
    const pol = tuning.politics;
    const row = &political_event.table.events[cand.template];
    const target = &planet.catalog[cand.world];
    const sides = sidesOf(ctx, cand.instigator, row, cand.world, cand.target) orelse return error.CorruptSave;
    const r = rng.random(.politics);
    const opened = ctx.today;
    const prep = r.intRangeAtMost(u32, pol.scheme_prep_days_min, pol.scheme_prep_days_max);
    const staging = stagingWorld(sides.aggressor.faction_key, target) orelse return error.CorruptSave;
    const strike = opened + prep + travelDays(staging, target);
    const intel_lag = r.intRangeAtMost(u32, pol.intel_lag_days_min, pol.intel_lag_days_max);
    const defender_faction = factionIndex(sides.defender.faction_key) orelse return error.CorruptSave;
    const chief_cut: u32 = if (ctx.has_chief[defender_faction]) pol.intel_chief_cut_days else 0;
    const discovery = conflict.discoveryDay(opened, intel_lag, chief_cut, strike);
    const fight = r.intRangeAtMost(u32, pol.fight_days_min, pol.fight_days_max);
    const year = ctx.gs.clock.date.year;
    var local = opfor.roll(rng, .politics, .garrison_duty, sides.defender.faction_key, year);
    const security: i16 = if (ctx.gs.world_states.get(target.key)) |ws| ws.security else 0;
    local.lances = conflict.localForceLances(local.lances, security);
    const strike_force = opfor.roll(rng, .politics, row.strike_kind orelse return error.CorruptSave, sides.aggressor.faction_key, year);
    const beat_gap = r.intRangeAtMost(u32, pol.beat_gap_days_min, pol.beat_gap_days_max);
    return .{
        .id = id,
        .template_key = row.key,
        .planet_key = target.key,
        .aggressor = sides.aggressor,
        .defender = sides.defender,
        .instigator = ctx.people[cand.instigator].id,
        .staging_planet_key = staging.key,
        .opened_day = opened,
        .discovery_day = discovery,
        .strike_day = strike,
        .expires_day = strike + fight,
        .local_force = local,
        .strike_force = strike_force,
        .next_beat_day = conflict.nextBeatDay(strike, beat_gap, strike + fight),
    };
}

// ---------------------------------------------------------------- progression

/// The public days a due step falls on (§K "Evaluation"): each is the news
/// kind of the same name; an intrigue is no conflict's step.
const DueKind = enum {
    discovery,
    strike,
    beat,
    resolution,

    fn newsKind(self: DueKind) news_dom.NewsKind {
        return switch (self) {
            .discovery => .discovery,
            .strike => .strike,
            .beat => .beat,
            .resolution => .resolution,
        };
    }
};

/// The step unresolved offensive conflict `c` (its parts `o`) has due on
/// `today`, if any: its discovery, strike or resolution on that day, else a
/// beat on its `next_beat_day`. A conflict `validate` admits has at most
/// one: its beats fall strictly between its strike and its resolution.
fn dueKindOn(c: *const Conflict, o: conflict.Offense, today: u32) ?DueKind {
    if (c.discovery_day == today) return .discovery;
    if (o.strike_day == today) return .strike;
    if (o.expires_day == today) return .resolution;
    if (c.next_beat_day == today) return .beat;
    return null;
}

/// One due transition, prepared: its news (the `[politics]` line and the
/// item, both null when no presence hears it; decision G1), for a
/// resolution the drawn outcome and the prepared world-state move, for a
/// threat's discovery its `[threat]` notices (`prepareThreatStep`), and for
/// a beat its change and `[opposition]` notices (`prepareBeat`).
const DueStep = struct {
    index: usize,
    kind: DueKind,
    log: ?state_mod.LogEntry,
    news: ?news_dom.NewsItem,
    outcome: conflict.Outcome = .defender_held,
    world: world_state.PreparedWorldAdjust = undefined,
    /// The world's state before `commitDue` moved it; null when it had no row.
    prior_world: ?world_state_dom.WorldState = null,
    /// A slice of `PreparedDue.notices`.
    notices: []const state_mod.LogEntry = &.{},
    /// A beat's change; null on every other kind.
    beat: ?PreparedBeat = null,
};

/// A beat, prepared (§K; decisions B2, B3): the conflict's forces and next
/// beat day after it and as they stood (for `rollbackDue`), and its record.
const PreparedBeat = struct {
    local_force: conflict.Force,
    strike_force: conflict.Force,
    next_beat_day: ?u32,
    prior_local_force: conflict.Force,
    prior_strike_force: conflict.Force,
    prior_next_beat_day: ?u32,
    /// Appended to `gs.conflict_beats`; its key and text in the campaign
    /// arena.
    record: conflict.Beat,
};

/// A contract's opposition as a threat's strike or resolution, or a beat,
/// leaves it (decisions Q5, B5), and as it was, for `rollbackDue`.
const OppositionChange = struct {
    /// Index into `gs.contracts`.
    index: usize,
    to: Opposition,
    /// The resolution also clears the engagement schedule and its orders.
    clear_schedule: bool,
    prior: ContractOpposition,
};

/// The contract fields a threat's due step or a beat writes.
const ContractOpposition = struct {
    enemy_key: []const u8,
    enemy_lances: u8,
    enemy_quality: types.ExperienceLevel,
    enemy_lance_bv: i64,
    enemy_lance_tons: u32,
    next_battle_day: ?u32,
    orders_day: ?u32,

    fn of(c: *const contract_mod.Contract) ContractOpposition {
        return .{
            .enemy_key = c.enemy_key,
            .enemy_lances = c.enemy_lances,
            .enemy_quality = c.enemy_quality,
            .enemy_lance_bv = c.enemy_lance_bv,
            .enemy_lance_tons = c.enemy_lance_tons,
            .next_battle_day = c.next_battle_day,
            .orders_day = c.orders_day,
        };
    }

    fn restore(self: ContractOpposition, c: *contract_mod.Contract) void {
        c.enemy_key = self.enemy_key;
        c.enemy_lances = self.enemy_lances;
        c.enemy_quality = self.enemy_quality;
        c.enemy_lance_bv = self.enemy_lance_bv;
        c.enemy_lance_tons = self.enemy_lance_tons;
        c.next_battle_day = self.next_battle_day;
        c.orders_day = self.orders_day;
    }
};

/// Today's due transitions, every fallible step done (log, notice and item
/// text, log, news, beat-record and world-state room, the news ids, the
/// resolution and beat draws on a copy of `.politics`, the threats' and
/// beats' contract changes).
const PreparedDue = struct {
    steps: []DueStep,
    /// Room for `dueTally`'s bound; a beat may use less of it.
    notices: std.ArrayListUnmanaged(state_mod.LogEntry),
    changes: std.ArrayListUnmanaged(OppositionChange),
    politics: std.Random.DefaultPrng,
    prior_politics: std.Random.DefaultPrng,
    log_len: usize,
    /// News items the steps carry; they take the ids from `prior_next_news_id`.
    news_count: u32,
    prior_next_news_id: u32,
    /// Beat records the steps append to `gs.conflict_beats`.
    beat_count: usize,
    /// The resolutions' personage consequences (`prepareResolution`).
    consequences: personages.Consequences,

    fn deinit(self: *PreparedDue, gs: *GameState) void {
        self.consequences.deinit(gs.scratch());
        self.changes.deinit(gs.scratch());
        self.notices.deinit(gs.scratch());
        gs.scratch().free(self.steps);
    }
};

/// Whether a contract holding a position (`Contract.holdsPosition`) is
/// backed by conflict `id`, every outfit's; with `player_only`, the
/// player's alone.
fn holdsPositionIn(gs: *const GameState, c: *const contract_mod.Contract, id: types.ConflictId, player_only: bool) bool {
    if (c.conflict_id != id or !c.holdsPosition()) return false;
    return !player_only or gs.contractOwnedByPlayer(c);
}

/// How many due steps today has, and at most what they hold: the steps
/// (each unresolved offensive conflict with a `dueKindOn` today), the
/// resolutions and beats among them, the `[threat]` notices a threat's
/// discovery writes (one per player contract holding its parent's
/// position), the `[standing]` lines a resolution writes (at most
/// `standing_changes_max`), the contract changes a threat's strike or
/// resolution makes (one per contract of any outfit holding it), and for a
/// beat at most one change per contract holding a position the beat may
/// move (its conflict's, and a threat's parent's) and one `[opposition]`
/// notice per such player contract.
const DueTally = struct { steps: usize = 0, resolutions: usize = 0, beats: usize = 0, notices: usize = 0, changes: usize = 0 };

/// The most standing changes one resolution makes (decision N5): each of
/// its two sides moves its own personage and the other side's.
const standing_changes_max = 4;

fn dueTally(gs: *const GameState, today: u32) error{CorruptSave}!DueTally {
    var t: DueTally = .{};
    for (gs.conflicts.values()) |*c| {
        if (c.outcome != null or c.family == .standing) continue;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        const kind = dueKindOn(c, o, today) orelse continue;
        t.steps += 1;
        t.resolutions += @intFromBool(kind == .resolution);
        if (kind == .resolution) t.notices += standing_changes_max;
        if (kind == .beat) {
            t.beats += 1;
            for (gs.contracts.values()) |*held| {
                const parent = c.parent_conflict != .none and holdsPositionIn(gs, held, c.parent_conflict, false);
                if (!holdsPositionIn(gs, held, c.id, false) and !parent) continue;
                t.changes += 1;
                t.notices += @intFromBool(gs.contractOwnedByPlayer(held));
            }
            continue;
        }
        if (c.parent_conflict == .none) continue;
        for (gs.contracts.values()) |*held| {
            if (kind == .discovery and holdsPositionIn(gs, held, c.parent_conflict, true)) t.notices += 1;
            if (kind != .discovery and holdsPositionIn(gs, held, c.parent_conflict, false)) t.changes += 1;
        }
    }
    return t;
}

/// A threat's part of its due step `kind` (§E; decisions Q5, Q6): on its
/// discovery one `[threat]` notice per player contract holding its
/// parent's position, tagged with that contract and its company
/// (`threatNoticeText`), appended to `notices`; on its strike every
/// contract holding the position joins its opposition
/// (`conflict.threatFacing`), and at its resolution every one returns to
/// none and the catch-all pirate bucket with its engagement schedule and
/// orders cleared, each change appended to `changes` with the contract as
/// it stands. Allocates the notices' text in the campaign arena; changes
/// nothing else.
fn prepareThreatStep(gs: *GameState, ta: std.mem.Allocator, child: *const Conflict, kind: DueKind, notices: *std.ArrayListUnmanaged(state_mod.LogEntry), changes: *std.ArrayListUnmanaged(OppositionChange)) error{ OutOfMemory, CorruptSave }!void {
    const today = gs.clock.day_index;
    switch (kind) {
        .discovery => {
            const text = try threatNoticeText(ta, gs, child, today);
            for (gs.contracts.values()) |*held| {
                if (!holdsPositionIn(gs, held, child.parent_conflict, true)) continue;
                notices.appendAssumeCapacity(try gs.prepareLog(.contract, .{ .company = held.assigned_company, .contract = held.id }, "[threat] {s}", .{text}));
            }
        },
        .strike, .resolution => {
            const to: Opposition = if (kind == .strike) blk: {
                const t = conflict.threatFacing(child, today) orelse return error.CorruptSave;
                break :blk .{ .enemy_key = t.enemy_key, .force = t.force };
            } else .{ .enemy_key = personage.catch_all_faction_key, .force = null };
            for (gs.contracts.values(), 0..) |*held, index| {
                if (!holdsPositionIn(gs, held, child.parent_conflict, false)) continue;
                changes.appendAssumeCapacity(.{ .index = index, .to = to, .clear_schedule = kind == .resolution, .prior = .of(held) });
            }
        },
        // A beat's holders, its parent's included, follow it in `prepareBeat`.
        .beat => {},
    }
}

/// Prepare the beat due today on offensive conflict `c` (§K "One event
/// architecture"; decisions B3, B5), drawing on `r` (a copy of
/// `.politics`): one draw picks a `political_events.zon` `beats` row among
/// those `conflict.beatApplicable` to `c`, by weight; one draws the gap to
/// the next beat (`beat_gap_days_min..beat_gap_days_max`,
/// `conflict.nextBeatDay` from today). Its sentence is the row's, rendered
/// by `templateText`. Every contract of any outfit holding a position
/// (`Contract.holdsPosition`) of `c`, or of a threat's parent need, whose
/// `positionOpposition` the beat changes gets that change appended to
/// `changes`; each such player contract also gets one `.contract` line
/// tagged with it and its company, "[opposition] <world>: <sentence>",
/// appended to `notices`. A contract whose opposition does not change gets
/// nothing. Returns the prepared beat, its record's key and text in the
/// campaign arena, and its sentence in `ta`; changes nothing else.
/// `CorruptSave` for a broken reference, a conflict with no applicable row,
/// or a beat count that cannot hold one more.
fn prepareBeat(gs: *GameState, ta: std.mem.Allocator, c: *const Conflict, r: std.Random, notices: *std.ArrayListUnmanaged(state_mod.LogEntry), changes: *std.ArrayListUnmanaged(OppositionChange)) error{ OutOfMemory, CorruptSave }!struct { beat: PreparedBeat, sentence: []const u8 } {
    const pol = tuning.politics;
    const today = gs.clock.day_index;
    const o = conflict.offense(c) orelse return error.CorruptSave;
    var total: u64 = 0;
    for (political_event.table.beats) |*row| {
        if (conflict.beatApplicable(c, row.effect, row.side)) total += row.weight;
    }
    if (total == 0) return error.CorruptSave;
    var pick = r.uintLessThan(u64, total);
    const row = for (political_event.table.beats) |*row| {
        if (!conflict.beatApplicable(c, row.effect, row.side)) continue;
        if (pick < row.weight) break row;
        pick -= row.weight;
    } else unreachable;
    const gap = r.intRangeAtMost(u32, pol.beat_gap_days_min, pol.beat_gap_days_max);
    var after = c.*;
    conflict.applyBeat(&after, row.effect, row.side);
    after.next_beat_day = conflict.nextBeatDay(today, gap, o.expires_day);
    var seq: u64 = 1;
    for (gs.conflict_beats.items) |*b| seq += @intFromBool(b.conflict == c.id);
    if (seq > std.math.maxInt(u32)) return error.CorruptSave;
    const sentence = try templateText(ta, gs, .ofConflict(c), row.sentence);
    const world = (planet.find(c.planet_key) orelse return error.CorruptSave).name;
    const parent: ?*const Conflict = if (c.parent_conflict == .none) null else gs.conflicts.getPtr(c.parent_conflict) orelse return error.CorruptSave;
    for (gs.contracts.values(), 0..) |*held, index| {
        var before: Opposition = undefined;
        var to: Opposition = undefined;
        if (holdsPositionIn(gs, held, c.id, false)) {
            before = try oppositionOf(c, null, held.side, today);
            to = try oppositionOf(&after, null, held.side, today);
        } else if (parent != null and holdsPositionIn(gs, held, parent.?.id, false)) {
            before = try oppositionOf(parent.?, c, held.side, today);
            to = try oppositionOf(parent.?, &after, held.side, today);
        } else continue;
        if (std.mem.eql(u8, before.enemy_key, to.enemy_key) and std.meta.eql(before.force, to.force)) continue;
        changes.appendAssumeCapacity(.{ .index = index, .to = to, .clear_schedule = false, .prior = .of(held) });
        if (gs.contractOwnedByPlayer(held)) notices.appendAssumeCapacity(try gs.prepareLog(.contract, .{ .company = held.assigned_company, .contract = held.id }, "[opposition] {s}: {s}", .{ world, sentence }));
    }
    const alloc = gs.allocator();
    return .{ .sentence = sentence, .beat = .{
        .local_force = after.local_force,
        .strike_force = after.strike_force.?,
        .next_beat_day = after.next_beat_day,
        .prior_local_force = c.local_force,
        .prior_strike_force = o.strike_force,
        .prior_next_beat_day = c.next_beat_day,
        .record = .{
            .conflict = c.id,
            .seq = @intCast(seq),
            .day = today,
            .template_key = try alloc.dupe(u8, row.key),
            .text = try alloc.dupe(u8, sentence),
        },
    } };
}

/// The aggressor's chance to win offensive conflict `c` as it stands on
/// `day`, today (§C resolution; decision E4 with its commitment term,
/// R11b-D10): `conflict.aggressorWinChanceBp` of its strike and local
/// forces and each side's present companies' fieldable BV
/// (`merc_contracts.presentFieldableBv` on `day`). With no company present
/// it is the two forces' chance alone. The one strength sum: resolution
/// draws against it on `expires_day`, and a monthly escalation reads its
/// losing side from it (`conflict.losingSide`; decision H3). Reads only;
/// allocates from `alloc`; draws nothing.
pub fn resolutionChanceBp(gs: *GameState, alloc: std.mem.Allocator, c: *const Conflict, o: conflict.Offense, day: u32) error{ OutOfMemory, CorruptSave }!types.Bp {
    const aggressor_bv = try merc_contracts.presentFieldableBv(gs, alloc, c.id, .aggressor, day);
    const defender_bv = try merc_contracts.presentFieldableBv(gs, alloc, c.id, .defender, day);
    return conflict.aggressorWinChanceBp(o.strike_force, c.local_force, aggressor_bv, defender_bv);
}

/// Prepare today's due transitions (§K step 2), by (day, `ConflictId`):
/// every unresolved conflict whose `discovery_day`, `strike_day`,
/// `expires_day` or `next_beat_day` is today (`dueKindOn`), in id order. At
/// `expires_day` the conflict resolves NPC-only (§C resolution; decision
/// E4): one `.politics` draw below its chance (`resolutionChanceBp`, the
/// companies on station on each side counted) is the aggressor's win, and
/// the world moves by `world_state.conflictWorldDelta` (one `[world]`
/// line), and its personage consequences follow (`prepareResolution`;
/// decisions N1-N5, N11): a deposition with its successor's draws, a
/// grudge's weight draw, and the player's standing with the side
/// personages, each change one `[standing]` line. On `next_beat_day` a beat
/// happens (`prepareBeat`; decisions B2-B5): two `.politics` draws, its
/// forces and schedule change, the held positions it moves follow it, and
/// its record takes the conflict's next sequence, records appended in step
/// order. No draw reads player state, presence, visibility or standing.
/// Each step that a presence hears (`news.newsReach`, at the day's start)
/// is news (§K "News"; decision G1): one `[politics]` line and one news
/// item, both carrying the step's sentence, the items taking the next
/// `NewsId`s in step order. A step no presence hears logs no `[politics]`
/// line and makes no item; it still happens. Reach draws nothing. A
/// threat's step also prepares its notices or contract changes
/// (`prepareThreatStep`). Changes nothing but log, news, beat-record,
/// world-state and arena room. `CorruptSave` for a broken reference, or a
/// news counter that is 0 or cannot hold the new ids.
fn prepareDue(gs: *GameState) error{ OutOfMemory, CorruptSave }!PreparedDue {
    const today = gs.clock.day_index;
    if (gs.next_news_id == 0) return error.CorruptSave;
    const tally = try dueTally(gs, today);
    const count = tally.steps;
    const steps = try gs.scratch().alloc(DueStep, count);
    errdefer gs.scratch().free(steps);
    var notices = try std.ArrayListUnmanaged(state_mod.LogEntry).initCapacity(gs.scratch(), tally.notices);
    errdefer notices.deinit(gs.scratch());
    var changes = try std.ArrayListUnmanaged(OppositionChange).initCapacity(gs.scratch(), tally.changes);
    errdefer changes.deinit(gs.scratch());
    try gs.reserveLog(count + tally.resolutions + tally.notices);
    try gs.world_states.ensureUnusedCapacity(gs.allocator(), tally.resolutions);
    try gs.news_items.ensureUnusedCapacity(gs.allocator(), count);
    try gs.conflict_beats.ensureUnusedCapacity(gs.allocator(), tally.beats);
    var text = std.heap.ArenaAllocator.init(gs.scratch());
    defer text.deinit();
    const ta = text.allocator();
    var consequences: personages.Consequences = .{};
    errdefer consequences.deinit(gs.scratch());

    var rng = gs.rng;
    const r = rng.random(.politics);
    var at: usize = 0;
    var news_count: u32 = 0;
    for (gs.conflicts.values(), 0..) |*c, index| {
        if (c.outcome != null or c.family == .standing) continue;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        const kind = dueKindOn(c, o, today) orelse continue;
        const world = (planet.find(c.planet_key) orelse return error.CorruptSave).name;
        const aggressor = (faction.find(o.aggressor.faction_key) orelse return error.CorruptSave).name;
        const defender = (faction.find(c.defender.faction_key) orelse return error.CorruptSave).name;
        var step: DueStep = .{ .index = index, .kind = kind, .log = null, .news = null };
        const from = notices.items.len;
        const sentence: []const u8 = switch (kind) {
            .discovery => try std.fmt.allocPrint(ta, "{s} learns of a threat to {s}: {s}", .{ defender, world, try causeText(ta, gs, c) }),
            .strike => try std.fmt.allocPrint(ta, "fighting begins on {s}: {s} against {s}", .{ world, aggressor, defender }),
            .resolution => blk: {
                const row = political_event.find(c.template_key) orelse return error.CorruptSave;
                const won = r.uintLessThan(u32, @intCast(types.full_bp)) < try resolutionChanceBp(gs, ta, c, o, today);
                step.outcome = if (won) .aggressor_won else .defender_held;
                step.world = try world_state.prepareWorldAdjust(gs, c.planet_key, world_state.conflictWorldDelta(step.outcome), row.name);
                const told = if (won)
                    try std.fmt.allocPrint(ta, "{s} takes {s} from {s}", .{ aggressor, world, defender })
                else
                    try std.fmt.allocPrint(ta, "{s} holds {s} against {s}", .{ defender, world, aggressor });
                const clause = try prepareResolution(gs, ta, c, o, row, step.outcome, &rng, &consequences, &notices);
                break :blk if (clause) |deposed| try std.fmt.allocPrint(ta, "{s}; {s}", .{ told, deposed }) else told;
            },
            .beat => blk: {
                const prepared = try prepareBeat(gs, ta, c, r, &notices, &changes);
                step.beat = prepared.beat;
                break :blk prepared.sentence;
            },
        };
        if (try news.newsReach(gs, c.planet_key)) |reach| {
            const id = @as(u64, gs.next_news_id) + news_count;
            if (id >= std.math.maxInt(u32)) return error.CorruptSave;
            step.log = try gs.prepareLog(.politics, .{}, "[politics] {s}", .{sentence});
            step.news = .{
                .id = @enumFromInt(@as(u32, @intCast(id))),
                .kind = step.kind.newsKind(),
                .conflict = c.id,
                .reach_from = reach.from,
                .reach_from_planet_key = try gs.allocator().dupe(u8, reach.from_planet_key),
                .text = try gs.allocator().dupe(u8, sentence),
                .beat = if (step.beat) |b| b.record.seq else null,
            };
            news_count += 1;
        }
        if (c.parent_conflict != .none) try prepareThreatStep(gs, ta, c, step.kind, &notices, &changes);
        step.notices = notices.items[from..];
        steps[at] = step;
        at += 1;
    }
    std.debug.assert(at == count and notices.items.len <= tally.notices and changes.items.len <= tally.changes);
    return .{
        .steps = steps,
        .notices = notices,
        .changes = changes,
        .politics = rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
        .prior_politics = gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
        .log_len = gs.event_log.items.len,
        .news_count = news_count,
        .prior_next_news_id = gs.next_news_id,
        .beat_count = tally.beats,
        .consequences = consequences,
    };
}

/// Whether a resolution `outcome` of template `row` deposes the defender
/// personage, when that personage is the world's active ruler (decisions
/// N1, N2): an `aggressor_won` resolution of a `deposes` template. Pure.
fn outcomeDeposes(outcome: conflict.Outcome, row: *const Row) bool {
    return outcome == .aggressor_won and row.deposes;
}

/// Whether conflict `c`'s resolution deposed personage `p` on day `day`
/// (decisions N1, N2): `c` resolved on `day` (its `expires_day`) with an
/// outcome that deposes under its template (`outcomeDeposes`), and `p` is
/// its defender personage. The one reading of a resolution's deposition
/// that load validation (`intrigue.validate`) and the who's-who history
/// consume. `CorruptSave` when such a conflict's template is no
/// `political_events.zon` row. Pure.
pub fn resolutionDeposed(c: *const Conflict, p: types.PersonageId, day: u32) error{CorruptSave}!bool {
    const outcome = c.outcome orelse return false;
    if (c.defender.personage != p or c.expires_day != day) return false;
    const row = political_event.find(c.template_key) orelse return error.CorruptSave;
    return outcomeDeposes(outcome, row);
}

/// The personage consequences of offensive conflict `c`'s resolution
/// `outcome` (docs/p5d-conflict-world-design.md §C "Resolution"; decisions
/// N1-N5, N11), prepared into `consequences`, drawing on `rng`'s
/// `.politics` (a copy), in order:
/// 1. deposition (N1-N3): on an `aggressor_won` resolution of a `deposes`
///    template whose defender personage is the world's active ruler
///    (`personage.rulesWorld`), that ruler is deposed today and a successor
///    seated (`personages.prepareDeposition`, its draws);
/// 2. grudge (N4): when the losing side's personage and the winning side's
///    are both planetary rulers and differ, the loser holds a grudge toward
///    the winner, one weight draw (`personage_relations.drawWeight`), unless
///    it holds one already;
/// 3. standing (N5; `prepareResolutionStanding`): no draw.
/// Returns the deposition clause of the resolution sentence, "<First Last
/// (Title)> is deposed, and <First Last> succeeds", in `ta`, or null.
/// Changes nothing in `gs` but personage, relation, standing and log room.
fn prepareResolution(gs: *GameState, ta: std.mem.Allocator, c: *const Conflict, o: conflict.Offense, row: *const Row, outcome: conflict.Outcome, rng: *rng_mod.Rng, consequences: *personages.Consequences, notices: *std.ArrayListUnmanaged(state_mod.LogEntry)) error{ OutOfMemory, CorruptSave }!?[]const u8 {
    const scratch = gs.scratch();
    const today = gs.clock.day_index;
    var clause: ?[]const u8 = null;
    if (outcomeDeposes(outcome, row)) {
        const ruler = gs.personages.getPtr(c.defender.personage) orelse return error.CorruptSave;
        if (personage.rulesWorld(ruler, c.planet_key)) {
            // The preparation may grow the personage map: keep the id only.
            const id = ruler.id;
            const s = try personages.prepareDeposition(gs, scratch, &consequences.successions, &consequences.relations, rng, id, today);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            try appendPersonage(ta, &out, gs, id);
            try out.print(ta, " is deposed, and {s} {s} succeeds", .{ s.successor.first_name, s.successor.last_name });
            clause = out.items;
        }
    }
    const winner, const loser = switch (outcome) {
        .aggressor_won => .{ o.aggressor.personage, c.defender.personage },
        .defender_held => .{ c.defender.personage, o.aggressor.personage },
        .stood_down => return error.CorruptSave,
    };
    const w = gs.personages.getPtr(winner) orelse return error.CorruptSave;
    const l = gs.personages.getPtr(loser) orelse return error.CorruptSave;
    if (w.id != l.id and w.role == .planetary_ruler and l.role == .planetary_ruler and !personage_relations.holds(gs, &consequences.relations, l.id, w.id, .grudge)) {
        try personage_relations.prepareAdd(gs, scratch, &consequences.relations, .{ .from = l.id, .to = w.id, .kind = .grudge, .weight = personage_relations.drawWeight(rng.random(.politics)) });
    }
    try prepareResolutionStanding(gs, c, o, consequences, notices);
    return clause;
}

/// The player's standing with conflict `c`'s side personages at its
/// resolution (decisions N5, N11), whatever the outcome: for each side,
/// aggressor first, the player's contracts on it (`side` and backed by
/// `c`; for a threat, on the defender side, also those its parent need
/// backs, decision Q8) decide: if one is `completed` or still holds its
/// position, that side's personage gains `personage_standing_step` and the
/// other side's loses it; else if one is `breached` or `failed`, that side's
/// personage loses it. Offers and other outfits' contracts count for
/// nothing. Each change is one `[standing]` line
/// (`personages.prepareStandingLog`) tagged with the lowest-id contract
/// that decided it and its company, appended to `notices`. Reads no RNG.
fn prepareResolutionStanding(gs: *GameState, c: *const Conflict, o: conflict.Offense, consequences: *personages.Consequences, notices: *std.ArrayListUnmanaged(state_mod.LogEntry)) error{ OutOfMemory, CorruptSave }!void {
    const step: i32 = tuning.politics.personage_standing_step;
    for ([_]contract_mod.ConflictSide{ .aggressor, .defender }) |side| {
        var served: ?*const contract_mod.Contract = null;
        var failed: ?*const contract_mod.Contract = null;
        for (gs.contracts.values()) |*k| {
            if (!gs.contractOwnedByPlayer(k) or k.side != side) continue;
            const backed = k.conflict_id == c.id or (side == .defender and c.parent_conflict != .none and k.conflict_id == c.parent_conflict);
            if (!backed) continue;
            if (k.status == .completed or k.holdsPosition()) {
                if (served == null or @intFromEnum(k.id) < @intFromEnum(served.?.id)) served = k;
            } else if (k.status == .breached or k.status == .failed) {
                if (failed == null or @intFromEnum(k.id) < @intFromEnum(failed.?.id)) failed = k;
            }
        }
        const own = sidePersonage(c, o, side);
        const other = sidePersonage(c, o, side.other());
        if (served) |k| {
            try standingLine(gs, consequences, notices, k, own, step);
            try standingLine(gs, consequences, notices, k, other, -step);
        } else if (failed) |k| {
            try standingLine(gs, consequences, notices, k, own, -step);
        }
    }
}

fn sidePersonage(c: *const Conflict, o: conflict.Offense, side: contract_mod.ConflictSide) types.PersonageId {
    return switch (side) {
        .aggressor => o.aggressor.personage,
        .defender => c.defender.personage,
    };
}

/// One standing change and its `[standing]` line, tagged with contract `k`.
fn standingLine(gs: *GameState, consequences: *personages.Consequences, notices: *std.ArrayListUnmanaged(state_mod.LogEntry), k: *const contract_mod.Contract, id: types.PersonageId, delta: i32) error{ OutOfMemory, CorruptSave }!void {
    const change = try personages.prepareStanding(gs, gs.scratch(), &consequences.standing, id, delta);
    notices.appendAssumeCapacity(try personages.prepareStandingLog(gs, change, .{ .company = k.assigned_company, .contract = k.id }));
}

/// Put prepared due transitions on the books, in order. Infallible; each
/// step records what `rollbackDue` restores.
fn commitDue(gs: *GameState, due: *PreparedDue) void {
    std.debug.assert(gs.event_log.items.len == due.log_len and gs.next_news_id == due.prior_next_news_id);
    for (due.steps) |*s| {
        if (s.kind == .resolution) {
            const c = &gs.conflicts.values()[s.index];
            c.outcome = s.outcome;
            s.prior_world = gs.world_states.get(c.planet_key);
            world_state.commitWorldAdjust(gs, s.world);
        }
        if (s.beat) |b| {
            const c = &gs.conflicts.values()[s.index];
            c.local_force = b.local_force;
            c.strike_force = b.strike_force;
            c.next_beat_day = b.next_beat_day;
            gs.conflict_beats.appendAssumeCapacity(b.record);
        }
        if (s.log) |entry| gs.commitLog(entry);
        for (s.notices) |entry| gs.commitLog(entry);
        if (s.news) |item| gs.news_items.putAssumeCapacity(item.id, item);
    }
    for (due.changes.items) |change| {
        const c = &gs.contracts.values()[change.index];
        c.setOpposition(change.to.enemy_key, change.to.force);
        if (change.clear_schedule) {
            c.next_battle_day = null;
            c.orders_day = null;
        }
    }
    due.consequences.commit(gs);
    gs.next_news_id += due.news_count;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = due.politics;
}

/// Undo a `commitDue` (rule 12's rollback guard): the resolutions'
/// personage consequences, the threats' and beats' contract changes (last
/// first), the beats' forces and schedules and their records, the outcomes,
/// each world's prior state (a row the commit added is removed again, last
/// first), the news items and their counter, the log and the `.politics`
/// stream.
fn rollbackDue(gs: *GameState, due: *const PreparedDue) void {
    due.consequences.rollback(gs);
    const changes = due.changes.items;
    var k = changes.len;
    while (k > 0) {
        k -= 1;
        changes[k].prior.restore(&gs.contracts.values()[changes[k].index]);
    }
    for (0..due.beat_count) |_| _ = gs.conflict_beats.pop().?;
    var i = due.steps.len;
    while (i > 0) {
        i -= 1;
        const s = &due.steps[i];
        if (s.beat) |b| {
            const c = &gs.conflicts.values()[s.index];
            c.local_force = b.prior_local_force;
            c.strike_force = b.prior_strike_force;
            c.next_beat_day = b.prior_next_beat_day;
        }
        if (s.kind != .resolution) continue;
        const c = &gs.conflicts.values()[s.index];
        if (s.prior_world) |prior| {
            gs.world_states.getPtr(c.planet_key).?.* = prior;
        } else {
            const added = gs.world_states.pop().?;
            std.debug.assert(std.mem.eql(u8, added.key, c.planet_key));
        }
        c.outcome = null;
    }
    for (0..due.news_count) |_| _ = gs.news_items.pop().?;
    gs.next_news_id = due.prior_next_news_id;
    gs.event_log.items.len = due.log_len;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = due.prior_politics;
}

/// The markets-phase political step (§K "Progression is independent of the
/// player"): today's due transitions (`prepareDue`), then on the 1st of
/// the month the standing needs (`maintainStanding`), `runSchemes`, the
/// threats to garrisoned and trained worlds (`threatEmerges`) and the
/// month's intrigues (`intrigue.runMonthly`). A beat changes held
/// contracts' opposition, never what makes a standing need stand down or
/// draw a threat. The merc companies' hires and movements follow it in the
/// same phase (`merc_contracts.runDaily`). Progression reads no player
/// state, presence, visibility or standing but the contracts a standing
/// need backs, which keep it standing and, on station, may draw a threat to
/// it (decision Q1); presence decides only which steps are also news
/// (`news.newsReach`), and the player's own contracts only which
/// personages' standing a resolution moves. News never stops time
/// (decision D11). Failure-atomic: an error leaves the campaign as it was
/// (rules 12, 17).
pub fn advanceWorld(gs: *GameState) error{ OutOfMemory, CorruptSave }!void {
    var due = try prepareDue(gs);
    defer due.deinit(gs);
    commitDue(gs, &due);
    if (gs.clock.date.day != 1) return;
    var standing = maintainStanding(gs) catch |err| {
        rollbackDue(gs, &due);
        return err;
    };
    defer standing.deinit(gs);
    const schemes = runSchemes(gs) catch |err| {
        rollbackStanding(gs, &standing);
        rollbackDue(gs, &due);
        return err;
    };
    const threats = threatEmerges(gs) catch |err| {
        rollbackSchemes(gs, &schemes);
        rollbackStanding(gs, &standing);
        rollbackDue(gs, &due);
        return err;
    };
    intrigue.runMonthly(gs) catch |err| {
        rollbackThreats(gs, &threats);
        rollbackSchemes(gs, &schemes);
        rollbackStanding(gs, &standing);
        rollbackDue(gs, &due);
        return err;
    };
}

// ---------------------------------------------------------------- standing needs

/// Whether a contract holding its position (`Contract.holdsPosition`) is
/// backed by conflict `id`. Every outfit's contracts: a standing need does
/// not stand down while any outfit holds its position.
fn backsRunningContract(gs: *const GameState, id: types.ConflictId) bool {
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id == id and c.holdsPosition()) return true;
    }
    return false;
}

/// Whether an unresolved standing conflict stands down on `day` (§E;
/// decision F1): `standing_lifetime_days` have passed since it opened and
/// no running contract it backs remains. The one stand-down rule.
pub fn standDownDue(gs: *const GameState, c: *const Conflict, day: u32) bool {
    if (c.family != .standing or c.outcome != null) return false;
    if (@as(u64, day) < @as(u64, c.opened_day) + tuning.politics.standing_lifetime_days) return false;
    return !backsRunningContract(gs, c.id);
}

/// What `maintainStanding` committed, for `rollbackStanding`.
pub const StandingChange = struct {
    /// Indices into `gs.conflicts` of the conflicts that stood down.
    stood_down: []usize,
    /// How many standing conflicts were opened, at the end of `gs.conflicts`.
    opened: usize,
    prior_next_id: u32,
    prior_politics: std.Random.DefaultPrng,

    pub fn deinit(self: *const StandingChange, gs: *GameState) void {
        gs.scratch().free(self.stood_down);
    }
};

/// Keep one standing garrison or training need on every hiring world
/// (§E "stability"; decision F1), on the 1st and when the campaign opens.
/// In order:
/// 1. every unresolved standing conflict for which `standDownDue` holds
///    today stands down (`outcome = .stood_down`), in id order;
/// 2. the worlds that then hold none and whose faction hires
///    (`faction.hires`) and that have a ruler (`personage.rulesWorld`: a
///    deposed one holds no seat; decision N13) are shuffled on
///    `.politics`; for each in that order a `standing` template the ruler
///    is `instigatorEligible` for is drawn by `schemeWeight` and its
///    garrison rolled as an offensive conflict's (`opfor.roll` for
///    `garrison_duty` on `.politics`, scaled by `conflict.localForceLances`
///    with the world's security). The new conflict's ruler is its defender
///    and instigator, it opens and is known today, and it takes the next
///    `ConflictId`.
/// Nothing is logged. Validates and prepares everything before the first
/// mutation (rules 12, 16): on `OutOfMemory` or `CorruptSave` (a broken
/// reference, or an id counter that cannot hold the new ids) the campaign
/// is unchanged. `rollbackStanding` undoes a success.
pub fn maintainStanding(gs: *GameState) error{ OutOfMemory, CorruptSave }!StandingChange {
    const scratch = gs.scratch();
    const today = gs.clock.day_index;
    const people = gs.personages.values();
    var ruler = [_]?u32{null} ** world_count;
    for (people, 0..) |*p, pi| if (worldIndex(p.seat_planet_key)) |wi| {
        if (personage.rulesWorld(p, planet.catalog[wi].key)) ruler[wi] = @intCast(pi);
    };

    var down: std.ArrayListUnmanaged(usize) = .empty;
    errdefer down.deinit(scratch);
    var held = [_]bool{false} ** world_count;
    for (gs.conflicts.values(), 0..) |*c, index| {
        if (c.family != .standing or c.outcome != null) continue;
        if (standDownDue(gs, c, today)) {
            try down.append(scratch, index);
            continue;
        }
        held[worldIndex(c.planet_key) orelse return error.CorruptSave] = true;
    }
    var worlds: std.ArrayListUnmanaged(u16) = .empty;
    defer worlds.deinit(scratch);
    for (planet.catalog, 0..) |*w, wi| {
        if (held[wi] or ruler[wi] == null) continue;
        const f = faction.find(w.faction) orelse return error.CorruptSave;
        if (!f.hires) continue;
        try worlds.append(scratch, @intCast(wi));
    }

    var rng = gs.rng;
    const r = rng.random(.politics);
    r.shuffle(u16, worlds.items);
    if (gs.next_conflict_id == 0 or gs.next_conflict_id > std.math.maxInt(u32) - worlds.items.len) return error.CorruptSave;
    var planned: std.ArrayListUnmanaged(Conflict) = .empty;
    defer planned.deinit(scratch);
    try planned.ensureTotalCapacity(scratch, worlds.items.len);
    const year = gs.clock.date.year;
    for (worlds.items) |wi| {
        const p = &people[ruler[wi].?];
        var total: u64 = 0;
        for (political_event.table.events) |*row| {
            if (row.family == .standing and instigatorEligible(p, row)) total += schemeWeight(row, p);
        }
        if (total == 0) continue;
        var pick = r.uintLessThan(u64, total);
        const row = for (political_event.table.events) |*row| {
            if (row.family != .standing or !instigatorEligible(p, row)) continue;
            const weight = schemeWeight(row, p);
            if (pick < weight) break row;
            pick -= weight;
        } else unreachable;
        const world = &planet.catalog[wi];
        var local = opfor.roll(&rng, .politics, .garrison_duty, world.faction, year);
        const security: i16 = if (gs.world_states.get(world.key)) |ws| ws.security else 0;
        local.lances = conflict.localForceLances(local.lances, security);
        planned.appendAssumeCapacity(.{
            .id = @enumFromInt(gs.next_conflict_id + @as(u32, @intCast(planned.items.len))),
            .family = .standing,
            .template_key = row.key,
            .planet_key = world.key,
            .aggressor = null,
            .defender = .{ .faction_key = world.faction, .personage = p.id },
            .instigator = p.id,
            .staging_planet_key = null,
            .opened_day = today,
            .discovery_day = today,
            .strike_day = null,
            .expires_day = null,
            .local_force = local,
            .strike_force = null,
        });
    }

    const alloc = gs.allocator();
    try gs.conflicts.ensureUnusedCapacity(alloc, planned.items.len);
    for (planned.items) |*c| {
        c.template_key = try alloc.dupe(u8, c.template_key);
        c.planet_key = try alloc.dupe(u8, c.planet_key);
        c.defender.faction_key = try alloc.dupe(u8, c.defender.faction_key);
    }
    const stood_down = try down.toOwnedSlice(scratch);

    const change: StandingChange = .{
        .stood_down = stood_down,
        .opened = planned.items.len,
        .prior_next_id = gs.next_conflict_id,
        .prior_politics = gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
    };
    for (stood_down) |index| gs.conflicts.values()[index].outcome = .stood_down;
    for (planned.items) |c| gs.conflicts.putAssumeCapacity(c.id, c);
    gs.next_conflict_id += @intCast(planned.items.len);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng.prngs[@intFromEnum(rng_mod.Stream.politics)];
    return change;
}

/// Undo a `maintainStanding` (rule 12's rollback guard): the conflicts it
/// opened (last first), the stand-downs, the id counter and `.politics`.
fn rollbackStanding(gs: *GameState, change: *const StandingChange) void {
    for (0..change.opened) |_| _ = gs.conflicts.pop().?;
    for (change.stood_down) |index| gs.conflicts.values()[index].outcome = null;
    gs.next_conflict_id = change.prior_next_id;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = change.prior_politics;
}

// ---------------------------------------------------------------- text

pub const CauseError = error{ CorruptSave, OutOfMemory };

/// A conflict's cause sentence: its template's `cause` rendered by
/// `templateText`. Plain text, not escaped and not stored; `alloc` owns it.
/// `CorruptSave` when the template does not resolve, or as `templateText`.
pub fn causeText(alloc: std.mem.Allocator, gs: *const GameState, c: *const Conflict) CauseError![]const u8 {
    const row = political_event.find(c.template_key) orelse return error.CorruptSave;
    return templateText(alloc, gs, .ofConflict(c), row.cause);
}

/// What a template sentence's placeholders stand for: the instigator and
/// target personages, the world, and the sides' factions where the
/// happening has sides.
pub const Binding = struct {
    instigator: types.PersonageId,
    target: types.PersonageId,
    /// A `planets.zon` key.
    world_key: []const u8,
    /// `factions.zon` keys; null for a side the happening does not have (a
    /// standing conflict's aggressor; an intrigue's sides).
    aggressor_key: ?[]const u8 = null,
    defender_key: ?[]const u8 = null,

    /// A conflict's binding: its instigator, its defender's personage as
    /// the target (on a standing conflict the ruler who instigated it), its
    /// world and its sides.
    pub fn ofConflict(c: *const Conflict) Binding {
        return .{
            .instigator = c.instigator,
            .target = c.defender.personage,
            .world_key = c.planet_key,
            .aggressor_key = if (c.aggressor) |a| a.faction_key else null,
            .defender_key = c.defender.faction_key,
        };
    }
};

/// A political template sentence, a cause, a beat's or an intrigue's (rule
/// 28: the one template-sentence formatter): `template` with
/// `{instigator}` and `{target}` as each bound personage's name and title
/// ("Katrina Steiner (Archon of the Lyran Commonwealth)"), `{world}` as the
/// world's name and `{aggressor}` and `{defender}` as the sides' faction
/// names. Plain text, not escaped and not stored; `alloc` owns it.
/// `CorruptSave` when the template holds an unknown placeholder, a
/// personage, its title, the world or a faction does not resolve, or a side
/// placeholder names a side the binding does not have.
pub fn templateText(alloc: std.mem.Allocator, gs: *const GameState, binding: Binding, template: []const u8) CauseError![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var parts = political_event.CauseParts.init(template);
    while (parts.next() catch return error.CorruptSave) |part| switch (part) {
        .text => |t| try out.appendSlice(alloc, t),
        .placeholder => |ph| switch (ph) {
            .instigator => try appendPersonage(alloc, &out, gs, binding.instigator),
            .target => try appendPersonage(alloc, &out, gs, binding.target),
            .world => try out.appendSlice(alloc, (planet.find(binding.world_key) orelse return error.CorruptSave).name),
            .aggressor => try out.appendSlice(alloc, (faction.find(binding.aggressor_key orelse return error.CorruptSave) orelse return error.CorruptSave).name),
            .defender => try out.appendSlice(alloc, (faction.find(binding.defender_key orelse return error.CorruptSave) orelse return error.CorruptSave).name),
        },
    };
    return out.toOwnedSlice(alloc);
}

/// The cause an NPC hire carries (docs/p5d-conflict-world-design.md §D,
/// §K "beat cause"; decisions H4, H5; rule 28: the one hire-cause
/// formatter), by the kind derived from contract `c`'s backing conflict,
/// side and station day (`conflict.hireKind`): a `recruitment` carries the
/// conflict's cause (`causeText`); a `defence` reads "<defender personage>
/// hires to hold <world> against <aggressor faction>"; an `escalation`
/// reads "<side personage>, losing ground on <world>, hires against <other
/// side's faction>". Each personage is written by the one personage
/// formatter `causeText` uses ("First Last (Title)"), each world and
/// faction by name. Plain text, not escaped and not stored; `alloc` owns
/// it. `CorruptSave` for a contract with no loaded backer, a station day no
/// hire kind has, or a personage, title, world or faction that does not
/// resolve.
pub fn hireCauseText(alloc: std.mem.Allocator, gs: *const GameState, c: *const contract_mod.Contract) CauseError![]const u8 {
    const backer = gs.conflicts.getPtr(c.conflict_id) orelse return error.CorruptSave;
    const kind = conflict.hireKind(backer, c.side, c.on_station_by) orelse return error.CorruptSave;
    if (kind == .recruitment) return causeText(alloc, gs, backer);
    const world = (planet.find(backer.planet_key) orelse return error.CorruptSave).name;
    const enemy_key = conflict.sideFaction(backer, c.side.other()) orelse return error.CorruptSave;
    const enemy = (faction.find(enemy_key) orelse return error.CorruptSave).name;
    const hirer = switch (c.side) {
        .aggressor => (backer.aggressor orelse return error.CorruptSave).personage,
        .defender => backer.defender.personage,
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendPersonage(alloc, &out, gs, hirer);
    switch (kind) {
        .defence => try out.print(alloc, " hires to hold {s} against {s}", .{ world, enemy }),
        .escalation => try out.print(alloc, ", losing ground on {s}, hires against {s}", .{ world, enemy }),
        .recruitment => unreachable,
    }
    return out.toOwnedSlice(alloc);
}

fn appendPersonage(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), gs: *const GameState, id: types.PersonageId) CauseError!void {
    const p = gs.personages.get(id) orelse return error.CorruptSave;
    const title = personage.titleText(alloc, &p) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownSeat, error.UnknownKey => return error.CorruptSave,
    };
    defer alloc.free(title);
    try out.print(alloc, "{s} {s} ({s})", .{ p.first_name, p.last_name, title });
}

// ---------------------------------------------------------------- loading

/// A loaded campaign's conflicts keep every invariant opening and
/// progression keep (rule 47; docs/p5d-conflict-world-design.md §J). Runs
/// after the personage and relation checks. `CorruptSave` for: an id that
/// is none, differs from its key, is not above the one before it (due
/// days, draws and the conflicts view go in id order) or is at or past
/// `next_conflict_id`; an unknown template, world or faction; a personage
/// that is not in the campaign; an instigator that is not the side
/// personage its template names; a staging world other than
/// `stagingWorld`'s; days out of order;
/// `strike_day` less the travel not `opened_day` plus a preparation in
/// range, or fighting days out of range; `opened_day` after today; an
/// unresolved conflict at or past its `expires_day`, or a resolved one
/// before it; two unresolved offensive conflicts on one world, or more than
/// `max_open_conflicts`; a force without a lance or with a negative BV or
/// tonnage. A standing conflict is also refused for: a template other than
/// a `standing` row; an aggressor, staging world, strike day, end day or
/// strike force; a `discovery_day` other than `opened_day`; an instigator
/// other than its defender's personage, or a defender faction other than
/// the world's; an outcome other than `stood_down`; or a second unresolved
/// standing conflict on its world, or a `parent_conflict`. An offensive
/// conflict is refused for a template other than an `opening` row, a
/// missing aggressor-side part (`conflict.offense`), or a `stood_down`
/// outcome; a threat to a standing need also for the shape
/// `validateThreat` refuses. Then the beat schedules and records
/// (`validateBeats`), every offer's and contract's backer
/// (`validateBacker`), and every contract holding a position whose
/// opposition is not `positionOpposition` today
/// (`validateHeldOpposition`).
pub fn validate(gs: *const GameState) error{CorruptSave}!void {
    const pol = tuning.politics;
    const today = gs.clock.day_index;
    var unresolved: usize = 0;
    for (gs.conflicts.values()) |*c| unresolved += @intFromBool(c.outcome == null and c.family == .offensive);
    if (unresolved > pol.max_open_conflicts) return error.CorruptSave;
    var contested = [_]bool{false} ** world_count;
    var standing_held = [_]bool{false} ** world_count;
    var previous: u32 = @intFromEnum(types.ConflictId.none);
    for (gs.conflicts.keys(), gs.conflicts.values()) |id, *c| {
        if (c.id != id or @intFromEnum(id) <= previous or @intFromEnum(id) >= gs.next_conflict_id) return error.CorruptSave;
        previous = @intFromEnum(id);
        const row = political_event.find(c.template_key) orelse return error.CorruptSave;
        const wi = worldIndex(c.planet_key) orelse return error.CorruptSave;
        if (factionIndex(c.defender.faction_key) == null) return error.CorruptSave;
        for ([_]types.PersonageId{ c.defender.personage, c.instigator }) |pid| {
            if (!gs.personages.contains(pid)) return error.CorruptSave;
        }
        if (c.opened_day > today) return error.CorruptSave;
        if (c.local_force.lances == 0 or c.local_force.lance_bv < 0) return error.CorruptSave;
        switch (c.family) {
            .standing => try validateStanding(c, row, wi, &standing_held),
            .offensive => try validateOffensive(gs, c, row, wi, &contested),
        }
        if (c.parent_conflict != .none) try validateThreat(gs, c, row);
    }
    try validateBeats(gs);
    // Every outfit's contracts: integrity validation sees every owner.
    for (gs.contracts.values()) |*c| {
        try validateBacker(gs, c, .contract);
        try validateHeldOpposition(gs, c);
    }
    for (gs.contract_offers.items) |*c| try validateBacker(gs, c, .offer);
}

/// A threat's link to its standing need (§E; decisions Q1, Q3; rule 47):
/// refused for a threat that is itself standing, a parent the campaign does
/// not hold, one that is not standing, is on another world, has an id not
/// below the threat's or opened after it, a defender faction other than the
/// parent's, or a template that is not a quiet threat
/// (`political_event.quietThreat`).
fn validateThreat(gs: *const GameState, c: *const Conflict, row: *const Row) error{CorruptSave}!void {
    if (c.family != .offensive) return error.CorruptSave;
    const parent = gs.conflicts.getPtr(c.parent_conflict) orelse return error.CorruptSave;
    if (parent.family != .standing or !std.mem.eql(u8, parent.planet_key, c.planet_key)) return error.CorruptSave;
    if (@intFromEnum(parent.id) >= @intFromEnum(c.id) or parent.opened_day > c.opened_day) return error.CorruptSave;
    if (!std.mem.eql(u8, parent.defender.faction_key, c.defender.faction_key)) return error.CorruptSave;
    if (!political_event.quietThreat(row)) return error.CorruptSave;
}

/// A loaded campaign's beat schedules and records keep every invariant
/// `plan` and the beat step keep (rule 47; decisions B2, B3, B7).
/// `CorruptSave` for: a `next_beat_day` on a standing or resolved conflict,
/// or on an unresolved offensive one not strictly between its strike and
/// its resolution, at or before today, or not `beat_gap_days_min` to
/// `beat_gap_days_max` days after the later of its strike and its last
/// beat; a record whose conflict is not loaded or not offensive, whose
/// template is not a `beats` row, whose sequence is not one more than its
/// conflict's record before it (from 1), whose day is not strictly between
/// its conflict's strike and resolution or is after today, whose gap from
/// its conflict's record before it (or the strike) is outside the tuned
/// range, that is not after the record before it in (day, `ConflictId`)
/// order, or whose text is empty or not UTF-8.
fn validateBeats(gs: *const GameState) error{CorruptSave}!void {
    const pol = tuning.politics;
    const today = gs.clock.day_index;
    const beats = gs.conflict_beats.items;
    for (beats, 0..) |*b, i| {
        const c = gs.conflicts.getPtr(b.conflict) orelse return error.CorruptSave;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        if (political_event.findBeat(b.template_key) == null) return error.CorruptSave;
        if (b.text.len == 0 or !std.unicode.utf8ValidateSlice(b.text)) return error.CorruptSave;
        if (!(o.strike_day < b.day and b.day < o.expires_day) or b.day > today) return error.CorruptSave;
        if (i > 0) {
            const prev = &beats[i - 1];
            const after = b.day > prev.day or (b.day == prev.day and @intFromEnum(b.conflict) > @intFromEnum(prev.conflict));
            if (!after) return error.CorruptSave;
        }
        const earlier = conflict.latestBeat(beats[0..i], b.conflict);
        const want_seq: u64 = if (earlier) |e| @as(u64, e.seq) + 1 else 1;
        if (b.seq != want_seq) return error.CorruptSave;
        const gap = b.day - (if (earlier) |e| e.day else o.strike_day);
        if (gap < pol.beat_gap_days_min or gap > pol.beat_gap_days_max) return error.CorruptSave;
    }
    for (gs.conflicts.values()) |*c| {
        const next = c.next_beat_day orelse continue;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        if (c.outcome != null or next <= today) return error.CorruptSave;
        if (!(o.strike_day < next and next < o.expires_day)) return error.CorruptSave;
        const from = if (conflict.latestBeat(beats, c.id)) |last| @max(last.day, o.strike_day) else o.strike_day;
        if (next <= from) return error.CorruptSave;
        const gap = next - from;
        if (gap < pol.beat_gap_days_min or gap > pol.beat_gap_days_max) return error.CorruptSave;
    }
}

/// A contract holding a position (`Contract.holdsPosition`) of a standing
/// need or an offensive conflict faces what `positionOpposition` gives it
/// today (decisions Q5, B5; rule 47): its enemy faction and the four
/// opposing-force fields, so a threat's strike and resolution, and a beat,
/// can never be half applied. Every other contract, and one with no
/// backer, passes.
fn validateHeldOpposition(gs: *const GameState, c: *const contract_mod.Contract) error{CorruptSave}!void {
    if (!c.holdsPosition() or c.conflict_id == .none) return;
    const want = try positionOpposition(gs, c.conflict_id, c.side, gs.clock.day_index);
    var expected = c.*;
    expected.setOpposition(want.enemy_key, want.force);
    if (!std.mem.eql(u8, c.enemy_key, expected.enemy_key) or c.enemy_lances != expected.enemy_lances or
        c.enemy_quality != expected.enemy_quality or c.enemy_lance_bv != expected.enemy_lance_bv or
        c.enemy_lance_tons != expected.enemy_lance_tons) return error.CorruptSave;
}

/// Where `validateBacker` finds a position: on the board or taken.
const Held = enum { offer, contract };

/// An offer's or contract's backer (§C "No contract without a backer";
/// rule 47): with no `conflict_id` (a row a schema v73 store held) it has
/// the default side and neither day; otherwise the conflict is loaded, its
/// `side` faction is the employer (a standing conflict has no aggressor
/// side), `on_station_by` is the conflict's (`conflict.onStationBy`) or an
/// escalation hire's (`escalationStation`), and `close_day` is set exactly
/// when `on_station_by` is and is no later.
fn validateBacker(gs: *const GameState, c: *const contract_mod.Contract, held: Held) error{CorruptSave}!void {
    if (c.conflict_id == .none) {
        if (c.side != .defender or c.on_station_by != null or c.close_day != null) return error.CorruptSave;
        return;
    }
    const backer = gs.conflicts.getPtr(c.conflict_id) orelse return error.CorruptSave;
    const employer = conflict.sideFaction(backer, c.side) orelse return error.CorruptSave;
    if (!std.mem.eql(u8, employer, c.employer_key)) return error.CorruptSave;
    if (c.on_station_by != conflict.onStationBy(backer) and !escalationStation(gs, c, backer, held)) return error.CorruptSave;
    if ((c.close_day == null) != (c.on_station_by == null)) return error.CorruptSave;
    if (c.close_day) |close| if (close > c.on_station_by.?) return error.CorruptSave;
}

/// Whether contract `c` holds an escalation hire's station day (decisions
/// D14, H3; from schema v92): another outfit's contract, never an offer or
/// the player's, that offensive conflict `backer` wants on the world by its
/// `expires_day`, whose company departed (`arrive_day − transit_days`) on
/// or after the conflict's strike day, when escalations are hired. Pure.
fn escalationStation(gs: *const GameState, c: *const contract_mod.Contract, backer: *const Conflict, held: Held) bool {
    if (held == .offer or gs.contractOwnedByPlayer(c)) return false;
    const o = conflict.offense(backer) orelse return false;
    if (c.on_station_by != o.expires_day) return false;
    const arrive = c.arrive_day orelse return false;
    return arrive -| c.transit_days >= o.strike_day;
}

fn validateStanding(c: *const Conflict, row: *const Row, wi: usize, held: *[world_count]bool) error{CorruptSave}!void {
    if (row.family != .standing) return error.CorruptSave;
    if (c.aggressor != null or c.staging_planet_key != null or c.strike_day != null or c.expires_day != null or c.strike_force != null) return error.CorruptSave;
    if (c.discovery_day != c.opened_day) return error.CorruptSave;
    if (c.instigator != c.defender.personage) return error.CorruptSave;
    if (!std.mem.eql(u8, c.defender.faction_key, planet.catalog[wi].faction)) return error.CorruptSave;
    const outcome = c.outcome orelse {
        if (held[wi]) return error.CorruptSave;
        held[wi] = true;
        return;
    };
    if (outcome != .stood_down) return error.CorruptSave;
}

fn validateOffensive(gs: *const GameState, c: *const Conflict, row: *const Row, wi: usize, contested: *[world_count]bool) error{CorruptSave}!void {
    const pol = tuning.politics;
    const today = gs.clock.day_index;
    if (row.family != .opening) return error.CorruptSave;
    const o = conflict.offense(c) orelse return error.CorruptSave;
    const target = &planet.catalog[wi];
    if (factionIndex(o.aggressor.faction_key) == null) return error.CorruptSave;
    if (!gs.personages.contains(o.aggressor.personage)) return error.CorruptSave;
    const side_personage = switch (row.instigator_side) {
        .aggressor => o.aggressor.personage,
        .defender => c.defender.personage,
    };
    if (c.instigator != side_personage) return error.CorruptSave;
    const staging = stagingWorld(o.aggressor.faction_key, target) orelse return error.CorruptSave;
    if (!std.mem.eql(u8, staging.key, o.staging_planet_key)) return error.CorruptSave;
    if (!(c.opened_day < c.discovery_day and c.discovery_day < o.strike_day and o.strike_day < o.expires_day)) return error.CorruptSave;
    const departs = @as(u64, o.strike_day) -| travelDays(staging, target);
    if (departs < @as(u64, c.opened_day) + pol.scheme_prep_days_min or departs > @as(u64, c.opened_day) + pol.scheme_prep_days_max) return error.CorruptSave;
    const fight = o.expires_day - o.strike_day;
    if (fight < pol.fight_days_min or fight > pol.fight_days_max) return error.CorruptSave;
    if (c.outcome) |outcome| {
        if (outcome == .stood_down or o.expires_day > today) return error.CorruptSave;
    } else {
        if (o.expires_day <= today or contested[wi]) return error.CorruptSave;
        contested[wi] = true;
    }
    if (o.strike_force.lances == 0 or o.strike_force.lance_bv < 0) return error.CorruptSave;
}

/// Open an offensive conflict on `world_key` from the aggressor-side
/// `template_key` today, as `validate` admits it: the aggressor is the
/// first leader, in campaign order, of a faction hostile to the world's
/// that can stage against it; the defender is the world's ruler; the
/// preparation and fighting are their shortest; the defender learns of it
/// tomorrow. Its forces are a regular two-lance garrison and a veteran
/// three-lance strike. Tests only.
pub fn openConflictForTest(gs: *GameState, world_key: []const u8, template_key: []const u8) !types.ConflictId {
    std.debug.assert(@import("builtin").is_test);
    const row = political_event.find(template_key).?;
    std.debug.assert(row.family == .opening and row.instigator_side == .aggressor);
    const target = planet.find(world_key).?;
    var ruler: ?types.PersonageId = null;
    var leader: ?*const personage.Personage = null;
    for (gs.personages.values()) |*p| {
        if (personage.rulesWorld(p, target.key)) ruler = p.id;
        if (leader == null and p.role == .faction_leader and personage.factionsHostile(p.faction_key, target.faction) and
            !std.mem.eql(u8, p.faction_key, target.faction) and stagingWorld(p.faction_key, target) != null) leader = p;
    }
    const aggressor = leader orelse return error.TestNoAggressor;
    const staging = stagingWorld(aggressor.faction_key, target).?;
    const today = gs.clock.day_index;
    const strike = today + tuning.politics.scheme_prep_days_min + travelDays(staging, target);
    const id: types.ConflictId = @enumFromInt(gs.next_conflict_id);
    try gs.conflicts.put(gs.allocator(), id, .{
        .id = id,
        .template_key = row.key,
        .planet_key = target.key,
        .aggressor = .{ .faction_key = aggressor.faction_key, .personage = aggressor.id },
        .defender = .{ .faction_key = target.faction, .personage = ruler orelse return error.TestNoRuler },
        .instigator = aggressor.id,
        .staging_planet_key = staging.key,
        .opened_day = today,
        .discovery_day = today + 1,
        .strike_day = strike,
        .expires_day = strike + tuning.politics.fight_days_min,
        .local_force = .{ .lances = 2, .quality = .regular, .lance_bv = 1_000, .lance_tons = 200 },
        .strike_force = .{ .lances = 3, .quality = .veteran, .lance_bv = 1_200, .lance_tons = 250 },
    });
    gs.next_conflict_id += 1;
    return id;
}

// ---- Tests ----

const commands = @import("commands.zig");
const digest = @import("digest.zig");
const campaign_backup = @import("campaign_backup.zig");

fn createdForTest(gs: *GameState) !void {
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
}

/// A `Context` of `gs` as it stands, its slices in the campaign arena.
fn contextForTest(gs: *GameState) !Context {
    return Context.build(gs.allocator(), gs);
}

/// Step the calendar to the next 1st of the month, running no phase.
fn toMonthStartForTest(gs: *GameState) void {
    gs.clock.advance();
    while (gs.clock.date.day != 1) gs.clock.advance();
}

fn personageIndexForTest(gs: *const GameState, key: []const u8) usize {
    for (gs.personages.values(), 0..) |p, i| if (std.mem.eql(u8, p.key, key)) return i;
    unreachable;
}

fn rowForTest(key: []const u8) *const Row {
    return political_event.find(key).?;
}

/// A conflict on `planet_key` between two personages, with its days set
/// from `opened` and forces of the given lance BV; it passes `validate`'s
/// timeline checks.
fn conflictForTest(gs: *GameState, aggressor: types.PersonageId, defender: types.PersonageId, planet_key: []const u8, opened: u32, strike_bv: i64, local_bv: i64) Conflict {
    const a = gs.personages.get(aggressor).?;
    const target = planet.find(planet_key).?;
    const staging = stagingWorld(a.faction_key, target).?;
    const strike = opened + tuning.politics.scheme_prep_days_min + travelDays(staging, target);
    const id: types.ConflictId = @enumFromInt(gs.next_conflict_id);
    gs.next_conflict_id += 1;
    return .{
        .id = id,
        .template_key = "border_grab",
        .planet_key = target.key,
        .aggressor = .{ .faction_key = a.faction_key, .personage = aggressor },
        .defender = .{ .faction_key = target.faction, .personage = defender },
        .instigator = aggressor,
        .staging_planet_key = staging.key,
        .opened_day = opened,
        .discovery_day = conflict.discoveryDay(opened, tuning.politics.intel_lag_days_min, 0, strike),
        .strike_day = strike,
        .expires_day = strike + tuning.politics.fight_days_min,
        .local_force = .{ .lances = 2, .quality = .regular, .lance_bv = local_bv, .lance_tons = 200 },
        .strike_force = .{ .lances = 2, .quality = .regular, .lance_bv = strike_bv, .lance_tons = 200 },
    };
}

/// The first world, in catalogue order, that `hostileWorld` admits for
/// personage `pi`, with the industry floor `min_industry`.
fn firstHostileForTest(ctx: *const Context, pi: usize, min_industry: u8) ?usize {
    for (0..world_count) |wi| if (hostileWorld(ctx, pi, wi, min_industry) != null) return wi;
    return null;
}

/// A ruler with a hostile world in reach, and that world.
fn borderRulerForTest(ctx: *const Context) struct { pi: usize, wi: usize } {
    for (ctx.people, 0..) |p, pi| {
        if (p.role != .planetary_ruler) continue;
        if (firstHostileForTest(ctx, pi, 0)) |wi| return .{ .pi = pi, .wi = wi };
    }
    unreachable;
}

test "hostile_world admits a hostile hiring world in reach and refuses one of the same faction, a friendly one, one out of reach and one below the industry floor" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73001 });
    defer gs.deinit();
    try createdForTest(&gs);
    const ctx = try contextForTest(&gs);
    const found = borderRulerForTest(&ctx);
    const p = &ctx.people[found.pi];
    const seat = planet.find(p.seat_planet_key).?;
    try std.testing.expectEqual(ctx.ruler[found.wi].?, hostileWorld(&ctx, found.pi, found.wi, 0).?);
    // Expected sets from the tables: every admitted world is hostile, of
    // another faction, ruled and in reach; every other world is refused.
    var refused_same = false;
    var refused_far = false;
    for (planet.catalog, 0..) |*w, wi| {
        const admitted = hostileWorld(&ctx, found.pi, wi, 0) != null;
        const same = std.mem.eql(u8, w.faction, p.faction_key);
        const hostile = personage.factionsHostile(w.faction, p.faction_key);
        const near = planet.distanceLy(seat, w) <= tuning.politics.scheme_reach_ly;
        try std.testing.expectEqual(!same and hostile and near and personage.worldHasRuler(w), admitted);
        refused_same = refused_same or (same and near);
        refused_far = refused_far or (!same and hostile and !near and personage.worldHasRuler(w));
    }
    try std.testing.expect(refused_same and refused_far);
    // The industry floor: the same world at one more than its industry.
    const industry = planet.catalog[found.wi].industry;
    try std.testing.expectEqual(@as(?u32, null), hostileWorld(&ctx, found.pi, found.wi, industry + 1));
    try std.testing.expect(hostileWorld(&ctx, found.pi, found.wi, industry) != null);
}

test "recent_victor_world admits a world of a faction that recently beat the instigator's, and refuses it without or after that defeat" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73002 });
    defer gs.deinit();
    try createdForTest(&gs);
    const before = try contextForTest(&gs);
    const found = borderRulerForTest(&before);
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&before, found.pi, found.wi));
    // The world's faction held a world against the instigator's faction.
    const p = before.people[found.pi];
    const victor_world = &planet.catalog[found.wi];
    var c = conflictForTest(&gs, p.id, before.people[before.ruler[found.wi].?].id, victor_world.key, 0, 1_000, 1_000);
    gs.clock.day_index = c.expires_day.?;
    c.outcome = .defender_held;
    try gs.conflicts.put(gs.allocator(), c.id, c);
    const after = try contextForTest(&gs);
    try std.testing.expectEqual(after.ruler[found.wi].?, recentVictorWorld(&after, found.pi, found.wi).?);
    // The defeat was the instigator's own attack: a win by the world's
    // faction, not a loss, never admits it the other way round.
    const victor_pi = after.ruler[found.wi].?;
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&after, victor_pi, before.seat[found.pi].?));
    // Past the lookback the defeat is forgotten.
    gs.clock.day_index = c.expires_day.? + tuning.politics.recent_defeat_lookback_days + 1;
    const later = try contextForTest(&gs);
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&later, found.pi, found.wi));
}

test "grudge_seat and rival_seat admit the related personage's seat and refuse every other world" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73003 });
    defer gs.deinit();
    try createdForTest(&gs);
    const scratch = std.testing.allocator;
    for ([_]personage.RelationKind{ .grudge, .rival }) |kind| {
        const ctx = try contextForTest(&gs);
        // The first relation of the kind in the campaign.
        const rel = for (gs.personage_relations.items) |rel| {
            if (rel.kind == kind) break rel;
        } else unreachable;
        const holder = gs.personages.getIndex(rel.from).?;
        const other = gs.personages.getIndex(rel.to).?;
        const related = try relatedTo(scratch, &ctx, rel.from, kind);
        defer scratch.free(related);
        try std.testing.expect(std.mem.indexOfScalar(u32, related, @intCast(other)) != null);
        const seat = ctx.seat[other].?;
        try std.testing.expectEqual(@as(u32, @intCast(other)), relatedSeat(&ctx, related, seat).?);
        for (0..world_count) |wi| {
            const expected = for (related) |q| {
                if (seatIs(ctx.seat[q], wi)) break true;
            } else false;
            try std.testing.expectEqual(expected, relatedSeat(&ctx, related, wi) != null);
        }
        // A grudge runs one way: its target holds the holder only through
        // a grudge of its own; a rival reads from either end.
        const back = try relatedTo(scratch, &ctx, rel.to, kind);
        defer scratch.free(back);
        const own_grudge = for (gs.personage_relations.items) |r| {
            if (r.kind == .grudge and r.from == rel.to and r.to == rel.from) break true;
        } else false;
        try std.testing.expectEqual(kind == .rival or own_grudge, std.mem.indexOfScalar(u32, back, @intCast(holder)) != null);
    }
}

test "ally_foe_world admits a world hostile to an ally's faction in the ally's reach, and refuses one that is not" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73004 });
    defer gs.deinit();
    try createdForTest(&gs);
    const ctx = try contextForTest(&gs);
    const rel = for (gs.personage_relations.items) |rel| {
        if (rel.kind == .ally) break rel;
    } else unreachable;
    const ally = gs.personages.getIndex(rel.to).?;
    const allies = [_]u32{@intCast(ally)};
    const ally_seat = &planet.catalog[ctx.seat[ally].?];
    const ally_faction = ctx.people[ally].faction_key;
    var refused: usize = 0;
    for (planet.catalog, 0..) |*w, wi| {
        const expected = personage.worldHasRuler(w) and personage.factionsHostile(ally_faction, w.faction) and
            planet.distanceLy(ally_seat, w) <= tuning.politics.scheme_reach_ly;
        try std.testing.expectEqual(expected, allyFoeWorld(&ctx, &allies, wi) != null);
        refused += @intFromBool(!expected);
    }
    try std.testing.expect(refused > 0);
    try std.testing.expectEqual(@as(?u32, null), allyFoeWorld(&ctx, &.{}, ctx.seat[ally].?));
}

test "own_seat admits a ruler's own seat at or below the loyalty bound and refuses it above, or with no liege" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73005 });
    defer gs.deinit();
    try createdForTest(&gs);
    const rel = for (gs.personage_relations.items) |*rel| {
        if (rel.kind == .liege) break rel;
    } else unreachable;
    const pi = gs.personages.getIndex(rel.from).?;
    const seat = (try contextForTest(&gs)).seat[pi].?;
    rel.weight = tuning.politics.secession_loyalty_max;
    var ctx = try contextForTest(&gs);
    try std.testing.expectEqual(@as(u32, @intCast(pi)), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), seat).?);
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), (@as(usize, seat) + 1) % world_count));
    rel.weight = tuning.politics.secession_loyalty_max + 1;
    ctx = try contextForTest(&gs);
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), seat));
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, null, seat));
    // The sides: the liege attacks and the instigator defends its seat.
    rel.weight = tuning.politics.secession_loyalty_max;
    ctx = try contextForTest(&gs);
    const sides = sidesOf(&ctx, @intCast(pi), rowForTest("secession_revolt"), seat, @intCast(pi)).?;
    try std.testing.expectEqual(rel.to, sides.aggressor.personage);
    try std.testing.expectEqual(rel.from, sides.defender.personage);
}

test "a pirate template takes only a pirate's ruler and every other template only a non-pirate" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73006 });
    defer gs.deinit();
    try createdForTest(&gs);
    var pirate: ?*const personage.Personage = null;
    var lyran: ?*const personage.Personage = null;
    for (gs.personages.values()) |*p| {
        if (p.role != .planetary_ruler or !p.motives.contains(.profit)) continue;
        if (std.mem.eql(u8, p.faction_key, personage.catch_all_faction_key)) pirate = pirate orelse p;
        if (std.mem.eql(u8, p.faction_key, "LC")) lyran = lyran orelse p;
    }
    try std.testing.expect(instigatorEligible(pirate.?, rowForTest("pirate_predation")));
    try std.testing.expect(!instigatorEligible(lyran.?, rowForTest("pirate_predation")));
    try std.testing.expect(instigatorEligible(lyran.?, rowForTest("industrial_seizure")));
    try std.testing.expect(!instigatorEligible(pirate.?, rowForTest("industrial_seizure")));
    // A role or motive the template does not name refuses it.
    var heir = lyran.?.*;
    heir.role = .heir;
    try std.testing.expect(!instigatorEligible(&heir, rowForTest("industrial_seizure")));
    var no_motive = lyran.?.*;
    no_motive.motives = .initOne(.honor);
    try std.testing.expect(!instigatorEligible(&no_motive, rowForTest("industrial_seizure")));
    // The weight grows with ambition.
    var calm = lyran.?.*;
    calm.ambition = 0;
    try std.testing.expectEqual(@as(u64, rowForTest("border_grab").weight), schemeWeight(rowForTest("border_grab"), &calm));
    calm.ambition = 9;
    try std.testing.expectEqual(@as(u64, rowForTest("border_grab").weight) * 10, schemeWeight(rowForTest("border_grab"), &calm));
}

test "the staging world is the aggressor faction's nearest, ties in catalogue order, never the target" {
    const worlds = [_]planet.Planet{
        .{ .key = "target", .name = "Target", .faction = "LC", .x = 0, .y = 0, .industry = 1 },
        .{ .key = "far", .name = "Far", .faction = "DC", .x = 50, .y = 0, .industry = 1 },
        .{ .key = "tie_a", .name = "Tie A", .faction = "DC", .x = 0, .y = 20, .industry = 1 },
        .{ .key = "tie_b", .name = "Tie B", .faction = "DC", .x = 20, .y = 0, .industry = 1 },
        .{ .key = "other", .name = "Other", .faction = "FS", .x = 1, .y = 0, .industry = 1 },
    };
    try std.testing.expectEqualStrings("tie_a", stagingWorldIn(&worlds, "DC", &worlds[0]).?.key);
    // A target of the aggressor's own faction is never its own staging world.
    try std.testing.expectEqualStrings("tie_b", stagingWorldIn(&worlds, "DC", &worlds[2]).?.key);
    // The target's own faction stages from elsewhere, never the target.
    try std.testing.expectEqual(@as(?*const planet.Planet, null), stagingWorldIn(&worlds, "LC", &worlds[0]));
    try std.testing.expectEqual(@as(?*const planet.Planet, null), stagingWorldIn(&worlds, "CC", &worlds[0]));
    // On the real map, the owner equals a plain scan.
    const target = planet.find("skye").?;
    var best: ?*const planet.Planet = null;
    for (planet.catalog) |*w| if (std.mem.eql(u8, w.faction, "FWL") and (best == null or planet.distanceLy(w, target) < planet.distanceLy(best.?, target))) {
        best = w;
    };
    try std.testing.expectEqual(best.?, stagingWorld("FWL", target).?);
}

test "the first month start opens conflicts whose days follow the travel rule, and none at opening is logged" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73007 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    const logs = gs.event_log.items.len;
    const first_id = gs.next_conflict_id;
    const opened = try runSchemes(&gs);
    try std.testing.expectEqual(@as(usize, tuning.politics.schemes_per_month), opened.len);
    try std.testing.expectEqual(logs, gs.event_log.items.len);
    for (opened.slice(), first_id..) |id, want| {
        try std.testing.expectEqual(@as(u32, @intCast(want)), @intFromEnum(id));
        const c = gs.conflicts.get(id).?;
        const o = conflict.offense(&c).?;
        const target = planet.find(c.planet_key).?;
        const staging = planet.find(o.staging_planet_key).?;
        const travel = logistics.daysForJumps(planet.jumpsBetween(staging, target));
        const prep = o.strike_day - travel - c.opened_day;
        try std.testing.expect(prep >= tuning.politics.scheme_prep_days_min and prep <= tuning.politics.scheme_prep_days_max);
        try std.testing.expectEqual(gs.clock.day_index, c.opened_day);
        try std.testing.expect(c.opened_day < c.discovery_day and c.discovery_day < o.strike_day and o.strike_day < o.expires_day);
        try std.testing.expectEqual(conflict.Status.preparing, conflict.status(&c, gs.clock.day_index));
        try std.testing.expect(!std.mem.eql(u8, o.staging_planet_key, c.planet_key));
        try std.testing.expectEqualStrings(o.aggressor.faction_key, staging.faction);
    }
    try std.testing.expectEqual(first_id + @as(u32, @intCast(opened.len)), gs.next_conflict_id);
    // The drawn pair shares neither instigator nor world.
    const a = gs.conflicts.get(opened.ids[0]).?;
    const b = gs.conflicts.get(opened.ids[1]).?;
    try std.testing.expect(a.instigator != b.instigator and !std.mem.eql(u8, a.planet_key, b.planet_key));
    try validate(&gs);
}

/// Unresolved offensive conflicts.
fn offensiveOpenForTest(gs: *const GameState) usize {
    var n: usize = 0;
    for (gs.conflicts.values()) |*c| n += @intFromBool(c.family == .offensive and c.outcome == null);
    return n;
}

test "no second unresolved conflict opens on a world or for an instigator, and none opens at the cap" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73008 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    _ = try runSchemes(&gs);
    const ctx = try contextForTest(&gs);
    const pool = try candidates(std.testing.allocator, &ctx, .schemes);
    defer std.testing.allocator.free(pool);
    // A standing need bars no scheme; an offensive conflict bars its world
    // and its instigator.
    for (pool) |c| for (gs.conflicts.values()) |*open| if (open.family == .offensive) {
        try std.testing.expect(!std.mem.eql(u8, planet.catalog[c.world].key, open.planet_key));
        try std.testing.expect(ctx.people[c.instigator].id != open.instigator);
    };
    var standing_world = false;
    for (pool) |c| for (gs.conflicts.values()) |*open| {
        standing_world = standing_world or (open.family == .standing and std.mem.eql(u8, planet.catalog[c.world].key, open.planet_key));
    };
    try std.testing.expect(standing_world);
    // At the cap: the unresolved count is the cap and nothing opens.
    var count = offensiveOpenForTest(&gs);
    while (count < tuning.politics.max_open_conflicts) : (count = offensiveOpenForTest(&gs)) {
        const more = try runSchemes(&gs);
        if (more.len == 0) break;
    }
    try std.testing.expectEqual(@as(usize, tuning.politics.max_open_conflicts), offensiveOpenForTest(&gs));
    const before = digest.stateHash(&gs);
    try std.testing.expectEqual(@as(usize, 0), (try runSchemes(&gs)).len);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try validate(&gs);
}

test "two campaigns on one seed open the same conflicts over 24 months, an unrelated command changes none, and every invariant holds" {
    var a = GameState.init(std.testing.allocator, .{ .seed = 73009 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 73009 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    // One campaign hires; the political world never reads the player.
    _ = try commands.execute(&b, .{ .hire = .{ .first = "Grayson", .last = "Carlyle", .role = .mekwarrior } });
    var resolved: usize = 0;
    for (0..24) |_| {
        for ([_]*GameState{ &a, &b }) |g| {
            g.clock.advance();
            try advanceWorld(g);
            while (g.clock.date.day != 1) {
                g.clock.advance();
                try advanceWorld(g);
            }
        }
        try validate(&a);
        var ha = std.hash.Wyhash.init(0);
        var hb = std.hash.Wyhash.init(0);
        digest.update(&ha, a.conflicts);
        digest.update(&hb, b.conflicts);
        try std.testing.expectEqual(ha.final(), hb.final());
        try std.testing.expectEqualSlices(u8, &a.rng.encode(.politics), &b.rng.encode(.politics));
    }
    var offensive: usize = 0;
    var stood_down: usize = 0;
    for (a.conflicts.values()) |*c| {
        if (conflict.offense(c)) |o| {
            try std.testing.expect(c.opened_day < c.discovery_day and c.discovery_day < o.strike_day and o.strike_day < o.expires_day);
            offensive += 1;
            resolved += @intFromBool(c.outcome != null);
        } else stood_down += @intFromBool(c.outcome == .stood_down);
    }
    try std.testing.expect(offensive > 2 * tuning.politics.schemes_per_month and resolved > 0);
    // Without a contract to hold them, standing needs stand down once their
    // lifetime passes and are replaced.
    try std.testing.expect(stood_down > 0);
}

test "advancing the political world moves only the politics stream and leaves the board and listings alone" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73010 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    const before = gs.rng;
    var board = std.hash.Wyhash.init(0);
    digest.update(&board, gs.contract_offers);
    digest.update(&board, gs.market_listings);
    digest.update(&board, gs.candidates);
    try advanceWorld(&gs);
    try std.testing.expect(gs.conflicts.count() > 0);
    for (std.enums.values(rng_mod.Stream)) |stream| {
        const moved = !std.mem.eql(u8, &before.encode(stream), &gs.rng.encode(stream));
        try std.testing.expectEqual(stream == .politics, moved);
    }
    var after = std.hash.Wyhash.init(0);
    digest.update(&after, gs.contract_offers);
    digest.update(&after, gs.market_listings);
    digest.update(&after, gs.candidates);
    try std.testing.expectEqual(board.final(), after.final());
}

/// A campaign holding one conflict of known forces on Skye, attacked from
/// a world hostile to the Lyran Commonwealth. Its seat HQ stands on Skye,
/// so every step of the conflict is news (`news.newsReach`).
fn skyeConflictForTest(gs: *GameState, strike_bv: i64, local_bv: i64) !types.ConflictId {
    try createdForTest(gs);
    gs.hqs.getPtr(gs.seat()).?.planet_key = "skye";
    var attacker: ?types.PersonageId = null;
    var defender: ?types.PersonageId = null;
    for (gs.personages.values()) |p| {
        if (p.role == .faction_leader and std.mem.eql(u8, p.faction_key, "FWL")) attacker = p.id;
        if (p.role == .planetary_ruler and std.mem.eql(u8, p.seat_planet_key, "skye")) defender = p.id;
    }
    const c = conflictForTest(gs, attacker.?, defender.?, "skye", gs.clock.day_index, strike_bv, local_bv);
    try gs.conflicts.put(gs.allocator(), c.id, c);
    return c.id;
}

/// Run `advanceWorld` on day `day`, with a calendar date that is not the
/// 1st, so only due transitions run.
fn advanceOnForTest(gs: *GameState, day: u32) !void {
    gs.clock.day_index = day;
    gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
    try advanceWorld(gs);
}

fn politicsLinesForTest(gs: *const GameState) usize {
    var n: usize = 0;
    for (gs.event_log.items) |e| n += @intFromBool(e.category == .politics);
    return n;
}

test "discovery, the strike and resolution happen on their days with one politics line each" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73011 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    const c = gs.conflicts.get(id).?;
    try advanceOnForTest(&gs, c.discovery_day - 1);
    try std.testing.expectEqual(@as(usize, 0), politicsLinesForTest(&gs));
    try advanceOnForTest(&gs, c.discovery_day);
    try std.testing.expectEqual(@as(usize, 1), politicsLinesForTest(&gs));
    try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[gs.event_log.items.len - 1].text, "learns of a threat to Skye") != null);
    try std.testing.expectEqual(conflict.Status.threatened, conflict.status(&gs.conflicts.get(id).?, gs.clock.day_index));
    try advanceOnForTest(&gs, c.strike_day.?);
    try std.testing.expectEqual(@as(usize, 2), politicsLinesForTest(&gs));
    try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[gs.event_log.items.len - 1].text, "fighting begins on Skye") != null);
    try advanceOnForTest(&gs, c.expires_day.? - 1);
    try std.testing.expectEqual(@as(?conflict.Outcome, null), gs.conflicts.get(id).?.outcome);
    try advanceOnForTest(&gs, c.expires_day.?);
    try std.testing.expectEqual(@as(usize, 3), politicsLinesForTest(&gs));
    try std.testing.expect(gs.conflicts.get(id).?.outcome != null);
    try advanceOnForTest(&gs, c.expires_day.? + 1);
    try std.testing.expectEqual(@as(usize, 3), politicsLinesForTest(&gs));
    try validate(&gs);
}

test "two due conflicts on one day go in id order" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73012 });
    defer gs.deinit();
    const first = try skyeConflictForTest(&gs, 1_000, 1_000);
    var second = gs.conflicts.get(first).?;
    second.id = @enumFromInt(gs.next_conflict_id);
    gs.next_conflict_id += 1;
    second.planet_key = "tharkad";
    try gs.conflicts.put(gs.allocator(), second.id, second);
    // A second HQ on Tharkad, beyond reach of Skye, hears the second.
    const far: types.HqId = @enumFromInt(gs.next_hq_id);
    gs.next_hq_id += 1;
    try gs.hqs.put(gs.allocator(), far, .{ .id = far, .name = "Far", .tier = .field, .planet_key = "tharkad" });
    try advanceOnForTest(&gs, second.discovery_day);
    const log = gs.event_log.items;
    try std.testing.expect(std.mem.indexOf(u8, log[log.len - 2].text, "threat to Skye") != null);
    try std.testing.expect(std.mem.indexOf(u8, log[log.len - 1].text, "threat to Tharkad") != null);
    // Their items take the ids in the same order.
    const items = gs.news_items.values();
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(first, items[0].conflict);
    try std.testing.expectEqual(second.id, items[1].conflict);
    try std.testing.expect(@intFromEnum(items[0].id) < @intFromEnum(items[1].id));
    try std.testing.expectEqualStrings("skye", items[0].reach_from_planet_key);
    try std.testing.expectEqualStrings("tharkad", items[1].reach_from_planet_key);
}

/// The sentence a `[politics]` log entry carries, after its tag.
fn politicsSentenceForTest(entry: *const state_mod.LogEntry) []const u8 {
    const tag = "[politics] ";
    const at = std.mem.indexOf(u8, entry.text, tag).?;
    return entry.text[at + tag.len ..];
}

test "a conflict a presence hears is news on its discovery, strike and resolution days, and on no other" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73019 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    const c = gs.conflicts.get(id).?;
    // Every standing need is due on no day: none makes news.
    var standing: usize = 0;
    for (gs.conflicts.values()) |v| standing += @intFromBool(v.family == .standing);
    try std.testing.expect(standing > 0);
    const days = [_]u32{ c.discovery_day, c.strike_day.?, c.expires_day.? };
    const kinds = [_]news_dom.NewsKind{ .discovery, .strike, .resolution };
    const severities = [_]news_dom.Severity{ .notable, .notable, .major };
    var day = c.opened_day;
    while (day <= c.expires_day.? + 1) : (day += 1) {
        const items_before = gs.news_items.count();
        const lines_before = politicsLinesForTest(&gs);
        try advanceOnForTest(&gs, day);
        const at = std.mem.indexOfScalar(u32, &days, day) orelse {
            try std.testing.expectEqual(items_before, gs.news_items.count());
            try std.testing.expectEqual(lines_before, politicsLinesForTest(&gs));
            continue;
        };
        try std.testing.expectEqual(items_before + 1, gs.news_items.count());
        try std.testing.expectEqual(lines_before + 1, politicsLinesForTest(&gs));
        const item = gs.news_items.values()[items_before];
        try std.testing.expectEqual(@as(u32, @intCast(items_before + 1)), @intFromEnum(item.id));
        try std.testing.expectEqual(kinds[at], item.kind);
        try std.testing.expectEqual(id, item.conflict);
        try std.testing.expectEqual(news_dom.PresenceKind.hq, item.reach_from);
        try std.testing.expectEqualStrings("skye", item.reach_from_planet_key);
        try std.testing.expectEqual(@as(?u32, day), news_dom.day(&item, .{ .conflict = gs.conflicts.getPtr(id).? }, gs.conflict_beats.items));
        try std.testing.expectEqual(severities[at], news_dom.severity(item.kind));
        // The item's text is the sentence its log line carries.
        const entry = &gs.event_log.items[gs.event_log.items.len - 1];
        try std.testing.expectEqual(state_mod.LogCategory.politics, entry.category);
        try std.testing.expectEqualStrings(politicsSentenceForTest(entry), item.text);
    }
    try std.testing.expectEqual(@as(u32, 4), gs.next_news_id);
    try news.validate(&gs);
}

test "a conflict no presence hears still resolves on its day, moves its world and draws as its heard twin, with no news" {
    var heard = GameState.init(std.testing.allocator, .{ .seed = 73020 });
    defer heard.deinit();
    var unheard = GameState.init(std.testing.allocator, .{ .seed = 73020 });
    defer unheard.deinit();
    const id = try skyeConflictForTest(&heard, 1_000, 1_000);
    _ = try skyeConflictForTest(&unheard, 1_000, 1_000);
    // Tharkad is beyond reach of Skye, and the campaign has no company.
    unheard.hqs.getPtr(unheard.seat()).?.planet_key = "tharkad";
    try std.testing.expectEqual(@as(?news.Reach, null), try news.newsReach(&unheard, "skye"));
    const c = heard.conflicts.get(id).?;
    for ([_]*GameState{ &heard, &unheard }) |g| {
        var day = c.opened_day;
        while (day <= c.expires_day.?) : (day += 1) try advanceOnForTest(g, day);
    }
    const outcome = unheard.conflicts.get(id).?.outcome;
    try std.testing.expect(outcome != null);
    try std.testing.expectEqual(heard.conflicts.get(id).?.outcome, outcome);
    try std.testing.expectEqualSlices(u8, &heard.rng.encode(.politics), &unheard.rng.encode(.politics));
    var hw = std.hash.Wyhash.init(0);
    var uw = std.hash.Wyhash.init(0);
    digest.update(&hw, heard.world_states);
    digest.update(&uw, unheard.world_states);
    try std.testing.expectEqual(hw.final(), uw.final());
    try std.testing.expect(unheard.world_states.get("skye") != null);
    // The world line is written at any distance; news only in reach.
    for ([_]*GameState{ &heard, &unheard }) |g| {
        var world_lines: usize = 0;
        for (g.event_log.items) |e| world_lines += @intFromBool(std.mem.indexOf(u8, e.text, "[world] ") != null);
        try std.testing.expectEqual(@as(usize, 1), world_lines);
    }
    try std.testing.expectEqual(@as(usize, 3), heard.news_items.count());
    try std.testing.expectEqual(@as(usize, 3), politicsLinesForTest(&heard));
    try std.testing.expectEqual(@as(usize, 0), unheard.news_items.count());
    try std.testing.expectEqual(@as(usize, 0), politicsLinesForTest(&unheard));
    try std.testing.expectEqual(@as(u32, 1), unheard.next_news_id);
}

/// The fills and lapses of NPC bids a twin's run made
/// (`competition.runDaily`), and the bids it has based a bidder for.
const BidTallyForTest = struct {
    fills: usize = 0,
    lapses: usize = 0,
    placed: std.ArrayListUnmanaged(conflict.PositionBid) = .empty,

    fn deinit(self: *BidTallyForTest) void {
        self.placed.deinit(std.testing.allocator);
    }
};

/// One day of a twin's markets phase: the political world, the NPC
/// contracts and the NPC bids (`competition.runDaily`), tallied into
/// `tally`. Each bid newly pending gets its fill a bidder that can arrive
/// (`competition.placeBiddersForTest`), alike in twins sharing a political
/// world. Tests only.
fn marketsDayForTest(g: *GameState, tally: *BidTallyForTest) !void {
    const competition = @import("competition.zig");
    g.clock.advance();
    try advanceWorld(g);
    try merc_contracts.runDaily(g);
    var due: usize = 0;
    for (g.position_bids.items) |b| due += @intFromBool(b.fill_day == g.clock.day_index);
    const contracts = g.contracts.count();
    try competition.runDaily(g);
    const hired = g.contracts.count() - contracts;
    tally.fills += hired;
    tally.lapses += due - hired;
    try competition.placeBiddersForTest(g, &tally.placed);
}

test "two campaigns on one seed with their HQs on different worlds hold the same political world and the same merc company hires, bids, fills and movements, and their news differs" {
    // Rule 71 and §K "Progression is independent of the player": presence
    // decides only who hears, beats included (decision B7). The merc
    // companies' hires, the NPC bids and their fills, and the companies'
    // movements follow the political world in the same phase
    // (`merc_contracts.runDaily`, `competition.runDaily`; decision O1) and
    // read no player presence either.
    var a = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    a.hqs.getPtr(a.seat()).?.planet_key = "skye";
    b.hqs.getPtr(b.seat()).?.planet_key = "tharkad";
    var tallies = [_]BidTallyForTest{ .{}, .{} };
    defer for (&tallies) |*t| t.deinit();
    // Two years: long enough for defender hires and an escalation, which
    // only a company that can arrive before the resolution answers.
    for (0..24) |_| {
        for ([_]*GameState{ &a, &b }, &tallies) |g, *t| {
            try marketsDayForTest(g, t);
            while (g.clock.date.day != 1) try marketsDayForTest(g, t);
        }
    }
    // The window holds a fill and a lapse, the same in both.
    try std.testing.expect(tallies[0].fills > 0 and tallies[0].lapses > 0);
    try std.testing.expectEqual(tallies[0].fills, tallies[1].fills);
    try std.testing.expectEqual(tallies[0].lapses, tallies[1].lapses);
    try std.testing.expectEqualSlices(conflict.PositionBid, a.position_bids.items, b.position_bids.items);
    try std.testing.expectEqual(npcHiresHashForTest(&a), npcHiresHashForTest(&b));
    // Hires were made, and some company has moved.
    var hires: usize = 0;
    var moved: usize = 0;
    for (a.contracts.values()) |*c| hires += @intFromBool(!a.contractOwnedByPlayer(c));
    for (a.forces.values()) |f| moved += @intFromBool(!f.ownedByPlayer() and (f.location_planet != null or f.return_eta_day != null));
    try std.testing.expect(hires > 0 and moved > 0);
    {
        var ha = std.hash.Wyhash.init(0);
        var hb = std.hash.Wyhash.init(0);
        digest.update(&ha, a.contracts);
        digest.update(&hb, b.contracts);
        for ([_]*GameState{ &a, &b }, [_]*std.hash.Wyhash{ &ha, &hb }) |g, h| for (g.forces.values()) |f| if (!f.ownedByPlayer()) {
            digest.update(h, f.id);
            digest.update(h, f.location_planet);
            digest.update(h, f.return_eta_day);
        };
        try std.testing.expectEqual(ha.final(), hb.final());
    }
    var discovered: usize = 0;
    var struck: usize = 0;
    var resolved: usize = 0;
    for (a.conflicts.values()) |*c| if (conflict.offense(c)) |o| {
        discovered += @intFromBool(c.discovery_day <= a.clock.day_index);
        struck += @intFromBool(o.strike_day <= a.clock.day_index);
        resolved += @intFromBool(c.outcome != null);
    };
    try std.testing.expect(discovered > 0 and struck > 0 and resolved > 0);
    // The window holds defender hires and escalations (decisions H2, H3),
    // which read no presence either.
    const kinds = hireKindsForTest(&a);
    try std.testing.expect(kinds.defence > 0);
    try std.testing.expect(kinds.escalation > 0);
    try std.testing.expect(a.conflict_beats.items.len > 0);
    // Intrigues and their relation changes and depositions read no
    // presence either (decision N10).
    try std.testing.expect(a.intrigues.count() > 0);
    inline for (.{ "personages", "personage_relations", "intrigues", "next_intrigue_id", "conflicts", "conflict_beats", "world_states" }) |field| {
        var ha = std.hash.Wyhash.init(0);
        var hb = std.hash.Wyhash.init(0);
        digest.update(&ha, @field(a, field));
        digest.update(&hb, @field(b, field));
        try std.testing.expectEqual(ha.final(), hb.final());
    }
    try std.testing.expectEqualSlices(u8, &a.rng.encode(.politics), &b.rng.encode(.politics));
    try std.testing.expect(a.news_items.count() + b.news_items.count() > 0);
    var na = std.hash.Wyhash.init(0);
    var nb = std.hash.Wyhash.init(0);
    digest.update(&na, a.news_items);
    digest.update(&nb, b.news_items);
    try std.testing.expect(na.final() != nb.final());
    try news.validate(&a);
    try news.validate(&b);
}

/// How many of `gs`'s NPC contracts are defence and escalation hires
/// (`conflict.hireKind`). Tests only.
fn hireKindsForTest(gs: *const GameState) struct { defence: usize, escalation: usize } {
    var defence: usize = 0;
    var escalation: usize = 0;
    for (gs.contracts.values()) |*c| {
        if (gs.contractOwnedByPlayer(c)) continue;
        const k = gs.conflicts.getPtr(c.conflict_id) orelse continue;
        const kind = conflict.hireKind(k, c.side, c.on_station_by) orelse continue;
        defence += @intFromBool(kind == .defence);
        escalation += @intFromBool(kind == .escalation);
    }
    return .{ .defence = defence, .escalation = escalation };
}

/// Every NPC contract's hire as it stands, in contract order, ids aside:
/// its company, conflict, side, kind, station and arrival days, status and
/// terms. Tests only.
fn npcHiresHashForTest(gs: *const GameState) u64 {
    var h = std.hash.Wyhash.init(0);
    for (gs.contracts.values()) |*c| {
        if (gs.contractOwnedByPlayer(c)) continue;
        digest.update(&h, .{ c.assigned_company, c.conflict_id, c.side, c.kind, c.on_station_by, c.arrive_day, c.status, c.terms });
    }
    return h.final();
}

test "a campaign whose player holds an accepted, unfought position in a conflict and its twin that holds none hire the same merc companies, draw the same escalations and bids, fill them alike and keep the same political world and .politics stream" {
    // §K "Progression is independent of the player"; decisions D14, O1: the
    // player's acceptance is never an input to a hire, an escalation, a bid
    // or a fill.
    var a = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    a.hqs.getPtr(a.seat()).?.planet_key = "skye";
    b.hqs.getPtr(b.seat()).?.planet_key = "skye";
    var held: ?types.ConflictId = null;
    var tallies = [_]BidTallyForTest{ .{}, .{} };
    defer for (&tallies) |*t| t.deinit();
    // Two years, as the presence twin's.
    for (0..24) |_| {
        for ([_]*GameState{ &a, &b }, &tallies) |g, *t| {
            try marketsDayForTest(g, t);
            while (g.clock.date.day != 1) try marketsDayForTest(g, t);
        }
        // Once the first offensive conflict opens, b's player takes its
        // defender position, accepted and never fought.
        if (held == null) for (b.conflicts.values()) |*k| {
            if (k.family != .offensive or k.outcome != null) continue;
            const company = try b.createForce("Player Co", .company, .none);
            const cid: types.ContractId = @enumFromInt(b.next_contract_id);
            b.next_contract_id += 1;
            try b.contracts.put(b.allocator(), cid, .{
                .id = cid,
                .kind = .recon_raid,
                .employer_key = k.defender.faction_key,
                .enemy_key = k.aggressor.?.faction_key,
                .planet_key = k.planet_key,
                .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
                .status = .accepted,
                .assigned_company = company,
                .conflict_id = k.id,
                .side = .defender,
                .on_station_by = k.strike_day,
                .close_day = k.strike_day,
            });
            held = k.id;
            break;
        };
    }
    try std.testing.expect(held != null);
    const kinds = hireKindsForTest(&a);
    try std.testing.expect(kinds.defence > 0 and kinds.escalation > 0);
    // The held conflict's own hires follow its twin's.
    var held_hires: usize = 0;
    for (a.contracts.values()) |*c| held_hires += @intFromBool(c.conflict_id == held.? and !a.contractOwnedByPlayer(c));
    try std.testing.expect(held_hires > 0);
    try std.testing.expectEqual(npcHiresHashForTest(&a), npcHiresHashForTest(&b));
    try std.testing.expect(tallies[0].fills > 0 and tallies[0].lapses > 0);
    try std.testing.expectEqual(tallies[0].fills, tallies[1].fills);
    try std.testing.expectEqual(tallies[0].lapses, tallies[1].lapses);
    try std.testing.expectEqualSlices(conflict.PositionBid, a.position_bids.items, b.position_bids.items);
    try std.testing.expect(a.conflict_beats.items.len > 0);
    try std.testing.expect(a.intrigues.count() > 0);
    inline for (.{ "personages", "personage_relations", "intrigues", "conflicts", "conflict_beats", "world_states" }) |field| {
        var ha = std.hash.Wyhash.init(0);
        var hb = std.hash.Wyhash.init(0);
        digest.update(&ha, @field(a, field));
        digest.update(&hb, @field(b, field));
        try std.testing.expectEqual(ha.final(), hb.final());
    }
    try std.testing.expectEqualSlices(u8, &a.rng.encode(.politics), &b.rng.encode(.politics));
    // Standing differs only by decision N5's change on the held conflict's
    // side personages, once it resolved: no draw read it.
    try std.testing.expectEqual(@as(usize, 0), a.personage_standing.count());
    const k = b.conflicts.get(held.?).?;
    for (b.personage_standing.keys(), b.personage_standing.values()) |id, value| {
        try std.testing.expect(k.outcome != null);
        try std.testing.expect(id == k.defender.personage or id == k.aggressor.?.personage);
        const step: i32 = tuning.politics.personage_standing_step;
        try std.testing.expectEqual(if (id == k.defender.personage) step else -step, value);
    }
}

test "a day whose only happening is news within reach stops time no more than the same day out of reach" {
    // Decision D11: news never stops time.
    const checklist = @import("checklist.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var heard = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer heard.deinit();
    var unheard = GameState.init(std.testing.allocator, .{ .seed = 73022 });
    defer unheard.deinit();
    const id = try skyeConflictForTest(&heard, 1_000, 1_000);
    _ = try skyeConflictForTest(&unheard, 1_000, 1_000);
    unheard.hqs.getPtr(unheard.seat()).?.planet_key = "tharkad";
    const discovery = heard.conflicts.get(id).?.discovery_day;
    var stops: [2]?checklist.Stop = undefined;
    for ([_]*GameState{ &heard, &unheard }, &stops) |g, *stop| {
        g.clock.day_index = discovery - 1;
        g.clock.date = .{ .year = 3025, .month = 3, .day = 14 };
        const watch = try checklist.watchDay(arena.allocator(), g);
        try advanceOnForTest(g, discovery);
        stop.* = checklist.advanceStop(g, &watch);
    }
    try std.testing.expectEqual(@as(usize, 1), heard.news_items.count());
    try std.testing.expectEqual(@as(usize, 0), unheard.news_items.count());
    try std.testing.expectEqual(stops[1], stops[0]);
    try std.testing.expectEqual(@as(?checklist.Stop, null), stops[0]);
}

test "a news counter that cannot hold the day's items, or is 0, refuses the day and changes nothing" {
    for ([_]u32{ std.math.maxInt(u32), 0 }) |counter| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 73023 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, 1_000, 1_000);
        gs.next_news_id = counter;
        gs.clock.day_index = gs.conflicts.get(id).?.discovery_day;
        gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
        const before = digest.stateHash(&gs);
        try std.testing.expectError(error.CorruptSave, advanceWorld(&gs));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
    // One below the last id holds exactly one more item.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73023 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    gs.next_news_id = std.math.maxInt(u32) - 1;
    try advanceOnForTest(&gs, gs.conflicts.get(id).?.discovery_day);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), gs.next_news_id);
}

/// A seed whose first `.politics` basis-point draw is below `chance` when
/// `below`, else at or above it.
fn politicsSeedForTest(chance: types.Bp, below: bool) u64 {
    var seed: u64 = 1;
    while (true) : (seed += 1) {
        var prng = rng_mod.Rng.fresh(seed, .politics);
        const roll: types.Bp = prng.random().uintLessThan(u32, @intCast(types.full_bp));
        if ((roll < chance) == below) return seed;
    }
}

test "resolution draws the outcome against the force chance and moves the world by the conflict delta, clamped" {
    for ([_]bool{ true, false }) |low| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 73013 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, 1_000, 3_000);
        const c = gs.conflicts.get(id).?;
        const chance = conflict.aggressorWinChanceBp(c.strike_force.?, c.local_force, 0, 0);
        try std.testing.expectEqual(@as(types.Bp, 2_500), chance);
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(chance, low), .politics);
        // A world near the top of its security range is clamped.
        try gs.world_states.put(gs.allocator(), "skye", .{ .security = 98, .employer_control = -97 });
        try advanceOnForTest(&gs, c.expires_day.?);
        const outcome: conflict.Outcome = if (low) .aggressor_won else .defender_held;
        try std.testing.expectEqual(@as(?conflict.Outcome, outcome), gs.conflicts.get(id).?.outcome);
        const delta = world_state.conflictWorldDelta(outcome);
        const ws = gs.world_states.get("skye").?;
        try std.testing.expectEqual(@as(i16, @min(100, 98 + delta.security)), ws.security);
        try std.testing.expectEqual(@as(i16, @max(-100, -97 + delta.employer_control)), ws.employer_control);
        try std.testing.expectEqual(delta.enemy_influence, ws.enemy_influence);
        try std.testing.expectEqual(delta.infrastructure_strain, ws.infrastructure_strain);
        try std.testing.expectEqual(gs.clock.day_index, ws.last_cause_day);
    }
}

/// A seed whose first `.politics` basis-point draw lies in `[low, high)`.
fn politicsSeedBetweenForTest(low: types.Bp, high: types.Bp) u64 {
    var seed: u64 = 1;
    while (true) : (seed += 1) {
        var prng = rng_mod.Rng.fresh(seed, .politics);
        const roll: types.Bp = prng.random().uintLessThan(u32, @intCast(types.full_bp));
        if (roll >= low and roll < high) return seed;
    }
}

test "resolution counts the fieldable BV of the merc companies on station on each side on its day" {
    // Decision E4's commitment term (R11b-D10): an aggressor-side company
    // raises the aggressor's chance and a defender-side one lowers it. Each
    // draw lies between the forces' chance alone and the chance with the
    // company, so only the company's BV decides the outcome.
    for ([_]contract_mod.ConflictSide{ .aggressor, .defender }) |side| {
        errdefer std.debug.print("side {s}\n", .{@tagName(side)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 73016 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, 1_000, 3_000);
        const c = gs.conflicts.get(id).?;
        const company = gs.merc_companies.keys()[0];
        _ = try merc_contracts.onStationForTest(&gs, company, id, side);
        const bv: i64 = @import("rivals.zig").mercCompanyFieldableBv(&gs, company);
        try std.testing.expect(bv > 0);
        const strike: i128 = @as(i128, c.strike_force.?.lance_bv) * c.strike_force.?.lances;
        const local: i128 = @as(i128, c.local_force.lance_bv) * c.local_force.lances;
        const alone = conflict.aggressorWinChanceBp(c.strike_force.?, c.local_force, 0, 0);
        const with: types.Bp = switch (side) {
            .aggressor => @intCast(@divTrunc((strike + bv) * types.full_bp, strike + bv + local)),
            .defender => @intCast(@divTrunc(strike * types.full_bp, strike + local + bv)),
        };
        try std.testing.expectEqual(with, conflict.aggressorWinChanceBp(c.strike_force.?, c.local_force, if (side == .aggressor) bv else 0, if (side == .defender) bv else 0));
        try std.testing.expect(with != alone);
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedBetweenForTest(@min(alone, with), @max(alone, with)), .politics);
        try advanceOnForTest(&gs, c.expires_day.?);
        const outcome: conflict.Outcome = if (side == .aggressor) .aggressor_won else .defender_held;
        try std.testing.expectEqual(@as(?conflict.Outcome, outcome), gs.conflicts.get(id).?.outcome);
    }
}

test "resolution at the largest forces a save holds draws against their exact chance" {
    // Rules 25, 47: lance BV up to the i64 maximum is a valid save; the
    // chance is still the forces' ratio, here even.
    const max_bv = std.math.maxInt(i64);
    for ([_]bool{ true, false }) |low| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 73015 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, max_bv, max_bv);
        const c = gs.conflicts.get(id).?;
        try validate(&gs);
        const chance = conflict.aggressorWinChanceBp(c.strike_force.?, c.local_force, 0, 0);
        try std.testing.expectEqual(@divTrunc(types.full_bp, 2), chance);
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(chance, low), .politics);
        try advanceOnForTest(&gs, c.expires_day.?);
        const outcome: conflict.Outcome = if (low) .aggressor_won else .defender_held;
        try std.testing.expectEqual(@as(?conflict.Outcome, outcome), gs.conflicts.get(id).?.outcome);
    }
}

test "a conflict on a world with no state row creates one through the world-state owner" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73014 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    try std.testing.expect(gs.world_states.get("skye") == null);
    try advanceOnForTest(&gs, gs.conflicts.get(id).?.expires_day.?);
    const delta = world_state.conflictWorldDelta(gs.conflicts.get(id).?.outcome.?);
    const ws = gs.world_states.get("skye").?;
    try std.testing.expectEqual(delta.security, ws.security);
    try std.testing.expectEqual(delta.civilian_support, ws.civilian_support);
    try std.testing.expectEqualStrings(rowForTest("border_grab").name, ws.last_cause);
}

// ---- Resolution consequences (decisions N1-N5, N11) ----

/// Set `.politics` so the resolution of conflict `id`, with no company on
/// station, draws `outcome`. Tests only.
fn outcomeSeedForTest(gs: *GameState, id: types.ConflictId, outcome: conflict.Outcome) void {
    const c = gs.conflicts.get(id).?;
    const chance = conflict.aggressorWinChanceBp(c.strike_force.?, c.local_force, 0, 0);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(chance, outcome == .aggressor_won), .politics);
}

/// A founded campaign, its seat HQ on Skye, holding a `border_grab` on
/// Skye whose aggressor is a Free Worlds League governor and whose defender
/// is Skye's ruler: two rulers, so its resolution may depose and swear a
/// grudge. Tests only.
fn rulerWarForTest(gs: *GameState) !types.ConflictId {
    try createdForTest(gs);
    gs.hqs.getPtr(gs.seat()).?.planet_key = "skye";
    var attacker: ?types.PersonageId = null;
    var defender: ?types.PersonageId = null;
    for (gs.personages.values()) |*p| {
        if (attacker == null and p.role == .planetary_ruler and std.mem.eql(u8, p.faction_key, "FWL")) attacker = p.id;
        if (personage.rulesWorld(p, "skye")) defender = p.id;
    }
    const c = conflictForTest(gs, attacker.?, defender.?, "skye", gs.clock.day_index, 1_000, 1_000);
    try gs.conflicts.put(gs.allocator(), c.id, c);
    return c.id;
}

fn grudgesForTest(gs: *const GameState, from: types.PersonageId, to: types.PersonageId) usize {
    var n: usize = 0;
    for (gs.personage_relations.items) |rel| n += @intFromBool(rel.kind == .grudge and rel.from == from and rel.to == to);
    return n;
}

fn lastResolutionTextForTest(gs: *const GameState) []const u8 {
    const items = gs.news_items.values();
    const item = items[items.len - 1];
    std.debug.assert(item.kind == .resolution);
    return item.text;
}

test "an aggressor win of a deposing template deposes the world's ruler today and seats its successor, and the resolution's line and item carry the clause" {
    // Decisions N1, N3, N11.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95201 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    outcomeSeedForTest(&gs, id, .aggressor_won);
    const c = gs.conflicts.get(id).?;
    const ruler = c.defender.personage;
    const next = gs.next_personage_id;
    const relations = gs.personage_relations.items.len;
    try advanceOnForTest(&gs, c.expires_day.?);
    try std.testing.expectEqual(@as(?conflict.Outcome, .aggressor_won), gs.conflicts.get(id).?.outcome);
    const p = gs.personages.get(ruler).?;
    try std.testing.expectEqual(personage.Status.deposed, p.status);
    try std.testing.expectEqual(c.expires_day, p.deposed_day);
    const s = gs.personages.get(@enumFromInt(next)).?;
    try std.testing.expect(personage.rulesWorld(&s, "skye"));
    try std.testing.expectEqualStrings("LC", s.faction_key);
    try std.testing.expectEqual(personage.Provenance.procedural, s.provenance);
    try std.testing.expectEqual(next + 1, gs.next_personage_id);
    // Its liege, and nothing else: the aggressor is a leader, so no grudge.
    try std.testing.expectEqual(relations + 1, gs.personage_relations.items.len);
    const liege = gs.personage_relations.items[relations];
    try std.testing.expectEqual(s.id, liege.from);
    try std.testing.expectEqual(personage.RelationKind.liege, liege.kind);
    // The clause, exactly, in the line and the item (names plain, rule 41).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try std.fmt.allocPrint(a, "{s} takes Skye from {s}; {s} {s} ({s}) is deposed, and {s} {s} succeeds", .{
        faction.find("FWL").?.name, faction.find("LC").?.name, p.first_name, p.last_name, try personage.titleText(a, &p), s.first_name, s.last_name,
    });
    try std.testing.expectEqualStrings(want, lastResolutionTextForTest(&gs));
    try std.testing.expectEqualStrings(want, politicsSentenceForTest(&gs.event_log.items[gs.event_log.items.len - 1]));
    try validate(&gs);
    try personages.validate(&gs);
    try personage_relations.validate(&gs);
    try intrigue.validate(&gs);
    try news.validate(&gs);
}

test "a defender hold, a template that does not depose and a defender that is not the world's ruler depose no one" {
    const Case = enum { held, raid, not_ruler };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 95202 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, 1_000, 1_000);
        outcomeSeedForTest(&gs, id, if (case == .held) .defender_held else .aggressor_won);
        const k = gs.conflicts.getPtr(id).?;
        switch (case) {
            .held => {},
            .raid => k.template_key = "supply_raid",
            .not_ruler => k.defender.personage = for (gs.personages.values()) |*p| {
                if (p.role == .faction_leader and std.mem.eql(u8, p.faction_key, "LC")) break p.id;
            } else unreachable,
        }
        const next = gs.next_personage_id;
        try advanceOnForTest(&gs, k.expires_day.?);
        try std.testing.expectEqual(next, gs.next_personage_id);
        for (gs.personages.values()) |p| try std.testing.expectEqual(personage.Status.active, p.status);
        try std.testing.expect(std.mem.indexOf(u8, lastResolutionTextForTest(&gs), "deposed") == null);
    }
}

test "the losing ruler swears a grudge against the winning one with a drawn weight, either way, and an existing grudge is kept as it is" {
    // Decision N4.
    for ([_]conflict.Outcome{ .aggressor_won, .defender_held }) |outcome| {
        for ([_]bool{ false, true }) |existing| {
            errdefer std.debug.print("{s}, existing {}\n", .{ @tagName(outcome), existing });
            var gs = GameState.init(std.testing.allocator, .{ .seed = 95203 });
            defer gs.deinit();
            const id = try rulerWarForTest(&gs);
            outcomeSeedForTest(&gs, id, outcome);
            const c = gs.conflicts.get(id).?;
            const winner, const loser = if (outcome == .aggressor_won) .{ c.aggressor.?.personage, c.defender.personage } else .{ c.defender.personage, c.aggressor.?.personage };
            for (gs.personage_relations.items, 0..) |rel, i| if (rel.kind == .grudge and rel.from == loser and rel.to == winner) {
                _ = gs.personage_relations.orderedRemove(i);
                break;
            };
            if (existing) try gs.personage_relations.append(gs.allocator(), .{ .from = loser, .to = winner, .kind = .grudge, .weight = 77 });
            const loses_back = grudgesForTest(&gs, winner, loser);
            try advanceOnForTest(&gs, c.expires_day.?);
            try std.testing.expectEqual(@as(?conflict.Outcome, outcome), gs.conflicts.get(id).?.outcome);
            try std.testing.expectEqual(@as(usize, 1), grudgesForTest(&gs, loser, winner));
            try std.testing.expectEqual(loses_back, grudgesForTest(&gs, winner, loser));
            for (gs.personage_relations.items) |rel| if (rel.kind == .grudge and rel.from == loser and rel.to == winner) {
                if (existing) try std.testing.expectEqual(@as(u8, 77), rel.weight) else try std.testing.expect(personage.relationWeightValid(rel.weight));
            };
            try personage_relations.validate(&gs);
            try validate(&gs);
        }
    }
}

test "standing moves only by the player's own contracts: served gains its side and costs the other, failed costs its side, and an NPC contract or an offer moves nothing" {
    // Decisions N5, N11.
    const Case = enum { served, failed, npc, offer, capped };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 95204 });
        defer gs.deinit();
        const id = try skyeConflictForTest(&gs, 1_000, 1_000);
        outcomeSeedForTest(&gs, id, .defender_held);
        const c = gs.conflicts.get(id).?;
        const aggressor = c.aggressor.?.personage;
        const defender = c.defender.personage;
        var tag: ?types.ContractId = null;
        switch (case) {
            .served, .capped => tag = try heldPositionForTest(&gs, id, .aggressor, .active),
            .failed => {
                tag = try heldPositionForTest(&gs, id, .defender, .breached);
                // A failed contract of a later id leaves the earlier tag.
                _ = try heldPositionForTest(&gs, id, .defender, .failed);
            },
            .npc => _ = try merc_contracts.onStationForTest(&gs, gs.merc_companies.keys()[0], id, .defender),
            .offer => {
                var offer = gs.contract_offers.items[0];
                offer.conflict_id = id;
                offer.side = .defender;
                try gs.contract_offers.append(gs.allocator(), offer);
            },
        }
        if (case == .capped) try gs.personage_standing.put(gs.allocator(), aggressor, 95);
        outcomeSeedForTest(&gs, id, .defender_held);
        const lines_before = gs.event_log.items.len;
        try advanceOnForTest(&gs, c.expires_day.?);
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        defer lines.deinit(std.testing.allocator);
        for (gs.event_log.items[lines_before..]) |e| if (std.mem.indexOf(u8, e.text, "[standing] ") != null) {
            try std.testing.expectEqual(tag, e.contract);
            try lines.append(std.testing.allocator, e.text);
        };
        const ap = gs.personages.get(aggressor).?;
        const dp = gs.personages.get(defender).?;
        var buf: [128]u8 = undefined;
        switch (case) {
            .served, .capped => {
                const to: i32 = if (case == .capped) 100 else 10;
                try std.testing.expectEqual(to, personages.standingWith(&gs, aggressor));
                try std.testing.expectEqual(@as(i32, -10), personages.standingWith(&gs, defender));
                try std.testing.expectEqual(@as(usize, 2), lines.items.len);
                try std.testing.expect(std.mem.endsWith(u8, lines.items[0], try std.fmt.bufPrint(&buf, "[standing] {s} {s} +10 → {d}", .{ ap.first_name, ap.last_name, to })));
                try std.testing.expect(std.mem.endsWith(u8, lines.items[1], try std.fmt.bufPrint(&buf, "[standing] {s} {s} −10 → -10", .{ dp.first_name, dp.last_name })));
            },
            .failed => {
                try std.testing.expectEqual(@as(i32, 0), personages.standingWith(&gs, aggressor));
                try std.testing.expectEqual(@as(i32, -10), personages.standingWith(&gs, defender));
                try std.testing.expectEqual(@as(usize, 1), lines.items.len);
                try std.testing.expect(std.mem.endsWith(u8, lines.items[0], try std.fmt.bufPrint(&buf, "[standing] {s} {s} −10 → -10", .{ dp.first_name, dp.last_name })));
            },
            .npc, .offer => {
                try std.testing.expectEqual(@as(usize, 0), gs.personage_standing.count());
                try std.testing.expectEqual(@as(usize, 0), lines.items.len);
            },
        }
        try personages.validate(&gs);
    }
}

test "a threat's resolution counts its parent need's player garrison on the defender side" {
    // Decisions N5, Q8.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95205 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    while (gs.clock.day_index < child.expires_day.?) {
        try @import("tick.zig").clearHolds(&gs);
        _ = try commands.execute(&gs, .advance_day);
    }
    try std.testing.expect(gs.conflicts.get(t.child).?.outcome != null);
    try std.testing.expectEqual(@as(i32, 10), personages.standingWith(&gs, child.defender.personage));
    try std.testing.expectEqual(@as(i32, -10), personages.standingWith(&gs, child.aggressor.?.personage));
    var tagged: usize = 0;
    for (gs.event_log.items) |e| tagged += @intFromBool(std.mem.indexOf(u8, e.text, "[standing] ") != null and e.contract == t.contract);
    try std.testing.expectEqual(@as(usize, 2), tagged);
}

test "a resolution no presence hears still deposes, seats the successor, swears the grudge and moves standing, with no politics line or item" {
    // Decision G1; rule 71.
    var heard = GameState.init(std.testing.allocator, .{ .seed = 95206 });
    defer heard.deinit();
    var unheard = GameState.init(std.testing.allocator, .{ .seed = 95206 });
    defer unheard.deinit();
    var id: types.ConflictId = undefined;
    for ([_]*GameState{ &heard, &unheard }) |g| {
        id = try rulerWarForTest(g);
        // A served contract whose company is home again is no presence.
        _ = try heldPositionForTest(g, id, .defender, .completed);
        outcomeSeedForTest(g, id, .aggressor_won);
    }
    unheard.hqs.getPtr(unheard.seat()).?.planet_key = "tharkad";
    try std.testing.expectEqual(@as(?news.Reach, null), try news.newsReach(&unheard, "skye"));
    const day = heard.conflicts.get(id).?.expires_day.?;
    for ([_]*GameState{ &heard, &unheard }) |g| try advanceOnForTest(g, day);
    for ([_]*GameState{ &heard, &unheard }) |g| {
        try std.testing.expect(anyDeposedForTest(g));
        try std.testing.expect(personages.standingWith(g, g.conflicts.get(id).?.defender.personage) != 0);
    }
    var h = std.hash.Wyhash.init(0);
    var u = std.hash.Wyhash.init(0);
    for ([_]*std.hash.Wyhash{ &h, &u }, [_]*GameState{ &heard, &unheard }) |w, g| {
        digest.update(w, g.personages);
        digest.update(w, g.personage_relations);
        digest.update(w, g.personage_standing);
        digest.update(w, g.next_personage_id);
    }
    try std.testing.expectEqual(h.final(), u.final());
    try std.testing.expectEqualSlices(u8, &heard.rng.encode(.politics), &unheard.rng.encode(.politics));
    try std.testing.expect(std.mem.indexOf(u8, lastResolutionTextForTest(&heard), " is deposed, and ") != null);
    try std.testing.expectEqual(@as(usize, 0), unheard.news_items.count());
    try std.testing.expectEqual(@as(usize, 0), politicsLinesForTest(&unheard));
}

fn anyDeposedForTest(gs: *const GameState) bool {
    for (gs.personages.values()) |p| if (p.status == .deposed) return true;
    return false;
}

test "after a deposition the schemes and threats target the successor, the deposed ruler instigates nothing, and its standing need's successor need is the successor's" {
    // Decision N13.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95207 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    outcomeSeedForTest(&gs, id, .aggressor_won);
    const ruler = gs.conflicts.get(id).?.defender.personage;
    try advanceOnForTest(&gs, gs.conflicts.get(id).?.expires_day.?);
    const ctx = try contextForTest(&gs);
    const skye = worldIndex("skye").?;
    const successor = ctx.people[ctx.ruler[skye].?].id;
    try std.testing.expect(successor != ruler);
    // The deposed ruler may hold every motive: it still instigates nothing.
    var all = personage.Motives.initEmpty();
    all.insert(.revenge);
    all.insert(.expansion);
    all.insert(.profit);
    gs.personages.getPtr(ruler).?.motives = all;
    const deposed_at = gs.personages.getIndex(ruler).?;
    const pool = try candidates(std.testing.allocator, &ctx, .schemes);
    defer std.testing.allocator.free(pool);
    var on_skye: usize = 0;
    for (pool) |cand| {
        try std.testing.expect(cand.instigator != deposed_at and cand.target != deposed_at);
        if (cand.world == skye) {
            on_skye += 1;
            try std.testing.expectEqual(successor, ctx.people[cand.target].id);
        }
    }
    try std.testing.expect(on_skye > 0);
    // Its standing need stands down at its lifetime and the successor's
    // opens in its place.
    const need = for (gs.conflicts.values()) |c| {
        if (c.family == .standing and c.outcome == null and std.mem.eql(u8, c.planet_key, "skye")) break c;
    } else return error.TestNoNeed;
    try std.testing.expectEqual(ruler, need.instigator);
    gs.clock.day_index = need.opened_day + tuning.politics.standing_lifetime_days;
    var change = try maintainStanding(&gs);
    defer change.deinit(&gs);
    try std.testing.expectEqual(conflict.Outcome.stood_down, gs.conflicts.get(need.id).?.outcome.?);
    const replaced = for (gs.conflicts.values()) |c| {
        if (c.family == .standing and c.outcome == null and std.mem.eql(u8, c.planet_key, "skye")) break c;
    } else return error.TestNoNeed;
    try std.testing.expectEqual(successor, replaced.instigator);
    try std.testing.expectEqual(successor, replaced.defender.personage);
}

test "a resolution day that deposes, seats a successor, swears a grudge, moves standing and makes news changes nothing when any allocation fails, on a 15th and on a 1st, and the retry is the unfailed day" {
    // Rules 12, 17, 69; decisions N1, N3, N4, N5.
    for ([_]u8{ 15, 1 }) |day_of_month| {
        errdefer std.debug.print("day {d}\n", .{day_of_month});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 95208 });
        defer gs.deinit();
        const id = try rulerWarForTest(&gs);
        _ = try heldPositionForTest(&gs, id, .aggressor, .active);
        outcomeSeedForTest(&gs, id, .aggressor_won);
        gs.clock.day_index = gs.conflicts.get(id).?.expires_day.?;
        gs.clock.date = .{ .year = 3025, .month = 6, .day = day_of_month };
        const retried = try advanceWorldRetryHashForTest(&gs);
        try advanceWorld(&gs);
        try std.testing.expect(anyDeposedForTest(&gs));
        try std.testing.expect(gs.personage_standing.count() > 0);
        try std.testing.expectEqual(digest.stateHash(&gs), retried);
    }
}

/// What a fixed-seed run of the political world did to its personages: the
/// intrigues by effect, the depositions by source, the successors seated,
/// the grudges resolutions added and the full names the pools have left.
const PersonageReportForTest = struct {
    grudges_sworn: usize = 0,
    pacts: usize = 0,
    alliances_broken: usize = 0,
    governors_removed: usize = 0,
    deposed_by_war: usize = 0,
    deposed_by_intrigue: usize = 0,
    successors: usize = 0,
    resolution_grudges: usize = 0,
    names_left: usize = 0,
};

test "a fixed-seed 24-month world deposes by war and by intrigue, seats a successor for each, swears grudges at resolution and draws intrigues of every effect" {
    // Rule 67: pinned outcomes of one seed, which also report the balance of
    // decisions N1-N9 for the playtest gate.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95209 });
    defer gs.deinit();
    try createdForTest(&gs);
    const seated = gs.personages.count();
    var grudges_before: usize = 0;
    for (gs.personage_relations.items) |rel| grudges_before += @intFromBool(rel.kind == .grudge);
    for (0..24) |_| {
        gs.clock.advance();
        try advanceWorld(&gs);
        while (gs.clock.date.day != 1) {
            gs.clock.advance();
            try advanceWorld(&gs);
        }
    }
    const want: PersonageReportForTest = .{
        .grudges_sworn = 10,
        .pacts = 30,
        .alliances_broken = 4,
        .governors_removed = 4,
        .deposed_by_war = 12,
        .deposed_by_intrigue = 4,
        .successors = 16,
        .resolution_grudges = 31,
        .names_left = 975,
    };
    var got: PersonageReportForTest = .{};
    for (gs.intrigues.values()) |rec| switch (political_event.findIntrigue(rec.template_key).?.effect) {
        .swear_grudge => got.grudges_sworn += 1,
        .form_alliance => got.pacts += 1,
        .break_alliance => got.alliances_broken += 1,
        .depose_vassal => got.governors_removed += 1,
    };
    for (gs.personages.values()) |p| if (p.deposed_day) |day| {
        const by_war = for (gs.conflicts.values()) |c| {
            if (c.outcome == .aggressor_won and c.defender.personage == p.id and c.expires_day == day) break true;
        } else false;
        if (by_war) got.deposed_by_war += 1 else got.deposed_by_intrigue += 1;
    };
    got.successors = gs.personages.count() - seated;
    var grudges_after: usize = 0;
    for (gs.personage_relations.items) |rel| grudges_after += @intFromBool(rel.kind == .grudge);
    got.resolution_grudges = grudges_after - grudges_before - got.grudges_sworn;
    var held = std.DynamicBitSetUnmanaged{};
    defer held.deinit(std.testing.allocator);
    try held.resize(std.testing.allocator, @import("../gen/personage_gen.zig").name_space, false);
    for (gs.personages.values()) |p| if (@import("../gen/personage_gen.zig").nameIndex(p.first_name, p.last_name)) |index| held.set(index);
    got.names_left = held.bit_length - held.count();
    errdefer std.debug.print("personage report: {any}\n", .{got});
    try std.testing.expectEqual(want, got);
    try std.testing.expectEqual(got.deposed_by_war + got.deposed_by_intrigue, got.successors);
    try std.testing.expectEqual(got.governors_removed, got.deposed_by_intrigue);
    try validate(&gs);
    try personages.validate(&gs);
    try personage_relations.validate(&gs);
    try intrigue.validate(&gs);
    try news.validate(&gs);
}

/// Run `advanceWorld` on copies of `gs` whose arena and scratch fail at
/// allocation 0, 1, 2, … until one succeeds; every failed run leaves its
/// copy's digest equal to `gs`'s (rules 12, 69).
fn expectAdvanceWorldAtomicForTest(gs: *const GameState) !usize {
    const before = digest.stateHash(gs);
    var failures: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var copy = try campaign_backup.take(gs);
        defer campaign_backup.discard(&copy);
        var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
        const backing = copy.arena.child_allocator;
        copy.arena.child_allocator = failing.allocator();
        defer copy.arena.child_allocator = backing;
        if (advanceWorld(&copy)) |_| {
            return failures;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&copy));
            failures += 1;
        }
    }
}

test "a month start that opens conflicts, and a day that resolves one as news, change nothing when any allocation fails" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73015 });
    defer gs.deinit();
    try createdForTest(&gs);
    toMonthStartForTest(&gs);
    try std.testing.expect(try expectAdvanceWorldAtomicForTest(&gs) > 0);
    try advanceWorld(&gs);
    try std.testing.expect(gs.conflicts.count() > 0);
    // The first resolution day, reached without its earlier transitions,
    // and a 1st of the month so the standing needs and the schemes run
    // after it. The seat HQ stands on its world, so the resolution is news
    // that a later failure must take back too.
    const c = for (gs.conflicts.values()) |v| {
        if (v.family == .offensive) break v;
    } else unreachable;
    gs.hqs.getPtr(gs.seat()).?.planet_key = c.planet_key;
    gs.clock.day_index = c.expires_day.?;
    gs.clock.date = .{ .year = 3025, .month = 6, .day = 1 };
    try std.testing.expect(try expectAdvanceWorldAtomicForTest(&gs) > 0);
    try std.testing.expectEqual(@as(usize, 0), gs.news_items.count());
    try advanceWorld(&gs);
    try std.testing.expect(gs.conflicts.get(c.id).?.outcome != null);
    try std.testing.expectEqual(@as(usize, 1), gs.news_items.count());
    try std.testing.expectEqual(news_dom.NewsKind.resolution, gs.news_items.values()[0].kind);
    try std.testing.expectEqual(@as(u32, 2), gs.next_news_id);
}

test "a month start past the standing lifetime stands needs down and replaces them, changing nothing when any allocation fails" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73017 });
    defer gs.deinit();
    try createdForTest(&gs);
    const held = for (gs.conflicts.values()) |v| {
        if (v.family == .standing) break v;
    } else unreachable;
    // A running contract backs one need; it stands on.
    try gs.contracts.put(gs.allocator(), @enumFromInt(gs.next_contract_id), .{
        .id = @enumFromInt(gs.next_contract_id),
        .kind = .garrison_duty,
        .employer_key = held.defender.faction_key,
        .enemy_key = "PER",
        .planet_key = held.planet_key,
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .active,
        .conflict_id = held.id,
    });
    gs.next_contract_id += 1;
    const standing_before = gs.conflicts.count();
    gs.clock.day_index = held.opened_day + tuning.politics.standing_lifetime_days;
    gs.clock.date = .{ .year = 3025, .month = 7, .day = 1 };
    try std.testing.expect(!standDownDue(&gs, &held, gs.clock.day_index));
    const free = gs.conflicts.values()[@intFromBool(gs.conflicts.values()[0].id == held.id)];
    try std.testing.expect(standDownDue(&gs, &free, gs.clock.day_index));
    try std.testing.expect(!standDownDue(&gs, &free, gs.clock.day_index - 1));
    try std.testing.expect(try expectAdvanceWorldAtomicForTest(&gs) > 0);
    const first_new = gs.next_conflict_id;
    try advanceWorld(&gs);
    var stood_down: usize = 0;
    var replaced: usize = 0;
    for (gs.conflicts.values()) |*c| {
        if (c.family != .standing) continue;
        if (c.id == held.id) {
            try std.testing.expectEqual(@as(?conflict.Outcome, null), c.outcome);
        } else if (@intFromEnum(c.id) < first_new) {
            try std.testing.expectEqual(@as(?conflict.Outcome, .stood_down), c.outcome);
            stood_down += 1;
        } else {
            try std.testing.expectEqual(@as(?conflict.Outcome, null), c.outcome);
            try std.testing.expectEqual(gs.clock.day_index, c.opened_day);
            replaced += 1;
        }
    }
    // Every need but the held one stood down, and each world got a new one.
    try std.testing.expectEqual(standing_before - 1, stood_down);
    try std.testing.expectEqual(stood_down, replaced);
    try validate(&gs);
}

test "a standing need does not stand down while another outfit's running contract holds its position" {
    // ARCHITECTURE.md §5 "Ownership": the stand-down rule sees every
    // outfit's contracts (docs/p5d-conflict-world-design.md §E, F1).
    const rivals = @import("rivals.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73018 });
    defer gs.deinit();
    try createdForTest(&gs);
    const held = for (gs.conflicts.values()) |v| {
        if (v.family == .standing) break v;
    } else unreachable;
    const company = gs.merc_companies.keys()[0];
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = held.defender.faction_key,
        .enemy_key = "PER",
        .planet_key = held.planet_key,
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .transit,
        .assigned_company = rivals.mercCompanyForce(&gs, company).?,
        .conflict_id = held.id,
    });
    try std.testing.expect(!gs.contractOwnedByPlayer(gs.contracts.getPtr(cid).?));
    const day = held.opened_day + tuning.politics.standing_lifetime_days;
    try std.testing.expect(!standDownDue(&gs, &held, day));
    gs.contracts.getPtr(cid).?.status = .active;
    try std.testing.expect(!standDownDue(&gs, &held, day));
    // Once the contract no longer holds the position, the need stands down.
    gs.contracts.getPtr(cid).?.status = .completed;
    try std.testing.expect(standDownDue(&gs, &held, day));
}

test "every hiring world with a ruler holds one standing need from the campaign's first day, instigated by its ruler" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73018 });
    defer gs.deinit();
    try createdForTest(&gs);
    var expected: usize = 0;
    for (planet.catalog) |*w| {
        if (!faction.get(w.faction).hires or !personage.worldHasRuler(w)) continue;
        expected += 1;
        var found: usize = 0;
        for (gs.conflicts.values()) |*c| if (std.mem.eql(u8, c.planet_key, w.key)) {
            try std.testing.expectEqual(conflict.Family.standing, c.family);
            try std.testing.expectEqualStrings(w.faction, c.defender.faction_key);
            try std.testing.expectEqual(c.instigator, c.defender.personage);
            try std.testing.expectEqual(personage.Role.planetary_ruler, gs.personages.get(c.instigator).?.role);
            try std.testing.expectEqual(political_event.Family.standing, political_event.find(c.template_key).?.family);
            try std.testing.expect(instigatorEligible(&gs.personages.get(c.instigator).?, political_event.find(c.template_key).?));
            try std.testing.expectEqual(conflict.Status.standing, conflict.status(c, gs.clock.day_index));
            found += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), found);
    }
    try std.testing.expectEqual(expected, gs.conflicts.count());
    // A world whose faction posts nothing holds none.
    for (gs.conflicts.values()) |*c| try std.testing.expect(faction.get(planet.find(c.planet_key).?.faction).hires);
    // The cause names the ruler and the world.
    const c = gs.conflicts.values()[0];
    const text = try causeText(std.testing.allocator, &gs, &c);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, gs.personages.get(c.instigator).?.last_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, planet.find(c.planet_key).?.name) != null);
    try validate(&gs);
}

test "a hire's cause is its conflict's for a recruitment, the defender's hold for a defence and the hiring side's lost ground for an escalation, in plain text, and a broken reference or a station day no hire has is CorruptSave" {
    // Decisions H4, H5; rule 28 (one personage formatter).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73024 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    const k = gs.conflicts.getPtr(id).?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ruler = gs.personages.get(k.defender.personage).?;
    const steward = try std.fmt.allocPrint(a, "{s} {s} (Steward of Skye)", .{ ruler.first_name, ruler.last_name });
    const marik = "Janos Marik (Captain-General of the Free Worlds League)";
    const fwl = faction.find("FWL").?.name;
    const lc = faction.find("LC").?.name;
    var c: contract_mod.Contract = .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "FWL",
        .enemy_key = "LC",
        .planet_key = "skye",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .conflict_id = id,
        .side = .aggressor,
        .on_station_by = k.strike_day,
    };
    try std.testing.expectEqualStrings(try causeText(a, &gs, k), try hireCauseText(a, &gs, &c));
    c.side = .defender;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} hires to hold Skye against {s}", .{ steward, fwl }), try hireCauseText(a, &gs, &c));
    c.on_station_by = k.expires_day;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}, losing ground on Skye, hires against {s}", .{ steward, fwl }), try hireCauseText(a, &gs, &c));
    c.side = .aggressor;
    const escalation = try hireCauseText(a, &gs, &c);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}, losing ground on Skye, hires against {s}", .{ marik, lc }), escalation);
    try std.testing.expect(table.markupSafe(escalation));
    try std.testing.expectError(error.OutOfMemory, hireCauseText(std.testing.failing_allocator, &gs, &c));
    // A station day no hire has, no backer, and a personage the campaign
    // does not hold.
    c.on_station_by = k.strike_day.? + 1;
    try std.testing.expectError(error.CorruptSave, hireCauseText(a, &gs, &c));
    c.on_station_by = k.expires_day;
    c.conflict_id = .none;
    try std.testing.expectError(error.CorruptSave, hireCauseText(a, &gs, &c));
    c.conflict_id = id;
    k.aggressor.?.personage = @enumFromInt(std.math.maxInt(u32) - 1);
    try std.testing.expectError(error.CorruptSave, hireCauseText(a, &gs, &c));
}

test "the loader admits an escalation station day on another outfit's contract whose company left on or after the strike, and refuses it on the player's contract, on an offer and on one that left before the strike, and any other station day" {
    // Rule 47; decision H3 (from schema v92).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73025 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    const k = gs.conflicts.get(id).?;
    // A day the fighting runs.
    gs.clock.day_index = k.strike_day.? + 5;
    try validate(&gs);
    const root = @import("rivals.zig").mercCompanyForce(&gs, gs.merc_companies.keys()[0]).?;
    const player = try gs.createForce("Player Co", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    var hire: contract_mod.Contract = .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = k.aggressor.?.faction_key,
        .enemy_key = k.defender.faction_key,
        .planet_key = k.planet_key,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .transit,
        .assigned_company = root,
        .transit_days = 10,
        .arrive_day = k.strike_day.? + 10,
        .conflict_id = id,
        .side = .aggressor,
        .on_station_by = k.expires_day,
        .close_day = k.expires_day.? - 15,
    };
    // A hire faces its side's opposition (`positionOpposition`).
    hire.setOpposition(k.defender.faction_key, k.local_force);
    try gs.contracts.put(gs.allocator(), cid, hire);
    try std.testing.expect(!gs.contractOwnedByPlayer(gs.contracts.getPtr(cid).?));
    try validate(&gs);
    const Case = enum { left_before_strike, other_day, player_contract, offer };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        const c = gs.contracts.getPtr(cid).?;
        c.* = hire;
        switch (case) {
            .left_before_strike => c.arrive_day = k.strike_day.? - 1 + c.transit_days,
            .other_day => c.on_station_by = k.expires_day.? - 1,
            .player_contract => c.assigned_company = player,
            .offer => {
                var offer = hire;
                offer.status = .offer;
                offer.assigned_company = .none;
                try gs.contract_offers.append(gs.allocator(), offer);
                _ = gs.contracts.orderedRemove(cid);
            },
        }
        try std.testing.expectError(error.CorruptSave, validate(&gs));
        if (case == .offer) {
            _ = gs.contract_offers.pop();
            try gs.contracts.put(gs.allocator(), cid, hire);
        }
    }
    gs.contracts.getPtr(cid).?.* = hire;
    try validate(&gs);
}

// ---- Threats to standing needs ----

/// The candidates `threatEmerges` would draw among for the world of standing
/// need `need` today, into `alloc`. Tests only.
fn threatPoolForTest(alloc: std.mem.Allocator, gs: *const GameState, need: *const Conflict) ![]Candidate {
    const ctx = try Context.build(alloc, gs);
    defer ctx.deinit(alloc);
    return candidates(alloc, &ctx, .{ .threat = worldIndex(need.planet_key).? });
}

/// A garrison under threat (docs/p5d-conflict-world-design.md §E): the
/// standing need, its threat, the player's contract holding the need's
/// position on station and that contract's company.
pub const ThreatenedForTest = struct {
    need: types.ConflictId,
    child: types.ConflictId,
    contract: types.ContractId,
    company: types.ForceId,
    /// The beat schedule `threatEmerges` drew for the threat, before the
    /// helper cleared it.
    drawn_next_beat_day: ?u32,
};

/// Whether a threat may choose conflict `id` today: a standing need whose
/// world has a threat candidate (`candidates` restricted to it). False for
/// an offensive conflict. Tests only.
pub fn threatenableForTest(gs: *const GameState, id: types.ConflictId) !bool {
    std.debug.assert(@import("builtin").is_test);
    const need = gs.conflicts.getPtr(id) orelse return false;
    if (need.family != .standing) return false;
    const pool = try threatPoolForTest(std.testing.allocator, gs, need);
    defer std.testing.allocator.free(pool);
    return pool.len > 0;
}

/// A founded campaign (an LC commander, starter company Alpha at the seat)
/// whose company took, by the accept command, a garrison position the seat's
/// board posts for the first unresolved standing need in id order whose
/// world has a threat candidate (`threatenableForTest`), priced by
/// `contract_market.positionTerms` on a generator of its own, arrived on it
/// today (`contract_control.arrive`), and whose `.politics` stream is set so
/// that `threatEmerges` draws a threat against it today. The threat has no
/// beat schedule (as a conflict schema v93 held), so a test may step
/// straight to any of its days. Returns the garrison under threat. Tests
/// only.
pub fn threatenedGarrisonForTest(gs: *GameState) !ThreatenedForTest {
    std.debug.assert(@import("builtin").is_test);
    const contract_market = @import("contract_market.zig");
    const contract_control = @import("contract_control.zig");
    try createdForTest(gs);
    const company = try @import("starter_company.zig").generateInto(gs, "Alpha");
    const need = for (gs.conflicts.values()) |*n| {
        if (n.outcome == null and try threatenableForTest(gs, n.id)) break n.*;
    } else return error.TestNoThreatenedWorld;
    const world = planet.find(need.planet_key).?;
    const seat_world = planet.find(gs.seatPlanetKey().?).?;
    var terms_rng = rng_mod.Rng.init(gs.rng.seed);
    const offer = contract_market.positionTerms(&terms_rng, .market, .{
        .kind = (try contract_market.sideKinds(&need, .defender))[0],
        .employer_key = need.defender.faction_key,
        .enemy_key = personage.catch_all_faction_key,
        .world = world,
        .beachhead = false,
        .dist_ly = planet.distanceLy(seat_world, world),
        .hq = gs.seat(),
        .base = 1_000_000,
        .rating_pay_bp = types.full_bp,
        .employer_cooling = false,
        .employer_standing = 0,
        .opposition = null,
        .conflict_id = need.id,
        .side = .defender,
        .on_station_by = null,
        .close_day = null,
        .id = @enumFromInt(gs.next_contract_id),
    }).?;
    gs.next_contract_id += 1;
    try gs.contract_offers.append(gs.allocator(), offer);
    _ = try commands.execute(gs, .{ .accept_contract = .{ .offer = offer.id, .company = company } });
    contract_control.arrive(gs, gs.contracts.getPtr(offer.id).?);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(tuning.politics.quiet_threat_chance_bp, true), .politics);
    const threats = try threatEmerges(gs);
    if (threats.len != 1) return error.TestNoThreat;
    const child = gs.conflicts.getPtr(threats.ids[0]).?;
    const drawn = child.next_beat_day;
    child.next_beat_day = null;
    return .{ .need = need.id, .child = threats.ids[0], .contract = offer.id, .company = company, .drawn_next_beat_day = drawn };
}

/// A standing need's position held on station by a new player company: a
/// garrison contract on `need`'s world, active since today. Returns its id.
/// Tests only.
fn garrisonOnForTest(gs: *GameState, need: types.ConflictId) !types.ContractId {
    const k = gs.conflicts.get(need).?;
    const company = try gs.createForce("Garrison Co", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = k.defender.faction_key,
        .enemy_key = personage.catch_all_faction_key,
        .planet_key = k.planet_key,
        .terms = .{ .length_months = 18, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = company,
        .start_day = gs.clock.day_index,
        .conflict_id = need,
    });
    return cid;
}

/// The first unresolved standing need whose threat candidates today are all
/// of template `key`, none other. Tests only.
fn needThreatenedOnlyByForTest(gs: *const GameState, key: []const u8) !?types.ConflictId {
    for (gs.conflicts.values()) |*need| {
        if (need.family != .standing or need.outcome != null) continue;
        const pool = try threatPoolForTest(std.testing.allocator, gs, need);
        defer std.testing.allocator.free(pool);
        if (pool.len == 0) continue;
        const only = for (pool) |c| {
            if (!std.mem.eql(u8, political_event.table.events[c.template].key, key)) break false;
        } else true;
        if (only) return need.id;
    }
    return null;
}

test "a standing need held on station draws a threat on the 1st below the chance, planned as a scheme against its world, and none at or above it" {
    // docs/p5d-conflict-world-design.md §E; decisions Q1–Q4.
    for ([_]bool{ true, false }) |hit| {
        errdefer std.debug.print("hit {}\n", .{hit});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 93001 });
        defer gs.deinit();
        try createdForTest(&gs);
        const need = for (gs.conflicts.values()) |*n| {
            if (n.family != .standing) continue;
            const pool = try threatPoolForTest(std.testing.allocator, &gs, n);
            defer std.testing.allocator.free(pool);
            if (pool.len > 0) break n.id;
        } else return error.TestNoThreatenedWorld;
        _ = try garrisonOnForTest(&gs, need);
        const chance = tuning.politics.quiet_threat_chance_bp;
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(chance, hit), .politics);
        const first_id = gs.next_conflict_id;
        const before = gs.conflicts.count();
        const threats = try threatEmerges(&gs);
        if (!hit) {
            // One chance draw, spent, and nothing opened.
            var spent = rng_mod.Rng.fresh(politicsSeedForTest(chance, hit), .politics);
            _ = spent.random().uintLessThan(u32, @intCast(types.full_bp));
            try std.testing.expectEqual(@as(usize, 0), threats.len);
            try std.testing.expectEqual(before, gs.conflicts.count());
            try std.testing.expectEqual(first_id, gs.next_conflict_id);
            try std.testing.expectEqual(spent.s, gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)].s);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), threats.len);
        try std.testing.expectEqual(@as(u32, first_id), @intFromEnum(threats.ids[0]));
        try std.testing.expectEqual(first_id + 1, gs.next_conflict_id);
        const parent = gs.conflicts.get(need).?;
        const child = gs.conflicts.get(threats.ids[0]).?;
        try std.testing.expectEqual(need, child.parent_conflict);
        try std.testing.expectEqual(conflict.Family.offensive, child.family);
        try std.testing.expectEqualStrings(parent.planet_key, child.planet_key);
        try std.testing.expectEqualStrings(parent.defender.faction_key, child.defender.faction_key);
        try std.testing.expect(political_event.quietThreat(political_event.find(child.template_key).?));
        try std.testing.expectEqual(gs.clock.day_index, child.opened_day);
        try std.testing.expectEqual(conflict.Status.preparing, conflict.status(&child, gs.clock.day_index));
        try std.testing.expectEqual(child.id, threatOf(&gs, need).?.id);
        try std.testing.expectEqual(need, warOf(&gs, child.id));
        try std.testing.expectEqual(need, warOf(&gs, need));
        try validate(&gs);
    }
}

/// Give personage `p` motive `m` in place of one it holds, keeping its count
/// of motives. Tests only.
fn swapMotiveInForTest(p: *personage.Personage, m: personage.Motive) void {
    if (p.motives.contains(m)) return;
    var it = p.motives.iterator();
    p.motives.remove(it.next().?);
    p.motives.insert(m);
}

/// Take motive `m` from personage `p`, giving it one it lacks instead.
/// Tests only.
fn swapMotiveOutForTest(p: *personage.Personage, m: personage.Motive) void {
    if (!p.motives.contains(m)) return;
    p.motives.remove(m);
    for (std.enums.values(personage.Motive)) |other| if (other != m and !p.motives.contains(other)) {
        p.motives.insert(other);
        return;
    };
}

/// Arrange a founded campaign so every threat candidate is of template
/// `key`'s kind: for `pirate_predation` no personage holds a grudge and
/// every pirate ruler has the profit motive; for `grudge_strike` no pirate
/// ruler has it, and the first non-pirate ruler `instigatorEligible` for the
/// template and able to stage against the first other hiring world's
/// standing need holds a grudge against that need's ruler. Tests only.
fn onlyThreatKindForTest(gs: *GameState, key: []const u8) !void {
    const pirate_kind = std.mem.eql(u8, key, "pirate_predation");
    for (gs.personages.values()) |*p| {
        if (p.role != .planetary_ruler or !std.mem.eql(u8, p.faction_key, personage.catch_all_faction_key)) continue;
        if (pirate_kind) swapMotiveInForTest(p, .profit) else swapMotiveOutForTest(p, .profit);
    }
    if (pirate_kind) {
        var i: usize = 0;
        while (i < gs.personage_relations.items.len) {
            if (gs.personage_relations.items[i].kind == .grudge) _ = gs.personage_relations.orderedRemove(i) else i += 1;
        }
        return;
    }
    const row = rowForTest(key);
    for (gs.personages.values()) |*p| {
        if (!instigatorEligible(p, row)) continue;
        for (gs.conflicts.values()) |*need| {
            if (need.family != .standing or std.mem.eql(u8, need.planet_key, p.seat_planet_key)) continue;
            if (stagingWorld(p.faction_key, planet.find(need.planet_key).?) == null) continue;
            try gs.personage_relations.append(gs.allocator(), .{ .from = p.id, .to = need.defender.personage, .kind = .grudge, .weight = 50 });
            return;
        }
    }
    return error.TestNoGrudgeInstigator;
}

test "each threat kind, a pirate's and a grudge's, opens against a need whose only candidates are of that kind" {
    // Decision Q3: `pirate_predation` and `grudge_strike` in the stock table.
    for ([_][]const u8{ "pirate_predation", "grudge_strike" }) |key| {
        errdefer std.debug.print("template {s}\n", .{key});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 93002 });
        defer gs.deinit();
        try createdForTest(&gs);
        try onlyThreatKindForTest(&gs, key);
        const need = (try needThreatenedOnlyByForTest(&gs, key)) orelse return error.TestNoNeedForKind;
        _ = try garrisonOnForTest(&gs, need);
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(tuning.politics.quiet_threat_chance_bp, true), .politics);
        const threats = try threatEmerges(&gs);
        try std.testing.expectEqual(@as(usize, 1), threats.len);
        const child = gs.conflicts.get(threats.ids[0]).?;
        try std.testing.expectEqualStrings(key, child.template_key);
        try std.testing.expectEqual(need, child.parent_conflict);
        try validate(&gs);
    }
}

test "no threat is drawn on a day other than the 1st, for a need held only in transit or accepted, on a world already at war, at the cap, or with no candidate, each leaving .politics and the conflicts unchanged" {
    // Decisions Q1, Q4.
    const Case = enum { not_the_first, in_transit, accepted, contested, at_cap, no_candidate };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 93003 });
        defer gs.deinit();
        try createdForTest(&gs);
        var need: ?types.ConflictId = null;
        for (gs.conflicts.values()) |*n| {
            if (n.family != .standing) continue;
            const pool = try threatPoolForTest(std.testing.allocator, &gs, n);
            defer std.testing.allocator.free(pool);
            if ((pool.len == 0) == (case == .no_candidate)) {
                need = n.id;
                break;
            }
        }
        const held = try garrisonOnForTest(&gs, need orelse return error.TestNoNeed);
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(tuning.politics.quiet_threat_chance_bp, true), .politics);
        switch (case) {
            .not_the_first, .no_candidate => {},
            .in_transit => gs.contracts.getPtr(held).?.status = .transit,
            .accepted => gs.contracts.getPtr(held).?.status = .accepted,
            .contested => {
                const world = gs.conflicts.get(need.?).?.planet_key;
                _ = try openConflictForTest(&gs, world, "border_grab");
            },
            .at_cap => while (offensiveOpenForTest(&gs) < tuning.politics.max_open_conflicts) {
                if ((try runSchemes(&gs)).len == 0) return error.TestCapNotReached;
            },
        }
        const politics_before = gs.rng.encode(.politics);
        var hc = std.hash.Wyhash.init(0);
        digest.update(&hc, gs.conflicts);
        if (case == .not_the_first) {
            // The day's political step on a 15th runs no month start.
            try advanceOnForTest(&gs, gs.clock.day_index + 1);
        } else {
            try std.testing.expectEqual(@as(usize, 0), (try threatEmerges(&gs)).len);
        }
        var ha = std.hash.Wyhash.init(0);
        digest.update(&ha, gs.conflicts);
        try std.testing.expectEqual(hc.final(), ha.final());
        try std.testing.expectEqualSlices(u8, &politics_before, &gs.rng.encode(.politics));
    }
}

test "a garrison on station changes nothing runSchemes opens on a 1st: its twin without one opens the same schemes, and only the garrisoned campaign may then draw a threat" {
    // Decision Q1's bound: threat emergence runs after `runSchemes`.
    var a = GameState.init(std.testing.allocator, .{ .seed = 93004 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 93004 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    const need = for (a.conflicts.values()) |*n| {
        if (n.family != .standing) continue;
        const pool = try threatPoolForTest(std.testing.allocator, &a, n);
        defer std.testing.allocator.free(pool);
        if (pool.len > 0) break n.id;
    } else return error.TestNoThreatenedWorld;
    _ = try garrisonOnForTest(&a, need);
    _ = try b.createForce("Garrison Co", .company, .none);
    b.next_contract_id += 1;
    toMonthStartForTest(&a);
    toMonthStartForTest(&b);
    try advanceWorld(&a);
    try advanceWorld(&b);
    var ha = std.hash.Wyhash.init(0);
    var hb = std.hash.Wyhash.init(0);
    for (a.conflicts.values()) |*c| if (c.parent_conflict == .none) digest.update(&ha, c.*);
    for (b.conflicts.values()) |*c| digest.update(&hb, c.*);
    try std.testing.expectEqual(hb.final(), ha.final());
    for (b.conflicts.values()) |*c| try std.testing.expectEqual(types.ConflictId.none, c.parent_conflict);
}

test "a threat's discovery logs one [threat] notice to each player contract holding its need's position and stops the advance there, on that day alone, and its politics news is unchanged" {
    // Decision Q6; G1.
    const checklist = @import("checklist.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93005 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    // A second garrison, on another need, hears nothing.
    const elsewhere = for (gs.conflicts.values()) |*n| {
        if (n.family == .standing and n.outcome == null and n.id != t.need) break n.id;
    } else unreachable;
    const other = try garrisonOnForTest(&gs, elsewhere);
    gs.hqs.getPtr(gs.seat()).?.planet_key = child.planet_key;
    for ([_]u32{ child.discovery_day - 1, child.discovery_day, child.discovery_day + 1 }) |day| {
        errdefer std.debug.print("day {d}\n", .{day});
        gs.clock.day_index = day - 1;
        gs.clock.date = .{ .year = 3025, .month = 3, .day = 14 };
        const watch = try checklist.watchDay(a, &gs);
        const log = gs.event_log.items.len;
        try advanceOnForTest(&gs, day);
        var threat_lines: usize = 0;
        var politics_lines: usize = 0;
        for (gs.event_log.items[log..]) |*e| {
            politics_lines += @intFromBool(e.category == .politics);
            if (std.mem.indexOf(u8, e.text, "[threat] ") == null) continue;
            threat_lines += 1;
            try std.testing.expectEqual(state_mod.LogCategory.contract, e.category);
            try std.testing.expectEqual(t.contract, e.contract);
            try std.testing.expectEqual(t.company, e.company);
            const world = planet.find(child.planet_key).?.name;
            const aggressor = faction.find(child.aggressor.?.faction_key).?.name;
            const want = try std.fmt.allocPrint(a, "[threat] {s} is threatened by {s}: {s}; strike expected d{d} ({d} days)", .{ world, aggressor, try causeText(a, &gs, &child), child.strike_day.?, child.strike_day.? - day });
            try std.testing.expect(std.mem.endsWith(u8, e.text, want));
        }
        const discovery = day == child.discovery_day;
        try std.testing.expectEqual(@as(usize, @intFromBool(discovery)), threat_lines);
        try std.testing.expectEqual(@as(usize, @intFromBool(discovery)), politics_lines);
        try std.testing.expectEqual(discovery, checklist.threatDiscovered(&gs, gs.contracts.getPtr(t.contract).?, day));
        try std.testing.expect(!checklist.threatDiscovered(&gs, gs.contracts.getPtr(other).?, day));
        const stop = checklist.advanceStop(&gs, &watch);
        if (discovery) {
            try std.testing.expectEqual(checklist.StopReason.threat_discovered, stop.?.reason);
            try std.testing.expectEqual(t.contract, stop.?.contract);
        } else if (stop) |s| try std.testing.expect(s.reason != .threat_discovered);
    }
    try validate(&gs);
}

test "a garrison faces nothing before its threat's strike, the threat's strike force and aggressor from the strike, and nothing again once it resolves, its schedule and orders cleared, and a second threat schedules afresh" {
    // Decisions Q5, H1; garrison cadence (`battle.nextBattleGap`).
    const battle = @import("battle.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93006 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const o = conflict.offense(&child).?;
    try advanceOnForTest(&gs, o.strike_day - 1);
    var c = gs.contracts.get(t.contract).?;
    try std.testing.expect(c.facesNoThreat());
    try std.testing.expectEqualStrings(personage.catch_all_faction_key, c.enemy_key);
    try validate(&gs);
    try advanceOnForTest(&gs, o.strike_day);
    c = gs.contracts.get(t.contract).?;
    try std.testing.expect(!c.facesNoThreat());
    try std.testing.expectEqualStrings(o.aggressor.faction_key, c.enemy_key);
    try std.testing.expectEqual(o.strike_force.lances, c.enemy_lances);
    try std.testing.expectEqual(o.strike_force.quality, c.enemy_quality);
    try std.testing.expectEqual(o.strike_force.lance_bv, c.enemy_lance_bv);
    try std.testing.expectEqual(o.strike_force.lance_tons, c.enemy_lance_tons);
    try validate(&gs);
    // The battle phase schedules it at garrison cadence.
    try battle.runDaily(&gs);
    const next = gs.contracts.get(t.contract).?.next_battle_day.?;
    const bt = tuning.battle;
    try std.testing.expect(next >= o.strike_day + bt.garrison_probe_base_days + 2 * bt.garrison_probe_die_days);
    try std.testing.expect(next <= o.strike_day + bt.garrison_probe_base_days + 12 * bt.garrison_probe_die_days);
    gs.contracts.getPtr(t.contract).?.orders_day = next;
    // At the resolution it faces nothing again, unscheduled.
    try advanceOnForTest(&gs, o.expires_day);
    try std.testing.expect(gs.conflicts.get(t.child).?.outcome != null);
    c = gs.contracts.get(t.contract).?;
    try std.testing.expect(c.facesNoThreat());
    try std.testing.expectEqualStrings(personage.catch_all_faction_key, c.enemy_key);
    try std.testing.expectEqual(@as(?u32, null), c.next_battle_day);
    try std.testing.expectEqual(@as(?u32, null), c.orders_day);
    try std.testing.expectEqual(@as(?*const Conflict, null), threatOf(&gs, t.need));
    try validate(&gs);
    // A second threat strikes and the garrison is scheduled afresh.
    gs.clock.day_index = o.expires_day + 1;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politicsSeedForTest(tuning.politics.quiet_threat_chance_bp, true), .politics);
    const again = try threatEmerges(&gs);
    try std.testing.expectEqual(@as(usize, 1), again.len);
    const second = conflict.offense(&gs.conflicts.get(again.ids[0]).?).?;
    try advanceOnForTest(&gs, second.strike_day);
    try std.testing.expect(!gs.contracts.get(t.contract).?.facesNoThreat());
    try battle.runDaily(&gs);
    try std.testing.expect(gs.contracts.get(t.contract).?.next_battle_day.? > second.strike_day);
}

test "a garrison posted or accepted while its need's threat is open carries the threat, priced, and before the strike carries none" {
    // Decision Q5; F4 pricing (`contract_market.threatPayBp`).
    const contract_market = @import("contract_market.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93007 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const o = conflict.offense(&child).?;
    const before = try positionOpposition(&gs, t.need, .defender, o.strike_day - 1);
    try std.testing.expectEqual(@as(?conflict.Force, null), before.force);
    try std.testing.expectEqualStrings(personage.catch_all_faction_key, before.enemy_key);
    const open = try positionOpposition(&gs, t.need, .defender, o.strike_day);
    try std.testing.expectEqual(o.strike_force, open.force.?);
    try std.testing.expectEqualStrings(o.aggressor.faction_key, open.enemy_key);
    // An offensive position's opposition is the force facing its side.
    const offensive = try positionOpposition(&gs, t.child, .aggressor, o.strike_day);
    try std.testing.expectEqual(child.local_force, offensive.force.?);
    try std.testing.expectEqualStrings(child.defender.faction_key, offensive.enemy_key);
    try std.testing.expectError(error.CorruptSave, positionOpposition(&gs, @enumFromInt(gs.next_conflict_id), .defender, 0));
    // A garrison position priced with the threat pays more than without.
    var spec: contract_market.PositionSpec = .{
        .kind = .garrison_duty,
        .employer_key = child.defender.faction_key,
        .enemy_key = open.enemy_key,
        .world = planet.find(child.planet_key).?,
        .beachhead = false,
        .dist_ly = 0,
        .hq = .none,
        .base = 1_000_000,
        .rating_pay_bp = types.full_bp,
        .employer_cooling = false,
        .employer_standing = 0,
        .opposition = open.force,
        .conflict_id = t.need,
        .side = .defender,
        .on_station_by = null,
        .close_day = null,
        .id = @enumFromInt(1),
    };
    var r1 = rng_mod.Rng.init(1);
    const with = contract_market.positionTerms(&r1, .market, spec).?;
    spec.opposition = null;
    spec.enemy_key = before.enemy_key;
    var r2 = rng_mod.Rng.init(1);
    const without = contract_market.positionTerms(&r2, .market, spec).?;
    try std.testing.expectEqual(types.applyBp(without.terms.base_pay_month, contract_market.threatPayBp(.garrison_duty, o.strike_force.lances, o.strike_force.quality, o.strike_force.lance_bv)), with.terms.base_pay_month);
    try std.testing.expectEqual(o.strike_force.lances, with.enemy_lances);
}

test "holding a standing need's position and its threat's aggressor position are one war: either refuses the other, and the threat's defender positions stay open" {
    // Decisions Q8, D16; rule 13.
    const contract_control = @import("contract_control.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93008 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.OppositeSide, contract_control.requireSlotOpen(&gs, .{ .close_day = null, .conflict_id = t.child, .side = .aggressor }, .player));
    try contract_control.requireSlotOpen(&gs, .{ .close_day = null, .conflict_id = t.child, .side = .defender }, .player);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    // Holding the threat's aggressor side refuses the need's position.
    gs.contracts.getPtr(t.contract).?.status = .completed;
    const raider = try gs.createForce("Raider Co", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .objective_raid, .employer_key = child.aggressor.?.faction_key, .enemy_key = child.defender.faction_key, .planet_key = child.planet_key, .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = raider, .conflict_id = t.child, .side = .aggressor });
    try std.testing.expectError(error.OppositeSide, contract_control.requireSlotOpen(&gs, .{ .close_day = null, .conflict_id = t.need, .side = .defender }, .player));
    // Another outfit's hold refuses nothing of the player's.
    try contract_control.requireSlotOpen(&gs, .{ .close_day = null, .conflict_id = t.need, .side = .defender }, .{ .merc_company = gs.merc_companies.keys()[0] });
}

test "two garrisoned worlds, a threat on one: the other gets no notice, stop, opposition or opposing side" {
    // Rule 71: a threat is local to its need's world.
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93009 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const o = conflict.offense(&child).?;
    const elsewhere = for (gs.conflicts.values()) |*n| {
        if (n.family == .standing and n.outcome == null and !std.mem.eql(u8, n.planet_key, child.planet_key)) break n.id;
    } else unreachable;
    const other = try garrisonOnForTest(&gs, elsewhere);
    var day = child.opened_day + 1;
    while (day <= o.strike_day) : (day += 1) {
        const log = gs.event_log.items.len;
        try advanceOnForTest(&gs, day);
        for (gs.event_log.items[log..]) |e| try std.testing.expect(e.contract != other);
        try std.testing.expect(!checklist.threatDiscovered(&gs, gs.contracts.getPtr(other).?, day));
        try std.testing.expectEqual(@as(?merc_contracts.OpposingSide, null), merc_contracts.opposingSide(&gs, gs.contracts.getPtr(other).?, day));
        try std.testing.expect(gs.contracts.get(other).?.facesNoThreat());
    }
    // The threatened garrison's opposing side is its threat's aggressor's.
    const opposing = merc_contracts.opposingSide(&gs, gs.contracts.getPtr(t.contract).?, o.strike_day).?;
    try std.testing.expectEqual(t.child, opposing.conflict);
    try std.testing.expectEqual(contract_mod.ConflictSide.aggressor, opposing.side);
    try std.testing.expect(!gs.contracts.get(t.contract).?.facesNoThreat());
    try validate(&gs);
}

test "the loader refuses a threat whose link to its standing need is malformed, and a held standing position whose opposition is not today's" {
    // Rule 47; decisions Q1, Q3, Q5.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93010 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const o = conflict.offense(&gs.conflicts.get(t.child).?).?;
    // Some days on, so an opening may be moved later than the threat's.
    gs.clock.day_index += 3;
    try validate(&gs);
    const Case = enum { standing_with_parent, unknown_parent, offensive_parent, parent_elsewhere, parent_not_below, parent_opened_after, defender_differs, not_quiet, opposition_without_threat, threat_not_joined, wrong_faction, wrong_force };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var copy = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&copy);
        const child = copy.conflicts.getPtr(t.child).?;
        const need = copy.conflicts.getPtr(t.need).?;
        const held = copy.contracts.getPtr(t.contract).?;
        switch (case) {
            .standing_with_parent => need.parent_conflict = t.child,
            .unknown_parent => child.parent_conflict = @enumFromInt(copy.next_conflict_id + 5),
            .offensive_parent => {
                const war = try openConflictForTest(&copy, "tharkad", "border_grab");
                copy.conflicts.getPtr(t.child).?.parent_conflict = war;
            },
            .parent_elsewhere => child.parent_conflict = for (copy.conflicts.values()) |*n| {
                if (n.family == .standing and !std.mem.eql(u8, n.planet_key, child.planet_key)) break n.id;
            } else unreachable,
            .parent_not_below => {
                var later = need.*;
                later.id = @enumFromInt(copy.next_conflict_id);
                later.outcome = .stood_down;
                copy.next_conflict_id += 1;
                try copy.conflicts.put(copy.allocator(), later.id, later);
                copy.conflicts.getPtr(t.child).?.parent_conflict = later.id;
            },
            .parent_opened_after => {
                need.opened_day = child.opened_day + 1;
                need.discovery_day = need.opened_day;
            },
            .defender_differs => child.defender.faction_key = if (std.mem.eql(u8, child.defender.faction_key, "LC")) "FWL" else "LC",
            .not_quiet => child.template_key = "border_grab",
            .opposition_without_threat => held.setOpposition(o.aggressor.faction_key, o.strike_force),
            .threat_not_joined => copy.clock.day_index = o.strike_day,
            .wrong_faction => {
                copy.clock.day_index = o.strike_day;
                held.setOpposition("DC", o.strike_force);
            },
            .wrong_force => {
                copy.clock.day_index = o.strike_day;
                var force = o.strike_force;
                force.lance_bv += 1;
                held.setOpposition(o.aggressor.faction_key, force);
            },
        }
        try std.testing.expectError(error.CorruptSave, validate(&copy));
    }
    // A held position that joined the threat on its strike day loads.
    gs.clock.day_index = o.strike_day;
    gs.contracts.getPtr(t.contract).?.setOpposition(o.aggressor.faction_key, o.strike_force);
    try validate(&gs);
}

/// Run `advanceWorld` on copies of `gs` failing at allocation 0, 1, 2, …
/// as `expectAdvanceWorldAtomicForTest` does, and return the digest of the
/// first run that succeeds. Tests only.
fn advanceWorldRetryHashForTest(gs: *const GameState) !u64 {
    const before = digest.stateHash(gs);
    var i: usize = 0;
    while (true) : (i += 1) {
        var copy = try campaign_backup.take(gs);
        defer campaign_backup.discard(&copy);
        var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
        const backing = copy.arena.child_allocator;
        copy.arena.child_allocator = failing.allocator();
        defer copy.arena.child_allocator = backing;
        if (advanceWorld(&copy)) |_| {
            if (i == 0) return error.TestNothingFailed;
            return digest.stateHash(&copy);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&copy));
        }
    }
}

test "a 1st that opens a threat after runSchemes changes nothing when any allocation fails, and the retry is the unfailed day" {
    // Rules 12, 17, 69: `threatEmerges` fails after `runSchemes` and
    // `maintainStanding` committed, and `rollbackSchemes` takes them back.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93011 });
    defer gs.deinit();
    try createdForTest(&gs);
    const need = for (gs.conflicts.values()) |*n| {
        if (n.family != .standing) continue;
        const pool = try threatPoolForTest(std.testing.allocator, &gs, n);
        defer std.testing.allocator.free(pool);
        if (pool.len > 0) break n.id;
    } else return error.TestNoThreatenedWorld;
    _ = try garrisonOnForTest(&gs, need);
    toMonthStartForTest(&gs);
    // A `.politics` seed on which today's month start opens a threat.
    var seed: u64 = 1;
    while (true) : (seed += 1) {
        var probe = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&probe);
        probe.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
        try advanceWorld(&probe);
        if (threatOf(&probe, need) != null) break;
    }
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
    const retried = try advanceWorldRetryHashForTest(&gs);
    try advanceWorld(&gs);
    try std.testing.expect(threatOf(&gs, need) != null);
    try std.testing.expectEqual(digest.stateHash(&gs), retried);
}

test "a threat's discovery, strike and resolution days, and a 1st that strikes or resolves one, change nothing when any allocation fails, and the retry is the unfailed day" {
    // Rules 12, 17, 69: the notices and the contract changes are prepared
    // before `commitDue`, and `rollbackDue` restores the contracts when a
    // later month-start step fails.
    const Day = enum { discovery, strike, resolution, strike_on_first, resolution_on_first };
    for (std.enums.values(Day)) |which| {
        errdefer std.debug.print("day {s}\n", .{@tagName(which)});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 93012 });
        defer gs.deinit();
        const t = try threatenedGarrisonForTest(&gs);
        const child = gs.conflicts.get(t.child).?;
        const o = conflict.offense(&child).?;
        gs.hqs.getPtr(gs.seat()).?.planet_key = child.planet_key;
        // Earlier days run as they would.
        const day = switch (which) {
            .discovery => child.discovery_day,
            .strike, .strike_on_first => o.strike_day,
            .resolution, .resolution_on_first => o.expires_day,
        };
        if (day > child.discovery_day) try advanceOnForTest(&gs, child.discovery_day);
        if (day > o.strike_day) try advanceOnForTest(&gs, o.strike_day);
        gs.clock.day_index = day;
        gs.clock.date = .{ .year = 3025, .month = 6, .day = if (which == .strike_on_first or which == .resolution_on_first) 1 else 15 };
        const retried = try advanceWorldRetryHashForTest(&gs);
        try advanceWorld(&gs);
        try std.testing.expectEqual(digest.stateHash(&gs), retried);
        const c = gs.contracts.get(t.contract).?;
        switch (which) {
            .discovery => try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[gs.event_log.items.len - 1].text, "[threat] ") != null),
            .strike, .strike_on_first => try std.testing.expect(!c.facesNoThreat()),
            .resolution, .resolution_on_first => try std.testing.expect(c.facesNoThreat()),
        }
    }
}

test "a fixed-seed garrison held 24 months draws threats only against its own need, each a quiet threat, and fights only while one is open" {
    // Decisions Q1–Q5; docs/p5d-conflict-world-design.md §E.
    const battle = @import("battle.zig");
    const tick = @import("tick.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93013 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    // The share of hiring worlds whose standing need has a threat candidate.
    var needs: usize = 0;
    var threatenable: usize = 0;
    for (gs.conflicts.values()) |*n| if (n.family == .standing and n.outcome == null) {
        needs += 1;
        const pool = try threatPoolForTest(std.testing.allocator, &gs, n);
        defer std.testing.allocator.free(pool);
        threatenable += @intFromBool(pool.len > 0);
    };
    var fought_open: u32 = 0;
    const end = gs.clock.day_index + 24 * types.days_per_month;
    while (gs.clock.day_index < end) {
        gs.clock.advance();
        try advanceWorld(&gs);
        try merc_contracts.runDaily(&gs);
        try battle.runDaily(&gs);
        const before = gs.contracts.get(t.contract).?.battles_fought;
        if (battle.engagementDue(&gs, gs.contracts.getPtr(t.contract).?)) {
            // An engagement is due only while a threat is open.
            const open = if (threatOf(&gs, t.need)) |child| conflict.status(child, gs.clock.day_index) == .open else false;
            try std.testing.expect(open);
            try tick.clearHolds(&gs);
        }
        fought_open += gs.contracts.get(t.contract).?.battles_fought - before;
    }
    var threats: usize = 0;
    var pirate: usize = 0;
    var grudge: usize = 0;
    for (gs.conflicts.values()) |*c| if (c.parent_conflict != .none) {
        try std.testing.expectEqual(t.need, c.parent_conflict);
        const row = political_event.find(c.template_key).?;
        try std.testing.expect(political_event.quietThreat(row));
        threats += 1;
        pirate += @intFromBool(row.pirate);
        grudge += @intFromBool(row.target == .grudge_seat);
    };
    try std.testing.expect(threats >= 1);
    try std.testing.expectEqual(threats, pirate + grudge);
    try std.testing.expectEqual(gs.contracts.get(t.contract).?.battles_fought, fought_open);
    // Some hiring worlds, not all, have a threat candidate (decision Q3's
    // candidate rules).
    try std.testing.expect(threatenable > 0 and threatenable < needs);
    try validate(&gs);
}

// ---- Scheduled beats ----

/// A campaign holding one conflict on Skye of even forces, two regular
/// lances of 1 000 BV a side (`skyeConflictForTest`, its seat HQ on Skye),
/// whose first beat is due `beat_gap_days_min` days after its strike, the
/// next gap then falling past its resolution. Tests only.
fn beatWarForTest(gs: *GameState) !types.ConflictId {
    const id = try skyeConflictForTest(gs, 1_000, 1_000);
    const c = gs.conflicts.getPtr(id).?;
    c.next_beat_day = c.strike_day.? + tuning.politics.beat_gap_days_min;
    return id;
}

/// A founded campaign whose conflict on Skye (`beatWarForTest`) has had its
/// one beat, heard by the seat HQ on Skye, the days to it played by the
/// advance command: a beat record of the conflict and its beat news item.
/// Returns the conflict's id. Tests only.
pub fn beatenWarForTest(gs: *GameState) !types.ConflictId {
    std.debug.assert(@import("builtin").is_test);
    const id = try beatWarForTest(gs);
    const day = gs.conflicts.get(id).?.next_beat_day.?;
    while (gs.clock.day_index < day) {
        try @import("tick.zig").clearHolds(gs);
        _ = try commands.execute(gs, .advance_day);
    }
    if (conflict.latestBeat(gs.conflict_beats.items, id) == null) return error.TestNoBeat;
    return id;
}

/// A position on `side` of conflict `id` held by a new player company,
/// `status` since today, facing its side's opposition today
/// (`positionOpposition`) as an accepted position does. Tests only.
fn heldPositionForTest(gs: *GameState, id: types.ConflictId, side: contract_mod.ConflictSide, status: contract_mod.ContractStatus) !types.ContractId {
    const k = gs.conflicts.get(id).?;
    const company = try gs.createForce("Held Co", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = conflict.sideFaction(&k, side).?,
        .enemy_key = conflict.sideFaction(&k, side.other()).?,
        .planet_key = k.planet_key,
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = status,
        .assigned_company = company,
        .start_day = if (status == .active) gs.clock.day_index else null,
        .conflict_id = id,
        .side = side,
        .on_station_by = conflict.onStationBy(&k),
        .close_day = conflict.onStationBy(&k),
    });
    const opposition = try positionOpposition(gs, id, side, gs.clock.day_index);
    gs.contracts.getPtr(cid).?.setOpposition(opposition.enemy_key, opposition.force);
    return cid;
}

/// Set `.politics` to the first fresh stream from seed 1 on which the beat
/// due on `day` applies a row `wanted` accepts, tried on copies of `gs`.
/// Tests only.
fn beatSeedForTest(gs: *GameState, day: u32, wanted: *const fn (*const political_event.BeatRow) bool) !void {
    var seed: u64 = 1;
    while (seed < 1_000) : (seed += 1) {
        var probe = try campaign_backup.take(gs);
        defer campaign_backup.discard(&probe);
        probe.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
        const beats = probe.conflict_beats.items.len;
        try advanceOnForTest(&probe, day);
        if (probe.conflict_beats.items.len != beats + 1) return error.TestNoBeat;
        if (!wanted(political_event.findBeat(probe.conflict_beats.items[beats].template_key).?)) continue;
        gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
        return;
    }
    return error.TestNoBeatSeed;
}

fn isDefectForTest(row: *const political_event.BeatRow) bool {
    return row.effect == .defect;
}

/// Whether a beat of `row` changes the aggressor's strike force.
fn movesStrikeForTest(row: *const political_event.BeatRow) bool {
    return row.side == .aggressor or row.effect == .defect;
}

test "a conflict runSchemes opens schedules its first beat a drawn gap after its strike and before its resolution, and a standing need none" {
    // Decision B2; `conflict.nextBeatDay` owns the boundary.
    const pol = tuning.politics;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94001 });
    defer gs.deinit();
    try createdForTest(&gs);
    for (gs.conflicts.values()) |*c| try std.testing.expectEqual(@as(?u32, null), c.next_beat_day);
    toMonthStartForTest(&gs);
    try advanceWorld(&gs);
    var scheduled: usize = 0;
    for (gs.conflicts.values()) |*c| {
        const o = conflict.offense(c) orelse {
            try std.testing.expectEqual(@as(?u32, null), c.next_beat_day);
            continue;
        };
        if (c.next_beat_day) |day| {
            try std.testing.expect(day - o.strike_day >= pol.beat_gap_days_min and day - o.strike_day <= pol.beat_gap_days_max);
            try std.testing.expect(day < o.expires_day);
            scheduled += 1;
        } else try std.testing.expect(o.strike_day + pol.beat_gap_days_max >= o.expires_day);
    }
    try std.testing.expect(scheduled > 0);
    try validate(&gs);
}

test "a beat changes its side's force by its row's effect, keeps quality, BV and tons, and the resolution chance and the losing side read the forces it leaves" {
    // Decisions B3, H3: even forces, so every beat turns the losing side.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94002 });
    defer gs.deinit();
    const id = try beatWarForTest(&gs);
    const before = gs.conflicts.get(id).?;
    try std.testing.expectEqual(@as(?contract_mod.ConflictSide, null), conflict.losingSide(try resolutionChanceBp(&gs, a, &before, conflict.offense(&before).?, before.strike_day.?)));
    try advanceOnForTest(&gs, before.next_beat_day.?);
    try std.testing.expectEqual(@as(usize, 1), gs.conflict_beats.items.len);
    const b = gs.conflict_beats.items[0];
    try std.testing.expectEqual(id, b.conflict);
    try std.testing.expectEqual(@as(u32, 1), b.seq);
    try std.testing.expectEqual(before.next_beat_day.?, b.day);
    const row = political_event.findBeat(b.template_key).?;
    var want = before;
    conflict.applyBeat(&want, row.effect, row.side);
    const after = gs.conflicts.get(id).?;
    try std.testing.expectEqual(want.local_force, after.local_force);
    try std.testing.expectEqual(want.strike_force.?, after.strike_force.?);
    // The next gap falls at or past the resolution.
    try std.testing.expectEqual(@as(?u32, null), after.next_beat_day);
    const chance = try resolutionChanceBp(&gs, a, &after, conflict.offense(&after).?, gs.clock.day_index);
    try std.testing.expectEqual(conflict.aggressorWinChanceBp(after.strike_force.?, after.local_force, 0, 0), chance);
    const aggressor_up = (row.side == .aggressor) == (row.effect == .reinforce);
    try std.testing.expectEqual(@as(?contract_mod.ConflictSide, if (aggressor_up) .defender else .aggressor), conflict.losingSide(chance));
    try std.testing.expectEqualStrings(try templateText(a, &gs, .ofConflict(&before), row.sentence), b.text);
    try validate(&gs);
}

/// Two conflicts of even forces, the lower id on `lower_world` and the
/// higher on the other of Skye and Tharkad, each heard by an HQ on its
/// world, with beats due `lower_offset` and `higher_offset` days after
/// their strike, run through both beat days on `.politics` seeded
/// `politics_seed`. Returns their ids in id order. Tests only.
fn twoBeatsForTest(gs: *GameState, lower_world: []const u8, lower_offset: u32, higher_offset: u32, politics_seed: u64) ![2]types.ConflictId {
    const lower = try beatWarForTest(gs);
    const k = gs.conflicts.getPtr(lower).?;
    k.planet_key = lower_world;
    k.next_beat_day = k.strike_day.? + lower_offset;
    var higher = k.*;
    higher.id = @enumFromInt(gs.next_conflict_id);
    gs.next_conflict_id += 1;
    higher.planet_key = if (std.mem.eql(u8, lower_world, "skye")) "tharkad" else "skye";
    higher.next_beat_day = higher.strike_day.? + higher_offset;
    try gs.conflicts.put(gs.allocator(), higher.id, higher);
    const far: types.HqId = @enumFromInt(gs.next_hq_id);
    gs.next_hq_id += 1;
    try gs.hqs.put(gs.allocator(), far, .{ .id = far, .name = "Far", .tier = .field, .planet_key = "tharkad" });
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(politics_seed, .politics);
    const first = @min(lower_offset, higher_offset);
    try advanceOnForTest(gs, higher.strike_day.? + first);
    if (lower_offset != higher_offset) try advanceOnForTest(gs, higher.strike_day.? + @max(lower_offset, higher_offset));
    return .{ lower, higher.id };
}

test "beats due on one day happen in ConflictId order, their records, news ids and draws following the ids, and swapping which conflict holds the lower id swaps the draws" {
    // docs/p5d-conflict-world-design.md §K "Progression": due beats run by
    // (day, `ConflictId`).
    const min = tuning.politics.beat_gap_days_min;
    var seed: u64 = 1;
    while (seed < 1_000) : (seed += 1) {
        var x = GameState.init(std.testing.allocator, .{ .seed = 94003 });
        defer x.deinit();
        const xs = try twoBeatsForTest(&x, "skye", min, min, seed);
        const xb = x.conflict_beats.items;
        try std.testing.expectEqual(@as(usize, 2), xb.len);
        // A seed whose two draws differ, so the swap is observable.
        if (std.mem.eql(u8, xb[0].template_key, xb[1].template_key)) continue;
        var y = GameState.init(std.testing.allocator, .{ .seed = 94003 });
        defer y.deinit();
        const ys = try twoBeatsForTest(&y, "tharkad", min, min, seed);
        const yb = y.conflict_beats.items;
        try std.testing.expectEqual(@as(usize, 2), yb.len);
        for ([_]*GameState{ &x, &y }, [_][2]types.ConflictId{ xs, ys }) |g, ids| {
            const beats = g.conflict_beats.items;
            for (beats, ids) |b, id| {
                try std.testing.expectEqual(id, b.conflict);
                try std.testing.expectEqual(@as(u32, 1), b.seq);
                try std.testing.expectEqual(beats[0].day, b.day);
            }
            // Their items take the next ids in the same order.
            const items = g.news_items.values();
            try std.testing.expectEqual(@as(usize, 2), items.len);
            for (items, ids) |item, id| {
                try std.testing.expectEqual(news_dom.NewsKind.beat, item.kind);
                try std.testing.expectEqual(id, item.conflict);
                try std.testing.expectEqual(@as(?u32, 1), item.beat);
            }
            try std.testing.expect(@intFromEnum(items[0].id) < @intFromEnum(items[1].id));
        }
        // The lower id draws first, whichever world it is on.
        try std.testing.expectEqualStrings(xb[0].template_key, yb[0].template_key);
        try std.testing.expectEqualStrings(xb[1].template_key, yb[1].template_key);
        try std.testing.expect(std.mem.indexOf(u8, xb[0].text, "Skye") != null);
        try std.testing.expect(std.mem.indexOf(u8, yb[0].text, "Tharkad") != null);
        // On successive days the earlier day's beat is recorded first, the
        // higher id's here.
        var z = GameState.init(std.testing.allocator, .{ .seed = 94003 });
        defer z.deinit();
        const zs = try twoBeatsForTest(&z, "skye", min + 1, min, seed);
        try std.testing.expectEqual(zs[1], z.conflict_beats.items[0].conflict);
        try std.testing.expectEqual(zs[0], z.conflict_beats.items[1].conflict);
        try std.testing.expect(z.conflict_beats.items[0].day < z.conflict_beats.items[1].day);
        return;
    }
    return error.TestNoSeed;
}

test "every held position a beat moves follows it, each player contract with one [opposition] line and no stop, and two wars, a beat on one: the other's holders get nothing" {
    // Decisions B5, K4; rules 41, 71: a defect moves both sides' forces.
    const checklist = @import("checklist.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94004 });
    defer gs.deinit();
    const war = try beatWarForTest(&gs);
    const k = gs.conflicts.get(war).?;
    // A second war on Tharkad, beyond reach, with no beat due.
    const other = try openConflictForTest(&gs, "tharkad", "border_grab");
    // It fights on past the beat.
    const o = gs.conflicts.getPtr(other).?;
    o.expires_day = o.strike_day.? + tuning.politics.fight_days_max;
    gs.clock.day_index = k.strike_day.?;
    const attacker = try heldPositionForTest(&gs, war, .aggressor, .active);
    const defender = try heldPositionForTest(&gs, war, .defender, .active);
    const accepted = try heldPositionForTest(&gs, war, .defender, .accepted);
    const elsewhere = try heldPositionForTest(&gs, other, .defender, .active);
    const npc = try merc_contracts.onStationForTest(&gs, gs.merc_companies.keys()[0], war, .defender);
    {
        const opposition = try positionOpposition(&gs, war, .defender, gs.clock.day_index);
        gs.contracts.getPtr(npc).?.setOpposition(opposition.enemy_key, opposition.force);
    }
    const day = k.next_beat_day.?;
    try beatSeedForTest(&gs, day, &isDefectForTest);
    const before_elsewhere = gs.contracts.get(elsewhere).?;
    gs.clock.day_index = day - 1;
    gs.clock.date = .{ .year = 3025, .month = 3, .day = 14 };
    const watch = try checklist.watchDay(a, &gs);
    const log = gs.event_log.items.len;
    try advanceOnForTest(&gs, day);
    const b = gs.conflict_beats.items[0];
    try std.testing.expectEqual(political_event.BeatEffect.defect, political_event.findBeat(b.template_key).?.effect);
    const after = gs.conflicts.get(war).?;
    try std.testing.expect(after.local_force.lances != k.local_force.lances and after.strike_force.?.lances != k.strike_force.?.lances);
    // Every holder of the war carries today's opposition; the player's
    // each have one line, the other outfit's none.
    const want_line = try std.fmt.allocPrint(a, "[opposition] Skye: {s}", .{b.text});
    for ([_]types.ContractId{ attacker, defender, accepted, npc }) |cid| {
        const c = gs.contracts.get(cid).?;
        const want = try positionOpposition(&gs, war, c.side, day);
        try std.testing.expectEqual(want.force.?.lances, c.enemy_lances);
        try std.testing.expectEqual(want.force.?.lance_bv, c.enemy_lance_bv);
        var lines: usize = 0;
        for (gs.event_log.items[log..]) |*e| {
            if (e.contract != cid) continue;
            lines += 1;
            try std.testing.expectEqual(state_mod.LogCategory.contract, e.category);
            try std.testing.expectEqual(c.assigned_company, e.company);
            try std.testing.expect(std.mem.endsWith(u8, e.text, want_line));
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(cid != npc)), lines);
    }
    // The other war's holder: unchanged and told nothing.
    try std.testing.expectEqualDeep(before_elsewhere, gs.contracts.get(elsewhere).?);
    for (gs.event_log.items[log..]) |*e| try std.testing.expect(e.contract != elsewhere);
    // No stop: a beat is a notice, not a decision.
    try std.testing.expectEqual(@as(?checklist.Stop, null), checklist.advanceStop(&gs, &watch));
    try validate(&gs);
}

/// Whether a beat of `row` changes one side's force only.
fn isOneSidedForTest(row: *const political_event.BeatRow) bool {
    return row.effect != .defect;
}

test "a beat that changes one side's force moves only the held positions facing it, and the other side's holders are unchanged and told nothing" {
    // Decision B5: a contract whose `positionOpposition` the beat leaves as
    // it was gets no change and no line.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94009 });
    defer gs.deinit();
    const war = try beatWarForTest(&gs);
    const k = gs.conflicts.get(war).?;
    gs.clock.day_index = k.strike_day.?;
    const attacker = try heldPositionForTest(&gs, war, .aggressor, .active);
    const defender = try heldPositionForTest(&gs, war, .defender, .active);
    const day = k.next_beat_day.?;
    try beatSeedForTest(&gs, day, &isOneSidedForTest);
    const before = [_]contract_mod.Contract{ gs.contracts.get(attacker).?, gs.contracts.get(defender).? };
    const log = gs.event_log.items.len;
    try advanceOnForTest(&gs, day);
    const row = political_event.findBeat(gs.conflict_beats.items[0].template_key).?;
    try std.testing.expect(row.effect != .defect);
    // A side's force faces the other side's holders.
    const moved = if (row.side == .aggressor) defender else attacker;
    for ([_]types.ContractId{ attacker, defender }, before) |cid, prior| {
        const c = gs.contracts.get(cid).?;
        var lines: usize = 0;
        for (gs.event_log.items[log..]) |*e| lines += @intFromBool(e.contract == cid);
        if (cid == moved) {
            try std.testing.expect(c.enemy_lances != prior.enemy_lances);
            try std.testing.expectEqual(@as(usize, 1), lines);
        } else {
            try std.testing.expectEqualDeep(prior, c);
            try std.testing.expectEqual(@as(usize, 0), lines);
        }
    }
    try validate(&gs);
}

test "a threat's beat that moves its strike force moves its need's held garrison with one line, leaves a garrison offer's posted snapshot, and an acceptance after it takes today's opposition" {
    // Decisions B5, Q5: an offer keeps its posted snapshot and acceptance
    // takes today's opposition, as for a garrison offer posted before a
    // threat's strike.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94005 });
    defer gs.deinit();
    const t = try threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.getPtr(t.child).?;
    // `threatEmerges` plans a threat as `runSchemes` plans a scheme
    // (decision B2): its first beat a drawn gap after its strike, while
    // before its resolution.
    {
        const pol = tuning.politics;
        const o = conflict.offense(child).?;
        if (t.drawn_next_beat_day) |drawn| {
            try std.testing.expect(drawn - o.strike_day >= pol.beat_gap_days_min and drawn - o.strike_day <= pol.beat_gap_days_max);
            try std.testing.expect(drawn < o.expires_day);
        } else try std.testing.expect(o.strike_day + pol.beat_gap_days_max >= o.expires_day);
    }
    child.next_beat_day = child.strike_day.? + tuning.politics.beat_gap_days_min;
    const day = child.next_beat_day.?;
    try advanceOnForTest(&gs, child.strike_day.?);
    // A garrison position on the need, posted with today's opposition.
    const bravo = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    const need = gs.conflicts.get(t.need).?;
    const offer_id: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    var offer: contract_mod.Contract = .{ .id = offer_id, .kind = .garrison_duty, .employer_key = need.defender.faction_key, .enemy_key = "PER", .planet_key = need.planet_key, .terms = .{ .length_months = 12, .base_pay_month = 100_000 }, .offer_hq = gs.seat(), .conflict_id = t.need, .side = .defender };
    {
        const posted = try positionOpposition(&gs, t.need, .defender, gs.clock.day_index);
        offer.setOpposition(posted.enemy_key, posted.force);
    }
    try gs.contract_offers.append(gs.allocator(), offer);
    try beatSeedForTest(&gs, day, &movesStrikeForTest);
    const log = gs.event_log.items.len;
    try advanceOnForTest(&gs, day);
    const strike = gs.conflicts.get(t.child).?.strike_force.?;
    try std.testing.expect(strike.lances != offer.enemy_lances);
    const garrison = gs.contracts.get(t.contract).?;
    try std.testing.expectEqual(strike.lances, garrison.enemy_lances);
    try std.testing.expectEqual(strike.lance_bv, garrison.enemy_lance_bv);
    var lines: usize = 0;
    for (gs.event_log.items[log..]) |*e| lines += @intFromBool(e.contract == t.contract and std.mem.indexOf(u8, e.text, "[opposition] ") != null);
    try std.testing.expectEqual(@as(usize, 1), lines);
    // The board keeps its snapshot; acceptance takes today's.
    const posted = for (gs.contract_offers.items) |o| {
        if (o.id == offer_id) break o;
    } else unreachable;
    try std.testing.expectEqualDeep(offer, posted);
    try validate(&gs);
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = offer_id, .company = bravo } });
    const taken = gs.contracts.get(offer_id).?;
    try std.testing.expectEqual(strike.lances, taken.enemy_lances);
    try std.testing.expectEqual(strike.lance_bv, taken.enemy_lance_bv);
    try validate(&gs);
}

test "a beat a presence hears is one [politics] line and one notable beat item naming its record, and out of reach neither, the beat happening alike" {
    // Decisions B7, G1, D11.
    var heard = GameState.init(std.testing.allocator, .{ .seed = 94006 });
    defer heard.deinit();
    var unheard = GameState.init(std.testing.allocator, .{ .seed = 94006 });
    defer unheard.deinit();
    const id = try beatWarForTest(&heard);
    _ = try beatWarForTest(&unheard);
    unheard.hqs.getPtr(unheard.seat()).?.planet_key = "tharkad";
    const day = heard.conflicts.get(id).?.next_beat_day.?;
    for ([_]*GameState{ &heard, &unheard }) |g| try advanceOnForTest(g, day);
    const hb = heard.conflict_beats.items;
    const ub = unheard.conflict_beats.items;
    try std.testing.expectEqual(@as(usize, 1), hb.len);
    try std.testing.expectEqual(@as(usize, 1), ub.len);
    try std.testing.expectEqualStrings(hb[0].template_key, ub[0].template_key);
    try std.testing.expectEqualStrings(hb[0].text, ub[0].text);
    try std.testing.expectEqualSlices(u8, &heard.rng.encode(.politics), &unheard.rng.encode(.politics));
    try std.testing.expectEqualDeep(heard.conflicts.get(id).?, unheard.conflicts.get(id).?);
    try std.testing.expectEqual(@as(usize, 1), heard.news_items.count());
    const item = heard.news_items.values()[0];
    try std.testing.expectEqual(news_dom.NewsKind.beat, item.kind);
    try std.testing.expectEqual(@as(?u32, 1), item.beat);
    try std.testing.expectEqual(news_dom.Severity.notable, news_dom.severity(item.kind));
    try std.testing.expectEqual(@as(?u32, day), news_dom.day(&item, .{ .conflict = heard.conflicts.getPtr(id).? }, hb));
    try std.testing.expectEqualStrings(hb[0].text, item.text);
    try std.testing.expectEqual(@as(usize, 1), politicsLinesForTest(&heard));
    try std.testing.expectEqualStrings(item.text, politicsSentenceForTest(&heard.event_log.items[heard.event_log.items.len - 1]));
    try std.testing.expectEqual(@as(usize, 0), unheard.news_items.count());
    try std.testing.expectEqual(@as(usize, 0), politicsLinesForTest(&unheard));
    try news.validate(&heard);
    try news.validate(&unheard);
}

test "the loader refuses a malformed beat schedule or record, and a held offensive position whose opposition is not today's" {
    // Rule 47; decisions B2, B3, B5, B7.
    const pol = tuning.politics;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94007 });
    defer gs.deinit();
    const war = try beatWarForTest(&gs);
    const k = gs.conflicts.get(war).?;
    gs.clock.day_index = k.strike_day.?;
    const held = try heldPositionForTest(&gs, war, .aggressor, .active);
    try advanceOnForTest(&gs, k.next_beat_day.?);
    try std.testing.expectEqual(@as(usize, 1), gs.conflict_beats.items.len);
    try std.testing.expectEqual(@as(usize, 1), gs.news_items.count());
    try validate(&gs);
    try news.validate(&gs);
    const standing = for (gs.conflicts.values()) |*c| {
        if (c.family == .standing and c.outcome == null) break c.id;
    } else unreachable;
    const Case = enum { schedule_on_standing, schedule_at_strike, schedule_at_resolution, schedule_today, schedule_on_resolved, unknown_conflict, standing_conflict, not_a_beat_template, sequence_not_one, day_at_strike, day_at_resolution, day_after_today, gap_below_range, gap_above_range, out_of_order, empty_text, text_not_utf8, held_opposition, item_naming_no_record, item_twice, reference_on_another_kind };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var copy = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&copy);
        const c = copy.conflicts.getPtr(war).?;
        const b = &copy.conflict_beats.items[0];
        const today = copy.clock.day_index;
        var news_case = false;
        switch (case) {
            .schedule_on_standing => copy.conflicts.getPtr(standing).?.next_beat_day = today + 1,
            .schedule_at_strike => c.next_beat_day = c.strike_day,
            .schedule_at_resolution => c.next_beat_day = c.expires_day,
            .schedule_today => c.next_beat_day = today,
            .schedule_on_resolved => {
                copy.clock.day_index = c.expires_day.?;
                c.outcome = .defender_held;
                c.next_beat_day = c.expires_day.? - 1;
            },
            .unknown_conflict => b.conflict = @enumFromInt(copy.next_conflict_id + 5),
            .standing_conflict => b.conflict = standing,
            .not_a_beat_template => b.template_key = "border_grab",
            .sequence_not_one => b.seq = 2,
            .day_at_strike => b.day = c.strike_day.?,
            // A conflict resolved today whose record falls on its resolution
            // day, that day both a fighting length and a beat gap in range.
            .day_at_resolution => {
                const days = @max(pol.beat_gap_days_min, pol.fight_days_min);
                try std.testing.expect(days <= pol.beat_gap_days_max and days <= pol.fight_days_max);
                b.day = c.strike_day.? + days;
                c.expires_day = b.day;
                c.outcome = .defender_held;
                c.next_beat_day = null;
                copy.clock.day_index = b.day;
            },
            .day_after_today => b.day = today + 1,
            .gap_below_range => b.day = c.strike_day.? + pol.beat_gap_days_min - 1,
            // A record one day past the widest gap, before the resolution and
            // not after today, with no schedule to refuse instead.
            .gap_above_range => {
                b.day = c.strike_day.? + pol.beat_gap_days_max + 1;
                c.expires_day = b.day + 1;
                c.next_beat_day = null;
                copy.clock.day_index = b.day;
            },
            .out_of_order => try copy.conflict_beats.append(copy.allocator(), b.*),
            .empty_text => b.text = "",
            .text_not_utf8 => b.text = "\xff",
            .held_opposition => copy.contracts.getPtr(held).?.enemy_lances += 1,
            .item_naming_no_record => {
                copy.news_items.values()[0].beat = 2;
                news_case = true;
            },
            .item_twice => {
                var again = copy.news_items.values()[0];
                again.id = @enumFromInt(copy.next_news_id);
                copy.next_news_id += 1;
                try copy.news_items.put(copy.allocator(), again.id, again);
                news_case = true;
            },
            .reference_on_another_kind => {
                copy.news_items.values()[0].kind = .strike;
                news_case = true;
            },
        }
        if (news_case) {
            try validate(&copy);
            try std.testing.expectError(error.CorruptSave, news.validate(&copy));
        } else try std.testing.expectError(error.CorruptSave, validate(&copy));
    }
    // A schedule `beat_gap_days_min` to `beat_gap_days_max` days after the
    // strike loads, and one outside that range does not.
    var fresh = GameState.init(std.testing.allocator, .{ .seed = 94007 });
    defer fresh.deinit();
    const id = try beatWarForTest(&fresh);
    const f = fresh.conflicts.getPtr(id).?;
    f.expires_day = f.strike_day.? + pol.fight_days_max;
    fresh.clock.day_index = f.strike_day.? + 1;
    for ([_]struct { gap: u32, ok: bool }{ .{ .gap = pol.beat_gap_days_min, .ok = true }, .{ .gap = pol.beat_gap_days_max, .ok = true }, .{ .gap = pol.beat_gap_days_min - 1, .ok = false }, .{ .gap = pol.beat_gap_days_max + 1, .ok = false } }) |case| {
        f.next_beat_day = f.strike_day.? + case.gap;
        if (case.ok) try validate(&fresh) else try std.testing.expectError(error.CorruptSave, validate(&fresh));
    }
}

test "a beat day that moves forces, held contracts, log, notice, record and news changes nothing when any allocation fails, on a 15th and on a 1st, and the retry is the unfailed day" {
    // Rules 12, 17, 69: the beat is prepared before `commitDue`, and on a
    // 1st `rollbackDue` takes it back when `maintainStanding`, `runSchemes`,
    // `threatEmerges` or `intrigue.runMonthly` fails after it. A 1st's
    // intrigues may be news too; the beat makes one item.
    for ([_]u5{ 15, 1 }) |date_day| {
        errdefer std.debug.print("date day {d}\n", .{date_day});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 94008 });
        defer gs.deinit();
        const war = try beatWarForTest(&gs);
        const k = gs.conflicts.get(war).?;
        gs.clock.day_index = k.strike_day.?;
        _ = try heldPositionForTest(&gs, war, .aggressor, .active);
        _ = try heldPositionForTest(&gs, war, .defender, .active);
        gs.clock.day_index = k.next_beat_day.?;
        gs.clock.date = .{ .year = 3025, .month = 6, .day = date_day };
        const retried = try advanceWorldRetryHashForTest(&gs);
        try advanceWorld(&gs);
        try std.testing.expectEqual(digest.stateHash(&gs), retried);
        try std.testing.expectEqual(@as(usize, 1), gs.conflict_beats.items.len);
        var beat_items: usize = 0;
        for (gs.news_items.values()) |n| beat_items += @intFromBool(n.kind == .beat);
        try std.testing.expectEqual(@as(usize, 1), beat_items);
        try validate(&gs);
    }
}

test "the cause names the instigator, the target, the world and the sides" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73016 });
    defer gs.deinit();
    const id = try skyeConflictForTest(&gs, 1_000, 1_000);
    var c = gs.conflicts.get(id).?;
    const text = try causeText(std.testing.allocator, &gs, &c);
    defer std.testing.allocator.free(text);
    const ruler = gs.personages.get(c.defender.personage).?;
    try std.testing.expect(std.mem.startsWith(u8, text, "Janos Marik (Captain-General of the Free Worlds League) covets Skye"));
    try std.testing.expect(std.mem.indexOf(u8, text, ruler.last_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "(Steward of Skye)") != null);
    try std.testing.expect(table.markupSafe(text));
    try std.testing.expectError(error.OutOfMemory, causeText(std.testing.failing_allocator, &gs, &c));
    c.template_key = "nosuchtemplate";
    try std.testing.expectError(error.CorruptSave, causeText(std.testing.allocator, &gs, &c));
}
