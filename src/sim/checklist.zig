//! The end-turn checklist (Stage 9C.2, ARCH §9.9): everything the player
//! should know before time moves. A pure query over GameState — the CLI
//! refuses to advance until it's acknowledged; the TUI renders it as a
//! modal. Nothing slips past a turn boundary unannounced.
//! No direct MekHQ counterpart: MekHQ reports these in its daily log and nag
//! dialogs (docs/mekhq-map.md).

const std = @import("std");
const person_mod = @import("../domain/person.zig");
const types = @import("../domain/types.zig");
const unit_mod = @import("../domain/unit.zig");
const part_mod = @import("../domain/part.zig");
const hq_ops = @import("hq_ops.zig");
const table = @import("table.zig");
const medical = @import("medical.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const contract_mod = @import("../domain/contract.zig");
const hq_mod = @import("../domain/hq.zig");
const contract_control = @import("contract_control.zig");
const politics = @import("politics.zig");
const founding = @import("founding.zig");
const posture = @import("posture.zig");
const treasury = @import("treasury.zig");
const sites = @import("sites.zig");
const crew = @import("crew.zig");
const maintenance = @import("maintenance.zig");
const toe = @import("toe.zig");

pub const WarningKind = enum {
    decision_due,
    open_slots,
    understaffed_hq,
    /// Someone reaches retirement age within the quarter.
    retiring_soon,
    hungry,
    dry_ammo,
    overdrawn,
    depot_backlog,
    medbay_over_capacity,
    tech_overloaded,
    combat_ineffective,
    objectives_met,
    company_idle_afield,
    /// Wounded people nobody has admitted to a medbay (they don't heal).
    untreated_wounded,
    /// The outfit treasury is negative: the turn cannot advance until a
    /// loan or a sale covers it; past the credit limit, the outfit folds.
    insolvent,
    /// People at home who roll to leave on payday
    /// (`medical.turnoverRisk`): a year in and restless.
    restless_crew,
    /// A company's manning table has open seats beyond pilots and techs
    /// (astechs, doctors, medics, office) — quietly slowing repairs and
    /// healing.
    manning_short,
    /// Seated pilots in the spent fatigue band: +3 to gunnery and
    /// piloting until they rest; the auto-assigner benches them when it can.
    unfit_crew,
    /// A company fields meks whose structure its home HQ's bay is not
    /// rated to rebuild: heavy assemblies need bay 2, assault bay 3
    /// at a regional HQ.
    unrebuildable_hulls,
    /// An engagement resolved that nobody has read. With `battle_decision`,
    /// it holds the turn outright (`turnHold`), acknowledged or not.
    unread_after_action,
    /// An active contract rates 4½ skulls or worse for the company on it
    /// today: consider cautious ROE or recall.
    outmatched,
    /// A battle decision nobody has answered. Like the unread
    /// after-action, the turn waits on it rather than defaulting.
    battle_decision,
    /// An engagement has come due or is being fought: the turn waits on
    /// the commander's battle orders (`turnHold`).
    engagement_due,
    /// An engagement is inside the contact warning window: the odds, the
    /// strength and the ammunition while ROE and recall can still act.
    contact_imminent,
    /// Hulls whose pilot or tech is wounded or on leave: the seat waits
    /// for them and the hull sits out until they are back.
    crew_recovering,

    /// Costs the outfit something if it is left (ARCH §9.9): the screens
    /// mark it red. Advisory — the turn ends anyway; only `turnHold` and
    /// an insolvent outfit refuse an advance.
    pub fn urgent(self: WarningKind) bool {
        return switch (self) {
            .unread_after_action, .battle_decision, .engagement_due, .decision_due, .understaffed_hq, .overdrawn, .combat_ineffective, .dry_ammo, .hungry, .untreated_wounded, .insolvent => true,
            else => false,
        };
    }

    /// The end-turn prompt asks about it. A warning the commander has
    /// nothing to do about this turn stays on the Desk and does not
    /// stop the turn to say so again.
    pub fn prompts(self: WarningKind) bool {
        return switch (self) {
            .crew_recovering, .restless_crew => false,
            else => true,
        };
    }
};

/// Does any working weapon in the company draw on this munition family?
/// (`field_supply.munitionMounts` is the census; callers with several
/// families to ask about take the map once.)
fn companyFires(gs: *GameState, company: types.ForceId, family: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    const mounts = try @import("field_supply.zig").munitionMounts(arena.allocator(), gs, company, false);
    return mounts.contains(family);
}

pub const Warning = struct {
    kind: WarningKind,
    text: []const u8,
    /// The contract the warning is about, when it is about one (the
    /// contact warning opens that contract's battle orders).
    contract: types.ContractId = .none,
};

/// The contact warning for one contract: days to contact, the skulls and
/// odds under the ROE in force, fieldable strength against what was
/// committed, whole engagements of each munition family, and what the
/// commander can still do.
pub fn contactText(alloc: std.mem.Allocator, gs: *GameState, c: *const @import("../domain/contract.zig").Contract) ![]const u8 {
    const battle = @import("battle.zig");
    const offer_rating = @import("offer_rating.zig");
    const company = c.assigned_company;
    const days = battle.daysToContact(gs, c) orelse 0;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    const world = if (@import("../domain/planet.zig").find(c.planet_key)) |p| p.name else c.planet_key;
    try out.print(alloc, "{s}: contact on {s} in {d} day{s}", .{ if (gs.force(company)) |f| try table.plain(alloc, f.name) else "—", world, days, if (days == 1) "" else "s" });
    if (try offer_rating.rateOffer(alloc, gs, c, company)) |rt| {
        try out.print(alloc, " — {s}{s}, wins {d}% of fights, loses the field {d}%", .{
            if (rt.warrantsWarning()) "OUTMATCHED at " else "", try offer_rating.skullText(alloc, rt), rt.win_pct, rt.lose_field_pct,
        });
    }
    const cc = @import("contract_control.zig");
    const fieldable = cc.fieldableBv(gs, company);
    if (cc.effectivenessPct(fieldable, c.committed_bv)) |pct| {
        try out.print(alloc, " · fieldable {d} BV ({d}% of committed)", .{ fieldable, pct });
    } else try out.print(alloc, " · fieldable {d} BV", .{fieldable});
    const ammo = try @import("field_supply.zig").ammoFights(alloc, gs, company);
    for (ammo, 0..) |a, i| {
        try out.appendSlice(alloc, if (i == 0) " · ammo " else ", ");
        if (a.fights == 0) {
            try out.print(alloc, "{s} dry", .{part_mod.munitionLabel(a.key)});
        } else try out.print(alloc, "{s} {d} fight{s}", .{ part_mod.munitionLabel(a.key), a.fights, if (a.fights == 1) "" else "s" });
    }
    if (c.terms.command_rights.overridesRoe()) {
        try out.appendSlice(alloc, " · ROE held by the employer's command");
    } else {
        try out.print(alloc, " · ROE {s}", .{@tagName(battle.effectiveRoe(gs, c, company))});
    }
    try out.appendSlice(alloc, " · give battle orders");
    return out.toOwnedSlice(alloc);
}

/// The first contract whose contact window opened with today's tick; a
/// multi-day advance stops on that day and does not refuse the next. Only
/// the player's contracts have a contact window (`battle.daysToContact`).
pub fn contactOpenedToday(gs: *GameState) ?*const @import("../domain/contract.zig").Contract {
    const battle = @import("battle.zig");
    var it = gs.contracts.iterator();
    while (it.next()) |e| {
        if (battle.contactWindowOpensToday(gs, e.value_ptr)) return e.value_ptr;
    }
    return null;
}

/// Why time is not moving (ARCH §6). Three things stop a turn outside
/// money, and each disposes of something permanent with no safe default to
/// lapse to: an engagement nobody has read, a battle decision nobody has
/// answered, and an engagement that has come due and waits on the
/// commander's orders (`battle.dueEngagement`). One function decides, so
/// `advance` and the checklist cannot disagree about whether the turn is
/// held. Declaration order is the order they are dealt with.
pub const Hold = enum { unread_after_action, battle_decision, engagement_due };

pub fn turnHold(gs: *GameState) ?Hold {
    if (gs.battle_reports.unread() != null) return .unread_after_action;
    if (gs.event_queue.blocking() != null) return .battle_decision;
    if (@import("battle.zig").dueEngagement(gs) != null) return .engagement_due;
    return null;
}

/// Why an advance-until-stop hands the turn back to the commander (ARCH §6
/// "The stop model"). `advanceStop` is the one owner;
/// the command reports exactly the reason it returns. Declaration order is
/// the priority order when several hold on the same day.
pub const StopReason = enum {
    /// An unread after-action, an unanswered battle decision, or an
    /// engagement waiting on the commander's orders (`turnHold`).
    hold,
    /// A scheduled engagement entered the contact window (`contactOpenedToday`).
    contact,
    /// A decision arrived in the inbox, or one defaults tomorrow.
    decision_due,
    /// The employer served the combat-ineffective breach notice
    /// (`contract_control.breachNoticeServed`).
    employer_notice,
    /// A threat to a world one of the outfit's contracts garrisons or
    /// trains was discovered today (`threatDiscovered`;
    /// docs/p5d-conflict-world-design.md §E, decision Q6).
    threat_discovered,
    /// The 1st of the month: payroll and turnover rolls.
    payday,
    /// A running contract closed: completed, breached or failed.
    contract_end,
    /// A company in transit reached its contract world.
    on_world,
    /// A company came home, or a unit transfer or artillery formation
    /// landed; between contracts, also a fund courier or a part order.
    arrival,
    /// Between contracts: a structural bay job (hull or artillery depot
    /// repair) finished.
    bay_job,
    /// Between contracts: a construction project finished.
    project,
    /// Between contracts: a rare hull appeared on an HQ board.
    listing,
    /// Between contracts: new positions were posted on an HQ board
    /// (docs/p5d-conflict-world-design.md §A posting cadence).
    positions_posted,
    /// Between contracts: someone recovered, retired or resigned.
    personnel,
};

/// A stop and the contract it is about (an engagement hold, contact,
/// employer notice, contract end, arrival on world); `.none` otherwise.
pub const Stop = struct {
    reason: StopReason,
    contract: types.ContractId = .none,
};

const ContractState = struct { id: types.ContractId, status: contract_mod.ContractStatus };
const PersonState = struct { id: types.PersonId, status: person_mod.Status };
const BayJobKey = struct { hq: types.HqId, kind: state_mod.BayJobKind, unit: types.UnitId, artillery: types.ArtilleryFormationId };
const ProjectKey = struct { hq: types.HqId, project: hq_mod.Project };

/// What `advanceStop` must see of the outfit before a tick, because the
/// tick consumes it: arrivals leave their queues, finished work leaves its
/// list, and a transition only shows against the earlier state. Every
/// entity is keyed by identity, so a job queued or a person wounded on the
/// same day cannot mask one that finished or recovered. Built by
/// `watchDay` immediately before `tick.advanceDay`; the slices belong to
/// the allocator passed there.
pub const DayWatch = struct {
    /// Inbox events stamped from this ID on were queued by the tick.
    next_event_id: u32,
    /// Listings numbered from this ID on were listed by the tick.
    next_listing_id: u32,
    /// Offers numbered from this ID on were posted by the tick.
    next_contract_id: u32,
    /// A fund courier lands on the day the tick runs.
    courier_lands: bool,
    delivered_orders: usize,
    returning: []const types.ForceId,
    transfers: []const types.UnitId,
    freight: []const types.ArtilleryFormationId,
    running: []const ContractState,
    structural: []const BayJobKey,
    projects: []const ProjectKey,
    people: []const PersonState,
};

/// An artillery carrier on any freight leg; leaving one is a landing (ARCH §6
/// "The stop model"). A diversion keeps the carrier on the road.
fn artilleryInTransit(placement: @import("../domain/artillery_formation.zig").Placement) bool {
    return switch (placement) {
        .freight, .field_freight, .field_return => true,
        .hq_pool, .company, .sold, .destroyed => false,
    };
}

/// Record the identities `advanceStop` compares after the next tick. Reads
/// `gs` only; allocates from `alloc`.
pub fn watchDay(alloc: std.mem.Allocator, gs: *GameState) !DayWatch {
    const next_day = gs.clock.day_index + 1;
    var courier_lands = false;
    for (gs.fund_couriers.items) |fc| courier_lands = courier_lands or fc.landsBy(next_day);
    var returning: std.ArrayListUnmanaged(types.ForceId) = .empty;
    for (gs.forces.values()) |f| if (f.ownedByPlayer() and f.return_eta_day != null) try returning.append(alloc, f.id);
    var transfers: std.ArrayListUnmanaged(types.UnitId) = .empty;
    for (gs.unit_transfers.items) |t| try transfers.append(alloc, t.unit);
    var freight: std.ArrayListUnmanaged(types.ArtilleryFormationId) = .empty;
    for (gs.artillery_formations.values()) |f| if (artilleryInTransit(f.placement)) try freight.append(alloc, f.id);
    var running: std.ArrayListUnmanaged(ContractState) = .empty;
    for (gs.contracts.values()) |*c| if (c.isRunning() and gs.contractOwnedByPlayer(c)) try running.append(alloc, .{ .id = c.id, .status = c.status });
    var structural: std.ArrayListUnmanaged(BayJobKey) = .empty;
    for (gs.bay_jobs.items) |j| if (isStructural(j.kind) and playerBayJob(gs, j)) try structural.append(alloc, jobKey(j));
    var projects: std.ArrayListUnmanaged(ProjectKey) = .empty;
    for (gs.hqs.values()) |*h| if (h.ownedByPlayer()) for (h.projects.items) |p| try projects.append(alloc, .{ .hq = h.id, .project = p });
    var people: std.ArrayListUnmanaged(PersonState) = .empty;
    for (gs.people.values()) |p| if (p.ownedByPlayer()) try people.append(alloc, .{ .id = p.id, .status = p.status });
    return .{
        .next_event_id = gs.event_queue.next_id,
        .next_listing_id = gs.next_listing_id,
        .next_contract_id = gs.next_contract_id,
        .courier_lands = courier_lands,
        .delivered_orders = deliveredOrders(gs),
        .returning = returning.items,
        .transfers = transfers.items,
        .freight = freight.items,
        .running = running.items,
        .structural = structural.items,
        .projects = projects.items,
        .people = people.items,
    };
}

/// Contract `c` holds a standing need's position
/// (`Contract.holdsPosition`) and the threat to that need
/// (`politics.threatOf`) was discovered on `day` (§E "a P5a stop";
/// decision Q6). False for every other contract and day. Pure.
pub fn threatDiscovered(gs: *const GameState, c: *const contract_mod.Contract, day: u32) bool {
    if (!c.holdsPosition()) return false;
    const child = politics.threatOf(gs, c.conflict_id) orelse return false;
    return child.discovery_day == day;
}

/// The one stop owner: must the commander look before the next day runs?
///
/// With `watch` null nothing has advanced yet, and only a decision that
/// would default tomorrow stops: the stops of the day already reached were
/// reported by the advance that reached it, so a repeated advance moves on.
/// With the `watch` taken before the tick that reached today, every stop of
/// ARCH §6 "The stop model" applies in `StopReason` order. Inside a contract
/// (`insideContract`), routine deliveries, bay work, projects, listings and
/// people are notices on the log only. Pure; consumes no RNG.
pub fn advanceStop(gs: *GameState, watch: ?*const DayWatch) ?Stop {
    const day = gs.clock.day_index;
    const w = watch orelse return if (decisionDefaultsBy(gs, day + 1)) .{ .reason = .decision_due } else null;
    if (turnHold(gs)) |hold| return .{ .reason = .hold, .contract = if (hold == .engagement_due) @import("battle.zig").dueEngagement(gs).? else .none };
    if (contactOpenedToday(gs)) |c| return .{ .reason = .contact, .contract = c.id };
    if (decisionDefaultsBy(gs, day + 1)) return .{ .reason = .decision_due };
    for (gs.event_queue.pending.items) |*ev| if (ev.needsDecision() and @intFromEnum(ev.id) >= w.next_event_id) return .{ .reason = .decision_due };
    for (gs.contracts.values()) |*c| if (gs.contractOwnedByPlayer(c) and contract_control.breachNoticeServed(c, day)) return .{ .reason = .employer_notice, .contract = c.id };
    for (gs.contracts.values()) |*c| if (gs.contractOwnedByPlayer(c) and threatDiscovered(gs, c, day)) return .{ .reason = .threat_discovered, .contract = c.id };
    if (gs.clock.date.isPayday()) return .{ .reason = .payday };
    for (w.running) |was| if (gs.contracts.getPtr(was.id)) |c| if (c.isClosed()) return .{ .reason = .contract_end, .contract = c.id };
    for (w.running) |was| if (gs.contracts.getPtr(was.id)) |c| if (was.status == .transit and c.status == .active) return .{ .reason = .on_world, .contract = c.id };
    for (w.returning) |id| if (gs.force(id)) |f| if (f.return_eta_day == null) return .{ .reason = .arrival };
    for (w.transfers) |unit| if (!transferPending(gs, unit)) return .{ .reason = .arrival };
    for (w.freight) |id| if (gs.artillery_formations.get(id)) |f| if (!artilleryInTransit(f.placement)) return .{ .reason = .arrival };
    if (insideContract(gs)) return null;
    if (w.courier_lands or deliveredOrders(gs) > w.delivered_orders) return .{ .reason = .arrival };
    for (w.structural) |k| if (!structuralJobQueued(gs, k)) return .{ .reason = .bay_job };
    for (w.projects) |k| if (!projectQueued(gs, k)) return .{ .reason = .project };
    for (gs.market_listings.items) |*l| if (rareHullListed(gs, l, day, w.next_listing_id)) return .{ .reason = .listing };
    for (gs.contract_offers.items) |*o| if (@intFromEnum(o.id) >= w.next_contract_id) return .{ .reason = .positions_posted };
    for (w.people) |was| if (gs.person(was.id)) |p| if (personnelEvent(was.status, p.status)) return .{ .reason = .personnel };
    return null;
}

/// A player contract is in transit or active: the stops that apply only
/// between contracts are notices (ARCH §6 "The stop model"). Another
/// outfit's contract does not count (`GameState.contractOwnedByPlayer`).
pub fn insideContract(gs: *const GameState) bool {
    for (gs.contracts.values()) |*c| if (c.isRunning() and gs.contractOwnedByPlayer(c)) return true;
    return false;
}

/// An unanswered decision would take its default on or before `day`
/// (`contract_events.expireDue` applies it then).
pub fn decisionDefaultsBy(gs: *const GameState, day: u32) bool {
    for (gs.event_queue.pending.items) |*ev| if (ev.defaultsBy(day)) return true;
    return false;
}

/// Structural depot work: rebuilding a hull's structure or an artillery
/// formation's (`hq_ops.runDaily` finishes both).
fn isStructural(kind: state_mod.BayJobKind) bool {
    return kind == .depot_repair or kind == .artillery_depot_repair;
}

/// A bay job at a player HQ (one that names no live HQ counts too): a merc
/// company's base bay works for it alone and never stops or holds the
/// player's turn (docs/p5d-conflict-world-design.md R8).
fn playerBayJob(gs: *const GameState, j: state_mod.BayJob) bool {
    const h = gs.hqs.getPtr(j.hq) orelse return true;
    return h.ownedByPlayer();
}

fn jobKey(j: state_mod.BayJob) BayJobKey {
    return .{ .hq = j.hq, .kind = j.kind, .unit = j.unit, .artillery = j.artillery };
}

/// A failed repair roll keeps the job on the bench, so a job is finished
/// exactly when it has left the list.
fn structuralJobQueued(gs: *const GameState, key: BayJobKey) bool {
    for (gs.bay_jobs.items) |j| if (std.meta.eql(jobKey(j), key)) return true;
    return false;
}

fn projectQueued(gs: *GameState, key: ProjectKey) bool {
    const h = gs.hqs.getPtr(key.hq) orelse return false;
    for (h.projects.items) |p| if (std.meta.eql(p, key.project)) return true;
    return false;
}

fn transferPending(gs: *const GameState, unit: types.UnitId) bool {
    for (gs.unit_transfers.items) |t| if (t.unit == unit) return true;
    return false;
}

/// The player's delivered orders. Delivered orders stay on the books, so the
/// count only rises on a delivery. A merc company's delivery never stops the
/// player (docs/p5d-conflict-world-design.md R9-D4).
fn deliveredOrders(gs: *const GameState) usize {
    var n: usize = 0;
    for (gs.part_orders.items) |o| n += @intFromBool(o.status == .delivered and gs.siteOutfit(o.dest) == .player);
    return n;
}

/// A rare or very rare hull visible on a player HQ's board as of `day` that
/// was not there before the tick: listed by it, or released to the board
/// today. A merc company's board never stops the player
/// (`contract_market.listingOnNpcBoard`).
fn rareHullListed(gs: *const GameState, l: *const @import("../econ/market.zig").Listing, day: u32, first_new_id: u32) bool {
    if (l.kind != .unit or l.staple or l.black_market or l.company != .none or l.hq == .none) return false;
    if (@import("contract_market.zig").listingOnNpcBoard(gs, l.*)) return false;
    if (@intFromEnum(l.rarity) < @intFromEnum(types.Rarity.rare)) return false;
    if (l.available_after > day) return false;
    return @intFromEnum(l.id) >= first_new_id or l.available_after == day;
}

/// A recovery (wounded → active) or a departure (active → retired or resigned).
fn personnelEvent(was: person_mod.Status, now: person_mod.Status) bool {
    return (was == .wounded and now == .active) or
        (was == .active and (now == .retired or now == .resigned));
}

/// Nothing is coming: no contract running, no construction project at a
/// player HQ and no bay job at one (`playerBayJob`): the stop screen says
/// so in one sentence (ARCH §6 "The stop model").
pub fn nothingComing(gs: *const GameState) bool {
    if (insideContract(gs)) return false;
    for (gs.bay_jobs.items) |j| if (playerBayJob(gs, j)) return false;
    for (gs.hqs.values()) |*h| if (h.ownedByPlayer() and h.projects.items.len > 0) return false;
    return true;
}

test "depot backlog only counts hulls whose company is home" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 21 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const res = try commands.execute(&gs, .{ .new_company = "Alpha" });
    // Break a structure slot on one hull.
    const uid = for (gs.units.values()) |u| {
        if (u.ownedByPlayer()) break u.id;
    } else return error.TestUnexpectedResult;
    const u = gs.unit(uid).?;
    for (u.slots.items) |*s| if (s.class == .structure) {
        s.condition = .destroyed;
        break;
    };
    try std.testing.expect(u.needsDepot());
    // Empty the warehouse of components so the bay cannot start the job.
    if (gs.hqs.getPtr(gs.seat())) |h| h.stock.clearRetainingCapacity();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const home = try turnWarnings(&gs, arena.allocator());
    var found = false;
    for (home) |w| if (w.kind == .depot_backlog) {
        found = true;
    };
    try std.testing.expect(found);

    // Send the company away: the same damage is not a backlog.
    gs.forces.getPtr(res.created_force).?.location_planet = "galatea";
    const away = try turnWarnings(&gs, arena.allocator());
    for (away) |w| try std.testing.expect(w.kind != .depot_backlog);
}

