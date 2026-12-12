//! NPC contract policy: every effect through the player's contract owners
//! (docs/p5d-conflict-world-design.md §A "NPC company location and
//! travel", §D "NPC hires are contracts", §K step 1, §L principle 3,
//! decision P5, R11b). While an offensive conflict prepares, its aggressor
//! side hires merc companies as contracts of the player's type through the
//! player's acceptance (`contract_control.hireMercCompany`); each travels,
//! arrives, is paid, completes and goes home by the player's travel,
//! arrival, payday, completion and recall cores, quietly.
//! No MekHQ counterpart: MekHQ has no persistent NPC companies taking
//! contracts (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const conflict_mod = @import("../domain/conflict.zig");
const faction_mod = @import("../domain/faction.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const contract_control = @import("contract_control.zig");
const posture = @import("posture.zig");
const rivals = @import("rivals.zig");

/// The markets-phase NPC contract step (§K step 1), after the political
/// world moves (`politics.advanceWorld`) and before the board posts. In
/// order:
/// 1. returns: each merc company whose road home ends today is home
///    (`contract_control.reachHome`);
/// 2. arrivals: each NPC contract whose arrival day has come is on station
///    (`contract_control.arrive`);
/// 3. releases: each NPC contract whose term is served completes
///    (`contract_control.closeCompleted`) and its company starts home by the
///    player's recall travel rule (`contract_control.returnDays`,
///    `contract_control.startHome`);
/// 4. on payday, each NPC contract `Contract.paidOnPayday` holds paid
///    today credits its monthly net to its company's base HQ funds
///    (`rivals.creditMercCompanyFunds`): a term ending today is unpaid and
///    an arrival today is paid, as the player's payday;
/// 5. hires (`runHires`).
/// Each lifecycle step walks the merc companies in id order and draws
/// nothing; none reads another company's. A company's contract and road
/// are its root company force's (`rivals.mercCompanyForce`), so one with
/// none, which no loaded campaign holds, has neither. No step writes a ledger row, log
/// line or news item (decision R11b-D9). Each step and each hire is
/// failure-atomic; the advance command's campaign backup keeps the day
/// atomic (rule 17).
pub fn runDaily(gs: *GameState) !void {
    runReturns(gs);
    runArrivals(gs);
    try runReleases(gs);
    if (gs.clock.date.isPayday()) try runPayday(gs);
    try runHires(gs);
}

fn runReturns(gs: *GameState) void {
    const today = gs.clock.day_index;
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const f = gs.force(root).?;
        if (contract_control.homeDue(f, today)) contract_control.reachHome(f);
    }
}

fn runArrivals(gs: *GameState) void {
    const today = gs.clock.day_index;
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const c = gs.deploymentContract(root) orelse continue;
        if (contract_control.arrivalDue(c, today)) contract_control.arrive(gs, c);
    }
}

fn runReleases(gs: *GameState) error{CorruptSave}!void {
    const today = gs.clock.day_index;
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const c = gs.deploymentContract(root) orelse continue;
        if (!contract_control.termServed(c, today)) continue;
        // The road home is reckoned before the close, so a company with no
        // way home is corrupt with nothing changed.
        const days = contract_control.returnDays(gs, root, c.planet_key) orelse return error.CorruptSave;
        contract_control.closeCompleted(gs, c);
        contract_control.startHome(gs, root, days);
    }
}

fn runPayday(gs: *GameState) error{CorruptSave}!void {
    const today = gs.clock.day_index;
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const c = gs.deploymentContract(root) orelse continue;
        if (c.paidOnPayday(today)) try rivals.creditMercCompanyFunds(gs, id, c.monthly_net);
    }
}

/// Conflict `c` hires for its aggressor side on `day` (§D; decision
/// R11b-D3): an unresolved offensive conflict, opened, and `preparing`
/// (`conflict.status`). Pure.
pub fn aggressorHiring(c: *const conflict_mod.Conflict, day: u32) bool {
    return c.family == .offensive and day >= c.opened_day and conflict_mod.status(c, day) == .preparing;
}

