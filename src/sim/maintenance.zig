//! Weekly maintenance checks and repair work (Stage 5, ARCH §9.7), on a
//! tech-time budget: every hull needs an assigned tech, every tech has
//! weekly hours, and hulls nobody has hours for roll uncovered.
//! Adaptation of MekHQ's maintenance check: tech skill vs. a target number
//! from quality and conditions; failures drift quality A-ward and break parts.
//! Techs get hurt doing it, and free techs are swapped in when they do.

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const unit_mod = @import("../domain/unit.zig");
const part_mod = @import("../domain/part.zig");
const person_mod = @import("../domain/person.zig");
const chassis_mod = @import("../domain/chassis.zig");
const hq_ops = @import("hq_ops.zig");
const sites = @import("sites.zig");
const crew = @import("crew.zig");
const toe = @import("toe.zig");
const commander_mod = @import("../domain/commander.zig");
const GameState = @import("state.zig").GameState;
const founding = @import("founding.zig");
const posture = @import("posture.zig");
const readiness_m = @import("readiness.zig");
const rng_mod = @import("rng.zig");
const artillery_operations = @import("artillery_operations.zig");
const artillery_crew = @import("artillery_crew.zig");
const artillery_service = @import("artillery_service.zig");
const personnel = @import("personnel.zig");
const treasury = @import("treasury.zig");
const rivals = @import("rivals.zig");
const medical = @import("medical.zig");

/// Whose field and bay work a pass does (ARCHITECTURE.md §5 "Ownership";
/// docs/p5d-conflict-world-design.md R7, R8, §L principle 3): the units of
/// one outfit, worked by that outfit's own techs from the stock at its own
/// repair sites, its depot work queued at its own HQ's bay
/// (`hq_ops.bayScope`). The player's scope rolls on `.maintenance` (an
/// accident's days and wound on `.medical`), bills the outfit ledger by
/// company at the commander's `costMultBp(.repair)` and writes its log
/// lines. A merc company's rolls everything on `.rivals`, pays from its base
/// HQ's funds at the full rate (`rivals.chargeMercCompanyFunds`) and writes
/// no line (R7-D1, R7-D4, R8-D1, R8-D5).
pub const Scope = struct {
    outfit: types.Outfit,

    pub const player: Scope = .{ .outfit = .player };

    pub fn of(outfit: types.Outfit) Scope {
        return .{ .outfit = outfit };
    }

    pub fn isPlayer(self: Scope) bool {
        return self.outfit == .player;
    }

    pub fn owns(self: Scope, outfit: types.Outfit) bool {
        return std.meta.eql(self.outfit, outfit);
    }

    /// The stream a check, a broken part and an accident check roll on.
    pub fn stream(self: Scope) rng_mod.Stream {
        return if (self.isPlayer()) .maintenance else .rivals;
    }

    /// The stream an accident's days and wound roll on.
    pub fn woundStream(self: Scope) rng_mod.Stream {
        return if (self.isPlayer()) .medical else .rivals;
    }
};

/// One weekly pass's bill, gathered hull by hull and paid once by its
/// scope's payer (`Scope`).
const Bill = struct {
    scope: Scope,
    /// The player's per-company buckets (ARCH §11); empty for a merc company.
    by_company: []treasury.CompanyAmount = &.{},
    total: types.CBills = 0,

    /// The payer made ready before the pass changes any hull (rule 17): the
    /// player's buckets built and every ledger row reserved, so the posting
    /// cannot fail; a merc company's base HQ found (`CorruptSave` without
    /// one).
    fn init(gs: *GameState, alloc: std.mem.Allocator, scope: Scope) !Bill {
        if (!scope.isPlayer()) {
            _ = try rivals.mercCompanyBase(gs, scope.outfit.merc_company);
            return .{ .scope = scope };
        }
        const by_company = try treasury.companyBuckets(alloc, gs);
        try gs.reserveLedger(by_company.len + 1);
        return .{ .scope = scope, .by_company = by_company };
    }

    fn add(self: *Bill, gs: *GameState, force: types.ForceId, amount: types.CBills) void {
        self.total += amount;
        treasury.addToBucket(self.by_company, gs.companyOf(force), amount);
    }

    fn pay(self: Bill, gs: *GameState, note: []const u8) !void {
        if (!self.scope.isPlayer()) return rivals.chargeMercCompanyFunds(gs, self.scope.outfit.merc_company, self.total);
        try treasury.postAttributedCharge(gs, .maintenance, note, commander_mod.costMultBp(gs.commander, .repair), self.total, self.by_company);
    }
};

/// Hours a field repair costs the hull's tech (tuning.maintenance).
const hours_damaged_slot = tuning.maintenance.hours_damaged_slot;
const hours_destroyed_slot = tuning.maintenance.hours_destroyed_slot;
const hours_armor_patch = tuning.maintenance.hours_armor_patch;

/// Hours and labour for one field job on a slot (tuning.maintenance):
/// one rule for the weekly pass and the field repair push.
pub fn slotHours(wrecked: bool) u32 {
    return if (wrecked) hours_destroyed_slot else hours_damaged_slot;
}

pub fn slotLabour(part_key: []const u8, wrecked: bool) types.CBills {
    return @divTrunc(part_mod.cost(part_key), if (wrecked) tuning.maintenance.labour_destroyed_divisor else tuning.maintenance.labour_damaged_divisor);
}

/// Bill the push's repair labour and materials to `company`'s payer
/// (`Scope`): the player's books it belongs to, scaled by the commander's
/// bonus, or a merc company's base HQ funds at the full rate.
fn payRepairLabour(gs: *GameState, company: types.ForceId, labour: types.CBills) !void {
    if (labour <= 0) return;
    const scope = Scope.of(gs.forceOutfit(company));
    if (!scope.isPlayer()) return rivals.chargeMercCompanyFunds(gs, scope.outfit.merc_company, labour);
    const books = treasury.attributionFor(gs, company);
    try gs.postTransaction(.{
        .day = gs.clock.day_index,
        .amount = -types.applyBp(labour, commander_mod.costMultBp(gs.commander, .repair)),
        .category = .maintenance,
        .company = books.company,
        .contract = books.contract,
        .note = "repair labor & materials",
    });
}

/// Remaining weekly hours per tech, built lazily as hulls come up.
pub const HourBook = struct {
    map: std.AutoHashMapUnmanaged(types.PersonId, u32) = .empty,
    alloc: std.mem.Allocator,

    pub fn spend(self: *HourBook, gs: *GameState, tech: *const person_mod.Person, hours: u32, base_load: u32) !bool {
        const entry = try self.map.getOrPut(self.alloc, tech.id);
        if (!entry.found_existing) entry.value_ptr.* = techWeeklyHoursAvailable(gs, tech) -| base_load;
        if (entry.value_ptr.* < hours) return false;
        entry.value_ptr.* -= hours;
        return true;
    }
};

fn unitTonnage(u: *const unit_mod.Unit) u8 {
    return if (chassis_mod.find(u.chassis_key)) |d| d.tonnage else 50;
}

/// Weekly consumables a hull eats in maintenance: its price over the
/// tuned divisor. The employer's cost reckoning sums it by the month.
pub fn weeklyConsumables(u: *const unit_mod.Unit) types.CBills {
    return @divTrunc(u.purchase_price, tuning.maintenance.consumables_divisor);
}

/// Expected monthly maintenance consumables across `outfit` (52 weeks over
/// 12 months), for the employer's per-company cost: its hulls in service,
/// and for the player its artillery, which is the player's alone.
pub fn monthlyConsumablesEstimate(gs: *GameState, outfit: types.Outfit) types.CBills {
    var total: types.CBills = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or u.status == .mothballed or u.kind == .infantry) continue;
        total += weeklyConsumables(u);
    }
    if (outfit == .player) total += artillery_service.weeklyConsumablesTotal(gs);
    return @divTrunc(total * 52, 12);
}

/// The hull's tech if assigned and fit for duty today.
fn activeTech(gs: *GameState, u: *const unit_mod.Unit) ?*person_mod.Person {
    const t = gs.person(u.tech) orelse return null;
    return if (personnel.availableForDuty(t, gs.clock.day_index) and artillery_crew.personPresent(gs, t, sites.siteForForce(gs, u.force))) t else null;
}

pub const QualityDrift = enum { drop, hold, rise };

/// Pure weekly check target from quality, field conditions and actual coverage.
/// Source: ARCHITECTURE.md §9.9 and artillery operations design,
/// Condition, maintenance, repairs and shared hours. Skill and RNG remain separate inputs.
pub fn maintenanceTarget(quality: types.Quality, afield: bool, covered: bool) i32 {
    var target = tuning.maintenance.target_base + quality.maintenanceModifier();
    if (afield) target += tuning.maintenance.target_deployed;
    if (!covered) target += tuning.maintenance.target_uncovered;
    return target;
}

/// Classifies a maintenance result against its target under the weekly tech-time
/// rule (ARCHITECTURE.md §9.9), using margins in `data/tables/tuning.zon`.
pub fn qualityDrift(total: i32, target: i32) QualityDrift {
    if (total <= target - tuning.maintenance.quality_drop_margin) return .drop;
    if (total >= target + tuning.maintenance.quality_rise_margin) return .rise;
    return .hold;
}

// ── The weekly tech-time budget ──────────────────────────────────────

/// Weekly hours a hull wants from a regular tech: the class
/// table scaled by quality (a neglected machine fights back) and by an
/// exotic design (rare on the market, rare in the manuals).
pub fn hullHours(gs: *GameState, u: *const unit_mod.Unit) u32 {
    _ = gs;
    const design = chassis_mod.find(u.chassis_key);
    return maintenanceHoursFor(u.kind, if (design) |d| d.tonnage else 50, u.quality, if (design) |d| d.rarity == .very_rare else false);
}

/// Quality and rarity scale the shared Unit-kind maintenance-hours table.
/// Source: campaign maintenance policy, ARCHITECTURE.md §9.9.
pub fn maintenanceHoursFor(kind: unit_mod.UnitKind, tons: u8, quality: types.Quality, exotic: bool) u32 {
    const t = tuning.maintenance;
    const base = unit_mod.maintenanceHours(kind, tons);
    const q_bp: types.Bp = switch (quality) {
        .a => t.hours_quality_bp.a,
        .b => t.hours_quality_bp.b,
        .c => t.hours_quality_bp.c,
        .d => t.hours_quality_bp.d,
        .e => t.hours_quality_bp.e,
        .f => t.hours_quality_bp.f,
    };
    var hours = types.applyBp(@as(i64, base), q_bp);
    if (exotic) hours = types.applyBp(hours, t.hours_exotic_bp);
    return @intCast(@max(1, hours));
}

/// The same hull in this tech's hands: skill sets the pace.
pub fn techWeeklyHoursFor(gs: *GameState, tech: *const person_mod.Person, u: *const unit_mod.Unit) u32 {
    const role = unit_mod.techRoleFor(u.kind) orelse tech.role;
    return hoursForSkill(hullHours(gs, u), tech.skill(role.primarySkill()) orelse 7);
}

/// Technician skill scales an already quality-adjusted base-hour demand.
/// Source: campaign maintenance policy, ARCHITECTURE.md §9.9.
pub fn hoursForSkill(base_hours: u32, skill: u8) u32 {
    const t = tuning.maintenance;
    const bp: types.Bp = if (skill <= 2) t.hours_skill_bp.elite else if (skill == 3) t.hours_skill_bp.veteran else if (skill == 4) t.hours_skill_bp.regular else if (skill == 5) t.hours_skill_bp.green else t.hours_skill_bp.untrained;
    return @intCast(@max(1, types.applyBp(@as(i64, base_hours), bp)));
}