/// Build the checklist. `alloc` owns the returned slice and texts.
pub fn turnWarnings(gs: *GameState, alloc: std.mem.Allocator) ![]Warning {
    var out: std.ArrayListUnmanaged(Warning) = .empty;
    const day = gs.clock.day_index;

    // An engagement nobody has read: the turn waits on it, so it
    // leads — there is nothing to decide until the commander has seen it.
    if (gs.battle_reports.unread()) |r| {
        try out.append(alloc, .{ .kind = .unread_after_action, .text = try std.fmt.allocPrint(alloc, "after-action from day {d} unread: {s} on {s} — {s}, field {s}", .{
            r.day, r.scenario, r.terrain, @tagName(r.outcome), if (r.held_field) "held" else "lost",
        }) });
    }

    // A battle decision nobody has answered: the turn waits on
    // it too, so it sits with the report it followed.
    if (gs.event_queue.blocking()) |ev| {
        const entry = @import("contract_events.zig").entryForKind(ev.kind);
        try out.append(alloc, .{ .kind = .battle_decision, .text = try std.fmt.allocPrint(alloc, "decision #{d} from day {d} unanswered: {s}", .{
            @intFromEnum(ev.id), ev.day, if (entry) |e| e.log else @tagName(ev.kind),
        }) });
    }

    // An engagement waiting on battle orders holds the turn as well.
    if (@import("battle.zig").dueEngagement(gs)) |id| {
        const c = gs.contracts.getPtr(id).?;
        const world = if (@import("../domain/planet.zig").find(c.planet_key)) |p| p.name else c.planet_key;
        try out.append(alloc, .{ .kind = .engagement_due, .contract = id, .text = try std.fmt.allocPrint(alloc, "{s}: the engagement on {s} {s} — give battle orders", .{
            if (gs.force(c.assigned_company)) |f| try table.plain(alloc, f.name) else "—",
            world,
            if (@import("battle_phases.zig").inProgress(gs) != null) "is being fought" else "has come due",
        }) });
    }

    // Money first: nothing else matters if the outfit cannot pay.
    if (gs.funds + treasury.inboundToOutfit(gs) < 0) {
        const folds = try treasury.isInsolvent(alloc, gs, .player);
        try out.append(alloc, .{ .kind = .insolvent, .text = try std.fmt.allocPrint(alloc, "outfit treasury overdrawn ({d}{s}) — take a loan (credit {d}), transfer funds back from an HQ or company, or sell assets (worth {d}){s}", .{
            gs.funds, if (treasury.inboundToOutfit(gs) > 0) try std.fmt.allocPrint(alloc, ", {d} on the road", .{treasury.inboundToOutfit(gs)}) else "", try treasury.creditRemaining(alloc, gs, .player), try treasury.liquidationValue(alloc, gs, .player), if (folds) "; nothing left covers it: the outfit folds" else "",
        }) });
    }

    // Contact inside the warning window replaces the outmatched warning for
    // that contract; outside it, an outmatched company is still warned.
    {
        const offer_rating = @import("offer_rating.zig");
        const battle = @import("battle.zig");
        var cit = gs.contracts.iterator();
        while (cit.next()) |ce| {
            const c = ce.value_ptr;
            if (c.status != .active or !gs.contractOwnedByPlayer(c)) continue;
            if (battle.inContactWindow(gs, c)) {
                // A due engagement is warned of as the hold above.
                if (!battle.ordersConfirmed(c) and !battle.engagementDue(gs, c)) try out.append(alloc, .{ .kind = .contact_imminent, .text = try contactText(alloc, gs, c), .contract = c.id });
                continue;
            }
            const rt = (try offer_rating.rateOffer(alloc, gs, c, c.assigned_company)) orelse continue;
            if (!rt.warrantsWarning()) continue;
            try out.append(alloc, .{ .kind = .outmatched, .text = try std.fmt.allocPrint(alloc, "{s} is outmatched on {s}: {s} — wins {d}% of fights, loses the field {d}%; consider cautious ROE (Forces o) or recall", .{
                if (gs.force(c.assigned_company)) |f| try table.plain(alloc, f.name) else "—",
                c.planet_key,
                try offer_rating.skullText(alloc, rt),
                rt.win_pct,
                rt.lose_field_pct,
            }) });
        }
    }

    // Wounded waiting for a bed.
    {
        var n: u32 = 0;
        var pit = gs.people.iterator();
        while (pit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.status == .wounded and !e.value_ptr.medbay_admitted) {
            n += 1;
        };
        if (n > 0 and !gs.auto_admit) try out.append(alloc, .{ .kind = .untreated_wounded, .text = try std.fmt.allocPrint(alloc, "{d} wounded await{s} medbay admission (they don't heal until admitted)", .{ n, if (n == 1) "s" else "" }) });
    }
    {
        const t = @import("../domain/tuning.zig").t.person;
        var restless: u32 = 0;
        var pit = gs.people.iterator();
        while (pit.next()) |e| {
            const p = e.value_ptr;
            if (p.ownedByPlayer() and p.status == .active and !posture.isCompanyDeployed(gs, gs.companyOf(p.assigned_force)) and medical.turnoverRisk(p, day) > 0) restless += 1;
        }
        if (restless > 0) try out.append(alloc, .{ .kind = .restless_crew, .text = try std.fmt.allocPrint(alloc, "{d} restless (morale < {d} or fatigue > {d}, a year in) — they roll to quit on payday: rotate home, grant leave, feed and rest them", .{ restless, t.restless_morale, t.exhausted_fatigue }) });
    }

    // Spent pilots still in a seat.
    {
        var n: u32 = 0;
        var uit = gs.units.iterator();
        while (uit.next()) |e| {
            const u = e.value_ptr;
            if (!u.ownedByPlayer() or u.isParked() or u.pilot == .none) continue;
            if (gs.person(u.pilot)) |p| if (p.status == .active and p.isUnfit()) {
                n += 1;
            };
        }
        if (n > 0) try out.append(alloc, .{ .kind = .unfit_crew, .text = try std.fmt.allocPrint(alloc, "{d} spent pilot{s} still seated (fatigue {d}+: +3 gunnery and piloting) — Forces A seats fresher crews, leave and rest bring them back", .{ n, if (n == 1) "" else "s", @import("../domain/tuning.zig").t.person.fatigue_spent }) });
    }

    // Decisions about to default.
    for (gs.event_queue.pending.items) |ev| {
        if (ev.needsDecision() and ev.deadline_day <= day + 2) {
            try out.append(alloc, .{ .kind = .decision_due, .text = try std.fmt.allocPrint(alloc, "decision '{s}' defaults on day {d} (today {d})", .{ @tagName(ev.kind), ev.deadline_day, day }) });
        }
    }

    // Open pilot/tech slots per company.
    var fit = gs.forces.iterator();
    while (fit.next()) |fentry| {
        const f = fentry.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        var no_pilot: u32 = 0;
        var no_tech: u32 = 0;
        var wait_pilot: u32 = 0;
        var wait_tech: u32 = 0;
        var back: ?u32 = null;
        var uit = gs.units.iterator();
        while (uit.next()) |uentry| {
            const u = uentry.value_ptr;
            if (!u.ownedByPlayer() or gs.companyOf(u.force) != f.id or u.isParked()) continue;
            const pilot = gs.person(u.pilot);
            switch (if (pilot) |p| p.seatState(day) else .away) {
                .fit => {},
                .recovering => {
                    wait_pilot += 1;
                    if (pilot.?.backDay(day)) |d| back = @max(back orelse 0, d);
                },
                .away => no_pilot += 1,
            }
            if (unit_mod.techRoleFor(u.kind) != null) {
                const tech = gs.person(u.tech);
                switch (if (tech) |t| t.seatState(day) else .away) {
                    .fit => {},
                    .recovering => {
                        wait_tech += 1;
                        if (tech.?.backDay(day)) |d| back = @max(back orelse 0, d);
                    },
                    .away => no_tech += 1,
                }
            }
        }
        if (no_pilot + no_tech > 0) {
            try out.append(alloc, .{ .kind = .open_slots, .text = try std.fmt.allocPrint(alloc, "{s}: {d} hull(s) without a pilot, {d} without a tech (no repairs/reloads)", .{ try table.plain(alloc, f.name), no_pilot, no_tech }) });
        }
        if (wait_pilot + wait_tech > 0) {
            const until = if (back) |d| try std.fmt.allocPrint(alloc, " — all back by day {d}", .{d}) else "";
            try out.append(alloc, .{ .kind = .crew_recovering, .text = try std.fmt.allocPrint(alloc, "{s}: {d} hull(s) sit out while the pilot heals or rests, {d} wait on the tech{s} (Forces A seats a spare)", .{ try table.plain(alloc, f.name), wait_pilot, wait_tech, until }) });
        }
        // The rest of the manning table: who is short and by how much.
        {
            var text: std.ArrayListUnmanaged(u8) = .empty;
            var short_total: u32 = 0;
            for (@import("personnel.zig").manningLines(gs, f.id)) |m| {
                const open = m.open;
                if (open == 0) continue;
                if (m.role.fillsHullSeat()) continue; // the seat warning above covers hulls
                if (text.items.len > 0) try text.appendSlice(alloc, ", ");
                try text.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d} {s}", .{ open, @tagName(m.role) }));
                short_total += open;
            }
            // A deployed company can't hire from the halls; people reach it by transfer.
            if (short_total > 0) try out.append(alloc, .{ .kind = .manning_short, .text = if (posture.isCompanyDeployed(gs, f.id))
                try std.fmt.allocPrint(alloc, "{s} manning short: {s} (deployed — hire at an HQ hall, then :xfer person <id> co:{d}; they travel to the company)", .{ try table.plain(alloc, f.name), text.items, @intFromEnum(f.id) })
            else
                try std.fmt.allocPrint(alloc, "{s} manning short: {s} (Forces r → MANNING; :crew co:{d} hires from the halls)", .{ try table.plain(alloc, f.name), text.items, @intFromEnum(f.id) }) });
        }
        if (f.supply_shortage_days > 0) {
            try out.append(alloc, .{ .kind = .hungry, .text = try std.fmt.allocPrint(alloc, "{s} has been hungry {d} day(s) — send provisions or funds", .{ try table.plain(alloc, f.name), f.supply_shortage_days }) });
        }
        if (posture.isCompanyDeployed(gs, f.id)) {
            // Only the families the company's working mounts actually fire.
            var dry: u32 = 0;
            var names: std.ArrayListUnmanaged(u8) = .empty;
            const fires = try @import("field_supply.zig").munitionMounts(alloc, gs, f.id, false);
            for (part_mod.munition_keys) |key| {
                if (!fires.contains(key)) continue;
                if (gs.stockCount(.{ .company = f.id }, key) > 0) continue;
                dry += 1;
                if (names.items.len > 0) try names.appendSlice(alloc, ", ");
                try names.appendSlice(alloc, key);
            }
            if (dry > 0) try out.append(alloc, .{ .kind = .dry_ammo, .text = try std.fmt.allocPrint(alloc, "{s}: {s} at zero in the field stores — those mounts fall silent", .{ try table.plain(alloc, f.name), names.items }) });
            if (f.local_funds < 0) try out.append(alloc, .{ .kind = .overdrawn, .text = try std.fmt.allocPrint(alloc, "{s} operating funds overdrawn ({d})", .{ try table.plain(alloc, f.name), f.local_funds }) });
        }
    }

    // Contract control: the player's contracts.
    var cit = gs.contracts.iterator();
    while (cit.next()) |centry| {
        const c = centry.value_ptr;
        if (c.status != .active or !gs.contractOwnedByPlayer(c)) continue;
        if (c.ineffective_since) |since| {
            const left = (since + @import("contract_control.zig").grace_days) -| day;
            try out.append(alloc, .{ .kind = .combat_ineffective, .text = try std.fmt.allocPrint(alloc, "{s}: COMBAT-INEFFECTIVE — {d} day(s) to buy local replacements or the employer declares breach", .{ c.kind.label(), left }) });
        }
        if (c.objectivesMet()) {
            try out.append(alloc, .{ .kind = .objectives_met, .text = try std.fmt.allocPrint(alloc, "{s}: objectives substantially met ({d}% of opposition destroyed) — `complete {d}` to close out", .{ c.kind.label(), c.poolDestroyedPct(), @intFromEnum(c.id) }) });
        }
    }
    var idle_it = gs.forces.iterator();
    while (idle_it.next()) |fentry| {
        const f = fentry.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company or posture.companyPosture(gs, f.id) != .idle_afield) continue;
        try out.append(alloc, .{ .kind = .company_idle_afield, .text = try std.fmt.allocPrint(alloc, "{s} is idling on {s} eating its trucks — accept work from the field or `recall co:{d}`", .{ try table.plain(alloc, f.name), f.location_planet.?, @intFromEnum(f.id) }) });
    }

    // HQ staffing, treasuries, bays.
    var hit = gs.hqs.iterator();
    while (hit.next()) |hentry| {
        const hq = hentry.value_ptr;
        if (!hq.ownedByPlayer()) continue;
        const req = hq.staffRequired().total();
        // Only a shortfall that costs a level is worth a warning.
        const steps = hq.understaffingSteps();
        if (steps > 0) {
            // Which desks are short, and who walked lately.
            var short: std.ArrayListUnmanaged(u8) = .empty;
            for (hq.staffRequired().desks()) |d| {
                const have = hq_ops.hqStaff(gs, hq.id, d.role).count;
                if (have >= d.need) continue;
                if (short.items.len > 0) try short.appendSlice(alloc, ", ");
                try short.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d} {s}", .{ d.need - have, d.name }));
            }
            // Who walked from this HQ's desks in the last quarter: the
            // departed keep their posting on the record (personnel.depart).
            var left: u32 = 0;
            var last_name: []const u8 = "";
            var last_day: u32 = 0;
            var lit = gs.people.iterator();
            while (lit.next()) |le| {
                const lp = le.value_ptr;
                if (!lp.ownedByPlayer()) continue;
                const gone_day = lp.departed_day orelse continue;
                if (lp.posted_hq != hq.id or gone_day + 90 < day) continue;
                if (lp.status != .retired and lp.status != .resigned) continue;
                left += 1;
                if (gone_day >= last_day) {
                    last_day = gone_day;
                    last_name = try table.plain(alloc, try lp.fullName(alloc));
                }
            }
            try out.append(alloc, .{ .kind = .understaffed_hq, .text = try std.fmt.allocPrint(alloc, "{s} understaffed {d}/{d} (short {s}) — facilities run {d} level{s} low{s} · HQ screen: S autostaff from the pool, h hire at the hall; answer notice decisions in the inbox before they expire", .{
                try table.plain(alloc, hq.name), hq.staff_assigned,           req, if (short.items.len > 0) short.items else "none by desk: posted staff hold the wrong roles",
                steps,                           if (steps == 1) "" else "s",
                if (left > 0) try std.fmt.allocPrint(alloc, " · {d} left in the last quarter (last: {s})", .{ left, last_name }) else "",
            }) });
        }
        if (hq.funds < 0) {
            try out.append(alloc, .{ .kind = .overdrawn, .text = try std.fmt.allocPrint(alloc, "{s} treasury overdrawn ({d})", .{ try table.plain(alloc, hq.name), hq.funds }) });
        }
        const idle = hq_ops.baySlots(gs, hq.id) -| hq_ops.activeJobs(gs, hq.id);
        var waiting: u32 = 0;
        var uit = gs.units.iterator();
        while (uit.next()) |uentry| {
            const u = uentry.value_ptr;
            // Only hulls that are actually home count: a deployed, idle-afield
            // or returning company cannot use the bay, so its structural damage
            // is not a backlog yet (it shows in the Lab instead).
            // Cold storage and the unassigned pool are parked on purpose:
            // their damage is the player's to schedule, not a backlog.
            if (!u.ownedByPlayer() or u.status == .mothballed or u.force == .none) continue;
            if (gs.homeHqFor(u.force) != hq.id) continue; // this HQ's bay, its hulls
            if (u.needsDepot() and u.status != .repairing and posture.isCompanyHome(gs, gs.companyOf(u.force)) and !hq_ops.hasJobForUnit(gs, u.id)) waiting += 1;
        }
        // Hulls this HQ's bay could not rebuild, per company based here.
        var rit = gs.forces.iterator();
        while (rit.next()) |ce| {
            const co = ce.value_ptr;
            if (!co.ownedByPlayer() or co.echelon != .company or gs.homeHqFor(co.id) != hq.id) continue;
            var heavy: u32 = 0;
            var assault: u32 = 0;
            var rut = gs.units.iterator();
            while (rut.next()) |he| {
                const hu = he.value_ptr;
                if (!hu.ownedByPlayer() or hu.kind != .mek or gs.companyOf(hu.force) != co.id) continue;
                if (hq_ops.bayCanRebuild(gs, hq.id, hu.chassis_key)) continue;
                const class = (@import("../domain/chassis.zig").find(hu.chassis_key) orelse continue).weightClass();
                if (class == .assault) assault += 1 else heavy += 1;
            }
            if (heavy + assault > 0) try out.append(alloc, .{ .kind = .unrebuildable_hulls, .text = try std.fmt.allocPrint(alloc, "{s} fields {d} heavy and {d} assault hull(s) {s} (bay {d}) cannot rebuild structure for — heavy needs bay 2, assault bay 3 at a regional HQ", .{
                try table.plain(alloc, co.name), heavy, assault, try table.plain(alloc, hq.name), hq.effectiveFacilityLevel(.mek_bay),
            }) });
        }
        if (waiting > 0 and idle > 0) {
            try out.append(alloc, .{ .kind = .depot_backlog, .text = try std.fmt.allocPrint(alloc, "{d} hull(s) need depot work and {d} bay slot(s) sit idle — components or techs missing (see `demand`, `roster`)", .{ waiting, idle }) });
        }
    }

    // Retirements coming: the age line is a hard stop at the
    // monthly turnover, so say who reaches it within the quarter.
    {
        const tp = @import("../domain/tuning.zig").t.person;
        var n: u32 = 0;
        var first: []const u8 = "";
        var pit2 = gs.people.iterator();
        while (pit2.next()) |e| {
            const p = e.value_ptr;
            if (!p.ownedByPlayer() or p.status != .active) continue;
            const age = p.ageYears(day + 90) orelse continue;
            if (age < tp.age_retire) continue;
            n += 1;
            if (first.len == 0) first = try std.fmt.allocPrint(alloc, "{s} ({s}{s})", .{ try table.plain(alloc, try p.fullName(alloc)), @tagName(p.role), if (p.posted_hq != .none) try std.fmt.allocPrint(alloc, ", {s}", .{if (gs.hqs.getPtr(p.posted_hq)) |h| h.name else "HQ"}) else "" });
        }
        if (n > 0) try out.append(alloc, .{ .kind = .retiring_soon, .text = try std.fmt.allocPrint(alloc, "{d} reach{s} retirement age ({d}) within the quarter — {s}{s}; hire the replacement now (halls churn daily)", .{ n, if (n == 1) "es" else "", tp.age_retire, first, if (n > 1) try std.fmt.allocPrint(alloc, " and {d} more", .{n - 1}) else "" }) });
    }

    // Medbay over capacity at home: check per-HQ so a shortage at one HQ
    // is reported even when another HQ has spare beds (C10-C).
    var hq_it = gs.hqs.iterator();
    while (hq_it.next()) |hq_entry| {
        if (!hq_entry.value_ptr.ownedByPlayer()) continue;
        const hq_id = hq_entry.key_ptr.*;
        var wounded_here: u32 = 0;
        var pit = gs.people.iterator();
        while (pit.next()) |pentry| {
            const p = pentry.value_ptr;
            if (p.ownedByPlayer() and p.status == .wounded and posture.isCompanyHome(gs, gs.companyOf(p.assigned_force)) and gs.homeHqOf(p) == hq_id) wounded_here += 1;
        }
        const beds = medical.homeBedCapacity(gs, hq_id);
        if (wounded_here > beds) {
            try out.append(alloc, .{ .kind = .medbay_over_capacity, .text = try std.fmt.allocPrint(alloc, "medbay over capacity at {s}: {d} wounded for {d} beds — triage priorities decide who heals", .{ hq_entry.value_ptr.name, wounded_here, beds }) });
        }
    }

    // Techs carrying more hulls than their hours allow.
    var overloaded: u32 = 0;
    var tit = gs.people.iterator();
    while (tit.next()) |tentry| {
        const t = tentry.value_ptr;
        if (!t.ownedByPlayer() or !t.isAvailable(day)) continue;
        if (!t.role.isTech()) continue;
        if (maintenance.techWeeklyLoadHours(gs, t.id) > maintenance.techWeeklyHoursAvailable(gs, t)) overloaded += 1;
    }
    if (overloaded > 0) {
        try out.append(alloc, .{ .kind = .tech_overloaded, .text = try std.fmt.allocPrint(alloc, "{d} tech(s) assigned more hulls than their weekly hours cover — some hulls roll uncovered", .{overloaded}) });
    }

    return out.toOwnedSlice(alloc);
}