/// The NPC contracts conflict `id`'s aggressor side has hired, in any
/// status (decision R11b-D3): each contract it backs on that side that is
/// not the player's (`GameState.contractOwnedByPlayer`). The player's never
/// count. Pure.
pub fn aggressorHires(gs: *const GameState, id: types.ConflictId) usize {
    var n: usize = 0;
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id == id and c.side == .aggressor and !gs.contractOwnedByPlayer(c)) n += 1;
    }
    return n;
}

/// Merc company `id` may be hired by `employer`'s side against `defender`
/// today (§D "NPC hires are contracts"; decision R11b-D3): undissolved,
/// ready (`rivals.mercCompanyReadyOn`), not under strength
/// (`rivals.mercCompanyBelowLine`, the player's crewed readiness), home
/// (`posture.isCompanyHome` of its root company force), uncommitted
/// (`rivals.mercCompanyCommitted`), and of a faction neither in the
/// employer's `foes` (factions.zon) nor the defender's. False for an id with
/// no company or no root force. Pure.
pub fn hireCandidate(gs: *GameState, id: types.MercCompanyId, employer: *const faction_mod.FactionRow, defender: []const u8) bool {
    const company = gs.merc_companies.get(id) orelse return false;
    if (company.dissolved_day != 0) return false;
    if (!rivals.mercCompanyReadyOn(company, gs.clock.day_index)) return false;
    if (rivals.mercCompanyBelowLine(gs, id)) return false;
    const root = rivals.mercCompanyForce(gs, id) orelse return false;
    if (!posture.isCompanyHome(gs, root)) return false;
    if (rivals.mercCompanyCommitted(gs, id)) return false;
    if (std.mem.eql(u8, company.faction_key, defender)) return false;
    for (employer.foes) |foe| if (std.mem.eql(u8, foe, company.faction_key)) return false;
    return true;
}

/// One candidate for a side, with the day it would arrive.
const Candidate = struct {
    arrive_day: u32,
    id: types.MercCompanyId,
    force: types.ForceId,

    fn before(_: void, a: Candidate, b: Candidate) bool {
        if (a.arrive_day != b.arrive_day) return a.arrive_day < b.arrive_day;
        return @intFromEnum(a.id) < @intFromEnum(b.id);
    }
};

/// The hires (§D; decisions R11b-D1, R11b-D3): for each conflict hiring
/// for its aggressor side today (`aggressorHiring`) whose aggressor faction
/// hires, in `ConflictId` order, while fewer than `npc_hires_per_side` NPC
/// contracts back that side (`aggressorHires`), the candidates
/// (`hireCandidate`) are tried earliest arrival first, by the travel rule
/// from where each stands (`contract_control.transitDaysFor`), then lower
/// `MercCompanyId`, through `contract_control.hireMercCompany`. An expected
/// refusal (`contract_control.HireRefusal`), a late candidate's
/// `TooLateToArrive` above all, leaves that company unhired and the next is
/// tried; allocation and corruption errors propagate. Reads no player
/// presence, HQ, board, rating, standing, cooling or difficulty; the rival
/// overlay's commitment (`rivals.mercCompanyCommitted`) is its only player
/// input (R11b-D8). Each hire is failure-atomic.
fn runHires(gs: *GameState) !void {
    const today = gs.clock.day_index;
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
    for (gs.conflicts.values()) |*c| {
        if (!aggressorHiring(c, today)) continue;
        const employer_key = conflict_mod.sideFaction(c, .aggressor) orelse return error.CorruptSave;
        const employer = faction_mod.find(employer_key) orelse return error.CorruptSave;
        if (!employer.hires) continue;
        var hired = aggressorHires(gs, c.id);
        if (hired >= tuning.politics.npc_hires_per_side) continue;
        candidates.clearRetainingCapacity();
        for (gs.merc_companies.keys()) |id| {
            if (!hireCandidate(gs, id, employer, c.defender.faction_key)) continue;
            const root = rivals.mercCompanyForce(gs, id).?;
            try candidates.append(scratch.allocator(), .{ .arrive_day = today + contract_control.transitDaysFor(gs, root, c.planet_key, 0), .id = id, .force = root });
        }
        std.mem.sort(Candidate, candidates.items, {}, Candidate.before);
        for (candidates.items) |candidate| {
            if (hired >= tuning.politics.npc_hires_per_side) break;
            _ = contract_control.hireMercCompany(gs, c.id, candidate.force) catch |err| switch (err) {
                error.OutOfMemory, error.CorruptSave => |e| return e,
                error.UnknownForce, error.NotACompany, error.CompanyDissolved, error.CompanyDeployed, error.CompanyInTransit, error.UnknownConflict, error.NoAggressorPosition, error.TooLateToArrive, error.OppositeSide => continue,
            };
            hired += 1;
        }
    }
}

