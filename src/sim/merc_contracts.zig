//! NPC contract policy: every effect through the player's contract owners
//! (docs/p5d-conflict-world-design.md §A "NPC company location and
//! travel", §D "NPC hires are contracts", §K step 1, §L principle 3,
//! decision P5, R11b). While an offensive conflict prepares, its aggressor
//! side hires merc companies as contracts of the player's type through the
//! player's acceptance (`contract_control.hireMercCompany`); each travels,
//! arrives, is paid, completes and goes home by the player's travel,
//! arrival, payday, completion and recall cores, quietly, fights its own
//! engagements on station by the player's battle owners
//! (`battle.runDaily`; ARCHITECTURE.md §7 "NPC engagements", decisions
//! X1–X5), and below half strength past the grace window is breached by the
//! player's combat-ineffectiveness clock
//! (`contract_control.checkEffectiveness`; decision U2), a player holding
//! the other side told. The companies on station for a side are that
//! side's forces present (§A "The opposing force is built from records",
//! P5d.1k): `forcesPresent` is the one owner the battle routing, the
//! resolution sum, the rival overlay and the briefing read.
//! No MekHQ counterpart: MekHQ has no persistent NPC companies taking
//! contracts (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const conflict_mod = @import("../domain/conflict.zig");
const contract_mod = @import("../domain/contract.zig");
const faction_mod = @import("../domain/faction.zig");
const planet = @import("../domain/planet.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const contract_control = @import("contract_control.zig");
const politics = @import("politics.zig");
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
/// none, which no loaded campaign holds, has neither. No step writes a
/// ledger row or news item, and none a log line but an arrival's
/// late-arrival notice to a player holding the other side of its conflict
/// (`runArrivals`; decision R11b-D9, §A "Briefing honesty"); the other NPC
/// contract line is the leaving notice of a contract breached as
/// combat-ineffective, which the player's clock writes
/// (`contract_control.checkEffectiveness`, `leavingNoticeText`). Each step and
/// each hire is failure-atomic; the advance command's campaign backup keeps
/// the day atomic (rule 17).
pub fn runDaily(gs: *GameState) !void {
    runReturns(gs);
    try runArrivals(gs);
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

/// The arrivals step: each NPC contract whose arrival day has come is on
/// station (`contract_control.arrive`), in merc company id order. Each
/// arrival opposing a player position is announced (§A "Briefing
/// honesty"): for every player contract that holds a position
/// (`Contract.holdsPosition`) on the other side of the arrival's conflict,
/// one `.contract` log line tagged with that contract and its company,
/// naming who arrives, for whom and why (`arrivalNoticeText`). Every
/// notice is formatted and its log room reserved before the first arrival
/// commits (rules 12, 17), so an error changes nothing. An arrival
/// opposing no player position stays quiet (R11b-D9). Draws nothing.
fn runArrivals(gs: *GameState) !void {
    const today = gs.clock.day_index;
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    const sa = scratch.allocator();
    var notices: std.ArrayListUnmanaged(state_mod.LogEntry) = .empty;
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const c = gs.deploymentContract(root) orelse continue;
        if (!contract_control.arrivalDue(c, today) or c.conflict_id == .none) continue;
        for (gs.contracts.values()) |*held| {
            if (!gs.contractOwnedByPlayer(held) or !held.holdsPosition()) continue;
            if (held.conflict_id != c.conflict_id or held.side != c.side.other()) continue;
            const text = try arrivalNoticeText(sa, gs, id, c);
            try notices.append(sa, try gs.prepareLog(.contract, .{ .company = held.assigned_company, .contract = held.id }, "[opposition] {s}", .{text}));
        }
    }
    try gs.reserveLog(notices.items.len);
    for (gs.merc_companies.keys()) |id| {
        const root = rivals.mercCompanyForce(gs, id) orelse continue;
        const c = gs.deploymentContract(root) orelse continue;
        if (contract_control.arrivalDue(c, today)) contract_control.arrive(gs, c);
    }
    for (notices.items) |entry| gs.commitLog(entry);
}

/// The late-arrival notice's sentence (§A "Briefing honesty": who, for
/// whom and why): "<company> reaches <world> for <employer>: <cause>", the
/// company's `unit_name`, the contract's world and employer faction by
/// name, and its conflict's cause (`politics.causeText`). Into `alloc`.
/// `CorruptSave` for a company, conflict, world or faction no record or
/// table holds.
pub fn arrivalNoticeText(alloc: std.mem.Allocator, gs: *const GameState, id: types.MercCompanyId, c: *const contract_mod.Contract) ![]const u8 {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    const conflict = gs.conflicts.getPtr(c.conflict_id) orelse return error.CorruptSave;
    const world = planet.find(c.planet_key) orelse return error.CorruptSave;
    const employer = faction_mod.find(c.employer_key) orelse return error.CorruptSave;
    return std.fmt.allocPrint(alloc, "{s} reaches {s} for {s}: {s}", .{ company.unit_name, world.name, employer.name, try politics.causeText(alloc, gs, conflict) });
}

/// The leaving notice's sentence (§D "Release": a company dropping out of
/// the forces present is logged with its cause; decision U3): "<company>
/// leaves <world>: combat-ineffective", the company's `unit_name` as stored
/// and the contract's world by name, for a contract breached on station as
/// combat-ineffective (`contract_control.checkEffectiveness`). Into
/// `alloc`. `CorruptSave` for a company or world no record or table holds.
pub fn leavingNoticeText(alloc: std.mem.Allocator, gs: *const GameState, id: types.MercCompanyId, c: *const contract_mod.Contract) ![]const u8 {
    const company = gs.merc_companies.get(id) orelse return error.CorruptSave;
    const world = planet.find(c.planet_key) orelse return error.CorruptSave;
    return std.fmt.allocPrint(alloc, "{s} leaves {s}: combat-ineffective", .{ company.unit_name, world.name });
}

/// One NPC contract on station for a side of a conflict (§A "The opposing
/// force is built from records").
pub const PresentForce = struct {
    contract: types.ContractId,
    company: types.MercCompanyId,
    /// The day it came on station (`Contract.start_day`).
    since: u32,

    fn before(_: void, a: PresentForce, b: PresentForce) bool {
        if (a.since != b.since) return a.since < b.since;
        return @intFromEnum(a.company) < @intFromEnum(b.company);
    }
};

/// The NPC companies on station for `side` of conflict `conflict` on `day`
/// (§A "The opposing force is built from records", "Battle routing"; §A
/// "What this resolves"): every contract not the player's
/// (`GameState.contractOwnedByPlayer`) that `conflict` backs on `side`,
/// `.active` and on station since `day` or before. A contract in transit,
/// closed, on the other side or backed by another conflict is never
/// present, and neither is the player's. In arrival order (`start_day`),
/// ties by `MercCompanyId`; each entry names its contract and company.
/// Statuses are the campaign's as it stands, so `day` is today or the day
/// being resolved. Allocates the result from `alloc`, nothing else; draws
/// nothing. `CorruptSave` for an active NPC contract with no start day.
/// The battle routing (`battle.opforPool`), the resolution sum
/// (`presentFieldableBv`), the rival overlay (`rivals.instantiateRivals`)
/// and the briefing (`forcesKnown`) read it.
pub fn forcesPresent(gs: *const GameState, alloc: std.mem.Allocator, conflict: types.ConflictId, side: contract_mod.ConflictSide, day: u32) error{ OutOfMemory, CorruptSave }![]PresentForce {
    var out: std.ArrayListUnmanaged(PresentForce) = .empty;
    errdefer out.deinit(alloc);
    if (conflict == .none) return out.toOwnedSlice(alloc);
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id != conflict or c.side != side or c.status != .active) continue;
        const company = switch (gs.contractOutfit(c)) {
            .player => continue,
            .merc_company => |id| id,
        };
        const since = c.start_day orelse return error.CorruptSave;
        if (since > day) continue;
        try out.append(alloc, .{ .contract = c.id, .company = company, .since = since });
    }
    std.mem.sort(PresentForce, out.items, {}, PresentForce.before);
    return out.toOwnedSlice(alloc);
}