/// Weekly hours a tech already carries across assigned hulls of the tech's
/// own outfit (the player's for an unknown id).
pub fn techWeeklyLoadHours(gs: *GameState, tech_id: types.PersonId) u32 {
    var hours: u32 = 0;
    const tech = gs.person(tech_id);
    const outfit: types.Outfit = if (tech) |t| t.outfit else .player;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or u.tech != tech_id or u.isParked()) continue;
        hours += if (tech) |t| techWeeklyHoursFor(gs, t, u) else hullHours(gs, u);
    }
    for (gs.artillery_formations.values()) |*f| {
        if (f.tech != tech_id or artillery_operations.operationSite(gs, f) == null or artillery_operations.hasJob(gs, f.id)) continue;
        hours += artillery_service.techHours(gs, f);
    }
    return hours;
}

/// Effective hours a tech can spend this week: the budget, scaled by the
/// astech team of their own outfit available in their company
/// (`astechs_per_tech_full_rate` per tech = full rate, none =
/// `tech_no_team_bp`).
pub fn techWeeklyHoursAvailable(gs: *GameState, tech: *const person_mod.Person) u32 {
    const company = gs.companyOf(tech.assigned_force);
    const pool_site = if (tech.posted_hq != .none) types.Site{ .hq = tech.posted_hq } else gs.defaultSite();
    var techs: u32 = 0;
    var astechs: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (!std.meta.eql(p.outfit, tech.outfit) or !personnel.availableForDuty(p, gs.clock.day_index) or gs.companyOf(p.assigned_force) != company) continue;
        if (company == .none and !artillery_crew.personPresent(gs, p, pool_site)) continue;
        if (p.role == .astech) astechs += 1;
        if (p.role.isTech()) techs += 1;
    }
    const tp = tuning.person;
    const max_boost: types.Bp = types.full_bp - tp.tech_no_team_bp;
    const astech_ratio_boost: types.Bp = if (techs == 0) 0 else @divTrunc(
        @as(types.Bp, astechs) * max_boost,
        @as(types.Bp, tp.astechs_per_tech_full_rate) * @as(types.Bp, techs),
    );
    const team_bp: types.Bp = if (techs == 0)
        types.full_bp
    else
        tp.tech_no_team_bp + @min(max_boost, astech_ratio_boost);
    return @intCast(types.applyBp(@as(types.CBills, tech.weekly_hours), team_bp));
}

/// A free tech of the right role and of the company's outfit
/// (`GameState.forceOutfit`) in the same company (or any of the player's,
/// if `company` is .none) with hours to spare.
pub fn findFreeTech(gs: *GameState, role: person_mod.Role, company: types.ForceId, hours_needed: u32) ?types.PersonId {
    const outfit = gs.forceOutfit(company);
    var best: ?types.PersonId = null;
    var best_spare: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (!std.meta.eql(p.outfit, outfit) or p.role != role or !personnel.availableForDuty(p, gs.clock.day_index) or p.posted_hq != .none or artillery_crew.isSeated(gs, p.id)) continue;
        if (!artillery_crew.personPresent(gs, p, sites.siteForForce(gs, company))) continue;
        if (company != .none and gs.companyOf(p.assigned_force) != company) continue;
        const avail = techWeeklyHoursAvailable(gs, p);
        const load = techWeeklyLoadHours(gs, p.id);
        if (avail < load + hours_needed) continue;
        const spare = avail - load;
        if (best == null or spare > best_spare) {
            best = p.id;
            best_spare = spare;
        }
    }
    return best;
}

/// Weekly maintenance: one check per active hull, worked by its tech from
/// their hour budget; no tech (or no hours) → rolls uncovered (tuning.maintenance).
pub fn runWeeklyMaintenance(gs: *GameState) !void {
    var book: HourBook = .{ .alloc = gs.scratch() };
    defer book.map.deinit(book.alloc);
    try runWeeklyMaintenanceWithBook(gs, &book, .player);
}

/// `scope`'s weekly maintenance: each of its outfit's hulls that takes field
/// work rolls once on its stream (`Scope`).
fn runWeeklyMaintenanceWithBook(gs: *GameState, book: *HourBook, scope: Scope) !void {
    // Consumables bill to each hull's company (ARCH §11), or the merc
    // company's base. The payer is ready before the loop rolls and drifts
    // any hull (rule 17).
    var split_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer split_arena.deinit();
    var bill = try Bill.init(gs, split_arena.allocator(), scope);
    const stream = scope.stream();

    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!scope.owns(u.outfit) or !u.takesFieldWork()) continue;
        if (u.kind == .infantry) continue; // platoons maintain their own kit

        // What this hull asks of this tech: quality, design and skill.
        const need_hours = if (activeTech(gs, u)) |t| techWeeklyHoursFor(gs, t, u) else hullHours(gs, u);
        var covered = false;
        var skill: u8 = 7;
        var tech_id: types.PersonId = .none;
        if (activeTech(gs, u)) |t| {
            if (try book.spend(gs, t, need_hours, 0)) {
                covered = true;
                skill = t.skill(unit_mod.techRoleFor(u.kind).?.primarySkill()) orelse 7;
                tech_id = t.id;
            }
        }

        const afield = !posture.isCompanyHome(gs, gs.companyOf(u.force));
        const tn = maintenanceTarget(u.quality, afield, covered);

        const raw = gs.rng.roll2d6(stream);
        const total: i32 = @as(i32, raw) + person_mod.skillRollBonus(skill);

        const before_q = u.quality;
        switch (qualityDrift(total, tn)) {
            .drop => {
                // Clear miss: quality drifts toward A; a snake-eyes week also
                // breaks a piece of gear (weapon, equipment, ammo feed, armor —
                // field-fixable). Neglect never cores a torso: structure is
                // battle damage.
                const q = @intFromEnum(u.quality);
                if (q > 0) u.quality = @enumFromInt(q - 1);
                if (raw == 2 and u.slots.items.len > 0) {
                    var gear: u32 = 0;
                    for (u.slots.items) |s| if (s.class != .structure) {
                        gear += 1;
                    };
                    if (gear > 0) {
                        var pick = gs.rng.random(stream).uintLessThan(u32, gear);
                        for (u.slots.items) |*slot| {
                            if (slot.class == .structure) continue;
                            if (pick == 0) {
                                slot.condition = switch (slot.condition) {
                                    .ok => .damaged,
                                    .damaged => .destroyed,
                                    else => slot.condition,
                                };
                                break;
                            }
                            pick -= 1;
                        }
                    }
                }
            },
            .hold => {},
            .rise => {
                // Exceptional work slowly restores a machine (rare by design).
                const q = @intFromEnum(u.quality);
                if (q < 5) u.quality = @enumFromInt(q + 1);
            },
        }
        // Quality drift is news: the letter on the resale ticket moved.
        if (scope.isPlayer() and u.quality != before_q) try gs.log(.construction, .{ .company = gs.companyOf(u.force) }, "[maintenance] {s} #{d} quality {s} {s} → {s}{s}", .{
            u.chassis_key, @intFromEnum(u.id), if (@intFromEnum(u.quality) < @intFromEnum(before_q)) "slips" else "lifts", @tagName(before_q), @tagName(u.quality), if (!covered) " (nobody turning wrenches)" else "",
        });

        // Accidents happen in the hangar: snake-eyes while
        // working a hull, and then only one bad week in twelve hurts the
        // tech (≈0.23% per hull-week; a 32-hull company sees one every
        // three months or so; tuning.maintenance.accident_*).
        if (covered and raw == 2 and gs.rng.roll2d6(stream) <= tuning.maintenance.accident_target) try injureTech(gs, tech_id, tuning.maintenance.accident_days_base + gs.rng.roll2d6(scope.woundStream()), "maintenance accident");

        if (covered) {
            u.last_maintenance_day = gs.clock.day_index;
            bill.add(gs, u.force, weeklyConsumables(u));
        }
    }

    try bill.pay(gs, "weekly maintenance consumables");
}

/// One weekly orchestration owner carries ordinary spending and the combined
/// service reservation into artillery preparation. Artillery commits only after
/// its entire population and automatic repairs have prepared successfully.
/// Then each undissolved merc company, in id order, gets its weekly
/// maintenance and repairs in its own scope with fresh hour books
/// (docs/p5d-conflict-world-design.md R7), then its depot pass
/// (`rivals.mercCompanyDepotPass`: write-offs, rebuilds, fabrication; R8),
/// then its parts pass (`rivals.mercCompanyPartsPass`: board part buys and
/// catalogue orders at its base for what fabrication left short; R9b),
/// after the player's, so the player's phase sees the campaign exactly as it
/// would with no NPC pass. A dissolved company has no people and no live
/// units.
pub fn runWeeklyService(gs: *GameState) !void {
    var service_book: HourBook = .{ .alloc = gs.scratch() };
    defer service_book.map.deinit(service_book.alloc);
    var repair_book: HourBook = .{ .alloc = gs.scratch() };
    defer repair_book.map.deinit(repair_book.alloc);
    try runWeeklyMaintenanceWithBook(gs, &service_book, .player);
    try runWeeklyRepairsWithBook(gs, &repair_book, .player);
    try artillery_service.runWeekly(gs, &service_book, &repair_book);

    const ids = try gs.scratch().dupe(types.MercCompanyId, gs.merc_companies.keys());
    defer gs.scratch().free(ids);
    std.mem.sort(types.MercCompanyId, ids, {}, struct {
        fn lt(_: void, a: types.MercCompanyId, b: types.MercCompanyId) bool {
            return @intFromEnum(a) < @intFromEnum(b);
        }
    }.lt);
    for (ids) |id| {
        if (gs.merc_companies.get(id).?.dissolved_day != 0) continue;
        const scope = Scope.of(.{ .merc_company = id });
        var npc_service: HourBook = .{ .alloc = gs.scratch() };
        defer npc_service.map.deinit(npc_service.alloc);
        var npc_repairs: HourBook = .{ .alloc = gs.scratch() };
        defer npc_repairs.map.deinit(npc_repairs.alloc);
        try runWeeklyMaintenanceWithBook(gs, &npc_service, scope);
        try runWeeklyRepairsWithBook(gs, &npc_repairs, scope);
        try rivals.mercCompanyDepotPass(gs, id);
        try rivals.mercCompanyPartsPass(gs, id);
    }
}

/// A tech goes down: wounded for `days`, and every hull they covered gets a
/// free tech of their own company swapped in if one exists, surfaced in the
/// end-turn checklist as an open slot otherwise. A player's tech's swaps
/// are logged; a merc company's are quiet (`injureTechPrepared`).
pub fn injureTech(gs: *GameState, tech_id: types.PersonId, days: u32, cause: []const u8) !void {
    try artillery_service.injureTechAtomic(gs, tech_id, days, cause);
}

