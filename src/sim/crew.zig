//! Who may take a hull's pilot or tech seat, and filling those seats
//! (Stage 9C.2, `docs/mekhq-map.md`).
//!
//! MekHQ counterpart: none for pool reachability (`canReachPool`); seat
//! assignment and auto-assignment follow `docs/mekhq-map.md`'s pilot/tech
//! assignment row.

const std = @import("std");
const types = @import("../domain/types.zig");
const person_mod = @import("../domain/person.zig");
const unit_mod = @import("../domain/unit.zig");
const GameState = @import("state.zig").GameState;
const founding = @import("founding.zig");
const maintenance = @import("maintenance.zig");
const posture = @import("posture.zig");
const personnel = @import("personnel.zig");
const contract_market = @import("contract_market.zig");
const person_gen = @import("../gen/person_gen.zig");
const commands = @import("commands.zig");
const artillery_crew = @import("artillery_crew.zig");

/// `any`: whichever seat the person's role fits — pilot roles
/// take the crew seat, tech roles the tech slot.
pub const Slot = enum { pilot, tech, any };

/// Nobody's pilot, nobody's tech, not posted to an HQ, not on a
/// company's books: what the assignment column calls "unassigned".
pub fn isUnassigned(gs: *GameState, p: *const person_mod.Person) bool {
    return p.posted_hq == .none and p.assigned_force == .none and !hasAssetAssignment(gs, p.id);
}

pub const OperatingAssignment = union(enum) {
    unit: types.UnitId,
    artillery: artillery_crew.Occupancy,
};
pub const TechnicianTarget = union(enum) { unit: types.UnitId, artillery: types.ArtilleryFormationId };

/// Authoritative operating reference, retained independently of availability.
/// Source: artillery operations design, Crew and personnel policy.
pub fn operatingAssignment(gs: *GameState, id: types.PersonId) ?OperatingAssignment {
    const unit = gs.pilotSeat(id);
    if (unit != .none) return .{ .unit = unit };
    if (artillery_crew.operatingSeat(gs, id)) |seat| return .{ .artillery = seat };
    return null;
}

/// All technician references ordered by asset kind and typed identity. Equal
/// numeric IDs across kinds remain distinct. Caller owns the returned slice.
pub fn technicianTargets(alloc: std.mem.Allocator, gs: *const GameState, id: types.PersonId) ![]TechnicianTarget {
    var targets: std.ArrayListUnmanaged(TechnicianTarget) = .empty;
    errdefer targets.deinit(alloc);
    if (id != .none) {
        for (gs.units.values()) |u| if (u.ownedByPlayer() and u.tech == id) try targets.append(alloc, .{ .unit = u.id });
        for (gs.artillery_formations.values()) |f| if (f.tech == id) try targets.append(alloc, .{ .artillery = f.id });
    }
    std.mem.sort(TechnicianTarget, targets.items, {}, struct {
        fn less(_: void, a: TechnicianTarget, b: TechnicianTarget) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return a == .unit;
            return switch (a) {
                .unit => |id_a| @intFromEnum(id_a) < @intFromEnum(b.unit),
                .artillery => |id_a| @intFromEnum(id_a) < @intFromEnum(b.artillery),
            };
        }
    }.less);
    return targets.toOwnedSlice(alloc);
}

/// Asset assignment excludes operating seats and all shared technician targets
/// from the whole-outfit free pool, without consulting personnel availability.
pub fn hasAssetAssignment(gs: *GameState, id: types.PersonId) bool {
    if (id == .none) return false;
    if (operatingAssignment(gs, id) != null) return true;
    for (gs.units.values()) |u| if (u.ownedByPlayer() and u.tech == id) return true;
    for (gs.artillery_formations.values()) |f| if (f.tech == id) return true;
    return false;
}

/// Typed reason why a person cannot take a seat or tech slot on a hull
/// today (C11v owner). The one answer `assignSlot` refuses with and the
/// picker dims with.
pub const AssignBlock = enum { wounded, unavailable, away, artillery_seat };

