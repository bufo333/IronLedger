//! The political world's progression (docs/p5d-conflict-world-design.md §C,
//! §E, §K "Progression is independent of the player"; P5d.1e, P5d.1f,
//! P5d.1g). `advanceWorld`, the markets-phase owner, moves due conflicts
//! through discovery, the strike and NPC-only resolution, each one news
//! when a presence hears it (`news.newsReach`), and on the 1st keeps every
//! hiring world's standing garrison or training need (`maintainStanding`)
//! and has `runSchemes` open new offensive conflicts from the
//! `political_events.zon` opening templates. Also the one cause formatter
//! and the load-time check every campaign's conflicts keep. A standing need
//! stands down only once no contract it backs runs; no other player state,
//! presence or visibility is an input to progression. The contract board
//! posts its positions from these conflicts (`contract_market.refresh`).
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
const logistics = @import("../econ/logistics.zig");
const personages = @import("personages.zig");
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
const max_people = personages.max_count;

comptime {
    std.debug.assert(world_count <= std.math.maxInt(u16));
    std.debug.assert(faction_count <= std.math.maxInt(u8));
    std.debug.assert(political_event.table.events.len <= std.math.maxInt(u16));
}

// Every build checks what the template table shows the player (rules 33,
// 58): each name and the literal text of each cause is markup-safe.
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
}

// ---------------------------------------------------------------- reading