// ---------------------------------------------------------------- tests

const contract_mod = @import("../domain/contract.zig");
const planet = @import("../domain/planet.zig");
const logistics = @import("../econ/logistics.zig");
const market = @import("../econ/market.zig");

/// A founded campaign (an LC commander, no company of the player's) whose
/// seat sees an offensive conflict opened today
/// (`contract_market.worldForTest`), its strike a year out so every merc
/// company reaches it in time. Returns the conflict. A strike so far out is
/// no timeline `politics.validate` admits, so the campaign is never saved.
/// Tests only.
pub fn conflictForTest(gs: *GameState) !types.ConflictId {
    std.debug.assert(@import("builtin").is_test);
    _ = try @import("commands.zig").execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const id = try @import("contract_market.zig").worldForTest(gs);
    strikeInForTest(gs, id, 365);
    return id;
}

/// Put conflict `id`'s strike `lead` days (at least two) from today, its
/// discovery before it and its end a month after. Tests only.
pub fn strikeInForTest(gs: *GameState, id: types.ConflictId, lead: u32) void {
    std.debug.assert(@import("builtin").is_test and lead >= 2);
    const c = gs.conflicts.getPtr(id).?;
    c.strike_day = gs.clock.day_index + lead;
    c.expires_day = c.strike_day.? + 30;
    if (c.discovery_day >= c.strike_day.?) c.discovery_day = c.strike_day.? - 1;
}

/// The merc company conflict `id`'s aggressor side hires first today: the
/// candidate (`hireCandidate`) that arrives earliest from its base by
/// `logistics.daysBetween`, then the lowest id; null when there is none.
/// Reckoned here apart from `runHires`. Tests only.
pub fn firstCandidateForTest(gs: *GameState, id: types.ConflictId) ?types.MercCompanyId {
    std.debug.assert(@import("builtin").is_test);
    const c = gs.conflicts.getPtr(id).?;
    const employer = faction_mod.find(conflict_mod.sideFaction(c, .aggressor).?).?;
    const world = planet.find(c.planet_key).?;
    var best: ?types.MercCompanyId = null;
    var best_days: u32 = 0;
    for (gs.merc_companies.keys()) |company| {
        if (!hireCandidate(gs, company, employer, c.defender.faction_key)) continue;
        const days = logistics.daysBetween(rivals.mercCompanyBaseWorld(gs, company) catch unreachable, world);
        if (best == null or days < best_days or (days == best_days and @intFromEnum(company) < @intFromEnum(best.?))) {
            best = company;
            best_days = days;
        }
    }
    return best;
}

/// The player's people as they stand, morale, fatigue and tours included,
/// in one hash. Tests only.
fn playerPeopleHashForTest(gs: *GameState) u64 {
    var h = std.hash.Wyhash.init(0);
    var n: usize = 0;
    for (gs.people.values()) |p| if (p.ownedByPlayer()) {
        @import("digest.zig").update(&h, p);
        n += 1;
    };
    @import("digest.zig").update(&h, n);
    return h.final();
}

/// The NPC contracts backed by conflict `id`'s aggressor side, in contract
/// order, into `out`; how many. Tests only.
fn hiresForTest(gs: *GameState, id: types.ConflictId, out: []types.ContractId) usize {
    var n: usize = 0;
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id != id or c.side != .aggressor or gs.contractOwnedByPlayer(c)) continue;
        out[n] = c.id;
        n += 1;
    }
    return n;
}