/// The fieldable BV of the companies on station for `side` of `conflict`
/// on `day` (`forcesPresent`, each by `rivals.mercCompanyFieldableBv`): the
/// commitment term of the resolution chance (decision E4, R11b-D10;
/// `conflict.aggressorWinChanceBp`), summed in i128 so no total overflows.
/// 0 when none is present. Allocates only from `alloc`; draws nothing.
pub fn presentFieldableBv(gs: *GameState, alloc: std.mem.Allocator, conflict: types.ConflictId, side: contract_mod.ConflictSide, day: u32) error{ OutOfMemory, CorruptSave }!i128 {
    const present = try forcesPresent(gs, alloc, conflict, side, day);
    defer alloc.free(present);
    var total: i128 = 0;
    for (present) |p| total += rivals.mercCompanyFieldableBv(gs, p.company);
    return total;
}

/// One NPC company known on a side of a conflict (§A "Briefing honesty",
/// §F "Timing"): on station, or en route with its expected arrival day.
pub const KnownForce = struct {
    contract: types.ContractId,
    company: types.MercCompanyId,
    /// Null when on station; else the day it is expected on the world.
    arrives: ?u32,
};

/// The NPC companies a briefing names on `side` of `conflict` on `day`
/// (§A "Briefing honesty", "Who knows what"; §F "Timing"): first those on
/// station (`forcesPresent`, in its order), then each NPC contract in
/// transit for that side whose hire is public, from the later of the
/// conflict's `discovery_day` and its depart day (`arrive_day −
/// transit_days`), by expected arrival, ties by `MercCompanyId`. Allocates
/// the result from `alloc`; draws nothing. `CorruptSave` for an unknown
/// conflict that a contract names, or an NPC contract in transit with no
/// arrival day.
pub fn forcesKnown(gs: *const GameState, alloc: std.mem.Allocator, conflict: types.ConflictId, side: contract_mod.ConflictSide, day: u32) error{ OutOfMemory, CorruptSave }![]KnownForce {
    var out: std.ArrayListUnmanaged(KnownForce) = .empty;
    errdefer out.deinit(alloc);
    if (conflict == .none) return out.toOwnedSlice(alloc);
    const present = try forcesPresent(gs, alloc, conflict, side, day);
    defer alloc.free(present);
    for (present) |p| try out.append(alloc, .{ .contract = p.contract, .company = p.company, .arrives = null });
    const on_station = out.items.len;
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id != conflict or c.side != side or c.status != .transit) continue;
        const company = switch (gs.contractOutfit(c)) {
            .player => continue,
            .merc_company => |id| id,
        };
        const backer = gs.conflicts.getPtr(conflict) orelse return error.CorruptSave;
        const arrives = c.arrive_day orelse return error.CorruptSave;
        if (day < @max(backer.discovery_day, arrives -| c.transit_days)) continue;
        try out.append(alloc, .{ .contract = c.id, .company = company, .arrives = arrives });
    }
    std.mem.sort(KnownForce, out.items[on_station..], {}, struct {
        fn before(_: void, a: KnownForce, b: KnownForce) bool {
            if (a.arrives.? != b.arrives.?) return a.arrives.? < b.arrives.?;
            return @intFromEnum(a.company) < @intFromEnum(b.company);
        }
    }.before);
    return out.toOwnedSlice(alloc);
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
/// (`posture.isCompanyHome` of its root company force), not out on its own
/// contract (`rivals.mercCompanyOnContract`), and of a faction neither in
/// the employer's `foes` (factions.zon) nor the defender's. No player
/// contract, rival or presence is read (§K). False for an id with no
/// company or no root force. Pure.
pub fn hireCandidate(gs: *GameState, id: types.MercCompanyId, employer: *const faction_mod.FactionRow, defender: []const u8) bool {
    const company = gs.merc_companies.get(id) orelse return false;
    if (company.dissolved_day != 0) return false;
    if (!rivals.mercCompanyReadyOn(company, gs.clock.day_index)) return false;
    if (rivals.mercCompanyBelowLine(gs, id)) return false;
    const root = rivals.mercCompanyForce(gs, id) orelse return false;
    if (!posture.isCompanyHome(gs, root)) return false;
    if (rivals.mercCompanyOnContract(gs, id)) return false;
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
/// input at all: no presence, HQ, board, rating, standing, cooling,
/// difficulty, contract or rival (§K "player presence and visibility are
/// never inputs to progression"). Each hire is failure-atomic.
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

const logistics = @import("../econ/logistics.zig");
const market = @import("../econ/market.zig");

/// Put merc company `id` on station today for `side` of conflict
/// `conflict_id`, as a hire that has arrived: a contract of the hire's
/// shape (`contract_control.hireMercCompany`: its root company force,
/// posted by no board, the side's faction its employer, the other side's
/// its enemy, the conflict's on-station and close days) on the conflict's
/// world, brought on station by `contract_control.arrive`. A standing
/// conflict's defender faces the catch-all `PER`. Returns its id. Tests
/// only.
pub fn onStationForTest(gs: *GameState, id: types.MercCompanyId, conflict_id: types.ConflictId, side: contract_mod.ConflictSide) !types.ContractId {
    std.debug.assert(@import("builtin").is_test);
    const k = gs.conflicts.getPtr(conflict_id).?;
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = conflict_mod.sideFaction(k, side).?,
        .enemy_key = conflict_mod.sideFaction(k, side.other()) orelse "PER",
        .planet_key = k.planet_key,
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .transit,
        .assigned_company = rivals.mercCompanyForce(gs, id).?,
        .arrive_day = gs.clock.day_index,
        .monthly_net = 75_000,
        .conflict_id = conflict_id,
        .side = side,
        .on_station_by = conflict_mod.onStationBy(k),
        .close_day = conflict_mod.onStationBy(k),
    });
    contract_control.arrive(gs, gs.contracts.getPtr(cid).?);
    return cid;
}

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

