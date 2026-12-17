//! Company posture: the one cascade every screen, warning and refusal reads (ARCH §9.7).
//! MekHQ counterpart: none (§9.7 is this game's extension) (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const contract_mod = @import("../domain/contract.zig");
const force_mod = @import("../domain/force.zig");
const person_mod = @import("../domain/person.zig");
const GameState = @import("state.zig").GameState;
const founding = @import("founding.zig");

/// Where a company stands (ARCH §9.7): the one cascade every screen,
/// warning and refusal reads. Contract first (en route, then on
/// station), then the road home, then a world it idles on, else home. A
/// company of any outfit stands by its own contract
/// (`GameState.deploymentContract`).
pub const CompanyPosture = union(enum) {
    home,
    en_route: *contract_mod.Contract,
    deployed: *contract_mod.Contract,
    returning: u32, // arrival day
    idle_afield: []const u8, // planet key
};

pub fn companyPosture(gs: *GameState, company: types.ForceId) CompanyPosture {
    if (gs.deploymentContract(company)) |c| return if (c.status == .transit) .{ .en_route = c } else .{ .deployed = c };
    const f = gs.forces.getPtr(company) orelse return .home;
    if (f.return_eta_day) |eta| return .{ .returning = eta };
    if (f.location_planet) |p| return .{ .idle_afield = p };
    return .home;
}

/// The world a company stands on (ARCH §9.7; docs/p5d-conflict-world-design.md
/// §K "Reach"): its deployment contract's world, en route (the destination)
/// or on station; else the world it idles on; else its home HQ's world. A
/// company returning home stands on its home HQ's world, because
/// `contract_control` clears `location_planet` when it starts home. Null
/// only when it has no home HQ. The one company-position rule: transfer
/// days and news reach (`news.newsReach`) read it.
pub fn companyWorld(gs: *GameState, company: types.ForceId) ?[]const u8 {
    if (gs.deploymentContract(company)) |c| return c.planet_key;
    if (gs.force(company)) |f| if (f.location_planet) |p| return p;
    return if (gs.hqs.getPtr(gs.homeHqFor(company))) |h| h.planet_key else null;
}

/// The world a person stands on (ARCH §9.7): the world of the HQ they are
/// posted to, when it exists; else their company's (`companyWorld`: its
/// contract's world en route and on station, the world it idles on, else
/// its home HQ's); else their home HQ's (`GameState.homeHqOf`, the seat for
/// someone in no company). Null only when none of these names an HQ that
/// exists. The one person-position rule: co-located recruiting
/// (`rivals.recruitingCompanyOn`) and the People view read it. Pure, no RNG.
pub fn personWorld(gs: *GameState, p: *const person_mod.Person) ?[]const u8 {
    if (p.posted_hq != .none) if (gs.hqs.getPtr(p.posted_hq)) |h| return h.planet_key;
    const co = gs.companyOf(p.assigned_force);
    if (gs.forces.getPtr(co) != null) if (companyWorld(gs, co)) |world| return world;
    return if (gs.hqs.getPtr(gs.homeHqOf(p))) |h| h.planet_key else null;
}

/// Is the company physically at its home HQ (not deployed, not idling
/// on a contract world, not travelling)?
pub fn isCompanyHome(gs: *GameState, company: types.ForceId) bool {
    return companyPosture(gs, company) == .home;
}

/// Out on a contract (en route or on station). Not the opposite of
/// home: a company returning or idling afield is neither.
pub fn isCompanyDeployed(gs: *GameState, company: types.ForceId) bool {
    return gs.deploymentContract(company) != null;
}

