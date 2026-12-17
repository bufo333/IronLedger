//! Rival company rule owners: generation, recurrence, standing mutation,
//! delta owners, and attachment (P4i, P4 operations design §§3,5).
//! No MekHQ counterpart (P4 operations design §§3,5).
//! Rule 5 / queries leaf: this module does NOT import queries.zig.

const std = @import("std");
const types = @import("../domain/types.zig");
const rival_mod = @import("../domain/rival.zig");
const arc_mod = @import("../domain/arc.zig");
const operation_mod = @import("../domain/operation.zig");
const contract_mod = @import("../domain/contract.zig");
const rng_mod = @import("rng.zig");
const person_gen = @import("../gen/person_gen.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const merc_company_mod = @import("../domain/merc_company.zig");
const merc_band = @import("../domain/merc_band.zig");
const chassis_mod = @import("../domain/chassis.zig");
const force = @import("../domain/force.zig");
const unit = @import("../domain/unit.zig");
const tuning = @import("../domain/tuning.zig").t;
const readiness = @import("readiness.zig");
const hq_mod = @import("../domain/hq.zig");
const planet = @import("../domain/planet.zig");
const hq_ops = @import("hq_ops.zig");
const held_hulls = @import("held_hulls.zig");
const contract_market = @import("contract_market.zig");
const sites = @import("sites.zig");
const posture = @import("posture.zig");
const part_mod = @import("../domain/part.zig");
const treasury = @import("treasury.zig");
const merc_contracts = @import("merc_contracts.zig");
const operations = @import("operations.zig");
const autoresolve_mod = @import("../domain/autoresolve.zig");

/// Generate rival names and identity using the `.rivals` RNG stream (rule 57).
/// Deterministic per seed; drawing does not perturb `.actors`, `.battle`, or `.generation`.
pub fn generateRival(gs: *GameState, archetype_key: []const u8, faction_key: []const u8, id_for: types.RivalId) !rival_mod.Rival {
    const archetype = rival_mod.find(archetype_key) orelse return error.UnknownArchetype;
    const r = gs.rng.random(.rivals);
    const first = person_gen.names.first[r.uintLessThan(usize, person_gen.names.first.len)];
    const last = person_gen.names.last[r.uintLessThan(usize, person_gen.names.last.len)];
    const side = std.meta.stringToEnum(rival_mod.FactionSide, archetype.faction_side) orelse .employer;
    const doctrine = std.meta.stringToEnum(rival_mod.RivalDoctrine, archetype.doctrine) orelse .cautious;
    const unit_name = try std.fmt.allocPrint(gs.allocator(), "{s} {s}", .{ last, archetype.unit_noun });
    return .{
        .id = id_for,
        .archetype_key = archetype_key,
        .commander_first = first,
        .commander_last = last,
        .unit_name = unit_name,
        .faction_key = faction_key,
        .side = side,
        .doctrine = doctrine,
        .contract = .none,
        .standing = 0,
        .encounters = 1,
        .last_cause = "",
        .last_cause_day = 0,
        .recurring = false,
    };
}

/// Look for a prior rival with the same (faction, archetype) whose contract is
/// closed. Returns the prior rival with the highest id (most recently introduced),
/// so recurrence carries forward the most recent accumulated history.
pub fn priorRival(gs: *GameState, faction_key: []const u8, archetype_key: []const u8) ?*rival_mod.Rival {
    var best: ?*rival_mod.Rival = null;
    var best_id: u32 = 0;
    var it = gs.rivals.iterator();
    while (it.next()) |entry| {
        const rv = entry.value_ptr;
        if (!std.mem.eql(u8, rv.faction_key, faction_key)) continue;
        if (!std.mem.eql(u8, rv.archetype_key, archetype_key)) continue;
        // The prior rival's contract must be closed (not active).
        if (rv.contract != .none) {
            const c = gs.contracts.getPtr(rv.contract);
            if (c != null and c.?.isRunning()) continue; // still active — not eligible
        }
        const id = @intFromEnum(rv.id);
        if (best == null or id > best_id) {
            best = rv;
            best_id = id;
        }
    }
    return best;
}

/// Single named owner for standing → status (rule 20).
/// Thresholds: standing ≤ −40 → hostile; ≥ 40 → allied; else active. // TUNE
pub fn statusFor(standing: i16) rival_mod.RivalStatus {
    if (standing <= -40) return .hostile; // TUNE
    if (standing >= 40) return .allied; // TUNE
    return .active;
}

/// The root company force of a merc company (ARCHITECTURE.md §5
/// "Ownership"): the `.company` force of its outfit with no parent, which
/// every campaign company holds from its founding, dissolved ones included.
/// Null for an id no force names. The one lookup of it: no id is stored on
/// the company. Pure.
pub fn mercCompanyForce(gs: *const GameState, id: types.MercCompanyId) ?types.ForceId {
    for (gs.forces.values()) |*f| {
        if (f.parent == .none and f.echelon == .company and ownedByMercCompany(f.outfit, id)) return f.id;
    }
    return null;
}

/// The base HQ of merc company `id` (docs/p5d-conflict-world-design.md P3,
/// R6b): the first HQ of its outfit in insertion order, which every
/// campaign company holds from its founding, dissolved ones included, and
/// the only record of where it is based and what cash it holds (its
/// `funds`). Null for an id no HQ names; callers treat that as `CorruptSave`
/// (rule 1), never as a default base. Pure.
pub fn mercCompanyBaseHq(gs: *const GameState, id: types.MercCompanyId) ?types.HqId {
    for (gs.hqs.values()) |*h| {
        if (ownedByMercCompany(h.outfit, id)) return h.id;
    }
    return null;
}

/// Merc company `id`'s base HQ (`mercCompanyBaseHq`); `CorruptSave` when it
/// holds none. Reads only; the caller may write through the pointer.
pub fn mercCompanyBase(gs: *const GameState, id: types.MercCompanyId) error{CorruptSave}!*hq_mod.Hq {
    const hq_id = mercCompanyBaseHq(gs, id) orelse return error.CorruptSave;
    return gs.hqs.getPtr(hq_id).?;
}

/// Merc company `id`'s base world: its base HQ's world
/// (`mercCompanyBase`; docs/p5d-conflict-world-design.md §L1, R6b).
/// `CorruptSave` when it holds no HQ or the HQ's world is no catalog world
/// (rule 1). Pure.
pub fn mercCompanyBaseWorld(gs: *const GameState, id: types.MercCompanyId) error{CorruptSave}!*const planet.Planet {
    return planet.find((try mercCompanyBase(gs, id)).planet_key) orelse error.CorruptSave;
}

/// The world merc company `id` stands on today
/// (docs/p5d-conflict-world-design.md §A "location_planet_key", "NPC
/// company location and travel"): its root company force's
/// (`posture.companyWorld`), the player's position rule, so the destination
/// en route, the contract's world on station, and its base world on the
/// road home or at home. `CorruptSave` when it has no root force or that
/// rule names no catalog world (rule 1). Pure.
pub fn mercCompanyCurrentWorld(gs: *GameState, id: types.MercCompanyId) error{CorruptSave}!*const planet.Planet {
    const root = mercCompanyForce(gs, id) orelse return error.CorruptSave;
    const key = posture.companyWorld(gs, root) orelse return error.CorruptSave;
    return planet.find(key) orelse error.CorruptSave;
}

/// The merc company that recruits a player person resigning on the world
/// keyed `world_key` (docs/p5d-conflict-world-design.md §L's added rule,
/// decisions CR1-CR5): the lowest-id undissolved company whose base
/// world (`mercCompanyBaseWorld`) or current world
/// (`mercCompanyCurrentWorld`, so the destination en route) is that world;
/// null when none is. Every undissolved company is checked, so one with no
/// base HQ or root force is `CorruptSave` (rule 1). Reads only, no RNG.
pub fn recruitingCompanyOn(gs: *GameState, world_key: []const u8) error{CorruptSave}!?types.MercCompanyId {
    var recruiter: ?types.MercCompanyId = null;
    for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, company| {
        if (company.dissolved_day != 0) continue;
        const based = std.mem.eql(u8, (try mercCompanyBaseWorld(gs, id)).key, world_key);
        const present = std.mem.eql(u8, (try mercCompanyCurrentWorld(gs, id)).key, world_key);
        if (!based and !present) continue;
        if (recruiter == null or @intFromEnum(id) < @intFromEnum(recruiter.?)) recruiter = id;
    }
    return recruiter;
}

/// Merc company `id` is out on its own contract, in transit or on station
/// (`GameState.deploymentContract` of its root company force;
/// docs/p5d-conflict-world-design.md §D, R11b-D8): its one commitment,
/// which keeps it from another hire (`merc_contracts.hireCandidate`). No
/// rival naming it commits it. False for an id with no root force. Pure.
pub fn mercCompanyOnContract(gs: *GameState, id: types.MercCompanyId) bool {
    const root = mercCompanyForce(gs, id) orelse return false;
    return gs.deploymentContract(root) != null;
}

/// A new merc company's base world (docs/p5d-conflict-world-design.md §L1
/// "drawn at seed on `.rivals`"): one `.rivals` draw of a world of
/// `faction_key`, weighted by industry in catalog order
/// (`planet.weightedPickByFaction`, the starter HQ's rule). Null only when
/// the faction has no world; callers treat that as `CorruptSave`, never a
/// default world (rule 1).
pub fn drawMercCompanyBase(rng: *rng_mod.Rng, faction_key: []const u8) ?*const planet.Planet {
    return planet.weightedPickByFaction(rng, .rivals, faction_key);
}

/// Whether a merc company can muster on `day`
/// (docs/p5d-conflict-world-design.md §A "ready_day"): its ready day has
/// come. Pure.
pub fn mercCompanyReadyOn(company: merc_company_mod.MercCompany, day: u32) bool {
    return company.ready_day <= day;
}

/// A loaded campaign's merc companies keep the ready-day invariant their
/// producers keep (rule 47; docs/p5d-conflict-world-design.md §L1): no
/// `ready_day` before its `founded_day`, else `CorruptSave`.
pub fn validateMercCompanyReadyDays(gs: *const GameState) error{CorruptSave}!void {
    for (gs.merc_companies.values()) |company| {
        if (company.ready_day < company.founded_day) return error.CorruptSave;
    }
}

/// Merc company `id`'s cash: its base HQ's `funds`
/// (docs/p5d-conflict-world-design.md R6b-D4), the cash the solvency rule
/// reads for its outfit (`treasury.outfitCash`). Every NPC buy and
/// black-market draw reads it. `CorruptSave` when the company holds no HQ.
/// Pure.
pub fn mercCompanyFunds(gs: *const GameState, id: types.MercCompanyId) error{CorruptSave}!types.CBills {
    return (try mercCompanyBase(gs, id)).funds;
}

/// Single owner of merc company `id`'s monthly bill
/// (docs/p5d-conflict-world-design.md §L principle 3, R12-D1): what the
/// player's owners bill its outfit for the same assets, its payroll at the
/// full rate (`treasury.monthlyPayroll`), its hulls' monthly bills, wrecks
/// and benched hulls included (`treasury.monthlyHullUpkeep`), and its base
/// HQ's upkeep (`treasury.monthlyHqUpkeep`). It holds no loan, supply link,
/// artillery or courier, so nothing else is billed. Reads only its own
/// people, units and HQ. `CorruptSave` when it holds no HQ. Pure.
pub fn mercCompanyMonthlyBill(gs: *GameState, id: types.MercCompanyId) error{CorruptSave}!types.CBills {
    _ = try mercCompanyBase(gs, id);
    const outfit: types.Outfit = .{ .merc_company = id };
    return treasury.monthlyPayroll(gs, outfit) + treasury.monthlyHullUpkeep(gs, outfit) + treasury.monthlyHqUpkeep(gs, outfit);
}

/// Single owner of merc company `id`'s reserve floor
/// (docs/p5d-conflict-world-design.md R13-D2): `npc_reserve_months` of its
/// monthly bill (`mercCompanyMonthlyBill`), as it stands. Every NPC hull buy,
/// line, vehicle, fighter and upgrade alike, keeps its base HQ's funds at or
/// above it (`mercCompanyHullPick`, `merc_growth.upgradePick`); repairs, bay
/// work and parts are recovery and spend within funds alone (§L9). Promotion
/// asks for it too. `CorruptSave` when the company holds no HQ. Pure.
pub fn mercCompanyReserveFloor(gs: *GameState, id: types.MercCompanyId) error{CorruptSave}!types.CBills {
    return @as(types.CBills, tuning.generation.npc_reserve_months) * try mercCompanyMonthlyBill(gs, id);
}

/// Charge merc company `id` `amount` (≥ 0) for its field work: one debit
/// of its base HQ's `funds` at the full rate, with no ledger row and no
/// commander multiplier, which are the player's
/// (docs/p5d-conflict-world-design.md R6b-D4, R7-D1). The funds may go
/// below zero, as a player HQ's may. `CorruptSave` when the company holds no
/// HQ, before any change.
pub fn chargeMercCompanyFunds(gs: *GameState, id: types.MercCompanyId, amount: types.CBills) error{CorruptSave}!void {
    std.debug.assert(amount >= 0);
    (try mercCompanyBase(gs, id)).funds -= amount;
}

/// Pay merc company `id` `amount` (≥ 0) of its contract's money: one credit
/// of its base HQ's `funds`, with no ledger row and no line, which are the
/// player's (docs/p5d-conflict-world-design.md R11b-D4, R11b-D9).
/// `CorruptSave` when the company holds no HQ, before any change.
pub fn creditMercCompanyFunds(gs: *GameState, id: types.MercCompanyId, amount: types.CBills) error{CorruptSave}!void {
    std.debug.assert(amount >= 0);
    (try mercCompanyBase(gs, id)).funds += amount;
}

/// The order a merc company's techs take the damage in the night after a
/// fight, from its doctrine (docs/p5d-conflict-world-design.md R7-D2): the
/// aggressive and the opportunist get their heaviest guns back first, the
/// cautious and the honorable save the hull nearest loss, and the
/// attritional keep the whole line in shape. Pure.
pub fn mercCompanyRepairOrder(doctrine: merc_company_mod.RivalDoctrine) types.RepairOrder {
    return switch (doctrine) {
        .aggressive, .opportunist => .heaviest_first,
        .cautious, .honorable => .worst_first,
        .attritional => .spread,
    };
}

/// The standing order a merc company's line fights under, from its doctrine
/// (docs/p5d-conflict-world-design.md §L principle 5, decision W2): the ROE
/// is ARCHITECTURE.md §7's withdrawal threshold as a standing order, so the
/// aggressive and the honorable hold their ground, the cautious and the
/// opportunist pull back from a fight going badly, and the attritional fight
/// at standard. An integrated employer's override is `battle.effectiveRoe`'s,
/// not this. Pure.
pub fn mercCompanyStandingRoe(doctrine: merc_company_mod.RivalDoctrine) force.Roe {
    return switch (doctrine) {
        .aggressive, .honorable => .hold,
        .attritional => .standard,
        .cautious, .opportunist => .cautious,
    };
}

/// The base HQ merc company `id` of `band` is founded with
/// (docs/p5d-conflict-world-design.md P3, P7, R6b-D1): on `world`, at the
/// band's `base_tier` with `merc_band.baseFacilities`, named `"<world>
/// <Tier> HQ"` and charged the tier's upkeep as the player's HQ is
/// (`founding.createCommanderAt`), holding `funds`, with no project, stock
/// or staff, owned by `id`. Its storage is allocated in `alloc`; its id is
/// `.none` until `GameState.commitHq` gives it one. Seeding, founding and
/// the schema v83 migration build every NPC base HQ here.
pub fn prepareMercCompanyBaseHq(alloc: std.mem.Allocator, id: types.MercCompanyId, band: *const merc_band.Band, world: *const planet.Planet, funds: types.CBills) !hq_mod.Hq {
    const tier_word: []const u8 = switch (band.base_tier) {
        .field => "Field",
        .regional => "Regional",
        .brigade => "Brigade",
    };
    var hq: hq_mod.Hq = .{
        .id = .none,
        .name = try std.fmt.allocPrint(alloc, "{s} {s} HQ", .{ world.name, tier_word }),
        .tier = band.base_tier,
        .planet_key = world.key,
        .monthly_upkeep = band.base_tier.monthlyUpkeep(),
        .funds = funds,
        .outfit = .{ .merc_company = id },
    };
    try hq.facilities.appendSlice(alloc, &merc_band.baseFacilities(band));
    return hq;
}

/// Give merc company `id` a base HQ (`prepareMercCompanyBaseHq` at its band,
/// the replacement band when it names none) on the world keyed `world_key`
/// holding `funds`, under the next HQ id, and return that id. For tests
/// that build companies by hand.
pub fn giveMercCompanyBaseForTest(gs: *GameState, id: types.MercCompanyId, world_key: []const u8, funds: types.CBills) !types.HqId {
    const record = gs.merc_companies.get(id) orelse return error.TestUnexpectedResult;
    const band = merc_band.find(record.band_key) orelse merc_band.replacementBand();
    const world = planet.find(world_key) orelse return error.TestUnexpectedResult;
    const hq = try prepareMercCompanyBaseHq(gs.allocator(), id, band, world, funds);
    try gs.checkNextHqId();
    try gs.hqs.ensureUnusedCapacity(gs.allocator(), 1);
    return gs.commitHq(hq);
}

/// A merc company named `unit_name` under the next merc company id, based
/// on the world keyed `world_key` (`giveMercCompanyBaseForTest`, no funds)
/// with its root company force at home there and no units. Returns its id.
/// Tests only.
pub fn basedMercCompanyForTest(gs: *GameState, unit_name: []const u8, world_key: []const u8) !types.MercCompanyId {
    std.debug.assert(@import("builtin").is_test);
    const id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .unit_name = unit_name, .faction_key = "LC", .band_key = "band_1_2" });
    _ = try giveMercCompanyBaseForTest(gs, id, world_key, 0);
    const root = try gs.createForce(unit_name, .company, .none);
    gs.force(root).?.outfit = .{ .merc_company = id };
    return id;
}

/// `outfit` is merc company `id`'s.
pub fn ownedByMercCompany(outfit: types.Outfit, id: types.MercCompanyId) bool {
    return switch (outfit) {
        .player => false,
        .merc_company => |owner| owner == id,
    };
}

/// Merc company `id`'s hulls in campaign unit order, the order its draws
/// see them, into `alloc`. For tests.
pub fn mercCompanyHullsForTest(gs: *const GameState, alloc: std.mem.Allocator, id: types.MercCompanyId) ![]types.HullInstanceId {
    var hulls: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    for (gs.units.values()) |u| if (ownedByMercCompany(u.outfit, id)) try hulls.append(alloc, u.hull_instance_id);
    return hulls.toOwnedSlice(alloc);
}

/// Give merc company `id` its skeleton when it has none
/// (`toe.npcCompanySkeleton` at its band, the replacement band when it
/// names none), then one pristine `.ready` unit per hull of `hulls`, in
/// order, placed as the producers place them, each seated with a fit crew
/// member of the company (`unit.crewRoleFor`, regular skills, no draw).
/// Every hull is a stored hull instance. For tests that build companies by
/// hand.
pub fn giveMercCompanyHullsForTest(gs: *GameState, id: types.MercCompanyId, hulls: []const types.HullInstanceId) !void {
    const toe = @import("toe.zig");
    const company = mercCompanyForce(gs, id) orelse blk: {
        const record = gs.merc_companies.get(id) orelse return error.TestUnexpectedResult;
        const band = merc_band.find(record.band_key) orelse merc_band.replacementBand();
        var specs: [toe.max_npc_skeleton_forces]GameState.ForceSpec = undefined;
        const forces = try gs.prepareForceBatch(gs.allocator(), toe.npcCompanySkeleton(&specs, 0, id, record.unit_name, band));
        gs.commitForceBatch(forces);
        break :blk forces.forces[0].id;
    };
    for (hulls) |hull| {
        const hull_record = gs.hull_instances.get(hull) orelse return error.TestUnexpectedResult;
        const units = try gs.prepareUnitBatch(gs.allocator(), &.{hull_record.base_key});
        units.units[0].outfit = .{ .merc_company = id };
        units.units[0].hull_instance_id = hull;
        gs.commitUnitBatch(units);
        const uid = units.units[0].id;
        try toe.placeUnitInCompany(gs, uid, company);
        const crew = try gs.hirePerson("Test", "Crew", unit.crewRoleFor(gs.unit(uid).?.kind));
        gs.person(crew).?.outfit = .{ .merc_company = id };
        gs.person(crew).?.assigned_force = gs.unit(uid).?.force;
        gs.unit(uid).?.pilot = crew;
    }
}