test "the hire passes over a merc company that is dissolved, not ready, under strength, deployed, returning, or of a foe's or the defender's faction, and takes the next in arrival order, but not one a rival on a running player contract names" {
    // Decision R11b-D3; docs/p5d-conflict-world-design.md §D, §K.
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87002 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const c = gs.conflicts.get(id).?;
    const employer = faction_mod.find(c.aggressor.?.faction_key).?;
    try std.testing.expect(employer.foes.len > 0);
    {
        // The rival overlay commits no company: a rival naming it on a
        // running player contract leaves it the first hire.
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const alpha = try g.createForce("Alpha", .company, .none);
        const cid: types.ContractId = @enumFromInt(g.next_contract_id);
        g.next_contract_id += 1;
        try g.contracts.put(g.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .active, .assigned_company = alpha });
        try g.rivals.put(g.allocator(), @enumFromInt(1), .{ .id = @enumFromInt(1), .contract = cid, .merc_company_id = first });
        try std.testing.expect(g.contractOwnedByPlayer(g.contracts.getPtr(cid).?));
        try std.testing.expect(hireCandidate(&g, first, employer, c.defender.faction_key));
        try runDaily(&g);
        var hires: [4]types.ContractId = undefined;
        try std.testing.expectEqual(@as(usize, 1), hiresForTest(&g, id, &hires));
        try std.testing.expectEqual(rivals.mercCompanyForce(&g, first).?, g.contracts.get(hires[0]).?.assigned_company);
    }
    const Case = enum { dissolved, not_ready, under_strength, deployed, returning, foe_faction, defender_faction };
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
            .deployed => {
                const cid: types.ContractId = @enumFromInt(g.next_contract_id);
                g.next_contract_id += 1;
                try g.contracts.put(g.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 3, .base_pay_month = 100_000 }, .status = .active, .assigned_company = root });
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
    try std.testing.expect(rivals.mercCompanyOnContract(&gs, first));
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
            try std.testing.expect(rivals.mercCompanyOnContract(&gs, first));
            end_day = c.end_day;
            // No contract-world board.
            try std.testing.expectEqual(listings.len, gs.market_listings.items.len);
            for (gs.market_listings.items, listings) |l, was| try std.testing.expectEqual(was.id, l.id);
        }
        if (end_day != null and today == end_day.?) {
            try std.testing.expectEqual(contract_mod.ContractStatus.completed, c.status);
            try std.testing.expect(!rivals.mercCompanyOnContract(&gs, first));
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

test "a merc company out on its own contract is no hire candidate, present only on station, and a fold in transit or on station walks out on its contract by the player's recall rule, quietly, leaving the forces present, its side hiring no one in its place" {
    // docs/p5d-conflict-world-design.md §D "Release", §A "What this
    // resolves"; decisions P6, R11b-D7, R11b-D8, R12-D4, R12-D5, R12-D6.
    const merc_lifecycle = @import("merc_lifecycle.zig");
    const campaign_backup = @import("campaign_backup.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87006 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const root = rivals.mercCompanyForce(&gs, first).?;
    try std.testing.expect(!rivals.mercCompanyBelowLine(&gs, first));
    try std.testing.expect(!rivals.mercCompanyOnContract(&gs, first));
    const cid = try contract_control.hireMercCompany(&gs, id, root);
    try std.testing.expect(rivals.mercCompanyOnContract(&gs, first));
    const employer = faction_mod.find(gs.conflicts.get(id).?.aggressor.?.faction_key).?;
    try std.testing.expect(!hireCandidate(&gs, first, employer, gs.conflicts.get(id).?.defender.faction_key));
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
        try std.testing.expect(rivals.mercCompanyOnContract(&g, first));
        {
            const present = try forcesPresent(&g, std.testing.allocator, id, .aggressor, g.clock.day_index);
            defer std.testing.allocator.free(present);
            try std.testing.expectEqual(@as(usize, @intFromBool(status == .active)), present.len);
        }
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
        try std.testing.expect(!rivals.mercCompanyOnContract(&g, first));
        {
            const present = try forcesPresent(&g, std.testing.allocator, id, .aggressor, g.clock.day_index);
            defer std.testing.allocator.free(present);
            try std.testing.expectEqual(@as(usize, 0), present.len);
        }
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

/// A player position on `side` of conflict `id` in `status`, held by a new
/// player company: the side's faction its employer, the conflict's days its
/// on-station and close days, on station since today when `.active`, due a
/// hundred days on when `.transit`. Returns its id. Tests only.
fn playerPositionForTest(gs: *GameState, id: types.ConflictId, side: contract_mod.ConflictSide, status: contract_mod.ContractStatus) !types.ContractId {
    const k = gs.conflicts.getPtr(id).?;
    const company = try gs.createForce("Player Co", .company, .none);
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    const today = gs.clock.day_index;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .recon_raid,
        .employer_key = conflict_mod.sideFaction(k, side).?,
        .enemy_key = conflict_mod.sideFaction(k, side.other()) orelse "PER",
        .planet_key = k.planet_key,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = status,
        .assigned_company = company,
        .start_day = if (status == .active) today else null,
        .arrive_day = if (status == .transit) today + 100 else null,
        .conflict_id = id,
        .side = side,
        .on_station_by = conflict_mod.onStationBy(k),
        .close_day = conflict_mod.onStationBy(k),
    });
    std.debug.assert(gs.contractOwnedByPlayer(gs.contracts.getPtr(cid).?));
    return cid;
}

test "forcesPresent: the NPC contracts on station for a side of a conflict, in arrival order then by company id, and nothing in transit, closed, on the other side, of another conflict or the player's" {
    // docs/p5d-conflict-world-design.md §A "The opposing force is built
    // from records", "Battle routing", "What this resolves".
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87008 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    gs.clock.advance();
    const today = gs.clock.day_index;
    const k = gs.conflicts.get(id).?;
    // A standing need on the same world backs other positions there.
    const other = for (gs.conflicts.values()) |*s| {
        if (s.family == .standing and std.mem.eql(u8, s.planet_key, k.planet_key)) break s.id;
    } else return error.TestUnexpectedResult;
    const keys = gs.merc_companies.keys();
    try std.testing.expect(keys.len >= 8);
    var placed: [8]types.ContractId = undefined;
    for (keys[0..7], placed[0..7]) |company, *cid| cid.* = try onStationForTest(&gs, company, id, .aggressor);
    placed[7] = try onStationForTest(&gs, keys[7], other, .defender);
    // keys[0] and keys[1] arrived today, tied; keys[2] the day before.
    gs.contracts.getPtr(placed[2]).?.start_day = today - 1;
    // keys[3] is in transit, keys[4] completed, keys[5] breached, keys[6]
    // on the defender's side.
    gs.contracts.getPtr(placed[3]).?.status = .transit;
    gs.contracts.getPtr(placed[4]).?.status = .completed;
    gs.contracts.getPtr(placed[5]).?.status = .breached;
    gs.contracts.getPtr(placed[6]).?.side = .defender;
    gs.contracts.getPtr(placed[6]).?.employer_key = k.defender.faction_key;
    // The player on station for the aggressor too.
    _ = try playerPositionForTest(&gs, id, .aggressor, .active);

    const a = std.testing.allocator;
    const aggressor = try forcesPresent(&gs, a, id, .aggressor, today);
    defer a.free(aggressor);
    try std.testing.expectEqual(@as(usize, 3), aggressor.len);
    try std.testing.expectEqual(keys[2], aggressor[0].company);
    try std.testing.expectEqual(placed[2], aggressor[0].contract);
    const low = if (@intFromEnum(keys[0]) < @intFromEnum(keys[1])) keys[0] else keys[1];
    const high = if (low == keys[0]) keys[1] else keys[0];
    try std.testing.expectEqual(low, aggressor[1].company);
    try std.testing.expectEqual(high, aggressor[2].company);
    try std.testing.expectEqual(today - 1, aggressor[0].since);
    // Read on the day before, only the company on station then.
    const yesterday = try forcesPresent(&gs, a, id, .aggressor, today - 1);
    defer a.free(yesterday);
    try std.testing.expectEqual(@as(usize, 1), yesterday.len);
    try std.testing.expectEqual(keys[2], yesterday[0].company);
    const defender = try forcesPresent(&gs, a, id, .defender, today);
    defer a.free(defender);
    try std.testing.expectEqual(@as(usize, 1), defender.len);
    try std.testing.expectEqual(keys[6], defender[0].company);
    const standing = try forcesPresent(&gs, a, other, .defender, today);
    defer a.free(standing);
    try std.testing.expectEqual(@as(usize, 1), standing.len);
    try std.testing.expectEqual(keys[7], standing[0].company);
    const none = try forcesPresent(&gs, a, .none, .defender, today);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    // An active NPC contract with no start day is corrupt.
    gs.contracts.getPtr(placed[0]).?.start_day = null;
    try std.testing.expectError(error.CorruptSave, forcesPresent(&gs, a, id, .aggressor, today));
    try std.testing.expectError(error.OutOfMemory, forcesPresent(&gs, std.testing.failing_allocator, id, .defender, today));
}

test "an NPC arrival on the other side of a player's position logs one notice per such position naming who, for whom and why, and none for the same side, another conflict, a closed position or an arrival before the acceptance" {
    // docs/p5d-conflict-world-design.md §A "Briefing honesty"; decisions
    // R11b-D9, K4.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87009 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const hire = try contract_control.hireMercCompany(&gs, id, rivals.mercCompanyForce(&gs, first).?);
    gs.contracts.getPtr(hire).?.arrive_day = gs.clock.day_index + 1;
    const k = gs.conflicts.get(id).?;
    const other = for (gs.conflicts.values()) |*s| {
        if (s.id != id) break s.id;
    } else return error.TestUnexpectedResult;
    const in_transit = try playerPositionForTest(&gs, id, .defender, .transit);
    const on_station = try playerPositionForTest(&gs, id, .defender, .active);
    _ = try playerPositionForTest(&gs, id, .aggressor, .transit);
    _ = try playerPositionForTest(&gs, other, .defender, .active);
    _ = try playerPositionForTest(&gs, id, .defender, .completed);
    const log = gs.event_log.items.len;
    const news_count = gs.news_items.count();
    const ledger = gs.ledger.transactions.items.len;
    gs.clock.advance();
    try runDaily(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(hire).?.status);
    try std.testing.expectEqual(log + 2, gs.event_log.items.len);
    const company = gs.merc_companies.get(first).?;
    const world = planet.find(k.planet_key).?.name;
    const employer = faction_mod.find(k.aggressor.?.faction_key).?.name;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const cause = try politics.causeText(scratch.allocator(), &gs, &k);
    for (gs.event_log.items[log..], [_]types.ContractId{ in_transit, on_station }) |entry, held| {
        try std.testing.expectEqual(state_mod.LogCategory.contract, entry.category);
        try std.testing.expectEqual(held, entry.contract);
        try std.testing.expectEqual(gs.contracts.get(held).?.assigned_company, entry.company);
        const want = try std.fmt.allocPrint(scratch.allocator(), "[opposition] {s} reaches {s} for {s}: {s}", .{ company.unit_name, world, employer, cause });
        try std.testing.expect(std.mem.endsWith(u8, entry.text, want));
    }
    try std.testing.expectEqual(news_count, gs.news_items.count());
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    // A position taken after the arrival hears nothing of it.
    _ = try playerPositionForTest(&gs, id, .defender, .transit);
    const after = gs.event_log.items.len;
    gs.clock.advance();
    try runDaily(&gs);
    try std.testing.expectEqual(after, gs.event_log.items.len);
}

test "an arrival with no opposing player position is quiet" {
    // Decision R11b-D9: only a position on the other side hears of it.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87010 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const first = firstCandidateForTest(&gs, id).?;
    const hire = try contract_control.hireMercCompany(&gs, id, rivals.mercCompanyForce(&gs, first).?);
    gs.contracts.getPtr(hire).?.arrive_day = gs.clock.day_index + 1;
    const log = gs.event_log.items.len;
    gs.clock.advance();
    try runDaily(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(hire).?.status);
    try std.testing.expectEqual(log, gs.event_log.items.len);
}

test "advance_day over an NPC arrival and its notice to an opposing player position leaves the campaign unchanged at every allocation failure, and the retry is the unfailed day" {
    // Rules 11, 17, 69: the arrival and its log line are one compound step
    // whose notice is prepared before the first arrival commits.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    const setup = struct {
        fn of(g: *GameState) !types.ContractId {
            const id = try conflictForTest(g);
            const first = firstCandidateForTest(g, id).?;
            const hire = try contract_control.hireMercCompany(g, id, rivals.mercCompanyForce(g, first).?);
            g.contracts.getPtr(hire).?.arrive_day = g.clock.day_index + 1;
            _ = try playerPositionForTest(g, id, .defender, .transit);
            try @import("tick.zig").clearHolds(g);
            return hire;
        }
    };
    var reference = GameState.init(outer.allocator(), .{ .seed = 87011 });
    const hire = try setup.of(&reference);
    const log = reference.event_log.items.len;
    _ = try commands.execute(&reference, .advance_day);
    try std.testing.expectEqual(contract_mod.ContractStatus.active, reference.contracts.get(hire).?.status);
    var notices: usize = 0;
    for (reference.event_log.items[log..]) |entry| notices += @intFromBool(std.mem.indexOf(u8, entry.text, "[opposition]") != null);
    try std.testing.expectEqual(@as(usize, 1), notices);
    const expected = digest.stateHash(&reference);

    var gs = GameState.init(outer.allocator(), .{ .seed = 87011 });
    _ = try setup.of(&gs);
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

/// Conflict `id`'s first candidate (`firstCandidateForTest`) hired
/// (`contract_control.hireMercCompany`, which commits its whole fieldable
/// line) and brought on station today (`contract_control.arrive`). Tests
/// only.
fn onStationHireForTest(gs: *GameState, id: types.ConflictId) !struct { company: types.MercCompanyId, contract: types.ContractId } {
    const company = firstCandidateForTest(gs, id).?;
    const cid = try contract_control.hireMercCompany(gs, id, rivals.mercCompanyForce(gs, company).?);
    contract_control.arrive(gs, gs.contracts.getPtr(cid).?);
    std.debug.assert(gs.contracts.get(cid).?.committed_bv > 0);
    return .{ .company = company, .contract = cid };
}

/// Every unit of merc company `id` without its crew, so it fields nothing
/// (`readiness.unitOperational`); each unit's pilot is kept in `seats`, in
/// campaign unit order, when given. Tests only.
fn unseatForTest(gs: *GameState, id: types.MercCompanyId, seats: ?*std.ArrayListUnmanaged(types.PersonId)) !void {
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, id)) {
        if (seats) |kept| try kept.append(std.testing.allocator, u.pilot);
        u.pilot = .none;
    };
}