test "a preparing conflict's aggressor side hires one merc company, the earliest to arrive, and none before it opens, from its discovery, for a standing need or for a faction that hires no one" {
    // docs/p5d-conflict-world-design.md §D; decisions R11b-D1, R11b-D3.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87001 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const c = gs.conflicts.get(id).?;
    try std.testing.expect(faction_mod.find(conflict_mod.sideFaction(&c, .aggressor).?).?.hires);
    try std.testing.expect(aggressorHiring(&c, gs.clock.day_index));
    const first = firstCandidateForTest(&gs, id).?;
    var hires: [4]types.ContractId = undefined;
    {
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, tuning.politics.npc_hires_per_side), hiresForTest(&g, id, &hires));
        const hired = g.contracts.get(hires[0]).?;
        try std.testing.expectEqual(rivals.mercCompanyForce(&g, first).?, hired.assigned_company);
        // No standing need hires.
        for (g.contracts.values()) |*k| if (!g.contractOwnedByPlayer(k)) try std.testing.expectEqual(id, k.conflict_id);
        // A side that has its hire hires no more.
        g.clock.advance();
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, tuning.politics.npc_hires_per_side), hiresForTest(&g, id, &hires));
    }
    const Case = enum { before_opening, discovered, non_hiring_faction };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const k = g.conflicts.getPtr(id).?;
        switch (case) {
            .before_opening => k.opened_day = g.clock.day_index + 1,
            .discovered => k.discovery_day = g.clock.day_index,
            .non_hiring_faction => k.aggressor.?.faction_key = "CS",
        }
        try std.testing.expect(!aggressorHiring(k, g.clock.day_index) or !faction_mod.find(k.aggressor.?.faction_key).?.hires);
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, 0), hiresForTest(&g, id, &hires));
    }
}

test "the hire passes over a merc company that is dissolved, not ready, under strength, deployed, returning, committed by the rival overlay, or of a foe's or the defender's faction, and takes the next in arrival order" {
    // Decision R11b-D3; docs/p5d-conflict-world-design.md §D.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87002 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const c = gs.conflicts.get(id).?;
    const employer = faction_mod.find(c.aggressor.?.faction_key).?;
    try std.testing.expect(employer.foes.len > 0);
    const Case = enum { dissolved, not_ready, under_strength, deployed, returning, overlay_committed, foe_faction, defender_faction };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const company = g.merc_companies.getPtr(first).?;
        const root = rivals.mercCompanyForce(&g, first).?;
        const today = g.clock.day_index;
        switch (case) {
            .dissolved => company.dissolved_day = today + 1,
            .not_ready => company.ready_day = today + 1,
            .under_strength => for (g.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, first)) {
                u.pilot = .none;
            },
            .deployed, .overlay_committed => {
                const cid: types.ContractId = @enumFromInt(g.next_contract_id);
                g.next_contract_id += 1;
                try g.contracts.put(g.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .active, .assigned_company = if (case == .deployed) root else .none });
                if (case == .overlay_committed) try g.rivals.put(g.allocator(), @enumFromInt(1), .{ .id = @enumFromInt(1), .contract = cid, .merc_company_id = first });
            },
            .returning => g.force(root).?.return_eta_day = today + 5,
            .foe_faction => company.faction_key = employer.foes[0],
            .defender_faction => company.faction_key = c.defender.faction_key,
        }
        try std.testing.expect(!hireCandidate(&g, first, employer, c.defender.faction_key));
        const next = firstCandidateForTest(&g, id).?;
        try std.testing.expect(next != first);
        try runDaily(&g);
        var hires: [4]types.ContractId = undefined;
        try std.testing.expectEqual(@as(usize, 1), hiresForTest(&g, id, &hires));
        try std.testing.expectEqual(rivals.mercCompanyForce(&g, next).?, g.contracts.get(hires[0]).?.assigned_company);
    }
}