/// Strike merc company `id`'s unit of `hull` off, as a destroyed drawn hull
/// leaves it. For tests.
pub fn takeMercCompanyHullForTest(gs: *GameState, id: types.MercCompanyId, hull: types.HullInstanceId) !void {
    for (gs.units.values()) |u| if (ownedByMercCompany(u.outfit, id) and u.hull_instance_id == hull) {
        gs.removeUnit(u.id);
        return;
    };
    return error.TestUnexpectedResult;
}

/// A merc company's unit counts toward its fighting strength today: it is
/// operational by the player's crewed test (`readiness.unitOperational`: it
/// stands in the line and its pilot is available;
/// docs/p5d-conflict-world-design.md R5b). Every hull it owns has arrived,
/// because its every buy is the player's zero-day delivery to its base
/// (R6b-D3). Fieldable BV, the fieldable counts and the battle draw read it.
pub fn countsTowardStrength(gs: *GameState, u: *const unit.Unit) bool {
    return readiness.unitOperational(gs, u);
}

/// Single named owner: sum of chassis BV over a merc company's units that
/// count toward its strength today (`countsTowardStrength`: crewed and
/// fit) (docs/p3c-economy-design.md §4, §8.G;
/// docs/p5d-conflict-world-design.md §L1, R5b; rule 20/24). 0 for an id
/// that owns no unit. Pure, no allocation, no I/O.
pub fn mercCompanyFieldableBv(gs: *GameState, id: types.MercCompanyId) i64 {
    var total: i64 = 0;
    for (gs.units.values()) |*u| {
        if (!ownedByMercCompany(u.outfit, id) or !countsTowardStrength(gs, u)) continue;
        const ch = chassis_mod.find(u.chassis_key) orelse continue;
        total += @as(i64, ch.bv);
    }
    return total;
}

/// Single owner of "is merc company `id` under strength today" (rule 20):
/// the crewed meks it can field today (`mercCompanyFieldableCounts`) fall
/// short of its band's line (`mercCompanyUnderstrength`; its crewed,
/// fieldable meks reach `merc_band.lineTarget`, §L1, §L8, D23, R5b), or
/// its `band_key` names no band (rule 1). Vehicles and aerospace hulls add
/// BV but never fill the line. The hire's strength test
/// (`merc_contracts.hireCandidate`); the leaderboard, the detail sheet and
/// the Operations rival row show it (docs/p5d-conflict-world-design.md
/// R5b-D3). It decides no battle: who fights is who is present
/// (`merc_contracts.forcesPresent`). An id with no company, or a company
/// with no units, counts as under strength. Pure.
pub fn mercCompanyBelowLine(gs: *GameState, id: types.MercCompanyId) bool {
    const mc = gs.merc_companies.getPtr(id) orelse return true;
    const band = merc_band.find(mc.band_key) orelse return true;
    return mercCompanyUnderstrength(band, mercCompanyFieldableCounts(gs, id));
}

/// Single owner of "is a merc company of `band` with `counts` below its line"
/// (rule 20/3): its active meks fall short of `merc_band.lineTarget`
/// (docs/p5d-conflict-world-design.md §L8, D23). Vehicles and
/// aerospace hulls never count toward it. The strength test
/// (`mercCompanyBelowLine`) and the mek purchase target read this one
/// test; it keeps no company and folds none. Pure.
pub fn mercCompanyUnderstrength(band: *const merc_band.Band, counts: MercHullCounts) bool {
    return counts.meks < merc_band.lineTarget(band);
}

/// A merc company's hulls that count toward its strength, by procurement
/// kind.
pub const MercHullCounts = struct {
    meks: usize = 0,
    vehicles: usize = 0,
    aerospace: usize = 0,

    /// Count one hull of `kind`; kinds outside procurement are ignored.
    pub fn add(self: *MercHullCounts, kind: unit.UnitKind) void {
        switch (kind) {
            .mek => self.meks += 1,
            .vehicle => self.vehicles += 1,
            .aerospace => self.aerospace += 1,
            else => {},
        }
    }
};

/// Count a merc company's owned hulls by chassis kind, crewed or not: each
/// unit that stands in the line (`Unit.standsInLine`), is on the bench
/// (`Unit.inShop`) or is a wreck the company keeps (`mercCompanyKeepsWreck`;
/// docs/p5d-conflict-world-design.md R8-D4). The procurement need reads
/// owned hulls, so a hull waiting for a crew or coming back from the bay
/// fills its slot and is not bought twice. Other kinds and unknown chassis are not counted; an
/// id that owns no unit counts zero. Pure.
pub fn mercCompanyHullCounts(gs: *GameState, id: types.MercCompanyId) MercHullCounts {
    var counts: MercHullCounts = .{};
    for (gs.units.values()) |*u| {
        if (!ownedByMercCompany(u.outfit, id)) continue;
        if (!u.standsInLine() and !u.inShop() and !(u.status == .destroyed and mercCompanyKeepsWreck(gs, u))) continue;
        const chassis = chassis_mod.find(u.chassis_key) orelse continue;
        counts.add(chassis.kind);
    }
    return counts;
}

/// Single owner of "does a merc company keep this wreck for its bay"
/// (docs/p5d-conflict-world-design.md R8-D3; rule 20): a `.destroyed` unit
/// of its with a bay job, or one whose depot HQ (`hq_ops.depotHqFor`)
/// supports structural repair, that is not `hq_ops.beyondEconomicalRepair`
/// (scrap included), and whose every component `hq_ops.depotNeeds` lists is
/// on hand at that HQ, coming there (`hq_ops.comingToHq`) or fabricable
/// there (`hq_ops.canFabricate`), counted per key. Every other wreck is
/// written off by its depot pass (`mercCompanyDepotPass`). False for a unit
/// that is no wreck. Pure.
pub fn mercCompanyKeepsWreck(gs: *GameState, u: *const unit.Unit) bool {
    if (u.status != .destroyed) return false;
    if (hq_ops.hasJobForUnit(gs, u.id)) return true;
    const hq_id = hq_ops.depotHqFor(gs, u);
    const hq = gs.hqs.getPtr(hq_id) orelse return false;
    if (!hq.supportsStructuralRepair()) return false;
    if (hq_ops.beyondEconomicalRepair(gs, u)) return false;
    var buf: [hq_ops.max_depot_needs]hq_ops.DepotNeed = undefined;
    const needs = hq_ops.depotNeedsBuf(u, &buf);
    for (needs, 0..) |n, i| {
        if (hq_ops.canFabricate(gs, hq_id, n.component)) continue;
        var wanted: u32 = 0;
        for (needs[0 .. i + 1]) |m| wanted += @intFromBool(std.mem.eql(u8, m.component, n.component));
        if (gs.stockCount(.{ .hq = hq_id }, n.component) + hq_ops.comingToHq(gs, hq_id, n.component) < wanted) return false;
    }
    return true;
}

/// Merc company `id`'s weekly depot pass at its base HQ's mek bay, after its
/// weekly repairs (docs/p5d-conflict-world-design.md R8, §L principle 5):
/// the NPC policy for what the player decides by hand, worked by the
/// player's bay owners. In campaign unit order, each wreck with no bay job
/// that it does not keep (`mercCompanyKeepsWreck`) is stripped into the
/// base warehouse (`held_hulls.prepareStrip` / `commitStrip`, quiet) and its
/// hull finalized (`GameState.finalizeDestroyedWreck`; R8-D3); then each
/// kept wreck whose components are on hand (`hq_ops.depotShortfall`) is
/// queued (`hq_ops.queueDepotRepair`); then each short line of the base's
/// components ledger (`hq_ops.componentDemand`), in ledger order, that its
/// bay may make (`hq_ops.canFabricate`) is fabricated (`hq_ops.fabricate`)
/// for its shortfall, at most `tuning.market.fab_max_qty`, when the funds
/// cover the quote (`hq_ops.fabricationCost`), else it waits for the next
/// pass (R8-D2). Draws no RNG; each step prepares before it mutates.
/// `CorruptSave` when the company holds no base HQ.
pub fn mercCompanyDepotPass(gs: *GameState, id: types.MercCompanyId) !void {
    const base = mercCompanyBaseHq(gs, id) orelse return error.CorruptSave;
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const scratch = arena.allocator();

    var wrecks: std.ArrayListUnmanaged(types.UnitId) = .empty;
    for (gs.units.values()) |*u| {
        if (ownedByMercCompany(u.outfit, id) and u.status == .destroyed and !hq_ops.hasJobForUnit(gs, u.id)) try wrecks.append(scratch, u.id);
    }
    for (wrecks.items) |uid| {
        const u = gs.unit(uid).?;
        if (mercCompanyKeepsWreck(gs, u)) continue;
        const hull = u.hull_instance_id;
        held_hulls.commitStrip(gs, try held_hulls.prepareStrip(gs, uid, hq_ops.depotHqFor(gs, u)));
        gs.finalizeDestroyedWreck(hull, gs.clock.day_index);
    }
    for (wrecks.items) |uid| {
        const u = gs.unit(uid) orelse continue; // written off above
        if (hq_ops.depotShortfall(gs, u) != null) continue;
        _ = hq_ops.queueDepotRepair(gs, uid) catch |err| switch (err) {
            // A job that cannot start yet waits for the next pass.
            error.UnknownUnit, error.NoHq, error.NoBay, error.MissingComponents, error.WrittenOff => false,
            error.OutOfMemory => return err,
        };
    }
    for (try hq_ops.componentDemand(scratch, gs, base, null)) |line| {
        if (line.short == 0 or !hq_ops.canFabricate(gs, base, line.key)) continue;
        const quantity = @min(line.short, tuning.market.fab_max_qty);
        const quote = hq_ops.fabricationCost(gs, .{ .merc_company = id }, line.key, quantity) orelse continue;
        if (try mercCompanyFunds(gs, id) < quote) continue;
        try hq_ops.fabricate(gs, base, line.key, quantity);
    }
}

/// Single owner of which board listing merc company `id` buys a part of `key`
/// from (docs/p5d-conflict-world-design.md R9b-D2, §L principle 5): of the
/// ordinary `.part` listings of `key` its base HQ's board shows on `day`
/// (`contract_market.listingOnHqBoard`), available by then, whose quote
/// (`contract_market.listingPrice`) its funds (`mercCompanyFunds`) cover, the
/// cheapest, ties in board order. A black-market part is never its, since its
/// base has no fence. Returns the listing's index into `gs.market_listings`,
/// null when none qualifies. `CorruptSave` when it holds no base HQ. Pure.
pub fn mercCompanyPartListing(gs: *const GameState, id: types.MercCompanyId, key: []const u8, day: u32) error{CorruptSave}!?usize {
    const board = contract_market.hqBoard(gs, mercCompanyBaseHq(gs, id) orelse return error.CorruptSave).?;
    const funds = try mercCompanyFunds(gs, id);
    var pick: ?usize = null;
    var pick_price: types.CBills = 0;
    for (gs.market_listings.items, 0..) |listing, i| {
        if (listing.kind != .part or listing.black_market or listing.available_after > day) continue;
        if (!std.mem.eql(u8, listing.item_key, key)) continue;
        if (!contract_market.listingOnHqBoard(gs, listing, board, day)) continue;
        const price = contract_market.listingPrice(gs, listing, board.outfit);
        if (price > funds) continue;
        // Strictly cheaper only, so a tie keeps the earlier listing.
        if (pick == null or price < pick_price) {
            pick = i;
            pick_price = price;
        }
    }
    return pick;
}

/// The ledgers a merc company's parts pass works, in order
/// (docs/p5d-conflict-world-design.md R9b-D2, R13-D7).
const PartsLedger = enum { components, spares, armor };

/// The stock key a unit's armour patch takes (the weekly repair pass's one
/// ton per patch, `maintenance.runWeeklyRepairs`).
const armor_key = "armor";

/// Single owner of merc company `id`'s armour line at its base HQ
/// (docs/p5d-conflict-world-design.md R13-D7, R9b-D1; rule 27), the NPC
/// policy beside the player's ledgers, which list no unit armour: need is one
/// ton of `"armor"`, the weekly patch's one, for each unit of its outfit
/// whose spare site is its base (`hq_ops.spareSiteFor`), that is not a
/// `.destroyed` wreck and stands below full armour; on hand is the base's
/// stock (`GameState.stockCount`), coming the orders bound there
/// (`hq_ops.comingToSite`), short what they leave. Its parts pass buys for it
/// (`mercCompanyPartsPass`) and its repair state reads it
/// (`mercCompanyRepairState`). `CorruptSave` when the company holds no base
/// HQ. Pure.
pub fn mercCompanyArmorDemand(gs: *GameState, id: types.MercCompanyId) error{CorruptSave}!hq_ops.ComponentLine {
    const site: types.Site = .{ .hq = mercCompanyBaseHq(gs, id) orelse return error.CorruptSave };
    var need: u32 = 0;
    for (gs.units.values()) |*u| {
        if (!ownedByMercCompany(u.outfit, id) or u.status == .destroyed or u.armor_pct >= 100) continue;
        if (!std.meta.eql(hq_ops.spareSiteFor(gs, u), site)) continue;
        need += 1;
    }
    const on_hand = gs.stockCount(site, armor_key);
    const coming = hq_ops.comingToSite(gs, site, armor_key);
    return .{ .key = armor_key, .need = need, .on_hand = on_hand, .coming = coming, .short = need -| (on_hand +| coming) };
}

/// Merc company `id`'s weekly parts pass at its base HQ, after its depot pass
/// (docs/p5d-conflict-world-design.md R9b, R9b-D1–D3, R13-D7, §L principle
/// 5): the NPC policy for what the player buys by hand, worked by the
/// player's owners. It reads its base's components ledger
/// (`hq_ops.componentDemand`), then its spares ledger (`hq_ops.spareDemand`),
/// then its armour line (`mercCompanyArmorDemand`), and works each short line
/// of a catalogue key in that order. On hand and coming count in-flight orders
/// and fabrication jobs, so a covered line places nothing. A line buys off its
/// own board one unit at a time (`contract_market.buyListing` at the base)
/// while short and a listing qualifies (`mercCompanyPartListing`), then orders
/// the rest from the catalogue (`sites.orderPart` to the base), clamped to the
/// base's room for the key (`sites.orderRoom`). A line its funds or room
/// cannot cover and an order whose roll finds no source (`InsufficientTreasury`,
/// `StorageFull`, an unsourced result) wait for the next pass; every other
/// error propagates (rule 18). Recovery spends within funds alone, below the
/// reserve floor (R13-D2). Board buys draw nothing and an order's roll draws on
/// `.rivals`; every payment is one quiet debit of the base's funds (R6b-D4,
/// R9-D4). Each buy and order prepares before it mutates. `CorruptSave` when
/// the company holds no base HQ.
pub fn mercCompanyPartsPass(gs: *GameState, id: types.MercCompanyId) !void {
    const base = mercCompanyBaseHq(gs, id) orelse return error.CorruptSave;
    const site: types.Site = .{ .hq = base };
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const scratch = arena.allocator();
    for (std.enums.values(PartsLedger)) |which| {
        const ledger = switch (which) {
            .components => try hq_ops.componentDemand(scratch, gs, base, null),
            .spares => try hq_ops.spareDemand(scratch, gs, site),
            .armor => try scratch.dupe(hq_ops.ComponentLine, &.{try mercCompanyArmorDemand(gs, id)}),
        };
        for (ledger) |line| {
            if (line.short == 0 or part_mod.find(line.key) == null) continue;
            var short = line.short;
            while (short > 0) : (short -= 1) {
                const index = (try mercCompanyPartListing(gs, id, line.key, gs.clock.day_index)) orelse break;
                _ = try contract_market.buyListing(gs, index, site);
            }
            // A base already over its capacity has no room (`orderRoom`).
            const quantity = @min(short, sites.orderRoom(gs, site, line.key) orelse 0);
            if (quantity == 0) continue;
            _ = sites.orderPart(gs, line.key, quantity, site) catch |err| switch (err) {
                // The line waits for the next pass.
                error.InsufficientTreasury, error.StorageFull => continue,
                else => return err,
            };
        }
    }
}

/// Where a merc company's repairs stand (`mercCompanyRepairState`).
pub const RepairState = enum {
    /// Nothing of its needs work.
    whole,
    /// Something needs work and every part it needs is on hand or coming.
    repairing,
    /// Something needs work and a part it needs is neither on hand nor
    /// coming: the waiting cause (docs/p5d-conflict-world-design.md §L9,
    /// R13-D8).
    awaiting_parts,
};

/// Single owner of merc company `id`'s repair state
/// (docs/p5d-conflict-world-design.md §L9, R13-D7, R13-D8; rule 20):
/// `whole` when none of its units has a slot whose condition is not `ok`,
/// armour below full, a `.destroyed` status, a bench status (`Unit.inShop`)
/// or a bay job (`hq_ops.hasJobForUnit`); otherwise `awaiting_parts` when a
/// line of its base HQ's components ledger (`hq_ops.componentDemand`), spares
/// ledger (`hq_ops.spareDemand`) or armour line (`mercCompanyArmorDemand`)
/// is short, else `repairing`. Its upgrades wait for `whole`
/// (`merc_growth.upgradePick`) and its sheet shows it. Ledger rows are
/// allocated in `alloc`. `CorruptSave` when the company holds no base HQ.
/// Changes nothing and draws nothing.
pub fn mercCompanyRepairState(alloc: std.mem.Allocator, gs: *GameState, id: types.MercCompanyId) !RepairState {
    const base = mercCompanyBaseHq(gs, id) orelse return error.CorruptSave;
    const needs_work = for (gs.units.values()) |*u| {
        if (ownedByMercCompany(u.outfit, id) and unitNeedsWork(gs, u)) break true;
    } else false;
    if (!needs_work) return .whole;
    for (try hq_ops.componentDemand(alloc, gs, base, null)) |line| if (line.short > 0) return .awaiting_parts;
    for (try hq_ops.spareDemand(alloc, gs, .{ .hq = base })) |line| if (line.short > 0) return .awaiting_parts;
    if ((try mercCompanyArmorDemand(gs, id)).short > 0) return .awaiting_parts;
    return .repairing;
}

/// A merc company's unit that keeps it from `whole` (`mercCompanyRepairState`).
fn unitNeedsWork(gs: *GameState, u: *const unit.Unit) bool {
    if (u.status == .destroyed or u.inShop() or u.armor_pct < 100) return true;
    if (hq_ops.hasJobForUnit(gs, u.id)) return true;
    for (u.slots.items) |slot| if (slot.condition != .ok) return true;
    return false;
}

/// Count a merc company's units that count toward its strength today
/// (`countsTowardStrength`: crewed and fit; docs/p5d-conflict-world-design.md
/// R5b), by chassis kind. The strength test (`mercCompanyBelowLine`) reads
/// it. Pure.
pub fn mercCompanyFieldableCounts(gs: *GameState, id: types.MercCompanyId) MercHullCounts {
    var counts: MercHullCounts = .{};
    for (gs.units.values()) |*u| {
        if (!ownedByMercCompany(u.outfit, id) or !countsTowardStrength(gs, u)) continue;
        const chassis = chassis_mod.find(u.chassis_key) orelse continue;
        counts.add(chassis.kind);
    }
    return counts;
}

/// The band row of a merc company's `band_key`. Seeding, replacement and
/// loading always set a known key, so an unknown one is a broken state
/// invariant: `CorruptSave`, never a default band (rule 1).
pub fn mercCompanyBand(company: merc_company_mod.MercCompany) error{CorruptSave}!*const merc_band.Band {
    return merc_band.find(company.band_key) orelse error.CorruptSave;
}