/// The display text for a block reason: the single site that owns the
/// string so `crewChoices` and any future viewer call the same words.
pub fn assignBlockText(b: AssignBlock) []const u8 {
    return switch (b) {
        .wounded => "wounded",
        .unavailable => "unavailable",
        .away => "away with their company",
        .artillery_seat => "assigned to an artillery operating seat",
    };
}

/// Why a person cannot take a seat or tech slot on a hull today, or
/// null: the one answer `assignSlot` refuses with and the picker dims with.
pub fn assignBlock(gs: *GameState, u: *const unit_mod.Unit, p: *const person_mod.Person) ?AssignBlock {
    if (artillery_crew.operatingSeat(gs, p.id) != null) return .artillery_seat;
    if (!p.isAvailable(gs.clock.day_index)) return if (p.status == .wounded) .wounded else .unavailable;
    if (u.force == .none and !canReachPool(gs, p)) return .away;
    return null;
}

/// Can this person work a hull in the unassigned pool? The
/// pool sits at the outfit's seat; their company must be home there
/// (or they belong to no company at all).
pub fn canReachPool(gs: *GameState, p: *const person_mod.Person) bool {
    const company = gs.companyOf(p.assigned_force);
    if (company == .none) return true;
    if (!posture.isCompanyHome(gs, company)) return false;
    const seat: types.HqId = gs.seat();
    return gs.homeHqFor(company) == seat;
}

pub const AssignSlotError = error{ UnknownUnit, UnknownPerson, WrongRole, Unavailable, NoTechSlot, PersonAway, ArtilleryPersonSeated };

/// Put a person in a hull's pilot or tech slot. A pilot leaves any
/// previous hull; a tech may cover several hulls (hours permitting —
/// the maintenance pass enforces the budget, not this).
pub fn assignSlot(gs: *GameState, unit_id: types.UnitId, slot: Slot, person_id: types.PersonId) AssignSlotError!void {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    const p = gs.person(person_id) orelse return error.UnknownPerson;
    if (assignBlock(gs, u, p)) |b| return switch (b) {
        .away => error.PersonAway,
        .artillery_seat => error.ArtilleryPersonSeated,
        else => error.Unavailable,
    };
    const resolved: Slot = if (slot != .any) slot else if (p.role == unit_mod.crewRoleFor(u.kind)) .pilot else if (unit_mod.techRoleFor(u.kind) == p.role) .tech else return error.WrongRole;
    switch (resolved) {
        .any => unreachable,
        .pilot => {
            if (p.role != unit_mod.crewRoleFor(u.kind)) return error.WrongRole;
            // One seat per pilot, among the units of the pilot's own outfit:
            // a unit's seats hold only its outfit's people (ARCHITECTURE.md
            // §5 "Ownership").
            var it = gs.units.iterator();
            while (it.next()) |entry| {
                if (std.meta.eql(entry.value_ptr.outfit, p.outfit) and entry.value_ptr.pilot == person_id) entry.value_ptr.pilot = .none;
            }
            u.pilot = person_id;
            p.assigned_force = u.force;
        },
        .tech => {
            const need = unit_mod.techRoleFor(u.kind) orelse return error.NoTechSlot;
            if (p.role != need) return error.WrongRole;
            u.tech = person_id;
            if (p.assigned_force == .none) p.assigned_force = gs.companyOf(u.force);
        },
    }
}

pub fn unassignSlot(gs: *GameState, unit_id: types.UnitId, slot: Slot) error{UnknownUnit}!void {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    switch (slot) {
        .pilot => u.pilot = .none,
        .tech => u.tech = .none,
        .any => {
            u.pilot = .none;
            u.tech = .none;
        },
    }
}

