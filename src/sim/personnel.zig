//! Personnel bookkeeping that spans people and forces (Stage 12B.4):
//! recruiting and posting people, and ranks, shares, awards and the
//! manning table. Adaptation of MekHQ `personnel/ranks`, the AtB
//! "commander/lance leader" designations and the AtB personnel
//! generation: ranks follow seats and experience unless pinned.

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const finance_mod = @import("../econ/finance.zig");
const person_mod = @import("../domain/person.zig");
const rank_mod = @import("../domain/rank.zig");
const award_mod = @import("../domain/award.zig");
const chassis_mod = @import("../domain/chassis.zig");
const GameState = @import("state.zig").GameState;
const founding = @import("founding.zig");
const hq_ops = @import("hq_ops.zig");
const company_gen = @import("../gen/company_gen.zig");
const person_gen = @import("../gen/person_gen.zig");
const rng_mod = @import("rng.zig");
const maintenance = @import("maintenance.zig");
const toe = @import("toe.zig");
const posture = @import("posture.zig");
const sites = @import("sites.zig");
const commands = @import("commands.zig");
const artillery_crew = @import("artillery_crew.zig");
const artillery = @import("artillery.zig");
const artillery_operations = @import("artillery_operations.zig");
const artillery_service = @import("artillery_service.zig");

/// Recruit a randomly generated person (AtB-style: experience on 2d6,
/// skills from the band, names from the tables). No signing bonus: that
/// belongs to hiring-hall candidates.
pub fn recruitGenerated(gs: *GameState, role: person_mod.Role, hq_id: types.HqId, stream: rng_mod.Stream) !types.PersonId {
    const spec = person_gen.generateWithBonus(&gs.rng, stream, role, recruitBonus(gs, hq_id));
    return hireFromSpec(gs, spec);
}

/// Put a generated person on the books (recruiting, or hiring a hall
/// candidate).
pub fn hireFromSpec(gs: *GameState, spec: person_gen.GeneratedPerson) !types.PersonId {
    return gs.commitPerson(try prepareHireFromSpec(gs, spec));
}

/// Allocate a generated personnel record without consuming an ID or RNG.
/// The caller reserves the people map before an allocation-free insertion.
pub fn prepareHireFromSpec(gs: *GameState, spec: person_gen.GeneratedPerson) !person_mod.Person {
    return prepareHireIn(gs.allocator(), gs.clock.day_index, spec);
}

/// `prepareHireFromSpec` with its storage in `alloc`, hired on `day`: NPC
/// policy stages a merc company's hires in its transaction's storage.
pub fn prepareHireIn(alloc: std.mem.Allocator, day: u32, spec: person_gen.GeneratedPerson) !person_mod.Person {
    const role = spec.role;
    var p: person_mod.Person = .{
        .id = @enumFromInt(0), // overwritten by commitPerson
        .first_name = try alloc.dupe(u8, spec.first),
        .last_name = try alloc.dupe(u8, spec.last),
        .role = role,
        .recruited_day = day,
    };
    if (spec.callsign) |c| p.callsign = try alloc.dupe(u8, c);
    p.setBirthdayFromAge(day, spec.age);

    // Set the generated experience band.
    const s = role.skillSlots();
    if (s.primary) |k| try p.skills.put(alloc, k, spec.primary_skill);
    if (s.secondary) |k| try p.skills.put(alloc, k, spec.secondary_skill);
    return p;
}

/// Personnel duty availability includes training as well as status, leave and
/// fitness. Source: artillery operations design, Crew and personnel policy.
pub fn availableForDuty(p: *const person_mod.Person, today: u32) bool {
    return p.isAvailable(today) and !p.isUnfit() and p.training == null;
}

/// Artillery occupants and mechanics cannot leave their carrier by posting or
/// transfer while it is away: attached to a company that is not home (return
/// travel and idle afield included), or on field freight or its return leg.
pub fn artilleryDepartureBlocked(gs: *GameState, id: types.PersonId) bool {
    for (gs.artillery_formations.values()) |f| {
        const away = switch (f.placement) {
            .company => |co| !posture.isCompanyHome(gs, co),
            .field_freight, .field_return => true,
            .hq_pool, .freight, .sold, .destroyed => false,
        };
        if (!away) continue;
        if (f.tech == id) return true;
        for (f.crew) |occupant| if (occupant == id) return true;
    }
    return false;
}

/// Why posting a person to an HQ is blocked (rule 21: one named predicate for
/// "may this person be posted here"; `postToHq` and any view eligibility call
/// it before acting).
pub const PostBlock = enum { unknown_person, unknown_hq, deployed };

pub fn canPostToHq(gs: *GameState, person_id: types.PersonId, hq_id: types.HqId) ?PostBlock {
    if (gs.person(person_id) == null) return .unknown_person;
    if (gs.hqs.getPtr(hq_id) == null) return .unknown_hq;
    if (artilleryDepartureBlocked(gs, person_id)) return .deployed;
    return null;
}

/// Post a person to an HQ's staff (off any force). Vacates any pilot/tech
/// seat they hold so no unit is left with a dangling assignment (rule 20).
pub fn postToHq(gs: *GameState, person_id: types.PersonId, hq_id: types.HqId) !void {
    if (canPostToHq(gs, person_id, hq_id)) |why| return switch (why) {
        .unknown_person => error.UnknownPerson,
        .unknown_hq => error.UnknownHq,
        .deployed => error.PersonDeployed,
    };
    if (artilleryDepartureBlocked(gs, person_id)) return error.PersonDeployed;
    const p = gs.person(person_id).?;
    if (p.posted_hq == hq_id) return error.AlreadyPosted;
    vacateSeats(gs, person_id);
    p.posted_hq = hq_id;
    p.assigned_force = .none;
    hq_ops.refreshHqStaffing(gs);
}

/// Recruit-quality bonus on the 2d6 experience roll at one HQ: its hiring
/// hall and a staffed HR office find better people.
pub fn recruitBonus(gs: *GameState, hq_id: types.HqId) i32 {
    const hq = gs.hqs.getPtr(hq_id) orelse return 0;
    var bonus: i32 = hq.effectiveFacilityLevel(.hiring_hall);
    if (hq_ops.hqStaff(gs, hq.id, .admin_hr).count >= tuning.person.recruit_hr_admins) bonus += 1;
    // A famous outfit draws a better class of walk-in.
    if ((@import("rating.zig").currentIndex(gs) catch 0) >= tuning.rating.recruit_bonus_index) bonus += 1; // best-effort: OOM skips recruit quality bonus
    return @min(bonus, 4);
}

/// Morale across the whole outfit: a contract's ending is felt
/// by everyone on the payroll, not only the company that fought it.
pub fn adjustMoraleAll(gs: *GameState, delta: i32) u32 {
    var touched: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or !p.isOnBooks()) continue;
        p.addMorale(delta);
        touched += 1;
    }
    return touched;
}

/// Payday: everyone's stake brought up to date. Returns how many
/// people gained shares.
pub fn refreshShares(gs: *GameState) u32 {
    var gained: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer()) continue;
        const due = p.sharesDue(gs.clock.day_index);
        if (due > p.shares) gained += 1;
        p.shares = due;
    }
    return gained;
}

pub const PreparedProfitShare = struct {
    holders: []const types.PersonId,
    paid: types.CBills,
    posting: ?GameState.PreparedTreasuryPosting,
    log_line: ?[]const u8,

    pub fn ledgerSlots(self: PreparedProfitShare) usize {
        return @intFromBool(self.posting != null);
    }

    pub fn logSlots(self: PreparedProfitShare) usize {
        return @intFromBool(self.log_line != null);
    }
};