/// Single owner of "is the line of a merc company of `band` with `counts`
/// full" (docs/p5d-conflict-world-design.md §L8, D23, R13-D5; rule 20): its
/// meks reach `merc_band.lineTarget`, or, in a band whose
/// `vehicles_fill_line` allows it, its meks and vehicles together do. Earned
/// air waits for it (`mercCompanyNeedsHull`). Pure.
pub fn mercCompanyLineFull(band: *const merc_band.Band, counts: MercHullCounts) bool {
    const line_target = merc_band.lineTarget(band);
    if (counts.meks >= line_target) return true;
    return band.vehicles_fill_line and counts.meks + counts.vehicles >= line_target;
}

/// Single owner of "does a merc company of `band` with `counts` still want a
/// hull of `kind`" (rule 20/3). Meks fill the band's `merc_band.lineTarget`;
/// vehicles fill line positions meks leave open only in a band whose
/// `vehicles_fill_line` allows it; fighters fill the band's earned air
/// (`merc_band.airTarget`) only once its line is full
/// (`mercCompanyLineFull`), so a company below its line never falls through
/// to a fighter; no other kind is procured. Fighters held beyond the band's
/// air are kept, never wanted. Targets: docs/p5d-conflict-world-design.md
/// §L8, D23 (line and mek), D26 and R13-D5 (earned air). Pure.
pub fn mercCompanyNeedsHull(band: *const merc_band.Band, counts: MercHullCounts, kind: unit.UnitKind) bool {
    const line_target = merc_band.lineTarget(band);
    return switch (kind) {
        .mek => mercCompanyUnderstrength(band, counts),
        .vehicle => band.vehicles_fill_line and counts.meks + counts.vehicles < line_target,
        .aerospace => mercCompanyLineFull(band, counts) and counts.aerospace < merc_band.airTarget(band),
        else => false,
    };
}

/// The kinds a merc company buys, in the order its policy wants them
/// (`mercCompanyHullPick`).
const hull_pick_order = [_]unit.UnitKind{ .mek, .vehicle, .aerospace };

/// Single owner of a merc company's hull-buying policy: which listings it may
/// buy next, the choice the player makes by hand
/// (docs/p5d-conflict-world-design.md §L principle 5, R9a, R9-D1;
/// docs/p2-conventional-combat-design.md §NPC Policy). The wanted kind is
/// the first of mek, vehicle, aerospace it still needs
/// (`mercCompanyNeedsHull` on `mercCompanyHullCounts`), falling through to
/// the next needed kind while no listing of the wanted one qualifies. A
/// candidate is a unit listing of a known chassis of that kind, available
/// on `day`, that its base HQ's board shows (`contract_market.listingOnHqBoard`:
/// its own lot, world-less faction surplus at its seat (with any
/// liquidation listing a v86 store saved before
/// docs/p5d-conflict-world-design.md R10 still holds), a dispersed
/// black-market listing on its own world), conventionally eligible
/// (`chassis.conventionalMarketEligible`) unless a mek, and whose quote
/// (`contract_market.listingPrice`) leaves its base HQ's funds at or above
/// its reserve floor (`mercCompanyReserveFloor`; R13-D2), a fighter's also
/// `npc_air_margin_cbills` above it (R13-D5). Returns the candidates' indices
/// into `gs.market_listings` in board order, from `alloc`; empty when it
/// needs nothing or nothing qualifies. Draws nothing and changes nothing.
/// `CorruptSave` for an unknown company or band or no base HQ.
pub fn mercCompanyHullPick(alloc: std.mem.Allocator, gs: *GameState, id: types.MercCompanyId, day: u32) ![]const usize {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    const band = try mercCompanyBand(company);
    const board = contract_market.hqBoard(gs, mercCompanyBaseHq(gs, id) orelse return error.CorruptSave).?;
    // What a buy may spend and still leave the floor.
    const above_floor = try mercCompanyFunds(gs, id) - try mercCompanyReserveFloor(gs, id);
    const counts = mercCompanyHullCounts(gs, id);
    var candidates: std.ArrayListUnmanaged(usize) = .empty;
    for (hull_pick_order) |kind| {
        if (!mercCompanyNeedsHull(band, counts, kind)) continue;
        const budget = if (kind == .aerospace) above_floor - tuning.generation.npc_air_margin_cbills else above_floor;
        for (gs.market_listings.items, 0..) |listing, i| {
            if (listing.kind != .unit or listing.available_after > day) continue;
            const chassis = chassis_mod.find(listing.item_key) orelse continue;
            if (chassis.kind != kind) continue;
            if (kind != .mek and !chassis_mod.conventionalMarketEligible(chassis, gs.clock.date.year)) continue;
            if (!contract_market.listingOnHqBoard(gs, listing, board, day)) continue;
            if (contract_market.listingPrice(gs, listing, board.outfit) > budget) continue;
            try candidates.append(alloc, i);
        }
        if (candidates.items.len > 0) break;
    }
    return candidates.toOwnedSlice(alloc);
}

/// Named outcome→delta owner for operation resolution (P4i, rule 20).
/// All values // TUNE.
pub fn outcomeRivalStandingDelta(band: operation_mod.OutcomeBand) i16 {
    return switch (band) {
        .decisive => 6, // TUNE
        .success => 3, // TUNE
        .partial => 0, // TUNE
        .setback => -3, // TUNE
        .failure => -6, // TUNE
        .none => 0,
    };
}

/// Named finale→delta owner for finale resolution (P4i, rule 20).
/// All values // TUNE.
pub fn finaleRivalStandingDelta(f: *const arc_mod.Finale) i16 {
    if (f.ends_contract) {
        // Collapse: the garrison fell — standing down.
        return -12; // TUNE
    }
    // Garrison held: standing up.
    return 10; // TUNE
}

/// Named engagement→delta owner for the rival met
/// (docs/p5d-conflict-world-design.md §D "Rival overlay", decision V2):
/// the operation scale (`outcomeRivalStandingDelta`) through the battle's
/// combat band (`operations.combatBand`), with the sign every standing
/// mover uses: the company's success raises it. A concession is a defeat
/// (decision V4). Pure.
pub fn engagementRivalStandingDelta(outcome: autoresolve_mod.Outcome) i16 {
    return outcomeRivalStandingDelta(operations.combatBand(outcome));
}

/// The rival met when contract `c`'s engagement is fought against merc
/// company `company` (docs/p5d-conflict-world-design.md §D "Rival
/// overlay", decision V1): the first rival in `c.rival_ids` order that is
/// enemy-side and names `company`, the link `instantiateRivals` made (K1)
/// read back; null for `.none`, a company no such rival names, and an
/// employer-side rival's link a save holds (K2), which is no rival met. A
/// rival of another contract is never returned. Pure.
pub fn opposingRival(gs: *const GameState, c: *const contract_mod.Contract, company: types.MercCompanyId) ?types.RivalId {
    if (company == .none) return null;
    for (c.rival_ids.items) |id| {
        const rv = gs.rivals.get(id) orelse continue;
        if (rv.side == .enemy and rv.merc_company_id == company) return id;
    }
    return null;
}

/// The prepared standing change from `adjustRival`: all fallible work is done
/// up front so the commit phase is infallible.
pub const PreparedRivalAdjust = struct {
    rival_id: types.RivalId,
    delta: i16,
    cause: []const u8, // duped into gs.allocator()
    log_text: []const u8, // duped into gs.allocator()
    day: u32,
};

/// PREPARE phase of `adjustRival`: duplicate the cause string and pre-format
/// the log line — both fallible. Returns a `PreparedRivalAdjust` whose commit
/// phase is infallible. The caller is responsible for the log-slot reservation
/// (gs.reserveLog(1)) before calling this.
/// The rival must exist (caller must check before calling; unreachable otherwise).
pub fn prepareAdjustRival(gs: *GameState, rival_id: types.RivalId, delta: i16, cause: []const u8) !PreparedRivalAdjust {
    const cause_dup = try gs.allocator().dupe(u8, cause);
    const rv = gs.rival(rival_id) orelse unreachable;
    var date_buf: [10]u8 = undefined;
    const log_text = try std.fmt.allocPrint(gs.allocator(), "{s} [rival] {s}: standing {d} — {s}", .{
        gs.clock.date.text(&date_buf),
        rv.unit_name,
        delta,
        cause,
    });
    return .{
        .rival_id = rival_id,
        .delta = delta,
        .cause = cause_dup,
        .log_text = log_text,
        .day = gs.clock.day_index,
    };
}

/// COMMIT phase of `adjustRival`: infallible. Apply the prepared delta, clamp,
/// recompute status (implicitly through standing), record cause, and write the
/// pre-reserved log slot.
pub fn commitAdjustRival(gs: *GameState, prepared: PreparedRivalAdjust) void {
    const rv = gs.rival(prepared.rival_id) orelse return; // validated in prepare
    const new_standing: i32 = @as(i32, rv.standing) + prepared.delta;
    rv.standing = @intCast(@min(@as(i32, rival_mod.rival_max), @max(@as(i32, rival_mod.rival_min), new_standing)));
    rv.last_cause = prepared.cause;
    rv.last_cause_day = prepared.day;
    gs.event_log.appendAssumeCapacity(.{
        .day = prepared.day,
        .category = .contract,
        .company = .none,
        .contract = if (rv.contract != .none) rv.contract else .none,
        .text = prepared.log_text,
    });
}

/// Single mutation owner: adjust a rival's standing and record the cause.
/// All fallible work (log reserve + string dup + pre-format) is in the PREPARE
/// phase so the caller's commit phase stays infallible (rules 7, 11-13).
/// Returns the PreparedRivalAdjust for use in the caller's commit.
/// The caller must call `commitAdjustRival` to apply.
pub fn adjustRival(gs: *GameState, rival_id: types.RivalId, delta: i16, cause: []const u8) !PreparedRivalAdjust {
    try gs.reserveLog(1);
    return prepareAdjustRival(gs, rival_id, delta, cause);
}

/// Maximum number of rivals that can be attached per arc (capacity ceiling).
const max_rivals_per_arc: usize = 16;

/// Attach rivals for all archetypes in the rival table that cover this arc's key.
/// Each rival is first checked for recurrence; if a prior rival of the same
/// (faction, archetype) is found on a closed contract, it is carried forward.
/// The overlay links each rival to the merc company it is, drawing none
/// (docs/p5d-conflict-world-design.md §D "Rival overlay", decision K1): the
/// k-th enemy-side rival, in archetype table order, names the k-th company
/// on station today on the side `c`'s position fights
/// (`merc_contracts.opposingSide`, `merc_contracts.forcesPresent`; none
/// when it fights no side); every other rival, employer-side ones
/// included, names none. The link is shown on the company sheet and the
/// rival row and read back as the rival met (`opposingRival`); it routes no
/// battle and commits no company. The `.rivals`
/// stream advances only by `generateRival`'s draws.
/// id_start is the CURRENT next_rival_id from the caller's snapshot; this
/// function assigns ids from id_start upward but does NOT advance the counter
/// — the caller's commit phase advances gs.next_rival_id (rules 7, 11-13).
/// Failure-atomic: on any error, neither c.rival_ids nor gs.rivals changes;
/// the caller restores the stream `generateRival` advanced.
pub fn instantiateRivals(gs: *GameState, c: *contract_mod.Contract, id_start: u32) !void {
    if (c.arc_key.len == 0) return;

    // Collect archetypes for this arc (stack-only; bounded at max_rivals_per_arc).
    var arch_keys: [max_rivals_per_arc][]const u8 = undefined;
    var arch_count: usize = 0;
    for (rival_mod.table.archetypes) |a| {
        if (arch_count >= max_rivals_per_arc) break;
        for (a.arcs) |arc_key| {
            if (std.mem.eql(u8, arc_key, c.arc_key)) {
                arch_keys[arch_count] = a.key;
                arch_count += 1;
                break;
            }
        }
    }
    if (arch_count == 0) return;

    const alloc = gs.allocator();
    // Read before the first draw, so a failure here advances no stream.
    const today = gs.clock.day_index;
    const present: []const merc_contracts.PresentForce = if (merc_contracts.opposingSide(gs, c, today)) |opposing|
        try merc_contracts.forcesPresent(gs, gs.scratch(), opposing.conflict, opposing.side, today)
    else
        &.{};
    defer gs.scratch().free(present);
    var enemy_rivals: usize = 0;
    // PREPARE: generate all rivals + reserve map capacity.
    // None of these steps mutate gs.rivals or c.rival_ids.
    var prepared: [max_rivals_per_arc]rival_mod.Rival = undefined;
    var prep_count: usize = 0;
    var next_id: u32 = id_start;
    for (arch_keys[0..arch_count]) |arch_key| {
        // Enemy-side archetypes belong to the enemy faction; all others to the employer.
        const arch = rival_mod.find(arch_key).?; // validated when collecting arch_keys above
        const side = std.meta.stringToEnum(rival_mod.FactionSide, arch.faction_side) orelse .employer;
        const faction_key = if (side == .enemy) c.enemy_key else c.employer_key;
        const id: types.RivalId = @enumFromInt(next_id);
        var rv: rival_mod.Rival = undefined;
        // Check recurrence: same (faction, archetype) on a closed contract.
        if (priorRival(gs, faction_key, arch_key)) |prior| {
            // Carry forward: same name and standing.
            rv = prior.*;
            rv.id = id;
            rv.contract = c.id;
            rv.recurring = true;
            rv.encounters += 1;
        } else {
            rv = try generateRival(gs, arch_key, faction_key, id);
            rv.contract = c.id;
            // encounters = 1 is set by generateRival
        }
        // A carried-forward rival's old link is replaced too.
        rv.merc_company_id = .none;
        if (side == .enemy) {
            if (enemy_rivals < present.len) rv.merc_company_id = present[enemy_rivals].company;
            enemy_rivals += 1;
        }
        prepared[prep_count] = rv;
        prep_count += 1;
        next_id += 1;
    }
    // Reserve map capacity before any mutation.
    try gs.rivals.ensureUnusedCapacity(alloc, prep_count);
    // Reserve rival_ids list capacity on the contract copy.
    try c.rival_ids.ensureUnusedCapacity(alloc, prep_count);

    // COMMIT: infallible from here.
    for (prepared[0..prep_count]) |rv| {
        gs.rivals.putAssumeCapacity(rv.id, rv);
        c.rival_ids.appendAssumeCapacity(rv.id);
    }
}

/// All rivals attached to this contract (by their ids stored on the contract).
/// Returns a caller-owned slice from the arena allocator.
pub fn attachedRivals(alloc: std.mem.Allocator, gs: *GameState, c: *const contract_mod.Contract) ![]rival_mod.Rival {
    var out: std.ArrayListUnmanaged(rival_mod.Rival) = .empty;
    for (c.rival_ids.items) |id| {
        if (gs.rival(id)) |rv| try out.append(alloc, rv.*);
    }
    return out.toOwnedSlice(alloc);
}

// ---- Tests -----------------------------------------------------------------

test "generateRival: deterministic per seed, and drawing it does not perturb .actors or .battle streams" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();

    // Sample several battle rolls before to get a reference.
    var ref_battle: std.ArrayListUnmanaged(u8) = .empty;
    defer ref_battle.deinit(std.testing.allocator);
    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs2.deinit();
    for (0..5) |_| try ref_battle.append(std.testing.allocator, gs2.rng.roll2d6(.battle));

    // Sample several actor rolls before to get a reference.
    var ref_actors: std.ArrayListUnmanaged(u8) = .empty;
    defer ref_actors.deinit(std.testing.allocator);
    for (0..5) |_| try ref_actors.append(std.testing.allocator, gs2.rng.roll2d6(.actors));

    // Generate rivals on gs (draws from .rivals stream).
    const id1: types.RivalId = @enumFromInt(1);
    const rv1 = try generateRival(&gs, "enemy_raiders", "DC", id1);
    const rv2 = try generateRival(&gs, "rival_garrison", "LC", @enumFromInt(2));
    try gs.commitRival(rv1);
    try gs.commitRival(rv2);

    // Battle stream must be unperturbed.
    for (ref_battle.items) |expected| {
        try std.testing.expectEqual(expected, gs.rng.roll2d6(.battle));
    }
    // Actors stream must be unperturbed.
    for (ref_actors.items) |expected| {
        try std.testing.expectEqual(expected, gs.rng.roll2d6(.actors));
    }

    // Same seed → same names (determinism).
    var gs3 = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs3.deinit();
    const b1 = try generateRival(&gs3, "enemy_raiders", "DC", id1);
    try std.testing.expectEqualStrings(rv1.commander_first, b1.commander_first);
    try std.testing.expectEqualStrings(rv1.commander_last, b1.commander_last);
}

test "statusFor: thresholds for representative standings" {
    const cases = [_]struct { standing: i16, expected: rival_mod.RivalStatus }{
        .{ .standing = -100, .expected = .hostile },
        .{ .standing = -40, .expected = .hostile },
        .{ .standing = -39, .expected = .active },
        .{ .standing = 0, .expected = .active },
        .{ .standing = 39, .expected = .active },
        .{ .standing = 40, .expected = .allied },
        .{ .standing = 100, .expected = .allied },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.expected, statusFor(c.standing));
    }
}

test "outcomeRivalStandingDelta and finaleRivalStandingDelta: monotonic TUNE invariants" {
    const ds = outcomeRivalStandingDelta(.decisive);
    const s = outcomeRivalStandingDelta(.success);
    const f = outcomeRivalStandingDelta(.failure);
    const setback = outcomeRivalStandingDelta(.setback);
    // Success directions: decisive ≥ success > 0
    try std.testing.expect(ds >= s);
    try std.testing.expect(s > 0);
    // Failure directions: failure < setback < 0
    try std.testing.expect(f < setback);
    try std.testing.expect(setback < 0);

    // Finale deltas.
    const held: arc_mod.Finale = .{ .key = "held", .name = "Held", .min_clock = 0, .ends_contract = false };
    const fell: arc_mod.Finale = .{ .key = "fell", .name = "Fell", .min_clock = 40, .ends_contract = true };
    try std.testing.expect(finaleRivalStandingDelta(&held) > 0);
    try std.testing.expect(finaleRivalStandingDelta(&fell) < 0);
}

test "adjustRival: clamps to +-100, records cause and day, recomputes status" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1 });
    defer gs.deinit();

    const id: types.RivalId = @enumFromInt(1);
    try gs.commitRival(.{
        .id = id,
        .archetype_key = "enemy_raiders",
        .unit_name = "Smith Raiders",
        .faction_key = "DC",
        .standing = 95,
    });

    const prep = try adjustRival(&gs, id, 20, "big_win");
    commitAdjustRival(&gs, prep);
    try std.testing.expectEqual(@as(i16, rival_mod.rival_max), gs.rival(id).?.standing); // clamped to 100
    try std.testing.expectEqualStrings("big_win", gs.rival(id).?.last_cause);
    try std.testing.expectEqual(gs.clock.day_index, gs.rival(id).?.last_cause_day);
    // Status matches statusFor(100) = allied.
    try std.testing.expectEqual(rival_mod.RivalStatus.allied, statusFor(gs.rival(id).?.standing));

    const prep2 = try adjustRival(&gs, id, -200, "collapse");
    commitAdjustRival(&gs, prep2);
    try std.testing.expectEqual(@as(i16, rival_mod.rival_min), gs.rival(id).?.standing); // clamped to -100
    // Status matches statusFor(-100) = hostile.
    try std.testing.expectEqual(rival_mod.RivalStatus.hostile, statusFor(gs.rival(id).?.standing));
}

test "priorRival: recurrence lookup — closed-contract-only, highest-id wins, faction and archetype must both match" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();

    const id1: types.RivalId = @enumFromInt(1);
    const rv1: rival_mod.Rival = .{
        .id = id1,
        .archetype_key = "enemy_raiders",
        .unit_name = "Test Raiders",
        .faction_key = "DC",
        .contract = .none, // no active contract
        .standing = 20,
    };
    try gs.commitRival(rv1);

    // Prior with same faction+archetype and no active contract should be found.
    const prior = priorRival(&gs, "DC", "enemy_raiders");
    try std.testing.expect(prior != null);
    try std.testing.expectEqual(@as(i16, 20), prior.?.standing);

    // Different faction → no match.
    try std.testing.expect(priorRival(&gs, "LC", "enemy_raiders") == null);
    // Different archetype → no match.
    try std.testing.expect(priorRival(&gs, "DC", "rival_garrison") == null);
}