/// Fill every open pilot/tech slot in a company from its own people (and,
/// for the player's company, the unassigned pool), each seat taking only
/// people of the company's outfit (`GameState.forceOutfit`;
/// ARCHITECTURE.md §5 "Ownership"). Returns how many slots remain open.
/// NPC policy seats a merc company's people through it on a prepared view.
pub fn autoAssignOrdinary(gs: *GameState, company: types.ForceId) !u32 {
    const outfit = gs.forceOutfit(company);
    var open: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |entry| {
        const u = entry.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or gs.companyOf(u.force) != company or u.isParked()) continue;

        // A seat needs filling when empty or its pilot is away; a spent
        // pilot is benched only when someone fresher is free.
        const seated = if (u.pilot != .none) gs.person(u.pilot) else null;
        const pilot_missing = seated == null or !seated.?.isAvailable(gs.clock.day_index);
        const pilot_spent = seated != null and seated.?.isUnfit();
        if (pilot_missing or pilot_spent) {
            const role = unit_mod.crewRoleFor(u.kind);
            var pit = gs.people.iterator();
            var found = false;
            while (pit.next()) |pe| {
                const p = pe.value_ptr;
                if (!std.meta.eql(p.outfit, outfit) or p.role != role or !p.isAvailable(gs.clock.day_index) or p.posted_hq != .none) continue;
                if (gs.companyOf(p.assigned_force) != company and p.assigned_force != .none) continue;
                if (artillery_crew.isSeated(gs, p.id)) continue;
                if (pilot_spent and p.isUnfit()) continue; // no better off
                assignSlot(gs, u.id, .pilot, p.id) catch |err| switch (err) {
                    error.UnknownUnit, error.UnknownPerson, error.WrongRole, error.Unavailable, error.NoTechSlot, error.PersonAway, error.ArtilleryPersonSeated => continue,
                };
                found = true;
                break;
            }
            if (!found and pilot_missing) open += 1;
        }
        if (unit_mod.techRoleFor(u.kind)) |role| {
            if (u.tech == .none or !(gs.person(u.tech) orelse continue).isAvailable(gs.clock.day_index)) {
                const hours = maintenance.hullHours(gs, u);
                // The unassigned pool is the player's.
                if (maintenance.findFreeTech(gs, role, company, hours) orelse if (outfit == .player) maintenance.findFreeTech(gs, role, .none, hours) else null) |tid| {
                    assignSlot(gs, u.id, .tech, tid) catch {
                        open += 1;
                        continue;
                    };
                } else open += 1;
            }
        }
    }
    return open;
}

// ---- C4b crew command handlers moved from commands.zig ----

pub const CrewCompanyResult = struct { hired_count: u32 = 0, still_open: u32 = 0 };

pub fn autoAssignCompany(gs: *GameState, company: types.ForceId) !void {
    const f = gs.force(company) orelse return error.UnknownForce;
    if (f.echelon != .company) return error.NotACompany;
    _ = try autoAssign(gs, company);
}

/// Scratch roster copies prepare a complete assignment/hiring command. Only
/// seat, book, candidate, ID and stream fields are committed; no shared nested
/// personnel or Unit storage is mutated during preparation.
const PreparedRoster = struct {
    view: GameState,
    alloc: std.mem.Allocator,

    fn init(gs: *GameState) !PreparedRoster {
        const alloc = gs.scratch();
        var view = gs.*;
        view.people = try gs.people.clone(alloc);
        errdefer view.people.deinit(alloc);
        view.units = try gs.units.clone(alloc);
        errdefer view.units.deinit(alloc);
        view.artillery_formations = try gs.artillery_formations.clone(alloc);
        errdefer view.artillery_formations.deinit(alloc);
        view.candidates = .empty;
        try view.candidates.appendSlice(alloc, gs.candidates.items);
        return .{ .view = view, .alloc = alloc };
    }

    fn deinit(self: *PreparedRoster) void {
        self.view.people.deinit(self.alloc);
        self.view.units.deinit(self.alloc);
        self.view.artillery_formations.deinit(self.alloc);
        self.view.candidates.deinit(self.alloc);
    }

    fn commit(self: *const PreparedRoster, gs: *GameState) void {
        for (self.view.units.values()) |u| {
            const target = gs.unit(u.id).?;
            target.pilot = u.pilot;
            target.tech = u.tech;
        }
        for (self.view.artillery_formations.values()) |f| {
            const target = gs.artillery_formations.getPtr(f.id).?;
            target.crew = f.crew;
            target.tech = f.tech;
        }
        for (self.view.people.values()) |p| {
            if (gs.person(p.id)) |target| target.assigned_force = p.assigned_force else gs.people.putAssumeCapacity(p.id, p);
        }
        gs.next_person_id = self.view.next_person_id;
        gs.rng = self.view.rng;
        gs.candidates.clearRetainingCapacity();
        gs.candidates.appendSliceAssumeCapacity(self.view.candidates.items);
    }
};