test "the checklist names open slots and overloaded techs" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 61 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("AS7-D");
    try toe.assignUnit(&gs, uid, co, .none); // no pilot, no tech

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const warnings = try turnWarnings(&gs, arena.allocator());
    var saw_open = false;
    for (warnings) |w| {
        if (w.kind == .open_slots) saw_open = true;
    }
    try std.testing.expect(saw_open);
}

test "a wounded pilot keeps the seat: a Desk note the end-turn prompt skips, not an open seat" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 63 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("AS7-D");
    try toe.assignUnit(&gs, uid, co, .none);
    const pid = try gs.hirePerson("Hurt", "Pilot", .mekwarrior);
    gs.person(pid).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .pilot, pid);
    const tid = try gs.hirePerson("Fit", "Tech", .tech_mek);
    gs.person(tid).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .tech, tid);
    const p = gs.person(pid).?;
    p.status = .wounded;
    p.wound_heal_day = gs.clock.day_index + 12;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recovering: ?Warning = null;
    for (try turnWarnings(&gs, arena.allocator())) |w| {
        try std.testing.expect(w.kind != .open_slots);
        if (w.kind == .crew_recovering) recovering = w;
    }
    const w = recovering orelse return error.TestExpectedEqual;
    try std.testing.expect(!w.kind.prompts());
    try std.testing.expect(std.mem.indexOf(u8, w.text, try std.fmt.allocPrint(arena.allocator(), "day {d}", .{gs.clock.day_index + 12})) != null);

    // Missing in action leaves the seat open: that one the prompt asks about.
    p.status = .mia;
    var open = false;
    for (try turnWarnings(&gs, arena.allocator())) |x| if (x.kind == .open_slots) {
        open = x.kind.prompts();
    };
    try std.testing.expect(open);
}