/// Prepare the profit-share payout from the contract's profit (ARCH §11):
/// its ledger net, every row tagged with it from signing on, plus an
/// already-prepared completion bonus, floored at zero. A share above zero
/// with nothing to share prepares one log line saying what the contract
/// netted. The returned operation owns no state and commits without
/// allocation.
pub fn prepareProfitShare(alloc: std.mem.Allocator, gs: *GameState, contract_id: types.ContractId, company: types.ForceId, completion_bonus: types.CBills) !PreparedProfitShare {
    if (gs.share_profit_bp == 0) return .{ .holders = &.{}, .paid = 0, .posting = null, .log_line = null };
    var date_buf: [10]u8 = undefined;
    const net = finance_mod.contractNet(&gs.ledger, contract_id) + completion_bonus;
    const profit = @max(0, net);
    if (profit == 0) {
        try gs.reserveLog(1);
        const line = try std.fmt.allocPrint(gs.allocator(), "{s} [shares] no profit shares — the contract netted {s}", .{ gs.clock.date.text(&date_buf), try types.moneyText(gs.allocator(), net) });
        return .{ .holders = &.{}, .paid = 0, .posting = null, .log_line = line };
    }
    var total_shares: u32 = 0;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or !p.isOnBooks()) continue;
        total_shares += p.shares;
    }
    if (total_shares == 0) return .{ .holders = &.{}, .paid = 0, .posting = null, .log_line = null };
    const pool = types.applyBp(profit, gs.share_profit_bp);
    const per_share = @divTrunc(pool, @as(types.CBills, total_shares));
    if (per_share <= 0) return .{ .holders = &.{}, .paid = 0, .posting = null, .log_line = null };
    var paid: types.CBills = 0;
    var holders: u32 = 0;
    var holder_ids: std.ArrayListUnmanaged(types.PersonId) = .empty;
    var it2 = gs.people.iterator();
    while (it2.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or !p.isOnBooks() or p.shares == 0) continue;
        paid += per_share * p.shares;
        holders += 1;
        try holder_ids.append(alloc, p.id);
    }
    const posting = try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = -paid, .category = .payroll, .company = company, .contract = contract_id, .note = "profit shares" });
    try gs.reserveLog(1);
    const log_line = try std.fmt.allocPrint(gs.allocator(), "{s} [shares] {s} c-bills of {s} contract profit ({d}%) paid to {d} shareholders — {d} shares at {s} each (morale +{d})", .{
        gs.clock.date.text(&date_buf),
        try types.moneyText(gs.allocator(), paid),
        try types.moneyText(gs.allocator(), profit),
        types.bpPercent(gs.share_profit_bp),
        holders,
        total_shares,
        try types.moneyText(gs.allocator(), per_share),
        tuning.contract.share_morale_bonus,
    });
    return .{ .holders = try holder_ids.toOwnedSlice(alloc), .paid = paid, .posting = posting, .log_line = log_line };
}

/// Commit a prepared profit-share payout. Shareholder eligibility, ledger
/// capacity, and the campaign log line were fixed during preparation.
pub fn commitProfitShare(gs: *GameState, contract_id: types.ContractId, company: types.ForceId, prepared: PreparedProfitShare) void {
    for (prepared.holders) |id| gs.person(id).?.addMorale(tuning.contract.share_morale_bonus);
    if (prepared.posting) |posting| gs.commitTreasuryPosting(posting);
    if (prepared.log_line) |line| gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .contract,
        .company = company,
        .contract = contract_id,
        .text = line,
    });
}

/// Contract completed: `gs.share_profit_bp` of the contract's profit
/// (`prepareProfitShare`), split pro rata across every shareholder on the
/// books and paid as payroll. Returns the pool paid.
pub fn payShares(gs: *GameState, contract_id: types.ContractId, company: types.ForceId) !types.CBills {
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const prepared = try prepareProfitShare(scratch_arena.allocator(), gs, contract_id, company, 0);
    commitProfitShare(gs, contract_id, company, prepared);
    return prepared.paid;
}

/// Clear every pilot/tech slot that points at this person (rule 20: one owner
/// for seat-vacating; called by `depart`, `transferPerson` and `postToHq`).
/// A unit's seats hold only people of its own outfit (ARCHITECTURE.md §5
/// "Ownership"), so only units of the person's outfit are visited.
fn vacateSeats(gs: *GameState, person_id: types.PersonId) void {
    const outfit = (gs.person(person_id) orelse return).outfit;
    for (gs.artillery_formations.values()) |*f| {
        for (&f.crew) |*id| if (id.* == person_id) {
            id.* = .none;
        };
        if (f.tech == person_id) f.tech = .none;
    }
    var uit = gs.units.iterator();
    while (uit.next()) |ue| {
        if (!std.meta.eql(ue.value_ptr.outfit, outfit)) continue;
        if (ue.value_ptr.pilot == person_id) ue.value_ptr.pilot = .none;
        if (ue.value_ptr.tech == person_id) ue.value_ptr.tech = .none;
    }
}

/// Someone leaves the outfit: status set, every seat vacated, and
/// the departure payout posted to the outfit as payroll ("severance") —
/// `share_bp` of the full amount (a firing pays half, a notice or a
/// retirement all of it). Returns what was paid. A merc company's person
/// is paid nothing and nothing is posted: NPC payroll is not modelled
/// (docs/p5d-conflict-world-design.md P2, R12).
pub fn depart(gs: *GameState, person_id: types.PersonId, status: person_mod.Status, share_bp: types.Bp, note: []const u8) !types.CBills {
    const p = gs.person(person_id) orelse return 0;
    const posting: ?GameState.PreparedTreasuryPosting = if (p.ownedByPlayer()) try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = -severanceOwed(gs, person_id, share_bp), .category = .payroll, .company = gs.companyOf(p.assigned_force), .note = note }) else null;
    commitDeparture(gs, person_id, status);
    const prepared = posting orelse return 0;
    const owed = -prepared.txn.amount;
    if (owed > 0) gs.commitTreasuryPosting(prepared);
    return owed;
}

/// The part of a departure that cannot fail (`depart` without its payout):
/// status and departure day set, every seat vacated (`vacateSeats`), HQ
/// staffing refreshed. NPC policy releases a dissolved merc company's
/// people through it at commit.
pub fn commitDeparture(gs: *GameState, person_id: types.PersonId, status: person_mod.Status) void {
    const p = gs.person(person_id) orelse return;
    p.status = status;
    p.departed_day = gs.clock.day_index;
    vacateSeats(gs, person_id);
    hq_ops.refreshHqStaffing(gs);
}

/// How far from ready a company is for an offer: the points the
/// candidates table sorts by. Lower is readier.
pub fn readinessPenalty(crew: CrewStats, depot_hulls: u32, transit_days: u32) i32 {
    const t = tuning.person;
    return @as(i32, @intCast(depot_hulls)) * t.readiness_depot_weight +
        @as(i32, @intCast(crew.spent)) * t.readiness_spent_weight +
        @as(i32, @intCast(crew.wounded)) * t.readiness_wounded_weight +
        @as(i32, @intCast(crew.avg_fatigue / t.readiness_fatigue_divisor)) +
        @as(i32, @intCast(transit_days / t.readiness_transit_divisor)) -
        @as(i32, @intCast(crew.avg_morale / t.readiness_morale_divisor));
}

/// What letting someone go costs at a share of the full payout:
/// `depart` pays it and the desk quotes it from the same function.
pub fn severanceOwed(gs: *GameState, person_id: types.PersonId, share_bp: types.Bp) types.CBills {
    const p = gs.person(person_id) orelse return 0;
    return types.applyBp(p.severance(gs.clock.day_index), share_bp);
}

/// One line of a company's manning table (MekHQ: the personnel-count
/// panel plus the astech/medic pool "full complement" numbers).
pub const Need = struct { role: person_mod.Role, need: u32, why: []const u8 };

/// Roles MekHQ treats as a pool rather than as individuals on a market:
/// astechs and medics are unskilled labour, hired to complement on demand.
pub fn isPooledRole(role: person_mod.Role) bool {
    return role == .astech or role == .medic;
}

/// What a company needs in every role, from its outfit's hulls on hand and
/// in transit to it: `company_gen.staffNeeds` is the table, this counts the
/// hulls it is read for. A merc company's need is read the same way over
/// its own units (ARCHITECTURE.md §5 "Ownership").
pub fn manningNeeds(gs: *GameState, company: types.ForceId) [14]Need {
    const outfit = gs.forceOutfit(company);
    var meks: u32 = 0;
    var vehicles: u32 = 0;
    var platoons: u32 = 0;
    var mash: u32 = 0;
    var fighters: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or u.status == .destroyed) continue;
        var ours = gs.companyOf(u.force) == company;
        if (!ours) for (gs.unit_transfers.items) |t| if (t.unit == u.id and t.to_company == company) {
            ours = true;
        };
        if (!ours) continue;
        switch (u.kind) {
            .mek => meks += 1,
            .infantry => platoons += 1,
            .aerospace => fighters += 1,
            .dropship, .jumpship => {}, // crewed by ship crews at the berth, not the company
            .mash => {
                vehicles += 1;
                mash += 1;
            },
            else => vehicles += 1,
        }
    }
    var out: [14]Need = undefined;
    for (company_gen.staffNeeds(.{ .meks = meks, .vehicles = vehicles, .platoons = platoons, .fighters = fighters, .mash = mash, .artillery = artillery.attachedCount(gs, company) }), 0..) |n, i| {
        out[i] = .{ .role = n.role, .need = n.need, .why = n.why };
    }
    return out;
}

/// One row of the manning table: the need, who fills it, and the gap.
pub const ManningLine = struct { role: person_mod.Role, have: u32, need: u32, open: u32, why: []const u8 };