/// Accident effects on an isolated prepared service view; caller owns commit.
/// The wound rolls on the tech's outfit's wound stream (`Scope.woundStream`),
/// and only a player's tech's swaps write the `[roster]` line (R7-D4).
pub fn injureTechPrepared(gs: *GameState, tech_id: types.PersonId, days: u32, cause: []const u8) !void {
    const t = gs.person(tech_id) orelse return;
    if (t.status != .active) return;
    const scope = Scope.of(t.outfit);
    // The accident's size sets the wound: a short spell is a
    // light injury, a long one serious, the worst crippling.
    const severity: u8 = if (days <= tuning.maintenance.injury_days_serious) 1 else if (days <= tuning.maintenance.injury_days_crippling) 2 else 3;
    _ = try medical.inflict(gs, tech_id, .accident, severity, cause, scope.woundStream());
    const company = gs.companyOf(t.assigned_force);

    const ids = try replacementOrder(gs.scratch(), gs, tech_id);
    defer gs.scratch().free(ids);
    const result = replaceTechReferences(gs, tech_id, ids);
    if (scope.isPlayer() and result.swapped + result.open > 0) {
        try gs.log(.medical, .{ .company = company }, "[roster] {d} hull(s) reassigned to free techs, {d} left without a tech", .{ result.swapped, result.open });
    }
}

pub const ReplacementCount = struct { swapped: u32 = 0, open: u32 = 0 };

/// Stable artillery identity order prepared before an accident's commit tail.
/// Conventional assignments retain their existing iteration order.
pub fn replacementOrder(alloc: std.mem.Allocator, gs: *GameState, tech_id: types.PersonId) ![]types.ArtilleryFormationId {
    var ids: std.ArrayListUnmanaged(types.ArtilleryFormationId) = .empty;
    errdefer ids.deinit(alloc);
    for (gs.artillery_formations.values()) |f| if (f.tech == tech_id) try ids.append(alloc, f.id);
    std.mem.sort(types.ArtilleryFormationId, ids.items, {}, struct {
        fn less(_: void, a: types.ArtilleryFormationId, b: types.ArtilleryFormationId) bool {
            return @intFromEnum(a) < @intFromEnum(b);
        }
    }.less);
    return ids.toOwnedSlice(alloc);
}

/// Allocation-free replacement across both populations, using the same actual
/// local qualification and combined spare-capacity owners as weekly service.
/// Only units of the tech's own outfit (the player's for an unknown id) are
/// walked, and `findFreeTech` searches that outfit alone.
pub fn replaceTechReferences(gs: *GameState, tech_id: types.PersonId, ids: []const types.ArtilleryFormationId) ReplacementCount {
    var swapped: u32 = 0;
    var open: u32 = 0;
    const outfit: types.Outfit = if (gs.person(tech_id)) |t| t.outfit else .player;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or u.tech != tech_id) continue;
        const role = unit_mod.techRoleFor(u.kind) orelse continue;
        const hours = hullHours(gs, u);
        if (findFreeTech(gs, role, gs.companyOf(u.force), hours)) |replacement| {
            u.tech = replacement;
            swapped += 1;
        } else {
            u.tech = .none;
            open += 1;
        }
    }
    for (ids) |id| {
        const f = gs.artillery_formations.getPtr(id).?;
        if (artillery_crew.bestMechanic(gs, f, true)) |replacement| {
            f.tech = replacement;
            const p = gs.person(replacement).?;
            if (f.placement == .company and p.assigned_force == .none) p.assigned_force = f.placement.company;
            swapped += 1;
        } else {
            f.tech = .none;
            open += 1;
        }
    }
    return .{ .swapped = swapped, .open = open };
}

/// Weekly repair pass: field work by the hull's own tech from their spare
/// hours; depot work becomes a bay job. Destroyed parts consume
/// spares from the hull's site.
pub fn runWeeklyRepairs(gs: *GameState) !void {
    var book: HourBook = .{ .alloc = gs.scratch() };
    defer book.map.deinit(book.alloc);
    try runWeeklyRepairsWithBook(gs, &book, .player);
}

/// `scope`'s weekly repairs: field work on each of its outfit's hulls by the
/// hull's own tech, with stock at the hull's own site; a standing hull's
/// structural work is queued at its own home HQ's bay
/// (`hq_ops.queueDepotRepair`) once some HQ of the outfit supports it.
fn runWeeklyRepairsWithBook(gs: *GameState, book: *HourBook, scope: Scope) !void {
    var depot_ok = false;
    for (gs.hqs.values()) |*h| {
        if (scope.owns(h.outfit) and h.supportsStructuralRepair()) depot_ok = true;
    }
    // Labour bills to each hull's company (ARCH §11), or the merc company's
    // base. The payer is ready before the repair loop mutates any slot or
    // armor (rule 17): the payment can then never fail.
    var split_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer split_arena.deinit();
    var bill = try Bill.init(gs, split_arena.allocator(), scope);

    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!scope.owns(u.outfit) or !u.takesFieldWork()) continue;
        const tech = activeTech(gs, u) orelse continue; // no tech, no repairs
        const base_load = techWeeklyLoadHours(gs, tech.id);
        const at_home = posture.isCompanyHome(gs, gs.companyOf(u.force)); // not merely off contract: a company returning or idling afield is away too
        const site = sites.siteForForce(gs, u.force);
        var labor_cost: types.CBills = 0;

        for (u.slots.items) |*slot| {
            const tier = unit_mod.repairTier(slot.class, slot.condition) orelse continue;
            switch (tier) {
                .field => switch (slot.condition) {
                    .damaged => if (try book.spend(gs, tech, slotHours(false), base_load)) {
                        slot.condition = .ok;
                        labor_cost += slotLabour(slot.part_key, false);
                    },
                    .destroyed, .missing => if (gs.stockCount(site, slot.part_key) > 0) {
                        if (try book.spend(gs, tech, slotHours(true), base_load)) {
                            // stockCount > 0 and spend succeeded: the take
                            // cannot be short — assert the invariant (rule 15).
                            if (!gs.takeStock(site, slot.part_key, 1)) unreachable;
                            slot.condition = .ok;
                            labor_cost += slotLabour(slot.part_key, true);
                        }
                    },
                    .ok => {},
                },
                // Structural work is a bay job: queued once per
                // hull, components taken from the warehouse up front.
                .depot => if (at_home and depot_ok and !hq_ops.hasJobForUnit(gs, u.id)) {
                    // A job that cannot start yet (no bay, missing components,
                    // a write-off) waits: the depot backlog and the parts demand
                    // report it, and the next pass tries again.
                    _ = hq_ops.queueDepotRepair(gs, u.id) catch |err| switch (err) {
                        error.UnknownUnit, error.NoHq, error.NoBay, error.MissingComponents, error.WrittenOff => false,
                        error.OutOfMemory => return err,
                    };
                },
            }
        }

        // Armor patching: 15%/week, spares and hours permitting.
        if (u.armor_pct < 100 and gs.stockCount(site, "armor") > 0) {
            if (try book.spend(gs, tech, hours_armor_patch, base_load)) {
                // stockCount > 0 and spend succeeded: the take cannot be
                // short — assert the invariant (rule 15).
                if (!gs.takeStock(site, "armor", 1)) unreachable;
                u.armor_pct = @min(100, u.armor_pct + tuning.maintenance.armor_patch_pct);
                labor_cost += tuning.maintenance.armor_patch_labour;
            }
        }
        bill.add(gs, u.force, labor_cost);
    }

    try bill.pay(gs, "repair labor & materials");
}

// ── The field repair push ────────────────────────────────────────────
//
// The night after a fight the company's techs pool a share of their spare
// hours and work through the damage with the field armour and spares, in
// the order the commander chose, or a merc company's doctrine picks
// (`rivals.mercCompanyRepairOrder`). `repairPlan` is pure: the inbox row and
// the command both call it on live stores, so the plan offered and the
// plan carried out cannot differ. Field work only: structure stays depot
// work and wrecks still go home. MekHQ counterpart: the Repair Bay tab,
// where the player sets which tech works which task.

/// One field job a damaged hull wants: a slot by index into its slots.
pub const SlotJob = struct {
    index: u16,
    part_key: []const u8,
    /// Destroyed or missing: takes a spare as well as hours.
    wrecked: bool,
};

/// A damaged hull as the push sees it.
pub const RepairNeed = struct {
    unit: types.UnitId,
    name: []const u8,
    bv: i64,
    armor_pct: u8,
    slots: []const SlotJob,
    /// Below `tuning.unit.shot_up_condition_pct` (`Unit.conditionPct`):
    /// damage worth a commander's decision, not just a tidy-up.
    shot_up: bool = false,
};

pub const Spare = struct { key: []const u8, count: u32 };

/// What the night has to spend: pooled hours, armour tons, and the spares
/// on hand for the parts the damage wants.
pub const RepairBudget = struct {
    hours: u32,
    armor_tons: u32,
    spares: []const Spare = &.{},
};

/// What one hull gets under one order.
pub const HullRepair = struct {
    unit: types.UnitId,
    name: []const u8,
    armor_before: u8,
    armor_after: u8,
    /// Slot indices put right, in the order the techs did them.
    fixed: []const u16,
    /// Of `fixed`, the ones that took a spare.
    parts: u32,
    patches: u32,
    /// Field work still outstanding when the night ran out.
    left: bool,
};

pub const RepairPlan = struct {
    order: types.RepairOrder,
    /// Every hull that wanted work, in the order the techs took them.
    hulls: []const HullRepair,
    hours: u32,
    armor_tons: u32,

    /// Hulls that still want field work after the night.
    pub fn leftCount(self: RepairPlan) u32 {
        var n: u32 = 0;
        for (self.hulls) |h| n += @intFromBool(h.left);
        return n;
    }
};

/// How the damage is worked under one order. Pure: no state and
/// no dice. Each job is one damaged slot (hours), one wrecked slot (hours
/// and a spare) or one armour patch (hours and a ton, up to full plating).
/// Worst-hit and heaviest take each hull as far as the budget reaches
/// before the next; spread gives every hull one job a round, worst first.
pub fn repairPlan(alloc: std.mem.Allocator, needs: []const RepairNeed, budget: RepairBudget, order: types.RepairOrder) !RepairPlan {
    const t = tuning.maintenance;
    const rank = try alloc.alloc(usize, needs.len);
    for (rank, 0..) |*r, i| r.* = i;
    const Ctx = struct {
        needs: []const RepairNeed,
        order: types.RepairOrder,
        fn before(ctx: @This(), a: usize, b: usize) bool {
            const x = ctx.needs[a];
            const y = ctx.needs[b];
            return switch (ctx.order) {
                .heaviest_first => x.bv > y.bv,
                .worst_first, .spread => x.armor_pct < y.armor_pct or (x.armor_pct == y.armor_pct and x.slots.len > y.slots.len),
            };
        }
    };
    std.sort.insertion(usize, rank, Ctx{ .needs = needs, .order = order }, Ctx.before);

    const Work = struct {
        armor: u8,
        fixed: std.ArrayListUnmanaged(u16) = .empty,
        done: []bool,
        parts: u32 = 0,
        patches: u32 = 0,
    };
    const work = try alloc.alloc(Work, needs.len);
    for (work, needs) |*w, n| {
        w.* = .{ .armor = n.armor_pct, .done = try alloc.alloc(bool, n.slots.len) };
        @memset(w.done, false);
    }
    const spares = try alloc.alloc(u32, budget.spares.len);
    for (spares, budget.spares) |*c, sp| c.* = sp.count;
    var hours = budget.hours;
    var tons = budget.armor_tons;

    const Step = struct {
        fn spareFor(sp: []const Spare, key: []const u8) ?usize {
            for (sp, 0..) |s, i| if (std.mem.eql(u8, s.key, key)) return i;
            return null;
        }
    };
    // One job on hull `i`, the first the budget affords; false when none.
    const step = struct {
        fn run(a: std.mem.Allocator, n: RepairNeed, w: *Work, sp_keys: []const Spare, sp: []u32, h: *u32, tn: *u32) !bool {
            for (n.slots, 0..) |job, j| {
                if (w.done[j] or h.* < slotHours(job.wrecked)) continue;
                if (job.wrecked) {
                    const k = Step.spareFor(sp_keys, job.part_key) orelse continue;
                    if (sp[k] == 0) continue;
                    sp[k] -= 1;
                    w.parts += 1;
                }
                h.* -= slotHours(job.wrecked);
                w.done[j] = true;
                try w.fixed.append(a, job.index);
                return true;
            }
            if (w.armor < 100 and tn.* > 0 and h.* >= hours_armor_patch) {
                h.* -= hours_armor_patch;
                tn.* -= 1;
                w.armor = @min(100, w.armor + t.armor_patch_pct);
                w.patches += 1;
                return true;
            }
            return false;
        }
    }.run;

    switch (order) {
        .worst_first, .heaviest_first => for (rank) |i| {
            while (try step(alloc, needs[i], &work[i], budget.spares, spares, &hours, &tons)) {}
        },
        .spread => while (true) {
            var progressed = false;
            for (rank) |i| {
                if (try step(alloc, needs[i], &work[i], budget.spares, spares, &hours, &tons)) progressed = true;
            }
            if (!progressed) break;
        },
    }

    const out = try alloc.alloc(HullRepair, needs.len);
    for (rank, out) |i, *o| {
        const w = &work[i];
        const slots_left = std.mem.indexOfScalar(bool, w.done, false) != null;
        o.* = .{
            .unit = needs[i].unit,
            .name = needs[i].name,
            .armor_before = needs[i].armor_pct,
            .armor_after = w.armor,
            .fixed = try w.fixed.toOwnedSlice(alloc),
            .parts = w.parts,
            .patches = w.patches,
            .left = slots_left or w.armor < 100,
        };
    }
    return .{ .order = order, .hulls = out, .hours = budget.hours - hours, .armor_tons = budget.armor_tons - tons };
}