test "restless crew stay on the Desk without prompting for an end turn" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 64 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    gs.clock.day_index = 400;
    var pilot: types.PersonId = .none;
    var units = gs.units.iterator();
    while (units.next()) |entry| if (gs.companyOf(entry.value_ptr.force) == co and entry.value_ptr.pilot != .none) {
        pilot = entry.value_ptr.pilot;
        break;
    };
    const person = gs.person(pilot).?;
    person.recruited_day = 1;
    person.morale = 0;
    try std.testing.expect(person.status == .active);
    try std.testing.expect(!posture.isCompanyDeployed(&gs, gs.companyOf(person.assigned_force)));
    try std.testing.expect(medical.turnoverRisk(person, gs.clock.day_index) > 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var found = false;
    for (try turnWarnings(&gs, arena.allocator())) |warning| if (warning.kind == .restless_crew) {
        found = true;
        try std.testing.expect(!warning.kind.prompts());
    };
    try std.testing.expect(found);
}

test "a spent pilot in a seat is a checklist warning" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 62 });
    defer gs.deinit();
    const co = try gs.createForce("Alpha", .company, .none);
    const uid = try gs.addUnit("AS7-D");
    try toe.assignUnit(&gs, uid, co, .none);
    const pid = try gs.hirePerson("Worn", "Out", .mekwarrior);
    gs.person(pid).?.assigned_force = co;
    try crew.assignSlot(&gs, uid, .pilot, pid);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (try turnWarnings(&gs, arena.allocator())) |w| try std.testing.expect(w.kind != .unfit_crew);
    gs.person(pid).?.fatigue = 100;
    var saw = false;
    for (try turnWarnings(&gs, arena.allocator())) |w| if (w.kind == .unfit_crew) {
        saw = true;
    };
    try std.testing.expect(saw);
}