test "candidates on one world are tried in id order, a player's contract on the aggressor side neither counts nor blocks a hire, and with every candidate late none is hired" {
    // Decision R11b-D3; docs/p5d-conflict-world-design.md §A "Arriving late".
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87003 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    var hires: [4]types.ContractId = undefined;
    {
        // Every candidate's base moved to the first's world: the earliest
        // arrival ties, and the lowest id goes.
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const world = (try rivals.mercCompanyBase(&g, first)).planet_key;
        var lowest: ?types.MercCompanyId = null;
        var tied: usize = 0;
        const c = g.conflicts.get(id).?;
        const employer = faction_mod.find(c.aggressor.?.faction_key).?;
        for (g.merc_companies.keys()) |company| {
            (try rivals.mercCompanyBase(&g, company)).planet_key = world;
            if (!hireCandidate(&g, company, employer, c.defender.faction_key)) continue;
            tied += 1;
            if (lowest == null or @intFromEnum(company) < @intFromEnum(lowest.?)) lowest = company;
        }
        try std.testing.expect(tied >= 2);
        try std.testing.expectEqual(lowest, firstCandidateForTest(&g, id));
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, 1), hiresForTest(&g, id, &hires));
        try std.testing.expectEqual(rivals.mercCompanyForce(&g, lowest.?).?, g.contracts.get(hires[0]).?.assigned_company);
    }
    {
        // The player's own position on the aggressor side.
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const alpha = try g.createForce("Alpha", .company, .none);
        const cid: types.ContractId = @enumFromInt(g.next_contract_id);
        g.next_contract_id += 1;
        try g.contracts.put(g.allocator(), cid, .{ .id = cid, .kind = .recon_raid, .employer_key = g.conflicts.get(id).?.aggressor.?.faction_key, .enemy_key = "PER", .planet_key = g.conflicts.get(id).?.planet_key, .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = alpha, .conflict_id = id, .side = .aggressor });
        try std.testing.expectEqual(@as(usize, 0), aggressorHires(&g, id));
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, 1), hiresForTest(&g, id, &hires));
        try std.testing.expectEqual(rivals.mercCompanyForce(&g, first).?, g.contracts.get(hires[0]).?.assigned_company);
    }
    {
        // A strike two days out: every candidate would arrive too late.
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        strikeInForTest(&g, id, 2);
        try std.testing.expect(firstCandidateForTest(&g, id) != null);
        const before = @import("digest.zig").stateHash(&g);
        try runDaily(&g);
        try std.testing.expectEqual(@as(usize, 0), hiresForTest(&g, id, &hires));
        try std.testing.expectEqual(before, @import("digest.zig").stateHash(&g));
    }
}