/// Is there a real choice here? Only when some hull is shot up
/// and the three orders leave the hulls in different shape — otherwise
/// the night goes the one way there is, or is a tidy-up, and the
/// commander is not troubled with it.
pub fn repairWorthAsking(alloc: std.mem.Allocator, needs: []const RepairNeed, budget: RepairBudget) !bool {
    for (needs) |n| {
        if (n.shot_up) break;
    } else return false;
    const base = try repairPlan(alloc, needs, budget, .worst_first);
    for ([_]types.RepairOrder{ .spread, .heaviest_first }) |order| {
        const other = try repairPlan(alloc, needs, budget, order);
        for (base.hulls) |a| {
            for (other.hulls) |b| {
                if (a.unit != b.unit) continue;
                if (a.armor_after != b.armor_after or a.fixed.len != b.fixed.len) return true;
            }
        }
    }
    return false;
}

/// The company's damaged hulls with field work to do: of the company's
/// outfit (`GameState.forceOutfit`), not wrecked, not on the bench, and
/// short of armour or carrying a broken non-structure slot.
pub fn repairNeeds(gs: *GameState, alloc: std.mem.Allocator, company: types.ForceId) ![]RepairNeed {
    const scope = Scope.of(gs.forceOutfit(company));
    var out: std.ArrayListUnmanaged(RepairNeed) = .empty;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!scope.owns(u.outfit) or gs.companyOf(u.force) != company or !u.takesFieldWork()) continue;
        var jobs: std.ArrayListUnmanaged(SlotJob) = .empty;
        for (u.slots.items, 0..) |slot, i| {
            const tier = unit_mod.repairTier(slot.class, slot.condition) orelse continue;
            if (tier != .field or slot.condition == .ok) continue;
            try jobs.append(alloc, .{ .index = @intCast(i), .part_key = slot.part_key, .wrecked = slot.condition != .damaged });
        }
        if (jobs.items.len == 0 and u.armor_pct >= 100) continue;
        const design = chassis_mod.find(u.chassis_key);
        try out.append(alloc, .{
            .unit = u.id,
            .name = if (design) |d| d.name else u.chassis_key,
            .bv = if (design) |d| d.bv else 0,
            .armor_pct = u.armor_pct,
            .slots = try jobs.toOwnedSlice(alloc),
            .shot_up = u.conditionPct() < tuning.unit.shot_up_condition_pct,
        });
    }
    return out.toOwnedSlice(alloc);
}

/// The night's budget: `push_hours_bp` of the spare weekly hours of every
/// fit tech on the company's hulls (of its outfit), pooled, plus
/// `push_workshop_hours` when a ready Logistics lance brings its workshop;
/// the armour and the spares on hand at the company's site for the parts the
/// damage wants.
pub fn repairBudget(gs: *GameState, alloc: std.mem.Allocator, company: types.ForceId, needs: []const RepairNeed) !RepairBudget {
    const scope = Scope.of(gs.forceOutfit(company));
    var seen: std.AutoHashMapUnmanaged(types.PersonId, void) = .empty;
    var spare_hours: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |entry| {
        const u = entry.value_ptr;
        if (!scope.owns(u.outfit) or gs.companyOf(u.force) != company or !u.takesFieldWork()) continue;
        const tech = activeTech(gs, u) orelse continue;
        if ((try seen.getOrPut(alloc, tech.id)).found_existing) continue;
        spare_hours += techWeeklyHoursAvailable(gs, tech) -| techWeeklyLoadHours(gs, tech.id);
    }
    const site = sites.siteForForce(gs, company);
    var spares: std.ArrayListUnmanaged(Spare) = .empty;
    for (needs) |n| for (n.slots) |job| {
        if (!job.wrecked) continue;
        for (spares.items) |sp| {
            if (std.mem.eql(u8, sp.key, job.part_key)) break;
        } else try spares.append(alloc, .{ .key = job.part_key, .count = gs.stockCount(site, job.part_key) });
    };
    // A ready Logistics lance carries the company's field workshop.
    const workshop: u32 = if (toe.supportLance(gs, company, .transport)) |lance| (if (readiness_m.forceOperational(gs, lance)) tuning.maintenance.push_workshop_hours else 0) else 0;
    return .{
        .hours = @as(u32, @intCast(types.applyBp(spare_hours, tuning.maintenance.push_hours_bp))) + workshop,
        .armor_tons = gs.stockCount(site, "armor"),
        .spares = try spares.toOwnedSlice(alloc),
    };
}

/// The plan for this company tonight, from live stores. The inbox row and
/// `repairPush` both come through here.
pub fn planFor(gs: *GameState, alloc: std.mem.Allocator, company: types.ForceId, order: types.RepairOrder) !RepairPlan {
    const needs = try repairNeeds(gs, alloc, company);
    return repairPlan(alloc, needs, try repairBudget(gs, alloc, company, needs), order);
}

/// Carry out the night's work in `order`: slots put right, spares
/// and armour taken from the company's site, labour billed to its payer
/// (`payRepairLabour`). Returns the plan it carried out, for the log, in
/// `alloc` (a caller's scratch arena). `CorruptSave` for a merc company
/// with no base HQ, before any change.
pub fn repairPush(gs: *GameState, alloc: std.mem.Allocator, company: types.ForceId, order: types.RepairOrder) !RepairPlan {
    const outfit = gs.forceOutfit(company);
    if (outfit == .merc_company) _ = try rivals.mercCompanyBase(gs, outfit.merc_company);
    const plan = try planFor(gs, alloc, company, order);
    const site = sites.siteForForce(gs, company);
    var labour: types.CBills = 0;
    for (plan.hulls) |h| {
        const u = gs.unit(h.unit) orelse continue;
        for (h.fixed) |idx| {
            const slot = &u.slots.items[idx];
            const wrecked = slot.condition != .damaged;
            if (wrecked and !gs.takeStock(site, slot.part_key, 1)) return error.InsufficientStock;
            slot.condition = .ok;
            labour += slotLabour(slot.part_key, wrecked);
        }
        if (h.patches > 0) {
            if (!gs.takeStock(site, "armor", h.patches)) return error.InsufficientStock;
            u.armor_pct = h.armor_after;
            labour += tuning.maintenance.armor_patch_labour * @as(types.CBills, h.patches);
        }
    }
    try payRepairLabour(gs, company, labour);
    return plan;
}

/// Merc company `id`'s push the night after a fight
/// (docs/p5d-conflict-world-design.md R7): `repairPush` on its company force
/// in the order its doctrine picks (`rivals.mercCompanyRepairOrder`), with
/// no decision, no workshop unless its own Logistics lance brings one, and no
/// log line (R7-D4). `CorruptSave` for an id with no record, company force
/// or base HQ, before any change.
pub fn mercCompanyRepairPush(gs: *GameState, id: types.MercCompanyId) !void {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    const force = rivals.mercCompanyForce(gs, id) orelse return error.CorruptSave;
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    _ = try repairPush(gs, arena.allocator(), force, rivals.mercCompanyRepairOrder(company.doctrine));
}

/// "Atlas 12%→57% +1 slot · Locust 30%→45% · 2 hulls still short of full
/// repair":
/// what one plan does, in a line for the log and the inbox.
pub fn pushSummary(alloc: std.mem.Allocator, plan: RepairPlan) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var touched: u32 = 0;
    for (plan.hulls) |h| {
        if (h.fixed.len == 0 and h.patches == 0) continue;
        if (touched > 0) try out.appendSlice(alloc, " · ");
        touched += 1;
        try out.print(alloc, "{s} {d}%→{d}%", .{ h.name, h.armor_before, h.armor_after });
        const slots = h.fixed.len;
        if (slots > 0) try out.print(alloc, " +{d} slot{s}", .{ slots, if (slots == 1) "" else "s" });
    }
    if (touched == 0) try out.appendSlice(alloc, "nothing the night could reach");
    const left = plan.leftCount();
    if (left > 0) try out.print(alloc, " · {d} hull{s} still short of full repair", .{ left, if (left == 1) "" else "s" });
    return out.toOwnedSlice(alloc);
}

test "no tech, no maintenance: an unassigned hull rots; an assigned one holds" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs.deinit();
    const uid = try gs.addUnit("SHD-2H");
    gs.unit(uid).?.quality = .f;
    for (0..52) |_| try runWeeklyMaintenance(&gs);
    const neglected = gs.unit(uid).?.quality;
    try std.testing.expect(@intFromEnum(neglected) < @intFromEnum(types.Quality.f));

    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs2.deinit();
    const uid2 = try gs2.addUnit("SHD-2H");
    gs2.unit(uid2).?.quality = .f;
    const tech = try gs2.hirePerson("Clay", "Cluny", .tech_mek);
    try gs2.person(tech).?.skills.put(gs2.allocator(), .tech_mek, 2);
    try crew.assignSlot(&gs2, uid2, .tech, tech);
    for (0..52) |_| try runWeeklyMaintenance(&gs2);
    try std.testing.expect(@intFromEnum(gs2.unit(uid2).?.quality) >= @intFromEnum(neglected));
    try std.testing.expect(gs2.ledger.balance() < 0); // consumables were paid for
}