/// Everything of the player's an NPC contract's clock must leave alone:
/// the log, ledger, news, treasury, reputation, cooling, standing and
/// people. Tests only.
const PlayerQuietForTest = struct {
    log: usize,
    ledger: usize,
    news: usize,
    funds: types.CBills,
    reputation: i32,
    cooling: usize,
    standing: u64,
    people: u64,

    fn of(gs: *GameState) PlayerQuietForTest {
        var standing = std.hash.Wyhash.init(0);
        @import("digest.zig").update(&standing, gs.faction_standing);
        return .{
            .log = gs.event_log.items.len,
            .ledger = gs.ledger.transactions.items.len,
            .news = gs.news_items.count(),
            .funds = gs.funds,
            .reputation = gs.reputation,
            .cooling = gs.faction_cooling.items.len,
            .standing = standing.final(),
            .people = playerPeopleHashForTest(gs),
        };
    }
};

test "an NPC contract on station below half its committed strength opens the player's grace window quietly, recovering clears it quietly, and past the window it is breached by the player's recall rule, leaving the forces present and unpaid" {
    // docs/p5d-conflict-world-design.md §L principle 3, §D "Release";
    // decision U2; ARCH §7 "Breach clause".
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87012 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const hire = try onStationHireForTest(&gs, id);
    const root = rivals.mercCompanyForce(&gs, hire.company).?;
    const quiet = PlayerQuietForTest.of(&gs);
    var seats: std.ArrayListUnmanaged(types.PersonId) = .empty;
    defer seats.deinit(std.testing.allocator);

    // Below the floor: the window opens today, with no line.
    try unseatForTest(&gs, hire.company, &seats);
    try contract_control.checkEffectiveness(&gs);
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index), gs.contracts.get(hire.contract).?.ineffective_since);
    try std.testing.expectEqual(quiet, PlayerQuietForTest.of(&gs));
    // Its crews back the next day: the window clears, with no line.
    var i: usize = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, hire.company)) {
        u.pilot = seats.items[i];
        i += 1;
    };
    gs.clock.advance();
    try contract_control.checkEffectiveness(&gs);
    try std.testing.expectEqual(@as(?u32, null), gs.contracts.get(hire.contract).?.ineffective_since);
    try std.testing.expectEqual(quiet, PlayerQuietForTest.of(&gs));

    // Below again: the window runs `grace_days` on station, then breaches.
    gs.clock.advance();
    try unseatForTest(&gs, hire.company, null);
    const opened = gs.clock.day_index;
    try contract_control.checkEffectiveness(&gs);
    while (gs.clock.day_index + 1 < opened + contract_control.grace_days) {
        gs.clock.advance();
        try contract_control.checkEffectiveness(&gs);
        try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(hire.contract).?.status);
        try std.testing.expectEqual(@as(?u32, opened), gs.contracts.get(hire.contract).?.ineffective_since);
    }
    gs.clock.advance();
    const today = gs.clock.day_index;
    const clawback = contract_control.breachClawback(&gs, gs.contracts.getPtr(hire.contract).?);
    try std.testing.expect(clawback > 0);
    const funds = try rivals.mercCompanyFunds(&gs, hire.company);
    const home_day = today + contract_control.returnDays(&gs, root, gs.contracts.get(hire.contract).?.planet_key).?;
    const hired = aggressorHires(&gs, id);
    try contract_control.checkEffectiveness(&gs);
    const breached = gs.contracts.get(hire.contract).?;
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, breached.status);
    try std.testing.expectEqual(@as(?u32, today), breached.breach_day);
    try std.testing.expectEqual(funds - clawback, try rivals.mercCompanyFunds(&gs, hire.company));
    try std.testing.expectEqual(@as(?u32, home_day), gs.force(root).?.return_eta_day);
    try std.testing.expect(!rivals.mercCompanyOnContract(&gs, hire.company));
    try std.testing.expectEqual(quiet, PlayerQuietForTest.of(&gs));
    {
        const present = try forcesPresent(&gs, std.testing.allocator, id, .aggressor, today);
        defer std.testing.allocator.free(present);
        try std.testing.expectEqual(@as(usize, 0), present.len);
        const known = try forcesKnown(&gs, std.testing.allocator, id, .aggressor, today);
        defer std.testing.allocator.free(known);
        try std.testing.expectEqual(@as(usize, 0), known.len);
    }
    // The side still counts the contract it backed, so it hires no one in
    // its place, and no payday credits it.
    try std.testing.expectEqual(hired, aggressorHires(&gs, id));
    const after = try rivals.mercCompanyFunds(&gs, hire.company);
    gs.clock.advance();
    while (!gs.clock.date.isPayday()) gs.clock.advance();
    try runDaily(&gs);
    try std.testing.expectEqual(hired, aggressorHires(&gs, id));
    try std.testing.expectEqual(after, try rivals.mercCompanyFunds(&gs, hire.company));
}