/// The manning table: every need against who is on the payroll.
/// The checklist warns from it, the raise wizard and the Forces pane
/// print it.
pub fn manningLines(gs: *GameState, company: types.ForceId) [14]ManningLine {
    var out: [14]ManningLine = undefined;
    for (manningNeeds(gs, company), 0..) |n, i| {
        const have = manningHave(gs, company, n.role);
        out[i] = .{ .role = n.role, .have = have, .need = n.need, .open = n.need -| have, .why = n.why };
    }
    return out;
}

/// A company's people in one pass: who is on the books under it, how
/// tired and how happy on average, and the counts the readiness board
/// prints. The battle's company modifiers, the rotation reset, the
/// Forces board and the readiness board all read this one census.
pub const CrewStats = struct {
    heads: u32 = 0,
    avg_fatigue: u8 = 0,
    avg_morale: u8 = 50,
    tired: u32 = 0,
    spent: u32 = 0,
    wounded: u32 = 0,
    permanent: u32 = 0,
    training: u32 = 0,
    banked_xp: u32 = 0,
};

pub fn companyCrewStats(gs: *GameState, company: types.ForceId) CrewStats {
    var st: CrewStats = .{};
    var fat: u64 = 0;
    var mor: u64 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or !p.isOnBooks() or !toe.personInCompany(gs, p, company)) continue;
        st.heads += 1;
        fat += p.fatigue;
        mor += p.morale;
        if (p.fatigueBand() != .fresh) st.tired += 1;
        if (p.isUnfit()) st.spent += 1;
        if (p.status == .wounded) st.wounded += 1;
        if (p.permanentPenalty() > 0) st.permanent += 1;
        if (p.training != null) st.training += 1;
        if (p.role.isCombat()) st.banked_xp += p.xp;
    }
    if (st.heads > 0) {
        st.avg_fatigue = @intCast(fat / st.heads);
        st.avg_morale = @intCast(mor / st.heads);
    }
    return st;
}

/// Weekly company demand includes ordinary hulls and attached artillery;
/// eligible local artillery mechanics provide their shared skill pacing.
/// Capacity counts each company tech once, with its shared astech team.
/// Source: ARCHITECTURE.md §9.9 and artillery operations design,
/// Condition, maintenance, repairs and shared hours. No mutation or RNG.
pub const TechHours = struct { needed: u32, have: u32 };

pub fn techHours(gs: *GameState, company: types.ForceId) TechHours {
    var needed: u32 = 0;
    var have: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or u.isParked() or u.kind == .infantry or gs.companyOf(u.force) != company) continue;
        needed += if (gs.person(u.tech)) |t| maintenance.techWeeklyHoursFor(gs, t, u) else maintenance.hullHours(gs, u);
    }
    for (gs.artillery_formations.values()) |*f| {
        if (f.placement != .company or f.placement.company != company) continue;
        needed += if (artillery_operations.serviceCapability(gs, f) != null) artillery_service.techHours(gs, f) else artillery_service.baseHours(f);
    }
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or !p.role.isTech() or !p.isAvailable(gs.clock.day_index) or gs.companyOf(p.assigned_force) != company) continue;
        have += maintenance.techWeeklyHoursAvailable(gs, p);
    }
    return .{ .needed = needed, .have = have };
}

/// People of `role` of the company's outfit on its books (active or
/// wounded): the wounded hold their row, so only the dead and departed are
/// replaced.
pub fn manningHave(gs: *GameState, company: types.ForceId, role: person_mod.Role) u32 {
    const outfit = gs.forceOutfit(company);
    var have: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!std.meta.eql(p.outfit, outfit) or p.role != role or !p.isOnBooks()) continue;
        if (gs.companyOf(p.assigned_force) == company) have += 1;
    }
    return have;
}

/// Per-unit kill tally for one engagement; scratch-owned by the caller.
/// Used by battle.zig to build HullCombatRecord without re-attributing kills
/// (rule 20: one owner for attribution). (P3c.2)
pub const UnitKills = struct { unit: types.UnitId, kills: u16 };

/// Kill credits: the enemy BV destroyed in an engagement becomes
/// whole kills (one per ~1000 BV, the average 3025 mek), each handed to
/// an engaged pilot at random weighted by their hull's BV and gunnery; the
/// BV itself is split by the same weights. Every engaged pilot logs a
/// battle. Returns kills credited.
///
/// `per_unit`: optional scratch list to receive per-unit kill tallies,
/// one entry per draw slot (same units as pilots/weights, parallel order).
/// Filled only if non-null; Person.kills/kill_bv/battles are unchanged.
pub fn creditKills(
    gs: *GameState,
    engaged: []const types.UnitId,
    destroyed_bv: i64,
    stream: rng_mod.Stream,
    per_unit: ?*std.ArrayListUnmanaged(UnitKills),
) !u32 {
    var weights: std.ArrayListUnmanaged(u32) = .empty;
    defer weights.deinit(gs.scratch());
    var pilots: std.ArrayListUnmanaged(types.PersonId) = .empty;
    defer pilots.deinit(gs.scratch());
    var unit_ids: std.ArrayListUnmanaged(types.UnitId) = .empty;
    defer unit_ids.deinit(gs.scratch());
    var total_w: u64 = 0;
    for (engaged) |uid| {
        const u = gs.unit(uid) orelse continue;
        const p = gs.person(u.pilot) orelse continue;
        if (!p.isOnBooks()) continue;
        p.battles += 1;
        const bv: u32 = if (chassis_mod.find(u.chassis_key)) |c| c.bv else 500;
        const gunnery: u32 = p.skill(p.role.primarySkill()) orelse 4;
        const w: u32 = @max(1, bv * (9 - @min(8, gunnery)) / 100);
        try weights.append(gs.scratch(), w);
        try pilots.append(gs.scratch(), p.id);
        try unit_ids.append(gs.scratch(), uid);
        total_w += w;
    }
    if (pilots.items.len == 0 or destroyed_bv <= 0) return 0;
    // BV shares.
    for (pilots.items, weights.items) |pid, w| {
        if (gs.person(pid)) |p| p.kill_bv += @intCast(@divTrunc(destroyed_bv * @as(i64, w), @as(i64, @intCast(total_w))));
    }
    // Whole kills, weighted draws.
    const kills: u32 = @import("battle.zig").estimatedKills(destroyed_bv);
    // Populate per_unit scratch list (one entry per draw slot, zero-initialized).
    if (per_unit) |pu| {
        for (unit_ids.items) |uid| try pu.append(gs.scratch(), .{ .unit = uid, .kills = 0 });
    }
    for (0..kills) |_| {
        var pick = gs.rng.random(stream).uintLessThan(u64, total_w);
        for (pilots.items, weights.items, 0..) |pid, w, idx| {
            if (pick < w) {
                if (gs.person(pid)) |p| p.kills += 1;
                if (per_unit) |pu| pu.items[idx].kills +|= 1;
                break;
            }
            pick -= w;
        }
    }
    return kills;
}

pub const PreparedAward = struct { key: []const u8, morale: u8, log_line: []const u8 };
pub const PreparedTourPerson = struct { id: types.PersonId, awards: []const PreparedAward };
pub const PreparedContractTour = struct {
    people: []const PreparedTourPerson,
    outstanding: bool,
    log_slots: usize,
};

fn projectedCounter(p: *const person_mod.Person, kind: award_mod.Counter, day: u32, outstanding: bool) u32 {
    return switch (kind) {
        .tours => p.tours + 1,
        .outstanding_tours => p.outstanding_tours + @intFromBool(outstanding),
        else => p.counter(kind, day),
    };
}

/// Prepare service-record and award changes for on-books personnel assigned to
/// one company. Award storage and every award log are ready before commit.
pub fn prepareContractTour(alloc: std.mem.Allocator, gs: *GameState, company: types.ForceId, outstanding: bool) !PreparedContractTour {
    var people: std.ArrayListUnmanaged(PreparedTourPerson) = .empty;
    var award_log_count: usize = 0;
    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or !p.isOnBooks() or !toe.personInCompany(gs, p, company)) continue;
        var awards: std.ArrayListUnmanaged(PreparedAward) = .empty;
        for (award_mod.table) |a| {
            if (p.hasAward(a.key) or projectedCounter(p, a.kind, gs.clock.day_index, outstanding) < a.threshold) continue;
            const ranked_name = try p.rankedName(gs.allocator());
            var date_buf: [10]u8 = undefined;
            const line = try std.fmt.allocPrint(gs.allocator(), "{s} [award] {s} receives the {s} ({s} {d})", .{
                gs.clock.date.text(&date_buf), ranked_name, a.name, @tagName(a.kind), projectedCounter(p, a.kind, gs.clock.day_index, outstanding),
            });
            try awards.append(alloc, .{ .key = a.key, .morale = a.morale, .log_line = line });
        }
        try p.awards.ensureUnusedCapacity(gs.allocator(), awards.items.len);
        award_log_count += awards.items.len;
        try people.append(alloc, .{ .id = p.id, .awards = try awards.toOwnedSlice(alloc) });
    }
    try gs.reserveLog(award_log_count);
    return .{ .people = try people.toOwnedSlice(alloc), .outstanding = outstanding, .log_slots = award_log_count };
}