test "priorRival: multi-prior returns the most-recently-introduced rival (highest id)" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8 });
    defer gs.deinit();

    for ([_]u32{ 1, 2, 3 }) |raw_id| {
        const rid: types.RivalId = @enumFromInt(raw_id);
        const rv: rival_mod.Rival = .{
            .id = rid,
            .archetype_key = "enemy_raiders",
            .unit_name = "Test Raiders",
            .faction_key = "DC",
            .contract = .none,
            .standing = @intCast(raw_id * 10),
        };
        try gs.commitRival(rv);
    }

    const prior = priorRival(&gs, "DC", "enemy_raiders");
    try std.testing.expect(prior != null);
    try std.testing.expectEqual(@as(types.RivalId, @enumFromInt(3)), prior.?.id);
    try std.testing.expectEqual(@as(i16, 30), prior.?.standing);
}

test "the rival met is the first enemy-side rival on the contract naming the company met; an employer-side link, an unnamed company and another contract's rival are none" {
    // docs/p5d-conflict-world-design.md §D "Rival overlay", decision V1.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5 });
    defer gs.deinit();
    const company = struct {
        fn id(n: u32) types.MercCompanyId {
            return @enumFromInt(n);
        }
    }.id;
    const rival = struct {
        fn id(n: u32) types.RivalId {
            return @enumFromInt(n);
        }
    }.id;
    var c = contract_mod.Contract{ .id = @enumFromInt(1), .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .kind = .garrison_duty, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } };
    var other = contract_mod.Contract{ .id = @enumFromInt(2), .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .kind = .garrison_duty, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } };
    // On `c`: two enemy-side rivals naming companies 1 and 2, a second
    // enemy-side one naming company 1 again, and an employer-side one
    // naming company 3 (a K2 link). On `other`: an enemy-side rival naming
    // company 4.
    for ([_]struct { rival: u32, side: rival_mod.FactionSide, company: u32, on: *contract_mod.Contract }{
        .{ .rival = 1, .side = .enemy, .company = 1, .on = &c },
        .{ .rival = 2, .side = .enemy, .company = 2, .on = &c },
        .{ .rival = 3, .side = .enemy, .company = 1, .on = &c },
        .{ .rival = 4, .side = .employer, .company = 3, .on = &c },
        .{ .rival = 5, .side = .enemy, .company = 4, .on = &other },
    }) |row| {
        try gs.rivals.put(gs.allocator(), rival(row.rival), .{ .id = rival(row.rival), .side = row.side, .merc_company_id = company(row.company), .contract = row.on.id });
        try row.on.rival_ids.append(gs.allocator(), rival(row.rival));
    }
    try std.testing.expectEqual(@as(?types.RivalId, rival(1)), opposingRival(&gs, &c, company(1)));
    try std.testing.expectEqual(@as(?types.RivalId, rival(2)), opposingRival(&gs, &c, company(2)));
    try std.testing.expectEqual(@as(?types.RivalId, null), opposingRival(&gs, &c, company(3)));
    try std.testing.expectEqual(@as(?types.RivalId, null), opposingRival(&gs, &c, company(4)));
    try std.testing.expectEqual(@as(?types.RivalId, null), opposingRival(&gs, &c, company(5)));
    try std.testing.expectEqual(@as(?types.RivalId, null), opposingRival(&gs, &c, .none));
    try std.testing.expectEqual(@as(?types.RivalId, rival(5)), opposingRival(&gs, &other, company(4)));
}

test "an engagement moves the rival met by the operation scale through its combat band: your success raises it" {
    // docs/p5d-conflict-world-design.md decision V2: no new number.
    const Outcome = autoresolve_mod.Outcome;
    for ([_]struct { Outcome, i16 }{ .{ .decisive_victory, 6 }, .{ .victory, 3 }, .{ .draw, 0 }, .{ .defeat, -3 }, .{ .rout, -6 } }) |case| {
        try std.testing.expectEqual(case[1], engagementRivalStandingDelta(case[0]));
        try std.testing.expectEqual(outcomeRivalStandingDelta(operations.combatBand(case[0])), engagementRivalStandingDelta(case[0]));
    }
}

test "instantiateRivals: enemy-side archetype gets enemy_key as faction_key" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    var c = contract_mod.Contract{
        .id = cid,
        .arc_key = "fracturing_garrison",
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .kind = .garrison_duty,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
    };

    try instantiateRivals(&gs, &c, 1);
    try std.testing.expect(gs.rivals.count() > 0);

    // At least one enemy-side rival must have faction_key == "DC".
    var found_enemy = false;
    var it = gs.rivals.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.value_ptr.faction_key, "DC")) {
            found_enemy = true;
            break;
        }
    }
    try std.testing.expect(found_enemy);

    // Every rival's faction_key must match its archetype's side.
    it = gs.rivals.iterator();
    while (it.next()) |entry| {
        const rv = entry.value_ptr;
        if (rv.side == .enemy) {
            try std.testing.expectEqualStrings("DC", rv.faction_key);
        } else {
            try std.testing.expectEqualStrings("LC", rv.faction_key);
        }
    }
}

test "instantiateRivals: failure-atomic under injected OOM" {
    var buf: [128]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var gs = GameState.init(fba.allocator(), .{ .seed = 2 });
    defer gs.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    var c = contract_mod.Contract{
        .id = cid,
        .arc_key = "fracturing_garrison",
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .kind = .garrison_duty,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
    };

    const before_count = gs.rivals.count();
    const before_next = gs.next_rival_id;

    const result = instantiateRivals(&gs, &c, gs.next_rival_id);
    _ = result catch {};
    // next_rival_id is NOT advanced by instantiateRivals — only the caller's commit does.
    try std.testing.expectEqual(before_next, gs.next_rival_id);
    if (result) |_| {
        // Success path is fine.
    } else |_| {
        try std.testing.expectEqual(before_count, gs.rivals.count());
    }
}

test "asset-safety: adjustRival and instantiateRivals never touch funds, forces, or units" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs.deinit();

    // Set up nonzero funds.
    gs.funds = 5_000_000;

    // Create a force with local_funds.
    const fid = try gs.createForce("Alpha", .company, .none);
    if (gs.forces.getPtr(fid)) |f| f.local_funds = 100_000;

    const initial_funds = gs.funds;
    const initial_forces = gs.forces.count();
    const initial_units = gs.units.count();
    const initial_hq_funds: i64 = blk: {
        var total: i64 = 0;
        var it = gs.hqs.iterator();
        while (it.next()) |e| total += e.value_ptr.funds;
        break :blk total;
    };

    // Set up a rival and adjust it.
    const rid: types.RivalId = @enumFromInt(1);
    const rv: rival_mod.Rival = .{
        .id = rid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Test Raiders",
        .faction_key = "DC",
        .standing = 0,
    };
    try gs.commitRival(rv);

    const prep = try adjustRival(&gs, rid, 10, "test_cause");
    commitAdjustRival(&gs, prep);

    // instantiateRivals on an arc contract.
    const cid: types.ContractId = @enumFromInt(1);
    var c = contract_mod.Contract{
        .id = cid,
        .arc_key = "fracturing_garrison",
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .kind = .garrison_duty,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
    };
    try instantiateRivals(&gs, &c, 2);

    // Asset safety: none of these must have changed.
    try std.testing.expectEqual(initial_funds, gs.funds);
    try std.testing.expectEqual(initial_forces, gs.forces.count());
    try std.testing.expectEqual(initial_units, gs.units.count());

    var hq_funds_after: i64 = 0;
    var it = gs.hqs.iterator();
    while (it.next()) |e| hq_funds_after += e.value_ptr.funds;
    try std.testing.expectEqual(initial_hq_funds, hq_funds_after);

    // Force local_funds unchanged.
    if (gs.forces.getPtr(fid)) |f| {
        try std.testing.expectEqual(@as(i64, 100_000), f.local_funds);
    }
}

/// An arc contract defending conflict `id` (`fracturing_garrison`: an
/// enemy-side, an employer-side and an enemy-side archetype, in table
/// order), posted today. Tests only.
fn defenderArcContractForTest(gs: *GameState, id: types.ConflictId) contract_mod.Contract {
    const k = gs.conflicts.get(id).?;
    return .{
        .id = @enumFromInt(gs.next_contract_id),
        .arc_key = "fracturing_garrison",
        .employer_key = k.defender.faction_key,
        .enemy_key = k.aggressor.?.faction_key,
        .planet_key = k.planet_key,
        .kind = .garrison_duty,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .conflict_id = id,
        .side = .defender,
    };
}

/// `gs`'s `.rivals` stream advanced by exactly `n` fresh rivals' name
/// draws (`generateRival`: a first name, then a last). Tests only.
fn rivalNameDrawsForTest(gs: *const GameState, n: usize) [rng_mod.Rng.state_len]u8 {
    var reference = gs.rng;
    for (0..n) |_| {
        const r = reference.random(.rivals);
        _ = r.uintLessThan(usize, person_gen.names.first.len);
        _ = r.uintLessThan(usize, person_gen.names.last.len);
    }
    return reference.encode(.rivals);
}

test "instantiateRivals draws no merc company: with none on station against the contract no rival is linked, every company is as it was, and the stream advances only by the names" {
    // docs/p5d-conflict-world-design.md direction 4, §D "Rival overlay".
    var gs = GameState.init(std.testing.allocator, .{ .seed = 11 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    try std.testing.expect(gs.merc_companies.count() >= 3);
    // A company on station on the contract's own side, another in transit
    // against it: neither is present against the contract.
    const keys = gs.merc_companies.keys();
    _ = try merc_contracts.onStationForTest(&gs, keys[0], id, .defender);
    const transit = try merc_contracts.onStationForTest(&gs, keys[1], id, .aggressor);
    gs.contracts.getPtr(transit).?.status = .transit;
    var c = defenderArcContractForTest(&gs, id);
    const below_before = try std.testing.allocator.alloc(bool, keys.len);
    defer std.testing.allocator.free(below_before);
    for (keys, below_before) |key, *b| b.* = mercCompanyBelowLine(&gs, key);
    const contracts_before = gs.contracts.count();
    const want = rivalNameDrawsForTest(&gs, 3);
    const other_streams = gs.rng;

    try instantiateRivals(&gs, &c, gs.next_rival_id);

    try std.testing.expectEqual(@as(usize, 3), gs.rivals.count());
    for (gs.rivals.values()) |rv| try std.testing.expectEqual(types.MercCompanyId.none, rv.merc_company_id);
    try std.testing.expectEqualSlices(u8, &want, &gs.rng.encode(.rivals));
    for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) {
        try std.testing.expectEqualSlices(u8, &other_streams.encode(stream), &gs.rng.encode(stream));
    };
    try std.testing.expectEqual(contracts_before, gs.contracts.count());
    for (keys, below_before) |key, b| try std.testing.expectEqual(b, mercCompanyBelowLine(&gs, key));
    try std.testing.expect(!mercCompanyOnContract(&gs, keys[2]));
}

test "instantiateRivals links the k-th enemy-side rival to the k-th company on station against the contract, in arrival order, and every other rival to none" {
    // docs/p5d-conflict-world-design.md §D "Rival overlay"; decision K1.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    gs.clock.advance();
    const keys = gs.merc_companies.keys();
    try std.testing.expect(keys.len >= 2);
    const low = keys[0];
    const high = keys[1];
    try std.testing.expect(@intFromEnum(low) < @intFromEnum(high));
    // The higher id arrived a day earlier, so it is first in arrival order.
    _ = try merc_contracts.onStationForTest(&gs, low, id, .aggressor);
    const early = try merc_contracts.onStationForTest(&gs, high, id, .aggressor);
    gs.contracts.getPtr(early).?.start_day = gs.clock.day_index - 1;
    for ([_]usize{ 2, 1 }) |present| {
        errdefer std.debug.print("{d} present\n", .{present});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        if (present == 1) g.contracts.getPtr(early).?.status = .completed;
        var c = defenderArcContractForTest(&g, id);
        const want = rivalNameDrawsForTest(&g, 3);
        try instantiateRivals(&g, &c, g.next_rival_id);
        const rows = c.rival_ids.items;
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        const raiders = g.rivals.get(rows[0]).?;
        const garrison = g.rivals.get(rows[1]).?;
        const opportunists = g.rivals.get(rows[2]).?;
        try std.testing.expectEqual(rival_mod.FactionSide.enemy, raiders.side);
        try std.testing.expectEqual(rival_mod.FactionSide.employer, garrison.side);
        try std.testing.expectEqual(rival_mod.FactionSide.enemy, opportunists.side);
        try std.testing.expectEqual(if (present == 2) high else low, raiders.merc_company_id);
        try std.testing.expectEqual(types.MercCompanyId.none, garrison.merc_company_id);
        try std.testing.expectEqual(if (present == 2) low else .none, opportunists.merc_company_id);
        // The link draws nothing.
        try std.testing.expectEqualSlices(u8, &want, &g.rng.encode(.rivals));
    }
}

test "instantiateRivals relinks a rival carried forward from a closed contract by today's presence alone: its old company link is never kept" {
    // docs/p5d-conflict-world-design.md §D "Rival overlay"; decision K1.
    // Every archetype of the arc recurs from a closed contract whose rival
    // names a company no longer on station; the links must come only from
    // the companies on station against the new contract.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    const id = try merc_contracts.conflictForTest(&gs);
    gs.clock.advance();
    const keys = gs.merc_companies.keys();
    try std.testing.expect(keys.len >= 3);
    const low = keys[0];
    const high = keys[1];
    const stale = keys[2];
    try std.testing.expect(@intFromEnum(low) < @intFromEnum(high));
    const old = try merc_contracts.onStationForTest(&gs, stale, id, .defender);
    gs.contracts.getPtr(old).?.status = .completed;
    const template = defenderArcContractForTest(&gs, id);
    for (rival_mod.table.archetypes) |a| {
        const covers = for (a.arcs) |arc_key| {
            if (std.mem.eql(u8, arc_key, template.arc_key)) break true;
        } else false;
        if (!covers) continue;
        const side = std.meta.stringToEnum(rival_mod.FactionSide, a.faction_side).?;
        const rid: types.RivalId = @enumFromInt(gs.next_rival_id);
        gs.next_rival_id += 1;
        try gs.commitRival(.{
            .id = rid,
            .archetype_key = a.key,
            .unit_name = a.unit_noun,
            .faction_key = if (side == .enemy) template.enemy_key else template.employer_key,
            .side = side,
            .contract = old,
            .encounters = 1,
            .merc_company_id = stale,
        });
    }
    try std.testing.expectEqual(@as(usize, 3), gs.rivals.count());
    // The higher id arrived a day earlier, so it is first in arrival order.
    const late = try merc_contracts.onStationForTest(&gs, low, id, .aggressor);
    const early = try merc_contracts.onStationForTest(&gs, high, id, .aggressor);
    gs.contracts.getPtr(early).?.start_day = gs.clock.day_index - 1;
    for ([_]usize{ 2, 1, 0 }) |present| {
        errdefer std.debug.print("{d} present\n", .{present});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        if (present <= 1) g.contracts.getPtr(early).?.status = .completed;
        if (present == 0) g.contracts.getPtr(late).?.status = .completed;
        var c = defenderArcContractForTest(&g, id);
        const names_before = g.rng.encode(.rivals);
        try instantiateRivals(&g, &c, g.next_rival_id);
        const rows = c.rival_ids.items;
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        for (rows) |row| {
            const rv = g.rivals.get(row).?;
            try std.testing.expect(rv.recurring);
            try std.testing.expectEqual(@as(u16, 2), rv.encounters);
        }
        const raiders = g.rivals.get(rows[0]).?;
        const garrison = g.rivals.get(rows[1]).?;
        const opportunists = g.rivals.get(rows[2]).?;
        try std.testing.expectEqual(rival_mod.FactionSide.enemy, raiders.side);
        try std.testing.expectEqual(rival_mod.FactionSide.employer, garrison.side);
        try std.testing.expectEqual(rival_mod.FactionSide.enemy, opportunists.side);
        const want_raiders: types.MercCompanyId = switch (present) {
            2 => high,
            1 => low,
            else => .none,
        };
        try std.testing.expectEqual(want_raiders, raiders.merc_company_id);
        try std.testing.expectEqual(types.MercCompanyId.none, garrison.merc_company_id);
        try std.testing.expectEqual(if (present == 2) low else .none, opportunists.merc_company_id);
        // A carried-forward rival draws no name.
        try std.testing.expectEqualSlices(u8, &names_before, &g.rng.encode(.rivals));
    }
}

test "instantiateRivals with a company on station to link changes no rival and no contract at any allocation failure" {
    // Rules 11, 69: the presence read and every later step fail with
    // `gs.rivals` and the contract's rival list as they were.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 13 });
    const id = try merc_contracts.conflictForTest(&gs);
    const company = gs.merc_companies.keys()[0];
    _ = try merc_contracts.onStationForTest(&gs, company, id, .aggressor);
    var index: usize = 0;
    while (true) : (index += 1) {
        var c = defenderArcContractForTest(&gs, id);
        const rivals_before = gs.rivals.count();
        const rng_before = gs.rng;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = instantiateRivals(&gs, &c, gs.next_rival_id);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expect(index > 0);
            try std.testing.expectEqual(company, gs.rivals.get(c.rival_ids.items[0]).?.merc_company_id);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(rivals_before, gs.rivals.count());
            try std.testing.expectEqual(@as(usize, 0), c.rival_ids.items.len);
            // The caller restores the names' draws (`contract_control.acceptContract`).
            gs.rng = rng_before;
        }
    }
}

test "mercCompanyFieldableBv: sums the chassis BV of crewed units in the line; excludes a destroyed unit and an uncrewed or wounded crew's; 0 for a company with no units" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 99 });
    defer gs.deinit();
    const alloc = gs.allocator();

    const mc1: types.MercCompanyId = @enumFromInt(1);
    const mc2: types.MercCompanyId = @enumFromInt(2); // no units
    try gs.merc_companies.put(alloc, mc1, .{ .id = mc1, .unit_name = "BV Co", .faction_key = "DC", .band_key = "band_4" });

    // Three hull instances for mc1: LCT-1V (BV=432), JR7-D (BV=875), PXH-1 (BV=1041).
    const h1: types.HullInstanceId = @enumFromInt(1);
    const h2: types.HullInstanceId = @enumFromInt(2);
    const h3: types.HullInstanceId = @enumFromInt(3);
    try gs.hull_instances.put(alloc, h1, .{ .id = h1, .base_key = "LCT-1V" }); // active by default
    try gs.hull_instances.put(alloc, h2, .{ .id = h2, .base_key = "JR7-D" });
    try gs.hull_instances.put(alloc, h3, .{ .id = h3, .base_key = "PXH-1" });

    // mc1's three crewed units, one per hull.
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try roster.append(alloc, h1);
    try roster.append(alloc, h2);
    try roster.append(alloc, h3);
    try giveMercCompanyHullsForTest(&gs, mc1, roster.items);

    // All active and crewed: expect 432 + 875 + 1041 = 2348.
    try std.testing.expectEqual(@as(i64, 2348), mercCompanyFieldableBv(&gs, mc1));

    // h1's unit is destroyed — out of the line, its BV drops out: 875 + 1041 = 1916.
    for (gs.units.values()) |*u| if (u.hull_instance_id == h1) {
        u.status = .destroyed;
    };
    try std.testing.expectEqual(@as(i64, 1916), mercCompanyFieldableBv(&gs, mc1));

    // h2's crew is wounded, h3's seat empty: neither fields, though both
    // hulls still stand in the line and count toward procurement.
    for (gs.units.values()) |*u| {
        if (u.hull_instance_id == h2) gs.person(u.pilot).?.status = .wounded;
        if (u.hull_instance_id == h3) u.pilot = .none;
    }
    try std.testing.expectEqual(@as(i64, 0), mercCompanyFieldableBv(&gs, mc1));
    try std.testing.expectEqual(@as(usize, 2), mercCompanyHullCounts(&gs, mc1).meks);
    try std.testing.expectEqual(@as(usize, 0), mercCompanyFieldableCounts(&gs, mc1).meks);

    // No units → 0.
    try std.testing.expectEqual(@as(i64, 0), mercCompanyFieldableBv(&gs, mc2));
}