test "an NPC contract breached as combat-ineffective tells each player position on the other side of its conflict, once, naming the company as stored, its world and the cause, and no position on its side, in another conflict or closed" {
    // docs/p5d-conflict-world-design.md §D "Release"; decisions U3, K4,
    // R11b-D9. Rule 41 applies where the log is drawn, so a name carrying
    // control characters reaches the log as stored text.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87013 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const hire = try onStationHireForTest(&gs, id);
    gs.merc_companies.getPtr(hire.company).?.unit_name = "Iron\x1b[31m\nHand\x7f";
    const k = gs.conflicts.get(id).?;
    const other = for (gs.conflicts.values()) |*s| {
        if (s.id != id) break s.id;
    } else return error.TestUnexpectedResult;
    const in_transit = try playerPositionForTest(&gs, id, .defender, .transit);
    const on_station = try playerPositionForTest(&gs, id, .defender, .active);
    _ = try playerPositionForTest(&gs, id, .aggressor, .active);
    _ = try playerPositionForTest(&gs, other, .defender, .active);
    _ = try playerPositionForTest(&gs, id, .defender, .completed);
    try unseatForTest(&gs, hire.company, null);
    gs.contracts.getPtr(hire.contract).?.ineffective_since = gs.clock.day_index;
    for (0..contract_control.grace_days) |_| gs.clock.advance();
    const log = gs.event_log.items.len;
    const news_count = gs.news_items.count();
    const ledger = gs.ledger.transactions.items.len;
    try contract_control.checkEffectiveness(&gs);
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, gs.contracts.get(hire.contract).?.status);
    var notices: usize = 0;
    for (gs.event_log.items[log..]) |entry| notices += @intFromBool(std.mem.indexOf(u8, entry.text, "[opposition]") != null);
    try std.testing.expectEqual(@as(usize, 2), notices);
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const want = try std.fmt.allocPrint(scratch.allocator(), "[opposition] {s} leaves {s}: combat-ineffective", .{ "Iron\x1b[31m\nHand\x7f", planet.find(k.planet_key).?.name });
    const told = [_]types.ContractId{ in_transit, on_station };
    var seen: usize = 0;
    for (gs.event_log.items[log..]) |entry| {
        if (std.mem.indexOf(u8, entry.text, "[opposition]") == null) continue;
        const held = told[seen];
        seen += 1;
        try std.testing.expectEqual(state_mod.LogCategory.contract, entry.category);
        try std.testing.expectEqual(held, entry.contract);
        try std.testing.expectEqual(gs.contracts.get(held).?.assigned_company, entry.company);
        try std.testing.expect(std.mem.endsWith(u8, entry.text, want));
    }
    try std.testing.expectEqual(news_count, gs.news_items.count());
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
}