/// Commit a prepared contract-tour close without allocation. Every referenced
/// person and award destination was validated during preparation.
pub fn commitContractTour(gs: *GameState, company: types.ForceId, prepared: PreparedContractTour) void {
    for (prepared.people) |person| {
        const p = gs.person(person.id).?;
        p.tours += 1;
        if (prepared.outstanding) p.outstanding_tours += 1;
        p.edge_spent = false;
        for (person.awards) |award| {
            p.awards.appendAssumeCapacity(award.key);
            p.last_award_day = gs.clock.day_index;
            p.morale = @intCast(@min(100, @as(u32, p.morale) + award.morale));
            gs.event_log.appendAssumeCapacity(.{
                .day = gs.clock.day_index,
                .category = .rotation,
                .company = company,
                .hq = p.posted_hq,
                .text = award.log_line,
            });
        }
    }
}

/// Hand out every award whose threshold a person has crossed. Returns how many
/// were pinned on. Awards are the player's: a merc company's person earns
/// none (ARCHITECTURE.md §5 "Ownership").
pub fn checkAwards(gs: *GameState, person_id: types.PersonId) !u32 {
    const p = gs.person(person_id) orelse return 0;
    if (!p.ownedByPlayer() or !p.isOnBooks()) return 0;
    var n: u32 = 0;
    for (award_mod.table) |a| {
        if (p.hasAward(a.key)) continue;
        if (p.counter(a.kind, gs.clock.day_index) < a.threshold) continue;
        try p.awards.append(gs.allocator(), a.key);
        p.last_award_day = gs.clock.day_index;
        p.morale = @intCast(@min(100, @as(u32, p.morale) + a.morale));
        n += 1;
        try gs.log(.rotation, .{ .company = gs.companyOf(p.assigned_force), .hq = p.posted_hq }, "[award] {s} receives the {s} ({s} {d})", .{ try p.rankedName(gs.allocator()), a.name, @tagName(a.kind), p.counter(a.kind, gs.clock.day_index) });
    }
    return n;
}

/// Payday sweep: service awards for everyone.
pub fn checkAllAwards(gs: *GameState) !u32 {
    var n: u32 = 0;
    var ids: std.ArrayListUnmanaged(types.PersonId) = .empty;
    defer ids.deinit(gs.scratch());
    var it = gs.people.iterator();
    while (it.next()) |e| if (e.value_ptr.ownedByPlayer()) try ids.append(gs.scratch(), e.value_ptr.id);
    for (ids.items) |id| n += try checkAwards(gs, id);
    return n;
}

/// Recompute every unpinned rank: the best fit combat crew in a company is
/// its commander (Captain), the best in each line or air lance its leader
/// (Lieutenant), everyone else ranks by experience. Company and lance
/// `commander` fields follow. Returns promotions made.
pub fn refreshRanks(gs: *GameState) !u32 {
    var changed: u32 = 0;
    // Start everyone unpinned at their experience rank.
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active or p.rank_pinned) continue;
        const r = rank_mod.Rank.forExperience(p.experience());
        if (p.rank != r) {
            if (@intFromEnum(r) > @intFromEnum(p.rank)) changed += 1;
            p.rank = r;
        }
    }
    // Seats: lance leaders, then company commanders (the best of the leaders).
    var fit = gs.forces.iterator();
    while (fit.next()) |fe| {
        const f = fe.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        var company_best: types.PersonId = .none;
        var company_best_skill: u8 = 99;
        for (f.children.items) |cid| {
            const lance = gs.force(cid) orelse continue;
            if (!lance.isCombatLance()) continue;
            var best: types.PersonId = .none;
            var best_skill: u8 = 99;
            for (lance.units.items) |uid| {
                const u = gs.unit(uid) orelse continue;
                const p = gs.person(u.pilot) orelse continue;
                if (p.status != .active) continue;
                const skill = p.skill(p.role.primarySkill()) orelse 7;
                if (skill < best_skill or (skill == best_skill and p.xp > (gs.person(best) orelse p).xp)) {
                    best = p.id;
                    best_skill = skill;
                }
            }
            lance.commander = best;
            if (gs.person(best)) |leader| {
                if (!leader.rank_pinned and @intFromEnum(leader.rank) < @intFromEnum(rank_mod.Rank.lieutenant)) {
                    leader.rank = .lieutenant;
                    changed += 1;
                }
                if (best_skill < company_best_skill) {
                    company_best = best;
                    company_best_skill = best_skill;
                }
            }
        }
        f.commander = company_best;
        if (gs.person(company_best)) |cmdr| if (!cmdr.rank_pinned and @intFromEnum(cmdr.rank) < @intFromEnum(rank_mod.Rank.captain)) {
            cmdr.rank = .captain;
            changed += 1;
        };
    }
    return changed;
}

// ---- C4b personnel command handlers moved from commands.zig ----

pub fn hire(gs: *GameState, first: []const u8, last: []const u8, role: person_mod.Role) !types.PersonId {
    return gs.hirePerson(first, last, role);
}

pub fn recruit(gs: *GameState, role: person_mod.Role) !types.PersonId {
    return recruitGenerated(gs, role, gs.homeHqFor(.none), .market);
}

pub fn fire(gs: *GameState, id: types.PersonId) !void {
    const p = gs.person(id) orelse return error.UnknownPerson;
    const owed = severanceOwed(gs, id, tuning.person.fire_severance_bp);
    const log = if (owed > 0) try gs.prepareLog(.rotation, .{ .company = gs.companyOf(p.assigned_force) }, "[personnel] {s} fired — {s} c-bills severance", .{ try p.fullName(gs.allocator()), try types.moneyText(gs.allocator(), owed) }) else null;
    _ = try depart(gs, id, .resigned, tuning.person.fire_severance_bp, "severance (fired)");
    if (log) |entry| gs.commitLog(entry);
}

pub fn setOfficeStaff(gs: *GameState, hq: types.HqId, role: person_mod.Role, delta: i8) !types.PersonId {
    if (gs.hqs.getPtr(hq) == null) return error.UnknownHq;
    if (delta > 0) {
        const id = try recruitGenerated(gs, role, hq, .market);
        try postToHq(gs, id, hq);
        return id;
    }
    var last: types.PersonId = .none;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (p.ownedByPlayer() and p.status == .active and p.role == role and p.posted_hq == hq) last = p.id;
    }
    if (last == .none) return error.NoOneInRole;
    try fire(gs, last);
    return .none;
}

pub fn transferPerson(gs: *GameState, person_id: types.PersonId, to_force: types.ForceId) !void {
    const p = gs.person(person_id) orelse return error.UnknownPerson;
    const dest = gs.force(to_force) orelse return error.UnknownForce;
    if (gs.companyOf(p.assigned_force) == gs.companyOf(dest.id) and p.assigned_force == dest.id) return error.SameForce;
    if (posture.isCompanyDeployed(gs, gs.companyOf(p.assigned_force)) or artilleryDepartureBlocked(gs, person_id)) return error.PersonDeployed;
    // Vacate any seat/tech slot they hold in the old company.
    vacateSeats(gs, person_id);
    const days = sites.travelDays(gs, gs.companyOf(p.assigned_force), gs.companyOf(dest.id));
    p.assigned_force = dest.id;
    p.posted_hq = .none;
    hq_ops.refreshHqStaffing(gs);
    if (days > 0) p.leave_until_day = gs.clock.day_index + days; // in transit
}

pub fn promote(gs: *GameState, person_id: types.PersonId, rank: rank_mod.Rank, pin: bool) !void {
    const p = gs.person(person_id) orelse return error.UnknownPerson;
    const was = p.rank;
    p.rank = rank;
    p.rank_pinned = pin;
    if (!pin) _ = try refreshRanks(gs);
    try gs.log(.rotation, .{ .company = gs.companyOf(p.assigned_force), .hq = p.posted_hq }, "[rank] {s}: {s} → {s}{s} · {s} c-bills/mo", .{ try p.fullName(gs.allocator()), was.name(), p.rank.name(), if (pin) " (pinned)" else "", try types.moneyText(gs.allocator(), p.monthlySalary()) });
}

// ---- C4b exec wrappers ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execHire(gs: *GameState, h: @FieldType(Command, "hire")) Error!Result {
    const id = hire(gs, h.first, h.last, h.role) catch |err| return @errorCast(err);
    return .{ .hired = id };
}