test "a company at its line falls below it when a line mek's crew is wounded, killed or absent, and regains it when they heal or are replaced; its hulls still meet procurement need" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 100 });
    defer gs.deinit();
    const id: types.MercCompanyId = @enumFromInt(1);
    const band = merc_band.find("band_3").?;
    const line = merc_band.lineTarget(band);
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .archetype_key = "enemy_raiders", .unit_name = "Line Co", .faction_key = "DC", .band_key = band.key });
    for (0..line) |i| {
        const hull: types.HullInstanceId = @enumFromInt(10 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(gs.allocator(), hull, .{ .id = hull, .base_key = "LCT-1V" });
        try giveMercCompanyHullsForTest(&gs, id, &.{hull});
    }
    try std.testing.expect(!mercCompanyBelowLine(&gs, id));
    const first = for (gs.units.values()) |*u| {
        if (ownedByMercCompany(u.outfit, id)) break u.id;
    } else unreachable;
    const pilot = gs.unit(first).?.pilot;

    // Wounded: below the line until the wound heals.
    gs.person(pilot).?.status = .wounded;
    try std.testing.expect(mercCompanyBelowLine(&gs, id));
    gs.person(pilot).?.status = .active;
    try std.testing.expect(!mercCompanyBelowLine(&gs, id));

    // On leave (absent) for a day: below the line.
    gs.person(pilot).?.leave_until_day = gs.clock.day_index + 1;
    try std.testing.expect(mercCompanyBelowLine(&gs, id));
    gs.person(pilot).?.leave_until_day = null;

    // Killed: the seat clears and stays below the line until a crew member
    // takes it.
    _ = try @import("personnel.zig").depart(&gs, pilot, .kia, 0, "");
    try std.testing.expectEqual(types.PersonId.none, gs.unit(first).?.pilot);
    try std.testing.expect(mercCompanyBelowLine(&gs, id));
    // The uncrewed hull still fills its line slot for procurement: nothing
    // is bought twice for want of a pilot.
    try std.testing.expect(!mercCompanyNeedsHull(band, mercCompanyHullCounts(&gs, id), .mek));
    const replacement = try gs.hirePerson("New", "Crew", .mekwarrior);
    gs.person(replacement).?.outfit = .{ .merc_company = id };
    gs.person(replacement).?.assigned_force = gs.unit(first).?.force;
    gs.unit(first).?.pilot = replacement;
    try std.testing.expect(!mercCompanyBelowLine(&gs, id));
}

test "mercCompanyBelowLine: a crewed band target is at the line, dissolved or not; uncrewed, short, vehicle-padded, empty or bandless companies are below it" {
    // Rule 20/67: focused table test for the single strength owner.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 42 });
    defer gs.deinit();
    const alloc = gs.allocator();

    const band = merc_band.find("band_4").?;
    const n = merc_band.lineTarget(band);
    try std.testing.expectEqual(@as(usize, 16), n);

    // mc_active_full: dissolved_day==0, n crewed active meks → at the line.
    const mc_full: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, mc_full, merc_company_mod.MercCompany{
        .id = mc_full,
        .archetype_key = "enemy_raiders",
        .unit_name = "Full Company",
        .faction_key = "DC",
        .dissolved_day = 0,
        .band_key = band.key,
    });
    {
        var r: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (0..n) |i| {
            const hid: types.HullInstanceId = @enumFromInt(100 + @as(u32, @intCast(i)));
            try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V" });
            try r.append(alloc, hid);
        }
        try giveMercCompanyHullsForTest(&gs, mc_full, r.items);
    }
    try std.testing.expect(!mercCompanyBelowLine(&gs, mc_full));

    // mc_dissolved: strength alone, so a dissolved full line is at it; the
    // hire refuses it as dissolved (`merc_contracts.hireCandidate`).
    const mc_dissolved: types.MercCompanyId = @enumFromInt(2);
    try gs.merc_companies.put(alloc, mc_dissolved, merc_company_mod.MercCompany{
        .id = mc_dissolved,
        .archetype_key = "enemy_raiders",
        .unit_name = "Dissolved Co",
        .faction_key = "DC",
        .dissolved_day = 30,
        .band_key = band.key,
    });
    {
        var r: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (0..n) |i| {
            const hid: types.HullInstanceId = @enumFromInt(200 + @as(u32, @intCast(i)));
            try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V" });
            try r.append(alloc, hid);
        }
        try giveMercCompanyHullsForTest(&gs, mc_dissolved, r.items);
    }
    try std.testing.expect(!mercCompanyBelowLine(&gs, mc_dissolved));

    // mc_uncrewed: n meks in the line, none crewed → below the line.
    const mc_uncrewed: types.MercCompanyId = @enumFromInt(3);
    try gs.merc_companies.put(alloc, mc_uncrewed, merc_company_mod.MercCompany{
        .id = mc_uncrewed,
        .archetype_key = "enemy_raiders",
        .unit_name = "Uncrewed Co",
        .faction_key = "DC",
        .dissolved_day = 0,
        .band_key = band.key,
    });
    {
        var r: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (0..n) |i| {
            const hid: types.HullInstanceId = @enumFromInt(300 + @as(u32, @intCast(i)));
            try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V" });
            try r.append(alloc, hid);
        }
        try giveMercCompanyHullsForTest(&gs, mc_uncrewed, r.items);
        for (gs.units.values()) |*u| if (ownedByMercCompany(u.outfit, mc_uncrewed)) {
            u.pilot = .none;
        };
    }
    try std.testing.expectEqual(n, mercCompanyHullCounts(&gs, mc_uncrewed).meks);
    try std.testing.expect(mercCompanyBelowLine(&gs, mc_uncrewed));

    // mc_under: active, but n-1 crewed active meks → below the line.
    const mc_under: types.MercCompanyId = @enumFromInt(4);
    try gs.merc_companies.put(alloc, mc_under, merc_company_mod.MercCompany{
        .id = mc_under,
        .archetype_key = "enemy_raiders",
        .unit_name = "Under Strength Co",
        .faction_key = "DC",
        .dissolved_day = 0,
        .band_key = band.key,
    });
    {
        // n-1 meks: under-strength.
        var r: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (0..n - 1) |i| {
            const hid: types.HullInstanceId = @enumFromInt(400 + @as(u32, @intCast(i)));
            try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V" });
            try r.append(alloc, hid);
        }
        try giveMercCompanyHullsForTest(&gs, mc_under, r.items);
    }
    try std.testing.expect(mercCompanyBelowLine(&gs, mc_under));

    // n-1 meks plus a vehicle and an aerospace hull: still n-1 meks → below.
    for ([_][]const u8{ "SCP-1N", "TR-7" }, 0..) |key, i| {
        const hid: types.HullInstanceId = @enumFromInt(450 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = key });
        try giveMercCompanyHullsForTest(&gs, mc_under, &.{hid});
    }
    try std.testing.expect(mercCompanyBelowLine(&gs, mc_under));

    // The nth mek reaches the band target → at the line.
    {
        const hid: types.HullInstanceId = @enumFromInt(499);
        try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V" });
        try giveMercCompanyHullsForTest(&gs, mc_under, &.{hid});
    }
    try std.testing.expect(!mercCompanyBelowLine(&gs, mc_under));

    // mc_absent: active, no units → below the line (rule 1).
    const mc_absent: types.MercCompanyId = @enumFromInt(5);
    try gs.merc_companies.put(alloc, mc_absent, merc_company_mod.MercCompany{
        .id = mc_absent,
        .archetype_key = "enemy_raiders",
        .unit_name = "Absent Roster Co",
        .faction_key = "DC",
        .dissolved_day = 0,
        .band_key = band.key,
    });
    try std.testing.expect(mercCompanyBelowLine(&gs, mc_absent));
    // An id with no company at all is below the line.
    try std.testing.expect(mercCompanyBelowLine(&gs, @enumFromInt(99)));

    // A full line under a key that names no band has no target → below.
    gs.merc_companies.getPtr(mc_full).?.band_key = "band_6";
    try std.testing.expect(mercCompanyBelowLine(&gs, mc_full));
    try std.testing.expectError(error.CorruptSave, mercCompanyBand(gs.merc_companies.get(mc_full).?));
}

test "mercCompanyNeedsHull: meks fill the band target; vehicles only in a band that fills the line with them; fighters only to a full line's earned air" {
    // Two bands that differ only in vehicle substitution (§L8, D23), each
    // earning one fighter lance (D26, R13-D5), and one earning none.
    const fills: merc_band.Band = .{ .key = "fills", .label = "fills", .seed_companies = 1, .line_lances = 4, .capital_cbills = 1, .vehicles_fill_line = true, .base_tier = .regional, .base_mek_bay_level = 1, .base_warehouse_level = 1, .base_spaceport_level = 1, .air_lances = 1 };
    const meks_only: merc_band.Band = .{ .key = "meks_only", .label = "meks only", .seed_companies = 1, .line_lances = 4, .capital_cbills = 1, .vehicles_fill_line = false, .base_tier = .regional, .base_mek_bay_level = 1, .base_warehouse_level = 1, .base_spaceport_level = 1, .air_lances = 1 };
    const no_air: merc_band.Band = .{ .key = "no_air", .label = "no air", .seed_companies = 1, .line_lances = 4, .capital_cbills = 1, .vehicles_fill_line = false, .base_tier = .regional, .base_mek_bay_level = 1, .base_warehouse_level = 1, .base_spaceport_level = 1, .air_lances = 0 };
    for ([_]*const merc_band.Band{ &fills, &meks_only }) |band| {
        try std.testing.expectEqual(@as(usize, 16), merc_band.lineTarget(band));
        const air_target = merc_band.airTarget(band);
        try std.testing.expectEqual(@as(usize, force.lance_size), air_target);
        // A mek is wanted at 15 meks, not at 16.
        try std.testing.expect(mercCompanyNeedsHull(band, .{ .meks = 15 }, .mek));
        try std.testing.expect(!mercCompanyNeedsHull(band, .{ .meks = 16 }, .mek));
        // A vehicle fills meks + vehicles = 15 only where the band allows it.
        try std.testing.expectEqual(band.vehicles_fill_line, mercCompanyNeedsHull(band, .{ .meks = 10, .vehicles = 5 }, .vehicle));
        try std.testing.expect(!mercCompanyNeedsHull(band, .{ .meks = 10, .vehicles = 6 }, .vehicle));
        // A fighter is wanted below the earned air only once the line is full.
        try std.testing.expect(mercCompanyNeedsHull(band, .{ .meks = 16, .aerospace = air_target - 1 }, .aerospace));
        try std.testing.expect(!mercCompanyNeedsHull(band, .{ .meks = 16, .aerospace = air_target }, .aerospace));
        try std.testing.expect(!mercCompanyNeedsHull(band, .{ .meks = 15 }, .aerospace));
        // Fighters held beyond the earned air are kept, never wanted.
        try std.testing.expect(!mercCompanyNeedsHull(band, .{ .meks = 16, .aerospace = air_target + 3 }, .aerospace));
        // No other kind is procured.
        try std.testing.expect(!mercCompanyNeedsHull(band, .{}, .infantry));
    }
    // A line full of meks and vehicles together is full only where vehicles
    // fill it.
    try std.testing.expect(mercCompanyLineFull(&fills, .{ .meks = 10, .vehicles = 6 }));
    try std.testing.expect(mercCompanyNeedsHull(&fills, .{ .meks = 10, .vehicles = 6 }, .aerospace));
    try std.testing.expect(!mercCompanyLineFull(&meks_only, .{ .meks = 10, .vehicles = 6 }));
    try std.testing.expect(!mercCompanyNeedsHull(&meks_only, .{ .meks = 10, .vehicles = 6 }, .aerospace));
    try std.testing.expect(!mercCompanyNeedsHull(&meks_only, .{}, .vehicle));
    // A band with no air wants no fighter at any strength.
    try std.testing.expect(!mercCompanyNeedsHull(&no_air, .{ .meks = 16 }, .aerospace));
}

test "mercCompanyBelowLine: conventional BV does not satisfy the active-mek target" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 43 });
    defer gs.deinit();
    const id: types.MercCompanyId = @enumFromInt(1);
    const band = merc_band.find("band_3").?;
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .archetype_key = "enemy_raiders", .unit_name = "Reserve Co", .faction_key = "DC", .band_key = band.key });
    var roster = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    for (0..merc_band.lineTarget(band)) |i| {
        const hull_id: types.HullInstanceId = @enumFromInt(1 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(gs.allocator(), hull_id, .{ .id = hull_id, .base_key = "SCP-1N" });
        try roster.append(gs.allocator(), hull_id);
    }
    try giveMercCompanyHullsForTest(&gs, id, roster.items);
    try std.testing.expect(mercCompanyFieldableBv(&gs, id) > 0);
    try std.testing.expect(mercCompanyBelowLine(&gs, id));
    for (gs.units.values()) |*u| u.chassis_key = "LCT-1V";
    try std.testing.expect(!mercCompanyBelowLine(&gs, id));
}

test "mercCompanyUnderstrength agrees with the crewed strength test at 15 and 16 meks; vehicles and fighters never count" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 44 });
    defer gs.deinit();
    const id: types.MercCompanyId = @enumFromInt(1);
    const band = merc_band.find("band_3").?;
    try std.testing.expectEqual(@as(usize, 16), merc_band.lineTarget(band));
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .archetype_key = "enemy_raiders", .unit_name = "Line Co", .faction_key = "DC", .band_key = band.key });
    var roster = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    // 15 meks plus a vehicle and a fighter: one mek short, whatever else it holds.
    for (0..17) |i| {
        const hull_id: types.HullInstanceId = @enumFromInt(1 + @as(u32, @intCast(i)));
        const key = if (i < 15) "LCT-1V" else if (i == 15) "SCP-1N" else "TR-7";
        try gs.hull_instances.put(gs.allocator(), hull_id, .{ .id = hull_id, .base_key = key });
        try roster.append(gs.allocator(), hull_id);
    }
    try giveMercCompanyHullsForTest(&gs, id, roster.items);
    try std.testing.expect(mercCompanyUnderstrength(band, mercCompanyHullCounts(&gs, id)));
    try std.testing.expect(mercCompanyBelowLine(&gs, id));
    try std.testing.expect(mercCompanyUnderstrength(band, .{ .meks = 15, .vehicles = 16, .aerospace = 16 }));

    // The 16th mek reaches the line: both owners flip together.
    const sixteenth: types.HullInstanceId = @enumFromInt(18);
    try gs.hull_instances.put(gs.allocator(), sixteenth, .{ .id = sixteenth, .base_key = "LCT-1V" });
    try giveMercCompanyHullsForTest(&gs, id, &.{sixteenth});
    try std.testing.expect(!mercCompanyUnderstrength(band, mercCompanyHullCounts(&gs, id)));
    try std.testing.expect(!mercCompanyBelowLine(&gs, id));
}

test "drawMercCompanyBase draws one .rivals value for a world of the faction, and none for a faction without a world" {
    var rng = rng_mod.Rng.init(4200);
    var other = rng;
    const base = drawMercCompanyBase(&rng, "DC").?;
    try std.testing.expectEqualStrings("DC", base.faction);
    try std.testing.expectEqual(planet.weightedPickByFaction(&other, .rivals, "DC").?, base);
    try std.testing.expectEqual(other, rng);
    try std.testing.expectEqual(@as(?*const planet.Planet, null), drawMercCompanyBase(&rng, "XX"));
}

test "a merc company stands on its base HQ's world, is ready from its ready day, and a ready day before its founding day is corrupt" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 46 });
    defer gs.deinit();
    const id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .faction_key = "LC", .band_key = "band_1_2", .founded_day = 3, .ready_day = 5 });
    try std.testing.expectError(error.CorruptSave, mercCompanyBaseWorld(&gs, id));
    _ = try giveMercCompanyBaseForTest(&gs, id, "skye", 0);
    try std.testing.expectEqual(planet.find("skye").?, try mercCompanyBaseWorld(&gs, id));
    // Where it stands is its root company force's world: none is corrupt.
    try std.testing.expectError(error.CorruptSave, mercCompanyCurrentWorld(&gs, id));
    const root = try gs.createForce("Root", .company, .none);
    gs.force(root).?.outfit = .{ .merc_company = id };
    try std.testing.expectEqual(planet.find("skye").?, try mercCompanyCurrentWorld(&gs, id));
    // A base on no catalog world is corruption, never a default world.
    (try mercCompanyBase(&gs, id)).planet_key = "nowhere";
    try std.testing.expectError(error.CorruptSave, mercCompanyBaseWorld(&gs, id));

    const company = gs.merc_companies.get(id).?;
    try std.testing.expect(!mercCompanyReadyOn(company, 4));
    try std.testing.expect(mercCompanyReadyOn(company, 5));
    try validateMercCompanyReadyDays(&gs);
    gs.merc_companies.getPtr(id).?.ready_day = 3;
    try validateMercCompanyReadyDays(&gs);
    gs.merc_companies.getPtr(id).?.ready_day = 2;
    try std.testing.expectError(error.CorruptSave, validateMercCompanyReadyDays(&gs));
}

test "the recruiting company on a world is the lowest-id undissolved company based or standing there; a dissolved company and an empty world recruit no one" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 47 });
    defer gs.deinit();
    // Unequal worlds: X based on terra; Y based on dyev but standing on
    // vega; Z dissolved and based on sabik; nothing on caph.
    const x = try basedMercCompanyForTest(&gs, "X Co", "terra");
    const y = try basedMercCompanyForTest(&gs, "Y Co", "dyev");
    const z = try basedMercCompanyForTest(&gs, "Z Co", "sabik");
    gs.merc_companies.getPtr(z).?.dissolved_day = 1;
    const y_root = mercCompanyForce(&gs, y).?;
    gs.force(y_root).?.location_planet = "vega";
    // No other company is based on or stands on any of the five worlds.
    try std.testing.expectEqual(@as(usize, 3), gs.merc_companies.count());
    try std.testing.expectEqual(planet.find("terra").?, try mercCompanyBaseWorld(&gs, x));
    try std.testing.expectEqual(planet.find("terra").?, try mercCompanyCurrentWorld(&gs, x));
    try std.testing.expectEqual(planet.find("dyev").?, try mercCompanyBaseWorld(&gs, y));
    try std.testing.expectEqual(planet.find("vega").?, try mercCompanyCurrentWorld(&gs, y));
    try std.testing.expectEqual(planet.find("sabik").?, try mercCompanyBaseWorld(&gs, z));
    try std.testing.expectEqual(planet.find("sabik").?, try mercCompanyCurrentWorld(&gs, z));

    try std.testing.expectEqual(@as(?types.MercCompanyId, x), try recruitingCompanyOn(&gs, "terra"));
    // Y recruits where it stands, and on its base world while it is away.
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "vega"));
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "dyev"));
    try std.testing.expectEqual(@as(?types.MercCompanyId, null), try recruitingCompanyOn(&gs, "sabik"));
    try std.testing.expectEqual(@as(?types.MercCompanyId, null), try recruitingCompanyOn(&gs, "caph"));

    // On its own contract Y stands on the contract's world: en route (the
    // destination) and on station.
    gs.force(y_root).?.location_planet = null;
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "caph", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = y_root });
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "caph"));
    try std.testing.expectEqual(@as(?types.MercCompanyId, null), try recruitingCompanyOn(&gs, "vega"));
    gs.contracts.getPtr(cid).?.status = .active;
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "caph"));
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "dyev"));

    // Two qualify on terra: Y on station there and X based there. The
    // lower id recruits, whichever way each qualifies.
    gs.contracts.getPtr(cid).?.planet_key = "terra";
    try std.testing.expectEqual(@as(?types.MercCompanyId, x), try recruitingCompanyOn(&gs, "terra"));
    gs.merc_companies.getPtr(x).?.dissolved_day = 1;
    try std.testing.expectEqual(@as(?types.MercCompanyId, y), try recruitingCompanyOn(&gs, "terra"));

    // An undissolved company with no base HQ is corruption, never skipped.
    const bare: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), bare, .{ .id = bare, .faction_key = "LC", .band_key = "band_1_2" });
    try std.testing.expectError(error.CorruptSave, recruitingCompanyOn(&gs, "caph"));
}