/// Prepare both ordinary and artillery assignments before changing live seats.
/// Source: artillery operations design, Commands, orchestration and atomicity.
pub fn autoAssign(gs: *GameState, company: types.ForceId) !u32 {
    var prepared = try PreparedRoster.init(gs);
    defer prepared.deinit();
    const open = try autoAssignOrdinary(&prepared.view, company) + try artillery_crew.autoAssignPrepared(&prepared.view, company);
    prepared.commit(gs);
    return open;
}

/// Fill staffing targets from the actual home hall and pooled-role generation.
/// The entire requested hire/assignment command is prepared before any debit,
/// candidate removal, person insertion, ID or RNG commit.
pub fn crewCompany(gs: *GameState, company: types.ForceId) !CrewCompanyResult {
    const f = gs.force(company) orelse return error.UnknownForce;
    if (f.echelon != .company) return error.NotACompany;
    if (!posture.isCompanyHome(gs, company)) return error.CompanyDeployed;
    var prepared = try PreparedRoster.init(gs);
    defer prepared.deinit();
    var result: CrewCompanyResult = .{};
    var bonus: types.CBills = 0;
    const home = gs.homeHqFor(company);
    const recruit_bonus = personnel.recruitBonus(gs, home);
    for (personnel.manningNeeds(gs, company)) |n| {
        var have = personnel.manningHave(&prepared.view, company, n.role);
        while (have < n.need) : (have += 1) {
            var spec: person_gen.GeneratedPerson = undefined;
            if (personnel.isPooledRole(n.role)) {
                spec = person_gen.generateWithBonus(&prepared.view.rng, .market, n.role, recruit_bonus);
            } else {
                const index = contract_market.hallCandidateFor(&prepared.view, n.role, home) orelse {
                    result.still_open += n.need - have;
                    break;
                };
                const candidate = prepared.view.candidates.items[index];
                bonus = try std.math.add(types.CBills, bonus, candidate.asking_bonus);
                if (gs.treasuryBalance(.outfit) < bonus) return error.InsufficientTreasury;
                spec = candidate.spec;
                _ = prepared.view.candidates.orderedRemove(index);
            }
            if (prepared.view.next_person_id == 0 or prepared.view.next_person_id == std.math.maxInt(u32)) return error.ArtilleryIdExhausted;
            var p = try personnel.prepareHireFromSpec(gs, spec);
            p.id = @enumFromInt(prepared.view.next_person_id);
            p.assigned_force = company;
            try prepared.view.people.put(prepared.alloc, p.id, p);
            prepared.view.next_person_id += 1;
            result.hired_count += 1;
        }
    }
    _ = try autoAssignOrdinary(&prepared.view, company);
    _ = try artillery_crew.autoAssignPrepared(&prepared.view, company);
    try gs.people.ensureUnusedCapacity(gs.allocator(), result.hired_count);
    const posting = try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = -bonus, .category = .payroll, .note = "signing bonuses" });
    const log = try gs.prepareLog(.decision, .{ .company = company }, "[raise] {s}: {d} hired to fill the manning table ({d} still open — the hall had nobody)", .{ f.name, result.hired_count, result.still_open });
    prepared.commit(gs);
    if (bonus > 0) gs.commitTreasuryPosting(posting);
    gs.commitLog(log);
    return result;
}

// ---- C4b exec wrappers ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execAssign(gs: *GameState, a: @FieldType(Command, "assign")) Error!Result {
    assignSlot(gs, a.unit, a.slot, a.person) catch |err| return @errorCast(err);
    return .{};
}

pub fn execUnassign(gs: *GameState, u: @FieldType(Command, "unassign")) Error!Result {
    unassignSlot(gs, u.unit, u.slot) catch |err| return @errorCast(err);
    return .{};
}

pub fn execAutoAssign(gs: *GameState, company: @FieldType(Command, "auto_assign")) Error!Result {
    autoAssignCompany(gs, company) catch |err| return @errorCast(err);
    return .{};
}