test "the clock judges only a merc company's contract on station: on two worlds only the mauled company's contract breaches, and a company off contract or a contract in transit is never judged" {
    // Rule 71: two NPC positions on two conflicts on two worlds, only one
    // company mauled; a mauled company with no contract and a mauled
    // company still in transit stand beside them.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87014 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const mauled = try onStationHireForTest(&gs, id);
    const world = gs.conflicts.get(id).?.planet_key;
    const far = for (gs.conflicts.values()) |*s| {
        if (!std.mem.eql(u8, s.planet_key, world) and conflict_mod.sideFaction(s, .defender) != null) break s.id;
    } else return error.TestUnexpectedResult;
    // A company in transit to the first world, the next it would hire.
    const travelling = firstCandidateForTest(&gs, id).?;
    const transit = try contract_control.hireMercCompany(&gs, id, rivals.mercCompanyForce(&gs, travelling).?);
    try std.testing.expectEqual(contract_mod.ContractStatus.transit, gs.contracts.get(transit).?.status);
    try std.testing.expect(gs.contracts.get(transit).?.committed_bv > 0);
    var spare: [2]types.MercCompanyId = undefined;
    var n: usize = 0;
    for (gs.merc_companies.keys()) |company| {
        if (n == spare.len) break;
        if (rivals.mercCompanyOnContract(&gs, company)) continue;
        spare[n] = company;
        n += 1;
    }
    if (n < spare.len) return error.TestUnexpectedResult;
    // The sound company on the far world, its committed line all it fields;
    // the idle company on no contract.
    const sound = try onStationForTest(&gs, spare[0], far, .defender);
    gs.contracts.getPtr(sound).?.committed_bv = contract_control.fieldableBv(&gs, rivals.mercCompanyForce(&gs, spare[0]).?);
    try std.testing.expect(gs.contracts.get(sound).?.committed_bv > 0);
    const idle = spare[1];
    for ([_]types.MercCompanyId{ mauled.company, travelling, idle }) |company| try unseatForTest(&gs, company, null);
    const idle_funds = try rivals.mercCompanyFunds(&gs, idle);
    const travelling_funds = try rivals.mercCompanyFunds(&gs, travelling);
    const sound_funds = try rivals.mercCompanyFunds(&gs, spare[0]);

    for (0..contract_control.grace_days + 1) |_| {
        try contract_control.checkEffectiveness(&gs);
        gs.clock.advance();
    }
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, gs.contracts.get(mauled.contract).?.status);
    for ([_]types.ContractId{ sound, transit }, [_]contract_mod.ContractStatus{ .active, .transit }) |cid, status| {
        const c = gs.contracts.get(cid).?;
        try std.testing.expectEqual(status, c.status);
        try std.testing.expectEqual(@as(?u32, null), c.ineffective_since);
        try std.testing.expectEqual(@as(?u32, null), c.breach_day);
    }
    try std.testing.expectEqual(sound_funds, try rivals.mercCompanyFunds(&gs, spare[0]));
    try std.testing.expectEqual(travelling_funds, try rivals.mercCompanyFunds(&gs, travelling));
    try std.testing.expect(!rivals.mercCompanyOnContract(&gs, idle));
    try std.testing.expectEqual(idle_funds, try rivals.mercCompanyFunds(&gs, idle));
}