test "each doctrine picks its line's standing ROE: hold for the aggressive and the honorable, standard for the attritional, cautious for the cautious and the opportunist" {
    // docs/p5d-conflict-world-design.md decision W2.
    const Case = struct { doctrine: merc_company_mod.RivalDoctrine, roe: force.Roe };
    const cases = [_]Case{
        .{ .doctrine = .aggressive, .roe = .hold },
        .{ .doctrine = .cautious, .roe = .cautious },
        .{ .doctrine = .attritional, .roe = .standard },
        .{ .doctrine = .opportunist, .roe = .cautious },
        .{ .doctrine = .honorable, .roe = .hold },
    };
    try std.testing.expectEqual(std.enums.values(merc_company_mod.RivalDoctrine).len, cases.len);
    for (cases) |case| try std.testing.expectEqual(case.roe, mercCompanyStandingRoe(case.doctrine));
}

test "each doctrine picks its repair order, and a company's field-work charge debits its base HQ's funds and nothing else" {
    const Case = struct { doctrine: merc_company_mod.RivalDoctrine, order: types.RepairOrder };
    const cases = [_]Case{
        .{ .doctrine = .aggressive, .order = .heaviest_first },
        .{ .doctrine = .cautious, .order = .worst_first },
        .{ .doctrine = .attritional, .order = .spread },
        .{ .doctrine = .opportunist, .order = .heaviest_first },
        .{ .doctrine = .honorable, .order = .worst_first },
    };
    for (cases) |case| try std.testing.expectEqual(case.order, mercCompanyRepairOrder(case.doctrine));

    var gs = GameState.init(std.testing.allocator, .{ .seed = 47 });
    defer gs.deinit();
    const id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), id, .{ .id = id, .faction_key = "LC", .band_key = "band_1_2" });
    try std.testing.expectError(error.CorruptSave, chargeMercCompanyFunds(&gs, id, 100));
    _ = try giveMercCompanyBaseForTest(&gs, id, "skye", 1_000);
    const ledger = gs.ledger.transactions.items.len;
    const outfit_funds = gs.funds;
    try chargeMercCompanyFunds(&gs, id, 1_500);
    try std.testing.expectEqual(@as(types.CBills, -500), try mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(outfit_funds, gs.funds);
}

// ---- The merc company's mek bay (docs/p5d-conflict-world-design.md R8) ----

/// Merc company of band `band_key`, built by hand for depot tests: its base
/// HQ on Luthien holding `funds`, its desks staffed by admins of its own
/// posted there (`StaffRequirement.hiringPlan`), its skeleton, and one
/// crewed unit per key of `chassis`, each worked by a tech of its own, into
/// `units` in that order. For tests.
fn depotCompanyForTest(gs: *GameState, band_key: []const u8, chassis: []const []const u8, funds: types.CBills, units: []types.UnitId) !types.MercCompanyId {
    const a = gs.allocator();
    const id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(a, id, .{ .id = id, .unit_name = "Depot Company", .faction_key = "DC", .band_key = band_key });
    const base = try giveMercCompanyBaseForTest(gs, id, "luthien", funds);
    for (gs.hqs.getPtr(base).?.staffRequired().hiringPlan()) |desk| for (0..desk.need) |_| {
        const admin = try gs.hirePerson("Npc", "Admin", desk.role);
        gs.person(admin).?.outfit = .{ .merc_company = id };
        gs.person(admin).?.posted_hq = base;
    };
    hq_ops.refreshHqStaffing(gs);
    try giveMercCompanyHullsForTest(gs, id, &.{});
    const company = mercCompanyForce(gs, id).?;
    for (chassis, units) |key, *uid| {
        const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(a, hull, .{ .id = hull, .base_key = key, .owner = .{ .merc_company = id } });
        try giveMercCompanyHullsForTest(gs, id, &.{hull});
        uid.* = for (gs.units.values()) |u| {
            if (u.hull_instance_id == hull) break u.id;
        } else return error.TestUnexpectedResult;
        const tech = try gs.hirePerson("Npc", "Tech", unit.techRoleFor(gs.unit(uid.*).?.kind).?);
        gs.person(tech).?.outfit = .{ .merc_company = id };
        gs.person(tech).?.assigned_force = company;
        gs.unit(uid.*).?.tech = tech;
    }
    return id;
}

/// Destroy unit `uid`'s first structure slot whose key starts with
/// `prefix` and return the component its rebuild takes. For tests.
fn destroyStructureForTest(gs: *GameState, uid: types.UnitId, prefix: []const u8) ![]const u8 {
    const u = gs.unit(uid).?;
    for (u.slots.items) |*s| if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, prefix)) {
        s.condition = .destroyed;
        return @import("../domain/part.zig").componentFor(s.slot_key, u.chassis_key);
    };
    return error.TestUnexpectedResult;
}

/// The bay job on unit `uid`, if it has one. For tests.
fn jobOnForTest(gs: *GameState, uid: types.UnitId) ?*state_mod.BayJob {
    for (gs.bay_jobs.items) |*j| if (j.unit == uid) return j;
    return null;
}

/// Bay days, one `hq_ops.runDaily` a day, until no bay job is left on any
/// of `units`; `TestUnexpectedResult` after 400. For tests.
fn runBaysUntilDoneForTest(gs: *GameState, units: []const types.UnitId) !void {
    var days: u32 = 0;
    while (for (units) |uid| {
        if (hq_ops.hasJobForUnit(gs, uid)) break true;
    } else false) : (days += 1) {
        if (days == 400) return error.TestUnexpectedResult;
        gs.clock.day_index += 1;
        try hq_ops.runDaily(gs);
    }
}

test "a merc company's depot jobs start in its base bay by its own slots, first in first out, at the player's bay days, and leave the player's bay alone" {
    // docs/p5d-conflict-world-design.md R8 (evidence: bay limits apply to
    // NPC jobs); rules 3, 22, 23.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8501 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    var npc: [3]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &(.{"SHD-2H"} ** 3), 5_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    try std.testing.expectEqual(@as(u32, 2), hq_ops.baySlots(&gs, base));
    const mine = try gs.addUnit("SHD-2H");
    const player_slots = hq_ops.baySlots(&gs, home);
    for (npc) |uid| try gs.addStock(.{ .hq = base }, try destroyStructureForTest(&gs, uid, "la."), 1);
    try gs.addStock(.{ .hq = home }, try destroyStructureForTest(&gs, mine, "la."), 1);
    for (npc) |uid| try std.testing.expect(try hq_ops.queueDepotRepair(&gs, uid));
    try std.testing.expect(try hq_ops.queueDepotRepair(&gs, mine));
    // One destroyed limb: the player's bay days for one structure hit, each
    // hull at its own home HQ.
    for (gs.bay_jobs.items) |j| {
        try std.testing.expectEqual(tuning.hq_ops.depot_base_days + tuning.hq_ops.depot_days_per_component, j.duration_days);
        try std.testing.expectEqual(if (j.unit == mine) home else base, j.hq);
    }
    try hq_ops.runDaily(&gs);
    try std.testing.expectEqual(hq_ops.BayLoad{ .busy = 2, .queued = 1 }, hq_ops.bayLoad(&gs, base));
    try std.testing.expectEqual(hq_ops.BayLoad{ .busy = 1, .queued = 0 }, hq_ops.bayLoad(&gs, home));
    try std.testing.expectEqual(player_slots, hq_ops.baySlots(&gs, home));
    for (npc[0..2]) |uid| try std.testing.expectEqual(unit.UnitStatus.repairing, gs.unit(uid).?.status);
    try std.testing.expect(gs.unit(npc[2]).?.standsInLine());
    // The third starts the day a slot frees, never before.
    var days: u32 = 0;
    while (jobOnForTest(&gs, npc[2]).?.started_day == null) : (days += 1) {
        if (days == 200) return error.TestUnexpectedResult;
        gs.clock.day_index += 1;
        const before = hq_ops.bayLoad(&gs, base);
        try hq_ops.runDaily(&gs);
        const after = hq_ops.bayLoad(&gs, base);
        try std.testing.expect(after.busy <= 2);
        if (jobOnForTest(&gs, npc[2]).?.started_day) |day| {
            try std.testing.expectEqual(gs.clock.day_index, day);
            try std.testing.expect(after.busy + after.queued < before.busy + before.queued);
        } else try std.testing.expectEqual(@as(u32, 2), after.busy);
    }
}

test "a merc company pays for a wreck's fabricated component and its depot rebuild what a full-rate player pays, in the same bay days, and only the player's fabrication scales with difficulty" {
    // docs/p5d-conflict-world-design.md R8-D1.
    for ([_]@import("../domain/difficulty.zig").Level{ .regular, .veteran }) |level| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 8502 });
        defer gs.deinit();
        // A quartermaster pays the full repair rate.
        _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
        gs.difficulty = level;
        const home = gs.seat();
        gs.hqs.getPtr(home).?.funds = 5_000_000;
        var npc: [1]types.UnitId = undefined;
        const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
        const base = mercCompanyBaseHq(&gs, id).?;
        const mine = try gs.addUnit("SHD-2H");
        const hulls = [_]types.UnitId{ mine, npc[0] };
        const bays = [_]types.HqId{ home, base };
        for (hulls) |uid| gs.unit(uid).?.markWrecked();
        const ct = part_mod.componentFor("ct.structure", "SHD-2H");
        _ = gs.takeStock(.{ .hq = home }, ct, gs.stockCount(.{ .hq = home }, ct));

        var paid: [2]types.CBills = undefined;
        for (bays, &paid) |hq, *p| {
            const before = gs.hqs.getPtr(hq).?.funds;
            try hq_ops.fabricate(&gs, hq, ct, 1);
            p.* = before - gs.hqs.getPtr(hq).?.funds;
        }
        const npc_quote = hq_ops.fabricationCost(&gs, .{ .merc_company = id }, ct, 1).?;
        try std.testing.expectEqual(types.applyBp(part_mod.find(ct).?.cost, @import("../econ/market.zig").structural_fab_cost_mult_bp), npc_quote);
        try std.testing.expectEqual(npc_quote, paid[1]);
        try std.testing.expectEqual(types.applyBp(npc_quote, gs.diff().fab_cost_bp), paid[0]);
        if (level == .regular) try std.testing.expectEqual(paid[0], paid[1]) else try std.testing.expect(paid[0] > paid[1]);

        // The components land, each hull is queued at its own bay, and both
        // are rebuilt for the same labour in the same bay days.
        var days: u32 = 0;
        while (gs.stockCount(.{ .hq = home }, ct) == 0 or gs.stockCount(.{ .hq = base }, ct) == 0) : (days += 1) {
            if (days == 100) return error.TestUnexpectedResult;
            try hq_ops.runDaily(&gs);
            gs.clock.day_index += 1;
        }
        const funds = [_]types.CBills{ gs.hqs.getPtr(home).?.funds, gs.hqs.getPtr(base).?.funds };
        for (hulls) |uid| try std.testing.expect(try hq_ops.queueDepotRepair(&gs, uid));
        const jobs = [_]state_mod.BayJob{ jobOnForTest(&gs, mine).?.*, jobOnForTest(&gs, npc[0]).?.* };
        try std.testing.expectEqual(jobs[0].duration_days, jobs[1].duration_days);
        try std.testing.expectEqual(jobs[0].cost, jobs[1].cost);
        try std.testing.expect(jobs[0].cost > 0);
        try runBaysUntilDoneForTest(&gs, &hulls);
        for (bays, funds) |hq, before| try std.testing.expectEqual(jobs[0].cost, before - gs.hqs.getPtr(hq).?.funds);
        for (hulls) |uid| try std.testing.expectEqual(unit.UnitStatus.ready, gs.unit(uid).?.status);
    }
}

test "a merc company's weekly repairs queue a standing unit's structural damage at its base bay with its funds below its reserve floor; on the bench it is owned but not fieldable, and it comes back whole and paid for, rolled on .rivals alone" {
    // docs/p5d-conflict-world-design.md R8, R8-D4, R13-D2 (bay work is
    // recovery and spends within funds alone, below the reserve floor);
    // rule 57.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8503 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    for (gs.unit(npc[0]).?.slots.items) |*s| if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, "rt.")) {
        s.condition = .damaged;
    };
    try gs.addStock(.{ .hq = base }, try destroyStructureForTest(&gs, npc[0], "la."), 1);
    gs.clock.day_index = 7;
    const floor = try mercCompanyReserveFloor(&gs, id);
    try std.testing.expect(floor > 1);
    gs.hqs.getPtr(base).?.funds = floor - 1;
    const owned = mercCompanyHullCounts(&gs, id).meks;
    const streams = gs.rng;
    try @import("maintenance.zig").runWeeklyService(&gs);
    try std.testing.expectEqual(base, jobOnForTest(&gs, npc[0]).?.hq);
    const job_cost = jobOnForTest(&gs, npc[0]).?.cost;
    try std.testing.expect(job_cost > 0);
    try hq_ops.runDaily(&gs);
    const u = gs.unit(npc[0]).?;
    try std.testing.expectEqual(unit.UnitStatus.repairing, u.status);
    try std.testing.expect(!countsTowardStrength(&gs, u));
    try std.testing.expectEqual(owned, mercCompanyHullCounts(&gs, id).meks);
    try runBaysUntilDoneForTest(&gs, &npc);
    try std.testing.expectEqual(unit.UnitStatus.ready, u.status);
    for (u.slots.items) |s| if (s.class == .structure) try std.testing.expectEqual(unit.PartCondition.ok, s.condition);
    try std.testing.expect(countsTowardStrength(&gs, u));
    // The rebuild was paid out of funds that stood below the floor.
    try std.testing.expect(floor - 1 - gs.hqs.getPtr(base).?.funds >= job_cost);
    for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) try std.testing.expectEqual(streams.encode(stream), gs.rng.encode(stream));
}

test "a kept merc company wreck is queued by its depot pass and rebuilt in its lance seat, and a fault drops its quality as the player's does" {
    // docs/p5d-conflict-world-design.md R8.
    var faulted = false;
    for (8504..8504 + 400) |seed| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        var npc: [1]types.UnitId = undefined;
        const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
        const base = mercCompanyBaseHq(&gs, id).?;
        const lance = gs.unit(npc[0]).?.force;
        const quality = gs.unit(npc[0]).?.quality;
        gs.unit(npc[0]).?.markWrecked();
        try gs.addStock(.{ .hq = base }, @import("../domain/part.zig").componentFor("ct.structure", "SHD-2H"), 1);
        try std.testing.expect(mercCompanyKeepsWreck(&gs, gs.unit(npc[0]).?));
        try mercCompanyDepotPass(&gs, id);
        try std.testing.expectEqual(base, jobOnForTest(&gs, npc[0]).?.hq);
        try runBaysUntilDoneForTest(&gs, &npc);
        const u = gs.unit(npc[0]).?;
        try std.testing.expectEqual(unit.UnitStatus.ready, u.status);
        try std.testing.expectEqual(unit.WreckCause.none, u.wreck);
        try std.testing.expectEqual(lance, u.force);
        try std.testing.expect(std.mem.indexOfScalar(types.UnitId, gs.force(lance).?.units.items, npc[0]) != null);
        if (@intFromEnum(u.quality) < @intFromEnum(quality)) {
            faulted = true;
            break;
        }
    }
    try std.testing.expect(faulted);
}

test "a merc company's depot pass writes off a scrap wreck and one beyond economical repair into its base warehouse and finalizes their hulls, quietly" {
    // docs/p5d-conflict-world-design.md R8-D3, R8-D5.
    const market = @import("../econ/market.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8505 });
    defer gs.deinit();
    var npc: [2]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &(.{"SHD-2H"} ** 2), 5_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    gs.unit(npc[0]).?.markWreckedBy(.scrap);
    gs.unit(npc[0]).?.armor_pct = 50;
    // A rebuild whose labour alone passes the write-off threshold.
    gs.unit(npc[1]).?.markWrecked();
    gs.unit(npc[1]).?.purchase_price = chassis_mod.find("SHD-2H").?.cost * tuning.hq_ops.depot_labour_divisor;
    var expected: std.StringArrayHashMapUnmanaged(u32) = .empty;
    defer expected.deinit(std.testing.allocator);
    var hulls: [2]types.HullInstanceId = undefined;
    for (npc, &hulls) |uid, *hull| {
        const u = gs.unit(uid).?;
        try std.testing.expect(hq_ops.beyondEconomicalRepair(&gs, u));
        try std.testing.expect(!mercCompanyKeepsWreck(&gs, u));
        hull.* = u.hull_instance_id;
        try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull.*, .from_day = 0, .acquisition_type = .purchase, .prior_owner_key = "market" });
        const lines = try market.stripParts(std.testing.allocator, u);
        defer std.testing.allocator.free(lines);
        for (lines) |l| (try expected.getOrPutValue(std.testing.allocator, l.key, 0)).value_ptr.* += l.qty;
    }
    try std.testing.expect(expected.count() > 0);
    const logs = gs.event_log.items.len;
    const ledger = gs.ledger.transactions.items.len;
    gs.clock.day_index = 9;
    try mercCompanyDepotPass(&gs, id);
    for (npc, hulls) |uid, hull| {
        try std.testing.expect(gs.unit(uid) == null);
        const h = gs.hull_instances.get(hull).?;
        try std.testing.expectEqual(@import("../domain/hull_instance.zig").HullStatus.permanently_destroyed, h.status);
        try std.testing.expect(h.owner == .destroyed);
        for (gs.hull_ownership_history.items) |entry| if (entry.hull_instance_id == hull) try std.testing.expectEqual(@as(?u32, 9), entry.to_day);
    }
    var it = expected.iterator();
    while (it.next()) |e| try std.testing.expectEqual(e.value_ptr.*, gs.stockCount(.{ .hq = base }, e.key_ptr.*));
    try std.testing.expectEqual(logs, gs.event_log.items.len);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(@as(usize, 0), gs.bay_jobs.items.len);
}

test "a heavy merc company wreck with no component on hand is written off at a level-1 bay and kept at a level-2 bay, which fabricates its component" {
    // docs/p5d-conflict-world-design.md R8-D2, R8-D3; rule 23.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8506 });
    defer gs.deinit();
    var small: [1]types.UnitId = undefined;
    var rated: [1]types.UnitId = undefined;
    const a = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 5_000_000, &small);
    const b = try depotCompanyForTest(&gs, "band_3", &.{"WHM-6R"}, 5_000_000, &rated);
    for ([_]types.UnitId{ small[0], rated[0] }) |uid| gs.unit(uid).?.markWrecked();
    const ct = @import("../domain/part.zig").componentFor("ct.structure", "WHM-6R");
    try std.testing.expect(!hq_ops.canFabricate(&gs, mercCompanyBaseHq(&gs, a).?, ct));
    try std.testing.expect(hq_ops.canFabricate(&gs, mercCompanyBaseHq(&gs, b).?, ct));
    try std.testing.expect(!mercCompanyKeepsWreck(&gs, gs.unit(small[0]).?));
    try std.testing.expect(mercCompanyKeepsWreck(&gs, gs.unit(rated[0]).?));
    try mercCompanyDepotPass(&gs, a);
    try mercCompanyDepotPass(&gs, b);
    try std.testing.expect(gs.unit(small[0]) == null);
    try std.testing.expect(gs.unit(rated[0]) != null);
    try std.testing.expectEqual(@as(u32, 1), hq_ops.comingToHq(&gs, mercCompanyBaseHq(&gs, b).?, ct));
    for (gs.bay_jobs.items) |j| try std.testing.expectEqual(mercCompanyBaseHq(&gs, b).?, j.hq);
}