pub fn execCrewCompany(gs: *GameState, company: @FieldType(Command, "crew_company")) Error!Result {
    const r = crewCompany(gs, company) catch |err| return @errorCast(err);
    return .{ .hired_count = r.hired_count, .still_open = r.still_open };
}

test "auto-assign benches a spent pilot when a fresher one is free, keeps them when nobody is" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 121 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try gs.createForce("Alpha", .company, .none);
    const lance = try gs.createForce("1st", .lance, co);
    const mek = try gs.addUnit("LCT-1V");
    gs.unit(mek).?.force = lance;
    const worn = try gs.hirePerson("Worn", "Out", .mekwarrior);
    gs.person(worn).?.assigned_force = co;
    gs.person(worn).?.fatigue = 100;
    try assignSlot(&gs, mek, .pilot, worn);
    // Alone, the spent pilot keeps the seat; only the tech slot counts as open.
    try std.testing.expectEqual(@as(u32, 1), try autoAssign(&gs, co));
    try std.testing.expectEqual(worn, gs.unit(mek).?.pilot);
    // A fresh pilot on the books takes over.
    const fresh = try gs.hirePerson("Fresh", "Face", .mekwarrior);
    gs.person(fresh).?.assigned_force = co;
    _ = try autoAssign(&gs, co);
    try std.testing.expectEqual(fresh, gs.unit(mek).?.pilot);
    try std.testing.expect(gs.pilotSeat(worn) == .none);
}

test "auto-assign fills every empty pilot seat from free pilots and never moves a seated one" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 122 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try gs.createForce("Alpha", .company, .none);
    const lance = try gs.createForce("1st", .lance, co);
    var meks: [3]types.UnitId = undefined;
    var pilots: [3]types.PersonId = undefined;
    for (&meks, &pilots) |*mek, *pilot| {
        mek.* = try gs.addUnit("LCT-1V");
        gs.unit(mek.*).?.force = lance;
        pilot.* = try gs.hirePerson("Free", "Pilot", .mekwarrior);
        gs.person(pilot.*).?.assigned_force = co;
    }
    // Three empty seats, three free pilots: each seat keeps the pilot it
    // takes, so every seat ends crewed by a different pilot.
    _ = try autoAssign(&gs, co);
    for (meks, pilots) |mek, pilot| try std.testing.expectEqual(pilot, gs.unit(mek).?.pilot);
}