test "a hired merc company arrives on its day, is paid each payday on station, completes at its end day and is home on its return day, quietly, and can be hired again" {
    // docs/p5d-conflict-world-design.md §A "NPC company location and
    // travel", §D; decisions P5, R11b-D6, R11b-D9.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87004 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const root = rivals.mercCompanyForce(&gs, first).?;
    const base_world = (try rivals.mercCompanyBase(&gs, first)).planet_key;
    try runDaily(&gs);
    var hires: [4]types.ContractId = undefined;
    try std.testing.expectEqual(@as(usize, 1), hiresForTest(&gs, id, &hires));
    const cid = hires[0];
    // The shortest term, so the whole tour fits a short test.
    gs.contracts.getPtr(cid).?.terms.length_months = 2;
    const hired = gs.contracts.get(cid).?;
    const arrive_day = hired.arrive_day.?;
    try std.testing.expectEqual(contract_mod.ContractStatus.transit, hired.status);
    try std.testing.expectEqual(gs.clock.day_index + logistics.daysBetween(planet.find(base_world).?, planet.find(hired.planet_key).?), arrive_day);
    try std.testing.expect(posture.companyPosture(&gs, root) == .en_route);
    try std.testing.expect(rivals.mercCompanyCommitted(&gs, first));
    try std.testing.expect(!rivals.mercCompanyEligibleAsOpFor(&gs, first));
    // Quiet throughout: no ledger row, log line or news item, and nothing
    // of the player's moves.
    const ledger = gs.ledger.transactions.items.len;
    const log = gs.event_log.items.len;
    const news_count = gs.news_items.count();
    const funds = gs.funds;
    const reputation = gs.reputation;
    var standing = std.hash.Wyhash.init(0);
    @import("digest.zig").update(&standing, gs.faction_standing);
    const standing_before = standing.final();
    const people_before = playerPeopleHashForTest(&gs);
    const listings = try std.testing.allocator.dupe(@import("../econ/market.zig").Listing, gs.market_listings.items);
    defer std.testing.allocator.free(listings);
    var paid: usize = 0;
    var end_day: ?u32 = null;
    var home_day: ?u32 = null;
    while (home_day == null or gs.clock.day_index < home_day.?) {
        if (gs.clock.day_index > 1_000) return error.TestUnexpectedResult;
        gs.clock.advance();
        const today = gs.clock.day_index;
        const funds_before = try rivals.mercCompanyFunds(&gs, first);
        try runDaily(&gs);
        const c = gs.contracts.get(cid).?;
        if (today == arrive_day) {
            try std.testing.expectEqual(contract_mod.ContractStatus.active, c.status);
            try std.testing.expectEqual(@as(?u32, arrive_day), c.start_day);
            try std.testing.expectEqual(@as(?u32, arrive_day + contract_mod.termDays(2)), c.end_day);
            try std.testing.expectEqualStrings(c.planet_key, gs.force(root).?.location_planet.?);
            try std.testing.expect(posture.companyPosture(&gs, root) == .deployed);
            try std.testing.expect(rivals.mercCompanyCommitted(&gs, first));
            end_day = c.end_day;
            // No contract-world board.
            try std.testing.expectEqual(listings.len, gs.market_listings.items.len);
            for (gs.market_listings.items, listings) |l, was| try std.testing.expectEqual(was.id, l.id);
        }
        if (end_day != null and today == end_day.?) {
            try std.testing.expectEqual(contract_mod.ContractStatus.completed, c.status);
            try std.testing.expect(!rivals.mercCompanyCommitted(&gs, first));
            const f = gs.force(root).?;
            home_day = today + logistics.daysBetween(planet.find(c.planet_key).?, planet.find(base_world).?);
            try std.testing.expectEqual(home_day, f.return_eta_day);
            try std.testing.expect(posture.companyPosture(&gs, root) == .returning);
        }
        // Each payday pays the month's net into its base while on station.
        const delta = try rivals.mercCompanyFunds(&gs, first) - funds_before;
        if (gs.clock.date.isPayday() and c.status == .active) {
            try std.testing.expectEqual(c.monthly_net, delta);
            paid += 1;
        } else try std.testing.expectEqual(@as(types.CBills, 0), delta);
    }
    try std.testing.expect(paid >= 1);
    try std.testing.expect(posture.companyPosture(&gs, root) == .home);
    try std.testing.expectEqual(@as(?[]const u8, null), gs.force(root).?.location_planet);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(log, gs.event_log.items.len);
    try std.testing.expectEqual(news_count, gs.news_items.count());
    try std.testing.expectEqual(funds, gs.funds);
    try std.testing.expectEqual(reputation, gs.reputation);
    standing = std.hash.Wyhash.init(0);
    @import("digest.zig").update(&standing, gs.faction_standing);
    try std.testing.expectEqual(standing_before, standing.final());
    try std.testing.expectEqual(people_before, playerPeopleHashForTest(&gs));
    // Home, it is a candidate again and takes a second position.
    const c = gs.conflicts.get(id).?;
    try std.testing.expect(hireCandidate(&gs, first, faction_mod.find(c.aggressor.?.faction_key).?, c.defender.faction_key));
    const again = try contract_control.hireMercCompany(&gs, id, root);
    try std.testing.expect(again != cid);
    try std.testing.expectEqual(contract_mod.ContractStatus.transit, gs.contracts.get(again).?.status);
}

test "a payday pays an NPC contract arriving that day and not one whose term ends that day" {
    // `Contract.paidOnPayday`; ARCH §6: the lifecycle runs before the pay.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87005 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const arriving = try contract_control.hireMercCompany(&gs, id, rivals.mercCompanyForce(&gs, first).?);
    const second = firstCandidateForTest(&gs, id).?;
    const ending = try contract_control.hireMercCompany(&gs, id, rivals.mercCompanyForce(&gs, second).?);
    gs.clock.advance();
    while (!gs.clock.date.isPayday()) gs.clock.advance();
    const payday = gs.clock.day_index;
    gs.contracts.getPtr(arriving).?.arrive_day = payday;
    const e = gs.contracts.getPtr(ending).?;
    contract_control.arrive(&gs, e);
    e.end_day = payday;
    const funds = .{ try rivals.mercCompanyFunds(&gs, first), try rivals.mercCompanyFunds(&gs, second) };
    try runDaily(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(arriving).?.status);
    try std.testing.expectEqual(funds[0] + gs.contracts.get(arriving).?.monthly_net, try rivals.mercCompanyFunds(&gs, first));
    try std.testing.expectEqual(contract_mod.ContractStatus.completed, gs.contracts.get(ending).?.status);
    try std.testing.expectEqual(funds[1], try rivals.mercCompanyFunds(&gs, second));
}