pub fn execRecruit(gs: *GameState, role: @FieldType(Command, "recruit")) Error!Result {
    const id = recruit(gs, role) catch |err| return @errorCast(err);
    return .{ .hired = id };
}

pub fn execFire(gs: *GameState, id: @FieldType(Command, "fire")) Error!Result {
    fire(gs, id) catch |err| return @errorCast(err);
    return .{};
}

pub fn execPromote(gs: *GameState, pr: @FieldType(Command, "promote")) Error!Result {
    promote(gs, pr.person, pr.rank, pr.pin) catch |err| return @errorCast(err);
    return .{};
}

pub fn execTransferPerson(gs: *GameState, t: @FieldType(Command, "transfer_person")) Error!Result {
    transferPerson(gs, t.person, t.to_force) catch |err| return @errorCast(err);
    return .{};
}

pub fn execPostPerson(gs: *GameState, pp: @FieldType(Command, "post_person")) Error!Result {
    postToHq(gs, pp.person, pp.hq) catch |err| return @errorCast(err);
    return .{};
}

pub fn execSetOfficeStaff(gs: *GameState, o: @FieldType(Command, "set_office_staff")) Error!Result {
    const hired = setOfficeStaff(gs, o.hq, o.role, o.delta) catch |err| return @errorCast(err);
    return .{ .hired = hired };
}

test "the recruiting bonus is the recruiting HQ's hiring hall, not the first HQ's" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7701 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const seat = gs.seat();
    const second = try founding.foundHq(&gs, "Second", .regional, "alkaid");
    for ([_]types.HqId{ seat, second }) |id| gs.hqs.getPtr(id).?.staff_assigned = 999;
    for (gs.hqs.getPtr(seat).?.facilities.items) |*f| {
        if (f.kind == .hiring_hall) f.level = 3;
    }
    for (gs.hqs.getPtr(second).?.facilities.items) |*f| {
        if (f.kind == .hiring_hall) f.level = 0;
    }
    try std.testing.expect(recruitBonus(&gs, seat) > recruitBonus(&gs, second));
}

test "recruitGenerated quality differs by HQ: hall + HR at seat, none at second (C10-F hiring hall, rule 71)" {
    // Asymmetric two-HQ: seat has max hiring hall + HR, second has none.
    // Over many draws, average skill at seat must be better.
    var total_seat: u32 = 0;
    var total_second: u32 = 0;
    const draws = 40;
    for (0..draws) |i| {
        const seed: u64 = @intCast(7800 + i);
        for ([_]bool{ true, false }, [_]*u32{ &total_seat, &total_second }) |use_seat, acc| {
            var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
            defer gs.deinit();
            _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
            const seat = gs.seat();
            const second = try founding.foundHq(&gs, "Second", .regional, "alkaid");
            gs.hqs.getPtr(seat).?.staff_assigned = 999;
            gs.hqs.getPtr(second).?.staff_assigned = 999;
            // Seat: hall lv3 + many HR; second: no hall, no HR.
            for (gs.hqs.getPtr(seat).?.facilities.items) |*f| if (f.kind == .hiring_hall) {
                f.level = 3;
            };
            for (gs.hqs.getPtr(second).?.facilities.items) |*f| if (f.kind == .hiring_hall) {
                f.level = 0;
            };
            const hq_id: types.HqId = if (use_seat) seat else second;
            const pid = try recruitGenerated(&gs, .mekwarrior, hq_id, .market);
            const p = gs.person(pid).?;
            const gunnery = p.skill(.gunnery_mek) orelse 8;
            acc.* += gunnery;
        }
    }
    // Lower gunnery = better in BattleTech. Seat draws should be lower on average.
    try std.testing.expect(total_seat < total_second);
}

test "ranks follow seats: a lance leader is a lieutenant, the company commander a captain, the rest by experience" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1234 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    _ = try refreshRanks(&gs);
    const cmdr = gs.force(co).?.commander;
    try std.testing.expect(cmdr != .none);
    try std.testing.expectEqual(rank_mod.Rank.captain, gs.person(cmdr).?.rank);
    var lieutenants: u32 = 0;
    var officers: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        if (e.value_ptr.rank == .lieutenant) lieutenants += 1;
        if (e.value_ptr.rank.isOfficer()) officers += 1;
    }
    try std.testing.expect(lieutenants >= 3);
    try std.testing.expectEqual(lieutenants + 1, officers);
    // A pinned rank survives the refresh; pay follows rank.
    const tech = blk: {
        var it = gs.people.iterator();
        while (it.next()) |e| if (e.value_ptr.role == .tech_mek) break :blk e.value_ptr;
        unreachable;
    };
    const before = tech.monthlySalary();
    tech.rank = .major;
    tech.rank_pinned = true;
    _ = try refreshRanks(&gs);
    try std.testing.expectEqual(rank_mod.Rank.major, tech.rank);
    try std.testing.expect(tech.monthlySalary() > before);
}

test "kills are credited to engaged pilots and awards follow the counters" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1235 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var engaged: std.ArrayListUnmanaged(types.UnitId) = .empty;
    defer engaged.deinit(gs.allocator());
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) try engaged.append(gs.allocator(), e.value_ptr.id);
    const kills = try creditKills(&gs, engaged.items, 5_400, .battle, null);
    try std.testing.expectEqual(@as(u32, 5), kills);
    var total_kills: u32 = 0;
    var total_bv: u32 = 0;
    var battles: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        total_kills += e.value_ptr.kills;
        total_bv += e.value_ptr.kill_bv;
        if (e.value_ptr.battles == 1) battles += 1;
    }
    try std.testing.expectEqual(@as(u32, 5), total_kills);
    try std.testing.expect(total_bv > 5_000 and total_bv <= 5_400);
    try std.testing.expectEqual(@as(u32, @intCast(engaged.items.len)), battles);
    // Awards: whoever has a kill gets First Blood; five kills makes an Ace.
    var ace = gs.person(gs.unit(engaged.items[0]).?.pilot).?;
    ace.kills = 5;
    _ = try checkAwards(&gs, ace.id);
    try std.testing.expect(ace.hasAward("first_blood") and ace.hasAward("ace") and !ace.hasAward("double_ace"));
    const again = try checkAwards(&gs, ace.id);
    try std.testing.expectEqual(@as(u32, 0), again); // no duplicates
}

test "per_unit kill tally agrees with creditKills return and Person.kills totals (P3c.2)" {
    // P3c.2 kill-attribution agreement: sum of per_unit.kills equals the total
    // kills credited (the creditKills return value and Person.kills sum), and
    // Person.kills/kill_bv/battles semantics are unchanged by the out-param.
    // Rule 20 / design §4: two views of the same event must not diverge.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1236 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var engaged: std.ArrayListUnmanaged(types.UnitId) = .empty;
    defer engaged.deinit(gs.allocator());
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) try engaged.append(gs.allocator(), e.value_ptr.id);

    var per_unit: std.ArrayListUnmanaged(UnitKills) = .empty;
    defer per_unit.deinit(gs.scratch());
    const kills = try creditKills(&gs, engaged.items, 5_400, .battle, &per_unit);

    // Sum of per_unit kills must equal the credited total.
    var sum_pu: u32 = 0;
    for (per_unit.items) |pk| sum_pu += pk.kills;
    try std.testing.expectEqual(kills, sum_pu);

    // Person.kills totals must also equal the credited total (unchanged semantics).
    var sum_person: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| sum_person += e.value_ptr.kills;
    try std.testing.expectEqual(kills, sum_person);

    // per_unit must have at most one entry per engaged unit (one per on-books-pilot unit).
    try std.testing.expect(per_unit.items.len <= engaged.items.len);
    try std.testing.expect(per_unit.items.len > 0);
}

test "severance is a month per year served, capped; a firing pays half; under a year nothing" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 122 });
    defer gs.deinit();
    const t = tuning.person;
    const rookie = try gs.hirePerson("New", "Hand", .astech);
    gs.clock.day_index = 200;
    try std.testing.expectEqual(@as(types.CBills, 0), gs.person(rookie).?.severance(200));
    const vet = try gs.hirePerson("Old", "Hand", .mekwarrior);
    gs.person(vet).?.recruited_day = 0;
    gs.clock.day_index = 3 * 365;
    const pay = gs.person(vet).?.monthlySalary();
    try std.testing.expectEqual(pay * 3 * t.severance_months_per_year, gs.person(vet).?.severance(gs.clock.day_index));
    gs.clock.day_index = 40 * 365;
    try std.testing.expectEqual(pay * t.severance_cap_months, gs.person(vet).?.severance(gs.clock.day_index));
    gs.clock.day_index = 2 * 365;
    const funds = gs.funds;
    const paid = try depart(&gs, vet, .resigned, t.fire_severance_bp, "severance (fired)");
    try std.testing.expectEqual(pay, paid); // half of two months
    try std.testing.expectEqual(funds - pay, gs.funds);
    try std.testing.expectEqual(person_mod.Status.resigned, gs.person(vet).?.status);
}