test "dry-ammo warning names only the families the company fires" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 2025 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "E", .origin = .CC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[0].id, .company = co } });
    const site: types.Site = .{ .company = co };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Find a family the company fires and one it does not.
    var fired: ?[]const u8 = null;
    var unused: ?[]const u8 = null;
    for (part_mod.munition_keys) |key| {
        if (try companyFires(&gs, co, key)) {
            if (fired == null) fired = key;
        } else if (unused == null) unused = key;
    }
    try std.testing.expect(fired != null and unused != null);
    // Empty the unused family: no warning.
    _ = gs.takeStock(site, unused.?, gs.stockCount(site, unused.?));
    var dry_warnings: u32 = 0;
    for (try turnWarnings(&gs, a)) |w| if (w.kind == .dry_ammo) {
        dry_warnings += 1;
    };
    try std.testing.expectEqual(@as(u32, 0), dry_warnings);
    // Empty a fired family: one warning that names it.
    _ = gs.takeStock(site, fired.?, gs.stockCount(site, fired.?));
    var named = false;
    for (try turnWarnings(&gs, a)) |w| if (w.kind == .dry_ammo) {
        dry_warnings += 1;
        if (std.mem.indexOf(u8, w.text, fired.?) != null) named = true;
    };
    try std.testing.expectEqual(@as(u32, 1), dry_warnings);
    try std.testing.expect(named);
}

test "a staffing shortfall that costs no level raises no warning; one that does names the levels" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const hq = gs.hqs.getPtr(gs.seat()).?;
    const req = hq.staffRequired().total();
    try std.testing.expect(req >= 4);

    hq.staff_assigned = req - 1; // under 25% short: no level lost
    try std.testing.expectEqual(@as(u8, 0), hq.understaffingSteps());
    for (try turnWarnings(&gs, al)) |w| try std.testing.expect(w.kind != .understaffed_hq);

    hq.staff_assigned = req / 2; // half short: two levels
    try std.testing.expectEqual(@as(u8, 2), hq.understaffingSteps());
    var saw = false;
    for (try turnWarnings(&gs, al)) |w| if (w.kind == .understaffed_hq) {
        saw = std.mem.indexOf(u8, w.text, "run 2 levels low") != null;
    };
    try std.testing.expect(saw);
}

test "the understaffed warning names the short desks, and retirements are announced a quarter out" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const hq = gs.hqs.values()[0];
    // Strip every finance admin: the warning must say "finance".
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.posted_hq == hq.id and e.value_ptr.role == .admin_finance) {
        e.value_ptr.status = .resigned;
    };
    hq_ops.refreshHqStaffing(&gs);
    var saw_short = false;
    for (try turnWarnings(&gs, al)) |w| if (w.kind == .understaffed_hq) {
        try std.testing.expect(std.mem.indexOf(u8, w.text, "finance") != null);
        try std.testing.expect(std.mem.indexOf(u8, w.text, "S autostaff") != null);
        saw_short = true;
    };
    try std.testing.expect(saw_short);
    // Someone two months short of the line: announced.
    const tp = @import("../domain/tuning.zig").t.person;
    const someone = gs.people.values()[0].id;
    gs.person(someone).?.born_day = @as(i32, @intCast(gs.clock.day_index)) - @as(i32, @intCast(tp.age_retire)) * 365 + 60;
    var saw_retire = false;
    for (try turnWarnings(&gs, al)) |w| if (w.kind == .retiring_soon) {
        try std.testing.expect(std.mem.indexOf(u8, w.text, "retirement age") != null);
        saw_retire = true;
    };
    try std.testing.expect(saw_retire);
}

test "a company with hulls its home bay cannot rebuild is flagged" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1222 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (try turnWarnings(&gs, arena.allocator())) |w| try std.testing.expect(w.kind != .unrebuildable_hulls); // lights and mediums
    const lance = gs.force(co).?.children.items[0];
    const big = try gs.addUnit("AS7-D");
    try toe.moveUnitToForce(&gs, big, lance);
    var found = false;
    for (try turnWarnings(&gs, arena.allocator())) |w| if (w.kind == .unrebuildable_hulls) {
        found = true;
    };
    try std.testing.expect(found);
    try std.testing.expect(!hq_ops.bayCanRebuild(&gs, gs.seat(), "AS7-D"));
    try std.testing.expect(hq_ops.bayCanRebuild(&gs, gs.seat(), "SHD-2H"));
}

/// A company on an active raid contract with ammunition in its stores.
fn contactFixture(gs: *GameState) !*@import("../domain/contract.zig").Contract {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .committed_bv = @import("contract_control.zig").fieldableBv(gs, co),
        .enemy_lances = 2,
        .enemy_lance_bv = 3_000,
    });
    for (part_mod.munition_keys) |key| try gs.addStock(sites.siteForForce(gs, co), key, 20);
    return gs.contracts.getPtr(@enumFromInt(1)).?;
}

test "an engagement inside the window warns with odds, strength, ammunition and the levers" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1208 });
    defer gs.deinit();
    const c = try contactFixture(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    c.next_battle_day = gs.clock.day_index + @import("../domain/tuning.zig").t.battle.contact_warning_days + 1;
    for (try turnWarnings(&gs, a)) |w| try std.testing.expect(w.kind != .contact_imminent);

    c.next_battle_day = gs.clock.day_index + 2;
    var found: ?[]const u8 = null;
    for (try turnWarnings(&gs, a)) |w| {
        try std.testing.expect(w.kind != .outmatched); // the contact warning carries the rating
        if (w.kind == .contact_imminent) found = w.text;
    }
    const text = found orelse return error.NoContactWarning;
    try std.testing.expect(!WarningKind.contact_imminent.urgent());
    for ([_][]const u8{ "contact on Galatea in 2 days", "skull", "fieldable", "100% of committed", "ammo ", "ROE standard", "give battle orders" }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) {
            std.debug.print("missing \"{s}\" in: {s}\n", .{ want, text });
            return error.TestUnexpectedResult;
        }
    }
    // Integrated command holds the ROE, and the warning says so.
    c.terms.command_rights = .integrated;
    const held = try contactText(a, &gs, c);
    try std.testing.expect(std.mem.indexOf(u8, held, "held by the employer") != null);
}

test "a multi-day advance stops once when contact comes into view, and the next goes on" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1209 });
    defer gs.deinit();
    const c = try contactFixture(&gs);
    const window = @import("../domain/tuning.zig").t.battle.contact_warning_days;
    c.next_battle_day = gs.clock.day_index + window + 2;

    const first = try commands.execute(&gs, .{ .advance_days = 7 });
    try std.testing.expectEqual(@as(u32, 2), first.days_advanced);
    try std.testing.expectEqual(c.id, first.contact);

    // Not refused, and not stopped again before the fight.
    const second = try commands.execute(&gs, .{ .advance_days = 1 });
    try std.testing.expectEqual(@as(u32, 1), second.days_advanced);
    try std.testing.expectEqual(types.ContractId.none, second.contact);
}

test "confirming battle orders clears the contact warning until the next engagement" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1211 });
    defer gs.deinit();
    const c = try contactFixture(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Count = struct {
        fn contact(al: std.mem.Allocator, g: *GameState) !u32 {
            var n: u32 = 0;
            for (try turnWarnings(g, al)) |w| n += @intFromBool(w.kind == .contact_imminent);
            return n;
        }
    };
    // Out of the window there is nothing to give orders for.
    c.next_battle_day = gs.clock.day_index + 20;
    try std.testing.expectError(commands.Error.NoContact, commands.execute(&gs, .{ .confirm_orders = c.id }));

    c.next_battle_day = gs.clock.day_index + 2;
    try std.testing.expectEqual(@as(u32, 1), try Count.contact(a, &gs));
    for (try turnWarnings(&gs, a)) |w| if (w.kind == .contact_imminent) try std.testing.expectEqual(c.id, w.contract);
    _ = try commands.execute(&gs, .{ .confirm_orders = c.id });
    try std.testing.expectEqual(@as(u32, 0), try Count.contact(a, &gs));
    // A new engagement asks for new orders.
    c.next_battle_day = gs.clock.day_index + 3;
    try std.testing.expectEqual(@as(u32, 1), try Count.contact(a, &gs));
}