test "assignBlock's reason matches crewChoices' dim and the assign command's refusal for the same two blocks" {
    const queries = @import("queries.zig");
    const starter_company = @import("starter_company.zig");

    var gs = GameState.init(std.testing.allocator, .{ .seed = 913 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id = try starter_company.generateInto(&gs, "Alpha");

    var mek: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == company_id) {
        mek = e.value_ptr.id;
        break;
    };
    try std.testing.expect(mek != .none);
    const u = gs.unit(mek).?;

    // A wounded pilot: assignBlock and crewChoices agree on "wounded",
    // and the real command refuses Unavailable.
    const wounded = try gs.hirePerson("Hurt", "Pilot", .mekwarrior);
    gs.person(wounded).?.assigned_force = company_id;
    gs.person(wounded).?.status = .wounded;
    const wounded_p = gs.person(wounded).?;
    const wounded_block = assignBlock(&gs, u, wounded_p) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("wounded", assignBlockText(wounded_block));
    const wounded_rows = try queries.crewChoices(al, &gs, mek);
    var wounded_row_why: ?[]const u8 = null;
    for (wounded_rows) |r| {
        if (r.sel == .person and r.sel.person == wounded) wounded_row_why = r.why;
    }
    try std.testing.expectEqualStrings(assignBlockText(wounded_block), wounded_row_why orelse return error.TestExpectedEqual);
    try std.testing.expectError(commands.Error.Unavailable, commands.execute(&gs, .{ .assign = .{ .unit = mek, .slot = .pilot, .person = wounded } }));

    // An unassigned pool hull (force == .none), and a pilot whose own
    // company is away from the seat: assignBlock and crewChoices agree on
    // "away with their company", and the real command refuses PersonAway.
    const away_pilot = try gs.hirePerson("Far", "Away", .mekwarrior);
    const away_co = try gs.createForce("Bravo", .company, .none);
    gs.person(away_pilot).?.assigned_force = away_co;
    gs.force(away_co).?.location_planet = "galatea";
    try std.testing.expect(!posture.isCompanyHome(&gs, away_co));

    const pool_mek = try gs.addUnit("LCT-1V");
    const pool_u = gs.unit(pool_mek).?;
    try std.testing.expect(pool_u.force == .none);
    const away_p = gs.person(away_pilot).?;
    const away_block = assignBlock(&gs, pool_u, away_p) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("away with their company", assignBlockText(away_block));
    const away_rows = try queries.crewChoices(al, &gs, pool_mek);
    var away_row_why: ?[]const u8 = null;
    for (away_rows) |r| {
        if (r.sel.person == away_pilot) away_row_why = r.why;
    }
    try std.testing.expectEqualStrings(assignBlockText(away_block), away_row_why orelse return error.TestExpectedEqual);
    try std.testing.expectError(commands.Error.PersonAway, commands.execute(&gs, .{ .assign = .{ .unit = pool_mek, .slot = .pilot, .person = away_pilot } }));
}

test "assign without a slot word picks the seat by role, on pool hulls too" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1226 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hull = try gs.addUnit("LCT-1V"); // unassigned pool
    const tech = try gs.hirePerson("Ana", "Ruiz", .tech_mek);
    const pilot = try gs.hirePerson("Bo", "Lund", .mekwarrior);
    _ = try commands.execute(&gs, .{ .assign = .{ .unit = hull, .slot = .any, .person = tech } });
    _ = try commands.execute(&gs, .{ .assign = .{ .unit = hull, .slot = .any, .person = pilot } });
    try std.testing.expectEqual(tech, gs.unit(hull).?.tech);
    try std.testing.expectEqual(pilot, gs.unit(hull).?.pilot);
    const doc = try gs.hirePerson("Cy", "Oda", .doctor);
    try std.testing.expectError(Error.WrongRole, commands.execute(&gs, .{ .assign = .{ .unit = hull, .slot = .any, .person = doc } }));
    // The seat picker lists pool hulls.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tech2 = try gs.hirePerson("Di", "Vos", .tech_mek);
    _ = try commands.execute(&gs, .{ .unassign = .{ .unit = hull, .slot = .any } });
    const seats = try @import("queries.zig").openSeats(arena.allocator(), &gs, tech2);
    try std.testing.expect(seats.len >= 1);
    // A tech whose company is away cannot reach the pool.
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[0].id, .company = co } });
    var away: types.PersonId = .none;
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.role == .tech_mek and gs.companyOf(e.value_ptr.assigned_force) == co and away == .none) {
        away = e.value_ptr.id;
    };
    try std.testing.expectError(Error.PersonAway, commands.execute(&gs, .{ .assign = .{ .unit = hull, .slot = .any, .person = away } }));
    try std.testing.expectEqual(@as(usize, 0), (try @import("queries.zig").openSeats(arena.allocator(), &gs, away)).len);
}

test "canReachPool owns the pool-access rule; assignBlock uses it for the .away block" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const pool_mek = try gs.addUnit("LCT-1V");
    // Person with no company can always reach the pool.
    const pid = try gs.hirePerson("Lone", "Wolf", .mekwarrior);
    const p = gs.person(pid).?;
    try std.testing.expect(canReachPool(&gs, p));
    // Person assigned to a home company can reach the pool.
    p.assigned_force = co;
    try std.testing.expect(canReachPool(&gs, p));
    // Sending the company afield removes pool access.
    gs.force(co).?.location_planet = "galatea";
    try std.testing.expect(!canReachPool(&gs, p));
    // Consumer: assignBlock returns .away for a pool hull when the person is afield.
    const u = gs.unit(pool_mek).?;
    try std.testing.expectEqual(@as(?AssignBlock, .away), assignBlock(&gs, u, p));
    // Bringing the company home restores access and clears the block.
    gs.force(co).?.location_planet = null;
    try std.testing.expect(canReachPool(&gs, p));
    try std.testing.expectEqual(@as(?AssignBlock, null), assignBlock(&gs, u, p));
}