test "mercCompanyKeepsWreck keeps a wreck whose rebuild estimate is at the write-off threshold and writes off one a C-bill over it" {
    // docs/p5d-conflict-world-design.md R8-D3; `hq_ops.beyondEconomicalRepair`.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8507 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    _ = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
    const u = gs.unit(npc[0]).?;
    u.markWrecked(); // one structure hit, one component, no engine
    const threshold = types.applyBp(chassis_mod.find("SHD-2H").?.cost, tuning.loss.writeoff_bp);
    const fabrication = hq_ops.fabricationCost(&gs, u.outfit, @import("../domain/part.zig").componentFor("ct.structure", "SHD-2H"), 1).?;
    const Case = struct { over: types.CBills, kept: bool };
    for ([_]Case{ .{ .over = 0, .kept = true }, .{ .over = 1, .kept = false } }) |case| {
        u.purchase_price = (threshold - fabrication + case.over) * tuning.hq_ops.depot_labour_divisor;
        try std.testing.expectEqual(threshold + case.over, hq_ops.rebuildEstimate(&gs, u).?);
        try std.testing.expectEqual(case.kept, mercCompanyKeepsWreck(&gs, u));
    }
}

test "a merc company's depot pass fabricates the short components its bay may make, a batch at most, refuses a line its funds miss by a C-bill, and queues the hulls once they land" {
    // docs/p5d-conflict-world-design.md R8-D2; rules 13, 15.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8508 });
    defer gs.deinit();
    const batch = tuning.market.fab_max_qty;
    var npc: [batch + 2]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &((.{"LCT-1V"} ** (batch + 1)) ++ .{"SHD-2H"}), 0, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    for (npc) |uid| gs.unit(uid).?.markWrecked();
    const light = part_mod.componentFor("ct.structure", "LCT-1V");
    const medium = part_mod.componentFor("ct.structure", "SHD-2H");
    const light_quote = hq_ops.fabricationCost(&gs, .{ .merc_company = id }, light, batch).?;
    const medium_quote = hq_ops.fabricationCost(&gs, .{ .merc_company = id }, medium, 1).?;
    gs.hqs.getPtr(base).?.funds = light_quote + medium_quote - 1;
    const streams = gs.rng;
    try mercCompanyDepotPass(&gs, id);
    // The light line is fabricated to the batch limit; the medium one,
    // a C-bill short, waits with nothing spent on it.
    try std.testing.expectEqual(batch, hq_ops.comingToHq(&gs, base, light));
    try std.testing.expectEqual(@as(u32, 0), hq_ops.comingToHq(&gs, base, medium));
    try std.testing.expectEqual(medium_quote - 1, try mercCompanyFunds(&gs, id));
    for (std.enums.values(rng_mod.Stream)) |stream| try std.testing.expectEqual(streams.encode(stream), gs.rng.encode(stream));
    for (npc) |uid| try std.testing.expect(!hq_ops.hasJobForUnit(&gs, uid));

    // The components land in the base warehouse; the next pass queues as
    // many hulls as they cover.
    var days: u32 = 0;
    while (gs.stockCount(.{ .hq = base }, light) < batch) : (days += 1) {
        if (days == 400) return error.TestUnexpectedResult;
        gs.clock.day_index += 1;
        try hq_ops.runDaily(&gs);
    }
    gs.hqs.getPtr(base).?.funds = 0;
    try mercCompanyDepotPass(&gs, id);
    for (npc[0..batch]) |uid| try std.testing.expectEqual(base, jobOnForTest(&gs, uid).?.hq);
    for (npc[batch..]) |uid| try std.testing.expect(!hq_ops.hasJobForUnit(&gs, uid));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = base }, light));
}

test "a merc company's depot pass fabricates a component once: a queued, a started and a landed fabrication each cover the demand, with no second job or debit" {
    // docs/p5d-conflict-world-design.md R8-D2; `hq_ops.comingToHq` counts a
    // fabrication job until its part lands.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8513 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    gs.unit(npc[0]).?.markWrecked(); // one component short
    const ct = part_mod.componentFor("ct.structure", "SHD-2H");
    try mercCompanyDepotPass(&gs, id);
    const funds = try mercCompanyFunds(&gs, id);
    const Fabrications = struct {
        fn count(g: *GameState) usize {
            var n: usize = 0;
            for (g.bay_jobs.items) |j| n += @intFromBool(j.kind == .fabrication);
            return n;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), Fabrications.count(&gs));
    try std.testing.expect(gs.bay_jobs.items[0].started_day == null);

    // Queued: the next pass makes no second job.
    try mercCompanyDepotPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), Fabrications.count(&gs));
    try std.testing.expectEqual(funds, try mercCompanyFunds(&gs, id));

    // Started, its part not landed: still no second job and no debit.
    gs.clock.day_index += 1;
    try hq_ops.runDaily(&gs);
    const job = gs.bay_jobs.items[0];
    try std.testing.expect(job.started_day != null and gs.clock.day_index < job.done_day.?);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = base }, ct));
    try mercCompanyDepotPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), Fabrications.count(&gs));
    try std.testing.expectEqual(funds, try mercCompanyFunds(&gs, id));

    // Landed: the pass queues the hull with the part and fabricates nothing.
    while (Fabrications.count(&gs) > 0) {
        gs.clock.day_index += 1;
        try hq_ops.runDaily(&gs);
    }
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.{ .hq = base }, ct));
    try mercCompanyDepotPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 0), Fabrications.count(&gs));
    try std.testing.expectEqual(base, jobOnForTest(&gs, npc[0]).?.hq);
    try std.testing.expectEqual(funds, try mercCompanyFunds(&gs, id));
}

test "a merc company's owned count holds a hull on the bench and a kept wreck, so it wants no replacement, but not a wreck it writes off; neither fields" {
    // docs/p5d-conflict-world-design.md R8-D4.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8509 });
    defer gs.deinit();
    const band = merc_band.find("band_1_2").?;
    const line = merc_band.lineTarget(band);
    const units = try std.testing.allocator.alloc(types.UnitId, line);
    defer std.testing.allocator.free(units);
    const chassis = try std.testing.allocator.alloc([]const u8, line);
    defer std.testing.allocator.free(chassis);
    @memset(chassis, "LCT-1V");
    const id = try depotCompanyForTest(&gs, band.key, chassis, 5_000_000, units);
    const base = mercCompanyBaseHq(&gs, id).?;
    // One on the bench, one a wreck its base holds the component for.
    try gs.addStock(.{ .hq = base }, try destroyStructureForTest(&gs, units[0], "la."), 1);
    try std.testing.expect(try hq_ops.queueDepotRepair(&gs, units[0]));
    try hq_ops.runDaily(&gs);
    try std.testing.expect(gs.unit(units[0]).?.inShop());
    gs.unit(units[1]).?.markWrecked();
    try gs.addStock(.{ .hq = base }, @import("../domain/part.zig").componentFor("ct.structure", "LCT-1V"), 1);
    try std.testing.expectEqual(line, mercCompanyHullCounts(&gs, id).meks);
    try std.testing.expectEqual(line - 2, mercCompanyFieldableCounts(&gs, id).meks);
    try std.testing.expect(!mercCompanyNeedsHull(band, mercCompanyHullCounts(&gs, id), .mek));
    // A scrap wreck is written off: the line is one short and a hull is wanted.
    gs.unit(units[2]).?.markWreckedBy(.scrap);
    try std.testing.expectEqual(line - 1, mercCompanyHullCounts(&gs, id).meks);
    try mercCompanyDepotPass(&gs, id);
    try std.testing.expect(gs.unit(units[2]) == null);
    try std.testing.expectEqual(line - 1, mercCompanyHullCounts(&gs, id).meks);
    try std.testing.expect(mercCompanyNeedsHull(band, mercCompanyHullCounts(&gs, id), .mek));
    try std.testing.expectEqual(line - 3, mercCompanyFieldableCounts(&gs, id).meks);
}

test "each merc company rebuilds from its own base's stock and bay alone, never another company's or the player's" {
    // docs/p5d-conflict-world-design.md R8; rules 22, 23, 71.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8510 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    var a_units: [1]types.UnitId = undefined;
    var b_units: [1]types.UnitId = undefined;
    const a = try depotCompanyForTest(&gs, "band_4", &.{"WHM-6R"}, 5_000_000, &a_units);
    const b = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 5_000_000, &b_units);
    const a_base = mercCompanyBaseHq(&gs, a).?;
    const b_base = mercCompanyBaseHq(&gs, b).?;
    const ct = @import("../domain/part.zig").componentFor("ct.structure", "WHM-6R");
    // A's base holds its component; B's holds none; the player's holds both.
    try gs.addStock(.{ .hq = a_base }, ct, 1);
    try gs.addStock(.{ .hq = home }, ct, 2);
    for ([_]types.UnitId{ a_units[0], b_units[0] }) |uid| gs.unit(uid).?.markWrecked();
    const player_load = hq_ops.bayLoad(&gs, home);
    const player_jobs = gs.bay_jobs.items.len;
    gs.clock.day_index = 7;
    try @import("maintenance.zig").runWeeklyService(&gs);
    try std.testing.expectEqual(a_base, jobOnForTest(&gs, a_units[0]).?.hq);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = a_base }, ct));
    try std.testing.expect(gs.unit(b_units[0]) == null);
    for (gs.bay_jobs.items) |j| try std.testing.expect(j.hq != b_base);
    try std.testing.expectEqual(@as(u32, 2), gs.stockCount(.{ .hq = home }, ct));
    try std.testing.expectEqual(player_load, hq_ops.bayLoad(&gs, home));
    try std.testing.expectEqual(player_jobs + 1, gs.bay_jobs.items.len);
}

test "an NPC tech's bay accident wounds them on .rivals, admits them, earns no award, writes no line, and hands their hull only to a free tech of their own company" {
    // docs/p5d-conflict-world-design.md R8-D5; rules 22, 57.
    const toe = @import("toe.zig");
    var found = false;
    for (8600..8600 + 4000) |seed| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        // A player hull with its own tech: not the NPC accident's to touch.
        const co = try gs.createForce("Alpha", .company, .none);
        const mine = try gs.addUnit("SHD-2H");
        try toe.assignUnit(&gs, mine, co, .none);
        const player_tech = try gs.hirePerson("Player", "Tech", .tech_mek);
        gs.person(player_tech).?.assigned_force = co;
        try @import("crew.zig").assignSlot(&gs, mine, .tech, player_tech);
        var npc: [1]types.UnitId = undefined;
        const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, &npc);
        const free = try gs.hirePerson("Npc", "Free", .tech_mek);
        gs.person(free).?.outfit = .{ .merc_company = id };
        gs.person(free).?.assigned_force = mercCompanyForce(&gs, id).?;
        const hurt = gs.unit(npc[0]).?.tech;
        gs.unit(npc[0]).?.status = .repairing;
        try gs.bay_jobs.append(gs.allocator(), .{ .hq = mercCompanyBaseHq(&gs, id).?, .kind = .depot_repair, .unit = npc[0], .duration_days = 1, .queued_day = 0, .started_day = 0, .done_day = 0, .cost = 0 });
        const streams = gs.rng;
        const logs = gs.event_log.items.len;
        try hq_ops.runDaily(&gs);
        const p = gs.person(hurt).?;
        if (p.status != .wounded) continue;
        found = true;
        try std.testing.expect(!hq_ops.hasJobForUnit(&gs, npc[0]));
        try std.testing.expectEqual(@as(usize, 1), p.injuries.items.len);
        try std.testing.expect(p.medbay_admitted);
        try std.testing.expectEqual(@as(usize, 0), p.awards.items.len);
        try std.testing.expectEqual(logs, gs.event_log.items.len);
        for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) try std.testing.expectEqual(streams.encode(stream), gs.rng.encode(stream));
        try std.testing.expectEqual(free, gs.unit(npc[0]).?.tech);
        try std.testing.expectEqual(player_tech, gs.unit(mine).?.tech);
        try std.testing.expectEqual(@import("../domain/person.zig").Status.active, gs.person(player_tech).?.status);
        break;
    }
    try std.testing.expect(found);
}

/// One merc company, built by hand, on the eve of a weekly service: a scrap
/// wreck it writes off, a cored wreck whose component its base holds, and a
/// cored light wreck whose component it fabricates. No player company and
/// no commander. For tests.
fn npcDepotEveForTest(gs: *GameState, units: *[3]types.UnitId) !types.MercCompanyId {
    for (0..types.days_per_week - 1) |_| gs.clock.advance();
    const id = try depotCompanyForTest(gs, "band_1_2", &.{ "SHD-2H", "SHD-2H", "LCT-1V" }, 5_000_000, units);
    gs.unit(units[0]).?.markWreckedBy(.scrap);
    for (units[1..]) |uid| gs.unit(uid).?.markWrecked();
    try gs.addStock(.{ .hq = mercCompanyBaseHq(gs, id).? }, @import("../domain/part.zig").componentFor("ct.structure", "SHD-2H"), 1);
    return id;
}

test "advance_day over a weekly day with an NPC write-off, rebuild queue and fabrication leaves the campaign unchanged at every allocation failure" {
    // Rules 11, 17, 69.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 8701 });
    var units: [3]types.UnitId = undefined;
    const id = try npcDepotEveForTest(&gs, &units);
    const base = mercCompanyBaseHq(&gs, id).?;
    const light = @import("../domain/part.zig").componentFor("ct.structure", "LCT-1V");
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expectEqual(@as(u32, types.days_per_week), gs.clock.day_index);
            try std.testing.expect(gs.unit(units[0]) == null);
            try std.testing.expectEqual(base, jobOnForTest(&gs, units[1]).?.hq);
            try std.testing.expectEqual(@as(u32, 1), hq_ops.comingToHq(&gs, base, light));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

/// One merc company, built by hand, whose one depot job falls due
/// tomorrow, a day of no weekly service. For tests.
fn npcBayDueForTest(gs: *GameState, units: *[1]types.UnitId) !types.MercCompanyId {
    const id = try depotCompanyForTest(gs, "band_1_2", &.{"SHD-2H"}, 5_000_000, units);
    gs.unit(units[0]).?.status = .repairing;
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = mercCompanyBaseHq(gs, id).?, .kind = .depot_repair, .unit = units[0], .duration_days = 1, .queued_day = 0, .started_day = 0, .done_day = 1, .cost = 10_000 });
    return id;
}

test "a bay day completing an NPC depot job with a bay accident leaves the campaign unchanged at every allocation failure" {
    // Rules 11, 17, 69.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    // The first seed whose completion puts the job's tech in the medbay.
    const seed: u64 = for (8702..8702 + 4096) |candidate| {
        var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
        defer probe.deinit();
        var units: [1]types.UnitId = undefined;
        _ = try npcBayDueForTest(&probe, &units);
        const tech = probe.unit(units[0]).?.tech;
        _ = try commands.execute(&probe, .advance_day);
        if (!hq_ops.hasJobForUnit(&probe, units[0]) and probe.person(tech).?.status == .wounded) break candidate;
    } else return error.TestUnexpectedResult;

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = seed });
    var units: [1]types.UnitId = undefined;
    const id = try npcBayDueForTest(&gs, &units);
    const tech = gs.unit(units[0]).?.tech;
    const funds = try mercCompanyFunds(&gs, id);
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expect(!hq_ops.hasJobForUnit(&gs, units[0]));
            try std.testing.expectEqual(unit.UnitStatus.ready, gs.unit(units[0]).?.status);
            try std.testing.expectEqual(@import("../domain/person.zig").Status.wounded, gs.person(tech).?.status);
            try std.testing.expectEqual(funds - 10_000, try mercCompanyFunds(&gs, id));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

// ---- The merc company's parts procurement (docs/p5d-conflict-world-design.md R9b) ----

/// Destroy unit `uid`'s slot `slot_key` and return its part key. For tests.
fn destroySlotForTest(gs: *GameState, uid: types.UnitId, slot_key: []const u8) ![]const u8 {
    for (gs.unit(uid).?.slots.items) |*s| if (std.mem.eql(u8, s.slot_key, slot_key)) {
        s.condition = .destroyed;
        return s.part_key;
    };
    return error.TestUnexpectedResult;
}

/// An ordinary part listing of `key` on HQ `hq`'s own board, `quantity` at
/// `price`, available from `available_after`. Returns its id. For tests.
fn partListingForTest(gs: *GameState, hq: types.HqId, key: []const u8, price: types.CBills, quantity: u32, available_after: u32) !types.ListingId {
    const id: types.ListingId = @enumFromInt(gs.next_listing_id);
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = id, .kind = .part, .item_key = key, .rarity = .uncommon, .price = price, .quantity = quantity, .hq = hq, .expires_day = 60, .available_after = available_after });
    return id;
}

/// The index of listing `id` on the market, if it is still there. For tests.
fn listingIndexForTest(gs: *const GameState, id: types.ListingId) ?usize {
    for (gs.market_listings.items, 0..) |l, i| if (l.id == id) return i;
    return null;
}

test "a merc company buys a part off its own board from the cheapest listing its funds cover, below its reserve floor too, ties in board order, and never a black-market, unavailable or other board's listing" {
    // docs/p5d-conflict-world-design.md R9b-D2, R13-D2 (parts are recovery
    // and spend within funds alone, below the reserve floor); rules 3, 22,
    // 23.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9601 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 1_000_000, &npc);
    const other = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 1_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    const day = gs.clock.day_index;
    _ = try partListingForTest(&gs, mercCompanyBaseHq(&gs, other).?, "ppc", 100, 1, 0);
    _ = try partListingForTest(&gs, base, "ppc", 300, 1, 0);
    const fence = try partListingForTest(&gs, base, "ppc", 200, 1, 0);
    gs.market_listings.items[listingIndexForTest(&gs, fence).?].black_market = true;
    _ = try partListingForTest(&gs, base, "ppc", 200, 1, day + 1);
    const cheapest = try partListingForTest(&gs, base, "ppc", 250, 1, 0);
    _ = try partListingForTest(&gs, base, "ppc", 250, 1, 0);
    _ = try partListingForTest(&gs, base, "mlas", 50, 1, 0);
    try std.testing.expectEqual(listingIndexForTest(&gs, cheapest), try mercCompanyPartListing(&gs, id, "ppc", day));
    // A C-bill short of the cheapest, nothing qualifies; at its price, far
    // below the reserve floor, it does.
    try std.testing.expect(try mercCompanyReserveFloor(&gs, id) > 250);
    gs.hqs.getPtr(base).?.funds = 249;
    try std.testing.expectEqual(@as(?usize, null), try mercCompanyPartListing(&gs, id, "ppc", day));
    gs.hqs.getPtr(base).?.funds = 250;
    try std.testing.expectEqual(listingIndexForTest(&gs, cheapest), try mercCompanyPartListing(&gs, id, "ppc", day));
}

/// One merc company built by hand around one standing WHM-6R with both PPCs,
/// a medium laser and its left arm's structure shot away (a component its
/// level-1 bay cannot make), and one PPC on its base's board at 200,000.
/// For tests.
const PartsPassFixture = struct { id: types.MercCompanyId, unit: types.UnitId, component: []const u8, listing: types.ListingId };

fn partsPassFixtureForTest(gs: *GameState) !PartsPassFixture {
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(gs, "band_1_2", &.{"WHM-6R"}, 50_000_000, &npc);
    const base = mercCompanyBaseHq(gs, id).?;
    for ([_][]const u8{ "ra.ppc.1", "la.ppc.1", "rt.mlas.1" }) |slot| _ = try destroySlotForTest(gs, npc[0], slot);
    const component = try destroyStructureForTest(gs, npc[0], "la.");
    try std.testing.expect(!hq_ops.canFabricate(gs, base, component));
    const listing = try partListingForTest(gs, base, "ppc", 200_000, 1, 0);
    return .{ .id = id, .unit = npc[0], .component = component, .listing = listing };
}