test "a departure clears seats only on units of the leaver's own outfit" {
    // ARCHITECTURE.md §5 "Ownership": a unit's seats hold only its outfit's
    // people. Each unit's tech field names the other outfit's person, so a
    // walk across outfits would clear it.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7805 });
    defer gs.deinit();
    const foreign: types.Outfit = .{ .merc_company = @enumFromInt(1) };
    const player_unit = try gs.addUnit("SHD-2H");
    const foreign_unit = try gs.addUnit("SHD-2H");
    gs.unit(foreign_unit).?.outfit = foreign;
    const mine = try gs.hirePerson("Player", "Pilot", .mekwarrior);
    const theirs = try gs.hirePerson("Foreign", "Pilot", .mekwarrior);
    gs.person(theirs).?.outfit = foreign;
    gs.unit(player_unit).?.pilot = mine;
    gs.unit(player_unit).?.tech = theirs;
    gs.unit(foreign_unit).?.pilot = theirs;
    gs.unit(foreign_unit).?.tech = mine;

    _ = try depart(&gs, theirs, .resigned, 0, "test departure");
    try std.testing.expectEqual(types.PersonId.none, gs.unit(foreign_unit).?.pilot);
    try std.testing.expectEqual(theirs, gs.unit(player_unit).?.tech);

    _ = try depart(&gs, mine, .resigned, 0, "test departure");
    try std.testing.expectEqual(types.PersonId.none, gs.unit(player_unit).?.pilot);
    try std.testing.expectEqual(mine, gs.unit(foreign_unit).?.tech);
}

test "shares are paid pro rata from the contract's net at the configured share" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 123 });
    defer gs.deinit();
    const a = try gs.hirePerson("Two", "Shares", .mekwarrior);
    const b = try gs.hirePerson("One", "Share", .tech_mek);
    _ = try gs.hirePerson("No", "Stake", .admin_hr);
    gs.person(a).?.shares = 2;
    gs.person(b).?.shares = 1;
    const cid: types.ContractId = @enumFromInt(7);
    try gs.postTransaction(.{ .day = 0, .amount = 1_000_000, .category = .contract_payment, .contract = cid });
    try gs.postTransaction(.{ .day = 0, .amount = -100_000, .category = .breach_clawback, .contract = cid });
    gs.share_profit_bp = 3_000; // 30% of 900_000 = 270_000 → 90_000 a share
    const funds = gs.funds;
    const paid = try payShares(&gs, cid, .none);
    try std.testing.expectEqual(@as(types.CBills, 270_000), paid);
    try std.testing.expectEqual(funds - 270_000, gs.funds);
    // Nothing owed with the share at zero or no shareholders.
    gs.share_profit_bp = 0;
    try std.testing.expectEqual(@as(types.CBills, 0), try payShares(&gs, cid, .none));
}

test "prepared profit shares and tour awards leave no partial personnel effects on failure" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
    const company = try gs.createForce("Alpha", .company, .none);
    const person = try gs.hirePerson("Award", "Holder", .mekwarrior);
    gs.person(person).?.assigned_force = company;
    gs.person(person).?.shares = 1;
    const contract: types.ContractId = @enumFromInt(1);
    try gs.postTransaction(.{ .day = 0, .amount = 100_000, .category = .contract_payment, .contract = contract });
    const before = digest.stateHash(&gs);
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    try std.testing.expectError(error.OutOfMemory, prepareContractTour(scratch.allocator(), &gs, company, true));
    try std.testing.expectEqual(before, digest.stateHash(&gs));

    var complete = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer complete.deinit();
    const done_company = try complete.createForce("Alpha", .company, .none);
    const done_person = try complete.hirePerson("Award", "Holder", .mekwarrior);
    complete.person(done_person).?.assigned_force = done_company;
    complete.person(done_person).?.shares = 1;
    try complete.postTransaction(.{ .day = 0, .amount = 100_000, .category = .contract_payment, .contract = contract });
    var done_scratch = std.heap.ArenaAllocator.init(complete.scratch());
    defer done_scratch.deinit();
    const tour = try prepareContractTour(done_scratch.allocator(), &complete, done_company, true);
    const shares = try prepareProfitShare(done_scratch.allocator(), &complete, contract, done_company, 0);
    commitContractTour(&complete, done_company, tour);
    commitProfitShare(&complete, contract, done_company, shares);
    try std.testing.expect(complete.person(done_person).?.hasAward("commendation"));
    try std.testing.expect(complete.person(done_person).?.morale > 50);
    try std.testing.expect(complete.ledger.balance() < 100_000);
}

test "prepared profit shares leave morale, ledger, and log unchanged on every allocation failure" {
    const digest = @import("digest.zig");
    // A profit pays and logs; a loss only logs that nothing was shared.
    for ([_]types.CBills{ 100_000, -100_000 }) |net| {
        const pays = net > 0;
        var i: usize = 0;
        var failed = false;
        while (true) : (i += 1) {
            var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer outer.deinit();
            var gs = GameState.init(outer.allocator(), .{ .start_funds = 1_000_000 });
            const holder = try gs.hirePerson("Share", "Holder", .mekwarrior);
            gs.person(holder).?.shares = 1;
            const contract: types.ContractId = @enumFromInt(1);
            try gs.postTransaction(.{ .day = 0, .amount = net, .category = .contract_payment, .contract = contract });
            const before = digest.stateHash(&gs);
            gs.arena.state.used_list = null;
            gs.arena.state.free_list = null;
            var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = i });
            gs.arena.child_allocator = failing.allocator();
            var scratch = std.heap.ArenaAllocator.init(gs.scratch());
            defer scratch.deinit();
            if (prepareProfitShare(scratch.allocator(), &gs, contract, .none, 0)) |prepared| {
                commitProfitShare(&gs, contract, .none, prepared);
                try std.testing.expectEqual(pays, gs.person(holder).?.morale > 50);
                try std.testing.expectEqual(@as(usize, if (pays) 2 else 1), gs.ledger.transactions.items.len);
                try std.testing.expectEqual(@as(usize, 1), gs.event_log.items.len);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&gs));
                failed = true;
            }
        }
        try std.testing.expect(failed);
    }
}

test "a contract that netted a loss pays no shares and says so; a zero share is silent" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 124 });
    defer gs.deinit();
    const holder = try gs.hirePerson("Share", "Holder", .mekwarrior);
    gs.person(holder).?.shares = 2;
    const cid: types.ContractId = @enumFromInt(7);
    // Income 400,000 against 550,000 of the company's own costs.
    try gs.postTransaction(.{ .day = 0, .amount = 400_000, .category = .advance, .contract = cid });
    try gs.postTransaction(.{ .day = 0, .amount = -550_000, .category = .payroll, .contract = cid });
    gs.share_profit_bp = 3_000;
    const funds = gs.funds;
    const morale = gs.person(holder).?.morale;
    const rows = gs.ledger.transactions.items.len;
    try std.testing.expectEqual(@as(types.CBills, 0), try payShares(&gs, cid, .none));
    try std.testing.expectEqual(funds, gs.funds);
    try std.testing.expectEqual(rows, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(morale, gs.person(holder).?.morale);
    try std.testing.expectEqual(@as(usize, 1), gs.event_log.items.len);
    try std.testing.expectEqualStrings("3025-01-01 [shares] no profit shares — the contract netted -150,000", gs.event_log.items[0].text);

    // A bonus that lifts the net above zero pays on the remainder only.
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const lifted = try prepareProfitShare(scratch.allocator(), &gs, cid, .none, 250_000);
    try std.testing.expectEqual(types.applyBp(100_000, 3_000), lifted.paid);

    gs.share_profit_bp = 0;
    try std.testing.expectEqual(@as(types.CBills, 0), try payShares(&gs, cid, .none));
    try std.testing.expectEqual(@as(usize, 1), gs.event_log.items.len);
}