test "weekly maintenance applies quality drift at configured margins" {
    const Case = struct { roll: u8, drift: QualityDrift, quality: types.Quality };
    const cases = [_]Case{
        .{ .roll = 2, .drift = .drop, .quality = .b },
        .{ .roll = 3, .drift = .hold, .quality = .c },
        .{ .roll = 9, .drift = .hold, .quality = .c },
        .{ .roll = 10, .drift = .rise, .quality = .d },
    };
    const target: i32 = tuning.maintenance.target_base + types.Quality.c.maintenanceModifier();
    for (cases) |case| {
        const seed = rng_mod.seedForFirstRoll(.maintenance, case.roll) orelse unreachable;
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        const uid = try gs.addUnit("SHD-2H");
        const tech = try gs.hirePerson("Margin", "Tech", .tech_mek);
        try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 5);
        try crew.assignSlot(&gs, uid, .tech, tech);

        try std.testing.expectEqual(case.drift, qualityDrift(@as(i32, case.roll), target));
        try runWeeklyMaintenance(&gs);
        try std.testing.expectEqual(case.quality, gs.unit(uid).?.quality);
    }
}

test "a worn or exotic hull wants more hours; a sharper tech needs fewer" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1215 });
    defer gs.deinit();
    const uid = try gs.addUnit("AS7-D");
    const u = gs.unit(uid).?;
    u.quality = .c;
    const plain = hullHours(&gs, u);
    try std.testing.expectEqual(@as(u32, 10), plain); // the class table, unchanged at C
    u.quality = .a;
    try std.testing.expect(hullHours(&gs, u) > plain);
    u.quality = .f;
    try std.testing.expect(hullHours(&gs, u) < plain);
    u.quality = .c;
    const tech = try gs.hirePerson("Ace", "Wrench", .tech_mek);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 4);
    const regular = techWeeklyHoursFor(&gs, gs.person(tech).?, u);
    try std.testing.expectEqual(plain, regular);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 2);
    try std.testing.expect(techWeeklyHoursFor(&gs, gs.person(tech).?, u) < regular);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 6);
    try std.testing.expect(techWeeklyHoursFor(&gs, gs.person(tech).?, u) > regular);
}

test "vehicle maintenance and field repair use mechanic hours and shared repair owners" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1216 });
    defer gs.deinit();
    const company = try gs.createForce("Armor", .company, .none);
    const vehicle = try gs.addUnit("SCP-1N");
    try toe.assignUnit(&gs, vehicle, company, .none);
    const mechanic = try gs.hirePerson("V", "Tech", .tech_mechanic);
    gs.person(mechanic).?.assigned_force = company;
    try crew.assignSlot(&gs, vehicle, .tech, mechanic);
    const u = gs.unit(vehicle).?;
    try std.testing.expectEqual(unit_mod.maintenanceHours(.vehicle, 0), hullHours(&gs, u));
    try std.testing.expectEqual(unit_mod.techRoleFor(.vehicle).?, gs.person(mechanic).?.role);
    u.armor_pct = 70;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const needs = try repairNeeds(&gs, arena.allocator(), company);
    try std.testing.expectEqual(@as(usize, 1), needs.len);
    const budget = try repairBudget(&gs, arena.allocator(), company, needs);
    try std.testing.expect(budget.hours > 0);
}

test "weekly consumables and repair labour bill each hull's company, and its contract only while out on it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1218 });
    defer gs.deinit();
    const deployed = try gs.createForce("Alpha", .company, .none);
    const home = try gs.createForce("Bravo", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 400_000 }, .status = .active, .assigned_company = deployed, .monthly_net = 300_000 });
    // One crewed hull each for Alpha, Bravo and the pool, each with a damaged weapon.
    const owners = [_]types.ForceId{ deployed, home, .none };
    var hulls: [owners.len]types.UnitId = undefined;
    var labour: [owners.len]types.CBills = undefined;
    for (owners, &hulls, &labour) |owner, *hull, *cost| {
        hull.* = try gs.addUnit("SHD-2H");
        if (owner != .none) try toe.assignUnit(&gs, hull.*, owner, .none);
        const tech = try gs.hirePerson("Hull", "Tech", .tech_mek);
        try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 4);
        gs.person(tech).?.assigned_force = owner;
        try crew.assignSlot(&gs, hull.*, .tech, tech);
        for (gs.unit(hull.*).?.slots.items) |*slot| if (slot.class == .weapon) {
            slot.condition = .damaged;
            cost.* = slotLabour(slot.part_key, false);
            break;
        };
    }
    const Row = struct { company: types.ForceId, contract: types.ContractId, amount: types.CBills };
    const expected_tags = [_]struct { types.ForceId, types.ContractId }{ .{ deployed, cid }, .{ home, .none }, .{ .none, .none } };

    var from = gs.ledger.transactions.items.len;
    try runWeeklyMaintenance(&gs);
    var rows = gs.ledger.transactions.items[from..];
    try std.testing.expectEqual(@as(usize, owners.len), rows.len);
    for (rows, expected_tags, hulls) |t, tags, hull| {
        try std.testing.expectEqualStrings("weekly maintenance consumables", t.note);
        try std.testing.expectEqual(Row{ .company = tags[0], .contract = tags[1], .amount = -weeklyConsumables(gs.unit(hull).?) }, Row{ .company = t.company, .contract = t.contract, .amount = t.amount });
    }

    from = gs.ledger.transactions.items.len;
    try runWeeklyRepairs(&gs);
    rows = gs.ledger.transactions.items[from..];
    try std.testing.expectEqual(@as(usize, owners.len), rows.len);
    for (rows, expected_tags, labour) |t, tags, cost| {
        try std.testing.expectEqualStrings("repair labor & materials", t.note);
        try std.testing.expectEqual(Row{ .company = tags[0], .contract = tags[1], .amount = -cost }, Row{ .company = t.company, .contract = t.contract, .amount = t.amount });
    }
}

test "the field repair push bills the company and its contract" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7402 });
    defer gs.deinit();
    const f = try @import("contract_events.zig").damagedCompanyForTest(&gs, 2);
    const co = f.c.assigned_company;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const from = gs.ledger.transactions.items.len;
    _ = try repairPush(&gs, arena.allocator(), co, .worst_first);
    const rows = gs.ledger.transactions.items[from..];
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(rows[0].amount < 0);
    try std.testing.expectEqual(co, rows[0].company);
    try std.testing.expectEqual(f.c.id, rows[0].contract);
}

test "aero tech repairs fighter field damage while structure remains depot work" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1217 });
    defer gs.deinit();
    const company = try gs.createForce("Air", .company, .none);
    const fighter = try gs.addUnit("SPR-H5");
    try toe.assignUnit(&gs, fighter, company, .none);
    const aero_tech = try gs.hirePerson("Air", "Tech", .tech_aero);
    gs.person(aero_tech).?.assigned_force = company;
    try crew.assignSlot(&gs, fighter, .tech, aero_tech);
    const u = gs.unit(fighter).?;
    u.armor_pct = 70;
    u.slots.items[1].condition = .damaged;
    u.slots.items[0].condition = .damaged;
    const site = sites.siteForForce(&gs, company);
    try gs.addStock(site, "armor", 1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const needs = try repairNeeds(&gs, arena.allocator(), company);
    try std.testing.expectEqual(@as(usize, 1), needs.len);
    try std.testing.expectEqual(@as(usize, 1), needs[0].slots.len);
    try std.testing.expectEqual(unit_mod.techRoleFor(.aerospace).?, gs.person(aero_tech).?.role);
    try std.testing.expect(u.needsDepot());
    const plan = try repairPush(&gs, arena.allocator(), company, .worst_first);
    try std.testing.expect(plan.hours > 0);
    try std.testing.expect(gs.unit(fighter).?.armor_pct > 70);
    try std.testing.expectEqual(unit_mod.PartCondition.ok, gs.unit(fighter).?.slots.items[1].condition);
    try std.testing.expectEqual(unit_mod.PartCondition.damaged, gs.unit(fighter).?.slots.items[0].condition);
}

test "tech hours are a budget: too many hulls leave some uncovered" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 100 });
    defer gs.deinit();
    const tech = try gs.hirePerson("Solo", "Tech", .tech_mek);
    // 40h budget, no astechs → 20h effective; an Atlas costs 10h/week.
    var uids: [4]types.UnitId = undefined;
    for (&uids) |*id| {
        id.* = try gs.addUnit("AS7-D");
        try crew.assignSlot(&gs, id.*, .tech, tech);
    }
    try std.testing.expectEqual(@as(u32, 40), techWeeklyLoadHours(&gs, tech));
    try std.testing.expectEqual(@as(u32, 20), techWeeklyHoursAvailable(&gs, gs.person(tech).?));
    try runWeeklyMaintenance(&gs);
    var maintained: u32 = 0;
    for (uids) |id| {
        if (gs.unit(id).?.last_maintenance_day != null) maintained += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), maintained);
}

test "an injured tech is swapped for a free one" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 101 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("SHD-2H");
    try toe.assignUnit(&gs, uid, co, .none);
    const t1 = try gs.hirePerson("A", "One", .tech_mek);
    const t2 = try gs.hirePerson("B", "Two", .tech_mek);
    gs.person(t1).?.assigned_force = co;
    gs.person(t2).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .tech, t1);

    try injureTech(&gs, t1, 10, "test");
    try std.testing.expectEqual(person_mod.Status.wounded, gs.person(t1).?.status);
    try std.testing.expectEqual(t2, gs.unit(uid).?.tech);
}

test "an injured tech's hull goes to exactly the free tech findFreeTech would choose" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 210 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("SHD-2H");
    try toe.assignUnit(&gs, uid, co, .none);
    const u = gs.unit(uid).?;
    const role = unit_mod.techRoleFor(u.kind) orelse return error.TestExpectedEqual; // this hull needs a tech

    const hurt = try gs.hirePerson("A", "Hurt", .tech_mek);
    const busy = try gs.hirePerson("B", "Busy", .tech_mek);
    const idle = try gs.hirePerson("C", "Idle", .tech_mek);
    gs.person(hurt).?.assigned_force = co;
    gs.person(busy).?.assigned_force = co;
    gs.person(idle).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .tech, hurt);
    try std.testing.expectEqual(hurt, gs.unit(uid).?.tech); // the hull has an assigned tech

    // `busy` already carries another hull, leaving `idle` with more spare
    // hours; findFreeTech must prefer whichever has the most spare hours.
    const uid2 = try gs.addUnit("SHD-2H");
    try toe.assignUnit(&gs, uid2, co, .none);
    try crew.assignSlot(&gs, uid2, .tech, busy);

    const hours = hullHours(&gs, u);
    const expected = findFreeTech(&gs, role, gs.companyOf(u.force), hours);
    try std.testing.expectEqual(idle, expected orelse return error.TestExpectedEqual); // a candidate exists

    try injureTech(&gs, hurt, 10, "test");
    try std.testing.expectEqual(expected.?, gs.unit(uid).?.tech);
}

test "an injured tech's hull is left without a tech when no replacement exists" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 211 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("SHD-2H");
    try toe.assignUnit(&gs, uid, co, .none);
    const u = gs.unit(uid).?;
    const role = unit_mod.techRoleFor(u.kind) orelse return error.TestExpectedEqual; // this hull needs a tech

    const hurt = try gs.hirePerson("A", "Hurt", .tech_mek);
    gs.person(hurt).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .tech, hurt);
    try std.testing.expectEqual(hurt, gs.unit(uid).?.tech); // the hull has an assigned tech
    // The only tech in the company: give them no weekly hours at all, so
    // even they cannot cover the hull, and no candidate exists.
    gs.person(hurt).?.weekly_hours = 0;

    const hours = hullHours(&gs, u);
    try std.testing.expectEqual(@as(?types.PersonId, null), findFreeTech(&gs, role, gs.companyOf(u.force), hours)); // no candidate exists

    try injureTech(&gs, hurt, 10, "test");
    try std.testing.expectEqual(types.PersonId.none, gs.unit(uid).?.tech);
}