test "a merc company's parts pass works its components ledger, then its spares ledger, each line off its own board first and the rest by one catalogue order, quietly, and a second pass the same week places nothing new" {
    // docs/p5d-conflict-world-design.md R9b, R9b-D2, R9-D4; rules 3, 57.
    // The first seed whose three orders are all sourced, so every line is
    // covered after one pass.
    const seed: u64 = for (9610..9610 + 200) |candidate| {
        var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
        defer probe.deinit();
        const fx = try partsPassFixtureForTest(&probe);
        try mercCompanyPartsPass(&probe, fx.id);
        var sourced = probe.part_orders.items.len == 3;
        for (probe.part_orders.items) |o| sourced = sourced and o.status == .in_transit;
        if (sourced) break candidate;
    } else return error.TestUnexpectedResult;
    var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    const fx = try partsPassFixtureForTest(&gs);
    const site: types.Site = .{ .hq = mercCompanyBaseHq(&gs, fx.id).? };
    const funds = try mercCompanyFunds(&gs, fx.id);
    const ledger = gs.ledger.transactions.items.len;
    const logs = gs.event_log.items.len;
    const streams = gs.rng;
    try mercCompanyPartsPass(&gs, fx.id);
    // The component first, then the PPC the board did not cover, then the
    // medium laser no board shows.
    const Want = struct { key: []const u8, quantity: u32 };
    const want = [_]Want{ .{ .key = fx.component, .quantity = 1 }, .{ .key = "ppc", .quantity = 1 }, .{ .key = "mlas", .quantity = 1 } };
    try std.testing.expectEqual(want.len, gs.part_orders.items.len);
    var paid: types.CBills = 200_000;
    for (gs.part_orders.items, want) |o, w| {
        try std.testing.expectEqualStrings(w.key, o.part_key);
        try std.testing.expectEqual(w.quantity, o.quantity);
        try std.testing.expect(std.meta.eql(site, o.dest));
        try std.testing.expectEqual(sites.orderPrice(&gs, .{ .merc_company = fx.id }, part_mod.find(w.key).?, w.quantity), o.cost);
        paid += o.cost;
    }
    // The board's PPC is on the shelf, its listing gone.
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(site, "ppc"));
    try std.testing.expectEqual(@as(?usize, null), listingIndexForTest(&gs, fx.listing));
    try std.testing.expectEqual(funds - paid, try mercCompanyFunds(&gs, fx.id));
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(logs, gs.event_log.items.len);
    for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) try std.testing.expectEqual(streams.encode(stream), gs.rng.encode(stream));

    // Every line is covered: a second pass the same week places nothing.
    const after = try mercCompanyFunds(&gs, fx.id);
    const rivals_stream = gs.rng.encode(.rivals);
    try mercCompanyPartsPass(&gs, fx.id);
    try std.testing.expectEqual(want.len, gs.part_orders.items.len);
    try std.testing.expectEqual(after, try mercCompanyFunds(&gs, fx.id));
    try std.testing.expectEqual(rivals_stream, gs.rng.encode(.rivals));
}

test "a merc company's parts pass orders no more than its base's room for the key, and nothing once the room is gone" {
    // docs/p5d-conflict-world-design.md R9b-D2; ARCH §9.8; rule 13.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9620 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 50_000_000, &npc);
    const site: types.Site = .{ .hq = mercCompanyBaseHq(&gs, id).? };
    for ([_][]const u8{ "rt.mlas.1", "lt.mlas.1" }) |slot| _ = try destroySlotForTest(&gs, npc[0], slot);
    // Fill the warehouse to one medium laser's room.
    while (sites.orderRoom(&gs, site, "mlas").? > 1) try gs.addStock(site, "provisions", 1);
    try std.testing.expectEqual(@as(?u32, 1), sites.orderRoom(&gs, site, "mlas"));
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), gs.part_orders.items.len);
    try std.testing.expectEqual(@as(u32, 1), gs.part_orders.items[0].quantity);
    // No room left: the line waits, with nothing drawn or spent.
    while (sites.orderRoom(&gs, site, "mlas").? > 0) try gs.addStock(site, "provisions", 1);
    const funds = try mercCompanyFunds(&gs, id);
    const rivals_stream = gs.rng.encode(.rivals);
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), gs.part_orders.items.len);
    try std.testing.expectEqual(funds, try mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(rivals_stream, gs.rng.encode(.rivals));
    // A base already over its capacity has no room either.
    try gs.addStock(site, "provisions", 1);
    try std.testing.expectEqual(@as(?u32, null), sites.orderRoom(&gs, site, "mlas"));
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), gs.part_orders.items.len);
    try std.testing.expectEqual(funds, try mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(rivals_stream, gs.rng.encode(.rivals));
}

test "a merc company's parts line its funds miss by a C-bill waits for the next pass with nothing consumed, and is ordered once its funds cover it" {
    // docs/p5d-conflict-world-design.md R9b-D2; rules 11, 13.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9630 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 0, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    _ = try destroySlotForTest(&gs, npc[0], "rt.mlas.1");
    const quote = sites.orderPrice(&gs, .{ .merc_company = id }, part_mod.find("mlas").?, 1);
    gs.hqs.getPtr(base).?.funds = quote - 1;
    const before = digest.stateHash(&gs);
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    gs.hqs.getPtr(base).?.funds = quote;
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(@as(usize, 1), gs.part_orders.items.len);
}

test "a component its bay is rated to fabricate is fabricated by the depot pass, never bought or ordered by the parts pass" {
    // docs/p5d-conflict-world-design.md R8-D2, R9b; ARCH §9.8's structural-parts guarantee.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9640 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"SHD-2H"}, 50_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    const component = try destroyStructureForTest(&gs, npc[0], "la.");
    try std.testing.expect(hq_ops.canFabricate(&gs, base, component));
    const listing = try partListingForTest(&gs, base, component, 1, 5, 0);
    gs.clock.day_index = 7;
    try @import("maintenance.zig").runWeeklyService(&gs);
    try std.testing.expectEqual(@as(u32, 1), hq_ops.comingToHq(&gs, base, component));
    var fabrications: usize = 0;
    for (gs.bay_jobs.items) |j| fabrications += @intFromBool(j.kind == .fabrication and j.hq == base);
    try std.testing.expectEqual(@as(usize, 1), fabrications);
    try std.testing.expectEqual(@as(usize, 0), gs.part_orders.items.len);
    try std.testing.expectEqual(@as(u32, 5), gs.market_listings.items[listingIndexForTest(&gs, listing).?].quantity);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = base }, component));
}

test "a merc company's shot-away weapon and its standing hull's arm come back by the player's rules: the component ordered and landed before the depot job, the spare on the shelf before it is fitted, all quietly" {
    // docs/p5d-conflict-world-design.md R7, R8, R9b; criterion: the parts pass
    // closes the repair loop within a bounded number of weekly passes.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9650 });
    defer gs.deinit();
    var npc: [2]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{ "SHD-2H", "WHM-6R" }, 200_000_000, &npc);
    const base = mercCompanyBaseHq(&gs, id).?;
    const spare_slot = for (gs.unit(npc[0]).?.slots.items) |s| {
        if (s.class == .weapon) break s.slot_key;
    } else return error.TestUnexpectedResult;
    const spare = try destroySlotForTest(&gs, npc[0], spare_slot);
    const component = try destroyStructureForTest(&gs, npc[1], "la.");
    try std.testing.expect(!hq_ops.canFabricate(&gs, base, component));
    var component_ordered: ?u32 = null;
    var component_landed: ?u32 = null;
    var depot_queued: ?u32 = null;
    var spare_at_base: ?u32 = null;
    var spare_fitted: ?u32 = null;
    var arm_fixed: ?u32 = null;
    while (gs.clock.day_index < 150 and (spare_fitted == null or arm_fixed == null)) {
        _ = try commands.execute(&gs, .advance_day);
        const day = gs.clock.day_index;
        for (gs.part_orders.items) |o| if (std.meta.eql(o.dest, types.Site{ .hq = base })) {
            if (std.mem.eql(u8, o.part_key, component)) {
                if (component_ordered == null and o.status != .failed) component_ordered = day;
                if (component_landed == null and o.status == .delivered) component_landed = day;
            }
            // A spare that lands on a weekly day is fitted that day.
            if (spare_at_base == null and std.mem.eql(u8, o.part_key, spare) and o.status == .delivered) spare_at_base = day;
        };
        if (depot_queued == null and hq_ops.hasJobForUnit(&gs, npc[1])) depot_queued = day;
        if (spare_at_base == null and gs.stockCount(.{ .hq = base }, spare) > 0) spare_at_base = day;
        const slot_ok = for (gs.unit(npc[0]).?.slots.items) |s| {
            if (std.mem.eql(u8, s.slot_key, spare_slot)) break s.condition == .ok;
        } else false;
        if (spare_fitted == null and slot_ok) spare_fitted = day;
        const arm_ok = for (gs.unit(npc[1]).?.slots.items) |s| {
            if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, "la.")) break s.condition == .ok;
        } else false;
        if (arm_fixed == null and arm_ok) arm_fixed = day;
    }
    const missing = error.TestUnexpectedResult;
    try std.testing.expect((component_ordered orelse return missing) < (component_landed orelse return missing));
    try std.testing.expect(component_landed.? <= (depot_queued orelse return missing));
    try std.testing.expect(depot_queued.? < (arm_fixed orelse return missing));
    try std.testing.expect((spare_at_base orelse return missing) <= (spare_fitted orelse return missing));
    for (gs.event_log.items) |e| try std.testing.expect(e.category != .delivery);
}

test "each merc company buys only off its own base's board and receives its orders only at its own base, never from another company's board or stock or the player's" {
    // docs/p5d-conflict-world-design.md R9b; rules 22, 23, 71.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9660 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    try gs.addStock(.{ .hq = home }, "ppc", 3);
    var a_units: [1]types.UnitId = undefined;
    var b_units: [1]types.UnitId = undefined;
    const a = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 50_000_000, &a_units);
    const b = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 9_000_000, &b_units);
    const a_base = mercCompanyBaseHq(&gs, a).?;
    const b_base = mercCompanyBaseHq(&gs, b).?;
    // B's base has no logistics admin, its desk taken by HR admins so its
    // facilities still run at their built level; A's is fully staffed.
    for (gs.people.values()) |*p| if (p.posted_hq == b_base and p.role == .admin_logistics) {
        p.role = .admin_hr;
    };
    hq_ops.refreshHqStaffing(&gs);
    try std.testing.expect(hq_ops.hqStaff(&gs, a_base, .admin_logistics).count > 0);
    try std.testing.expectEqual(@as(u32, 0), hq_ops.hqStaff(&gs, b_base, .admin_logistics).count);
    for ([_]types.UnitId{ a_units[0], b_units[0] }) |uid| _ = try destroySlotForTest(&gs, uid, "ra.ppc.1");
    // Only A's board shows a PPC; A's base will hold one, the player's three.
    const listing = try partListingForTest(&gs, a_base, "ppc", 200_000, 2, 0);
    const player_orders = gs.part_orders.items.len;
    try mercCompanyPartsPass(&gs, b);
    try mercCompanyPartsPass(&gs, a);
    // A bought off its own board; B, with no listing on its board, ordered
    // to its own base, and A's shelf never covered its line.
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.{ .hq = a_base }, "ppc"));
    try std.testing.expectEqual(@as(u32, 1), gs.market_listings.items[listingIndexForTest(&gs, listing).?].quantity);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = b_base }, "ppc"));
    try std.testing.expectEqual(player_orders + 1, gs.part_orders.items.len);
    const order = gs.part_orders.items[player_orders];
    try std.testing.expect(std.meta.eql(types.Site{ .hq = b_base }, order.dest));
    try std.testing.expectEqualStrings("ppc", order.part_key);
    try std.testing.expectEqual(@as(u32, 3), gs.stockCount(.{ .hq = home }, "ppc"));
    // B's ledger reads its own shelf alone.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (try hq_ops.spareDemand(arena.allocator(), &gs, .{ .hq = b_base })) |line| if (std.mem.eql(u8, line.key, "ppc")) {
        try std.testing.expectEqual(@as(u32, 0), line.on_hand);
    };
}

/// One merc company, built by hand, on the eve of a weekly service whose
/// parts pass buys a PPC off its board and orders a medium laser and a heavy
/// arm assembly, buys a ton of armour off its board and orders the other its
/// armour line wants, and whose depot pass fabricates a light wreck's
/// component: a WHM-6R missing a PPC, a medium laser and its left arm's
/// structure, a wrecked LCT-1V and a SHD-2H, the WHM-6R's and the SHD-2H's
/// armour at 60 per cent. No player company and no commander. For tests.
fn npcPartsEveForTest(gs: *GameState, units: *[3]types.UnitId) !types.MercCompanyId {
    for (0..types.days_per_week - 1) |_| gs.clock.advance();
    const id = try depotCompanyForTest(gs, "band_1_2", &.{ "WHM-6R", "LCT-1V", "SHD-2H" }, 50_000_000, units);
    const base = mercCompanyBaseHq(gs, id).?;
    for ([_][]const u8{ "ra.ppc.1", "rt.mlas.1" }) |slot| _ = try destroySlotForTest(gs, units[0], slot);
    _ = try destroyStructureForTest(gs, units[0], "la.");
    gs.unit(units[1]).?.markWrecked();
    for ([_]types.UnitId{ units[0], units[2] }) |uid| gs.unit(uid).?.armor_pct = 60;
    _ = try partListingForTest(gs, base, "ppc", 200_000, 1, 0);
    _ = try partListingForTest(gs, base, "armor", 10_000, 1, 0);
    return id;
}

test "advance_day over a weekly day with NPC board part buys, an armour line's board buy and order, a sourced and a failed catalogue order and a fabrication leaves the campaign unchanged at every allocation failure" {
    // Rules 11, 17, 69; docs/p5d-conflict-world-design.md R9b, R13-D7.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    const Outcome = struct {
        fn of(g: *GameState, id: types.MercCompanyId) struct { sourced: usize, failed: usize, bought: bool, fabricating: bool, armor_bought: bool, armor_ordered: bool } {
            const base = mercCompanyBaseHq(g, id).?;
            var sourced: usize = 0;
            var failed: usize = 0;
            var armor_ordered = false;
            for (g.part_orders.items) |o| if (std.meta.eql(o.dest, types.Site{ .hq = base })) {
                sourced += @intFromBool(o.status == .in_transit);
                failed += @intFromBool(o.status == .failed);
                armor_ordered = armor_ordered or std.mem.eql(u8, o.part_key, "armor");
            };
            var fabricating = false;
            for (g.bay_jobs.items) |j| fabricating = fabricating or (j.kind == .fabrication and j.hq == base);
            return .{ .sourced = sourced, .failed = failed, .bought = g.stockCount(.{ .hq = base }, "ppc") == 1, .fabricating = fabricating, .armor_bought = g.stockCount(.{ .hq = base }, "armor") == 1, .armor_ordered = armor_ordered };
        }
        fn all(got: anytype) bool {
            return got.sourced > 0 and got.failed > 0 and got.bought and got.fabricating and got.armor_bought and got.armor_ordered;
        }
    };
    // The first seed whose weekly day has every outcome.
    const seed: u64 = for (9670..9670 + 400) |candidate| {
        var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
        defer probe.deinit();
        var units: [3]types.UnitId = undefined;
        const id = try npcPartsEveForTest(&probe, &units);
        _ = try commands.execute(&probe, .advance_day);
        if (Outcome.all(Outcome.of(&probe, id))) break candidate;
    } else return error.TestUnexpectedResult;

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = seed });
    var units: [3]types.UnitId = undefined;
    const id = try npcPartsEveForTest(&gs, &units);
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expect(Outcome.all(Outcome.of(&gs, id)));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

test "a merc company's armour line wants one ton per unit at its base below full armour, none for a wreck or a unit away, buys off its board first and orders the rest at once, and the next weekly repairs patch each" {
    // docs/p5d-conflict-world-design.md R13-D7, R9b-D1: an NPC policy line
    // beside the player's ledgers, which list no unit armour.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9701 });
    defer gs.deinit();
    var npc: [4]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{ "SHD-2H", "SHD-2H", "SHD-2H", "LCT-1V" }, 50_000_000, &npc);
    const site: types.Site = .{ .hq = mercCompanyBaseHq(&gs, id).? };
    for (npc[0..3]) |uid| gs.unit(uid).?.armor_pct = 60;
    gs.unit(npc[3]).?.markWrecked();
    gs.unit(npc[3]).?.armor_pct = 10;
    var line = try mercCompanyArmorDemand(&gs, id);
    try std.testing.expectEqualStrings("armor", line.key);
    try std.testing.expectEqual(@as(u32, 3), line.need);
    try std.testing.expectEqual(@as(u32, 0), line.on_hand + line.coming);
    try std.testing.expectEqual(@as(u32, 3), line.short);
    const board_ton = try partListingForTest(&gs, site.hq, "armor", 10_000, 1, 0);
    // The order's roll sources it or not; either way it is placed once.
    try mercCompanyPartsPass(&gs, id);
    try std.testing.expectEqual(@as(?usize, null), listingIndexForTest(&gs, board_ton));
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(site, "armor"));
    var ordered: usize = 0;
    for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, "armor")) {
        try std.testing.expect(std.meta.eql(site, o.dest));
        try std.testing.expectEqual(@as(u32, 2), o.quantity);
        ordered += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), ordered);
    if (gs.part_orders.items[gs.part_orders.items.len - 1].status == .in_transit) {
        // On hand and coming cover the line: a second pass places nothing.
        line = try mercCompanyArmorDemand(&gs, id);
        try std.testing.expectEqual(@as(u32, 0), line.short);
        const orders = gs.part_orders.items.len;
        try mercCompanyPartsPass(&gs, id);
        try std.testing.expectEqual(orders, gs.part_orders.items.len);
    }
    // Three tons on the shelf: the next weekly repairs patch each standing
    // unit once, from its base's stock, and the wreck not at all.
    try gs.addStock(site, "armor", 2);
    try @import("maintenance.zig").runWeeklyService(&gs);
    for (npc[0..3]) |uid| try std.testing.expectEqual(60 + tuning.maintenance.armor_patch_pct, gs.unit(uid).?.armor_pct);
    // The wreck, kept or written off by the depot pass, is never patched.
    if (gs.unit(npc[3])) |wreck| try std.testing.expectEqual(@as(u8, 10), wreck.armor_pct);

    // A company away from its base wants none there: its units' field work
    // is not its base's.
    gs.force(mercCompanyForce(&gs, id).?).?.location_planet = "galatea";
    const contract: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), contract, .{ .id = contract, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .active, .assigned_company = mercCompanyForce(&gs, id).?, .start_day = gs.clock.day_index, .end_day = gs.clock.day_index + 60 });
    try std.testing.expect(!posture.isCompanyHome(&gs, mercCompanyForce(&gs, id).?));
    try std.testing.expectEqual(@as(u32, 0), (try mercCompanyArmorDemand(&gs, id)).need);
}

test "a merc company is whole with nothing to work, repairing while every part it needs is on hand or coming, and awaiting parts while one is neither" {
    // docs/p5d-conflict-world-design.md §L9, R13-D8.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9702 });
    defer gs.deinit();
    var npc: [1]types.UnitId = undefined;
    const id = try depotCompanyForTest(&gs, "band_1_2", &.{"WHM-6R"}, 50_000_000, &npc);
    const site: types.Site = .{ .hq = mercCompanyBaseHq(&gs, id).? };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(RepairState.whole, try mercCompanyRepairState(a, &gs, id));
    // A damaged slot is hours alone: repairing.
    for (gs.unit(npc[0]).?.slots.items) |*s| if (std.mem.eql(u8, s.slot_key, "rt.mlas.1")) {
        s.condition = .damaged;
    };
    try std.testing.expectEqual(RepairState.repairing, try mercCompanyRepairState(a, &gs, id));
    // Shot away, with nothing listed, on hand or coming: awaiting parts.
    _ = try destroySlotForTest(&gs, npc[0], "rt.mlas.1");
    try std.testing.expectEqual(RepairState.awaiting_parts, try mercCompanyRepairState(a, &gs, id));
    // Its spare coming: repairing again.
    try gs.part_orders.append(gs.allocator(), .{ .dest = site, .part_key = "mlas", .quantity = 1, .ordered_day = gs.clock.day_index, .eta_day = gs.clock.day_index + 5, .cost = 0, .status = .in_transit });
    try std.testing.expectEqual(RepairState.repairing, try mercCompanyRepairState(a, &gs, id));
    // On the bench with nothing short: repairing; its armour down with no
    // ton anywhere: awaiting parts.
    _ = gs.part_orders.pop();
    try gs.addStock(site, "mlas", 1);
    gs.unit(npc[0]).?.status = .repairing;
    try std.testing.expectEqual(RepairState.repairing, try mercCompanyRepairState(a, &gs, id));
    gs.unit(npc[0]).?.armor_pct = 90;
    try std.testing.expectEqual(RepairState.awaiting_parts, try mercCompanyRepairState(a, &gs, id));
}