test "a raised company is an empty skeleton; hulls bought for it land in a lance or ship with the map transit; halls crew it" {
    const unit_mod = @import("../domain/unit.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 50_000_000;
    const co = (try commands.execute(&gs, .{ .raise_company = .{ .name = "Bravo", .hq = hq } })).created_force;
    // The slot is taken: a second one is refused.
    try std.testing.expectError(commands.Error.CapacityFull, commands.execute(&gs, .{ .raise_company = .{ .name = "Charlie", .hq = hq } }));
    var line: u32 = 0;
    var support: u32 = 0;
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (gs.companyOf(f.id) != co) continue;
        try std.testing.expectEqual(@as(usize, 0), f.units.items.len);
        if (f.echelon == .lance) line += 1;
        if (f.echelon == .support_lance) support += 1;
    }
    try std.testing.expectEqual(gs.hqs.getPtr(hq).?.capacity().lances_per_company, @as(u8, @intCast(line)));
    try std.testing.expectEqual(@as(u32, 4), support);
    try std.testing.expectEqual(hq, gs.force(co).?.supplying_hq);

    // A mek on the home board: bought straight into the first lance.
    var first_lance: types.ForceId = .none;
    for (gs.force(co).?.children.items) |cid| if (gs.force(cid).?.echelon == .lance and first_lance == .none) {
        first_lance = cid;
    };
    var mek_listing: ?usize = null;
    for (gs.market_listings.items, 0..) |l, i| if (l.kind == .unit and l.hq == hq and !l.staple and chassis_mod.find(l.item_key) != null and chassis_mod.find(l.item_key).?.kind == .mek) {
        mek_listing = i;
        break;
    };
    if (mek_listing == null) {
        try gs.market_listings.append(gs.allocator(), .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1_500_000, .hq = hq, .listed_day = 0, .expires_day = 400 });
        mek_listing = gs.market_listings.items.len - 1;
    }
    const r = try commands.execute(&gs, .{ .buy_hull_for = .{ .listing = mek_listing.?, .company = co, .lance = first_lance } });
    try std.testing.expectEqual(@as(u32, 0), r.eta_days);
    try std.testing.expectEqual(first_lance, gs.unit(r.unit).?.force);

    // The same hull on a distant HQ's board ships with the map transit.
    _ = try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "zebebelgenubi" } });
    const far = gs.hqs.keys()[gs.hqs.count() - 1];
    gs.hqs.getPtr(far).?.funds = 5_000_000;
    try gs.market_listings.append(gs.allocator(), .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1_500_000, .hq = far, .listed_day = 0, .expires_day = 400 });
    const r2 = try commands.execute(&gs, .{ .buy_hull_for = .{ .listing = gs.market_listings.items.len - 1, .company = co, .lance = first_lance } });
    try std.testing.expect(r2.eta_days > 0);
    try std.testing.expectEqual(unit_mod.UnitStatus.in_transit, gs.unit(r2.unit).?.status);
    try std.testing.expectEqual(@as(usize, 1), gs.unit_transfers.items.len);

    // Crews come from the halls: seed one of each role (and only those) and fill the seats.
    gs.candidates.clearRetainingCapacity();
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = hq, .spec = person_gen.generate(&gs.rng, .market, .mekwarrior), .asking_bonus = 0, .listed_day = 0, .expires_day = 400 });
    gs.next_candidate_id += 1;
    try gs.candidates.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_candidate_id), .hq = hq, .spec = person_gen.generate(&gs.rng, .market, .tech_mek), .asking_bonus = 0, .listed_day = 0, .expires_day = 400 });
    gs.next_candidate_id += 1;
    const c = try commands.execute(&gs, .{ .crew_company = co });
    try std.testing.expect(gs.unit(r.unit).?.pilot != .none);
    try std.testing.expect(gs.unit(r.unit).?.tech != .none);
    // Astechs and medics come to complement without a market;
    // the doctor, mechanics and office nobody offered stay open.
    for (manningNeeds(&gs, co)) |n| {
        const have = manningHave(&gs, co, n.role);
        // Two meks (one in transit) want two pilots and two techs; the hall
        // offered one of each, so those lines stay half open.
        if (isPooledRole(n.role)) try std.testing.expectEqual(n.need, have);
        if (n.role == .mekwarrior or n.role == .tech_mek) try std.testing.expectEqual(@as(u32, 1), have);
    }
    try std.testing.expect(c.hired_count > 2);
    try std.testing.expect(c.still_open > 0);
    for (gs.candidates.items) |cand| try std.testing.expect(cand.spec.role != .mekwarrior and cand.spec.role != .tech_mek);
}

test "posting a pilot clears their unit seat; an ineligible post changes nothing" {
    const crew_m = @import("crew.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const hq = gs.seat();

    // Assign a pilot to a unit, then post them to HQ: no dangling assignment.
    const uid = try gs.addUnit("LCT-1V");
    const pilot_id = try gs.hirePerson("Jo", "Doe", .mekwarrior);
    try crew_m.assignSlot(&gs, uid, .pilot, pilot_id);
    try std.testing.expectEqual(pilot_id, gs.unit(uid).?.pilot);
    try postToHq(&gs, pilot_id, hq);
    try std.testing.expectEqual(types.PersonId.none, gs.unit(uid).?.pilot);

    // An ineligible post (unknown person) returns an error and changes nothing
    // (rule 13: a refused command mutates nothing).
    const hq_funds_before = gs.hqs.getPtr(hq).?.funds;
    const people_before = gs.people.count();
    const bad_pid: types.PersonId = @enumFromInt(9999);
    try std.testing.expectError(error.UnknownPerson, postToHq(&gs, bad_pid, hq));
    try std.testing.expectEqual(hq_funds_before, gs.hqs.getPtr(hq).?.funds);
    try std.testing.expectEqual(people_before, gs.people.count());
}

test "posting someone to their current HQ returns AlreadyPosted; nothing changes" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const hq = gs.seat();
    const pid = try gs.hirePerson("Jo", "Doe", .mekwarrior);
    // First post: succeeds.
    try postToHq(&gs, pid, hq);
    try std.testing.expectEqual(hq, gs.person(pid).?.posted_hq);
    const staff_before = gs.hqs.getPtr(hq).?.staff_assigned;
    // Second post to the same HQ: AlreadyPosted, staffing unchanged.
    try std.testing.expectError(error.AlreadyPosted, postToHq(&gs, pid, hq));
    try std.testing.expectEqual(staff_before, gs.hqs.getPtr(hq).?.staff_assigned);
}

test "hirePerson and hireFromSpec seed identical skill keys that equal Role.skillSlots() (C11f write-path agreement)" {
    const inline_roles = std.meta.fields(person_mod.Role);
    var gs = GameState.init(std.testing.allocator, .{ .seed = 20001 });
    defer gs.deinit();

    inline for (inline_roles) |rf| {
        const role: person_mod.Role = @enumFromInt(rf.value);
        const slots = role.skillSlots();

        // hirePerson: skills seeded with fixed levels (4/5).
        const direct_id = try gs.hirePerson("Direct", "Test", role);

        // hireFromSpec: skills seeded from generated values.
        const spec = person_gen.generate(&gs.rng, rng_mod.Stream.market, role);
        const spec_id = try hireFromSpec(&gs, spec);

        // Look up both persons after all hires (avoid dangling pointers).
        const primary_key = slots.primary;
        const secondary_key = slots.secondary;

        if (primary_key) |k| {
            try std.testing.expect(gs.person(direct_id).?.skill(k) != null);
            try std.testing.expect(gs.person(spec_id).?.skill(k) != null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), gs.person(direct_id).?.skills.count());
            try std.testing.expectEqual(@as(usize, 0), gs.person(spec_id).?.skills.count());
        }
        if (secondary_key) |k| {
            try std.testing.expect(gs.person(direct_id).?.skill(k) != null);
            try std.testing.expect(gs.person(spec_id).?.skill(k) != null);
        }
        // No extra skills beyond the slots.
        const expected_count: usize = @as(usize, @intFromBool(primary_key != null)) + @as(usize, @intFromBool(secondary_key != null));
        try std.testing.expectEqual(expected_count, gs.person(direct_id).?.skills.count());
        try std.testing.expectEqual(expected_count, gs.person(spec_id).?.skills.count());
    }
}

test "setOfficeStaff with delta < 0 and no one in that role returns NoOneInRole" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 14 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    // No mekwarrior is ever posted to an HQ: release should return NoOneInRole.
    try std.testing.expectError(commands.Error.NoOneInRole, commands.execute(&gs, .{ .set_office_staff = .{ .hq = hq, .role = .mekwarrior, .delta = -1 } }));
}

test "readinessPenalty scores a company's readiness; lower is readier (C17a4)" {
    const ready: CrewStats = .{ .heads = 4, .spent = 0, .wounded = 0, .avg_fatigue = 0, .avg_morale = 60 };
    const tired: CrewStats = .{ .heads = 4, .spent = 2, .wounded = 1, .avg_fatigue = 40, .avg_morale = 20 };
    try std.testing.expect(readinessPenalty(ready, 0, 0) < readinessPenalty(tired, 2, 30));
    // Depot hulls and transit days add penalty.
    try std.testing.expect(readinessPenalty(ready, 1, 0) > readinessPenalty(ready, 0, 0));
    try std.testing.expect(readinessPenalty(ready, 0, 100) > readinessPenalty(ready, 0, 0));
}