test "repairs consume spares; depot work needs the HQ" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    const tech = try gs.hirePerson("Clay", "Cluny", .tech_mek);
    try crew.assignSlot(&gs, uid, .tech, tech);

    for (u.slots.items) |*slot| {
        if (slot.class == .weapon) {
            slot.condition = .destroyed;
            break;
        }
    }
    u.slots.items[1].condition = .destroyed; // ct.structure

    try runWeeklyRepairs(&gs);
    try std.testing.expect(u.needsDepot());

    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    try gs.addSpare("ac5", 1);
    try runWeeklyRepairs(&gs);
    try std.testing.expectEqual(@as(u32, 0), gs.spareCount("ac5"));
    try std.testing.expect(hq_ops.hasJobForUnit(&gs, uid));
    try hq_ops.runDaily(&gs);
    gs.clock.day_index += 30;
    // A failed repair check keeps the job on the bench: walk it off.
    var days: u32 = 0;
    while (hq_ops.hasJobForUnit(&gs, uid) and days < 200) : (days += 1) {
        try hq_ops.runDaily(&gs);
        gs.clock.day_index += 1;
    }
    try std.testing.expect(!u.needsDepot());
    // Structure is whole; a botched check may have cost a piece of gear.
    for (u.slots.items) |slot| if (slot.class == .structure) try std.testing.expectEqual(unit_mod.PartCondition.ok, slot.condition);
}

test "the three repair orders spend one night three ways" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const needs = [_]RepairNeed{
        .{ .unit = @enumFromInt(1), .name = "Atlas", .bv = 1897, .armor_pct = 10, .slots = &.{}, .shot_up = true },
        .{ .unit = @enumFromInt(2), .name = "Locust", .bv = 432, .armor_pct = 5, .slots = &.{}, .shot_up = true },
        .{ .unit = @enumFromInt(3), .name = "Commando", .bv = 541, .armor_pct = 55, .slots = &.{}, .shot_up = true },
    };
    // Four tons of plating, hours to spare: the armour is what runs out.
    const budget: RepairBudget = .{ .hours = 40, .armor_tons = 4 };
    const patch = tuning.maintenance.armor_patch_pct;

    // Worst-hit first: the Locust takes every ton.
    const worst = try repairPlan(a, &needs, budget, .worst_first);
    try std.testing.expectEqual(@as(types.UnitId, @enumFromInt(2)), worst.hulls[0].unit);
    try std.testing.expectEqual(5 + 4 * patch, worst.hulls[0].armor_after);
    try std.testing.expectEqual(@as(u32, 4), worst.armor_tons);
    try std.testing.expectEqual(@as(u32, 3), worst.leftCount()); // all three still short of full plating

    // Spread: a patch each, then the worst again.
    const spread = try repairPlan(a, &needs, budget, .spread);
    for (spread.hulls) |h| try std.testing.expect(h.patches >= 1);
    try std.testing.expectEqual(5 + 2 * patch, spread.hulls[0].armor_after);

    // Heaviest first: the Atlas takes every ton.
    const heavy = try repairPlan(a, &needs, budget, .heaviest_first);
    try std.testing.expectEqualStrings("Atlas", heavy.hulls[0].name);
    try std.testing.expectEqual(10 + 4 * patch, heavy.hulls[0].armor_after);

    try std.testing.expect(try repairWorthAsking(a, &needs, budget));
    // Enough for everything: every order does the same night, so no question.
    try std.testing.expect(!try repairWorthAsking(a, &needs, .{ .hours = 1000, .armor_tons = 100 }));
    // Nothing to work with: nothing to choose between either.
    try std.testing.expect(!try repairWorthAsking(a, &needs, .{ .hours = 0, .armor_tons = 4 }));
    // Scuffed paint is a tidy-up, not a decision.
    var scuffed = needs;
    for (&scuffed) |*n| n.shot_up = false;
    try std.testing.expect(!try repairWorthAsking(a, &scuffed, budget));
}

test "a wrecked slot takes a spare as well as hours, and waits without one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const needs = [_]RepairNeed{.{ .unit = @enumFromInt(1), .name = "Wolverine", .bv = 1101, .armor_pct = 100, .slots = &.{
        .{ .index = 3, .part_key = "mlas", .wrecked = true },
        .{ .index = 4, .part_key = "srm6", .wrecked = true },
        .{ .index = 5, .part_key = "hsink", .wrecked = false },
    } }};
    const plan = try repairPlan(a, &needs, .{ .hours = 40, .armor_tons = 0, .spares = &.{.{ .key = "mlas", .count = 1 }} }, .worst_first);
    const h = plan.hulls[0];
    // The laser has a spare, the heat sink only wants hours; no SRM on hand.
    try std.testing.expectEqualSlices(u16, &.{ 3, 5 }, h.fixed);
    try std.testing.expectEqual(@as(u32, 1), h.parts);
    try std.testing.expect(h.left);
    try std.testing.expectEqual(slotHours(true) + slotHours(false), plan.hours);
}

test "a ready Logistics lance adds its workshop hours to the repair push" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7401 });
    defer gs.deinit();
    const f = try @import("contract_events.zig").damagedCompanyForTest(&gs, 2);
    const co = f.c.assigned_company;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const needs = try repairNeeds(&gs, a, co);
    const with_workshop = try repairBudget(&gs, a, co, needs);
    // Nobody fit to drive the trucks: the workshop stays behind.
    const lance = toe.supportLance(&gs, co, .transport).?;
    for (lance.units.items) |uid| gs.person(gs.unit(uid).?.pilot).?.status = .wounded;
    const without = try repairBudget(&gs, a, co, needs);
    try std.testing.expectEqual(tuning.maintenance.push_workshop_hours, with_workshop.hours - without.hours);
}

test "weekly-repair labour reservation fails before any slot or stock mutation — digest unchanged" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 6060 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const uid = try gs.addUnit("LCT-1V");
    // Give the hull an active tech (mek role for a mek hull).
    const tech = try gs.hirePerson("Wren", "Fix", .tech_mek);
    try crew.assignSlot(&gs, uid, .tech, tech);
    // Find a non-structure field slot; damage it and supply a spare.
    const u = gs.unit(uid).?;
    var dmg_slot_idx: usize = 0;
    var dmg_part: []const u8 = "mlas";
    for (u.slots.items, 0..) |s, i| if (s.class != .structure) {
        dmg_slot_idx = i;
        dmg_part = s.part_key;
        break;
    };
    u.slots.items[dmg_slot_idx].condition = .damaged;
    const site = @import("sites.zig").siteForForce(&gs, u.force);
    try gs.addStock(site, dmg_part, 1);

    const before = digest.stateHash(&gs);
    const slot_cond = u.slots.items[dmg_slot_idx].condition;
    const stock_before = gs.stockCount(site, dmg_part);

    // Block all allocations: reserveLedger(1) — the first call in
    // runWeeklyRepairs — fails before any slot or stock is touched (rule 17).
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, runWeeklyRepairs(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(slot_cond, gs.unit(uid).?.slots.items[dmg_slot_idx].condition);
    try std.testing.expectEqual(stock_before, gs.stockCount(site, dmg_part));
}

test "idle_afield hull rolls the harder field-conditions target; home hull does not (C10-A4)" {
    // Asymmetric two-posture fixture (rule 71): identical hulls, identical
    // quality, same seed, one home one idle_afield. The afield hull has a
    // higher target number so bad-roll outcomes are more likely.
    const commands = @import("commands.zig");
    const toe_m = @import("toe.zig");

    // Count quality drops over many weeks for each posture.
    var drops_home: u32 = 0;
    var drops_afield: u32 = 0;
    const runs = 60;
    for (0..runs) |run_i| {
        const seed: u64 = @intCast(9900 + run_i);
        inline for (.{ false, true }, .{ &drops_home, &drops_afield }) |is_afield, counter| {
            var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
            defer gs.deinit();
            _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
            const co = try gs.createForce("Alpha", .company, .none);
            const uid = try gs.addUnit("AS7-D");
            try toe_m.assignUnit(&gs, uid, co, .none);
            const tech_id = try gs.hirePerson("W", "Rench", .tech_mek);
            gs.person(tech_id).?.assigned_force = co;
            try crew.assignSlot(&gs, uid, .tech, tech_id);

            if (is_afield) gs.force(co).?.location_planet = "galatea"; // idle_afield

            const q_before = gs.unit(uid).?.quality;
            try runWeeklyMaintenance(&gs);
            // Only count quality degradation (toward A, i.e. lower enum value).
            // Rising quality on a great roll doesn't indicate field hardship.
            if (@intFromEnum(gs.unit(uid).?.quality) < @intFromEnum(q_before)) counter.* += 1;
        }
    }
    // Afield hulls should have more quality drops over many weeks (harder target).
    try std.testing.expect(drops_afield > drops_home);
}

test "ordinary and artillery maintenance share every quality location and coverage target without extra draws" {
    const modifiers = [_]i32{ 3, 2, 1, 0, -1, -2 };
    for (std.enums.values(types.Quality), modifiers) |quality, modifier| {
        for ([_]bool{ false, true }) |afield| {
            for ([_]bool{ false, true }) |covered| {
                const target = 4 + modifier + @as(i32, if (afield) 1 else 0) + @as(i32, if (covered) 0 else 3);
                try std.testing.expectEqual(target, maintenanceTarget(quality, afield, covered));
                for (3..13) |roll| {
                    const seed = rng_mod.seedForFirstRoll(.maintenance, @intCast(roll)) orelse unreachable;
                    var ordinary = GameState.init(std.testing.allocator, .{ .seed = seed });
                    defer ordinary.deinit();
                    _ = try founding.createCommander(&ordinary, "T", .LC, .quartermaster);
                    const company = try ordinary.createForce("Alpha", .company, .none);
                    const uid = try ordinary.addUnit("SCP-1N");
                    try toe.assignUnit(&ordinary, uid, company, .none);
                    const tech = try ordinary.hirePerson("Local", "Mechanic", .tech_mechanic);
                    ordinary.person(tech).?.assigned_force = company;
                    try ordinary.person(tech).?.skills.put(ordinary.allocator(), .tech_mechanic, 4);
                    try crew.assignSlot(&ordinary, uid, .tech, tech);
                    ordinary.person(tech).?.weekly_hours = if (covered) 10000 else 0;
                    ordinary.unit(uid).?.quality = quality;
                    if (afield) ordinary.force(company).?.location_planet = "galatea";

                    var carrier = GameState.init(std.testing.allocator, .{ .seed = seed });
                    defer carrier.deinit();
                    const id = try artillery_operations.fixtureForTest(&carrier, true);
                    const f = carrier.artillery_formations.getPtr(id).?;
                    f.quality = quality;
                    carrier.person(f.tech).?.weekly_hours = if (covered) 10000 else 0;
                    if (afield) carrier.force(f.placement.company).?.location_planet = "galatea";
                    var expected_rng = ordinary.rng;
                    const raw = expected_rng.roll2d6(.maintenance);
                    try std.testing.expectEqual(@as(u8, @intCast(roll)), raw);
                    const total = @as(i32, raw) + person_mod.skillRollBonus(if (covered) 4 else 7);
                    const q = @intFromEnum(quality);
                    const expected: types.Quality = switch (qualityDrift(total, target)) {
                        .drop => @enumFromInt(q -| 1),
                        .hold => quality,
                        .rise => @enumFromInt(@min(@intFromEnum(types.Quality.f), q + 1)),
                    };
                    try runWeeklyMaintenance(&ordinary);
                    var service_book: HourBook = .{ .alloc = carrier.scratch() };
                    defer service_book.map.deinit(service_book.alloc);
                    var repair_book: HourBook = .{ .alloc = carrier.scratch() };
                    defer repair_book.map.deinit(repair_book.alloc);
                    try artillery_service.runWeekly(&carrier, &service_book, &repair_book);
                    try std.testing.expectEqual(expected, ordinary.unit(uid).?.quality);
                    try std.testing.expectEqual(expected, f.quality);
                    for (std.enums.values(rng_mod.Stream)) |stream| {
                        try std.testing.expectEqual(expected_rng.encode(stream), ordinary.rng.encode(stream));
                        try std.testing.expectEqual(expected_rng.encode(stream), carrier.rng.encode(stream));
                    }
                }
            }
        }
    }
}