test "a merc company on its own contract is committed and no OpFor while out, and a fold in transit or on station walks out on its contract by the player's recall rule, quietly, its side hiring no one in its place" {
    // docs/p5d-conflict-world-design.md §D "Release"; decisions P6,
    // R11b-D7, R11b-D8, R12-D4, R12-D5, R12-D6.
    const merc_lifecycle = @import("merc_lifecycle.zig");
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87006 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const root = rivals.mercCompanyForce(&gs, first).?;
    try std.testing.expect(rivals.mercCompanyEligibleAsOpFor(&gs, first));
    try std.testing.expect(!rivals.mercCompanyCommitted(&gs, first));
    const cid = try contract_control.hireMercCompany(&gs, id, root);
    try std.testing.expect(rivals.mercCompanyCommitted(&gs, first));
    try std.testing.expect(!rivals.mercCompanyEligibleAsOpFor(&gs, first));
    for ([_]contract_mod.ContractStatus{ .transit, .active }) |status| {
        errdefer std.debug.print("status {s}\n", .{@tagName(status)});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const c = g.contracts.getPtr(cid).?;
        if (status == .active) contract_control.arrive(&g, c);
        // Three weeks on, off payday, owing what no sale or credit covers.
        for (0..21) |_| g.clock.advance();
        try std.testing.expect(!g.clock.date.isPayday());
        (try rivals.mercCompanyBase(&g, first)).funds = -1_000_000_000;
        try std.testing.expect(rivals.mercCompanyCommitted(&g, first));
        try std.testing.expectEqual(@as(?merc_lifecycle.DissolutionCause, .bankrupt), try merc_lifecycle.dissolutionCause(&g, first));
        const today = g.clock.day_index;
        const clawback: types.CBills = if (status == .active) contract_control.breachClawback(&g, c) else 0;
        if (status == .active) try std.testing.expect(clawback > 0);
        const home_day = today + contract_control.returnDays(&g, root, c.planet_key).?;
        var proceeds: types.CBills = 0;
        for (g.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, first)) {
            proceeds += try market.unitSaleValue(std.testing.allocator, u);
        };
        const funds = try rivals.mercCompanyFunds(&g, first);
        const hired = aggressorHires(&g, id);
        const reputation = g.reputation;
        const cooling = g.faction_cooling.items.len;
        var standing = std.hash.Wyhash.init(0);
        @import("digest.zig").update(&standing, g.faction_standing);
        const standing_before = standing.final();
        const people_before = playerPeopleHashForTest(&g);
        const ledger = g.ledger.transactions.items.len;
        const log = g.event_log.items.len;

        try merc_lifecycle.runMercLifecycle(&g);

        try std.testing.expectEqual(today, g.merc_companies.get(first).?.dissolved_day);
        const breached = g.contracts.get(cid).?;
        try std.testing.expectEqual(contract_mod.ContractStatus.breached, breached.status);
        try std.testing.expectEqual(@as(?u32, today), breached.breach_day);
        try std.testing.expectEqual(funds - clawback + proceeds, try rivals.mercCompanyFunds(&g, first));
        try std.testing.expectEqual(@as(?u32, home_day), g.force(root).?.return_eta_day);
        try std.testing.expect(!rivals.mercCompanyCommitted(&g, first));
        // Nothing of the player's moves, and the only lines are the
        // dissolution's and its replacement's.
        try std.testing.expectEqual(reputation, g.reputation);
        try std.testing.expectEqual(cooling, g.faction_cooling.items.len);
        standing = std.hash.Wyhash.init(0);
        @import("digest.zig").update(&standing, g.faction_standing);
        try std.testing.expectEqual(standing_before, standing.final());
        try std.testing.expectEqual(people_before, playerPeopleHashForTest(&g));
        try std.testing.expectEqual(ledger, g.ledger.transactions.items.len);
        try std.testing.expectEqual(log + 2, g.event_log.items.len);
        for (g.event_log.items[log..]) |entry| try std.testing.expect(std.mem.indexOf(u8, entry.text, "[merc]") != null);
        // The side still counts the contract it backed, so it hires no one
        // in its place.
        try std.testing.expectEqual(hired, aggressorHires(&g, id));
        try runDaily(&g);
        try std.testing.expectEqual(hired, aggressorHires(&g, id));
        // The empty skeleton is home on its return day.
        while (g.clock.day_index < home_day) {
            g.clock.advance();
            try runDaily(&g);
        }
        try std.testing.expect(posture.companyPosture(&g, root) == .home);

        // The clawback is the one the player's breach of the same contract
        // on the same day posts.
        if (status == .active) {
            var twin = try campaign_backup.take(&gs);
            defer campaign_backup.discard(&twin);
            const k = twin.contracts.getPtr(cid).?;
            contract_control.arrive(&twin, k);
            for (0..21) |_| twin.clock.advance();
            const from = twin.ledger.transactions.items.len;
            try contract_control.breach(&twin, k, "recalled by command");
            var posted: types.CBills = 0;
            for (twin.ledger.transactions.items[from..]) |t| if (t.category == .breach_clawback) {
                posted -= t.amount;
            };
            try std.testing.expectEqual(clawback, posted);
        }
    }
}