test "emergency resupply buys what the quote says, and refuses before money moves" {
    const commands = @import("commands.zig");
    const field_supply = @import("field_supply.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1212 });
    defer gs.deinit();
    const c = try contactFixture(&gs);
    const co = c.assigned_company;
    const site = sites.siteForForce(&gs, co);
    c.next_battle_day = gs.clock.day_index + 2;
    // Stores already cover the fight: nothing to buy.
    try std.testing.expectError(commands.Error.NothingToRush, commands.execute(&gs, .{ .emergency_resupply = c.id }));
    // Carry two tons of each munition (room on the trucks), run the LRM
    // racks dry, and dent two hulls.
    for (part_mod.munition_keys) |key| {
        _ = gs.takeStock(site, key, gs.stockCount(site, key));
        if (!std.mem.eql(u8, key, "ammo_lrm")) try gs.addStock(site, key, 2);
    }
    var dented: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |e| if (dented < 2 and gs.companyOf(e.value_ptr.force) == co and e.value_ptr.kind == .mek) {
        e.value_ptr.armor_pct = 50;
        dented += 1;
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const quote = try field_supply.rushQuote(arena.allocator(), &gs, c);
    try std.testing.expect(quote.lines.len > 0);
    // Without the local funds, nothing moves.
    gs.force(co).?.local_funds = quote.price - 1;
    const lrm_before = gs.stockCount(site, "ammo_lrm");
    try std.testing.expectError(commands.Error.CompanyFundsShort, commands.execute(&gs, .{ .emergency_resupply = c.id }));
    try std.testing.expectEqual(lrm_before, gs.stockCount(site, "ammo_lrm"));
    // With them, the stores gain exactly the quoted lines and the funds pay the quoted price.
    gs.force(co).?.local_funds = quote.price + 1_000;
    var before: [8]u32 = undefined;
    for (quote.lines, 0..) |l, i| before[i] = gs.stockCount(site, l.key);
    _ = try commands.execute(&gs, .{ .emergency_resupply = c.id });
    for (quote.lines, 0..) |l, i| try std.testing.expectEqual(before[i] + l.qty, gs.stockCount(site, l.key));
    try std.testing.expectEqual(@as(types.CBills, 1_000), gs.force(co).?.local_funds);
}

test "medbay-over-capacity and home-bed counts agree with medical.homeBedCapacity per HQ; returning company's wounded are not counted as home (C10-F+C, rule 71)" {
    // Asymmetric two-HQ fixture: seat has a hospital (beds>0), second has none.
    // A returning company's wounded must not show as home.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9991 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const seat = gs.seat();
    // Verify the seat has at least one hospital bed (createCommander sets lv1 hospital).
    const seat_beds = medical.homeBedCapacity(&gs, seat);
    try std.testing.expect(seat_beds > 0);

    // Two companies: one home, one returning.
    const co_home = try gs.createForce("HomeAlpha", .company, .none);
    gs.force(co_home).?.supplying_hq = seat;
    const co_ret = try gs.createForce("Returning", .company, .none);
    gs.force(co_ret).?.return_eta_day = 999; // returning posture

    // Wound one person per company.
    const id_home = try gs.hirePerson("H", "Ome", .mekwarrior);
    gs.person(id_home).?.assigned_force = co_home;
    gs.person(id_home).?.status = .wounded;

    const id_ret = try gs.hirePerson("R", "Et", .mekwarrior);
    gs.person(id_ret).?.assigned_force = co_ret;
    gs.person(id_ret).?.status = .wounded;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const warnings = try turnWarnings(&gs, arena.allocator());

    // Only the home person counts toward home-bed capacity at the seat.
    // Overflow check: seat_beds >= 1 (hospital lv1 = 10 beds) so no over-capacity warning
    // expected here (only one home patient for >=10 beds).
    var over_cap: bool = false;
    for (warnings) |w| if (w.kind == .medbay_over_capacity) {
        over_cap = true;
    };
    try std.testing.expect(!over_cap); // one home patient, plenty of beds

    // Verify the warning fires when the home-HQ is over capacity.
    // Fill with more home patients than seat has beds.
    for (0..seat_beds + 2) |_| {
        const pw = try gs.hirePerson("W", "Nd", .mekwarrior);
        gs.person(pw).?.assigned_force = co_home;
        gs.person(pw).?.status = .wounded;
    }
    const warnings2 = try turnWarnings(&gs, arena.allocator());
    var found_cap: bool = false;
    for (warnings2) |w| if (w.kind == .medbay_over_capacity) {
        found_cap = true;
    };
    try std.testing.expect(found_cap);
}

test "turnHold owns the turn-gate; advance_days is refused while a report is unread" {
    const battle_report = @import("../domain/battle_report.zig");
    const autoresolve = @import("../domain/autoresolve.zig");
    const commands = @import("commands.zig");
    const queries = @import("queries.zig");

    var gs = GameState.init(std.testing.allocator, .{ .seed = 8001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    // No reports: no hold.
    try std.testing.expectEqual(@as(?Hold, null), turnHold(&gs));
    // Add an unread battle report.
    const report = battle_report.BattleReport{
        .id = @enumFromInt(1),
        .day = 0,
        .contract = .none,
        .company = .none,
        .kind = "objective_raid",
        .enemy_key = "DC",
        .scenario = "breakthrough",
        .terrain = "grasslands",
        .weather = "clear",
        .outcome = autoresolve.Outcome.victory,
    };
    try gs.battle_reports.record(gs.allocator(), report);
    try std.testing.expectEqual(@as(?Hold, .unread_after_action), turnHold(&gs));
    // Consumer: advance_days returns ReportUnread while the hold is active.
    try std.testing.expectError(error.ReportUnread, commands.execute(&gs, .{ .advance_days = 1 }));
    try std.testing.expectEqual(@as(u32, 0), gs.clock.day_index); // day did not advance
    // queries.turnHold maps the hold to the matching union case.
    const qh = queries.turnHold(&gs);
    switch (qh) {
        .after_action => |bid| try std.testing.expectEqual(report.id, bid),
        else => return error.TestUnexpectedResult,
    }
    // Acknowledge the report: the hold clears.
    gs.battle_reports.kept.items[0].acknowledged = true;
    try std.testing.expectEqual(@as(?Hold, null), turnHold(&gs));
}

/// Build the same campaign twice with `setup`, then run one day each way:
/// by hand through the owner (`advanceStop` before the day, `watchDay`,
/// the tick, `advanceStop` after it) and through the `advance_until_stop`
/// command with a one-day cap. The command must report exactly the stop the
/// owner names (rule 67); the owner's stop is returned.
fn ownerAgreesWithCommand(seed: u64, comptime setup: fn (*GameState) anyerror!void) !?StopReason {
    const commands = @import("commands.zig");
    var by_hand = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer by_hand.deinit();
    var by_command = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer by_command.deinit();
    try setup(&by_hand);
    try setup(&by_command);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const owned: ?StopReason = if (advanceStop(&by_hand, null)) |s| s.reason else owned: {
        const watch = try watchDay(arena.allocator(), &by_hand);
        try @import("tick.zig").advanceDay(&by_hand);
        break :owned if (advanceStop(&by_hand, &watch)) |s| s.reason else null;
    };
    const r = try commands.execute(&by_command, .{ .advance_until_stop = 1 });
    try std.testing.expectEqualStrings(if (owned) |reason| @tagName(reason) else "cap_reached", @tagName(r.stopped));
    return owned;
}

/// The first stop of a multi-day advance and the days it took.
const FirstStop = struct { stop: ?Stop, days: u32 };

/// `ownerAgreesWithCommand` over up to `cap` days from a prepared campaign:
/// `by_hand` steps the owner day by day, `by_command` runs
/// `advance_until_stop` with the same cap. Both must reach the same stop on
/// the same day, the command echoing the contract of a contact stop; the
/// owner's first stop is returned. Solvent fixtures only: the owner does
/// not settle solvency.
fn firstStopAgrees(by_hand: *GameState, by_command: *GameState, cap: u32) !FirstStop {
    const commands = @import("commands.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var first: FirstStop = .{ .stop = null, .days = 0 };
    while (first.days < cap) {
        if (advanceStop(by_hand, null)) |s| {
            first.stop = s;
            break;
        }
        const watch = try watchDay(arena.allocator(), by_hand);
        try @import("tick.zig").advanceDay(by_hand);
        first.days += 1;
        if (advanceStop(by_hand, &watch)) |s| {
            first.stop = s;
            break;
        }
    }
    const r = try commands.execute(by_command, .{ .advance_until_stop = cap });
    try std.testing.expectEqualStrings(if (first.stop) |s| @tagName(s.reason) else "cap_reached", @tagName(r.stopped));
    try std.testing.expectEqual(first.days, r.days_advanced);
    const contact: types.ContractId = if (first.stop) |s| (if (s.reason == .contact) s.contract else .none) else .none;
    try std.testing.expectEqual(contact, r.contact);
    return first;
}

test "advance_until_stop: contact coming into view stops the command on that day, naming the contract; the next goes past it" {
    var by_hand = GameState.init(std.testing.allocator, .{ .seed = 8125 });
    defer by_hand.deinit();
    var by_command = GameState.init(std.testing.allocator, .{ .seed = 8125 });
    defer by_command.deinit();
    const window = @import("../domain/tuning.zig").t.battle.contact_warning_days;
    for ([_]*GameState{ &by_hand, &by_command }) |gs| {
        const c = try contactFixture(gs);
        c.next_battle_day = gs.clock.day_index + window + 2;
    }
    const opened = try firstStopAgrees(&by_hand, &by_command, 7);
    try std.testing.expectEqual(@as(u32, 2), opened.days);
    const stop = opened.stop orelse return error.TestExpectedStop;
    try std.testing.expectEqual(StopReason.contact, stop.reason);
    try std.testing.expectEqual(@as(types.ContractId, @enumFromInt(1)), stop.contract);
    // The next advance moves on: the window opened yesterday, not today.
    const next = try firstStopAgrees(&by_hand, &by_command, 1);
    try std.testing.expectEqual(@as(u32, 1), next.days);
    if (next.stop) |s| try std.testing.expect(s.reason != .contact);
}

test "advance_until_stop: a battle fought during the advance holds it on that day" {
    var by_hand = GameState.init(std.testing.allocator, .{ .seed = 8126 });
    defer by_hand.deinit();
    var by_command = GameState.init(std.testing.allocator, .{ .seed = 8126 });
    defer by_command.deinit();
    for ([_]*GameState{ &by_hand, &by_command }) |gs| {
        const c = try contactFixture(gs);
        // Inside the window already, so the fight is the first stop.
        c.next_battle_day = gs.clock.day_index + 2;
        try std.testing.expectEqual(@as(?Hold, null), turnHold(gs));
    }
    const fought = try firstStopAgrees(&by_hand, &by_command, 7);
    try std.testing.expectEqual(@as(u32, 2), fought.days);
    try std.testing.expectEqual(@as(?StopReason, .hold), reasonOf(fought.stop));
    try std.testing.expect(turnHold(&by_command) != null);
}

fn reasonOf(stop: ?Stop) ?StopReason {
    return if (stop) |s| s.reason else null;
}

fn firstCompany(gs: *GameState) types.ForceId {
    for (gs.forces.values()) |f| if (f.ownedByPlayer() and f.echelon == .company) return f.id;
    return .none;
}

/// Between contracts on day 1: a commander and one company; the founding
/// day and its payday are behind.
fn atHome(gs: *GameState) !void {
    const commands = @import("commands.zig");
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    _ = try commands.execute(gs, .{ .new_company = "Alpha" });
    try @import("tick.zig").advanceDay(gs);
}

/// Inside a contract on day 1: the company on an active garrison contract
/// with no opposition scheduled.
fn underContract(gs: *GameState) !void {
    try atHome(gs);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .active,
        .assigned_company = firstCompany(gs),
    });
}

fn courierLands(gs: *GameState) !void {
    try gs.fund_couriers.append(gs.allocator(), .{ .to = .outfit, .amount = 1_000, .sent_day = 0, .eta_day = gs.clock.day_index + 1 });
}

fn orderLands(gs: *GameState) !void {
    try gs.part_orders.append(gs.allocator(), .{ .dest = .{ .hq = gs.seat() }, .part_key = "mlas", .quantity = 1, .ordered_day = 0, .eta_day = gs.clock.day_index + 1, .cost = 0, .status = .in_transit });
}

fn transferLands(gs: *GameState) !void {
    try gs.unit_transfers.append(gs.allocator(), .{ .unit = gs.units.keys()[0], .to_company = firstCompany(gs), .eta_day = gs.clock.day_index + 1 });
}

fn companyReturns(gs: *GameState) !void {
    const co = try gs.createForce("Beta", .company, .none);
    gs.force(co).?.return_eta_day = gs.clock.day_index + 1;
}

fn freightLands(gs: *GameState) !void {
    try gs.artillery_formations.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .hull = .none,
        .acquisition_day = 0,
        .paid_price = 0,
        .placement = .{ .freight = .{ .from_hq = gs.seat(), .to_hq = gs.seat(), .dispatch_day = 0, .eta_day = gs.clock.day_index + 1, .paid_cost = 0 } },
    });
}

test "advanceStop: a quiet day between contracts is no stop, and the command runs to its cap" {
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8110, atHome));
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8110, underContract));
}