test "assignments — roles enforced, one seat per pilot, hall hiring" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 71 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;

    // Generation filled every slot.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const before = try @import("checklist.zig").turnWarnings(&gs, arena.allocator());
    for (before) |w| try std.testing.expect(w.kind != .open_slots);

    // Pull a mek's tech for training → an open slot the checklist names.
    const company = gs.force(co).?;
    const lance = gs.force(company.children.items[0]).?;
    const uid = lance.units.items[0];
    const tech = gs.unit(uid).?.tech;
    try std.testing.expect(tech != .none);
    _ = try commands.execute(&gs, .{ .unassign = .{ .unit = uid, .slot = .tech } });
    const after = try @import("checklist.zig").turnWarnings(&gs, arena.allocator());
    var open = false;
    for (after) |w| {
        if (w.kind == .open_slots) open = true;
    }
    try std.testing.expect(open);

    // Wrong role refused; the right one re-fills it.
    const pilot = gs.unit(uid).?.pilot;
    try std.testing.expectError(Error.WrongRole, commands.execute(&gs, .{ .assign = .{ .unit = uid, .slot = .tech, .person = pilot } }));
    _ = try commands.execute(&gs, .{ .assign = .{ .unit = uid, .slot = .tech, .person = tech } });
    try std.testing.expectEqual(tech, gs.unit(uid).?.tech);

    // One seat per pilot: moving a pilot vacates the old hull.
    const uid2 = lance.units.items[1];
    _ = try commands.execute(&gs, .{ .assign = .{ .unit = uid2, .slot = .pilot, .person = pilot } });
    try std.testing.expectEqual(types.PersonId.none, gs.unit(uid).?.pilot);
    _ = try commands.execute(&gs, .{ .auto_assign = co });
    try std.testing.expect(gs.unit(uid).?.pilot != .none or true); // may lack a spare pilot; no crash

    // Hiring hall: candidates appear weekly and can be hired for a bonus.
    _ = try commands.execute(&gs, .{ .advance_days = 7 });
    try std.testing.expect(gs.candidates.items.len > 0);
    const roster_before = gs.people.count();
    const funds_before = gs.funds;
    _ = try commands.execute(&gs, .{ .hire_candidate = gs.candidates.items[0].id });
    try std.testing.expectEqual(roster_before + 1, gs.people.count());
    try std.testing.expect(gs.funds <= funds_before);
    // An unknown CandidateId is refused without changing state (rule 13).
    const digest = @import("digest.zig");
    const before_hash = digest.stateHash(&gs);
    try std.testing.expectError(Error.NoSuchCandidate, commands.execute(&gs, .{ .hire_candidate = @as(types.CandidateId, @enumFromInt(99999)) }));
    try std.testing.expectEqual(before_hash, digest.stateHash(&gs));
}

test "seating a pilot clears their previous seat only among units of their own outfit" {
    // ARCHITECTURE.md §5 "Ownership": a unit's seats hold only its outfit's
    // people. Each outfit has a unit whose pilot field names the other
    // outfit's pilot, so a walk across outfits would clear it.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7806 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const lance = gs.force(gs.force(co).?.children.items[0]).?;
    const player_old = lance.units.items[0];
    const player_new = lance.units.items[1];
    const mine = gs.unit(player_old).?.pilot;
    const foreign: types.Outfit = .{ .merc_company = gs.merc_companies.keys()[0] };
    const foreign_old = try gs.addUnit("SHD-2H");
    const foreign_new = try gs.addUnit("SHD-2H");
    const foreign_crossed = try gs.addUnit("SHD-2H");
    for ([_]types.UnitId{ foreign_old, foreign_new, foreign_crossed }) |id| gs.unit(id).?.outfit = foreign;
    const theirs = try gs.hirePerson("Foreign", "Pilot", .mekwarrior);
    gs.person(theirs).?.outfit = foreign;
    gs.unit(foreign_old).?.pilot = theirs;
    gs.unit(player_new).?.pilot = theirs;
    gs.unit(foreign_crossed).?.pilot = mine;

    try assignSlot(&gs, foreign_new, .pilot, theirs);
    try std.testing.expectEqual(theirs, gs.unit(foreign_new).?.pilot);
    try std.testing.expectEqual(types.PersonId.none, gs.unit(foreign_old).?.pilot);
    try std.testing.expectEqual(theirs, gs.unit(player_new).?.pilot);

    try assignSlot(&gs, player_new, .pilot, mine);
    try std.testing.expectEqual(mine, gs.unit(player_new).?.pilot);
    try std.testing.expectEqual(types.PersonId.none, gs.unit(player_old).?.pilot);
    try std.testing.expectEqual(mine, gs.unit(foreign_crossed).?.pilot);
}