/// What `runSchemes` reads of a campaign, resolved once per call so the
/// candidate scan is indexed: personages by their position in
/// `gs.personages`, worlds by `planet.catalog` position, factions by
/// `faction.table` position.
const Context = struct {
    gs: *const GameState,
    today: u32,
    people: []const personage.Personage,
    /// Per personage: its seat world and its faction.
    seat: [max_people]?u16,
    faction_of: [max_people]?u8,
    /// Per world: its ruler and its faction.
    ruler: [world_count]?u32,
    world_faction: [world_count]?u8,
    /// Worlds with an unresolved offensive conflict, and personages who
    /// instigated one; standing conflicts bar no scheme.
    contested: [world_count]bool,
    busy: [max_people]bool,
    /// Unresolved offensive conflicts.
    unresolved: usize,
    /// `personage.factionsHostile` between every pair.
    hostile: [faction_count][faction_count]bool,
    /// `beat[loser][winner]`: `winner` won a conflict against `loser`
    /// resolved within `recent_defeat_lookback_days`.
    beat: [faction_count][faction_count]bool,
    /// Factions with an `intelligence_chief` personage (decision E6).
    has_chief: [faction_count]bool,

    fn build(gs: *const GameState) error{CorruptSave}!Context {
        const people = gs.personages.values();
        if (people.len > max_people) return error.CorruptSave;
        var ctx: Context = .{
            .gs = gs,
            .today = gs.clock.day_index,
            .people = people,
            .seat = [_]?u16{null} ** max_people,
            .faction_of = [_]?u8{null} ** max_people,
            .ruler = [_]?u32{null} ** world_count,
            .world_faction = [_]?u8{null} ** world_count,
            .contested = [_]bool{false} ** world_count,
            .busy = [_]bool{false} ** max_people,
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
            if (p.role == .planetary_ruler) if (ctx.seat[pi]) |wi| {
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
/// plus the instigator's ambition. The one weight owner.
pub fn schemeWeight(row: *const Row, instigator: *const personage.Personage) u64 {
    return @as(u64, row.weight) * (1 + @as(u64, instigator.ambition));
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

/// The personages `id` holds `kind` toward, in relation order: a grudge
/// from `id`, or a symmetric relation from either end.
fn relatedTo(alloc: std.mem.Allocator, ctx: *const Context, id: types.PersonageId, kind: personage.RelationKind) error{OutOfMemory}![]u32 {
    var out: std.ArrayListUnmanaged(u32) = .empty;
    errdefer out.deinit(alloc);
    for (ctx.gs.personage_relations.items) |rel| {
        if (rel.kind != kind) continue;
        const other = if (rel.from == id) rel.to else if (kind.symmetric() and rel.to == id) rel.from else continue;
        try out.append(alloc, @intCast(ctx.gs.personages.getIndex(other) orelse continue));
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

/// Every candidate scheme, in personage order, then `opening` template-file
/// order, then catalogue order (§K step 3). A candidate's instigator meets
/// `instigatorEligible` and instigated no unresolved offensive conflict;
/// its target world has no unresolved offensive conflict, passes the
/// template's rule, and the aggressor's faction has a world to stage from.
/// `alloc` owns the result.
fn candidates(alloc: std.mem.Allocator, ctx: *const Context) error{OutOfMemory}![]Candidate {
    var out: std.ArrayListUnmanaged(Candidate) = .empty;
    errdefer out.deinit(alloc);
    for (ctx.people, 0..) |*p, pi| {
        if (ctx.busy[pi]) continue;
        for (political_event.table.events, 0..) |*row, ti| {
            if (row.family != .opening or !instigatorEligible(p, row)) continue;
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

/// The ids `runSchemes` opened, in draw order (rule 16).
pub const Opened = struct {
    ids: [tuning.politics.schemes_per_month]types.ConflictId = undefined,
    len: usize = 0,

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
///    with the world's security); and the strike force (`opfor.roll` for the
///    template's `strike_kind`).
/// A change to this order changes every campaign and needs a deliberate
/// re-pin. Nothing is logged: an opening is secret (§A). Validates and
/// prepares everything before the first mutation (rules 12, 16), so on
/// `OutOfMemory` or `CorruptSave` (a broken reference, or an id counter
/// that cannot hold the new ids) the campaign is unchanged.
pub fn runSchemes(gs: *GameState) error{ OutOfMemory, CorruptSave }!Opened {
    const ctx = try Context.build(gs);
    const scratch = gs.scratch();
    const pool = try candidates(scratch, &ctx);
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

    var opened: Opened = .{};
    for (planned[0..n]) |c| {
        gs.conflicts.putAssumeCapacity(c.id, c);
        opened.ids[opened.len] = c.id;
        opened.len += 1;
    }
    gs.next_conflict_id += @intCast(n);
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng.prngs[@intFromEnum(rng_mod.Stream.politics)];
    return opened;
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
    };
}

// ---------------------------------------------------------------- progression

/// The public days a due step falls on are the news kinds (§K "Evaluation").
const DueKind = news_dom.NewsKind;

/// One due transition, prepared: its news (the `[politics]` line and the
/// item, both null when no presence hears it; decision G1), and for a
/// resolution the drawn outcome and the prepared world-state move.
const DueStep = struct {
    index: usize,
    kind: DueKind,
    log: ?state_mod.LogEntry,
    news: ?news_dom.NewsItem,
    outcome: conflict.Outcome = .defender_held,
    world: world_state.PreparedWorldAdjust = undefined,
    /// The world's state before `commitDue` moved it; null when it had no row.
    prior_world: ?world_state_dom.WorldState = null,
};

/// Today's due transitions, every fallible step done (log and item text,
/// log, news and world-state room, the news ids, the resolution draws on a
/// copy of `.politics`).
const PreparedDue = struct {
    steps: []DueStep,
    politics: std.Random.DefaultPrng,
    prior_politics: std.Random.DefaultPrng,
    log_len: usize,
    /// News items the steps carry; they take the ids from `prior_next_news_id`.
    news_count: u32,
    prior_next_news_id: u32,

    fn deinit(self: *const PreparedDue, gs: *GameState) void {
        gs.scratch().free(self.steps);
    }
};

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
/// every unresolved conflict whose `discovery_day`, `strike_day` or
/// `expires_day` is today, in id order. At `expires_day` the conflict
/// resolves NPC-only (§C resolution; decision E4): one `.politics` draw
/// below its chance (`resolutionChanceBp`, the companies on station on
/// each side counted) is the aggressor's win, and the world moves by
/// `world_state.conflictWorldDelta` (one `[world]` line).
/// Each step that a presence hears (`news.newsReach`, at the day's start)
/// is news (§K "News"; decision G1): one `[politics]` line and one news
/// item, both carrying the step's sentence, the items taking the next
/// `NewsId`s in step order. A step no presence hears logs no `[politics]`
/// line and makes no item; it still happens. Reach draws nothing. Changes
/// nothing but log, news, world-state and arena room. `CorruptSave` for a
/// broken reference, or a news counter that is 0 or cannot hold the new
/// ids.
fn prepareDue(gs: *GameState) error{ OutOfMemory, CorruptSave }!PreparedDue {
    const today = gs.clock.day_index;
    if (gs.next_news_id == 0) return error.CorruptSave;
    var count: usize = 0;
    var resolutions: usize = 0;
    for (gs.conflicts.values()) |*c| {
        if (c.outcome != null or c.family == .standing) continue;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        if (c.discovery_day == today or o.strike_day == today or o.expires_day == today) count += 1;
        if (o.expires_day == today) resolutions += 1;
    }
    const steps = try gs.scratch().alloc(DueStep, count);
    errdefer gs.scratch().free(steps);
    try gs.reserveLog(count + resolutions);
    try gs.world_states.ensureUnusedCapacity(gs.allocator(), resolutions);
    try gs.news_items.ensureUnusedCapacity(gs.allocator(), count);
    var text = std.heap.ArenaAllocator.init(gs.scratch());
    defer text.deinit();
    const ta = text.allocator();

    var rng = gs.rng;
    const r = rng.random(.politics);
    var at: usize = 0;
    var news_count: u32 = 0;
    for (gs.conflicts.values(), 0..) |*c, index| {
        if (c.outcome != null or c.family == .standing) continue;
        const o = conflict.offense(c) orelse return error.CorruptSave;
        const world = (planet.find(c.planet_key) orelse return error.CorruptSave).name;
        const aggressor = (faction.find(o.aggressor.faction_key) orelse return error.CorruptSave).name;
        const defender = (faction.find(c.defender.faction_key) orelse return error.CorruptSave).name;
        var step: DueStep = undefined;
        var sentence: []const u8 = undefined;
        if (c.discovery_day == today) {
            step = .{ .index = index, .kind = .discovery, .log = null, .news = null };
            sentence = try std.fmt.allocPrint(ta, "{s} learns of a threat to {s}: {s}", .{ defender, world, try causeText(ta, gs, c) });
        } else if (o.strike_day == today) {
            step = .{ .index = index, .kind = .strike, .log = null, .news = null };
            sentence = try std.fmt.allocPrint(ta, "fighting begins on {s}: {s} against {s}", .{ world, aggressor, defender });
        } else if (o.expires_day == today) {
            const row = political_event.find(c.template_key) orelse return error.CorruptSave;
            const won = r.uintLessThan(u32, @intCast(types.full_bp)) < try resolutionChanceBp(gs, ta, c, o, today);
            const outcome: conflict.Outcome = if (won) .aggressor_won else .defender_held;
            step = .{
                .index = index,
                .kind = .resolution,
                .log = null,
                .news = null,
                .outcome = outcome,
                .world = try world_state.prepareWorldAdjust(gs, c.planet_key, world_state.conflictWorldDelta(outcome), row.name),
            };
            sentence = if (won)
                try std.fmt.allocPrint(ta, "{s} takes {s} from {s}", .{ aggressor, world, defender })
            else
                try std.fmt.allocPrint(ta, "{s} holds {s} against {s}", .{ defender, world, aggressor });
        } else continue;
        if (try news.newsReach(gs, c.planet_key)) |reach| {
            const id = @as(u64, gs.next_news_id) + news_count;
            if (id >= std.math.maxInt(u32)) return error.CorruptSave;
            step.log = try gs.prepareLog(.politics, .{}, "[politics] {s}", .{sentence});
            step.news = .{
                .id = @enumFromInt(@as(u32, @intCast(id))),
                .kind = step.kind,
                .conflict = c.id,
                .reach_from = reach.from,
                .reach_from_planet_key = try gs.allocator().dupe(u8, reach.from_planet_key),
                .text = try gs.allocator().dupe(u8, sentence),
            };
            news_count += 1;
        }
        steps[at] = step;
        at += 1;
    }
    std.debug.assert(at == count);
    return .{
        .steps = steps,
        .politics = rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
        .prior_politics = gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)],
        .log_len = gs.event_log.items.len,
        .news_count = news_count,
        .prior_next_news_id = gs.next_news_id,
    };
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
        if (s.log) |entry| gs.commitLog(entry);
        if (s.news) |item| gs.news_items.putAssumeCapacity(item.id, item);
    }
    gs.next_news_id += due.news_count;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = due.politics;
}

/// Undo a `commitDue` (rule 12's rollback guard): the outcomes, each
/// world's prior state (a row the commit added is removed again, last
/// first), the news items and their counter, the log and the `.politics`
/// stream.
fn rollbackDue(gs: *GameState, due: *const PreparedDue) void {
    var i = due.steps.len;
    while (i > 0) {
        i -= 1;
        const s = &due.steps[i];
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
/// the month the standing needs (`maintainStanding`) and `runSchemes`. The
/// merc companies' hires and movements follow it in the same phase
/// (`merc_contracts.runDaily`). Progression reads no player
/// state, presence or visibility but the contracts a standing need backs;
/// presence decides only which steps are also news (`news.newsReach`).
/// News never stops time (decision D11). Failure-atomic: an error leaves
/// the campaign as it was (rules 12, 17).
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
    _ = runSchemes(gs) catch |err| {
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
///    (`faction.hires`) and that have a planetary ruler are shuffled on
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
    for (people, 0..) |*p, pi| if (p.role == .planetary_ruler) {
        if (worldIndex(p.seat_planet_key)) |wi| ruler[wi] = @intCast(pi);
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

/// A conflict's cause sentence (rule 28: the one cause formatter): its
/// template's `cause` with `{instigator}` and `{target}` as each
/// personage's name and title ("Katrina Steiner (Archon of the Lyran
/// Commonwealth)"), `{world}` as the world's name and `{aggressor}` and
/// `{defender}` as the sides' faction names. The target is the defender's
/// personage; on a standing conflict that is the ruler who instigated it.
/// Plain text, not escaped and not stored; `alloc` owns it. `CorruptSave`
/// when the template, a personage, its title, the world or a faction does
/// not resolve, or `{aggressor}` names a standing conflict's missing side.
pub fn causeText(alloc: std.mem.Allocator, gs: *const GameState, c: *const Conflict) CauseError![]const u8 {
    const row = political_event.find(c.template_key) orelse return error.CorruptSave;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var parts = political_event.CauseParts.init(row.cause);
    while (parts.next() catch return error.CorruptSave) |part| switch (part) {
        .text => |t| try out.appendSlice(alloc, t),
        .placeholder => |ph| switch (ph) {
            .instigator => try appendPersonage(alloc, &out, gs, c.instigator),
            .target => try appendPersonage(alloc, &out, gs, c.defender.personage),
            .world => try out.appendSlice(alloc, (planet.find(c.planet_key) orelse return error.CorruptSave).name),
            .aggressor => {
                const aggressor = c.aggressor orelse return error.CorruptSave;
                try out.appendSlice(alloc, (faction.find(aggressor.faction_key) orelse return error.CorruptSave).name);
            },
            .defender => try out.appendSlice(alloc, (faction.find(c.defender.faction_key) orelse return error.CorruptSave).name),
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
/// standing conflict on its world. An offensive conflict is refused for a
/// template other than an `opening` row, a missing aggressor-side part
/// (`conflict.offense`), or a `stood_down` outcome. Then every offer's and
/// contract's backer (`validateBacker`).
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
    }
    // Every outfit's contracts: integrity validation sees every owner.
    for (gs.contracts.values()) |*c| try validateBacker(gs, c, .contract);
    for (gs.contract_offers.items) |*c| try validateBacker(gs, c, .offer);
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
        if (p.role == .planetary_ruler and std.mem.eql(u8, p.seat_planet_key, target.key)) ruler = p.id;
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
    const ctx = try Context.build(&gs);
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
    const before = try Context.build(&gs);
    const found = borderRulerForTest(&before);
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&before, found.pi, found.wi));
    // The world's faction held a world against the instigator's faction.
    const p = before.people[found.pi];
    const victor_world = &planet.catalog[found.wi];
    var c = conflictForTest(&gs, p.id, before.people[before.ruler[found.wi].?].id, victor_world.key, 0, 1_000, 1_000);
    gs.clock.day_index = c.expires_day.?;
    c.outcome = .defender_held;
    try gs.conflicts.put(gs.allocator(), c.id, c);
    const after = try Context.build(&gs);
    try std.testing.expectEqual(after.ruler[found.wi].?, recentVictorWorld(&after, found.pi, found.wi).?);
    // The defeat was the instigator's own attack: a win by the world's
    // faction, not a loss, never admits it the other way round.
    const victor_pi = after.ruler[found.wi].?;
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&after, victor_pi, before.seat[found.pi].?));
    // Past the lookback the defeat is forgotten.
    gs.clock.day_index = c.expires_day.? + tuning.politics.recent_defeat_lookback_days + 1;
    const later = try Context.build(&gs);
    try std.testing.expectEqual(@as(?u32, null), recentVictorWorld(&later, found.pi, found.wi));
}

test "grudge_seat and rival_seat admit the related personage's seat and refuse every other world" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73003 });
    defer gs.deinit();
    try createdForTest(&gs);
    const scratch = std.testing.allocator;
    for ([_]personage.RelationKind{ .grudge, .rival }) |kind| {
        const ctx = try Context.build(&gs);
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
    const ctx = try Context.build(&gs);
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
    const seat = (try Context.build(&gs)).seat[pi].?;
    rel.weight = tuning.politics.secession_loyalty_max;
    var ctx = try Context.build(&gs);
    try std.testing.expectEqual(@as(u32, @intCast(pi)), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), seat).?);
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), (@as(usize, seat) + 1) % world_count));
    rel.weight = tuning.politics.secession_loyalty_max + 1;
    ctx = try Context.build(&gs);
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, liegeOf(&ctx, rel.from), seat));
    try std.testing.expectEqual(@as(?u32, null), ownSeat(&ctx, pi, null, seat));
    // The sides: the liege attacks and the instigator defends its seat.
    rel.weight = tuning.politics.secession_loyalty_max;
    ctx = try Context.build(&gs);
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
    const ctx = try Context.build(&gs);
    const pool = try candidates(std.testing.allocator, &ctx);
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
        try std.testing.expectEqual(@as(?u32, day), news_dom.day(&item, &gs.conflicts.get(id).?));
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