test "advanceStop: arrivals stop in both contexts; routine deliveries only between contracts" {
    const S = struct {
        fn courierHome(gs: *GameState) !void {
            try atHome(gs);
            try courierLands(gs);
        }
        fn courierContract(gs: *GameState) !void {
            try underContract(gs);
            try courierLands(gs);
        }
        fn orderHome(gs: *GameState) !void {
            try atHome(gs);
            try orderLands(gs);
        }
        fn orderContract(gs: *GameState) !void {
            try underContract(gs);
            try orderLands(gs);
        }
        fn transferHome(gs: *GameState) !void {
            try atHome(gs);
            try transferLands(gs);
        }
        fn returnContract(gs: *GameState) !void {
            try underContract(gs);
            try companyReturns(gs);
        }
        fn freightContract(gs: *GameState) !void {
            try underContract(gs);
            try freightLands(gs);
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8111, S.courierHome));
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8111, S.courierContract));
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8111, S.orderHome));
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8111, S.orderContract));
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8111, S.transferHome));
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8111, S.returnContract));
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8111, S.freightContract));
}

test "advanceStop: a contract's close and its arrival on world stop, naming the contract" {
    const S = struct {
        fn ends(gs: *GameState) !void {
            try underContract(gs);
            gs.contracts.getPtr(@enumFromInt(1)).?.end_day = gs.clock.day_index + 1;
        }
        fn arrives(gs: *GameState) !void {
            try underContract(gs);
            const c = gs.contracts.getPtr(@enumFromInt(1)).?;
            c.status = .transit;
            c.arrive_day = gs.clock.day_index + 1;
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .contract_end), try ownerAgreesWithCommand(8112, S.ends));
    try std.testing.expectEqual(@as(?StopReason, .on_world), try ownerAgreesWithCommand(8112, S.arrives));
    // The stop carries the contract it is about.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8112 });
    defer gs.deinit();
    try S.arrives(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const watch = try watchDay(arena.allocator(), &gs);
    try @import("tick.zig").advanceDay(&gs);
    const stop = advanceStop(&gs, &watch) orelse return error.TestExpectedStop;
    try std.testing.expectEqual(@as(types.ContractId, @enumFromInt(1)), stop.contract);
}

test "advanceStop: the employer's breach notice stops inside a contract" {
    const S = struct {
        fn understrength(gs: *GameState) !void {
            try underContract(gs);
            gs.contracts.getPtr(@enumFromInt(1)).?.committed_bv = 100_000_000;
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .employer_notice), try ownerAgreesWithCommand(8113, S.understrength));
}

test "advanceStop: another outfit's contracts reaching their world, closing and served a breach notice stop nothing, and the player is still between contracts" {
    // ARCHITECTURE.md §5 "Ownership": the stop owner reads only the player's
    // contracts (`GameState.contractOwnedByPlayer`). Twins between contracts
    // with a fund courier landing, a stop that applies only between
    // contracts; A also holds another outfit's contracts
    // (`ForeignContractsForTest`). The day's tick brings the one in transit
    // to its world by the NPC owners (`merc_contracts.runDaily`); then those
    // contracts change as their own outfit's rules would change them: the
    // arrived one is served the employer's notice, and the active one
    // closes.
    const Foreign = @import("campaign_scripts.zig").ForeignContractsForTest;
    const tick = @import("tick.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 8118 }), GameState.init(std.testing.allocator, .{ .seed = 8118 }) };
    defer for (&twins) |*g| g.deinit();
    for (&twins) |*g| {
        try atHome(g);
        try courierLands(g);
    }
    const a = &twins[0];
    const b = &twins[1];
    const fc = try Foreign.insert(a, "galatea", .none, .defender);
    try std.testing.expectEqual(fc, Foreign.reserve(b));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const wa = try watchDay(arena.allocator(), a);
    const wb = try watchDay(arena.allocator(), b);
    try tick.advanceDay(a);
    try tick.advanceDay(b);
    const arrived = a.contracts.getPtr(fc.id(.transit)).?;
    try std.testing.expectEqual(contract_mod.ContractStatus.active, arrived.status);
    arrived.ineffective_since = a.clock.day_index;
    try std.testing.expect(contract_control.breachNoticeServed(arrived, a.clock.day_index));
    a.contracts.getPtr(fc.id(.active)).?.status = .completed;
    try std.testing.expectEqual(advanceStop(b, &wb), advanceStop(a, &wa));
    try std.testing.expectEqual(@as(?StopReason, .arrival), reasonOf(advanceStop(a, &wa)));
    try std.testing.expect(!insideContract(a));
    try std.testing.expect(nothingComing(a));
}

test "advanceStop: structural bay work stops when it finishes, not when the roll sends it back" {
    const commands = @import("commands.zig");
    const S = struct {
        fn rebuildDue(gs: *GameState) !void {
            try atHome(gs);
            const uid = gs.units.keys()[0];
            for (gs.unit(uid).?.slots.items) |*s| if (s.class == .structure) {
                s.condition = .destroyed;
                break;
            };
            gs.unit(uid).?.status = .repairing;
            try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .depot_repair, .unit = uid, .duration_days = 5, .queued_day = 0, .started_day = 0, .done_day = gs.clock.day_index + 1 });
        }
    };
    _ = try ownerAgreesWithCommand(8114, S.rebuildDue);
    // The repair roll decides the outcome; walk seeds until both happen.
    var finished = false;
    var sent_back = false;
    var seed: u64 = 8200;
    while (!(finished and sent_back) and seed < 8400) : (seed += 1) {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        try S.rebuildDue(&gs);
        const r = try commands.execute(&gs, .{ .advance_until_stop = 1 });
        if (gs.bay_jobs.items.len == 0) {
            finished = true;
            try std.testing.expectEqual(.bay_job, r.stopped);
        } else {
            sent_back = true;
            try std.testing.expect(r.stopped != .bay_job);
        }
    }
    try std.testing.expect(finished and sent_back);
}

test "advanceStop: artillery depot repair is structural work; fabrication is a notice" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8115 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .artillery_depot_repair, .artillery = @enumFromInt(7), .duration_days = 3, .queued_day = 0 });
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .fabrication, .item_key = "mlas", .duration_days = 3, .queued_day = 0 });
    const watch = try watchDay(arena.allocator(), &gs);
    // The fabrication leaves the bench: a notice, no stop.
    const fab = gs.bay_jobs.pop().?;
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    // The artillery rebuild leaves it: a stop.
    try gs.bay_jobs.append(gs.allocator(), fab);
    _ = gs.bay_jobs.orderedRemove(0);
    try std.testing.expectEqual(@as(?StopReason, .bay_job), reasonOf(advanceStop(&gs, &watch)));
    // Inside a contract the same completion is a notice.
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{ .id = @enumFromInt(1), .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .active, .assigned_company = firstCompany(&gs) });
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
}

test "advanceStop: a merc company's depot job finishing in its base bay never stops the player, and nothing coming ignores it" {
    // docs/p5d-conflict-world-design.md R8 (player isolation).
    const rivals = @import("rivals.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8117 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const company = gs.merc_companies.keys()[0];
    const npc = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, company)) break u.id;
    } else return error.TestUnexpectedResult;
    const quiet = nothingComing(&gs);
    gs.unit(npc).?.status = .repairing;
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = rivals.mercCompanyBaseHq(&gs, company).?, .kind = .depot_repair, .unit = npc, .duration_days = 5, .queued_day = 0, .started_day = 0, .done_day = gs.clock.day_index + 1 });
    try std.testing.expect(quiet);
    try std.testing.expect(nothingComing(&gs));
    const watch = try watchDay(arena.allocator(), &gs);
    try std.testing.expectEqual(@as(usize, 0), watch.structural.len);
    // The NPC rebuild leaves the bench: no stop.
    _ = gs.bay_jobs.pop().?;
    try std.testing.expect(reasonOf(advanceStop(&gs, &watch)) != .bay_job);
    // The player's own job is still coming.
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .fabrication, .item_key = "comp_arm", .duration_days = 3, .queued_day = 0 });
    try std.testing.expect(!nothingComing(&gs));
}

test "advanceStop: a construction project that lands stops between contracts" {
    const S = struct {
        fn building(gs: *GameState) !void {
            try atHome(gs);
            try gs.hqs.getPtr(gs.seat()).?.projects.append(gs.allocator(), .{ .kind = .facility_upgrade, .facility = .warehouse, .target_level = 2, .started_day = 0, .paperwork_done_day = 0, .construction_done_day = gs.clock.day_index + 1, .cost = 0 });
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .project), try ownerAgreesWithCommand(8116, S.building));
}

test "advanceStop: a rare hull new to a merc company's board never stops the player" {
    // docs/p5d-conflict-world-design.md R6b-D3 (player isolation).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8117 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const watch = try watchDay(arena.allocator(), &gs);
    const npc_hq = @import("rivals.zig").mercCompanyBaseHq(&gs, gs.merc_companies.keys()[0]).?;
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "AS7-D", .rarity = .very_rare, .price = 1, .hq = npc_hq, .listed_day = gs.clock.day_index, .expires_day = 400 });
    gs.next_listing_id += 1;
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    // The same hull new to the player's seat board stops.
    var twin = gs.market_listings.items[gs.market_listings.items.len - 1];
    twin.id = @enumFromInt(gs.next_listing_id);
    twin.hq = gs.seat();
    try gs.market_listings.append(gs.allocator(), twin);
    gs.next_listing_id += 1;
    try std.testing.expectEqual(@as(?StopReason, .listing), reasonOf(advanceStop(&gs, &watch)));
}

test "advanceStop: a rare hull new to an HQ board stops; a common one or one already listed does not" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8117 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const old: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = old, .kind = .unit, .item_key = "AS7-D", .rarity = .very_rare, .price = 1, .hq = gs.seat(), .listed_day = 0, .expires_day = 400 });
    gs.next_listing_id += 1;
    const watch = try watchDay(arena.allocator(), &gs);
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hq = gs.seat(), .listed_day = gs.clock.day_index, .expires_day = 400 });
    gs.next_listing_id += 1;
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "AS7-D", .rarity = .rare, .price = 1, .hq = gs.seat(), .listed_day = gs.clock.day_index, .expires_day = 400 });
    gs.next_listing_id += 1;
    try std.testing.expectEqual(@as(?StopReason, .listing), reasonOf(advanceStop(&gs, &watch)));
}