test "company posture is one cascade: contract, then the road home, then a world, else home" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5 });
    defer gs.deinit();
    const home = try founding.createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var co: types.ForceId = .none;
    var it = gs.forces.iterator();
    while (it.next()) |e| if (e.value_ptr.echelon == .company) {
        co = e.value_ptr.id;
    };
    const home_world = gs.hqs.get(home).?.planet_key;
    try std.testing.expect(!std.mem.eql(u8, home_world, "galatea") and !std.mem.eql(u8, home_world, "skye"));
    try std.testing.expect(companyPosture(&gs, co) == .home);
    try std.testing.expect(isCompanyHome(&gs, co) and !isCompanyDeployed(&gs, co));
    try std.testing.expectEqualStrings(home_world, companyWorld(&gs, co).?);
    const f = gs.forces.getPtr(co).?;
    f.location_planet = "galatea";
    try std.testing.expect(companyPosture(&gs, co) == .idle_afield);
    try std.testing.expect(!isCompanyHome(&gs, co) and !isCompanyDeployed(&gs, co));
    try std.testing.expectEqualStrings("galatea", companyWorld(&gs, co).?);
    // On the road home the company has left its world (`contract_control`
    // clears it) and stands on its home HQ's.
    f.location_planet = null;
    f.return_eta_day = 40;
    try std.testing.expect(companyPosture(&gs, co) == .returning);
    try std.testing.expectEqual(@as(u32, 40), companyPosture(&gs, co).returning);
    try std.testing.expectEqualStrings(home_world, companyWorld(&gs, co).?);
    f.return_eta_day = null;
    // A contract it runs puts it on the contract's world, en route (the
    // destination) and on station, ahead of the world it idles on.
    f.location_planet = "galatea";
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "skye", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = co });
    try std.testing.expect(companyPosture(&gs, co) == .en_route);
    try std.testing.expectEqualStrings("skye", companyWorld(&gs, co).?);
    gs.contracts.getPtr(cid).?.status = .active;
    try std.testing.expect(companyPosture(&gs, co) == .deployed);
    try std.testing.expectEqualStrings("skye", companyWorld(&gs, co).?);
}

test "a person stands on their posted HQ's world, else their company's world, else their home HQ's" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5 });
    defer gs.deinit();
    const seat = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const home_world = gs.hqs.get(seat).?.planet_key;
    // Four unequal worlds: the seat's, a field HQ's on vega, the world the
    // company idles on (galatea) and its contract's (skye).
    for ([_][]const u8{ "vega", "galatea", "skye" }) |w| try std.testing.expect(!std.mem.eql(u8, home_world, w));
    const field = try @import("campaign_scripts.zig").hqForTest(&gs, "vega");
    var pilot: types.PersonId = .none;
    for (gs.people.values()) |p| if (p.role == .mekwarrior and gs.companyOf(p.assigned_force) == co and p.posted_hq == .none) {
        pilot = p.id;
        break;
    };
    try std.testing.expect(pilot != .none);
    const admin = try gs.hirePerson("A", "Admin", .admin_hr);
    gs.person(admin).?.posted_hq = field;
    const loose = try gs.hirePerson("A", "Loose", .mekwarrior);
    try std.testing.expectEqual(types.ForceId.none, gs.person(loose).?.assigned_force);
    try std.testing.expectEqual(types.HqId.none, gs.person(loose).?.posted_hq);

    // Posted: that HQ's world. Unassigned: the seat's world.
    try std.testing.expectEqualStrings("vega", personWorld(&gs, gs.person(admin).?).?);
    try std.testing.expectEqualStrings(home_world, personWorld(&gs, gs.person(loose).?).?);
    // A pilot of a company at home stands on its home HQ's world.
    try std.testing.expectEqualStrings(home_world, personWorld(&gs, gs.person(pilot).?).?);
    // Idle afield: the world the company idles on.
    gs.forces.getPtr(co).?.location_planet = "galatea";
    try std.testing.expectEqualStrings("galatea", personWorld(&gs, gs.person(pilot).?).?);
    // En route and on station: the contract's world.
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "skye", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = co });
    try std.testing.expectEqualStrings("skye", personWorld(&gs, gs.person(pilot).?).?);
    gs.contracts.getPtr(cid).?.status = .active;
    try std.testing.expectEqualStrings("skye", personWorld(&gs, gs.person(pilot).?).?);
    // A posting outranks the company: posted to the field HQ, the pilot
    // stands on vega while the company is on station on skye.
    gs.person(pilot).?.posted_hq = field;
    try std.testing.expectEqualStrings("vega", personWorld(&gs, gs.person(pilot).?).?);
    // The others are unmoved by the company's travels.
    try std.testing.expectEqualStrings("vega", personWorld(&gs, gs.person(admin).?).?);
    try std.testing.expectEqualStrings(home_world, personWorld(&gs, gs.person(loose).?).?);
}