/// Merc company `id`, built by hand: a base HQ holding `funds`, its
/// skeleton, and one crewed unit per key of `chassis`
/// (`rivals.giveMercCompanyHullsForTest`), each worked by a tech of its own
/// at regular skill, into `units` in that order. For tests.
fn mercCompanyForTest(gs: *GameState, chassis: []const []const u8, funds: types.CBills, units: []types.UnitId) !types.MercCompanyId {
    const a = gs.allocator();
    const id: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(a, id, .{ .id = id, .unit_name = "Test Company", .faction_key = "DC" });
    _ = try rivals.giveMercCompanyBaseForTest(gs, id, "luthien", funds);
    try rivals.giveMercCompanyHullsForTest(gs, id, &.{});
    const company = rivals.mercCompanyForce(gs, id).?;
    for (chassis, units) |key, *uid| {
        const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(a, hid, .{ .id = hid, .base_key = key, .owner = .{ .merc_company = id } });
        try rivals.giveMercCompanyHullsForTest(gs, id, &.{hid});
        uid.* = for (gs.units.values()) |u| {
            if (u.hull_instance_id == hid) break u.id;
        } else return error.TestUnexpectedResult;
        const tech = try gs.hirePerson("Npc", "Tech", unit_mod.techRoleFor(gs.unit(uid.*).?.kind).?);
        gs.person(tech).?.outfit = .{ .merc_company = id };
        gs.person(tech).?.assigned_force = company;
        gs.unit(uid.*).?.tech = tech;
    }
    return id;
}

/// Damage `u`'s first weapon and destroy its second, with a spare for the
/// second and a ton of armour at the hull's site, and take its armour to
/// 70%. For tests.
fn damageForTest(gs: *GameState, u: *unit_mod.Unit) !void {
    const site = sites.siteForForce(gs, u.force);
    var weapons: u32 = 0;
    for (u.slots.items) |*slot| if (slot.class == .weapon) {
        slot.condition = if (weapons == 0) .damaged else .destroyed;
        if (weapons == 1) try gs.addStock(site, slot.part_key, 1);
        weapons += 1;
        if (weapons == 2) break;
    };
    if (weapons < 2) return error.TestUnexpectedResult;
    u.armor_pct = 70;
    try gs.addStock(site, "armor", 1);
}

test "a merc company's unit costs its base HQ exactly what the player's identical unit costs the ledger, slot for slot and hour for hour, weekly and in the push, with its funds below its reserve floor" {
    for ([_]bool{ false, true }) |push| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 7701 });
        defer gs.deinit();
        // No commander: the player's repair multiplier is the full rate.
        try std.testing.expectEqual(types.full_bp, commander_mod.costMultBp(gs.commander, .repair));
        const co = try gs.createForce("Alpha", .company, .none);
        const mine = try gs.addUnit("SHD-2H");
        try toe.assignUnit(&gs, mine, co, .none);
        const tech = try gs.hirePerson("Player", "Tech", .tech_mek);
        gs.person(tech).?.assigned_force = co;
        try crew.assignSlot(&gs, mine, .tech, tech);
        var theirs: [1]types.UnitId = undefined;
        const id = try mercCompanyForTest(&gs, &.{"SHD-2H"}, 1_000_000, &theirs);
        const force = rivals.mercCompanyForce(&gs, id).?;
        try std.testing.expect(!std.meta.eql(sites.siteForForce(&gs, co), sites.siteForForce(&gs, force)));
        for ([_]types.UnitId{ mine, theirs[0] }) |uid| {
            try damageForTest(&gs, gs.unit(uid).?);
            // Hours enough for every job, so the destroyed slot takes its spare.
            gs.person(gs.unit(uid).?.tech).?.weekly_hours = 200;
        }
        try std.testing.expectEqual(techWeeklyHoursAvailable(&gs, gs.person(tech).?), techWeeklyHoursAvailable(&gs, gs.person(gs.unit(theirs[0]).?.tech).?));
        // Its funds a C-bill below its reserve floor: repairs are recovery
        // and spend within funds alone (docs/p5d-conflict-world-design.md
        // R13-D2, §L9).
        const floor = try rivals.mercCompanyReserveFloor(&gs, id);
        try std.testing.expect(floor > 1);
        (try rivals.mercCompanyBase(&gs, id)).funds = floor - 1;

        const ledger_before = gs.ledger.balance();
        const funds_before = try rivals.mercCompanyFunds(&gs, id);
        if (push) {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const ours = try repairPush(&gs, arena.allocator(), co, .worst_first);
            const plan = try repairPush(&gs, arena.allocator(), force, .worst_first);
            try std.testing.expect(ours.hours > 0);
            try std.testing.expectEqual(ours.hours, plan.hours);
            try std.testing.expectEqual(ours.armor_tons, plan.armor_tons);
        } else {
            var book: HourBook = .{ .alloc = gs.scratch() };
            defer book.map.deinit(book.alloc);
            var npc_book: HourBook = .{ .alloc = gs.scratch() };
            defer npc_book.map.deinit(npc_book.alloc);
            try runWeeklyRepairsWithBook(&gs, &book, .player);
            try runWeeklyRepairsWithBook(&gs, &npc_book, Scope.of(.{ .merc_company = id }));
            try std.testing.expectEqual(book.map.get(tech).?, npc_book.map.get(gs.unit(theirs[0]).?.tech).?);
        }
        const charged = ledger_before - gs.ledger.balance();
        try std.testing.expect(charged > 0);
        try std.testing.expectEqual(charged, funds_before - try rivals.mercCompanyFunds(&gs, id));
        const a = gs.unit(mine).?;
        const b = gs.unit(theirs[0]).?;
        try std.testing.expectEqual(a.armor_pct, b.armor_pct);
        for (a.slots.items, b.slots.items) |x, y| try std.testing.expectEqual(x.condition, y.condition);
        for (a.slots.items) |slot| if (slot.class == .weapon) try std.testing.expectEqual(unit_mod.PartCondition.ok, slot.condition);
    }
}

test "a merc company's covered unit is maintained on .rivals and paid from its base, an uncovered one rolls the uncovered target, and a parked one gets nothing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7702 });
    defer gs.deinit();
    var units: [3]types.UnitId = undefined;
    const id = try mercCompanyForTest(&gs, &.{ "SHD-2H", "SHD-2H", "SHD-2H" }, 1_000_000, &units);
    gs.person(gs.unit(units[1]).?.tech).?.weekly_hours = 0;
    gs.unit(units[2]).?.status = .mothballed;
    gs.clock.day_index = 7;

    var expected = gs.rng;
    var quality: [2]types.Quality = undefined;
    for (units[0..2], &quality, 0..) |uid, *q, i| {
        const covered = i == 0;
        const u = gs.unit(uid).?;
        const raw = expected.roll2d6(.rivals);
        try std.testing.expect(raw != 2); // no broken part, no accident draw
        const target = maintenanceTarget(u.quality, false, covered);
        const level = @intFromEnum(u.quality);
        q.* = switch (qualityDrift(@as(i32, raw) + person_mod.skillRollBonus(if (covered) 4 else 7), target)) {
            .drop => @enumFromInt(level -| 1),
            .hold => u.quality,
            .rise => @enumFromInt(@min(@intFromEnum(types.Quality.f), level + 1)),
        };
    }
    const parked_quality = gs.unit(units[2]).?.quality;
    const before = gs.rng;
    const ledger = gs.ledger.transactions.items.len;
    const logs = gs.event_log.items.len;
    const funds = try rivals.mercCompanyFunds(&gs, id);

    try runWeeklyService(&gs);
    for (units[0..2], quality) |uid, q| try std.testing.expectEqual(q, gs.unit(uid).?.quality);
    try std.testing.expectEqual(@as(?u32, 7), gs.unit(units[0]).?.last_maintenance_day);
    try std.testing.expectEqual(@as(?u32, null), gs.unit(units[1]).?.last_maintenance_day);
    try std.testing.expectEqual(@as(?u32, null), gs.unit(units[2]).?.last_maintenance_day);
    try std.testing.expectEqual(parked_quality, gs.unit(units[2]).?.quality);
    try std.testing.expectEqual(funds - weeklyConsumables(gs.unit(units[0]).?), try rivals.mercCompanyFunds(&gs, id));
    for (std.enums.values(rng_mod.Stream)) |stream| {
        const want = if (stream == .rivals) expected else before;
        try std.testing.expectEqual(want.encode(stream), gs.rng.encode(stream));
    }
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(logs, gs.event_log.items.len);
}

test "a weekly service with damaged, crewed NPC units leaves the player's streams, ledger, log and units exactly as a twin with none" {
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 7703 }), GameState.init(std.testing.allocator, .{ .seed = 7703 }) };
    defer for (&twins) |*g| g.deinit();
    var mine: [2]types.UnitId = undefined;
    for (&twins, 0..) |*g, i| {
        const co = try g.createForce("Alpha", .company, .none);
        for (&mine) |*uid| {
            uid.* = try g.addUnit("SHD-2H");
            try toe.assignUnit(g, uid.*, co, .none);
            const tech = try g.hirePerson("Player", "Tech", .tech_mek);
            g.person(tech).?.assigned_force = co;
            try crew.assignSlot(g, uid.*, .tech, tech);
            try damageForTest(g, g.unit(uid.*).?);
        }
        if (i == 0) {
            var theirs: [4]types.UnitId = undefined;
            _ = try mercCompanyForTest(g, &.{ "SHD-2H", "LCT-1V", "AS7-D", "SHD-2H" }, 1_000_000, &theirs);
            for (theirs) |uid| try damageForTest(g, g.unit(uid).?);
        }
        g.clock.day_index = 7;
    }
    const npc_before = twins[0].rng.encode(.rivals);
    for (&twins) |*g| try runWeeklyService(g);
    const a = &twins[0];
    const b = &twins[1];
    try std.testing.expect(!std.mem.eql(u8, &npc_before, &a.rng.encode(.rivals)));
    for (std.enums.values(rng_mod.Stream)) |stream| if (stream != .rivals) try std.testing.expectEqual(b.rng.encode(stream), a.rng.encode(stream));
    try std.testing.expectEqual(b.ledger.transactions.items.len, a.ledger.transactions.items.len);
    for (a.ledger.transactions.items, b.ledger.transactions.items) |x, y| {
        try std.testing.expectEqual(y.amount, x.amount);
        try std.testing.expectEqualStrings(y.note, x.note);
    }
    try std.testing.expectEqual(b.event_log.items.len, a.event_log.items.len);
    for (a.event_log.items, b.event_log.items) |x, y| try std.testing.expectEqualStrings(y.text, x.text);
    for (mine) |uid| {
        const x = a.unit(uid).?;
        const y = b.unit(uid).?;
        try std.testing.expectEqual(y.quality, x.quality);
        try std.testing.expectEqual(y.armor_pct, x.armor_pct);
        try std.testing.expectEqual(y.last_maintenance_day, x.last_maintenance_day);
        for (x.slots.items, y.slots.items) |s, t| try std.testing.expectEqual(t.condition, s.condition);
    }
}