test "advanceStop: positions new to a board stop between contracts; none new, or new inside a contract, do not" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8124 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(gs.contract_offers.items.len > 0);
    const watch = try watchDay(arena.allocator(), &gs);
    // The offers already on the board were seen.
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    var posted = gs.contract_offers.items[0];
    posted.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contract_offers.append(gs.allocator(), posted);
    try std.testing.expectEqual(@as(?StopReason, .positions_posted), reasonOf(advanceStop(&gs, &watch)));
    // Inside a contract a new position is a notice.
    try gs.contracts.put(gs.allocator(), @enumFromInt(9_999), .{ .id = @enumFromInt(9_999), .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .active, .assigned_company = firstCompany(&gs) });
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
}

test "advance_until_stop: a defender's positions posting on their discovery day stop the command, as the owner names" {
    const S = struct {
        fn discovered(gs: *GameState) !void {
            try atHome(gs);
            // A conflict whose defender learns of it tomorrow.
            _ = try @import("contract_market.zig").worldForTest(gs);
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .positions_posted), try ownerAgreesWithCommand(8125, S.discovered));
}

test "advanceStop: recovery is judged by identity — a postponed recovery is no stop, a masked one still is" {
    const S = struct {
        fn patient(gs: *GameState, heal_day: u32, priority: u8) !types.PersonId {
            const pid = try gs.hirePerson("Hurt", "Pilot", .mekwarrior);
            const p = gs.person(pid).?;
            p.status = .wounded;
            p.medbay_admitted = true;
            p.wound_heal_day = heal_day;
            p.medbay_priority = priority;
            return pid;
        }
        fn due(gs: *GameState) !void {
            try atHome(gs);
            _ = try patient(gs, gs.clock.day_index + 1, 0);
        }
        /// The due patient waits: every bed holds a higher-priority patient.
        fn noBed(gs: *GameState) !void {
            try atHome(gs);
            for (0..medical.homeBedCapacity(gs, gs.seat())) |_| _ = try patient(gs, gs.clock.day_index + 30, 3);
            _ = try patient(gs, gs.clock.day_index + 1, 0);
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .personnel), try ownerAgreesWithCommand(8118, S.due));
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8118, S.noBed));

    // A recovery on the day someone else is wounded leaves the wounded count
    // unchanged; the transition still stops. So does a retirement.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8119 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const healing = try S.patient(&gs, gs.clock.day_index + 1, 0);
    const hurt = try gs.hirePerson("Bay", "Tech", .tech_mek);
    const leaving = try gs.hirePerson("Old", "Hand", .tech_mek);
    const watch = try watchDay(arena.allocator(), &gs);
    gs.person(healing).?.status = .active;
    gs.person(hurt).?.status = .wounded;
    try std.testing.expectEqual(@as(?StopReason, .personnel), reasonOf(advanceStop(&gs, &watch)));
    gs.person(healing).?.status = .wounded;
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    gs.person(leaving).?.status = .retired;
    try std.testing.expectEqual(@as(?StopReason, .personnel), reasonOf(advanceStop(&gs, &watch)));
}

test "advanceStop: decisions — one queued by the day stops, one defaulting tomorrow stops before the day" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8120 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ask: @import("../domain/events.zig").Event = .{
        .day = gs.clock.day_index,
        .kind = .off_contract_request,
        .options = &.{ .{ .label = "accept", .effects = &.{} }, .{ .label = "decline", .effects = &.{} } },
        .default_choice = 1,
        .deadline_day = gs.clock.day_index + 5,
    };
    // Already in the inbox before the day, not due: no stop.
    try gs.event_queue.push(gs.allocator(), ask);
    const watch = try watchDay(arena.allocator(), &gs);
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, &watch));
    try std.testing.expectEqual(@as(?Stop, null), advanceStop(&gs, null));
    // Queued during the day: a stop.
    try gs.event_queue.push(gs.allocator(), ask);
    try std.testing.expectEqual(@as(?StopReason, .decision_due), reasonOf(advanceStop(&gs, &watch)));
    // Defaulting tomorrow: a stop before the day runs, as well as after it.
    gs.event_queue.pending.items[0].deadline_day = gs.clock.day_index + 1;
    try std.testing.expectEqual(@as(?StopReason, .decision_due), reasonOf(advanceStop(&gs, null)));
    try std.testing.expect(decisionDefaultsBy(&gs, gs.clock.day_index + 1));
    try std.testing.expect(!decisionDefaultsBy(&gs, gs.clock.day_index));
}

test "advanceStop: on one day the earlier StopReason wins" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8121 });
    defer gs.deinit();
    try atHome(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try courierLands(&gs);
    try gs.hqs.getPtr(gs.seat()).?.projects.append(gs.allocator(), .{ .kind = .facility_upgrade, .facility = .warehouse, .target_level = 2, .started_day = 0, .paperwork_done_day = 0, .construction_done_day = 99, .cost = 0 });
    const watch = try watchDay(arena.allocator(), &gs);
    gs.hqs.getPtr(gs.seat()).?.projects.clearRetainingCapacity();
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "AS7-D", .rarity = .rare, .price = 1, .hq = gs.seat(), .listed_day = gs.clock.day_index, .expires_day = 400 });
    // A courier, a finished project and a rare hull on one day: the arrival.
    try std.testing.expectEqual(@as(?StopReason, .arrival), reasonOf(advanceStop(&gs, &watch)));
    // A decision queued the same day outranks them all.
    try gs.event_queue.push(gs.allocator(), .{ .day = gs.clock.day_index, .kind = .off_contract_request, .options = &.{.{ .label = "ok", .effects = &.{} }}, .deadline_day = gs.clock.day_index + 5 });
    try std.testing.expectEqual(@as(?StopReason, .decision_due), reasonOf(advanceStop(&gs, &watch)));
}

test "a threat discovered on a payday stops as the threat, and an employer's breach notice the same day outranks it" {
    // ARCH §6 "The stop model"; docs/p5d-conflict-world-design.md decision
    // Q6: `threat_discovered` after `employer_notice`, before `payday`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93601 });
    defer gs.deinit();
    const t = try politics.threatenedGarrisonForTest(&gs);
    const discovery = gs.conflicts.get(t.child).?.discovery_day;
    gs.clock.day_index = discovery;
    gs.clock.date = .{ .year = 3025, .month = 4, .day = 1 };
    try std.testing.expect(gs.clock.date.isPayday());
    const watch = try watchDay(arena.allocator(), &gs);
    const stop = advanceStop(&gs, &watch).?;
    try std.testing.expectEqual(StopReason.threat_discovered, stop.reason);
    try std.testing.expectEqual(t.contract, stop.contract);
    // The day before, or for a contract that no longer holds the position,
    // the payday stops instead.
    gs.contracts.getPtr(t.contract).?.status = .completed;
    try std.testing.expectEqual(@as(?StopReason, .payday), reasonOf(advanceStop(&gs, &watch)));
    gs.contracts.getPtr(t.contract).?.status = .active;
    gs.clock.day_index = discovery - 1;
    try std.testing.expectEqual(@as(?StopReason, .payday), reasonOf(advanceStop(&gs, &watch)));
    // The employer's notice served today outranks the threat.
    gs.clock.day_index = discovery;
    gs.contracts.getPtr(t.contract).?.ineffective_since = discovery;
    try std.testing.expect(contract_control.breachNoticeServed(gs.contracts.getPtr(t.contract).?, discovery));
    try std.testing.expectEqual(@as(?StopReason, .employer_notice), reasonOf(advanceStop(&gs, &watch)));
}

/// A hull of `rarity`, already numbered, that the board releases tomorrow.
fn hullReleased(gs: *GameState, rarity: types.Rarity) !void {
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "AS7-D", .rarity = rarity, .price = 1, .hq = gs.seat(), .listed_day = gs.clock.day_index, .available_after = gs.clock.day_index + 1, .expires_day = 400 });
    gs.next_listing_id += 1;
}

fn projectLands(gs: *GameState) !void {
    try gs.hqs.getPtr(gs.seat()).?.projects.append(gs.allocator(), .{ .kind = .facility_upgrade, .facility = .warehouse, .target_level = 2, .started_day = 0, .paperwork_done_day = 0, .construction_done_day = gs.clock.day_index + 1, .cost = 0 });
}

test "advance_until_stop: a rare hull released to an HQ board stops the command; a common one does not" {
    const S = struct {
        fn rare(gs: *GameState) !void {
            try atHome(gs);
            try hullReleased(gs, .rare);
        }
        fn common(gs: *GameState) !void {
            try atHome(gs);
            try hullReleased(gs, .common);
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .listing), try ownerAgreesWithCommand(8122, S.rare));
    try std.testing.expectEqual(@as(?StopReason, null), try ownerAgreesWithCommand(8122, S.common));
}

test "advance_until_stop: on one day the command reports the earlier StopReason" {
    const S = struct {
        /// A courier, a project and a rare hull all land in the one tick.
        fn together(gs: *GameState) !void {
            try atHome(gs);
            try courierLands(gs);
            try projectLands(gs);
            try hullReleased(gs, .rare);
        }
        /// The same day, with a decision whose deadline is the day after.
        fn withDecision(gs: *GameState) !void {
            try together(gs);
            try gs.event_queue.push(gs.allocator(), .{ .day = gs.clock.day_index, .kind = .off_contract_request, .options = &.{.{ .label = "ok", .effects = &.{} }}, .deadline_day = gs.clock.day_index + 2 });
        }
        fn withoutCourier(gs: *GameState) !void {
            try atHome(gs);
            try projectLands(gs);
            try hullReleased(gs, .rare);
        }
    };
    try std.testing.expectEqual(@as(?StopReason, .arrival), try ownerAgreesWithCommand(8123, S.together));
    try std.testing.expectEqual(@as(?StopReason, .decision_due), try ownerAgreesWithCommand(8123, S.withDecision));
    try std.testing.expectEqual(@as(?StopReason, .project), try ownerAgreesWithCommand(8123, S.withoutCourier));
}

test "advance_until_stop: an artillery depot rebuild that finishes in the tick stops; one sent back does not" {
    const commands = @import("commands.zig");
    const S = struct {
        /// Between contracts on day 1: a detached formation's wrecked
        /// chassis on the home bay through `repair_artillery`, due tomorrow.
        fn rebuildDue(gs: *GameState) !void {
            const id = try @import("artillery_operations.zig").fixtureForTest(gs, false);
            const hq = gs.hqs.getPtr(gs.seat()).?;
            hq.staff_assigned = hq.staffRequired().total();
            try @import("artillery_service.zig").prepareRepairableForTest(gs, id, gs.seat());
            try @import("tick.zig").advanceDay(gs);
            _ = try commands.execute(gs, .{ .repair_artillery = id });
            const job = &gs.bay_jobs.items[gs.bay_jobs.items.len - 1];
            job.started_day = gs.clock.day_index;
            job.done_day = gs.clock.day_index + 1;
        }
    };
    _ = try ownerAgreesWithCommand(8124, S.rebuildDue);
    // The repair roll decides the outcome; walk seeds until both happen.
    var finished = false;
    var sent_back = false;
    var seed: u64 = 8300;
    while (!(finished and sent_back) and seed < 8500) : (seed += 1) {
        var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer gs.deinit();
        try S.rebuildDue(&gs);
        const r = try commands.execute(&gs, .{ .advance_until_stop = 1 });
        if (gs.bay_jobs.items.len == 0) {
            finished = true;
            try std.testing.expectEqual(.bay_job, r.stopped);
        } else {
            sent_back = true;
            try std.testing.expect(r.stopped != .bay_job);
        }
    }
    try std.testing.expect(finished and sent_back);
}