test "a merc company stands by its own contract: en route in transit, deployed on station, on the contract's world" {
    // ARCHITECTURE.md §5 "Ownership": where a company stands is keyed by
    // the company, so another outfit's contract places its own company.
    const sites = @import("sites.zig");
    const rivals = @import("rivals.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const company = gs.merc_companies.keys()[0];
    const co = rivals.mercCompanyForce(&gs, company).?;
    const base_world = gs.hqs.get(rivals.mercCompanyBaseHq(&gs, company).?).?.planet_key;
    try std.testing.expect(companyPosture(&gs, co) == .home);
    try std.testing.expectEqualStrings(base_world, companyWorld(&gs, co).?);
    const world = if (std.mem.eql(u8, base_world, "skye")) "galatea" else "skye";
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = world, .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = co });
    try std.testing.expectEqual(types.Outfit{ .merc_company = company }, gs.contractOutfit(gs.contracts.getPtr(cid).?));
    try std.testing.expect(companyPosture(&gs, co) == .en_route);
    try std.testing.expect(isCompanyDeployed(&gs, co) and !isCompanyHome(&gs, co));
    try std.testing.expectEqual(cid, gs.deploymentContract(co).?.id);
    try std.testing.expectEqualStrings(world, companyWorld(&gs, co).?);
    try std.testing.expectEqualStrings(world, sites.sitePlanetKey(&gs, .{ .company = co }).?);
    gs.contracts.getPtr(cid).?.status = .active;
    try std.testing.expect(companyPosture(&gs, co) == .deployed);
    try std.testing.expectEqual(cid, gs.deploymentContract(co).?.id);
    try std.testing.expectEqualStrings(world, companyWorld(&gs, co).?);
    try std.testing.expectEqualStrings(world, sites.sitePlanetKey(&gs, .{ .company = co }).?);
}

test "a contract belongs to its company's outfit: an offer and a disbanded company's are the player's" {
    // ARCHITECTURE.md §5 "Ownership"; `GameState.contractOutfit`.
    const rivals = @import("rivals.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 11 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const player = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const company = gs.merc_companies.keys()[0];
    var c: contract_mod.Contract = .{ .id = @enumFromInt(1), .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 100_000 } };
    // An offer has no company; a disbanded company's contract keeps none.
    try std.testing.expectEqual(@as(types.Outfit, .player), gs.contractOutfit(&c));
    try std.testing.expect(gs.contractOwnedByPlayer(&c));
    c.status = .completed;
    try std.testing.expect(gs.contractOwnedByPlayer(&c));
    c.status = .active;
    c.assigned_company = player;
    try std.testing.expectEqual(@as(types.Outfit, .player), gs.contractOutfit(&c));
    c.assigned_company = rivals.mercCompanyForce(&gs, company).?;
    try std.testing.expectEqual(types.Outfit{ .merc_company = company }, gs.contractOutfit(&c));
    try std.testing.expect(!gs.contractOwnedByPlayer(&c));
    // Commands and views resolve only the player's id.
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    c.id = cid;
    try gs.contracts.put(gs.allocator(), cid, c);
    try std.testing.expectEqual(@as(?*contract_mod.Contract, null), gs.playerContract(cid));
    gs.contracts.getPtr(cid).?.assigned_company = player;
    try std.testing.expectEqual(gs.contracts.getPtr(cid), gs.playerContract(cid));
}

test "posture x sites.siteForForce: siteForForce returns company site iff !isCompanyHome" {
    const sites = @import("sites.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    _ = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    var co: types.ForceId = .none;
    var it = gs.forces.iterator();
    while (it.next()) |e| if (e.value_ptr.echelon == .company) {
        co = e.value_ptr.id;
    };
    // home: siteForForce returns the home site (not .{ .company = co })
    try std.testing.expect(isCompanyHome(&gs, co));
    const home_site = sites.siteForForce(&gs, co);
    try std.testing.expect(home_site != .company);

    // idle_afield: siteForForce returns .{ .company = co }
    const f = gs.forces.getPtr(co).?;
    f.location_planet = "galatea";
    try std.testing.expect(!isCompanyHome(&gs, co));
    const afield_site = sites.siteForForce(&gs, co);
    try std.testing.expectEqual(types.Site{ .company = co }, afield_site);

    // returning: siteForForce returns .{ .company = co }
    f.return_eta_day = 40;
    try std.testing.expect(!isCompanyHome(&gs, co));
    const ret_site = sites.siteForForce(&gs, co);
    try std.testing.expectEqual(types.Site{ .company = co }, ret_site);
}