test "each merc company repairs from its own base's stock alone, never the player's or another company's, and an unstaffed base queues no depot work" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7704 });
    defer gs.deinit();
    var a_units: [2]types.UnitId = undefined;
    const a_id = try mercCompanyForTest(&gs, &.{ "SHD-2H", "SHD-2H" }, 1_000_000, &a_units);
    var b_units: [1]types.UnitId = undefined;
    const b_id = try mercCompanyForTest(&gs, &.{"SHD-2H"}, 1_000_000, &b_units);
    // A's first hull and B's hull each have a damaged and a destroyed weapon
    // at 70% armour; only A's base holds the spare and the armour.
    try damageForTest(&gs, gs.unit(a_units[0]).?);
    try damageForTest(&gs, gs.unit(b_units[0]).?);
    const b_site: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, b_id).? };
    const b_stock = gs.stockMap(b_site).?;
    for (b_stock.values()) |*count| count.* = 0;
    // A's second hull has a damaged centre torso: depot work.
    const depot = gs.unit(a_units[1]).?;
    for (depot.slots.items) |*slot| if (slot.class == .structure) {
        slot.condition = .damaged;
        break;
    };
    const depot_status = depot.status;
    // The player's stores hold the same spare and armour.
    const spare_key = for (gs.unit(b_units[0]).?.slots.items) |slot| {
        if (slot.condition == .destroyed) break slot.part_key;
    } else return error.TestUnexpectedResult;
    const player_site = gs.defaultSite();
    try gs.addStock(player_site, spare_key, 1);
    try gs.addStock(player_site, "armor", 1);
    gs.clock.day_index = 7;

    try runWeeklyService(&gs);
    const a_site: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, a_id).? };
    const a_hull = gs.unit(a_units[0]).?;
    for (a_hull.slots.items) |slot| if (slot.class == .weapon) try std.testing.expectEqual(unit_mod.PartCondition.ok, slot.condition);
    try std.testing.expectEqual(70 + tuning.maintenance.armor_patch_pct, a_hull.armor_pct);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(a_site, spare_key));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(a_site, "armor"));
    // B's damaged weapon wanted only hours; its wreck and armour wait.
    const b_hull = gs.unit(b_units[0]).?;
    var weapons: u32 = 0;
    for (b_hull.slots.items) |slot| if (slot.class == .weapon and weapons < 2) {
        try std.testing.expectEqual(if (weapons == 0) unit_mod.PartCondition.ok else .destroyed, slot.condition);
        weapons += 1;
    };
    try std.testing.expectEqual(@as(u8, 70), b_hull.armor_pct);
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(player_site, spare_key));
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(player_site, "armor"));
    // A's base has no admin posted, so its bay runs at no level
    // (`Hq.effectiveFacilityLevel`): depot work stays undone, unqueued and
    // not written off.
    try std.testing.expect(!(try rivals.mercCompanyBase(&gs, a_id)).supportsStructuralRepair());
    try std.testing.expectEqual(@as(usize, 0), gs.bay_jobs.items.len);
    try std.testing.expectEqual(depot_status, gs.unit(a_units[1]).?.status);
    try std.testing.expect(gs.unit(a_units[1]).?.needsDepot());
}

test "a merc company's push works the damage in the order its doctrine picks, from its own base's stock and funds, with no decision, ledger row or log line" {
    const merc_company_mod = @import("../domain/merc_company.zig");
    var plans: [std.enums.values(merc_company_mod.RivalDoctrine).len]types.UnitId = undefined;
    for (std.enums.values(merc_company_mod.RivalDoctrine), &plans) |doctrine, *first| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 7705 });
        defer gs.deinit();
        var units: [3]types.UnitId = undefined;
        const id = try mercCompanyForTest(&gs, &.{ "AS7-D", "LCT-1V", "SHD-2H" }, 1_000_000, &units);
        gs.merc_companies.getPtr(id).?.doctrine = doctrine;
        for (units, [_]u8{ 10, 5, 55 }) |uid, armor| gs.unit(uid).?.armor_pct = armor;
        const site: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, id).? };
        // Four tons of plating, hours to spare: the armour runs out.
        try gs.addStock(site, "armor", 4);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const order = rivals.mercCompanyRepairOrder(doctrine);
        const plan = try planFor(&gs, arena.allocator(), rivals.mercCompanyForce(&gs, id).?, order);
        try std.testing.expectEqual(@as(u32, 4), plan.armor_tons);
        first.* = plan.hulls[0].unit;
        const funds = try rivals.mercCompanyFunds(&gs, id);
        const queued = gs.event_queue.next_id;
        const ledger = gs.ledger.transactions.items.len;
        const logs = gs.event_log.items.len;

        try mercCompanyRepairPush(&gs, id);
        for (plan.hulls) |h| try std.testing.expectEqual(h.armor_after, gs.unit(h.unit).?.armor_pct);
        try std.testing.expectEqual(@as(u32, 0), gs.stockCount(site, "armor"));
        try std.testing.expectEqual(funds - 4 * tuning.maintenance.armor_patch_labour, try rivals.mercCompanyFunds(&gs, id));
        try std.testing.expectEqual(queued, gs.event_queue.next_id);
        try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
        try std.testing.expectEqual(logs, gs.event_log.items.len);
    }
    // Heaviest first starts on the Atlas, worst-hit first and spread on the
    // Locust: each doctrine's order is the one carried out.
    for (std.enums.values(merc_company_mod.RivalDoctrine), plans) |doctrine, first| {
        const atlas = rivals.mercCompanyRepairOrder(doctrine) == .heaviest_first;
        try std.testing.expectEqual(atlas, first == plans[@intFromEnum(merc_company_mod.RivalDoctrine.aggressive)]);
    }
}

test "an NPC tech's accident wounds them on .rivals, writes no line, and hands their hull only to a free tech of their own company" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7706 });
    defer gs.deinit();
    // A free player tech with every hour to spare, and a player hull of
    // their own: neither is the NPC accident's to touch.
    const co = try gs.createForce("Alpha", .company, .none);
    const mine = try gs.addUnit("SHD-2H");
    try toe.assignUnit(&gs, mine, co, .none);
    const player_tech = try gs.hirePerson("Player", "Free", .tech_mek);
    gs.person(player_tech).?.assigned_force = co;
    try crew.assignSlot(&gs, mine, .tech, player_tech);
    var units: [1]types.UnitId = undefined;
    const id = try mercCompanyForTest(&gs, &.{"SHD-2H"}, 1_000_000, &units);
    const hurt = gs.unit(units[0]).?.tech;
    const free = try gs.hirePerson("Npc", "Free", .tech_mek);
    gs.person(free).?.outfit = .{ .merc_company = id };
    gs.person(free).?.assigned_force = rivals.mercCompanyForce(&gs, id).?;

    // The wound's location is the accident's one draw: an accident never
    // lands on the head or innards, so no permanence roll follows.
    var probe = GameState.init(std.testing.allocator, .{ .seed = 7706 });
    defer probe.deinit();
    probe.rng = gs.rng;
    const location = medical.rollLocation(&probe, .accident, .rivals);
    const before = gs.rng;
    const logs = gs.event_log.items.len;
    try injureTech(&gs, hurt, 10, "maintenance accident");
    const p = gs.person(hurt).?;
    try std.testing.expectEqual(person_mod.Status.wounded, p.status);
    try std.testing.expectEqual(@as(usize, 1), p.injuries.items.len);
    try std.testing.expectEqual(location, p.injuries.items[0].location);
    for (std.enums.values(rng_mod.Stream)) |stream| {
        const want = if (stream == .rivals) probe.rng else before;
        try std.testing.expectEqual(want.encode(stream), gs.rng.encode(stream));
    }
    try std.testing.expectEqual(logs, gs.event_log.items.len);
    try std.testing.expectEqual(free, gs.unit(units[0]).?.tech);
    try std.testing.expectEqual(player_tech, gs.unit(mine).?.tech);
    try std.testing.expectEqual(co, gs.person(player_tech).?.assigned_force);
    try std.testing.expectEqual(person_mod.Status.active, gs.person(player_tech).?.status);
}

test "an NPC tech's atomic accident leaves the campaign unchanged at every allocation failure" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 7707 });
    var units: [2]types.UnitId = undefined;
    _ = try mercCompanyForTest(&gs, &.{ "SHD-2H", "SHD-2H" }, 1_000_000, &units);
    const hurt = gs.unit(units[0]).?.tech;
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = injureTech(&gs, hurt, 10, "maintenance accident");
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expectEqual(person_mod.Status.wounded, gs.person(hurt).?.status);
            // The other company tech, the only free one, takes the hull.
            try std.testing.expectEqual(gs.unit(units[1]).?.tech, gs.unit(units[0]).?.tech);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

/// One merc company, built by hand, on the eve of a weekly service: six
/// crewed units, each worked by its own tech, each with a damaged and a
/// destroyed weapon at 70% armour and a spare and a ton of armour at its
/// base. No player company and no commander. For tests.
fn npcServiceEveForTest(gs: *GameState) !types.MercCompanyId {
    for (0..types.days_per_week - 1) |_| gs.clock.advance();
    var units: [6]types.UnitId = undefined;
    const id = try mercCompanyForTest(gs, &(.{"SHD-2H"} ** 6), 1_000_000, &units);
    for (units) |uid| try damageForTest(gs, gs.unit(uid).?);
    return id;
}

fn npcTechWounded(gs: *GameState) bool {
    for (gs.people.values()) |p| if (!p.ownedByPlayer() and p.role == .tech_mek and p.status == .wounded) return true;
    return false;
}

test "advance_day over an NPC weekly service with maintenance, repairs and an accident leaves the campaign unchanged at every allocation failure" {
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    // The first seed whose service week puts an NPC tech in the medbay.
    const seed: u64 = for (7710..7710 + 4096) |candidate| {
        var probe = GameState.init(std.testing.allocator, .{ .seed = candidate });
        defer probe.deinit();
        _ = try npcServiceEveForTest(&probe);
        _ = try commands.execute(&probe, .advance_day);
        if (npcTechWounded(&probe)) break candidate;
    } else return error.TestUnexpectedResult;

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = seed });
    const id = try npcServiceEveForTest(&gs);
    const funds = try rivals.mercCompanyFunds(&gs, id);
    const streams = gs.rng;
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expectEqual(@as(u32, types.days_per_week), gs.clock.day_index);
            try std.testing.expect(npcTechWounded(&gs));
            try std.testing.expect(try rivals.mercCompanyFunds(&gs, id) < funds);
            // The NPC accident's days and wound rolled on `.rivals`.
            try std.testing.expectEqual(streams.encode(.medical), gs.rng.encode(.medical));
            try std.testing.expectEqual(streams.encode(.maintenance), gs.rng.encode(.maintenance));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}