test "with an NPC contract served the window the same day, the player's own employer notice stop and lines are those of a twin without it" {
    // The player's branch of the clock is unchanged (ARCH §7 "Breach
    // clause"); the notice stop reads only the player's contracts.
    const campaign_backup = @import("campaign_backup.zig");
    const checklist = @import("checklist.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87015 });
    defer gs.deinit();
    const id = try conflictForTest(&gs);
    const hire = try onStationHireForTest(&gs, id);
    // A player position with nothing in its line against what it committed.
    const held = try playerPositionForTest(&gs, id, .defender, .active);
    gs.contracts.getPtr(held).?.committed_bv = 1_000;
    try @import("tick.zig").clearHolds(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var twins: [2]GameState = .{ try campaign_backup.take(&gs), try campaign_backup.take(&gs) };
    defer for (&twins) |*g| campaign_backup.discard(g);
    try unseatForTest(&twins[0], hire.company, null);
    var stops: [2]?checklist.Stop = undefined;
    var lines: [2][]const state_mod.LogEntry = undefined;
    for (&twins, &stops, &lines) |*g, *stop, *added| {
        const watch = try checklist.watchDay(arena.allocator(), g);
        const log = g.event_log.items.len;
        try contract_control.checkEffectiveness(g);
        stop.* = checklist.advanceStop(g, &watch);
        added.* = g.event_log.items[log..];
    }
    try std.testing.expectEqual(@as(?u32, twins[0].clock.day_index), twins[0].contracts.get(hire.contract).?.ineffective_since);
    try std.testing.expectEqual(@as(?u32, null), twins[1].contracts.get(hire.contract).?.ineffective_since);
    try std.testing.expectEqual(stops[1], stops[0]);
    try std.testing.expectEqual(checklist.StopReason.employer_notice, stops[0].?.reason);
    try std.testing.expectEqual(held, stops[0].?.contract);
    try std.testing.expectEqual(@as(usize, 1), lines[0].len);
    try std.testing.expectEqual(lines[1].len, lines[0].len);
    for (lines[0], lines[1]) |a, b| {
        try std.testing.expectEqualStrings(b.text, a.text);
        try std.testing.expectEqual(held, a.contract);
    }
}

test "advance_day over an NPC contract's combat-ineffective breach and its notice to an opposing player position leaves the campaign unchanged at every allocation failure, and the retry is the unfailed day" {
    // Rules 11, 17, 69: the breach and its log line are one compound step
    // whose notice is prepared before the breach's first change.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    const setup = struct {
        fn of(g: *GameState) !types.ContractId {
            const id = try conflictForTest(g);
            const hire = try onStationHireForTest(g, id);
            try unseatForTest(g, hire.company, null);
            g.contracts.getPtr(hire.contract).?.ineffective_since = g.clock.day_index;
            for (0..contract_control.grace_days - 1) |_| g.clock.advance();
            _ = try playerPositionForTest(g, id, .defender, .transit);
            try @import("tick.zig").clearHolds(g);
            return hire.contract;
        }
    };
    var reference = GameState.init(outer.allocator(), .{ .seed = 87016 });
    const cid = try setup.of(&reference);
    const log = reference.event_log.items.len;
    _ = try commands.execute(&reference, .advance_day);
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, reference.contracts.get(cid).?.status);
    var notices: usize = 0;
    for (reference.event_log.items[log..]) |entry| notices += @intFromBool(std.mem.indexOf(u8, entry.text, "[opposition]") != null and std.mem.indexOf(u8, entry.text, "combat-ineffective") != null);
    try std.testing.expectEqual(@as(usize, 1), notices);
    const expected = digest.stateHash(&reference);

    var gs = GameState.init(outer.allocator(), .{ .seed = 87016 });
    _ = try setup.of(&gs);
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            try std.testing.expectEqual(expected, digest.stateHash(&gs));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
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