test "two campaigns on one seed with their HQs on different worlds hold the same political world and the same merc company hires and movements, and their news differs" {
    // Rule 71 and §K "Progression is independent of the player": presence
    // decides only who hears. The merc companies' hires and movements
    // follow the political world in the same phase
    // (`merc_contracts.runDaily`) and read no player presence either.
    var a = GameState.init(std.testing.allocator, .{ .seed = 73021 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 73021 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    a.hqs.getPtr(a.seat()).?.planet_key = "skye";
    b.hqs.getPtr(b.seat()).?.planet_key = "tharkad";
    // Two years: long enough for defender hires and an escalation, which
    // only a company that can arrive before the resolution answers.
    for (0..24) |_| {
        for ([_]*GameState{ &a, &b }) |g| {
            g.clock.advance();
            try advanceWorld(g);
            try merc_contracts.runDaily(g);
            while (g.clock.date.day != 1) {
                g.clock.advance();
                try advanceWorld(g);
                try merc_contracts.runDaily(g);
            }
        }
    }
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
    inline for (.{ "personages", "conflicts", "world_states" }) |field| {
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

test "a campaign whose player holds an accepted, unfought position in a conflict and its twin that holds none hire the same merc companies, draw the same escalations and keep the same political world and .politics stream" {
    // §K "Progression is independent of the player"; decision D14: the
    // player's acceptance is never an input to a hire or an escalation.
    var a = GameState.init(std.testing.allocator, .{ .seed = 73021 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 73021 });
    defer b.deinit();
    try createdForTest(&a);
    try createdForTest(&b);
    a.hqs.getPtr(a.seat()).?.planet_key = "skye";
    b.hqs.getPtr(b.seat()).?.planet_key = "skye";
    var held: ?types.ConflictId = null;
    // Two years, as the presence twin's.
    for (0..24) |_| {
        for ([_]*GameState{ &a, &b }) |g| {
            g.clock.advance();
            try advanceWorld(g);
            try merc_contracts.runDaily(g);
            while (g.clock.date.day != 1) {
                g.clock.advance();
                try advanceWorld(g);
                try merc_contracts.runDaily(g);
            }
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
    inline for (.{ "personages", "conflicts", "world_states" }) |field| {
        var ha = std.hash.Wyhash.init(0);
        var hb = std.hash.Wyhash.init(0);
        digest.update(&ha, @field(a, field));
        digest.update(&hb, @field(b, field));
        try std.testing.expectEqual(ha.final(), hb.final());
    }
    try std.testing.expectEqualSlices(u8, &a.rng.encode(.politics), &b.rng.encode(.politics));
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
    const hire: contract_mod.Contract = .{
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