test "severanceOwed wraps person.severance with a share; depart posts the same amount" {
    // Consumer agreement: depart calls severanceOwed and posts exactly what it returns.
    const t = tuning.person;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 11001 });
    defer gs.deinit();
    const vet = try gs.hirePerson("Old", "Hand", .mekwarrior);
    gs.person(vet).?.recruited_day = 0;
    gs.clock.day_index = 2 * types.days_per_year; // 2 years tenure
    // Full-share severanceOwed equals person.severance.
    const full = severanceOwed(&gs, vet, types.full_bp);
    try std.testing.expectEqual(gs.person(vet).?.severance(gs.clock.day_index), full);
    // Half share halves the payout.
    const half_bp: types.Bp = types.full_bp / 2;
    try std.testing.expectEqual(types.applyBp(full, half_bp), severanceOwed(&gs, vet, half_bp));
    // Consumer: depart posts exactly severanceOwed and deducts it from gs.funds.
    const expected = severanceOwed(&gs, vet, t.fire_severance_bp);
    const funds_before = gs.funds;
    const paid = try depart(&gs, vet, .resigned, t.fire_severance_bp, "severance");
    try std.testing.expectEqual(expected, paid);
    try std.testing.expectEqual(funds_before - paid, gs.funds);
}

test "artillery departure advice and commands agree at home afield and return transit" {
    const operations = @import("artillery_operations.zig");
    const queries = @import("queries.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try operations.fixtureForTest(&gs, true);
    const f = gs.artillery_formations.get(id).?;
    const far = try founding.foundHq(&gs, "Remote", .regional, "skye");
    const other = try gs.createForce("Other", .company, .none);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!artilleryDepartureBlocked(&gs, f.crew[0]));
    try std.testing.expect(canPostToHq(&gs, f.crew[0], far) == null);
    for ([_]bool{ false, true }) |returning| {
        gs.force(f.placement.company).?.location_planet = "galatea";
        gs.force(f.placement.company).?.return_eta_day = if (returning) 10 else null;
        for ([_]types.PersonId{ f.crew[0], f.tech }) |person| {
            const before = digest.stateHash(&gs);
            try std.testing.expect(artilleryDepartureBlocked(&gs, person));
            try std.testing.expectEqual(PostBlock.deployed, canPostToHq(&gs, person, far).?);
            try std.testing.expectError(error.PersonDeployed, commands.execute(&gs, .{ .post_person = .{ .person = person, .hq = far } }));
            try std.testing.expectError(error.PersonDeployed, commands.execute(&gs, .{ .transfer_person = .{ .person = person, .to_force = other } }));
            for (try queries.hqChoices(a, &gs, person)) |row| try std.testing.expect(!row.eligible);
            for (try queries.companyChoices(a, &gs, .person, @intFromEnum(person))) |row| {
                try std.testing.expectEqual(other, row.sel.company);
                try std.testing.expect(!row.eligible);
            }
            const actions = try queries.personActions(a, &gs, person);
            try std.testing.expect(!actions.can_post and !actions.can_transfer);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    gs.force(f.placement.company).?.location_planet = null;
    gs.force(f.placement.company).?.return_eta_day = null;
    _ = try commands.execute(&gs, .{ .post_person = .{ .person = f.crew[0], .hq = far } });
    try std.testing.expectEqual(types.PersonId.none, gs.artillery_formations.get(id).?.crew[0]);
    try std.testing.expectEqual(far, gs.person(f.crew[0]).?.posted_hq);
    _ = try commands.execute(&gs, .{ .transfer_person = .{ .person = f.tech, .to_force = other } });
    try std.testing.expectEqual(types.PersonId.none, gs.artillery_formations.get(id).?.tech);
}

test "company tech hours and manning include unstaffed staffed and mixed artillery demand" {
    const queries = @import("queries.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try artillery_operations.fixtureForTest(&gs, true);
    const f = gs.artillery_formations.getPtr(id).?;
    const company = f.placement.company;
    const tech = f.tech;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    _ = try commands.execute(&gs, .{ .unassign_artillery_tech = id });
    const unstaffed = techHours(&gs, company);
    try std.testing.expectEqual(artillery_service.baseHours(f), unstaffed.needed);
    const unstaffed_text = try std.fmt.allocPrint(alloc, "{d} of {d} tech-hours/week covered", .{ unstaffed.have, artillery_service.baseHours(f) });
    for (try queries.manning(alloc, &gs, company)) |row| if (row.role == .astech or row.role == .tech_mek) {
        try std.testing.expect(std.mem.indexOf(u8, row.cells[4], unstaffed_text) != null);
    };

    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mechanic, 2);
    _ = try commands.execute(&gs, .{ .assign_artillery_tech = .{ .formation = id, .person = tech } });
    const staffed = techHours(&gs, company);
    try std.testing.expectEqual(artillery_service.techHours(&gs, f), staffed.needed);
    try std.testing.expectEqual(maintenance.techWeeklyHoursAvailable(&gs, gs.person(tech).?), staffed.have);
    try std.testing.expectEqual(staffed.needed, maintenance.techWeeklyLoadHours(&gs, tech));
    try std.testing.expect(staffed.needed < unstaffed.needed);

    const vehicle = try gs.addUnit("SCP-1N");
    try toe.placeUnitInCompanyPool(&gs, vehicle, company);
    gs.unit(vehicle).?.tech = tech;
    const ordinary_hours = maintenance.techWeeklyHoursFor(&gs, gs.person(tech).?, gs.unit(vehicle).?);
    const before = digest.stateHash(&gs);
    const mixed = techHours(&gs, company);
    try std.testing.expectEqual(ordinary_hours + staffed.needed, mixed.needed);
    try std.testing.expectEqual(staffed.have, mixed.have);
    try std.testing.expectEqual(mixed.needed, maintenance.techWeeklyLoadHours(&gs, tech));
    const mixed_text = try std.fmt.allocPrint(alloc, "{d} of {d} tech-hours/week covered", .{ mixed.have, ordinary_hours + staffed.needed });
    for (try queries.manning(alloc, &gs, company)) |row| if (row.role == .astech or row.role == .tech_mek) {
        try std.testing.expect(std.mem.indexOf(u8, row.cells[4], mixed_text) != null);
    };
    try std.testing.expectEqual(before, digest.stateHash(&gs));

    _ = try commands.execute(&gs, .{ .unassign_artillery_tech = id });
    _ = try artillery.detach(&gs, id);
    try std.testing.expectEqual(ordinary_hours, techHours(&gs, company).needed);
}

test "artillery company tech demand uses local eligible mechanics and excludes other placements" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try artillery_operations.fixtureForTest(&gs, true);
    const f = gs.artillery_formations.getPtr(id).?;
    const company = f.placement.company;
    const tech = f.tech;
    const remote = try founding.foundHq(&gs, "Remote", .regional, "skye");
    const other = try gs.createForce("Other", .company, .none);
    gs.force(other).?.supplying_hq = remote;
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mechanic, 2);
    const base = artillery_service.baseHours(f);
    const paced = artillery_service.techHours(&gs, f);
    try std.testing.expect(paced < base);
    try std.testing.expectEqual(paced, techHours(&gs, company).needed);
    try std.testing.expectEqual(@as(u32, 0), techHours(&gs, other).needed);

    gs.person(tech).?.assigned_force = other;
    try std.testing.expect(artillery_operations.serviceCapability(&gs, f) == null);
    try std.testing.expectEqual(base, techHours(&gs, company).needed);
    try std.testing.expectEqual(@as(u32, 0), techHours(&gs, company).have);
    gs.person(tech).?.assigned_force = company;
    gs.person(tech).?.training = .{ .skill = .tech_mechanic, .done_day = 1 };
    try std.testing.expectEqual(base, techHours(&gs, company).needed);
    gs.person(tech).?.training = null;
    gs.person(tech).?.skills.clearRetainingCapacity();
    try std.testing.expectEqual(base, techHours(&gs, company).needed);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mechanic, 2);
    gs.force(company).?.location_planet = "galatea";
    try std.testing.expectEqual(paced, techHours(&gs, company).needed);
    gs.force(company).?.return_eta_day = 10;
    try std.testing.expectEqual(base, techHours(&gs, company).needed);
    gs.force(company).?.return_eta_day = null;
    gs.force(company).?.location_planet = null;

    f.placement = .{ .hq_pool = gs.seat() };
    try std.testing.expectEqual(@as(u32, 0), techHours(&gs, company).needed);
    f.placement = .{ .freight = .{ .from_hq = gs.seat(), .to_hq = remote, .dispatch_day = 0, .eta_day = 10, .paid_cost = 0 } };
    try std.testing.expectEqual(@as(u32, 0), techHours(&gs, company).needed);
    f.placement = .sold;
    try std.testing.expectEqual(@as(u32, 0), techHours(&gs, company).needed);
}