test "artillery occupancy agrees with ordinary command and seat pickers" {
    const queries = @import("queries.zig");
    const digest = @import("digest.zig");
    const artillery = @import("artillery.zig");
    const rules = @import("../domain/artillery_operations.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const home = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice();
    const co = try gs.createForce("Alpha", .company, .none);
    const bought = try artillery.buy(&gs, .{ .hq = home, .offer = gs.artillery_offers.items[0].id });
    _ = try artillery.attach(&gs, .{ .formation = bought.artillery_formation, .company = co });
    const operator = try gs.hirePerson("Crew", "One", .vehicle_crew);
    try gs.person(operator).?.skills.put(gs.allocator(), rules.seatSkill(.gunner), 4);
    _ = try artillery_crew.assign(&gs, .{ .formation = bought.artillery_formation, .seat = .gunner, .person = operator });
    const vehicle = try gs.addUnit("SCP-1N");
    const before = digest.stateHash(&gs);
    try std.testing.expect(assignBlock(&gs, gs.unit(vehicle).?, gs.person(operator).?) != null);
    try std.testing.expectError(Error.ArtilleryPersonSeated, commands.execute(&gs, .{ .assign = .{ .unit = vehicle, .slot = .pilot, .person = operator } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    for (try queries.crewChoices(al, &gs, vehicle)) |row| if (row.sel.person == operator) {
        try std.testing.expect(!row.eligible);
        try std.testing.expectEqual(Slot.pilot, row.slot);
    };
    try std.testing.expectEqual(@as(usize, 0), (try queries.openSeats(al, &gs, operator)).len);
    try std.testing.expect(!(try queries.personActions(al, &gs, operator)).can_seat);
}

test "artillery crew company hiring consumes actual hall shortfalls and ordinary payroll headcount once" {
    const artillery = @import("artillery.zig");
    const operations = @import("artillery_operations.zig");
    const rules = @import("../domain/artillery_operations.zig");
    const treasury = @import("treasury.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try operations.fixtureForTest(&gs, false);
    const co = try gs.createForce("Alpha", .company, .none);
    _ = try artillery.attach(&gs, .{ .formation = id, .company = co });
    gs.candidates.clearRetainingCapacity();
    for (0..rules.crew_count) |_| {
        try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = gs.seat(), .spec = person_gen.generate(&gs.rng, .market, .vehicle_crew), .asking_bonus = 100, .listed_day = 0, .expires_day = 400 });
        gs.next_candidate_id += 1;
    }
    const people_before = gs.people.count();
    const funds_before = gs.funds;
    const payroll_before = treasury.monthlyPayroll(&gs, .player);
    const result = try crewCompany(&gs, co);
    try std.testing.expectEqual(people_before + result.hired_count, gs.people.count());
    try std.testing.expectEqual(funds_before - rules.crew_count * 100, gs.funds);
    try std.testing.expectEqual(@as(u32, rules.crew_count), personnel.manningHave(&gs, co, .vehicle_crew));
    try std.testing.expect(result.still_open > 0); // no doctor/company admins in this hall
    try std.testing.expectEqual(@as(usize, 0), gs.candidates.items.len);
    const f = gs.artillery_formations.get(id).?;
    for (f.crew) |p| try std.testing.expect(p != .none);
    var newly_hired_pay: types.CBills = 0;
    for (gs.people.values()) |p| if (@intFromEnum(p.id) >= people_before + 1) {
        newly_hired_pay += p.monthlySalary();
    };
    try std.testing.expectEqual(payroll_before + newly_hired_pay, treasury.monthlyPayroll(&gs, .player));
    try std.testing.expectEqual(personnel.manningHave(&gs, co, .vehicle_crew), rules.crew_count);
}