test "a fixed-seed run's hires are pinned: the company, the conflict, the arrival by the travel rule and the terms" {
    // docs/p5d-conflict-world-design.md §D; decision P5. The first offensive
    // conflicts open on the first month start (day 31) and hire that day.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87007 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    while (gs.clock.day_index < 31) {
        try @import("tick.zig").clearHolds(&gs);
        _ = try commands.execute(&gs, .advance_day);
    }
    const Pin = struct { id: u32, company: u32, conflict: u32, world: []const u8, kind: contract_mod.ContractKind, transit: u32, length: u8, pay: types.CBills, bonus: types.CBills, transport: u8, overhead: u8, rights: contract_mod.CommandRights, dist: u32 };
    const pins = [_]Pin{
        .{ .id = 9, .company = 1, .conflict = 234, .world = "bryant", .kind = .planetary_assault, .transit = 38, .length = 6, .pay = 518_512, .bonus = 259_256, .transport = 30, .overhead = 25, .rights = .liaison, .dist = 126 },
        .{ .id = 10, .company = 11, .conflict = 235, .world = "keystone", .kind = .diversionary_raid, .transit = 59, .length = 4, .pay = 641_134, .bonus = 0, .transport = 60, .overhead = 50, .rights = .house, .dist = 235 },
    };
    var n: usize = 0;
    for (gs.contracts.values()) |*c| {
        if (gs.contractOwnedByPlayer(c)) continue;
        if (n == pins.len) return error.TestUnexpectedResult;
        const pin = pins[n];
        n += 1;
        try std.testing.expectEqual(pin.id, @intFromEnum(c.id));
        const company: types.MercCompanyId = @enumFromInt(pin.company);
        try std.testing.expectEqual(rivals.mercCompanyForce(&gs, company).?, c.assigned_company);
        try std.testing.expectEqual(pin.conflict, @intFromEnum(c.conflict_id));
        try std.testing.expectEqual(contract_mod.ConflictSide.aggressor, c.side);
        try std.testing.expectEqualStrings(pin.world, c.planet_key);
        try std.testing.expectEqual(pin.kind, c.kind);
        // It arrives by the travel rule from its base, hired on day 31.
        const base = try rivals.mercCompanyBaseWorld(&gs, company);
        try std.testing.expectEqual(logistics.daysBetween(base, planet.find(c.planet_key).?), c.transit_days);
        try std.testing.expectEqual(pin.transit, c.transit_days);
        try std.testing.expectEqual(@as(?u32, 31 + pin.transit), c.arrive_day);
        try std.testing.expectEqual(pin.dist, c.dist_ly);
        try std.testing.expectEqual(pin.length, c.terms.length_months);
        try std.testing.expectEqual(pin.pay, c.terms.base_pay_month);
        try std.testing.expectEqual(pin.bonus, c.terms.signing_bonus);
        try std.testing.expectEqual(pin.transport, c.terms.transport_pct);
        try std.testing.expectEqual(pin.overhead, c.terms.overhead_pct);
        try std.testing.expectEqual(pin.rights, c.terms.command_rights);
    }
    try std.testing.expectEqual(pins.len, n);
}
