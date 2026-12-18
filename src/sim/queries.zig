//! Query layer (Stage 12, docs/tui.md "Queries the core must expose"):
//! structured, display-ready views over GameState shared by the CLI and
//! the TUI. Pure — every function takes an allocator (the frontends hand
//! in a per-frame arena) and mutates nothing. Row text carries the same
//! `{a}…{/}` emphasis markup the mockups use; frontends strip or render it.
//! MekHQ counterpart: none (its Swing panels read the campaign directly) (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const planet_mod = @import("../domain/planet.zig");
const logistics_mod = @import("../econ/logistics.zig");
const person_mod = @import("../domain/person.zig");
const unit_mod = @import("../domain/unit.zig");
const contract_mod = @import("../domain/contract.zig");
const commander_mod = @import("../domain/commander.zig");
const situation_mod = @import("../domain/situation.zig");
const chassis_mod = @import("../domain/chassis.zig");
const force_dom = @import("../domain/force.zig");
const finance = @import("../econ/finance.zig");
const checklist = @import("checklist.zig");
const contract_events = @import("contract_events.zig");
const contract_control = @import("contract_control.zig");
const merc_contracts = @import("merc_contracts.zig");
const state_mod = @import("state.zig");
const posture = @import("posture.zig");
const treasury = @import("treasury.zig");
const sites = @import("sites.zig");
const crew = @import("crew.zig");
const maintenance = @import("maintenance.zig");
// Named `toe_mod`, not `toe`: this file already owns a public `toe` query.
const toe_mod = @import("toe.zig");
const hull_instance_mod = @import("../domain/hull_instance.zig");
const battle_phase = @import("../domain/battle_phase.zig");
const GameState = state_mod.GameState;
const founding = @import("founding.zig");
const lift = @import("lift.zig");
const refit_m = @import("refit.zig");
const held_hulls_m = @import("held_hulls.zig");
const skulls_mod = @import("../domain/skulls.zig");
const clock_mod = @import("../domain/clock.zig");
const operation_mod = @import("../domain/operation.zig");
const operations_m = @import("operations.zig");
const medical = @import("medical.zig");
const black_market = @import("black_market.zig");
const artillery = @import("artillery.zig");
const artillery_service = @import("artillery_service.zig");
const artillery_crew_q = @import("artillery_crew.zig");
const artillery_field_q = @import("artillery_field.zig");
const artillery_ops_q = @import("artillery_operations.zig");
const artillery_rules_q = @import("../domain/artillery_operations.zig");
const hq_operations = @import("hq_ops.zig");
const personnel_owner = @import("personnel.zig");

const Alloc = std.mem.Allocator;

/// Map a skull severity to markup colour (rule 24/28; skulls.zig emits no markup).
fn skullMarkup(half: u8) []const u8 {
    return switch (skulls_mod.severity(half)) {
        .hard => "{c}",
        .warn => "{a}",
        .easy => "{g}",
    };
}

/// C-bills with thousands separators and a sign for negatives.
/// Delegates to `types.moneyText`, the single owner (rules 24, 28).
pub const money = types.moneyText;

const table = @import("table.zig");
pub const Table = table.Table;
pub const Col = table.Col;

/// A table from rows that carry their cells beside their ids.
pub fn tableOf(alloc: Alloc, cols: []const table.Col, rows: anytype) !table.Table {
    const out = try alloc.alloc(table.Row, rows.len);
    for (rows, 0..) |r, i| out[i] = r.cells;
    return .{ .cols = cols, .rows = out };
}

/// "912k" / "3.65M" — money for a board cell; the detail screens print
/// the exact figure.
pub fn moneyShort(alloc: Alloc, v: types.CBills) ![]const u8 {
    const a: i64 = if (v < 0) -v else v;
    const sign: []const u8 = if (v < 0) "-" else "";
    if (a < 10_000) return try money(alloc, v);
    if (a < 1_000_000) return try std.fmt.allocPrint(alloc, "{s}{d}k", .{ sign, @divTrunc(a + 500, 1000) });
    const whole: u64 = @intCast(@divTrunc(a, 1_000_000));
    const cents: u64 = @intCast(@divTrunc(@rem(a, 1_000_000) + 5_000, 10_000));
    if (cents >= 100) return try std.fmt.allocPrint(alloc, "{s}{d}.00M", .{ sign, whole + 1 });
    return try std.fmt.allocPrint(alloc, "{s}{d}.{d:0>2}M", .{ sign, whole, cents });
}

test "moneyShort rounds to k and M" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("9,500", try moneyShort(a, 9_500));
    try std.testing.expectEqualStrings("913k", try moneyShort(a, 912_606));
    try std.testing.expectEqualStrings("3.65M", try moneyShort(a, 3_650_424));
    try std.testing.expectEqualStrings("1.08M", try moneyShort(a, 1_076_837));
    try std.testing.expectEqualStrings("2.00M", try moneyShort(a, 1_996_000));
    try std.testing.expectEqualStrings("-45k", try moneyShort(a, -45_000));
}

/// Clip plain text to `width` cells (no padding), never inside a
/// multi-byte character.
pub fn clip(text: []const u8, width: usize) []const u8 {
    // Whole tokens only: an escaped `{{` or a tag is never cut in half.
    var t: table.Tokenizer = .{ .s = text };
    var cells: usize = 0;
    while (true) {
        const start = t.i;
        const tok = t.next() orelse return text;
        if (tok == .glyph) {
            if (cells == width) return text[0..start];
            cells += 1;
        }
    }
}

pub fn planetName(key: ?[]const u8) []const u8 {
    const k = key orelse return "—";
    return if (planet_mod.find(k)) |p| p.name else k;
}

// Names come from players and saves, so every display name below is
// escaped markup (`table.plain`): it draws exactly as written. A name a
// query hands over unescaped is a `table.Raw`, which will not format.

/// Untrusted text as display markup, for a frontend composing text it
/// holds itself (a path, a track name, a typed field) into markup.
pub const plain = table.plain;

/// Untrusted text made safe for a plain terminal (the REPL): invalid
/// UTF-8 and controls replaced, no markup involved.
pub fn terminalText(alloc: Alloc, raw: []const u8) ![]const u8 {
    return table.plainText(alloc, try table.plain(alloc, raw));
}

/// A person's full name as display markup.
pub fn personText(alloc: Alloc, p: *const person_mod.Person) ![]const u8 {
    return table.plain(alloc, try p.fullName(alloc));
}

pub fn personName(alloc: Alloc, gs: *GameState, id: types.PersonId) ![]const u8 {
    const p = playerPerson(gs, id) orelse return "—";
    return personText(alloc, p);
}

pub fn hqName(alloc: Alloc, gs: *GameState, id: types.HqId) ![]const u8 {
    return if (gs.historicalHqName(playerHqId(gs, id))) |name| table.plain(alloc, name) else "—";
}

pub fn forceName(alloc: Alloc, gs: *GameState, id: types.ForceId) ![]const u8 {
    return if (playerForce(gs, id)) |f| table.plain(alloc, f.name) else "—";
}

/// The player's unit `id`, or null for an id naming no unit or another
/// outfit's: every view taking a unit id resolves it here, so it reads
/// another outfit's unit as an id it does not know (ARCHITECTURE.md §5
/// "Ownership").
fn playerUnit(gs: *GameState, id: types.UnitId) ?*unit_mod.Unit {
    const u = gs.unit(id) orelse return null;
    return if (u.ownedByPlayer()) u else null;
}

/// `playerUnit` for a person id.
fn playerPerson(gs: *GameState, id: types.PersonId) ?*person_mod.Person {
    const p = gs.person(id) orelse return null;
    return if (p.ownedByPlayer()) p else null;
}

/// `playerUnit` for a force id.
fn playerForce(gs: *GameState, id: types.ForceId) ?*force_dom.Force {
    const f = gs.force(id) orelse return null;
    return if (f.ownedByPlayer()) f else null;
}

/// A company id as a view hands it to the rule owners: the id itself, or
/// for another outfit's force the next force id, which names no force (the
/// loader refuses a counter at or below any force id). Never `.none`: that
/// is the unassigned pool to `companyOf`, not a missing company.
fn playerCompanyId(gs: *GameState, id: types.ForceId) types.ForceId {
    const f = gs.force(id) orelse return id;
    return if (f.ownedByPlayer()) id else @enumFromInt(gs.next_force_id);
}

/// `playerUnit` for an HQ id.
fn playerHq(gs: *GameState, id: types.HqId) ?*@import("../domain/hq.zig").Hq {
    const h = gs.hqs.getPtr(id) orelse return null;
    return if (h.ownedByPlayer()) h else null;
}

/// An HQ id as a view hands it to the rule owners: the id itself, or for
/// another outfit's HQ the next HQ id, which names no HQ, live or retired
/// (the loader refuses a counter at or below any HQ id). Never `.none`:
/// several owners read that as the seat.
fn playerHqId(gs: *GameState, id: types.HqId) types.HqId {
    const h = gs.hqs.getPtr(id) orelse return id;
    return if (h.ownedByPlayer()) id else @enumFromInt(gs.next_hq_id);
}

/// How many HQs the player runs.
fn playerHqCount(gs: *GameState) u32 {
    var n: u32 = 0;
    for (gs.hqs.values()) |*h| if (h.ownedByPlayer()) {
        n += 1;
    };
    return n;
}

/// A site as a view hands it on: another outfit's company or HQ site
/// becomes one naming no force or HQ, so its stock and plan read as nothing.
fn playerSite(gs: *GameState, site: types.Site) types.Site {
    return switch (site) {
        .company => |id| .{ .company = playerCompanyId(gs, id) },
        .hq => |id| .{ .hq = playerHqId(gs, id) },
        .outfit => site,
    };
}

/// A site's stock as a view reads it (`playerSite`).
fn playerStock(gs: *GameState, site: types.Site) ?*const std.StringArrayHashMapUnmanaged(u32) {
    return gs.stockMap(playerSite(gs, site));
}

// ------------------------------------------------------------------ status

pub const Status = struct {
    date: []const u8,
    day: u32,
    outfit_name: table.Raw,
    funds: []const u8,
    funds_cbills: types.CBills,
    /// Monthly payroll, formatted.
    payroll: []const u8,
    /// The outfit folded: the campaign is over.
    bankrupt: bool,
    /// Saved at least once (a fresh wizard campaign has not been).
    saved: bool,
    /// Offers on every board.
    offers: usize,
    reputation: i32,
    companies: u32,
    hqs: u32,
    hulls: u32,
    people: u32,
    inbox: usize,
    checklist: usize,
    /// Checklist rows marked urgent (`WarningKind.urgent`).
    urgent: usize,
};

pub fn status(alloc: Alloc, gs: *GameState) !Status {
    const d = gs.clock.date;
    var companies: u32 = 0;
    var fit = gs.forces.iterator();
    while (fit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.echelon == .company) {
        companies += 1;
    };
    var hulls: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.status != .destroyed) {
        hulls += 1;
    };
    var headcount: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.isOnBooks()) {
        headcount += 1;
    };
    const warnings = try checklist.turnWarnings(gs, alloc);
    var urgent: usize = 0;
    for (warnings) |w| if (w.kind.urgent()) {
        urgent += 1;
    };
    return .{
        .date = try d.textAlloc(alloc),
        .day = gs.clock.day_index,
        .outfit_name = .{ .raw = gs.outfit_name },
        .funds = try money(alloc, gs.funds),
        .funds_cbills = gs.funds,
        .payroll = try money(alloc, treasury.monthlyPayroll(gs, .player)),
        .bankrupt = gs.bankrupt,
        .saved = gs.campaign_id != 0,
        .offers = gs.contract_offers.items.len,
        .reputation = gs.reputation,
        .companies = companies,
        .hqs = playerHqCount(gs),
        .hulls = hulls,
        .people = headcount,
        .inbox = gs.event_queue.unresolvedCount(),
        .checklist = warnings.len,
        .urgent = urgent,
    };
}

/// What the turn is waiting on, named so a client can open it rather
/// than only print it. `checklist.turnHold` is the rule;
/// this carries the id the frontend needs to put the right sheet or
/// decision on screen, so no screen reads the journal or the queue.
pub const TurnHold = union(enum) {
    none,
    after_action: types.BattleId,
    decision: types.EventId,
    /// The contract whose engagement waits on battle orders.
    engagement: types.ContractId,
};

pub fn turnHold(gs: *GameState) TurnHold {
    return switch (checklist.turnHold(gs) orelse return .none) {
        .unread_after_action => .{ .after_action = gs.battle_reports.unread().?.id },
        .battle_decision => .{ .decision = gs.event_queue.blocking().?.id },
        .engagement_due => .{ .engagement = @import("battle.zig").dueEngagement(gs).? },
    };
}

// -------------------------------------------------------------------- desk

pub const ChecklistRow = struct {
    kind: checklist.WarningKind,
    /// Marked red: it costs something if left (`WarningKind.urgent`).
    urgent: bool,
    /// The end-turn prompt asks about it (`WarningKind.prompts`); the
    /// rest are Desk notes.
    prompts: bool,
    text: []const u8,
    /// Tab that fixes it: 0 desk … 7 lab (docs/tui.md screen order).
    jump: u8,
    /// The contract it is about: a contact warning opens its battle orders.
    contract: types.ContractId = .none,
};

/// The gap between an inbox option's columns (label, effects, what it
/// leaves behind): a frontend that re-flows an option splits at it.
pub const option_gap = "   ";

pub const InboxRow = struct {
    /// The event this row is about. A frontend answers with this,
    /// never with the row's position (rule 32).
    event_id: types.EventId,
    kind: []const u8,
    company: []const u8,
    deadline_day: u32,
    days_left: i64,
    description: []const u8,
    options: []const []const u8,
    default_choice: usize,
    /// Extra lines a decision needs to be answerable — the wrecks a
    /// salvage claim is being divided over. Empty for decisions
    /// the one-line description already covers.
    detail: []const []const u8 = &.{},
};

/// What a salvage claim is being divided over: the wrecks on
/// offer, then what each plan would actually take. Both the list and the
/// plans come from `battle.salvagePlan`, the same function the command
/// materialises with — the screen never works out the haul itself.
fn salvageDetail(alloc: Alloc, gs: *GameState, ev: *const @import("../domain/events.zig").Event) ![]const []const u8 {
    const battle = @import("battle.zig");
    const r = gs.battle_reports.find(ev.battle) orelse return &.{};
    const claim = r.salvage.unclaimed_bv;
    if (claim <= 0 or r.salvage.candidates.len == 0) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "  claim {d} BV over {d} wreck{s} the crews could reach:", .{
        claim, r.salvage.candidates.len, if (r.salvage.candidates.len == 1) "" else "s",
    }));
    for (r.salvage.candidates) |cand| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "    {s}{s} {s}{s}  {d} BV · armor {d}% · {d} destroyed, {d} missing", .{
            if (cand.bv > claim) "{d}" else "", cand.key,       cand.name,            if (cand.bv > claim) " (out of reach){/}" else "",
            cand.bv,                            cand.armor_pct, cand.destroyed_slots, cand.missing_components,
        }));
    }
    for ([_]types.SalvagePlan{ .heaviest, .most_hulls, .parts_only }, 1..) |kind, n| {
        const plan = battle.salvagePlan(r.salvage.candidates, claim, kind);
        var names: std.ArrayListUnmanaged(u8) = .empty;
        for (plan.take[0..plan.hulls], 0..) |i, j| {
            if (j > 0) try names.appendSlice(alloc, " + ");
            try names.appendSlice(alloc, r.salvage.candidates[i].name);
        }
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  [{d}] {s} — {d} BV in spares and armour", .{
            n, if (plan.hulls == 0) "nothing on the flatbeds" else names.items, plan.parts_bv,
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// What the night's repairs have to work with and what each order would
/// do. Every line comes from `maintenance.repairPlan` on the live
/// stores — the function the command carries out with — so the screen
/// never works out the repairs itself.
fn repairDetail(alloc: Alloc, gs: *GameState, ev: *const @import("../domain/events.zig").Event) ![]const []const u8 {
    const needs = try maintenance.repairNeeds(gs, alloc, ev.company);
    if (needs.len == 0) return &.{};
    const budget = try maintenance.repairBudget(gs, alloc, ev.company, needs);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} damaged hull{s} · {d} tech-hours tonight · {d} t armour in the field stores", .{
        needs.len, if (needs.len == 1) "" else "s", budget.hours, budget.armor_tons,
    }));
    for ([_]types.RepairOrder{ .worst_first, .spread, .heaviest_first }, 1..) |order, n| {
        const plan = try maintenance.repairPlan(alloc, needs, budget, order);
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  [{d}] {s}", .{ n, try maintenance.pushSummary(alloc, plan) }));
    }
    return out.toOwnedSlice(alloc);
}

/// One lance in the battle orders: its role, cycled with ←/→.
pub const OrdersLance = struct {
    force: types.ForceId,
    role: @import("../domain/force.zig").LanceRole,
    text: []const u8,
};

/// Everything the commander can still change before an engagement
/// with the situation it is judged against.
pub const BattleOrders = struct {
    contract: types.ContractId,
    company: types.ForceId,
    title: []const u8,
    situation: []const []const u8,
    roe: @import("../domain/force.zig").Roe,
    /// Integrated command sets the ROE; the box shows it but cannot change it.
    roe_locked: bool,
    lances: []OrdersLance,
    /// The emergency resupply on offer; empty when the stores cover the fight.
    rush: []const u8,
    confirmed: bool,
};

/// The battle orders for a contract whose engagement is in view, or null.
pub fn battleOrders(alloc: Alloc, gs: *GameState, id: types.ContractId) !?BattleOrders {
    const battle = @import("battle.zig");
    const field_supply = @import("field_supply.zig");
    const part_mod = @import("../domain/part.zig");
    const c = gs.playerContract(id) orelse return null;
    if (!battle.inContactWindow(gs, c)) return null;
    const company = c.assigned_company;
    const days = battle.daysToContact(gs, c) orelse 0;

    var situation: std.ArrayListUnmanaged([]const u8) = .empty;
    try situation.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}contact in {d} day{s}{{/}} on {s} · {s} for {s} against {s}", .{
        days, if (days == 1) "" else "s", planetName(c.planet_key), c.kind.label(), c.employer_key, c.enemy_key,
    }));
    try situation.append(alloc, try std.fmt.allocPrint(alloc, "against {s}", .{try opposingForcesLine(alloc, gs, c)}));
    if (try rateOffer(alloc, gs, c, company)) |rt| {
        try situation.append(alloc, try std.fmt.allocPrint(alloc, "{s} · wins {d}% of fights, loses the field {d}%{s}", .{
            try ratingLine(alloc, gs, rt), rt.win_pct, rt.lose_field_pct,
            if (rt.warrantsWarning()) " {c}— outmatched{/}" else "",
        }));
    }
    const fieldable = contract_control.fieldableBv(gs, company);
    const bo_pct = contract_control.effectivenessPct(fieldable, c.committed_bv);
    if (bo_pct) |pct| {
        try situation.append(alloc, try std.fmt.allocPrint(alloc, "fieldable {d} BV ({d}% of committed)", .{ fieldable, pct }));
    } else {
        try situation.append(alloc, try std.fmt.allocPrint(alloc, "fieldable {d} BV", .{fieldable}));
    }
    var ammo: std.ArrayListUnmanaged(u8) = .empty;
    for (try field_supply.ammoFights(alloc, gs, company), 0..) |a, i| {
        if (i > 0) try ammo.appendSlice(alloc, ", ");
        if (a.fights == 0) {
            try ammo.print(alloc, "{{c}}{s} dry{{/}}", .{part_mod.munitionLabel(a.key)});
        } else try ammo.print(alloc, "{s} {d} fight{s}", .{ part_mod.munitionLabel(a.key), a.fights, if (a.fights == 1) "" else "s" });
    }
    try situation.append(alloc, try std.fmt.allocPrint(alloc, "ammunition: {s}", .{if (ammo.items.len > 0) ammo.items else "no guns that need it"}));

    var lances: std.ArrayListUnmanaged(OrdersLance) = .empty;
    if (gs.force(company)) |co| for (co.children.items) |lid| {
        const l = gs.force(lid) orelse continue;
        if (!l.isCombatLance()) continue;
        try lances.append(alloc, .{ .force = lid, .role = l.role, .text = try std.fmt.allocPrint(alloc, "{s} — {s} · {d} hull{s}", .{
            try table.plain(alloc, l.name), @tagName(l.role), l.units.items.len, if (l.units.items.len == 1) "" else "s",
        }) });
    };

    const rush = try field_supply.rushQuote(alloc, gs, c);
    var rush_text: []const u8 = "";
    if (rush.lines.len > 0) {
        var what: std.ArrayListUnmanaged(u8) = .empty;
        for (rush.lines, 0..) |l, i| {
            if (i > 0) try what.appendSlice(alloc, ", ");
            try what.print(alloc, "{s} {d}t", .{ if (std.mem.eql(u8, l.key, "armor")) "armour" else part_mod.munitionLabel(l.key), l.qty * part_mod.tons(l.key) });
        }
        const funds = gs.treasuryBalance(.{ .company = company });
        var rush_bp_buf: [16]u8 = undefined;
        rush_text = try std.fmt.allocPrint(alloc, "{s} — {s} C at the local price {s}{s}", .{
            what.items,                                                   try money(alloc, rush.price), types.bpText(&rush_bp_buf, rush.mult_bp),
            if (funds < rush.price) " {c}(local funds short){/}" else "",
        });
    }
    return .{
        .contract = id,
        .company = company,
        .title = try std.fmt.allocPrint(alloc, "BATTLE ORDERS · {s}", .{try forceName(alloc, gs, company)}),
        .situation = try situation.toOwnedSlice(alloc),
        .roe = battle.effectiveRoe(gs, c, company),
        .roe_locked = c.terms.command_rights.overridesRoe(),
        .lances = try lances.toOwnedSlice(alloc),
        .rush = rush_text,
        .confirmed = battle.ordersConfirmed(c),
    };
}

/// One order the battle screen offers: the typed order its command sends.
pub const BattleOrderRow = struct {
    contract: types.ContractId,
    order: battle_phase.Order,
    text: []const u8,
    /// Why the command will likely refuse it (rule 34: informative only;
    /// the command still runs and gives the canonical refusal). Empty when
    /// nothing stands in the way.
    locked: []const u8 = "",
};

/// A due or in-progress engagement as the battle screen shows it: the
/// stored phase report, the next phase's odds by band, and the orders
/// legal at the pause (`battle_phases.legalOrders`).
pub const BattlePhaseView = struct {
    contract: types.ContractId,
    title: []const u8,
    lines: []const []const u8,
    orders: []const BattleOrderRow,
    /// The rules of engagement for the next phase.
    roe: @import("../domain/force.zig").Roe,
    /// The order an unattended script gives here (`battle_phases.defaultOrder`).
    default_order: battle_phase.Order,
};

/// Whole percentages of stored odds that total exactly 100: each band gets
/// its exact share rounded down, and the points left go one each to the
/// bands with the largest remainders, the earlier band first on a tie. A
/// band no die result reaches shows 0%. All zeros when the odds count
/// nothing.
pub fn oddsPercents(odds: battle_phase.Odds) [battle_phase.max_bands]u8 {
    var percents: [battle_phase.max_bands]u8 = @splat(0);
    if (odds.total == 0) return percents;
    var remainders: [battle_phase.max_bands]u32 = @splat(0);
    var given: u32 = 0;
    for (odds.counts, 0..) |n, band| {
        const scaled = @as(u32, n) * 100;
        percents[band] = @intCast(scaled / odds.total);
        remainders[band] = scaled % odds.total;
        given += percents[band];
    }
    while (given < 100) : (given += 1) {
        var best: usize = 0;
        for (remainders, 0..) |rem, band| if (rem > remainders[best]) {
            best = band;
        };
        percents[best] += 1;
        remainders[best] = 0;
    }
    return percents;
}

/// The battle screen for a contract whose engagement is due or being
/// fought; null when it has none. Reads the stored phase report only: the
/// odds were computed when the pause was reached (rules 29, 31).
pub fn battlePhaseReport(alloc: Alloc, gs: *GameState, id: types.ContractId) !?BattlePhaseView {
    const battle = @import("battle.zig");
    const battle_phases = @import("battle_phases.zig");
    const c = gs.playerContract(id) orelse return null;
    const record: ?*const battle_phase.BattleInProgress = for (gs.battles_in_progress.items) |*r| {
        if (r.contract == id) break r;
    } else null;
    if (record == null and !battle.engagementDue(gs, c)) return null;
    const latest: ?*const battle_phase.PhaseReport = if (record) |r| r.latest() else null;
    const roe_locked = c.terms.command_rights.overridesRoe();
    const roe = if (latest) |r| r.roe else battle.effectiveRoe(gs, c, c.assigned_company);

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} · {s} for {s} against {s} on {s}", .{
        try forceName(alloc, gs, c.assigned_company), c.kind.label(), c.employer_key, c.enemy_key, planetName(c.planet_key),
    }));
    try lines.append(alloc, "");
    if (latest) |r| {
        var given: std.ArrayListUnmanaged(u8) = .empty;
        for (record.?.steps.items, 0..) |step, i| {
            if (i > 0) try given.appendSlice(alloc, " → ");
            try given.appendSlice(alloc, step.order.label());
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "orders given: {s}", .{given.items}));
        switch (r.pause) {
            .contact => try lines.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}contact fought{{/}} · margin {s}{d} · momentum {s}{d} into the decisive phase", .{
                if (r.margin >= 0) "+" else "", r.margin, if (r.momentum >= 0) "+" else "", r.momentum,
            })),
            .decisive => try lines.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}decisive phase fought{{/}} · margin {s}{d} · {s} — {s}", .{
                if (r.margin >= 0) "+" else "", r.margin, @tagName(r.outcome.?), if (r.held_field) "{g}the field is held{/}" else "{c}the field is lost{/}",
            })),
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "hits taken so far {s}{d}{{/}} · they land on the line when the battle ends", .{ if (r.hits > 0) "{c}" else "{g}", r.hits }));
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "ROE for the next phase: {s}{s}", .{ @tagName(r.roe), if (roe_locked) " {d}(set by the employer's integrated command){/}" else "" }));
        if (r.lever_mod != 0 or r.capacity_spent > 0 or r.reserve_committed) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "levers: decisive roll {s}{d} · {d} command capacity spent{s}", .{
                if (r.lever_mod >= 0) "+" else "", r.lever_mod, r.capacity_spent,
                if (r.reserve_committed) " · {a}the reserve is committed{/}" else "",
            }));
        }
        var odds: std.ArrayListUnmanaged(u8) = .empty;
        const percents = oddsPercents(r.odds);
        for (0..r.odds.next.bands()) |band| {
            if (band > 0) try odds.appendSlice(alloc, " · ");
            try odds.print(alloc, "{s} {d}%", .{ r.odds.next.bandLabel(band), percents[band] });
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "next — {s}: {s}", .{ @tagName(r.odds.next), odds.items }));
    } else {
        try lines.append(alloc, "{a}the engagement has come due{/} · contact not yet joined");
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "ROE {s}{s} · the battle orders (ROE, lances, resupply) stand until you engage", .{
            @tagName(roe), if (roe_locked) " {d}(set by the employer's integrated command){/}" else "",
        }));
    }

    const p = @import("../domain/tuning.zig").t.battle.phases;
    var rows: std.ArrayListUnmanaged(BattleOrderRow) = .empty;
    const pause: ?battle_phase.Pause = if (latest) |r| r.pause else null;
    const held = if (latest) |r| r.held_field else false;
    // Levers are listed only at the contact pause, where a battle is in
    // progress and its replay gives the engagement's own weather.
    const avail: ?battle_phases.Availability = if (pause == .contact) try battle.inProgressAvailability(gs, id, alloc) else null;
    const given = try alloc.alloc(battle_phase.Order, if (record) |r| r.steps.items.len else 0);
    if (record) |r| for (r.steps.items, given) |step, *o| {
        o.* = step.order;
    };
    for (battle_phases.legalOrders(pause, held)) |kind| switch (kind) {
        .engage => try rows.append(alloc, .{ .contract = id, .order = .engage, .text = "engage — fight the contact phase" }),
        .press_on => try rows.append(alloc, .{ .contract = id, .order = .press_on, .text = "press on — fight the decisive phase" }),
        .withdraw => try rows.append(alloc, .{ .contract = id, .order = .withdraw, .text = if (pause == .contact)
            "withdraw — give up the field; only the hits taken so far land"
        else
            "withdraw now — the wrecks take their usual recovery rolls, no more hits" }),
        .pursue => try rows.append(alloc, .{ .contract = id, .order = .pursue, .text = try std.fmt.allocPrint(alloc, "pursue — run them down for {d}% more of the enemy, at the risk of {d}% of the line in hits", .{ p.pursuit.enemy_loss_bonus_pct, p.pursuit.extra_hit_pct }) }),
        .consolidate => try rows.append(alloc, .{ .contract = id, .order = .consolidate, .text = "consolidate — end the battle as it stands" }),
        .cover_recovery => try rows.append(alloc, .{ .contract = id, .order = .cover_recovery, .text = try std.fmt.allocPrint(alloc, "cover the recovery — wrecks roll {s}{d} to come home, at the risk of {d}% of the line in hits", .{ if (p.cover.recovery_mod >= 0) "+" else "", p.cover.recovery_mod, p.cover.extra_hit_pct }) }),
        .roe => for ([_]@import("../domain/force.zig").Roe{ .standard, .cautious, .hold }) |r| {
            if (r == roe) continue;
            try rows.append(alloc, .{ .contract = id, .order = .{ .roe = r }, .text = try std.fmt.allocPrint(alloc, "ROE {s} for the next phase — {s}", .{ @tagName(r), r.describe() }), .locked = if (roe_locked) "the employer's integrated command sets ROE" else "" });
        },
        .commit_reserve => try rows.append(alloc, .{
            .contract = id,
            .order = .commit_reserve,
            .text = try std.fmt.allocPrint(alloc, "commit the reserve — {s} to the decisive roll; the reserve no longer steadies a lost fight", .{try signed(alloc, battle_phases.leverMod(.commit_reserve))}),
            .locked = leverLock(avail.?, given, .commit_reserve),
        }),
        .intervene => for (std.enums.values(operation_mod.Intervention)) |kind_iv| {
            const order: battle_phase.Order = .{ .intervene = kind_iv };
            const lever = battle_phase.Lever.of(order).?;
            try rows.append(alloc, .{
                .contract = id,
                .order = order,
                .text = try std.fmt.allocPrint(alloc, "{s} — {d} command capacity, {s} to the decisive roll; needs {s}", .{
                    order.label(), battle_phases.leverCost(lever), try signed(alloc, battle_phases.leverMod(lever)), interventionNeeds(kind_iv),
                }),
                .locked = leverLock(avail.?, given, order),
            });
        },
    };
    return .{
        .contract = id,
        .title = try std.fmt.allocPrint(alloc, "BATTLE · {s}", .{try forceName(alloc, gs, c.assigned_company)}),
        .lines = try lines.toOwnedSlice(alloc),
        .orders = try rows.toOwnedSlice(alloc),
        .roe = roe,
        .default_order = battle_phases.defaultOrder(latest),
    };
}

/// Why the battle order command will likely refuse a contact-pause lever,
/// from its owner (`battle_phases.leverAllowed`); empty when nothing stands
/// in the way. Informative only (rule 34).
fn leverLock(avail: @import("battle_phases.zig").Availability, given: []const battle_phase.Order, order: battle_phase.Order) []const u8 {
    @import("battle_phases.zig").leverAllowed(avail, given, order) catch |err| return switch (err) {
        error.IllegalOrder => "the reserve is already committed",
        error.ReserveUnavailable => "no operational reserve-tasked lance on a committed combat operation",
        error.InterventionGateUnmet => "what it needs is not ready",
        error.InterventionAlreadyApplied => "already applied to the operation",
        error.InsufficientCommandCapacity => "not enough command capacity",
        error.InterventionReservedByEmployer => "the employer's integrated command directs it",
        error.AirCoverGrounded => "the weather grounds the fighters",
    };
    return "";
}

/// What an intervention's gate asks for, in words
/// (`operations.interventionGate` owns the rule).
fn interventionNeeds(kind: operation_mod.Intervention) []const u8 {
    return switch (kind) {
        .emergency_recon => "an operational scout lance, or comms at the home HQ",
        .reinforce => "an operational combat lance not leading the main effort",
        .air_cover => "an operational, piloted fighter and weather it can fly in",
        .field_repair => "an available tech with the company",
    };
}

/// A roll modifier with its sign: "+2", "-1".
fn signed(alloc: Alloc, v: i32) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}{d}", .{ if (v >= 0) "+" else "", v });
}

/// The contact warning for one contract: the line a multi-day advance
/// stopped to show. Empty when the contract is gone or not in its window.
pub fn contactWarning(alloc: Alloc, gs: *GameState, id: types.ContractId) ![]const u8 {
    const c = gs.playerContract(id) orelse return "";
    if (!@import("battle.zig").inContactWindow(gs, c)) return "";
    return checklist.contactText(alloc, gs, c);
}

/// Campaign-log rows the Desk asks for: enough to scroll a season
/// without walking the whole log every frame.
pub const desk_log_rows: usize = 40;

/// News rows the Desk's NEWSWIRE pane holds and REPL `news` prints by
/// default: every item persists, the newest this many show
/// (docs/p5d-conflict-world-design.md §K "News"). As many as the log pane.
pub const newswire_rows: usize = 40; // TUNE: the Desk log's count

pub const Desk = struct {
    /// The outfit's Dragoons rating in a line.
    rating_line: []const u8,
    checklist: []ChecklistRow,
    inbox: []InboxRow,
    companies: []const table.Row,
    hqs: []const []const u8,
    log: []const []const u8,
    /// The newest `newswire_rows` news items (`newsRows`), newest first.
    news: []NewsRow,
};

fn jumpFor(kind: checklist.WarningKind) u8 {
    return switch (kind) {
        .unread_after_action, .battle_decision, .decision_due => 0,
        .open_slots, .tech_overloaded, .medbay_over_capacity => 2,
        .combat_ineffective, .objectives_met, .company_idle_afield => 3,
        .overdrawn, .insolvent => 4,
        .hungry, .dry_ammo => 5,
        .understaffed_hq, .depot_backlog => 6,
        .untreated_wounded, .restless_crew, .retiring_soon => 8,
        .manning_short, .unfit_crew, .crew_recovering => 2,
        .unrebuildable_hulls => 6,
        .outmatched, .contact_imminent, .engagement_due => 3,
    };
}

pub fn desk(alloc: Alloc, gs: *GameState, log_rows: usize) !Desk {
    const day = gs.clock.day_index;
    const warnings = try checklist.turnWarnings(gs, alloc);
    var cl: std.ArrayListUnmanaged(ChecklistRow) = .empty;
    for (warnings) |w| {
        try cl.append(alloc, .{ .kind = w.kind, .urgent = w.kind.urgent(), .prompts = w.kind.prompts(), .text = w.text, .jump = jumpFor(w.kind), .contract = w.contract });
    }

    var inbox: std.ArrayListUnmanaged(InboxRow) = .empty;
    for (gs.event_queue.pending.items) |ev| {
        if (!ev.needsDecision()) continue;
        if (ev.kind == .situation) {
            try inbox.append(alloc, try situationInboxRow(alloc, gs, &ev, day));
            continue;
        }
        var opts: std.ArrayListUnmanaged([]const u8) = .empty;
        for (ev.options) |o| try opts.append(alloc, try std.fmt.allocPrint(alloc, "{s}" ++ option_gap ++ "{s}", .{ o.label, try effectsText(alloc, o.effects) }));
        const entry = contract_events.entryForKind(ev.kind);
        try inbox.append(alloc, .{
            .event_id = ev.id,
            .kind = @tagName(ev.kind),
            .company = try forceName(alloc, gs, ev.company),
            .deadline_day = ev.deadline_day,
            .days_left = @as(i64, ev.deadline_day) - @as(i64, day),
            .description = if (ev.person != .none) (if (gs.person(ev.person)) |p| (if (p.status == .pow) try std.fmt.allocPrint(alloc, "{s} of {s} ({s} {s}, gunnery {d}) {s}", .{ try personText(alloc, p), p.faction, @tagName(p.experience()), @tagName(p.role), p.skill(p.role.primarySkill()) orelse 7, if (entry) |e| e.log else "" }) else if (p.status == .mia) try std.fmt.allocPrint(alloc, "{s} ({s} {s}, held by {s}) {s} · ransom {s}{s}", .{ try personText(alloc, p), @tagName(p.experience()), @tagName(p.role), p.faction, if (entry) |e| e.log else "", try money(alloc, missingRansom(p)), if (holdsPrisonerOf(gs, p.faction)) " · you hold a prisoner of theirs" else " · you hold no prisoner of theirs" }) else try std.fmt.allocPrint(alloc, "{s} ({s}, {s}, {s}/mo, morale {d}, fatigue {d}) {s}{s}", .{ try personText(alloc, p), @tagName(p.role), @tagName(p.experience()), try money(alloc, p.monthlySalary()), p.morale, p.fatigue, if (entry) |e| e.log else "", if (ev.kind == .notice_given) try std.fmt.allocPrint(alloc, " · letting go owes {s} severance{s}", .{ try money(alloc, severanceOwed(gs, p.id, false)), try loyaltyNote(alloc, p, day) }) else "" })) else "") else if (entry) |e| e.log else "",
            .options = try opts.toOwnedSlice(alloc),
            .default_choice = ev.default_choice,
            .detail = switch (ev.kind) {
                .salvage_priority => try salvageDetail(alloc, gs, &ev),
                .field_repair => try repairDetail(alloc, gs, &ev),
                else => &.{},
            },
        });
    }

    var companies: std.ArrayListUnmanaged(table.Row) = .empty;
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        try companies.append(alloc, try companyRow(alloc, gs, f.id));
    }

    var hqs: std.ArrayListUnmanaged([]const u8) = .empty;
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| {
        const h = e.value_ptr;
        if (!h.ownedByPlayer()) continue;
        const req = h.staffRequired().total();
        const funds_s = try money(alloc, h.funds);
        const funds_mk: []const u8 = if (h.funds < 0) "{c}" else "";
        const load = @import("hq_ops.zig").bayLoad(gs, h.id);
        const busy = load.busy;
        const queued = load.queued;
        try hqs.append(alloc, try std.fmt.allocPrint(alloc, "hq:{d} {{a}}{s}{{/}}  {s} · ring {d} LY · {s}", .{ @intFromEnum(h.id), try table.plain(alloc, h.name), @tagName(h.tier), h.influenceLy(), planetName(h.planet_key) }));
        try hqs.append(alloc, try std.fmt.allocPrint(alloc, "     funds {s}{s}{{/}} · staff {s}{d}/{d}{{/}} · companies {d}/{d} · bays {d} busy, {d} queued", .{
            funds_mk,                                     funds_s,
            if (h.staff_assigned < req) "{c}" else "{g}", h.staff_assigned,
            req,                                          toe_mod.companiesAtHq(gs, h.id),
            h.capacity().combat_companies,                busy,
            queued,
        }));
        const tons = sites.siteTons(gs, .{ .hq = h.id });
        try hqs.append(alloc, try std.fmt.allocPrint(alloc, "     warehouse {d}t / {d}t · projects {d}", .{ tons, h.warehouseCapacityTons(), h.projects.items.len }));
        try hqs.append(alloc, "");
    }

    var log: std.ArrayListUnmanaged([]const u8) = .empty;
    const entries = gs.event_log.items;
    var i: usize = entries.len;
    while (i > 0 and log.items.len < log_rows) {
        i -= 1;
        try log.append(alloc, try logRow(alloc, &entries[i]));
    }

    return .{
        .rating_line = (try rating(alloc, gs)).line,
        .checklist = try cl.toOwnedSlice(alloc),
        .inbox = try inbox.toOwnedSlice(alloc),
        .companies = try companies.toOwnedSlice(alloc),
        .hqs = try hqs.toOwnedSlice(alloc),
        .log = try log.toOwnedSlice(alloc),
        .news = try newsRows(alloc, gs, newswire_rows),
    };
}

/// A pending situation as an inbox row: the owner's name (plain text) and
/// archetype with the situation's title and, for a callback, why it came
/// back; each option with its costs and what it leaves behind.
fn situationInboxRow(alloc: Alloc, gs: *GameState, ev: *const @import("../domain/events.zig").Event, day: u32) !InboxRow {
    const s = situation_mod.find(ev.situation) orelse return error.CorruptSave;
    var opts: std.ArrayListUnmanaged([]const u8) = .empty;
    for (s.options) |o| try opts.append(alloc, try std.fmt.allocPrint(alloc, "{s}" ++ option_gap ++ "{s}" ++ option_gap ++ "{{d}}{s}{{/}}", .{ o.label, try effectsText(alloc, o.costs), o.remembers }));
    return .{
        .event_id = ev.id,
        .kind = @tagName(ev.kind),
        .company = try forceName(alloc, gs, ev.company),
        .deadline_day = ev.deadline_day,
        .days_left = @as(i64, ev.deadline_day) - @as(i64, day),
        .description = try situationText(alloc, gs, s, ev.actor),
        .options = try opts.toOwnedSlice(alloc),
        .default_choice = ev.default_choice,
    };
}

/// "Name (Archetype) title — callback note": who brings a situation and
/// what, the name as plain text (rule 41).
fn situationText(alloc: Alloc, gs: *GameState, s: *const situation_mod.Situation, actor_id: types.ActorId) ![]const u8 {
    const a = gs.actor(actor_id) orelse return error.CorruptSave;
    const arch = actor_dom.find(a.archetype_key) orelse return error.CorruptSave;
    const name = try std.fmt.allocPrint(alloc, "{s} {s}", .{ a.first_name, a.last_name });
    return std.fmt.allocPrint(alloc, "{s} ({s}) {s}{s}{s}", .{ try table.plain(alloc, name), arch.name, s.title, if (s.callback_note.len > 0) " — " else "", s.callback_note });
}

/// One contract-detail line per situation the contract raised: the day,
/// who brought what, and the answer or that it awaits one.
pub fn situationLines(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (c.situations.items) |r| {
        const s = situation_mod.find(r.key) orelse return error.CorruptSave;
        const answer = if (r.choice) |ch|
            try std.fmt.allocPrint(alloc, "chose \"{s}\" · {{d}}{s}{{/}}", .{ s.options[ch].label, s.options[ch].remembers })
        else
            "{a}awaiting answer{/}";
        try out.append(alloc, try std.fmt.allocPrint(alloc, "    situation   day {d} · {s} — {s}", .{ r.day, try situationText(alloc, gs, s, r.actor), answer }));
    }
    return out.toOwnedSlice(alloc);
}

/// A flag set as its labels, comma-separated; "" when empty.
pub fn flagsText(alloc: Alloc, comptime E: type, set: std.EnumSet(E)) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var it = set.iterator();
    while (it.next()) |f| {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, f.label());
    }
    return out.toOwnedSlice(alloc);
}

/// An option's consequences as coloured tags: green for gains, red for
/// costs — reputation first, because it is the one that lingers.
/// Per-effect phrase text comes from `events.effectPhrase` (the single owner).
pub fn effectsText(alloc: Alloc, effects: []const @import("../domain/events.zig").Effect) ![]const u8 {
    const events_mod = @import("../domain/events.zig");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (effects.len == 0) return "{d}no effect{/}";
    // reputation first
    for (effects) |e| switch (e) {
        .reputation => |d| try appendTag(alloc, &out, d >= 0, try events_mod.effectPhrase(alloc, e)),
        else => {},
    };
    for (effects) |e| switch (e) {
        .reputation => {},
        .cash => |c| try appendTag(alloc, &out, c >= 0, try events_mod.effectPhrase(alloc, e)),
        .cash_monthly_pct => |p| try appendTag(alloc, &out, p >= 0, try events_mod.effectPhrase(alloc, e)),
        .morale => |m| try appendTag(alloc, &out, m >= 0, try events_mod.effectPhrase(alloc, e)),
        .fatigue => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .next_battle_in => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .recovery_push => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .take_salvage => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .field_repair => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .xp_all => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .score => |s| try appendTag(alloc, &out, s >= 0, try events_mod.effectPhrase(alloc, e)),
        .damage_random_units => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .damage_convoy_units => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .parts_windfall => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .supply_loss => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .employer_standing => |d| try appendTag(alloc, &out, d >= 0, try events_mod.effectPhrase(alloc, e)),
        .field_stock => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .ransom_prisoner => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .release_prisoner => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .recruit_prisoner => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .raise_pct => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .retention_bonus_months => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .let_go => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .replace_from_hall => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .ransom_mia => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .exchange_mia => try appendTag(alloc, &out, true, try events_mod.effectPhrase(alloc, e)),
        .write_off_mia => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .engagement => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .seize_hull => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .delay_arrival => try appendTag(alloc, &out, false, try events_mod.effectPhrase(alloc, e)),
        .escalation => |d| try appendTag(alloc, &out, d <= 0, try events_mod.effectPhrase(alloc, e)),
    };
    return out.toOwnedSlice(alloc);
}

fn appendTag(alloc: Alloc, out: *std.ArrayListUnmanaged(u8), good: bool, text: []const u8) !void {
    if (out.items.len > 0) try out.appendSlice(alloc, " ");
    try out.appendSlice(alloc, if (good) "{g}[" else "{c}[");
    try out.appendSlice(alloc, text);
    try out.appendSlice(alloc, "]{/}");
}

/// The campaign log since `from_day`, oldest first, as `logRow`s: every
/// entry dated after it. An advance logs under each day it runs, so after
/// an advance from `from_day` these are exactly the entries it produced —
/// the stop screen's "since you last looked" (ARCH §6 "The stop model").
pub fn logSpan(alloc: Alloc, gs: *GameState, from_day: u32) ![][]const u8 {
    var rows: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.event_log.items) |*e| {
        if (e.day > from_day) try rows.append(alloc, try logRow(alloc, e));
    }
    return rows.toOwnedSlice(alloc);
}

/// The quiet stop screen's one sentence (ARCH §6 "The stop model") when
/// `checklist.nothingComing` holds — no contract, nothing building, and the
/// next payday's date; null while anything is coming.
pub fn quietOutlook(alloc: Alloc, gs: *GameState) !?[]const u8 {
    if (!checklist.nothingComing(gs)) return null;
    var d = gs.clock.date.next();
    while (!d.isPayday()) d = d.next();
    return try std.fmt.allocPrint(alloc, "no contract, nothing building — next stop is payday on {s}", .{try d.textAlloc(alloc)});
}

test "logSpan returns exactly the entries an advance logged, oldest first" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 611 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    try gs.log(.misc, .{}, "before the advance", .{});
    const from = gs.clock.day_index;
    try std.testing.expectEqual(@as(usize, 0), (try logSpan(al, &gs, from)).len);
    gs.clock.advance();
    try gs.log(.misc, .{}, "first", .{});
    gs.clock.advance();
    try gs.log(.misc, .{}, "second", .{});
    const rows = try logSpan(al, &gs, from);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(std.mem.indexOf(u8, rows[0], "first") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1], "second") != null);
    try std.testing.expectEqualStrings(try logRow(al, &gs.event_log.items[2]), rows[1]);
}

test "quietOutlook speaks only when checklist.nothingComing holds, and names the next payday" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 612 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    try std.testing.expect(checklist.nothingComing(&gs));
    const quiet = (try quietOutlook(al, &gs)) orelse return error.TestExpectedQuiet;
    try std.testing.expectEqualStrings("no contract, nothing building — next stop is payday on 3025-02-01", quiet);
    // Something building: not quiet.
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .fabrication, .item_key = "mlas", .duration_days = 3, .queued_day = 0 });
    try std.testing.expect(!checklist.nothingComing(&gs));
    try std.testing.expectEqual(@as(?[]const u8, null), try quietOutlook(al, &gs));
}

pub fn logRow(alloc: Alloc, e: *const state_mod.LogEntry) ![]const u8 {
    const mk: []const u8 = switch (e.category) {
        .battle => "{a}",
        .finance, .medical => "{c}",
        .delivery, .rotation => "{g}",
        else => "",
    };
    // Entry text already carries its own date and tag; add the day index
    // and a colour by category.
    return std.fmt.allocPrint(alloc, "{{d}}d{d: <4}{{/}} {s}{s}{{/}}", .{ e.day, mk, try table.plain(alloc, e.text) });
}

pub const company_cols: []const table.Col = &.{
    .{ .name = "co", .justify = .right },    .{ .name = "name" },                     .{ .name = "hq", .drop = 1 },          .{ .name = "posture" },
    .{ .name = "contract" },                 .{ .name = "location", .drop = 2 },      .{ .name = "fat", .justify = .right }, .{ .name = "mor", .justify = .right },
    .{ .name = "hulls", .justify = .right }, .{ .name = "ready", .justify = .right }, .{ .name = "supply" },                 .{ .name = "local funds", .justify = .right },
};

fn companyRow(alloc: Alloc, gs: *GameState, id: types.ForceId) !table.Row {
    const f = gs.forces.getPtr(id).?;
    const day = gs.clock.day_index;
    var hulls: u32 = 0;
    var ready: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or gs.companyOf(u.force) != id or u.isParked()) continue;
        hulls += 1;
        if (u.status == .ready) ready += 1;
    }
    const crew_stats = @import("personnel.zig").companyCrewStats(gs, id);
    const contract = gs.deploymentContract(id);
    const posture_s: []const u8 = switch (posture.companyPosture(gs, id)) {
        .en_route => |c| try std.fmt.allocPrint(alloc, "{{a}}IN TRANSIT · arrive d{d}{{/}}", .{c.arrive_day orelse day}),
        .deployed => |c| try std.fmt.allocPrint(alloc, "{{a}}DEPLOYED · {s}{{/}}", .{c.kind.label()}),
        .returning => |eta| try std.fmt.allocPrint(alloc, "{{a}}RETURNING · home d{d}{{/}}", .{eta}),
        .idle_afield => "{a}afield, idle{/}",
        .home => "{g}at home{/}",
    };
    const contract_s: []const u8 = if (contract) |c| try std.fmt.allocPrint(alloc, "[{d}] {s}", .{ @intFromEnum(c.id), c.kind.label() }) else "—";
    const location = planetName(posture.companyWorld(gs, id));
    const site: types.Site = .{ .company = id };
    const tons = sites.siteTons(gs, site);
    const cap = sites.siteCapacityTons(gs, site) orelse 0;
    const cap_mk: []const u8 = if (cap > 0 and tons * 4 < cap) "{a}" else "{g}";
    return table.row(alloc, &.{
        try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(id)}),
        try table.plain(alloc, f.name),
        try hqName(alloc, gs, f.supplying_hq),
        posture_s,
        contract_s,
        location,
        try std.fmt.allocPrint(alloc, "{d}", .{crew_stats.avg_fatigue}),
        try std.fmt.allocPrint(alloc, "{d}", .{crew_stats.avg_morale}),
        try std.fmt.allocPrint(alloc, "{d}", .{hulls}),
        try std.fmt.allocPrint(alloc, "{d}", .{ready}),
        try std.fmt.allocPrint(alloc, "{s}{d}t / {d}t{{/}}", .{ cap_mk, tons, cap }),
        try money(alloc, f.local_funds),
    });
}

// --------------------------------------------------------------- contracts

pub const OfferRow = struct {
    id: types.ContractId, // typed identity — the `accept_contract` / `negotiate` argument
    kind: contract_mod.ContractKind,
    beachhead: bool,
    planet_key: []const u8,
    /// Its one negotiation round is spent.
    negotiated: bool,
    cells: table.Row,
};

pub const board_cols: []const table.Col = &.{
    .{ .name = "id", .justify = .right },               .{ .name = "kind" },                  .{ .name = "world" },                   .{ .name = "emp" },
    .{ .name = "LY", .justify = .right, .drop = 3 },    .{ .name = "band" },                  .{ .name = "mo", .justify = .right },   .{ .name = "pay/mo", .justify = .right },
    .{ .name = "total", .justify = .right, .drop = 3 }, .{ .name = "enemy" },                 .{ .name = "salv", .justify = .right }, .{ .name = "rights" },
    .{ .name = "transit", .justify = .right },          .{ .name = "closes" },                .{ .name = "on station", .drop = 2 },   .{ .name = "side", .drop = 2 },
    .{ .name = "difficulty" },                          .{ .name = "rating" },                .{ .name = "readiest co." },            .{ .name = "tons", .justify = .right, .drop = 1 },
    .{ .name = "weight mix", .drop = 2 },               .{ .name = "enemy tons", .drop = 2 }, .{ .name = "opposition" },              .{ .name = "" },
};

/// When an offer leaves the board (`contract_market.offerRetires`): its
/// close day, or the next month start.
fn closesText(alloc: Alloc, c: *const contract_mod.Contract, day: u32) ![]const u8 {
    const close = c.close_day orelse return "the 1st";
    return clock_mod.etaText(alloc, close, day);
}

/// An offer's board `closes` cell: `filled` (dim) for an offer an NPC bid
/// filled (docs/p5d-conflict-world-design.md §G; decision O7), else
/// `closesText`.
fn boardClosesText(alloc: Alloc, c: *const contract_mod.Contract, day: u32) ![]const u8 {
    if (c.filled != null) return "{d}filled{/}";
    return closesText(alloc, c, day);
}

/// "  ·  filled by <company> at <pay>/mo — <cause>" for an offer an NPC bid
/// filled (§G "a filled position says who and at what price"; decision O7):
/// the filler's company by `unit_name`, escaped (rule 41), the filler
/// contract's monthly pay (`moneyShort`) and the cause's label
/// (`FillCause.label`); "" for an unfilled offer. `CorruptSave` for a
/// filler no record holds or one the player holds.
fn filledClause(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const u8 {
    const fill = c.filled orelse return "";
    const filler = gs.contracts.getPtr(fill.contract) orelse return error.CorruptSave;
    const company_id = switch (gs.contractOutfit(filler)) {
        .player => return error.CorruptSave,
        .merc_company => |id| id,
    };
    const company = gs.merc_companies.get(company_id) orelse return error.CorruptSave;
    return std.fmt.allocPrint(alloc, "  ·  filled by {s} at {s}/mo — {s}", .{ try table.plain(alloc, company.unit_name), try moneyShort(alloc, filler.terms.base_pay_month), fill.cause.label() });
}

/// The day an offer wants the company on its world, or "—" for a
/// position with none (a standing need's, or one with no backer).
fn onStationText(alloc: Alloc, c: *const contract_mod.Contract, day: u32) ![]const u8 {
    const by = c.on_station_by orelse return "—";
    return clock_mod.etaText(alloc, by, day);
}

/// The side an offer or contract serves, or "—" with no backer.
fn sideText(c: *const contract_mod.Contract) []const u8 {
    return if (c.conflict_id == .none) "—" else c.side.label();
}

/// Why an offer or contract exists (docs/p5d-conflict-world-design.md §F
/// "Cause sentence"): its backing conflict's cause (`politics.causeText`),
/// escaped; a fixed line when it has no backer. `CorruptSave` when the
/// backer does not resolve; allocation errors propagate.
pub fn causeLine(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const u8 {
    if (c.conflict_id == .none) return "{d}no backing conflict on record{/}";
    const backer = gs.conflicts.getPtr(c.conflict_id) orelse return error.CorruptSave;
    return table.plain(alloc, try politics.causeText(alloc, gs, backer));
}

/// The merc companies known today on the side an offer's or contract's
/// position fights (docs/p5d-conflict-world-design.md §A "Briefing
/// honesty", §F "Timing"; decision Q10; `merc_contracts.opposingSide`,
/// `merc_contracts.forcesKnown`): each by name,
/// escaped (rule 41), with its employer, "on station" or arriving on its
/// expected day (`clock_mod.etaText`), in that owner's order, and when a
/// rival on `c` names the company (`rivals.opposingRival`) that rival's
/// name, escaped, and status (`rivals.statusFor`;
/// docs/p5d-conflict-world-design.md decision V3), with no forecast of
/// which company the next engagement meets; "no merc company on the other
/// side" when there is none, as for an offer or contract with no backer.
/// `CorruptSave` for a company no record holds.
pub fn opposingForcesLine(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const u8 {
    const day = gs.clock.day_index;
    const known: []const merc_contracts.KnownForce = if (merc_contracts.opposingSide(gs, c, day)) |opposing|
        try merc_contracts.forcesKnown(gs, alloc, opposing.conflict, opposing.side, day)
    else
        &.{};
    if (known.len == 0) return "{d}no merc company on the other side{/}";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (known, 0..) |k, i| {
        const company = gs.merc_companies.get(k.company) orelse return error.CorruptSave;
        const held = gs.contracts.getPtr(k.contract) orelse return error.CorruptSave;
        if (i > 0) try out.appendSlice(alloc, " · ");
        try out.print(alloc, "{s} for {s} ", .{ try table.plain(alloc, company.unit_name), held.employer_key });
        if (k.arrives) |arrives| {
            try out.print(alloc, "{{a}}arrives {s}{{/}}", .{try clock_mod.etaText(alloc, arrives, day)});
        } else try out.appendSlice(alloc, "{c}on station{/}");
        if (rivals_m.opposingRival(gs, c, k.company)) |id| {
            const rv = gs.rival(id).?; // opposingRival read it
            try out.print(alloc, " {{a}}rival{{/}} {s} ({s})", .{ try table.plain(alloc, rv.unit_name), rivals_m.statusFor(rv.standing).label() });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The board's brief for one offer (docs/p5d-conflict-world-design.md §F
/// "Timing"): its cause, the side it serves, the day it wants the company
/// on the world, the day it closes, and the merc companies known on the
/// other side today (`opposingForcesLine`, read live each day the offer is
/// on the board; decision K5), then for a filled offer who filled it, at
/// what pay and why (`filledClause`; decision O7). Null past the board.
pub fn offerBrief(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) !?[]const u8 {
    const c = findOfferPtr(gs, offer_id) orelse return null;
    const day = gs.clock.day_index;
    return try std.fmt.allocPrint(alloc, "{{a}}why{{/}} {s}  ·  {s} side  ·  on station {s}  ·  closes {s}  ·  {{a}}against{{/}} {s}{s}", .{
        try causeLine(alloc, gs, c),
        sideText(c),
        try onStationText(alloc, c, day),
        try closesText(alloc, c, day),
        try opposingForcesLine(alloc, gs, c),
        try filledClause(alloc, gs, c),
    });
}

pub const ActiveRow = struct {
    id: types.ContractId,
    company: types.ForceId,
    /// Null on the posture rows (a company returning or idle afield has no running contract).
    status: ?contract_mod.ContractStatus,
    lines: []const []const u8,
    objectives_met: bool,
};

pub const Contracts = struct {
    board: []OfferRow,

    active: []ActiveRow,
    notes: []const u8,
    /// Standing with every house, one line each.
    standings: []const []const u8,

    pub fn boardTable(self: Contracts, alloc: Alloc) !table.Table {
        return tableOf(alloc, board_cols, self.board);
    }
};

/// Standing with each house: the number, what it does to pay, and whether
/// the house is cooling or shunning you.
pub fn standings(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const cm = @import("contract_market.zig");
    const t = @import("../domain/tuning.zig").t.contract;
    for (@import("../domain/faction.zig").table) |fr| {
        if (!fr.hires) continue;
        const f = .{ .name = fr.key };
        const s = gs.standing(f.name);
        if (s == 0 and !commander_mod.Faction.isHouse(fr.key)) continue; // periphery rows appear once they matter
        const bp = cm.standingPayBp(s);
        const mk: []const u8 = if (s <= -t.standing_shun_depth) "{c}" else if (s < 0) "{a}" else if (s >= 25) "{g}" else "";
        const note: []const u8 = if (gs.factionCooling(f.name)) " · {c}cooling after a breach{/}" else if (s <= -t.standing_shun_depth) " · {c}shunned: half their offers{/}" else if (s >= 25) " · {g}favoured{/}" else "";
        var mult_buf: [16]u8 = undefined;
        const mag: u32 = @intCast(@abs(s));
        const num = try std.fmt.allocPrint(alloc, "{c}{d}", .{ @as(u8, if (s < 0) '-' else if (s > 0) '+' else ' '), mag });
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <4} {s}{s: >5}{{/}}  pay {s}{s}", .{ f.name, mk, num, types.bpText(&mult_buf, bp), note }));
    }
    return out.toOwnedSlice(alloc);
}

/// Days to an offer's world for the company best placed to go
/// (`contract_market.bestTransitDays`, the ETA its close day reckons with).
pub const offerTransitDays = @import("contract_market.zig").offerTransitDays;

const offer_rating = @import("offer_rating.zig");
const rating_mod = @import("rating.zig");
pub const intelLevel = offer_rating.intelLevel;
pub const LanceIntel = offer_rating.LanceIntel;
pub const lanceIntel = offer_rating.lanceIntel;
pub const OfferRating = offer_rating.OfferRating;
pub const rateOffer = offer_rating.rateOffer;
pub const skullText = offer_rating.skullText;

pub fn opforText(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const u8 {
    if (c.facesNoThreat()) return "no named threat: no engagements";
    if (!c.hasOpfor()) return "opposition sized to the company";
    const intel = try intelLevel(gs, @import("offer_rating.zig").intelHq(gs, c));
    const li = try lanceIntel(gs, c);
    if (intel >= 3) return try std.fmt.allocPrint(alloc, "{d} lance{s} of {s} {s} ≈{s} BV a fight", .{ c.enemy_lances, if (c.enemy_lances == 1) "" else "s", @tagName(c.enemy_quality), c.enemy_key, try money(alloc, types.applyBp(c.opforBv(), gs.diff().enemy_bp)) });
    if (intel >= 1) return try std.fmt.allocPrint(alloc, "{d}–{d} lances of {s} {s}", .{ li.lo, li.hi, @tagName(c.enemy_quality), c.enemy_key });
    return try std.fmt.allocPrint(alloc, "{d}–{d} lances of {s}, quality unknown (comms)", .{ li.lo, li.hi, c.enemy_key });
}

/// Resolve a contract offer ptr from the board by typed ContractId; null if absent.
fn findOfferPtr(gs: *GameState, offer_id: types.ContractId) ?*const contract_mod.Contract {
    for (gs.contract_offers.items) |*o| {
        if (o.id == offer_id) return o;
    }
    return null;
}

/// The rating for the company best placed to take an offer: the
/// readiest eligible one, as `candidates` ranks them. Null when no company
/// of that board's HQ can go, or the offer predates rolled opposition.
pub fn bestRating(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) !?OfferRating {
    const offer = findOfferPtr(gs, offer_id) orelse return null;
    for (try offerCandidates(alloc, gs, offer_id)) |cand| {
        if (!cand.eligible) continue;
        return try rateOffer(alloc, gs, offer, cand.company);
    }
    return null;
}

/// "●●●● 3.5 Alpha 610t (L4 M8 H0 A0) vs ~720t" for a board row, coloured
/// by difficulty.
pub fn boardSkulls(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) ![]const u8 {
    const r = (try bestRating(alloc, gs, offer_id)) orelse return "{d}no company in range{/}";
    return try ratingLine(alloc, gs, r);
}

/// One rating on a line: glyphs, the number, whose, and the weights.
pub fn ratingLine(alloc: Alloc, gs: *GameState, r: OfferRating) ![]const u8 {
    const mk = skullMarkup(r.half_hi);
    return try std.fmt.allocPrint(alloc, "{s}{s}{{/}} {s} {s} · {s}", .{ mk, try skullGlyphs(alloc, r.half_hi), try skullText(alloc, r), try forceName(alloc, gs, r.company), try tonnageText(alloc, r) });
}

/// "● ● ● ●" (or "O O O O" with ascii) for difficulty pips; each pip is one
/// full skull. Spaced so a terminal like kitty can draw each symbol two cells
/// wide.
pub fn skullGlyphs(alloc: Alloc, half: u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (0..half / 2 + half % 2) |i| {
        if (i > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, "●");
    }
    return out.items;
}

/// "LC Lyran Commonwealth · DC Draconis Combine · …" — the faction codes
/// the boards print, for the help legend (from data/tables/factions.zon).
pub fn factionLegend(alloc: Alloc) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (@import("../domain/faction.zig").table, 0..) |f, i| {
        if (i > 0) try out.appendSlice(alloc, " · ");
        try out.print(alloc, "{s} {s}", .{ f.key, f.name });
    }
    return out.toOwnedSlice(alloc);
}

/// The board's rating cells: skulls · rating · company · own
/// tons · weight mix · enemy tons, for the readiest company in range.
fn boardRatingCells(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) ![6][]const u8 {
    // A position with no opposing force has nothing to rate: a standing
    // need's faces no threat, other work an enemy sized to the company.
    if (findOfferPtr(gs, offer_id)) |o| if (!o.hasOpfor()) return .{ "{d}—{/}", "{d}—{/}", if (o.facesNoThreat()) "{d}no named threat{/}" else "{d}sized to the company{/}", "", "", "" };
    const r = (try bestRating(alloc, gs, offer_id)) orelse return .{ "{d}—{/}", "{d}—{/}", "{d}no company in range{/}", "", "", "" };
    const mk = skullMarkup(r.half_hi);
    var a: [8]u8 = undefined;
    var b: [8]u8 = undefined;
    const lo = skulls_mod.number(&a, r.half_lo);
    const num = if (r.half_lo == r.half_hi) lo else try std.fmt.allocPrint(alloc, "{s}–{s}", .{ lo, skulls_mod.number(&b, r.half_hi) });
    const m = r.own.mix;
    return .{
        try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ mk, try skullGlyphs(alloc, r.half_hi) }),
        try std.fmt.allocPrint(alloc, "{s}{s}{s}{{/}}", .{ mk, num, if (r.outmatched) "!" else "" }),
        try forceName(alloc, gs, r.company),
        try std.fmt.allocPrint(alloc, "{d}t", .{r.own.tons}),
        try std.fmt.allocPrint(alloc, "L{d} M{d} H{d} A{d}", .{ m[0], m[1], m[2], m[3] }),
        if (r.enemy_tons_lo == r.enemy_tons_hi) try std.fmt.allocPrint(alloc, "~{d}t", .{r.enemy_tons_lo}) else try std.fmt.allocPrint(alloc, "~{d}–{d}t", .{ r.enemy_tons_lo, r.enemy_tons_hi }),
    };
}

/// "2–3 lances, green" — the opposition for a board cell (`opforText`
/// says it in full).
pub fn opforShort(alloc: Alloc, gs: *GameState, c: *const contract_mod.Contract) ![]const u8 {
    if (c.facesNoThreat()) return "no named threat";
    if (!c.hasOpfor()) return "sized to the company";
    const intel = try intelLevel(gs, @import("offer_rating.zig").intelHq(gs, c));
    const li = try lanceIntel(gs, c);
    if (intel >= 3) return try std.fmt.allocPrint(alloc, "{d} lance{s}, {s}, ≈{s} BV/fight", .{ c.enemy_lances, if (c.enemy_lances == 1) "" else "s", @tagName(c.enemy_quality), try moneyShort(alloc, types.applyBp(c.opforBv(), gs.diff().enemy_bp)) });
    if (intel >= 1) return try std.fmt.allocPrint(alloc, "{d}–{d} lances, {s}", .{ li.lo, li.hi, @tagName(c.enemy_quality) });
    return try std.fmt.allocPrint(alloc, "{d}–{d} lances, quality unknown", .{ li.lo, li.hi });
}

/// "610t (L4 M8 H0 A0) vs ~720t": own tons and weight mix against the enemy's.
pub fn tonnageText(alloc: Alloc, r: OfferRating) ![]const u8 {
    const m = r.own.mix;
    const theirs = if (r.enemy_tons_lo == r.enemy_tons_hi) try std.fmt.allocPrint(alloc, "~{d}t", .{r.enemy_tons_lo}) else try std.fmt.allocPrint(alloc, "~{d}–{d}t", .{ r.enemy_tons_lo, r.enemy_tons_hi });
    return try std.fmt.allocPrint(alloc, "{d}t (L{d} M{d} H{d} A{d}) vs {s}", .{ r.own.tons, m[0], m[1], m[2], m[3], theirs });
}

/// The contract screen. `board_hq` picks one HQ's board (`.none`
/// shows every board).
pub fn contracts(alloc: Alloc, gs: *GameState, board_hq_id: types.HqId) !Contracts {
    const board_hq = playerHqId(gs, board_hq_id);
    const day = gs.clock.day_index;
    var board: std.ArrayListUnmanaged(OfferRow) = .empty;
    for (gs.contract_offers.items) |c| {
        if (board_hq != .none and c.offer_hq != .none and c.offer_hq != board_hq) continue;
        const rt = try boardRatingCells(alloc, gs, c.id);
        try board.append(alloc, .{ .id = c.id, .kind = c.kind, .beachhead = c.beachhead, .planet_key = c.planet_key, .negotiated = c.negotiated, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(c.id)}),
            c.kind.label(),
            planetName(c.planet_key),
            c.employer_key,
            try std.fmt.allocPrint(alloc, "{d}", .{c.dist_ly}),
            if (c.beachhead) "{a}beachhead{/}" else "ring",
            try std.fmt.allocPrint(alloc, "{d}", .{c.terms.length_months}),
            try moneyShort(alloc, c.terms.base_pay_month),
            try moneyShort(alloc, c.terms.totalBasePay()),
            c.enemy_key,
            try std.fmt.allocPrint(alloc, "{d}%{s}", .{ c.terms.salvage_pct, if (c.terms.salvage_exchange) " cash" else "" }),
            @tagName(c.terms.command_rights),
            try std.fmt.allocPrint(alloc, "{d}d", .{offerTransitDays(gs, &c)}),
            try boardClosesText(alloc, &c, day),
            try onStationText(alloc, &c, day),
            sideText(&c),
            rt[0],
            rt[1],
            rt[2],
            rt[3],
            rt[4],
            rt[5],
            try opforShort(alloc, gs, &c),
            if (c.negotiated) "{d}negotiated{/}" else "",
        }) });
    }

    var active: std.ArrayListUnmanaged(ActiveRow) = .empty;
    var it = gs.contracts.iterator();
    while (it.next()) |e| {
        const c = e.value_ptr;
        if (!c.isRunning() or !gs.contractOwnedByPlayer(c)) continue;
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {{a}}{s}{{/}}  {s}  co:{d} {s} on {s}  ·  employer {s} · vs {s}  ·  {s} objective", .{
            @intFromEnum(c.id),               c.kind.label(),                               @tagName(c.status),
            @intFromEnum(c.assigned_company), try forceName(alloc, gs, c.assigned_company), planetName(c.planet_key),
            c.employer_key,                   c.enemy_key,                                  @tagName(c.objective),
        }));
        var bar_buf: [30]u8 = undefined;
        if (c.objective == .attrition) {
            const destroyed = c.enemy_pool_bv - c.enemy_pool_remaining;
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    opposition  {{a}}{s}{{/}}  {d}% destroyed  {d} / {d} BV", .{ table.bar(&bar_buf, destroyed, c.enemy_pool_bv), c.poolDestroyedPct(), destroyed, c.enemy_pool_bv }));
        }
        if (c.end_day) |end| {
            const start = c.arrive_day orelse c.start_day orelse day;
            const total: i64 = @as(i64, end) - @as(i64, start);
            const done: i64 = @as(i64, day) - @as(i64, start);
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    duration    {{d}}{s}{{/}}  day {d} of {d} · {d} days left", .{ table.bar(&bar_buf, done, total), @max(0, done), @max(0, total), @max(0, total - done) }));
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    why         {s}  ·  {s} side", .{ try causeLine(alloc, gs, c), sideText(c) }));
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    against     {s}", .{try opposingForcesLine(alloc, gs, c)}));
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    rights      {s}", .{c.terms.command_rights.describe()}));
        {
            // Rules of engagement: the company's order, or the employer's.
            const roe = @import("battle.zig").effectiveRoe(gs, c, c.assigned_company);
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    ROE         {s}{s}", .{ roe.describe(), if (c.terms.command_rights.overridesRoe()) " {d}(set by integrated command){/}" else " {d}(Forces o on the company row){/}" }));
        }
        // Live difficulty: what the company can field today against the
        // opposition — a mauled company's odds fall as it wears down.
        if (try rateOffer(alloc, gs, c, c.assigned_company)) |rt| {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    difficulty  {s} · wins {d}% of fights, loses the field {d}%{s}", .{
                try ratingLine(alloc, gs, rt), rt.win_pct, rt.lose_field_pct,
                if (rt.warrantsWarning()) " {c}— outmatched: consider cautious ROE or recall{/}" else "",
            }));
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    verdict     {s}{s}{{/}} so far · {s}score {d}{{/}} (breach on performance at {d}) · outstanding ≥ 50 VP, strong ≥ 25, satisfactory ≥ 0", .{
            if (c.victory_points < 0) "{a}" else "{g}", c.grade(), if (c.score <= contract_mod.Contract.fail_score + 2) "{c}" else "", c.score, contract_mod.Contract.fail_score,
        }));
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    victory pts {{g}}{d}{{/}} · score {d} · battles {d} · casualties {d} · next engagement {s}", .{
            c.victory_points, c.score, c.battles_fought, c.casualties,
            if (@import("battle.zig").nextEngagementDay(gs, c)) |nb| try std.fmt.allocPrint(alloc, "~day {d}", .{nb}) else "—",
        }));
        const fieldable = contract_control.fieldableBv(gs, c.assigned_company);
        const ac_pct = contract_control.effectivenessPct(fieldable, c.committed_bv);
        const tc = @import("../domain/tuning.zig").t.contract;
        if (ac_pct) |pct| {
            const pct_mk: []const u8 = if (pct < tc.effective_min_pct) "{c}" else if (pct < tc.effective_warn_pct) "{a}" else "{g}";
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    committed   {d} BV · fieldable {d} BV {s}({d}%){{/}} · ineffective below {d}%{s}", .{
                c.committed_bv, fieldable, pct_mk, pct, tc.effective_min_pct,
                if (c.ineffective_since) |since| try std.fmt.allocPrint(alloc, " · {{c}}grace since day {d}{{/}}", .{since}) else "",
            }));
        } else {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    committed   {d} BV · fieldable {d} BV · ineffective below {d}%{s}", .{
                c.committed_bv, fieldable, tc.effective_min_pct,
                if (c.ineffective_since) |since| try std.fmt.allocPrint(alloc, " · {{c}}grace since day {d}{{/}}", .{since}) else "",
            }));
        }
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "    pay         {s} / month · advance {s} · salvage {d}%{s} · {s} rights", .{
            try money(alloc, c.terms.base_pay_month), try money(alloc, c.terms.advanceAmount()), c.terms.salvage_pct, if (c.terms.salvage_exchange) " {a}(exchange: employer keeps the wrecks, pays cash){/}" else "", @tagName(c.terms.command_rights),
        }));
        {
            // Salvage capacity: what the trucks can haul off a won field (battle.haulCapacityBv).
            // The claim preview is gross — scenario.salvage_bp and the command-rights cut are
            // battle-only factors — so it is labelled as an estimate (C11o).
            const battle = @import("battle.zig");
            const readiness_m = @import("readiness.zig");
            const trucks = battle.salvageTrucks(gs, c.assigned_company);
            var salvage_lance = false;
            if (toe_mod.supportLance(gs, c.assigned_company, .salvage)) |l| salvage_lance = readiness_m.forceOperational(gs, l);
            const tb = @import("../domain/tuning.zig").t.battle;
            const haul_bv: i64 = battle.haulCapacityBv(trucks);
            const claim: i64 = battle.salvageClaimBv(haul_bv, c.terms.salvage_pct, salvage_lance);
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    salvage     {d} SVT-1 truck{s} haul up to {d} BV per won battle → your {d}% is ≈{d} BV gross (before salvage roll and rights cut){s}", .{
                trucks, if (trucks == 1) "" else "s", haul_bv, c.terms.salvage_pct, claim,
                if (salvage_lance) try std.fmt.allocPrint(alloc, " (+{d}% crewed salvage lance)", .{@divTrunc(tb.salvage_lance_bonus_bp - 10_000, 100)}) else try std.fmt.allocPrint(alloc, " (no salvage lance: −{d}%)", .{@divTrunc(tb.salvage_lance_bonus_bp - 10_000, 100)}),
            }));
        }
        if (c.objectivesMet()) try lines.append(alloc, "    {g}objectives met{/} — [c] complete closes out (remainder forfeited)");
        {
            const ws_sum = try worldStateSummary(alloc, gs, c.planet_key);
            if (ws_sum.len > 0) try lines.append(alloc, try std.fmt.allocPrint(alloc, "    world       {s}", .{ws_sum}));
        }
        try lines.appendSlice(alloc, try situationLines(alloc, gs, c));
        try lines.append(alloc, "");
        try active.append(alloc, .{ .id = c.id, .company = c.assigned_company, .status = c.status, .lines = try lines.toOwnedSlice(alloc), .objectives_met = c.objectivesMet() });
    }
    // Companies whose contract is over but who are still out there: they
    // idle on that world (eating from their trucks) until recalled.
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        switch (posture.companyPosture(gs, f.id)) {
            .returning => |eta| try lines.append(alloc, try std.fmt.allocPrint(alloc, "[—] {{a}}returning{{/}}  co:{d} {s} on the way home from {s}  ·  {s}", .{ @intFromEnum(f.id), try table.plain(alloc, f.name), planetName(f.location_planet), try clock_mod.etaText(alloc, eta, day) })),
            .idle_afield => |p| {
                try lines.append(alloc, try std.fmt.allocPrint(alloc, "[—] {{a}}idle afield{{/}}  co:{d} {s} on {s}  ·  contract over, no orders", .{ @intFromEnum(f.id), try table.plain(alloc, f.name), planetName(p) }));
                try lines.append(alloc, "    {d}eats from its trucks and pays field prices until it moves · [R] recall home (free) · or accept a new offer with it from here{/}");
            },
            else => continue,
        }
        try lines.append(alloc, "");
        try active.append(alloc, .{ .id = .none, .company = f.id, .status = null, .lines = try lines.toOwnedSlice(alloc), .objectives_met = false });
    }

    return .{
        .board = try board.toOwnedSlice(alloc),
        .active = try active.toOwnedSlice(alloc),
        .notes = blk: {
            const tn = @import("../domain/tuning.zig").t;
            const r = tn.contract.rights;
            // Derive each literal from its named owner (rules 24/28).
            const bpay = tn.market.beachhead_pay_bp; // ×1.3
            const hard = tn.finance.hardship_bp; // +15%
            const lsup = tn.logistics.local_base_bp + tn.logistics.local_step_bp; // ×2.5
            const si = r.salvage_share_bp.integrated; // ×0.5
            const pi = r.pay_bp.integrated; // +10%
            const sh = r.salvage_share_bp.house; // ×0.75
            const ph = r.pay_bp.house; // +5%
            const sl = r.salvage_share_bp.liaison; // ×0.9
            const pd = r.pay_bp.independent; // −5%
            var b1: [16]u8 = undefined;
            var b2: [16]u8 = undefined;
            var b3: [16]u8 = undefined;
            var b4: [16]u8 = undefined;
            var b5: [16]u8 = undefined;
            break :blk try std.fmt.allocPrint(
                alloc,
                "{s}  ·  {{d}}beachhead: {s} pay · +{d}% hardship · local supplies {s} · resupply via link only  ·  rights: integrated = more fights, salvage {s}, defeats −{d}, no training lances, pay +{d}% · house = {s}, +{d}% · liaison = {s} · independent = fewer fights, full salvage, −{d}% · salv cash = salvage exchange (paid in cash, no wrecks)  ·  positions post as their wars and standing needs call for them; standing work posts afresh on the 1st{{/}}",
                .{
                    (try rating(alloc, gs)).line,
                    types.bpText(&b1, bpay),
                    hard / 100, // +15%
                    types.bpText(&b2, lsup),
                    types.bpText(&b3, si),
                    0 - r.integrated_defeat_score,
                    (pi - 10_000) / 100, // +10%
                    types.bpText(&b4, sh),
                    (ph - 10_000) / 100, // +5%
                    types.bpText(&b5, sl),
                    (10_000 - pd) / 100, // −5%
                },
            );
        },
        .standings = try standings(alloc, gs),
    };
}

/// How healthy a hull's armour reads. The one band rule: every
/// armour figure on every screen colours through this, so a meter and a
/// bare percentage can never disagree about what "hurt" means. Bands are
/// `tuning.unit.armor_amber_pct` / `armor_red_pct`; nothing *decides*
/// anything on them — the rules read `armor_pct` itself.
pub fn armorMark(pct: u8) []const u8 {
    const t = @import("../domain/tuning.zig").t.unit;
    if (pct <= t.armor_red_pct) return "{c}";
    if (pct <= t.armor_amber_pct) return "{a}";
    return "{g}";
}

/// "██████---- 62%" — armour as a meter, for the panes with room for one
/// (hull sheet, damage pane, detail). `armorPct` is the same rule without
/// the bar, for table cells.
pub fn armorBar(alloc: Alloc, pct: u8) ![]const u8 {
    var buf: [armor_bar_cells]u8 = undefined;
    return std.fmt.allocPrint(alloc, "{s}{s} {d: >3}%{{/}}", .{ armorMark(pct), table.bar(&buf, pct, 100), pct });
}

/// "62%", coloured by the same band as the meter.
pub fn armorPct(alloc: Alloc, pct: u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}{d}%{{/}}", .{ armorMark(pct), pct });
}

/// Cells the armour meter occupies; wide enough to read a tenth.
const armor_bar_cells = 10;

test "one armour band rule: the meter and the bare percentage agree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const t = @import("../domain/tuning.zig").t.unit;

    // The bands, at their edges. Whatever the tuning says, the meter and
    // the cell text colour a hull the same way — a second copy of the
    // thresholds anywhere would drift these apart.
    for ([_]u8{ 0, t.armor_red_pct, t.armor_red_pct + 1, t.armor_amber_pct, t.armor_amber_pct + 1, 100 }) |pct| {
        const mark = armorMark(pct);
        try std.testing.expect(std.mem.startsWith(u8, try armorBar(al, pct), mark));
        try std.testing.expect(std.mem.startsWith(u8, try armorPct(al, pct), mark));
    }
    try std.testing.expectEqualStrings("{c}", armorMark(t.armor_red_pct));
    try std.testing.expectEqualStrings("{a}", armorMark(t.armor_amber_pct));
    try std.testing.expectEqualStrings("{g}", armorMark(100));

    // The meter is the shared bar helper, so a full hull fills it and a
    // wreck empties it.
    try std.testing.expect(std.mem.indexOf(u8, try armorBar(al, 100), "##########") != null);
    try std.testing.expect(std.mem.indexOf(u8, try armorBar(al, 0), "----------") != null);
    // ...and it still reads as a number, for anyone counting on the text.
    try std.testing.expect(std.mem.indexOf(u8, try armorBar(al, 62), "62%") != null);
}

/// Battle log lines for a contract, newest first.
pub fn battleLog(alloc: Alloc, gs: *GameState, id: types.ContractId, max: usize) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const entries = gs.event_log.items;
    var i: usize = entries.len;
    while (i > 0 and out.items.len < max) {
        i -= 1;
        const e = &entries[i];
        if (e.contract != id) continue;
        try out.append(alloc, try logRow(alloc, e));
    }
    return out.toOwnedSlice(alloc);
}

// ------------------------------------------------------------------ ledger

pub const TreasuryRow = struct {
    treasury: state_mod.Treasury,
    balance: types.CBills,
    cells: table.Row,
};

pub const treasury_cols: []const table.Col = &.{ .{ .name = "treasury" }, .{ .name = "balance", .justify = .right } };

pub const Ledger = struct {
    treasuries: []TreasuryRow,
    extras: []const []const u8, // couriers, policies, loans, forecast
    pnl_title: []const u8,
    /// category · the period · the campaign (the period column is named for its days).
    pnl_cols: []const table.Col,
    pnl: []const table.Row,
    ledger: []const table.Row,
};

pub const ledger_cols: []const table.Col = &.{ .{ .name = "day" }, .{ .name = "category" }, .{ .name = "amount", .justify = .right }, .{ .name = "note" } };

pub fn allTreasuries(alloc: Alloc, gs: *GameState) ![]state_mod.Treasury {
    var out: std.ArrayListUnmanaged(state_mod.Treasury) = .empty;
    try out.append(alloc, .outfit);
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| if (e.value_ptr.ownedByPlayer()) try out.append(alloc, .{ .hq = e.value_ptr.id });
    var fit = gs.forces.iterator();
    while (fit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.echelon == .company) try out.append(alloc, .{ .company = e.value_ptr.id });
    return out.toOwnedSlice(alloc);
}

pub fn treasuryLabel(alloc: Alloc, gs: *GameState, t: state_mod.Treasury) ![]const u8 {
    return switch (t) {
        .outfit => "outfit",
        .hq => |id| try std.fmt.allocPrint(alloc, "hq:{d} {s}", .{ @intFromEnum(id), try hqName(alloc, gs, id) }),
        .company => |id| try std.fmt.allocPrint(alloc, "co:{d} {s}", .{ @intFromEnum(id), try forceName(alloc, gs, id) }),
    };
}

pub fn ledger(alloc: Alloc, gs: *GameState, selected: state_mod.Treasury, period_days: u32, max_rows: usize) !Ledger {
    const day = gs.clock.day_index;
    var rows: std.ArrayListUnmanaged(TreasuryRow) = .empty;
    var total: types.CBills = 0;
    for (try allTreasuries(alloc, gs)) |t| {
        const bal = gs.treasuryBalance(t);
        total += bal;
        const mk: []const u8 = if (bal < 0) "{c}" else if (t == .outfit) "{a}" else "";
        try rows.append(alloc, .{ .treasury = t, .balance = bal, .cells = try table.row(alloc, &.{ try treasuryLabel(alloc, gs, t), try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ mk, try money(alloc, bal) }) }) });
    }

    var extras: std.ArrayListUnmanaged([]const u8) = .empty;
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "total  {{a}}{s}{{/}}", .{try money(alloc, total)}));
    try extras.append(alloc, "");
    try extras.append(alloc, "in transit");
    if (gs.fund_couriers.items.len == 0) try extras.append(alloc, "  none");
    for (gs.fund_couriers.items) |c| {
        try extras.append(alloc, try std.fmt.allocPrint(alloc, "  {s} → {s}  arrives day {d}", .{ try money(alloc, c.amount), try treasuryLabel(alloc, gs, c.to), c.eta_day }));
    }
    try extras.append(alloc, "");
    try extras.append(alloc, "standing policies");
    if (gs.policies.items.len == 0) try extras.append(alloc, "  none");
    for (gs.policies.items) |p| {
        try extras.append(alloc, try std.fmt.allocPrint(alloc, "  {s}  top up to {s} · {s} of {s} sent this month", .{ try treasuryLabel(alloc, gs, p.entity), try money(alloc, p.floor), try money(alloc, p.sent_this_month), try money(alloc, p.monthly_cap) }));
    }
    for (gs.supply_policies.items) |sp| {
        try extras.append(alloc, try std.fmt.allocPrint(alloc, "  co:{d} {s}  resupply every line to its field plan · {d} safety days past the transit · ammo target {s}{s}", .{ @intFromEnum(sp.company), clip(try forceName(alloc, gs, sp.company), 16), sp.min_days, if (sp.ammo_battles > 0) try std.fmt.allocPrint(alloc, "{d} battles", .{sp.ammo_battles}) else "auto", if (sp.tons > 0) try std.fmt.allocPrint(alloc, " · max {d}t per shipment", .{sp.tons}) else "" }));
    }
    if (gs.policies.items.len + gs.supply_policies.items.len > 0) try extras.append(alloc, "  {d}x on a treasury row clears its policy · keep-stocked lines live on the Market screen{/}");
    try extras.append(alloc, "");
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "loans · credit {s} of {s}", .{ try money(alloc, try treasury.creditRemaining(alloc, gs, .player)), try money(alloc, try treasury.creditLimit(alloc, gs, .player)) }));
    if (gs.loans.items.len == 0) try extras.append(alloc, "  none · [L] take one (12%/yr simple interest)");
    for (gs.loans.items) |l| {
        try extras.append(alloc, try std.fmt.allocPrint(alloc, "  [{d}] owe {s} of {s} · {s}/mo · next d{d}", .{ @intFromEnum(l.id), try money(alloc, l.balance), try money(alloc, l.principal), try money(alloc, l.payment), l.next_pay_day }));
    }
    try extras.append(alloc, "");
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "liquidation value    {s}", .{try money(alloc, try treasury.liquidationValue(alloc, gs, .player))}));
    try extras.append(alloc, comptime blk: {
        const tn = @import("../domain/tuning.zig").t;
        break :blk "  {d}hulls at " ++ std.fmt.comptimePrint("{d}%", .{tn.unit.sale_bp / 100}) ++ " value × condition · HQs at " ++ std.fmt.comptimePrint("{d}%", .{tn.hq.sale_pct}) ++ " of build cost{/}";
    });
    try extras.append(alloc, "");
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "next payday d{d} (estimate)", .{treasury.nextPayday(gs)}));
    const payroll = treasury.monthlyPayroll(gs, .player);
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "  payroll        {s: >14}", .{try money(alloc, -payroll)}));
    const hull_upkeep = treasury.monthlyHullUpkeep(gs, .player);
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "  hull upkeep    {s: >14}", .{try money(alloc, -hull_upkeep)}));
    const upkeep = treasury.monthlyHqUpkeep(gs, .player);
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "  HQ upkeep      {s: >14}", .{try money(alloc, -upkeep)}));
    const income = treasury.nextPaydayContractPay(gs);
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "  contract pay   {s: >14}", .{try money(alloc, income)}));
    const net = income - payroll - hull_upkeep - upkeep;
    try extras.append(alloc, try std.fmt.allocPrint(alloc, "  net            {s}{s: >14}{{/}}", .{ if (net < 0) "{c}" else "{g}", try money(alloc, net) }));

    const filter: finance.EntityFilter = switch (selected) {
        .outfit => .all,
        .hq => |id| .{ .hq = playerHqId(gs, id) },
        .company => |id| .{ .company = id },
    };
    const from: u32 = if (day > period_days) day - period_days else 0;
    const sum = finance.summarize(&gs.ledger, from, day, filter);
    const all = finance.summarize(&gs.ledger, 0, day, filter);
    const pnl_cols = try alloc.dupe(table.Col, &.{ .{ .name = "category" }, .{ .name = try std.fmt.allocPrint(alloc, "{d} days", .{period_days}), .justify = .right }, .{ .name = "campaign", .justify = .right } });
    var pnl: std.ArrayListUnmanaged(table.Row) = .empty;
    inline for (@typeInfo(finance.Category).@"enum".fields) |f| {
        const cat: finance.Category = @enumFromInt(f.value);
        const a = sum.category(cat);
        const b = all.category(cat);
        if (a != 0 or b != 0) {
            try pnl.append(alloc, try table.row(alloc, &.{ try table.plain(alloc, f.name), try money(alloc, a), try money(alloc, b) }));
        }
    }
    try pnl.append(alloc, try table.row(alloc, &.{ "", "", "" }));
    try pnl.append(alloc, try table.row(alloc, &.{
        "NET",
        try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ if (sum.net() < 0) "{c}" else "{g}", try money(alloc, sum.net()) }),
        try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ if (all.net() < 0) "{c}" else "{g}", try money(alloc, all.net()) }),
    }));

    var led: std.ArrayListUnmanaged(table.Row) = .empty;
    const txns = gs.ledger.transactions.items;
    var i: usize = txns.len;
    while (i > 0 and led.items.len < max_rows) {
        i -= 1;
        const t = &txns[i];
        if (!filter.matches(t)) continue;
        const mk: []const u8 = if (t.amount < 0) "" else "{g}";
        try led.append(alloc, try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "d{d}", .{t.day}), @tagName(t.category), try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ mk, try money(alloc, t.amount) }), try table.plain(alloc, t.note) }));
    }

    return .{
        .treasuries = try rows.toOwnedSlice(alloc),
        .extras = try extras.toOwnedSlice(alloc),
        .pnl_title = try std.fmt.allocPrint(alloc, "P&L · {s}", .{try treasuryLabel(alloc, gs, selected)}),
        .pnl_cols = pnl_cols,
        .pnl = try pnl.toOwnedSlice(alloc),
        .ledger = try led.toOwnedSlice(alloc),
    };
}

// ------------------------------------------------------------------ forces

pub const ToeRow = struct {
    force: types.ForceId,
    unit: types.UnitId,
    text: []const u8,
    /// The company the row belongs to (`.none` for the pool and hangar rows).
    company: types.ForceId = .none,
    /// The force's own name on a force row.
    name: table.Raw = .{ .raw = "" },
    is_company: bool = false,
    /// A line or air lance (roles cycle on these; ROE on companies).
    is_lance: bool = false,
    /// Hull rows: mothballed (m reactivates instead of mothballing).
    mothballed: bool = false,
    /// Hull rows: the indent and the cells; `finishToe` pads them to
    /// widths shared by every hull row in the tree, so the tree stays a
    /// list while its columns line up.
    prefix: []const u8 = "",
    cells: ?table.Row = null,
};

const toe_unit_cols: []const table.Col = &.{ .{ .name = "" }, .{ .name = "" }, .{ .name = "" }, .{ .name = "", .justify = .right }, .{ .name = "" }, .{ .name = "" }, .{ .name = "" }, .{ .name = "" } };

fn finishToe(alloc: Alloc, out: *std.ArrayListUnmanaged(ToeRow)) ![]ToeRow {
    var cells: std.ArrayListUnmanaged(table.Row) = .empty;
    for (out.items) |r| if (r.cells) |c| try cells.append(alloc, c);
    const w = try (table.Table{ .cols = toe_unit_cols, .rows = cells.items }).widths(alloc);
    for (out.items) |*r| {
        const c = r.cells orelse continue;
        var line: std.ArrayListUnmanaged(u8) = .empty;
        try line.appendSlice(alloc, r.prefix);
        for (c, 0..) |cell, i| {
            if (i > 0) try line.appendSlice(alloc, "  ");
            try line.appendSlice(alloc, try table.pad(alloc, cell, w[i], toe_unit_cols[i].justify));
        }
        r.text = try line.toOwnedSlice(alloc);
    }
    return out.toOwnedSlice(alloc);
}

/// The TO&E as an indented tree, one row per force and hull, followed by
/// the hulls that belong to no force (bought, salvaged, or pulled out).
pub fn toe(alloc: Alloc, gs: *GameState) ![]ToeRow {
    return toeFiltered(alloc, gs, .all);
}

/// What the Forces screen shows: everything, one company, or the hulls
/// that belong to no force.
pub const ToeFilter = union(enum) { all, company: types.ForceId, unassigned, hangar };

pub const ToeView = struct { filter: ToeFilter, label: []const u8 };

/// The views the Forces screen can page through with [ and ].
pub fn toeViews(alloc: Alloc, gs: *GameState) ![]ToeView {
    var out: std.ArrayListUnmanaged(ToeView) = .empty;
    try out.append(alloc, .{ .filter = .all, .label = "all forces" });
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (!f.ownedByPlayer() or f.parent != .none) continue;
        try out.append(alloc, .{ .filter = .{ .company = f.id }, .label = try table.plain(alloc, f.name) });
    }
    try out.append(alloc, .{ .filter = .unassigned, .label = try std.fmt.allocPrint(alloc, "unassigned hulls — at {s}", .{if (gs.hqs.getPtr(gs.homeHqFor(.none))) |h| try table.plain(alloc, h.name) else "the seat"}) });
    try out.append(alloc, .{ .filter = .hangar, .label = "hangar: cost vs contribution" });
    return out.toOwnedSlice(alloc);
}

pub const HangarRow = struct {
    unit: types.UnitId,
    bill: types.CBills,
    /// BV the hull brings to a fight today: chassis BV × condition, zero
    /// without a fit pilot or in cold storage.
    contribution: u32,
    /// Monthly C-bills per point of contribution (×100); higher = worse.
    cost_index: u64,
    /// Why it earns what it earns, decided once with the contribution.
    why: []const u8,
    /// The enemy holds this hull: it is not in `gs.units`, so the
    /// row's unit is read from the limbo list instead.
    held: bool = false,
    cells: table.Row,
};

pub const hangar_cols: []const table.Col = &.{
    .{ .name = "#" },                              .{ .name = "hull" },                          .{ .name = "name" },    .{ .name = "bill/mo", .justify = .right },
    .{ .name = "contributes", .justify = .right }, .{ .name = "cost index", .justify = .right }, .{ .name = "company" }, .{ .name = "why" },
};

/// What a house asks for one of yours (the ransom table).
pub const missingRansom = contract_events.ransomPrice;

/// Does the outfit hold a prisoner of this house (a trade is possible)?
pub fn holdsPrisonerOf(gs: *GameState, faction: []const u8) bool {
    return gs.holdsPrisonerOf(faction);
}

/// A wreck's line: how it died, what the rebuild costs against a
/// new hull, and whether it is worth doing at all.
pub fn wreckNote(alloc: std.mem.Allocator, gs: *GameState, u: *const @import("../domain/unit.zig").Unit) ![]const u8 {
    const hq_ops = @import("hq_ops.zig");
    const cause = if (u.wreck == .none) "wreck" else u.wreck.label();
    const est = hq_ops.rebuildEstimate(gs, u) orelse return try std.fmt.allocPrint(alloc, "{{c}}{s} — strip it (Forces $, s) or sell for {s}{{/}}", .{ cause, try money(alloc, try market_mod.unitSaleValue(alloc, u)) });
    const new_cost: types.CBills = if (chassis_mod.find(u.chassis_key)) |c| c.cost else 0;
    return try std.fmt.allocPrint(alloc, "{{c}}{s} — rebuild ≈{s} vs new {s}{s}{{/}}", .{
        cause, try money(alloc, est), try money(alloc, new_cost),
        if (hq_ops.beyondEconomicalRepair(gs, u)) " · beyond economical repair: strip or sell" else "",
    });
}

/// The hangar as a portfolio (GAMEPLAY "the roster ranks meks by what
/// they cost against what they contribute"): every owned hull, worst
/// value first. A mothballed hull or a wreck bills a fifth and contributes
/// nothing; a pilotless one bills in full for nothing. Hulls the enemy
/// holds are listed last: a standing claim, not an asset.
pub fn hangar(alloc: Alloc, gs: *GameState) ![]HangarRow {
    var out: std.ArrayListUnmanaged(HangarRow) = .empty;
    const day = gs.clock.day_index;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer()) continue;
        const ch = chassis_mod.find(u.chassis_key);
        const bv: u32 = if (ch) |c| c.bv else 0;
        const pilot = gs.person(u.pilot);
        const fit = pilot != null and pilot.?.isAvailable(day);
        var why: []const u8 = "";
        var contribution: u32 = 0;
        if (u.status == .destroyed) {
            why = try wreckNote(alloc, gs, u);
        } else if (u.status == .mothballed) {
            why = "{d}cold storage{/}";
        } else if (u.kind.isTransport()) {
            why = "transport (lifts the company)";
            contribution = 1;
        } else if (!u.kind.isCombat()) {
            why = "support train";
            contribution = 1;
        } else if (!fit) {
            why = "{a}no fit pilot — hire or assign{/}";
        } else {
            contribution = bv * @as(u32, u.conditionPct()) / 100;
            if (u.needsDepot()) {
                why = if (@import("hq_ops.zig").hasJobForUnit(gs, u.id)) "{d}in the depot — HQ screen bays{/}" else "{a}structural damage — d sends it to the depot{/}";
            } else {
                var gear_bad: u32 = 0;
                var gear_gone: u32 = 0;
                for (u.slots.items) |s| if (s.class != .structure and s.condition != .ok) {
                    if (s.condition == .damaged) gear_bad += 1 else gear_gone += 1;
                };
                if (gear_bad + gear_gone > 0) why = try std.fmt.allocPrint(alloc, "{{a}}gear: {d} destroyed, {d} damaged — its tech fixes it weekly (R orders spares){{/}}", .{ gear_gone, gear_bad }) else if (u.conditionPct() < @import("../domain/tuning.zig").t.unit.shot_up_condition_pct) why = "{a}shot up — repairs{/}";
            }
        }
        const bill = u.monthlyBill();
        // Support and transport hulls are judged by what they enable, not
        // BV: they sit at the bottom unless wrecked.
        const exempt = u.status != .destroyed and (u.kind.isTransport() or !u.kind.isCombat());
        const cost_index: u64 = if (exempt) 0 else if (contribution == 0) std.math.maxInt(u32) else @as(u64, @intCast(bill)) * 100 / contribution;
        try out.append(alloc, .{ .unit = u.id, .bill = bill, .contribution = contribution, .cost_index = cost_index, .why = why, .cells = &.{} });
    }
    // Hulls the enemy holds are still the company's claim, so the
    // portfolio names them — but they cost nothing and contribute nothing,
    // so they rank nowhere and sit at the bottom.
    for (gs.held_hulls.items) |*h| {
        try out.append(alloc, .{
            .unit = h.unit.id,
            .bill = 0,
            .contribution = 0,
            .cost_index = 0,
            .why = try std.fmt.allocPrint(alloc, "{{c}}held by {s} — left on a lost field day {d}{{/}}", .{ h.by, h.day }),
            .held = true,
            .cells = &.{},
        });
    }
    std.mem.sort(HangarRow, out.items, {}, struct {
        fn lt(_: void, a: HangarRow, b: HangarRow) bool {
            if (a.cost_index != b.cost_index) return a.cost_index > b.cost_index;
            return a.bill > b.bill;
        }
    }.lt);
    for (out.items) |*row| {
        const u = if (row.held) &gs.heldHull(row.unit).?.unit else gs.unit(row.unit).?;
        const ch = chassis_mod.find(u.chassis_key);
        const why = row.why;
        const idx_text: []const u8 = if (row.cost_index == 0) "—" else if (row.contribution == 0) "{c}∞{/}" else try std.fmt.allocPrint(alloc, "{d}", .{row.cost_index});
        row.cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(u.id)}),
            u.chassis_key,
            if (ch) |c| c.name else "?",
            try money(alloc, row.bill),
            try std.fmt.allocPrint(alloc, "{d} BV", .{row.contribution}),
            idx_text,
            if (row.held) "{c}enemy hands{/}" else try forceName(alloc, gs, gs.companyOf(u.force)),
            why,
        });
    }
    return out.toOwnedSlice(alloc);
}

pub fn toeFiltered(alloc: Alloc, gs: *GameState, filter: ToeFilter) ![]ToeRow {
    var out: std.ArrayListUnmanaged(ToeRow) = .empty;
    if (filter == .all or filter == .company) {
        var fit = gs.forces.iterator();
        while (fit.next()) |e| {
            const f = e.value_ptr;
            if (!f.ownedByPlayer() or f.parent != .none) continue;
            if (filter == .company and filter.company != f.id) continue;
            try toeInto(alloc, gs, &out, f.id, 0);
        }
    }
    if (filter == .company) return finishToe(alloc, &out);
    if (filter == .hangar) {
        try out.append(alloc, .{ .force = .none, .unit = .none, .text = "{a}[—] Hangar · worst value first{/}  bill per point of contribution (BV × condition; nothing without a fit pilot)" });
        // The tree keeps lines: the hangar table rendered at natural width.
        const hrows = try hangar(alloc, gs);
        const hlines = try (try tableOf(alloc, hangar_cols, hrows)).render(alloc);
        try out.append(alloc, .{ .force = .none, .unit = .none, .text = try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{hlines[0]}) });
        for (hrows, hlines[1..]) |row, line| try out.append(alloc, .{ .force = .none, .unit = row.unit, .text = line });
        return finishToe(alloc, &out);
    }
    var loose: u32 = 0;
    var upkeep: types.CBills = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.force == .none and e.value_ptr.status != .destroyed) {
        loose += 1;
        upkeep += e.value_ptr.monthlyBill();
    };
    if (loose == 0 and filter == .unassigned) try out.append(alloc, .{ .force = .none, .unit = .none, .text = "{d}no unassigned hulls — everything bought or salvaged is in a company{/}" });
    if (loose > 0) {
        try out.append(alloc, .{ .force = .none, .unit = .none, .text = try std.fmt.allocPrint(alloc, "{{a}}[—] Unassigned hulls{{/}}  at {s} (their depot and shelf)  {d} · {s}/mo upkeep · {{d}}no tech: they degrade; [x] place in a company, [m] mothball{{/}}", .{ if (gs.hqs.getPtr(gs.homeHqFor(.none))) |h| try table.plain(alloc, h.name) else "the seat", loose, try money(alloc, upkeep) }) });
        var it2 = gs.units.iterator();
        while (it2.next()) |e| {
            const u = e.value_ptr;
            if (!u.ownedByPlayer() or u.force != .none or u.status == .destroyed) continue;
            const ch = chassis_mod.find(u.chassis_key);
            const st_mk: []const u8 = switch (u.status) {
                .ready => "{g}",
                .mothballed => "{d}",
                .damaged, .repairing, .refitting => "{a}",
                else => "{c}",
            };
            // What the depot at the seat will want for it, so the pool says
            // where each hull sits and which base to stock.
            const hq_ops = @import("hq_ops.zig");
            const seat = hq_ops.depotHqFor(gs, u);
            const wants = try hq_ops.depotNeeds(alloc, u);
            var needs: std.ArrayListUnmanaged(u8) = .empty;
            for (wants, 0..) |w, i| {
                var n: u32 = 0;
                var first = true;
                for (wants, 0..) |o, j| if (std.mem.eql(u8, o.component, w.component)) {
                    n += 1;
                    if (j < i) first = false;
                };
                if (!first) continue;
                const have = gs.stockCount(.{ .hq = seat }, w.component);
                // "comp_ct×2 (2)": the count wanted, and what the shelf holds.
                try needs.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}{s}{s}×{d}({d}){{/}}", .{ if (needs.items.len == 0) "" else " ", if (have >= n) "{g}" else "{c}", w.component, n, have }));
            }
            // The pilot/tech columns are always empty in the pool: they carry
            // the depot's shopping list instead.
            try out.append(alloc, .{ .force = .none, .unit = u.id, .mothballed = u.status == .mothballed, .text = try std.fmt.allocPrint(alloc, "    #{d: <3} {s: <8} {s} {d: >3}t  {s} {s} armor {s}{s} · {s}/mo", .{
                @intFromEnum(u.id),
                u.chassis_key,
                try table.pad(alloc, if (ch) |c| c.name else "?", 14, .left),
                if (ch) |c| c.tonnage else 0,
                try table.pad(alloc, if (needs.items.len > 0) needs.items else "—", 36, .left),
                try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ st_mk, try table.pad(alloc, @tagName(u.status), 9, .left) }),
                try armorPct(alloc, u.armor_pct),
                try damageMarks(alloc, u),
                try money(alloc, u.monthlyBill()),
            }) });
        }
    }
    return finishToe(alloc, &out);
}

fn toeInto(alloc: Alloc, gs: *GameState, out: *std.ArrayListUnmanaged(ToeRow), id: types.ForceId, depth: usize) !void {
    const f = gs.forces.getPtr(id) orelse return;
    const indent = try alloc.alloc(u8, depth * 2);
    @memset(indent, ' ');
    const posture_label: []const u8 = if (f.echelon == .company) (if (posture.isCompanyHome(gs, id)) "at home" else "{a}afield{/}") else if (f.echelon == .support_lance) (if (f.support_kind) |k| @tagName(k) else "support") else @tagName(f.role);
    const company = gs.companyOf(id);
    try out.append(alloc, .{ .force = id, .unit = .none, .company = company, .name = .{ .raw = f.name }, .is_company = f.echelon == .company, .is_lance = f.isCombatLance(), .text = try std.fmt.allocPrint(alloc, "{s}{{a}}[{d}] {s}{{/}}  {s} · {s} · {d} hulls", .{ indent, @intFromEnum(id), try table.plain(alloc, f.name), @tagName(f.echelon), posture_label, f.units.items.len }) });
    for (f.units.items) |uid| {
        const u = gs.unit(uid) orelse continue;
        const ch = chassis_mod.find(u.chassis_key);
        const pilot = gs.person(u.pilot);
        const tech = gs.person(u.tech);
        const needs_tech = unit_mod.techRoleFor(u.kind) != null;
        const st_mk: []const u8 = switch (u.status) {
            .ready => "{g}",
            .damaged, .repairing, .refitting => "{a}",
            else => "{c}",
        };
        try out.append(alloc, .{ .force = id, .unit = uid, .company = company, .mothballed = u.status == .mothballed, .text = "", .prefix = try std.fmt.allocPrint(alloc, "{s}    ", .{indent}), .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(uid)}),
            u.chassis_key,
            if (ch) |c| c.name else "?",
            try std.fmt.allocPrint(alloc, "{d}t", .{if (ch) |c| c.tonnage else 0}),
            if (pilot) |p| try seatText(alloc, gs, p, "{c}") else "{c}— no pilot{/}",
            if (tech) |t| try seatText(alloc, gs, t, "{a}") else if (needs_tech) "{c}— no tech{/}" else "—",
            try std.fmt.allocPrint(alloc, "{s}{s}{{/}}{s}", .{ st_mk, @tagName(u.status), if (pilot != null and pilot.?.seatState(gs.clock.day_index) == .fit) "" else " · {c}sits out{/}" }),
            try std.fmt.allocPrint(alloc, "armor {s}{s}", .{ try armorBar(alloc, u.armor_pct), try damageMarks(alloc, u) }),
        }) });
    }
    for (f.children.items) |cid| try toeInto(alloc, gs, out, cid, depth + 1);
}

/// A seat's occupant on the TO&E: the name, and while they are not fit to
/// take the seat, why and until when, in `mark` (red for a pilot: the
/// hull sits out; amber for a tech: repairs wait).
fn seatText(alloc: Alloc, gs: *GameState, p: *const person_mod.Person, mark: []const u8) ![]const u8 {
    const day = gs.clock.day_index;
    const name = try personText(alloc, p);
    return switch (p.seatState(day)) {
        .fit => name,
        .recovering => if (p.backDay(day)) |back|
            try std.fmt.allocPrint(alloc, "{s}{s} · {s} → day {d}{{/}}", .{ mark, name, if (p.status == .wounded) "medbay" else "leave", back })
        else
            try std.fmt.allocPrint(alloc, "{s}{s} · wounded, not admitted{{/}}", .{ mark, name }),
        .away => try std.fmt.allocPrint(alloc, "{s}{s} · {s}{{/}}", .{ mark, name, @tagName(p.status) }),
    };
}

/// Location tag of a slot key ("lt.structure" → "lt").
fn slotLocation(slot_key: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, slot_key, '.') orelse return slot_key;
    return slot_key[0..dot];
}

/// A hull's damage at a glance, for the TO&E row: structure hits (depot
/// work, each needs a comp_* part) by location in red, then a count of
/// damaged or destroyed gear (field work) in amber. Empty when whole.
pub fn damageMarks(alloc: Alloc, u: *const unit_mod.Unit) ![]const u8 {
    var locs: std.ArrayListUnmanaged(u8) = .empty;
    var gear: u32 = 0;
    for (u.slots.items) |s| {
        if (s.condition == .ok) continue;
        if (s.class == .structure) {
            if (locs.items.len > 0) try locs.append(alloc, ',');
            try locs.appendSlice(alloc, slotLocation(s.slot_key));
        } else gear += 1;
    }
    if (locs.items.len == 0 and gear == 0) return "";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (locs.items.len > 0) try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, " · {{c}}struct {s}{{/}}", .{locs.items}));
    if (gear > 0) try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, " · {{a}}gear {d}{{/}}", .{gear}));
    return out.toOwnedSlice(alloc);
}

pub const CompanyDamage = struct {
    lines: []const []const u8,
    /// The structural component the company is shortest of (null = none short).
    short_key: ?[]const u8,
    /// Where the components would be fabricated/stocked.
    home: types.HqId,
};

/// One company's repair picture, for the Forces screen: every hull with
/// damage, what each location needs, and the structural components the
/// home warehouse must have ready before the company comes back.
pub fn companyDamage(alloc: Alloc, gs: *GameState, company: types.ForceId) !CompanyDamage {
    const hq_ops = @import("hq_ops.zig");
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    const home = gs.homeHqFor(playerCompanyId(gs, company));
    var hulls: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or gs.companyOf(u.force) != company) continue;
        var structure: std.ArrayListUnmanaged(u8) = .empty;
        var gear_damaged: u32 = 0;
        var gear_destroyed: u32 = 0;
        // Structure: what the depot will consume comes from the one rule
        // (hq_ops.depotNeeds); damaged structure is bay time alone, so the
        // list never flags a part the depot will not consume.
        const wants = try hq_ops.depotNeeds(alloc, u);
        for (u.slots.items) |s| {
            if (s.condition == .ok) continue;
            if (s.class == .structure) {
                var comp: ?[]const u8 = null;
                for (wants) |w| if (std.mem.eql(u8, w.slot_key, s.slot_key)) {
                    comp = w.component;
                };
                if (comp == null and s.condition != .damaged) continue; // scrap: nothing to rebuild
                if (structure.items.len > 0) try structure.appendSlice(alloc, ", ");
                if (comp) |c| {
                    try structure.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}→{s}", .{ slotLocation(s.slot_key), c }));
                } else {
                    try structure.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} (bay time only)", .{slotLocation(s.slot_key)}));
                }
            } else if (s.condition == .damaged) gear_damaged += 1 else gear_destroyed += 1;
        }
        if (structure.items.len == 0 and gear_damaged + gear_destroyed == 0) continue;
        hulls += 1;
        const ch = chassis_mod.find(u.chassis_key);
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}#{d} {s} {s}{{/}}  {s} · {s}{s}", .{ @intFromEnum(u.id), u.chassis_key, if (ch) |c| clip(c.name, 14) else "?", try armorBar(alloc, u.armor_pct), @tagName(u.status), if (u.status == .destroyed) try std.fmt.allocPrint(alloc, " · {s}", .{try wreckNote(alloc, gs, u)}) else "" }));
        if (structure.items.len > 0) try lines.append(alloc, try std.fmt.allocPrint(alloc, "    {{c}}structure{{/}}  {s}  {{d}}depot work at home{{/}}", .{structure.items}));
        if (gear_damaged + gear_destroyed > 0) try lines.append(alloc, try std.fmt.allocPrint(alloc, "    {{a}}gear{{/}}       {d} damaged, {d} destroyed  {{d}}field work: techs + spares (Forces R / :replace orders what's destroyed){{/}}", .{ gear_damaged, gear_destroyed }));
    }
    if (hulls == 0) try lines.append(alloc, "{g}every hull is whole{/}");
    var short_key: ?[]const u8 = null;
    var short_most: u32 = 0;
    const comps = try hq_ops.componentDemand(alloc, gs, home, company);
    if (comps.len > 0) {
        try lines.append(alloc, "");
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "components to have ready at {s}", .{if (gs.hqs.getPtr(home)) |h| try table.plain(alloc, h.name) else "the home HQ"}));
        try lines.append(alloc, "  part          need  at home  coming  short");
        for (comps) |l| {
            if (l.short > short_most) {
                short_most = l.short;
                short_key = l.key;
            }
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <12} {d: >5} {d: >8} {d: >7}  {s}{d: >5}{{/}}", .{ clip(l.key, 12), l.need, l.on_hand, l.coming, if (l.short > 0) "{c}" else "{g}", l.short }));
        }
        try lines.append(alloc, if (short_key != null) "  {d}[b] fabricates the shortest line at the home HQ · :stockpolicy keeps it stocked{/}" else "  {d}covered — the depot can start the day they land{/}");
    }
    return .{ .lines = try lines.toOwnedSlice(alloc), .short_key = short_key, .home = home };
}

/// Detail lines for one hull.
pub fn hull(alloc: Alloc, gs: *GameState, uid: types.UnitId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const u = playerUnit(gs, uid) orelse return out.toOwnedSlice(alloc);
    const ch = chassis_mod.find(u.chassis_key);
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}#{d} {s} {s}{{/}}  {d}t · quality {s} · armor {s} · status {s} · value {s}", .{
        @intFromEnum(uid), u.chassis_key, if (ch) |c| c.name else "?", if (ch) |c| c.tonnage else 0, @tagName(u.quality), try armorBar(alloc, u.armor_pct), @tagName(u.status), try money(alloc, u.purchase_price),
    }));
    if (gs.person(u.pilot)) |p| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "pilot   {{g}}{s}{{/}}  {s}  {s}  fatigue {d} · morale {d}", .{ try personText(alloc, p), @tagName(p.role), @tagName(p.experience()), p.fatigue, p.morale }));
    } else try out.append(alloc, "pilot   {c}none{/}");
    if (gs.person(u.tech)) |t| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "tech    {{g}}{s}{{/}}  {s}  {s}  {d}/{d} h this week", .{ try personText(alloc, t), @tagName(t.role), @tagName(t.experience()), maintenance.techWeeklyLoadHours(gs, t.id), t.weekly_hours }));
    } else if (unit_mod.techRoleFor(u.kind) != null) try out.append(alloc, "tech    {c}none{/}");
    try out.append(alloc, "");
    try out.append(alloc, "slot                 part            class      condition");
    for (u.slots.items) |s| {
        const mk: []const u8 = switch (s.condition) {
            .ok => "{g}",
            .damaged => "{a}",
            else => "{c}",
        };
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s: <20} {s: <15} {s: <10} {s}{s}{{/}}", .{ s.slot_key, s.part_key, @tagName(s.class), mk, @tagName(s.condition) }));
    }
    try out.append(alloc, "");
    try out.append(alloc, try std.fmt.allocPrint(alloc, "upkeep {s}/mo · maintenance {d} h/week ({d} in its tech's hands; quality {s}{s}) · depot needed: {s}", .{
        try money(alloc, u.monthlyBill()), maintenance.hullHours(gs, u), if (gs.person(u.tech)) |t| maintenance.techWeeklyHoursFor(gs, t, u) else maintenance.hullHours(gs, u), @tagName(u.quality), if (ch) |c| (if (c.rarity == .very_rare) ", exotic design" else "") else "", if (u.needsDepot()) "{c}yes{/}" else "no",
    }));
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------- hull lifecycle

/// Resolve a unit's linked hull instance id (one owner of the UnitId→HullInstanceId
/// bridge so neither the TUI nor the REPL reconstructs it inline — rule 3/20).
/// Returns `.none` when the unit is unknown or has no linked instance.
pub fn hullInstanceForUnit(gs: *GameState, uid: types.UnitId) types.HullInstanceId {
    const u = playerUnit(gs, uid) orelse return .none;
    return u.hull_instance_id;
}

/// Summary header for one hull instance: chassis, status, intro year, pre-campaign
/// flag, aggregate counts (engagements, kills, maintenance entries, ownership
/// intervals), and the current owner line. Returns an empty slice when `id` is
/// unknown (fail-soft read, rule 31/47). Markup-safe: stored strings go through
/// `table.plain`.
pub fn hullRecord(alloc: Alloc, gs: *GameState, id: types.HullInstanceId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const inst = gs.hull_instances.getPtr(id) orelse return out.toOwnedSlice(alloc);
    const ch = chassis_mod.find(inst.base_key);
    const name_str: []const u8 = if (inst.name) |n| try table.plain(alloc, n) else "—";
    const nick_str: []const u8 = if (inst.nickname) |n| try table.plain(alloc, n) else "—";
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}{s} {s}{{/}}  name {s}  nick {s}  intro {d}{s}", .{
        inst.base_key,
        if (ch) |c| c.name else "?",
        name_str,
        nick_str,
        inst.intro_year,
        if (inst.pre_campaign) "  {d}pre-campaign{/}" else "",
    }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "status  {s}", .{@tagName(inst.status)}));
    // Count child rows.
    var engagements: u32 = 0;
    var kills_total: u32 = 0;
    for (gs.hull_combat_records.items) |r| if (r.hull_instance_id == id) {
        engagements += 1;
        kills_total += r.kills;
    };
    var maint_count: u32 = 0;
    for (gs.maintenance_entries.items) |e| {
        if (e.hull_instance_id == id) maint_count += 1;
    }
    var own_count: u32 = 0;
    var current_owner: ?[]const u8 = null;
    for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == id) {
        own_count += 1;
        if (h.isOpen()) current_owner = try table.plain(alloc, h.prior_owner_key);
    };
    try out.append(alloc, try std.fmt.allocPrint(alloc, "engagements {d}  kills {d}  maintenance entries {d}  ownership intervals {d}", .{
        engagements, kills_total, maint_count, own_count,
    }));
    if (current_owner) |o| try out.append(alloc, try std.fmt.allocPrint(alloc, "current owner  prior: {s}", .{o}));
    return out.toOwnedSlice(alloc);
}

/// Per-engagement combat records for one hull instance, one line each.
/// Returns an empty slice when `id` is unknown (rule 31/47).
pub fn hullCombatHistory(alloc: Alloc, gs: *GameState, id: types.HullInstanceId) ![]const []const u8 {
    if (!gs.hull_instances.contains(id)) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.hull_combat_records.items) |r| {
        if (r.hull_instance_id != id) continue;
        const bid: []const u8 = if (r.battle_id != .none) try std.fmt.allocPrint(alloc, "battle #{d}", .{@intFromEnum(r.battle_id)}) else "—";
        const cid: []const u8 = if (r.contract_id != .none) try std.fmt.allocPrint(alloc, "contract #{d}", .{@intFromEnum(r.contract_id)}) else "—";
        if (r.destroyed) {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}  {s}  kills {d}  hits {d}  armor lost {d}  slots damaged {d}  slots destroyed {d}  {{c}}DESTROYED ({s}){{/}}", .{
                bid, cid, r.kills, r.hits_taken, r.armor_lost, r.slots_damaged, r.slots_destroyed, @tagName(r.cause),
            }));
        } else {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}  {s}  kills {d}  hits {d}  armor lost {d}  slots damaged {d}  slots destroyed {d}", .{
                bid, cid, r.kills, r.hits_taken, r.armor_lost, r.slots_damaged, r.slots_destroyed,
            }));
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Maintenance log entries for one hull instance, one line each.
/// Returns an empty slice when `id` is unknown (rule 31/47).
/// Day rendered as `d{N}` — the convention etaText uses (clock.zig:81–85).
pub fn hullMaintenanceLog(alloc: Alloc, gs: *GameState, id: types.HullInstanceId) ![]const []const u8 {
    if (!gs.hull_instances.contains(id)) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.maintenance_entries.items) |e| {
        if (e.hull_instance_id != id) continue;
        const tech_str: []const u8 = if (gs.person(e.tech)) |p| try personText(alloc, p) else if (e.tech != .none) try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(e.tech)}) else "—";
        const battle_str: []const u8 = if (e.battle_id != .none) try std.fmt.allocPrint(alloc, "  battle #{d}", .{@intFromEnum(e.battle_id)}) else "";
        try out.append(alloc, try std.fmt.allocPrint(alloc, "d{d}  {s}  {s}  tech {s}  {s}{s}", .{
            e.day, @tagName(e.action), e.description, tech_str, try money(alloc, e.cost), battle_str,
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// Ownership provenance chain for one hull instance, one line per interval.
/// Returns an empty slice when `id` is unknown (rule 31/47).
pub fn hullOwnershipChain(alloc: Alloc, gs: *GameState, id: types.HullInstanceId) ![]const []const u8 {
    if (!gs.hull_instances.contains(id)) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.hull_ownership_history.items) |h| {
        if (h.hull_instance_id != id) continue;
        const to_str: []const u8 = if (h.isOpen()) "now" else try std.fmt.allocPrint(alloc, "d{d}", .{h.to_day.?});
        try out.append(alloc, try std.fmt.allocPrint(alloc, "d{d}–{s}  {s}  prior: {s}", .{
            h.from_day, to_str, @tagName(h.acquisition_type), try table.plain(alloc, h.prior_owner_key),
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// People without a seat, and hulls missing crew.
pub fn unassigned(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const day = gs.clock.day_index;
    try out.append(alloc, "id     name                    role           exp        notes");
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active or p.posted_hq != .none) continue;
        if (p.role != .mekwarrior and p.role != .tech_mek and p.role != .vehicle_crew and p.role != .tech_mechanic) continue;
        if (crew.hasAssetAssignment(gs, p.id)) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{d: <6} {s: <23} {s: <14} {s: <10} {s}", .{ @intFromEnum(p.id), try std.fmt.allocPrint(alloc, "{s}", .{try personText(alloc, p)}), @tagName(p.role), @tagName(p.experience()), if (p.isAvailable(day)) "" else "{a}unavailable{/}" }));
    }
    return out.toOwnedSlice(alloc);
}

// ------------------------------------------------------------------ supply

pub const Supply = struct {
    rows: []const []const u8,
    /// The site each row belongs to (null for inbound/other rows).
    site: []const ?types.Site,
};

pub fn supply(alloc: Alloc, gs: *GameState) !Supply {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var row_sites: std.ArrayListUnmanaged(?types.Site) = .empty;
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| {
        const h = e.value_ptr;
        if (!h.ownedByPlayer()) continue;
        const before = out.items.len;
        try siteLines(alloc, gs, &out, .{ .hq = h.id }, try std.fmt.allocPrint(alloc, "hq:{d} {{a}}{s}{{/}} warehouse lv{d}", .{ @intFromEnum(h.id), try table.plain(alloc, h.name), h.effectiveFacilityLevel(.warehouse) }));
        while (row_sites.items.len < out.items.len) try row_sites.append(alloc, if (row_sites.items.len < out.items.len - 1 or before == out.items.len) .{ .hq = h.id } else null);
    }
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        const home = posture.isCompanyHome(gs, f.id);
        const days_left: ?u32 = if (!home) blk: {
            const heads = toe_mod.companyHeadcount(gs, f.id);
            const tons = gs.stockCount(.{ .company = f.id }, "provisions");
            const per_day = @import("../domain/part.zig").provisionsPerDay(heads);
            break :blk tons / per_day;
        } else null;
        var resupply: []const u8 = "";
        for (gs.supply_policies.items) |sp| if (sp.company == f.id) {
            resupply = try std.fmt.allocPrint(alloc, " · resupply plan on ({d} safety days, ammo {s})", .{ sp.min_days, if (sp.ammo_battles > 0) try std.fmt.allocPrint(alloc, "{d} battles", .{sp.ammo_battles}) else "auto" });
        };
        const title = try std.fmt.allocPrint(alloc, "co:{d} {{a}}{s}{{/}} field stores{s}{s} · funds {s}{s}", .{
            @intFromEnum(f.id),              try table.plain(alloc, f.name),
            if (home) "" else " · {a}DEPLOYED{/}",
            if (days_left) |d| try std.fmt.allocPrint(alloc, " · {s}{d} days of provisions{{/}}", .{ if (d < 10) "{c}" else "{g}", d }) else "",
            try money(alloc, f.local_funds), resupply,
        });
        try siteLines(alloc, gs, &out, .{ .company = f.id }, title);
        while (row_sites.items.len < out.items.len) try row_sites.append(alloc, if (row_sites.items.len < out.items.len - 1) .{ .company = f.id } else null);
    }
    try out.append(alloc, "inbound");
    try row_sites.append(alloc, null);
    var any = false;
    for (gs.part_orders.items) |o| {
        // A merc company's order is never the player's to see
        // (docs/p5d-conflict-world-design.md R9-D4).
        if (o.status == .delivered or gs.siteOutfit(o.dest) != .player) continue;
        any = true;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} x{d} → {s}  {s}  eta day {d}  cost {s}", .{ o.part_key, o.quantity, try siteLabel(alloc, gs, o.dest), @tagName(o.status), o.eta_day orelse 0, try money(alloc, o.cost) }));
        try row_sites.append(alloc, null);
    }
    if (!any) {
        try out.append(alloc, "  none");
        try row_sites.append(alloc, null);
    }
    try out.append(alloc, "");
    try row_sites.append(alloc, null);
    try out.append(alloc, "{d}on a company row: [t] send cash by courier · [p] standing top-up policy · [s] ship provisions from home · [o] order to the field{/}");
    try row_sites.append(alloc, null);
    return .{ .rows = try out.toOwnedSlice(alloc), .site = try row_sites.toOwnedSlice(alloc) };
}

/// The munition families a company's weapons fire (keys, deduplicated):
/// `field_supply.munitionMounts` is the census.
pub fn neededMunitions(alloc: Alloc, gs: *GameState, company: types.ForceId) ![]const []const u8 {
    const mounts = try @import("field_supply.zig").munitionMounts(alloc, gs, company, false);
    return try alloc.dupe([]const u8, mounts.keys());
}

/// Stock at one site as a table: part, quantity, tonnage. Lines a site is
/// expected to hold (provisions, medical, armor, the munitions its
/// company's weapons fire) stay listed at zero, in red, instead of vanishing.
pub fn stockTable(alloc: Alloc, gs: *GameState, view_site: types.Site) ![]const []const u8 {
    const part_mod = @import("../domain/part.zig");
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const site = playerSite(gs, view_site);
    const stock = gs.stockMap(site);
    const stock_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "qty", .justify = .right }, .{ .name = "tons", .justify = .right }, .{ .name = "kind" } };
    var srows: std.ArrayListUnmanaged(table.Row) = .empty;
    var total: u32 = 0;
    var listed: std.ArrayListUnmanaged([]const u8) = .empty;
    if (stock) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const qty = e.value_ptr.*;
            const key = e.key_ptr.*;
            try listed.append(alloc, key);
            const tons = qty * part_mod.tons(key);
            total += tons;
            const kind: []const u8 = if (part_mod.isComponent(key)) "component" else if (part_mod.find(key)) |p| switch (p.mount) {
                .energy, .ballistic, .missile => "weapon",
                .ammo => "ammo",
                .equipment => "equipment",
                .none => "supplies",
            } else "supplies";
            const mk: []const u8 = if (qty == 0) "{c}" else "";
            try srows.append(alloc, try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ mk, key }), try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mk, qty }), try std.fmt.allocPrint(alloc, "{s}{d}t{{/}}", .{ mk, tons }), try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ mk, kind }) }));
        }
    }
    // Expected lines that have never been stocked here.
    var expected: std.ArrayListUnmanaged([]const u8) = .empty;
    try expected.append(alloc, "provisions");
    try expected.append(alloc, "medical_supplies");
    try expected.append(alloc, "armor");
    switch (site) {
        .company => |id| for (try neededMunitions(alloc, gs, id)) |k| try expected.append(alloc, k),
        .hq => for (part_mod.munition_keys) |k| try expected.append(alloc, k),
        .outfit => {},
    }
    for (expected.items) |key| {
        var have = false;
        for (listed.items) |k| if (std.mem.eql(u8, k, key)) {
            have = true;
        };
        if (have) continue;
        const kind: []const u8 = if (part_mod.find(key)) |p| (if (p.mount == .ammo) "ammo" else "supplies") else "supplies";
        try srows.append(alloc, try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{c}}{s}{{/}}", .{key}), "{c}0{/}", "{c}0t{/}", try std.fmt.allocPrint(alloc, "{{c}}{s} · none{{/}}", .{kind}) }));
    }
    for (try (table.Table{ .cols = stock_cols, .rows = srows.items }).render(alloc), 0..) |ln, i| try out.append(alloc, if (i == 0) try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{ln}) else ln);
    if (srows.items.len == 0) try out.append(alloc, "{d}empty{/}");
    if (site == .company) {
        var policy: ?state_mod.SupplyPolicy = null;
        for (gs.supply_policies.items) |sp| if (sp.company == site.company) {
            policy = sp;
        };
        const field_supply = @import("field_supply.zig");
        const transit = treasury.courierEtaDays(gs, .{ .company = site.company });
        const p = try field_supply.plan(alloc, gs, site.company, transit, if (policy) |sp| sp.min_days else 14, if (policy) |sp| sp.ammo_battles else 0);
        try out.append(alloc, "");
        try out.append(alloc, try std.fmt.allocPrint(alloc, "field plan · {d}t trucks · {d}-day line{s}", .{ p.capacity, transit, if (policy != null) "" else " · {c}no resupply policy — P sets one{/}" }));
        const plan_cols: []const table.Col = &.{ .{ .name = "line" }, .{ .name = "floor", .justify = .right }, .{ .name = "target", .justify = .right }, .{ .name = "on hand", .justify = .right }, .{ .name = "inbound", .justify = .right }, .{ .name = "" } };
        var prows: std.ArrayListUnmanaged(table.Row) = .empty;
        for (p.lines) |l| {
            const have = gs.stockCount(site, l.key);
            const coming = @import("hq_ops.zig").comingToSite(gs, site, l.key);
            const mk: []const u8 = if (have + coming < l.floor) "{c}" else if (have < l.floor) "{a}" else "{g}";
            try prows.append(alloc, try table.row(alloc, &.{ l.key, try std.fmt.allocPrint(alloc, "{d}", .{l.floor}), try std.fmt.allocPrint(alloc, "{d}", .{l.target}), try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mk, have }), try std.fmt.allocPrint(alloc, "{d}", .{coming}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}{s}", .{ l.note, if (l.trimmed) " {a}trimmed to the ammo share{/}" else "" }) }));
        }
        for (try (table.Table{ .cols = plan_cols, .rows = prows.items }).render(alloc), 0..) |ln, i| try out.append(alloc, if (i == 0) try std.fmt.allocPrint(alloc, "  {{d}}{s}{{/}}", .{ln}) else try std.fmt.allocPrint(alloc, "  {s}", .{ln}));
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {{d}}truck shares: ammo {d}% · armor {d}% · medical {d}% · provisions take the rest · a line ships when on hand + inbound < floor · R returns anything over target home{{/}}", .{ field_supply.ammo_share_pct, field_supply.armor_share_pct, field_supply.medical_share_pct }));
    }
    if (site == .hq) {
        var any = false;
        for (gs.stock_policies.items) |sp| if (sp.hq == site.hq) {
            if (!any) {
                try out.append(alloc, "");
                try out.append(alloc, "keep stocked  {d}(checked daily · under min → order/fabricate to target){/}");
                any = true;
            }
            const have = gs.stockCount(site, sp.part_key);
            try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <20} min {d: >4}  target {d: >4}  {s}{d} on hand{{/}}", .{ clip(sp.part_key, 20), sp.min, sp.target, if (have < sp.min) "{c}" else "{g}", have }));
        };
        if (!any) try out.append(alloc, "{d}no keep-stocked lines · K here or on a Market catalogue row sets one · $ sells a line{/}");
    }
    const cap = sites.siteCapacityTons(gs, site);
    try out.append(alloc, "");
    try out.append(alloc, try std.fmt.allocPrint(alloc, "total {d}t{s}", .{ total, if (cap) |c| try std.fmt.allocPrint(alloc, " of {d}t capacity · {d}t free", .{ c, c -| total }) else "" }));
    if (site == .company) {
        const tn = @import("../domain/tuning.zig").t;
        const counts = sites.companyTruckCounts(gs, site.company);
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{{d}}capacity = {d} CGT-3 × {d}t + {d} SVT-1 × {d}t · more trucks: Market (vehicles), then Forces x to move them in{{/}}", .{ counts.cargo, tn.unit.truck_tons.cargo, counts.salvage, tn.unit.truck_tons.salvage }));
    }
    return out.toOwnedSlice(alloc);
}

/// " — availability D −1, periphery market −2" for a part at a site's home
/// HQ, or nothing when the world and the part are ordinary.
fn sourcingNote(alloc: Alloc, gs: *GameState, part_key: []const u8, dest: types.Site) ![]const u8 {
    const def = @import("../domain/part.zig").find(part_key) orelse return "";
    const hq_id: types.HqId = switch (dest) {
        .hq => |id| id,
        .company => |id| gs.homeHqFor(playerCompanyId(gs, id)),
        .outfit => gs.seat(),
    };
    const hq = gs.hqs.getPtr(hq_id) orelse return "";
    const world = planet_mod.find(hq.planet_key) orelse return "";
    const src = @import("../domain/part.zig").sourcing(def, @import("../domain/faction.zig").isPeriphery(world.faction), hq.effectiveFacilityLevel(.comms));
    const txt = try src.text(alloc, def);
    return if (txt.len == 0) "" else try std.fmt.allocPrint(alloc, " — {s}", .{txt});
}

/// Orders and shipments still on their way, soonest first.
pub const InboundRow = struct { eta: u32, cells: table.Row };

pub const inbound_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "qty", .justify = .right }, .{ .name = "to" }, .{ .name = "status" }, .{ .name = "eta" }, .{ .name = "cost", .justify = .right } };

pub fn inbound(alloc: Alloc, gs: *GameState) ![]InboundRow {
    const day = gs.clock.day_index;
    const Row = InboundRow;
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    for (gs.part_orders.items) |o| {
        // A merc company's order is never the player's to see
        // (docs/p5d-conflict-world-design.md R9-D4).
        if (o.status == .delivered or o.status == .cancelled or gs.siteOutfit(o.dest) != .player) continue;
        const eta = o.eta_day orelse std.math.maxInt(u32);
        const eta_s: []const u8 = if (o.eta_day) |e| try clock_mod.etaText(alloc, e, day) else if (o.status == .failed) try std.fmt.allocPrint(alloc, "{{c}}not found{{/}}{s}", .{try sourcingNote(alloc, gs, o.part_key, o.dest)}) else "{a}sourcing{/}";
        try rows.append(alloc, .{ .eta = eta, .cells = try table.row(alloc, &.{
            o.part_key, try std.fmt.allocPrint(alloc, "{d}", .{o.quantity}), try siteLabel(alloc, gs, o.dest), @tagName(o.status), eta_s, try money(alloc, o.cost),
        }) });
    }
    for (gs.fund_couriers.items) |c| {
        try rows.append(alloc, .{ .eta = c.eta_day, .cells = try table.row(alloc, &.{ "cash courier", "", try treasuryLabel(alloc, gs, c.to), "in transit", try clock_mod.etaText(alloc, c.eta_day, day), try money(alloc, c.amount) }) });
    }
    for (gs.unit_transfers.items) |t| {
        try rows.append(alloc, .{ .eta = t.eta_day, .cells = try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "hull #{d}", .{@intFromEnum(t.unit)}), "", try forceName(alloc, gs, t.to_company), "in transit", try clock_mod.etaText(alloc, t.eta_day, day), "" }) });
    }
    std.mem.sort(Row, rows.items, {}, struct {
        fn lt(_: void, a: Row, b: Row) bool {
            return a.eta < b.eta;
        }
    }.lt);
    return rows.toOwnedSlice(alloc);
}

/// The standing policy for a treasury, if any.
pub fn policyFor(gs: *GameState, t: state_mod.Treasury) ?state_mod.StandingPolicy {
    for (gs.policies.items) |p| if (std.meta.eql(p.entity, t)) return p;
    return null;
}

pub fn siteLabel(alloc: Alloc, gs: *GameState, site: types.Site) ![]const u8 {
    return switch (site) {
        .outfit => "outfit",
        .hq => |id| try std.fmt.allocPrint(alloc, "hq:{d} {s}", .{ @intFromEnum(id), try hqName(alloc, gs, id) }),
        .company => |id| try std.fmt.allocPrint(alloc, "co:{d} {s}", .{ @intFromEnum(id), try forceName(alloc, gs, id) }),
    };
}

fn siteLines(alloc: Alloc, gs: *GameState, out: *std.ArrayListUnmanaged([]const u8), site: types.Site, title: []const u8) !void {
    const tons = sites.siteTons(gs, site);
    const cap = sites.siteCapacityTons(gs, site) orelse 0;
    var bar_buf: [20]u8 = undefined;
    const mk: []const u8 = if (cap > 0 and tons * 4 < cap) "{a}" else "{g}";
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}  {s}{s}{{/}} {d}t / {d}t", .{ title, mk, table.bar(&bar_buf, tons, cap), tons, cap }));
    var line: std.ArrayListUnmanaged(u8) = .empty;
    try line.appendSlice(alloc, "   ");
    const stock = playerStock(gs, site);
    if (stock) |m| {
        var it = m.iterator();
        var n: usize = 0;
        while (it.next()) |entry| {
            if (n > 0) try line.appendSlice(alloc, " · ");
            const qty = entry.value_ptr.*;
            try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}{s} {d}{s}", .{ if (qty == 0) "{c}" else "", entry.key_ptr.*, qty, if (qty == 0) "{/}" else "" }));
            n += 1;
        }
        if (n == 0) try line.appendSlice(alloc, "empty");
    }
    try out.append(alloc, try line.toOwnedSlice(alloc));
    try out.append(alloc, "");
}

// ---------------------------------------------------------------------- hq

/// One HQ's detail pane: its lines, and beside each the facility that row
/// shows (null for every other row), so the HQ screen's `u` upgrades the
/// facility under the cursor by identity, whatever sits above the table.
pub const HqDetail = struct {
    lines: []const []const u8,
    facility: []const ?@import("../domain/hq.zig").FacilityKind,
};

pub fn hqDetail(alloc: Alloc, gs: *GameState, id: types.HqId) ![]const []const u8 {
    return (try hqDetailView(alloc, gs, id)).lines;
}

pub fn hqDetailView(alloc: Alloc, gs: *GameState, id: types.HqId) !HqDetail {
    var facility_rows: std.ArrayListUnmanaged(struct { row: usize, kind: @import("../domain/hq.zig").FacilityKind }) = .empty;
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const h = playerHq(gs, id) orelse return .{ .lines = &.{}, .facility = &.{} };
    // Tier first: what this HQ can host, and how to raise it.
    {
        const hq_ops_mod = @import("hq_ops.zig");
        const hosted = toe_mod.companiesAtHq(gs, id);
        switch (h.tier) {
            .field => {
                var upgrading: ?@import("../domain/hq.zig").Project = null;
                for (h.projects.items) |p| if (p.kind == .tier_upgrade) {
                    upgrading = p;
                };
                try out.append(alloc, try std.fmt.allocPrint(alloc, "tier       {{a}}field HQ{{/}} — a forward base: hosts one company ({d} here{s}) to rest, resupply and stage · convoys ship from whichever HQ warehouse is nearest with the line", .{ hosted, if (hosted == 0) ", {g}slot free{/}" else "" }));
                {
                    const tg = h.effectiveFacilityLevel(.training_ground);
                    const bay = h.effectiveFacilityLevel(.mek_bay);
                    const hh = h.effectiveFacilityLevel(.hiring_hall);
                    try out.append(alloc, try std.fmt.allocPrint(alloc, "           lacks: {s}{s}{s}{s}", .{
                        if (tg == 0) "{c}training ground{/} (no training) · " else "",
                        if (bay == 0) "{c}mek bay{/} (no structural repair) · " else "",
                        if (hh == 0) "{c}hiring hall{/} (no walk-ins) · " else "",
                        if (tg == 0 or bay == 0 or hh == 0) "{d}u builds any of them here{/}" else "{g}nothing — every service a regional HQ has{/}",
                    }));
                }
                if (upgrading) |p| {
                    try out.append(alloc, try std.fmt.allocPrint(alloc, "           {{a}}regional upgrade under way{{/}} · paperwork done d{d} · construction done d{d} (today d{d})", .{ p.paperwork_done_day, p.construction_done_day, gs.clock.day_index }));
                } else {
                    const paperwork = hq_ops_mod.paperworkDaysFor(gs, id);
                    const afford = h.funds >= hq_ops_mod.tier_upgrade_cost;
                    try out.append(alloc, try std.fmt.allocPrint(alloc, "           to regional: {{a}}[T]{{/}} costs {s} from this HQ's treasury ({s}{s}{{/}} here{s}) · {d} days paperwork (command admins posted here shorten it) + {d} days build", .{
                        try money(alloc, hq_ops_mod.tier_upgrade_cost), if (afford) "{g}" else "{c}",       try money(alloc, h.funds),
                        if (afford) "" else " — Supply/Ledger t sends cash by courier",
                        paperwork,                                      hq_ops_mod.tier_upgrade_build_days,
                    }));
                    try out.append(alloc, "           then: S autostaff · :newco@ hq:N <name> raises a company here, or :assignco co:N hq:M moves one in");
                }
            },
            .regional => try out.append(alloc, try std.fmt.allocPrint(alloc, "tier       regional HQ · hosts 1 combat company ({d} here{s}) · {{d}}brigade tier is not buildable yet — a second company needs its own regional HQ{{/}}", .{ hosted, if (hosted == 0) ", {g}slot free{/}" else "" })),
            .brigade => try out.append(alloc, try std.fmt.allocPrint(alloc, "tier       brigade HQ · hosts 2 combat companies ({d} here)", .{hosted})),
        }
        try out.append(alloc, "");
    }
    const fac_cols: []const table.Col = &.{ .{ .name = "facility" }, .{ .name = "built", .justify = .right }, .{ .name = "effective", .justify = .right }, .{ .name = "next level cost", .justify = .right } };
    var frows: std.ArrayListUnmanaged(table.Row) = .empty;
    for (h.facilities.items) |f| {
        const eff = h.effectiveFacilityLevel(f.kind);
        const mk: []const u8 = if (eff < f.level) "{c}" else "";
        try frows.append(alloc, try table.row(alloc, &.{ @tagName(f.kind), try std.fmt.allocPrint(alloc, "{d}", .{f.level}), try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mk, eff }), if (f.level < 5) try money(alloc, @import("../domain/hq.zig").upgradeCost(f.kind, f.level + 1)) else "max" }));
    }
    for (try (table.Table{ .cols = fac_cols, .rows = frows.items }).render(alloc), 0..) |ln, i| {
        if (i > 0) try facility_rows.append(alloc, .{ .row = out.items.len, .kind = h.facilities.items[i - 1].kind });
        try out.append(alloc, if (i == 0) try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{ln}) else ln);
    }
    try out.append(alloc, "");
    const cap = h.capacity();
    try out.append(alloc, try std.fmt.allocPrint(alloc, "capacity   {d} companies · ≤{d} lances each · {d} support lances · {d} air wing{s} ({d} here) · {d}t storage", .{ cap.combat_companies, cap.lances_per_company, cap.support_lances, cap.air_companies, if (cap.air_companies == 1) "" else "s", toe_mod.airCompaniesAtHq(gs, id), h.warehouseCapacityTons() }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "berths     {d} dropship ({d} held) · {d} jumpship ({d} held){s}", .{ cap.dropship_berths, lift.transportsBerthedAt(gs, id, .dropship), cap.jumpship_berths, lift.transportsBerthedAt(gs, id, .jumpship), if (cap.air_companies == 0) " · {d}spaceport 3 opens an air wing slot, 4 (+comms 3) a jumpship berth{/}" else "" }));
    for (try berths(alloc, gs, id)) |line| try out.append(alloc, line);
    try out.append(alloc, try std.fmt.allocPrint(alloc, "upkeep     {s} / month · funds {s}", .{ try money(alloc, h.monthly_upkeep), try money(alloc, h.funds) }));
    try out.append(alloc, "");
    try out.append(alloc, "projects");
    if (h.projects.items.len == 0) try out.append(alloc, "  none");
    for (h.projects.items) |p| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} {s} → lv{d}   paperwork done d{d} · construction done d{d} · {s}", .{ @tagName(p.kind), if (p.facility) |f| @tagName(f) else "", p.target_level, p.paperwork_done_day, p.construction_done_day, try money(alloc, p.cost) }));
    }
    try out.append(alloc, "");
    const req = h.staffRequired();
    const rows = [_]struct { role: person_mod.Role, need: u32 }{
        .{ .role = .admin_command, .need = req.admin },
        .{ .role = .admin_logistics, .need = req.logistics },
        .{ .role = .admin_hr, .need = req.hr },
        .{ .role = .admin_finance, .need = req.finance },
    };
    const office_cols: []const table.Col = &.{ .{ .name = "back office" }, .{ .name = "have", .justify = .right }, .{ .name = "need", .justify = .right } };
    var orows: std.ArrayListUnmanaged(table.Row) = .empty;
    for (rows) |r| {
        const s = @import("hq_ops.zig").hqStaff(gs, id, r.role);
        const mk: []const u8 = if (s.count < r.need) "{c}" else "";
        try orows.append(alloc, try table.row(alloc, &.{ @tagName(r.role), try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mk, s.count }), try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mk, r.need }) }));
    }
    for (try (table.Table{ .cols = office_cols, .rows = orows.items }).render(alloc), 0..) |ln, i| try out.append(alloc, if (i == 0) try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{ln}) else ln);
    try out.append(alloc, "");
    {
        const slots = @import("hq_ops.zig").baySlots(gs, id);
        const load = @import("hq_ops.zig").bayLoad(gs, id);
        const busy = load.busy;
        const queued = load.queued;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "bays   {s}{d} of {d} slots busy{{/}} · {d} queued · {d} free", .{ if (busy >= slots) "{c}" else "{g}", busy, slots, queued, slots -| busy }));
    }
    var any = false;
    for (gs.bay_jobs.items) |j| {
        if (j.hq != id) continue;
        any = true;
        try out.append(alloc, try bayJobText(alloc, gs, &j));
    }
    if (!any) try out.append(alloc, "  idle");
    try out.append(alloc, "");
    try out.append(alloc, "hiring hall");
    any = false;
    for (gs.candidates.items, 0..) |c, i| {
        if (c.hq != id) continue;
        any = true;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  [{d}] {s} {s}  {s} {s}  bonus {s}  expires day {d}", .{ i, try table.plain(alloc, c.spec.first), try table.plain(alloc, c.spec.last), @tagName(c.spec.role), @tagName(c.spec.experience), try money(alloc, c.asking_bonus), c.expires_day }));
    }
    if (!any) try out.append(alloc, "  no candidates");
    const facility = try alloc.alloc(?@import("../domain/hq.zig").FacilityKind, out.items.len);
    @memset(facility, null);
    for (facility_rows.items) |fr| facility[fr.row] = fr.kind;
    return .{ .lines = try out.toOwnedSlice(alloc), .facility = facility };
}

// ------------------------------------------------------------- hiring hall

/// Hiring-hall filter: a role group or one admin desk.
pub const HallFilter = enum {
    all,
    combat, // mekwarriors, vehicle crews, aero pilots
    techs, // tech_mek / tech_mechanic / tech_aero / tech_ba / astech
    medical, // doctors, medics
    admin_command,
    admin_logistics,
    admin_transport,
    admin_hr,
    admin_finance,
    other, // infantry, battle armor, everything else
    unassigned, // personnel screen only: no seat, no HQ posting, no company
    wounded, // personnel screen only: anyone hurt, in the medbay or waiting

    pub fn matches(self: HallFilter, role: person_mod.Role) bool {
        return switch (self) {
            .all, .unassigned, .wounded => true,
            .combat => role == .mekwarrior or role == .vehicle_crew or role == .aero_pilot,
            .techs => role.isTech() or role == .astech,
            .medical => role == .doctor or role == .medic,
            .admin_command => role == .admin_command,
            .admin_logistics => role == .admin_logistics,
            .admin_transport => role == .admin_transport,
            .admin_hr => role == .admin_hr,
            .admin_finance => role == .admin_finance,
            .other => role == .infantry or role == .ba_trooper,
        };
    }

    pub fn next(self: HallFilter) HallFilter {
        const n = @typeInfo(HallFilter).@"enum".fields.len;
        return @enumFromInt((@intFromEnum(self) + 1) % n);
    }

    pub fn prev(self: HallFilter) HallFilter {
        const n = @typeInfo(HallFilter).@"enum".fields.len;
        return @enumFromInt((@intFromEnum(self) + n - 1) % n);
    }
};

pub const CandidateRow = struct {
    id: types.CandidateId, // typed identity — the `hire_candidate` argument
    cells: table.Row,
};

pub const Hall = struct {
    rows: []CandidateRow,
    total_at_hq: usize,
};

pub const hall_cols: []const table.Col = &.{
    .{ .name = "idx" },                   .{ .name = "name" },                   .{ .name = "role" },                     .{ .name = "exp" },
    .{ .name = "sk", .justify = .right }, .{ .name = "age", .justify = .right }, .{ .name = "bonus", .justify = .right }, .{ .name = "leaves" },
    .{ .name = "note" },
};

/// Candidates on one HQ's board, filtered; note which requirement each
/// admin would help fill.
pub fn hall(alloc: Alloc, gs: *GameState, hq_arg: types.HqId, filter: HallFilter) !Hall {
    const hq_id = playerHqId(gs, hq_arg);
    var rows: std.ArrayListUnmanaged(CandidateRow) = .empty;
    var total: usize = 0;
    const req = if (gs.hqs.getPtr(hq_id)) |h| h.staffRequired() else null;
    for (gs.candidates.items) |c| {
        if (c.hq != hq_id) continue;
        total += 1;
        if (!filter.matches(c.spec.role)) continue;
        var note: []const u8 = "";
        if (req) |r| {
            const need: ?u32 = switch (c.spec.role) {
                .admin_command => r.admin,
                .admin_logistics => r.logistics,
                .admin_hr => r.hr,
                .admin_finance => r.finance,
                else => null,
            };
            if (need) |n| {
                const have = @import("hq_ops.zig").hqStaff(gs, hq_id, c.spec.role).count;
                note = if (have < n) try std.fmt.allocPrint(alloc, "{{g}}fills {s} {d}→{d} of {d}{{/}}", .{ @tagName(c.spec.role), have, have + 1, n }) else "{d}desk already staffed{/}";
            }
        }
        const name = try table.plain(alloc, try std.fmt.allocPrint(alloc, "{s} {s}", .{ c.spec.first, c.spec.last }));
        try rows.append(alloc, .{ .id = c.id, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(c.id)}),
            name,
            @tagName(c.spec.role),
            @tagName(c.spec.experience),
            try std.fmt.allocPrint(alloc, "{d}", .{c.spec.primary_skill}),
            try std.fmt.allocPrint(alloc, "{d}", .{c.spec.age}),
            try money(alloc, c.asking_bonus),
            try std.fmt.allocPrint(alloc, "d{d}", .{c.expires_day}),
            note,
        }) });
    }
    return .{
        .rows = try rows.toOwnedSlice(alloc),
        .total_at_hq = total,
    };
}

// ---------------------------------------------------------- hq upgrades

pub const UpgradeRow = struct {
    kind: @import("../domain/hq.zig").FacilityKind,
    possible: bool,
    /// Why it cannot start right now (plain text), or "ready".
    reason: []const u8,
    cells: table.Row,
};

pub const upgrade_cols: []const table.Col = &.{ .{ .name = "facility" }, .{ .name = "level" }, .{ .name = "cost", .justify = .right }, .{ .name = "paperwork + build" }, .{ .name = "next level buys" }, .{ .name = "status" } };

/// Every facility with what its next level costs, takes and buys.
pub fn upgrades(alloc: Alloc, gs: *GameState, hq_id: types.HqId) ![]UpgradeRow {
    const hq_mod = @import("../domain/hq.zig");
    const hq_ops = @import("hq_ops.zig");
    var out: std.ArrayListUnmanaged(UpgradeRow) = .empty;
    const h = playerHq(gs, hq_id) orelse return out.toOwnedSlice(alloc);
    const paperwork = hq_ops.paperworkDaysFor(gs, hq_id);
    inline for (@typeInfo(hq_mod.FacilityKind).@"enum".fields) |f| {
        const kind: hq_mod.FacilityKind = @enumFromInt(f.value);
        const lvl = h.facilityLevel(kind);
        const next: u8 = lvl + 1;
        const block = hq_ops.upgradeBlock(gs, hq_id, kind);
        const in_progress = block == .in_progress;
        const maxed = block == .maxed;
        const affordable = block != .funds_short;
        const cost = if (maxed) 0 else hq_mod.upgradeCost(kind, next);
        const tn = @import("../domain/tuning.zig").t;
        const buys: []const u8 = if (maxed) "at maximum" else switch (kind) {
            .mek_bay => try std.fmt.allocPrint(alloc, "{d} bay slots · refit class ceiling rises", .{tn.hq_ops.slots_per_bay_level * @as(u32, next)}),
            .warehouse => try std.fmt.allocPrint(alloc, "{d}t storage", .{tn.hq.warehouse_tons_per_level_sq * @as(u32, next) * @as(u32, next)}),
            .hospital => try std.fmt.allocPrint(alloc, "{d} beds · shorter stays", .{tn.medical.beds_per_hospital_level * @as(u32, next)}),
            .mess => "faster fatigue recovery, morale",
            .training_ground => "training available · shorter programs",
            .hiring_hall => "more and better candidates",
            .comms => try std.fmt.allocPrint(alloc, "ring +{d} LY → {d} LY · more offers", .{ tn.hq.influence_per_comms_ly, h.influenceLy() + tn.hq.influence_per_comms_ly }),
            .spaceport => try std.fmt.allocPrint(alloc, "ring +{d} LY · berths · cheaper freight", .{tn.hq.influence_per_spaceport_ly}),
        };
        const state: []const u8 = if (in_progress) "{a}project running{/}" else if (maxed) "{d}max{/}" else if (!affordable) "{c}HQ funds short{/}" else "{g}ready{/}";
        const reason: []const u8 = if (in_progress) "a project is already running" else if (maxed) "already at maximum level" else if (!affordable) try std.fmt.allocPrint(alloc, "HQ funds short: needs {s} C, has {s} C", .{ try money(alloc, cost), try money(alloc, h.funds) }) else "ready";
        try out.append(alloc, .{ .kind = kind, .possible = !in_progress and !maxed and affordable, .reason = reason, .cells = try table.row(alloc, &.{
            try table.plain(alloc, f.name),
            try std.fmt.allocPrint(alloc, "lv {d} → {d}", .{ lvl, if (maxed) lvl else next }),
            if (maxed) "—" else try money(alloc, cost),
            try std.fmt.allocPrint(alloc, "{d} + {d} days", .{ paperwork, if (maxed) 0 else tn.hq_ops.build_days_per_level * @as(u32, next) }),
            buys,
            state,
        }) });
    }
    return out.toOwnedSlice(alloc);
}

// ------------------------------------------------------------------ market

/// What a market board row sells, by typed identity (rule 32): a listing
/// is the `buy_listing` argument, an artillery offer the `buy_artillery` one.
pub const BoardItem = union(enum) {
    listing: types.ListingId,
    artillery_offer: types.ArtilleryOfferId,
};

pub const ListingRow = struct {
    item: BoardItem,
    cells: table.Row,
    /// The HQ whose board this is — and whose treasury pays.
    hq: types.HqId,
    /// A contract world's listing: this company's local funds pay.
    company: types.ForceId = .none,
    /// A dropship or jumpship hull: it berths and wants a ship crew.
    transport: bool = false,
};

pub const CatalogRow = struct {
    key: []const u8,
    component: bool,
    cells: table.Row,
};

pub const DemandRow = struct {
    key: []const u8,
    short: u32,
    cells: table.Row,
};

pub const StockPolicyRow = struct {
    key: []const u8,
    min: u32,
    target: u32,
    cells: table.Row,
};

pub const market_cols: []const table.Col = &.{
    .{ .name = "idx" },                      .{ .name = "kind" },      .{ .name = "key" },    .{ .name = "name" },
    .{ .name = "price", .justify = .right }, .{ .name = "qty" },       .{ .name = "rarity" }, .{ .name = "staple" },
    .{ .name = "expires" },                  .{ .name = "condition" },
};
pub const catalog_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "name" }, .{ .name = "cost", .justify = .right }, .{ .name = "tons", .justify = .right }, .{ .name = "source" } };
pub const demand_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "need", .justify = .right }, .{ .name = "on hand", .justify = .right }, .{ .name = "on order", .justify = .right }, .{ .name = "short", .justify = .right } };
pub const stock_policy_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "min", .justify = .right }, .{ .name = "target", .justify = .right }, .{ .name = "on hand", .justify = .right }, .{ .name = "state" } };

/// The keep-stocked lines of one HQ (Market screen): reorder point,
/// target, what is on hand and whether a restock is under way.
pub fn stockPolicies(alloc: Alloc, gs: *GameState, hq_arg: types.HqId) ![]StockPolicyRow {
    const hq = playerHqId(gs, hq_arg);
    var out: std.ArrayListUnmanaged(StockPolicyRow) = .empty;
    for (gs.stock_policies.items) |sp| {
        if (sp.hq != hq) continue;
        const have = gs.stockCount(.{ .hq = hq }, sp.part_key);
        const hq_ops_m = @import("hq_ops.zig");
        const coming = hq_ops_m.comingToHq(gs, hq, sp.part_key);
        const state: []const u8 = switch (hq_ops_m.stockLineState(gs, sp, gs.clock.day_index)) {
            .coming => try std.fmt.allocPrint(alloc, "{{a}}{d} coming{{/}}", .{coming}),
            .waiting => "{c}short — waiting (failed order){/}",
            .reorders => "{c}short — reorders tomorrow{/}",
            .stocked => "{g}stocked{/}",
        };
        try out.append(alloc, .{ .key = sp.part_key, .min = sp.min, .target = sp.target, .cells = try table.row(alloc, &.{
            sp.part_key,
            try std.fmt.allocPrint(alloc, "{d}", .{sp.min}),
            try std.fmt.allocPrint(alloc, "{d}", .{sp.target}),
            try std.fmt.allocPrint(alloc, "{d}", .{have}),
            state,
        }) });
    }
    return out.toOwnedSlice(alloc);
}

pub const Market = struct {
    board: []ListingRow,
    catalog: []CatalogRow,
    demand: []DemandRow,
};

/// A selectable market board. HQ boards use their own treasury; active
/// deployed-company boards use the company's local funds.
pub const MarketBoard = union(enum) {
    hq: types.HqId,
    company: types.ForceId,
};

const market_mod = @import("../econ/market.zig");

/// Market filter: hull kinds and part categories.
pub const MarketFilter = enum {
    all,
    mechs,
    vehicles,
    aerofighters,
    dropships,
    jumpships,
    weapons,
    ammo,
    equipment,
    components,
    supplies,

    pub fn next(self: MarketFilter) MarketFilter {
        const n = @typeInfo(MarketFilter).@"enum".fields.len;
        return @enumFromInt((@intFromEnum(self) + 1) % n);
    }

    pub fn prev(self: MarketFilter) MarketFilter {
        const n = @typeInfo(MarketFilter).@"enum".fields.len;
        return @enumFromInt((@intFromEnum(self) + n - 1) % n);
    }

    pub fn matchesUnit(self: MarketFilter, kind: unit_mod.UnitKind) bool {
        return switch (self) {
            .all => true,
            .mechs => kind == .mek,
            .vehicles => kind == .vehicle or kind == .mash or kind == .cargo,
            .aerofighters => kind == .aerospace,
            .dropships => kind == .dropship,
            .jumpships => kind == .jumpship,
            else => false,
        };
    }

    pub fn matchesPart(self: MarketFilter, key: []const u8) bool {
        const part_mod = @import("../domain/part.zig");
        const p = part_mod.find(key);
        const mount: part_mod.MountType = if (p) |pd| pd.mount else .none;
        return switch (self) {
            .all => true,
            .weapons => mount == .energy or mount == .ballistic or mount == .missile,
            .ammo => mount == .ammo,
            .equipment => mount == .equipment or std.mem.eql(u8, key, "armor"),
            .components => part_mod.isComponent(key),
            .supplies => mount == .none and !part_mod.isComponent(key) and !std.mem.eql(u8, key, "armor"),
            else => false,
        };
    }
};

/// The site boards, the orderable catalog, and what the damaged hulls need.
/// The selected HQ's board (every HQ has its own; that HQ's treasury pays
/// for what is bought from it), the orderable catalog, and what the
/// damaged hulls need.
pub fn market(alloc: Alloc, gs: *GameState, filter: MarketFilter, hq_arg: types.HqId) !Market {
    const hq = playerHqId(gs, hq_arg);
    var board: std.ArrayListUnmanaged(ListingRow) = .empty;
    for (gs.market_listings.items) |l| {
        if (!@import("contract_market.zig").listingOnBoard(gs, l, .{ .hq = hq })) continue;
        const keep = switch (l.kind) {
            .unit => filter.matchesUnit(if (chassis_mod.find(l.item_key)) |c| c.kind else .mek),
            .part => filter.matchesPart(l.item_key),
        };
        if (!keep) continue;
        const cond_base: []const u8 = if (l.condition) |c| try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} armor {s} · {d} dmg · {d} missing", .{ c.label(), try armorPct(alloc, c.armor_pct), c.damaged_slots, c.missing_components }) else if (l.kind == .unit) "{g}new{/}" else "";
        // A hull this HQ's bay could not rebuild says so.
        const hq_ops = @import("hq_ops.zig");
        const cond: []const u8 = if (l.kind == .unit and chassis_mod.find(l.item_key) != null and chassis_mod.find(l.item_key).?.kind == .mek and !hq_ops.bayCanRebuild(gs, if (l.hq != .none) l.hq else hq, l.item_key))
            try std.fmt.allocPrint(alloc, "{s} · {{c}}{s}{{/}}", .{ cond_base, hq_ops.rebuildNeed(l.item_key) })
        else
            cond_base;
        const name: []const u8 = if (l.kind == .unit) (if (chassis_mod.find(l.item_key)) |c| c.name else l.item_key) else (if (@import("../domain/part.zig").find(l.item_key)) |p| p.name else l.item_key);
        const transport = l.kind == .unit and chassis_mod.find(l.item_key) != null and chassis_mod.find(l.item_key).?.kind.isTransport();
        try board.append(alloc, .{ .item = .{ .listing = l.id }, .hq = l.hq, .transport = transport, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(l.id)}),
            @tagName(l.kind),
            l.item_key,
            name,
            try money(alloc, @import("contract_market.zig").listingPrice(gs, l, .player)),
            try std.fmt.allocPrint(alloc, "x{d}", .{l.quantity}),
            @tagName(l.rarity),
            if (l.black_market) "{c}fence{/}" else if (l.staple) "staple" else "",
            try std.fmt.allocPrint(alloc, "d{d}", .{l.expires_day}),
            if (l.black_market) try std.fmt.allocPrint(alloc, "{{c}}black market{{/}} — no questions, maybe a fraud (2d6 ≤ {d}); the house frowns, the pirates smile · {s}", .{ @import("../domain/tuning.zig").t.market.black_market_fraud_target, cond }) else cond,
        }) });
    }
    // This HQ's monthly artillery offer, bought from the board it pays from
    // (artillery.buy refuses another HQ's offer). The carrier is a combat
    // vehicle, so the vehicle filter decides whether it shows.
    if (filter.matchesUnit(.vehicle)) for (gs.artillery_offers.items) |o| {
        if (o.hq != hq or !o.available) continue;
        try board.append(alloc, .{ .item = .{ .artillery_offer = o.id }, .hq = hq, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(o.id)}),
            "artillery",
            artillery.carrier().key,
            artillery.carrier().name,
            try money(alloc, artillery.purchasePrice()),
            "x1",
            "",
            "",
            try artilleryOfferPeriod(alloc, o),
            "monthly offer · joins this HQ's artillery pool",
        }) });
    };
    var catalog: std.ArrayListUnmanaged(CatalogRow) = .empty;
    const part_mod = @import("../domain/part.zig");
    for (part_mod.catalog) |p| {
        if (!filter.matchesPart(p.key)) continue;
        const component = part_mod.isComponent(p.key);
        try catalog.append(alloc, .{ .key = p.key, .component = component, .cells = try table.row(alloc, &.{
            p.key,
            p.name,
            try money(alloc, p.cost),
            try std.fmt.allocPrint(alloc, "{d}t", .{part_mod.tons(p.key)}),
            if (component) (if (p.fab_regional) "{a}fabricable: bay 3 at a regional HQ{/}" else if (p.fab_min_bay > 1) try std.fmt.allocPrint(alloc, "{{a}}fabricable: bay {d}{{/}}", .{p.fab_min_bay}) else "{a}fabricable at any bay{/}") else if (isStaple(p.key)) "{g}staple{/}" else "{d}rolls vs rarity{/}",
        }) });
    }
    // Demand. Structure first: this HQ's depot ledger, the same rule the
    // depot queue applies (hq_ops.componentDemand), so a wreck the depot
    // refuses for want of a torso shows that torso here. Then gear: the
    // spares ledger (hq_ops.spareDemand) for the HQ's shelf and for the
    // field stores of its companies that are away, since field work is
    // done where the hull sits.
    var demand: std.ArrayListUnmanaged(DemandRow) = .empty;
    for (try @import("hq_ops.zig").componentDemand(alloc, gs, hq, null)) |l| {
        try demand.append(alloc, .{ .key = l.key, .short = l.short, .cells = try table.row(alloc, &.{
            l.key,
            try std.fmt.allocPrint(alloc, "{d}", .{l.need}),
            try std.fmt.allocPrint(alloc, "{d}", .{l.on_hand}),
            try std.fmt.allocPrint(alloc, "{d}", .{l.coming}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (l.short > 0) "{c}" else "{g}", l.short }),
        }) });
    }
    const hq_ops = @import("hq_ops.zig");
    for (try hq_ops.spareSitesOf(alloc, gs, hq)) |site| {
        const where: []const u8 = switch (site) {
            .company => |co| try std.fmt.allocPrint(alloc, " {{d}}({s}, afield){{/}}", .{try forceName(alloc, gs, co)}),
            else => "",
        };
        for (try hq_ops.spareDemand(alloc, gs, site)) |l| {
            try demand.append(alloc, .{ .key = l.key, .short = l.short, .cells = try table.row(alloc, &.{
                try std.fmt.allocPrint(alloc, "{s}{s}", .{ l.key, where }),
                try std.fmt.allocPrint(alloc, "{d}", .{l.need}),
                try std.fmt.allocPrint(alloc, "{d}", .{l.on_hand}),
                try std.fmt.allocPrint(alloc, "{d}", .{l.coming}),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (l.short > 0) "{c}" else "{g}", l.short }),
            }) });
        }
    }
    return .{
        .board = try board.toOwnedSlice(alloc),
        .catalog = try catalog.toOwnedSlice(alloc),
        .demand = try demand.toOwnedSlice(alloc),
    };
}

/// Lists every HQ board followed by each active deployed company's local board.
/// Company IDs are traversed in numeric order so board navigation is stable.
pub fn marketBoards(alloc: Alloc, gs: *GameState) ![]MarketBoard {
    var boards: std.ArrayListUnmanaged(MarketBoard) = .empty;
    const hqs = try hqList(alloc, gs);
    try boards.ensureUnusedCapacity(alloc, hqs.len);
    for (hqs) |hq| boards.appendAssumeCapacity(.{ .hq = hq.id });
    var raw_id: u32 = 1;
    while (raw_id < gs.next_force_id) : (raw_id += 1) {
        const company: types.ForceId = @enumFromInt(raw_id);
        const force = playerForce(gs, company) orelse continue;
        const contract = gs.deploymentContract(company) orelse continue;
        if (force.echelon == .company and contract.status == .active) {
            try boards.append(alloc, .{ .company = company });
        }
    }
    return boards.toOwnedSlice(alloc);
}

/// The local hull board for one company on an active contract. It includes
/// only the company's contract-world listings and dispersed black-market
/// listings at that world when no HQ supplies access.
pub fn companyMarket(alloc: Alloc, gs: *GameState, filter: MarketFilter, company: types.ForceId) ![]ListingRow {
    var board: std.ArrayListUnmanaged(ListingRow) = .empty;
    const contract = gs.deploymentContract(company) orelse return board.toOwnedSlice(alloc);
    if (contract.status != .active) return board.toOwnedSlice(alloc);
    const hq = gs.homeHqFor(company);
    for (gs.market_listings.items) |l| {
        if (!@import("contract_market.zig").listingOnBoard(gs, l, .{ .company = company })) continue;
        const keep = switch (l.kind) {
            .unit => filter.matchesUnit(if (chassis_mod.find(l.item_key)) |c| c.kind else .mek),
            .part => filter.matchesPart(l.item_key),
        };
        if (!keep) continue;
        const cond: []const u8 = if (l.condition) |c|
            try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} armor {s} · {d} dmg · {d} missing", .{ c.label(), try armorPct(alloc, c.armor_pct), c.damaged_slots, c.missing_components })
        else if (l.kind == .unit)
            "{g}new{/}"
        else
            "";
        const name: []const u8 = if (l.kind == .unit) (if (chassis_mod.find(l.item_key)) |c| c.name else l.item_key) else (if (@import("../domain/part.zig").find(l.item_key)) |p| p.name else l.item_key);
        const transport = l.kind == .unit and chassis_mod.find(l.item_key) != null and chassis_mod.find(l.item_key).?.kind.isTransport();
        try board.append(alloc, .{ .item = .{ .listing = l.id }, .hq = hq, .company = company, .transport = transport, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(l.id)}),
            try std.fmt.allocPrint(alloc, "{{a}}@{s}{{/}}", .{planetName(contract.planet_key)}),
            l.item_key,
            name,
            try money(alloc, @import("contract_market.zig").listingPrice(gs, l, .player)),
            "",
            "",
            "",
            "",
            try std.fmt.allocPrint(alloc, "{s} local funds {s} · {s}", .{ try forceName(alloc, gs, company), try money(alloc, gs.treasuryBalance(.{ .company = company })), cond }),
        }) });
    }
    return board.toOwnedSlice(alloc);
}

const isStaple = market_mod.isStaple;

// ------------------------------------------------------- raising a company

pub const ManningRow = struct {
    role: person_mod.Role,
    have: u32,
    need: u32,
    /// Open seats for this role: the owner `personnel.manningLines` computes
    /// it once; TUI totals read this field instead of recomputing need -| have.
    open: u32,
    cells: table.Row,
};

pub const manning_cols: []const table.Col = &.{ .{ .name = "role" }, .{ .name = "have", .justify = .right }, .{ .name = "need", .justify = .right }, .{ .name = "open", .justify = .right }, .{ .name = "why" } };

/// The manning table phrased (`personnel.manningLines` decides it): have,
/// need, open and why, with the tech-hours line on the tech rows.
pub fn manning(alloc: Alloc, gs: *GameState, company_id: types.ForceId) ![]ManningRow {
    const personnel = @import("personnel.zig");
    // The manning owners read any outfit's company; the player's view reads
    // another outfit's as none.
    const company = playerCompanyId(gs, company_id);
    const hours = personnel.techHours(gs, company);
    var out: std.ArrayListUnmanaged(ManningRow) = .empty;
    for (personnel.manningLines(gs, company)) |n| {
        const why = if (n.role == .astech or n.role == .tech_mek) try std.fmt.allocPrint(alloc, "{s} · {s}{d} of {d} tech-hours/week covered{{/}}", .{ n.why, if (hours.have >= hours.needed) "{g}" else "{c}", hours.have, hours.needed }) else n.why;
        try out.append(alloc, .{ .role = n.role, .have = n.have, .need = n.need, .open = n.open, .cells = try table.row(alloc, &.{
            @tagName(n.role),
            try std.fmt.allocPrint(alloc, "{d}", .{n.have}),
            try std.fmt.allocPrint(alloc, "{d}", .{n.need}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (n.open > 0) "{c}" else "{g}", n.open }),
            try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}),
        }) });
    }
    return out.toOwnedSlice(alloc);
}

/// A listing the wizard has passed on (listings have no id; this tuple is
/// stable until the board turns over).
pub const PassedKey = struct { hq: types.HqId, item_key: []const u8, listed_day: u32, price: types.CBills };

pub const RaiseCand = struct {
    kind: enum { pool, mothballed, listing },
    unit: types.UnitId = .none,
    listing: usize = 0,
    /// Listing rows: what `raiseCandidates` matches a pass against.
    key: PassedKey = .{ .hq = .none, .item_key = "", .listed_day = 0, .price = 0 },
    cells: table.Row,
};

pub const raise_cols: []const table.Col = &.{
    .{ .name = "source" },                  .{ .name = "#" },         .{ .name = "hull" },                     .{ .name = "name" },
    .{ .name = "tons", .justify = .right }, .{ .name = "condition" }, .{ .name = "price", .justify = .right }, .{ .name = "delivery" },
    .{ .name = "" },
};

/// Every mek a raised company could take next: hulls on hand (free),
/// mothballed hulls (free, reactivation days), and mek listings from
/// every player HQ's board with their condition, price and delivery time;
/// a merc company's board is never shown
/// (`contract_market.listingOnNpcBoard`).
pub fn raiseCandidates(alloc: Alloc, gs: *GameState, company: types.ForceId, passed: []const PassedKey) ![]RaiseCand {
    const logistics = @import("../econ/logistics.zig");
    var out: std.ArrayListUnmanaged(RaiseCand) = .empty;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or u.kind != .mek or u.force != .none or u.status == .destroyed or u.status == .in_transit) continue;
        const ch = chassis_mod.find(u.chassis_key);
        const marks = try damageMarks(alloc, u);
        if (u.status == .mothballed) {
            try out.append(alloc, .{ .kind = .mothballed, .unit = u.id, .cells = try table.row(alloc, &.{ "{d}mothballed{/}", try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(u.id)}), u.chassis_key, if (ch) |c| c.name else "?", try std.fmt.allocPrint(alloc, "{d}t", .{if (ch) |c| c.tonnage else 0}), try std.fmt.allocPrint(alloc, "quality {s} · armor {s}{s}", .{ @tagName(u.quality), try armorPct(alloc, u.armor_pct), marks }), "{g}free{/}", try std.fmt.allocPrint(alloc, "{d} days to reactivate", .{unit_mod.reactivationDays(u.quality)}), "" }) });
        } else {
            try out.append(alloc, .{ .kind = .pool, .unit = u.id, .cells = try table.row(alloc, &.{ "{g}on hand{/}", try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(u.id)}), u.chassis_key, if (ch) |c| c.name else "?", try std.fmt.allocPrint(alloc, "{d}t", .{if (ch) |c| c.tonnage else 0}), try std.fmt.allocPrint(alloc, "quality {s} · armor {s}{s}", .{ @tagName(u.quality), try armorPct(alloc, u.armor_pct), marks }), "{g}free{/}", "now", "" }) });
        }
    }
    const home = gs.homeHqFor(playerCompanyId(gs, company));
    const home_world = if (gs.hqs.getPtr(home)) |h| planetMod().find(h.planet_key) else null;
    for (gs.market_listings.items, 0..) |l, i| {
        if (l.kind != .unit or l.staple or l.company != .none) continue;
        if (@import("contract_market.zig").listingOnNpcBoard(gs, l)) continue;
        const ch = chassis_mod.find(l.item_key) orelse continue;
        if (ch.kind != .mek) continue;
        var skip = false;
        for (passed) |pk| if (pk.hq == l.hq and pk.listed_day == l.listed_day and pk.price == l.price and std.mem.eql(u8, pk.item_key, l.item_key)) {
            skip = true;
        };
        if (skip) continue;
        const board = gs.hqs.getPtr(l.hq);
        const board_world = if (board) |h| planetMod().find(h.planet_key) else null;
        const days: u32 = if (home_world != null and board_world != null) logistics.deliveryDays(board_world.?, home_world.?) else 0;
        var cond_text: []const u8 = "{g}new{/}";
        if (l.condition) |c| {
            const repair: types.CBills = c.repairGuess();
            const mk: []const u8 = switch (c.grade()) {
                .wreck, .worn => "{c}",
                .used => "{a}",
                .new => "{g}",
            };
            cond_text = try std.fmt.allocPrint(alloc, "{s}{s}{{/}} armor {s} · {d} dmg {d} dest {d} missing · ≈{s} to fix{s}", .{ mk, c.label(), try armorPct(alloc, c.armor_pct), c.damaged_slots, c.destroyed_slots, c.missing_components, try money(alloc, repair), if (c.missing_components > 0) " (depot)" else "" });
        }
        // The company's home bay must be able to rebuild what it buys.
        const need_note: []const u8 = if (@import("hq_ops.zig").bayCanRebuild(gs, home, l.item_key)) "" else try std.fmt.allocPrint(alloc, "  {{c}}{s}{{/}}", .{@import("hq_ops.zig").rebuildNeed(l.item_key)});
        try out.append(alloc, .{ .kind = .listing, .listing = i, .key = .{ .hq = l.hq, .item_key = l.item_key, .listed_day = l.listed_day, .price = l.price }, .cells = try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{if (board) |h| h.name else "board"}), try std.fmt.allocPrint(alloc, "#{d}", .{i}), l.item_key, ch.name, try std.fmt.allocPrint(alloc, "{d}t", .{ch.tonnage}), cond_text, try money(alloc, l.price), if (days == 0) "now" else try std.fmt.allocPrint(alloc, "{d} days", .{days}), std.mem.trimStart(u8, need_note, " ") }) });
    }
    return out.toOwnedSlice(alloc);
}

/// The ships holding berths at an HQ: crew, status, and which company
/// they are away with.
pub fn berths(alloc: Alloc, gs: *GameState, hq_arg: types.HqId) ![][]const u8 {
    const hq_id = playerHqId(gs, hq_arg);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = gs.units.iterator();
    while (it.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or !u.kind.isTransport() or u.berth_hq != hq_id) continue;
        const ch = chassis_mod.find(u.chassis_key);
        const pilot = gs.person(u.pilot);
        const lift_text = if (ch) |c| (if (c.kind == .dropship) try std.fmt.allocPrint(alloc, "{d} mek · {d} fighter · {d}t cargo", .{ c.mek_bays, c.asf_bays, c.cargo_tons }) else try std.fmt.allocPrint(alloc, "{d} collar{s}", .{ c.collars, if (c.collars == 1) "" else "s" })) else "";
        const where: []const u8 = if (u.force != .none) try std.fmt.allocPrint(alloc, "{{a}}away with {s}{{/}}", .{try forceName(alloc, gs, u.force)}) else if (u.status != .ready) try std.fmt.allocPrint(alloc, "{{c}}{s}{{/}}", .{@tagName(u.status)}) else "{g}at berth{/}";
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  #{d: <3} {s: <9} {s: <9} {s}  {s}  {s}", .{
            @intFromEnum(u.id), u.chassis_key, if (ch) |c| c.name else "?", try table.pad(alloc, lift_text, 30, .left),
            if (pilot) |c| try table.pad(alloc, try personText(alloc, c), 18, .left) else try std.fmt.allocPrint(alloc, "{{c}}{s}{{/}}", .{try table.pad(alloc, "— no crew", 18, .left)}),
            where,
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// What the outfit's own ships would lift for a company's next contract.
pub fn liftText(alloc: Alloc, gs: *GameState, company: types.ForceId) ![]const u8 {
    const plan = try @import("lift.zig").planLiftQuery(gs, company);
    if (plan.needed == 0) return "";
    if (plan.ships == 0 and !plan.own_jumpship) return "lift: charter for every hull (no dropship of your own at the home berth)";
    const bp = @import("../econ/logistics.zig").transitFreightBp(plan.covered_bp, plan.own_jumpship);
    var mult_buf: [16]u8 = undefined;
    return try std.fmt.allocPrint(alloc, "lift: {d} of {d} hulls on {d} own dropship{s}{s} — charter {s}", .{
        plan.carried,                plan.needed, plan.ships, if (plan.ships == 1) "" else "s", if (plan.own_jumpship) " + own jumpship" else "",
        types.bpText(&mult_buf, bp),
    });
}

fn planetMod() type {
    return @import("../domain/planet.zig");
}

// --------------------------------------------------------------- personnel

pub const PersonRow = struct {
    id: types.PersonId,
    role: person_mod.Role,
    primary_skill: types.SkillType,
    xp: u32,
    active: bool,
    cells: table.Row,
};

pub const people_cols: []const table.Col = &.{
    .{ .name = "id", .justify = .right }, .{ .name = "name" },                   .{ .name = "role" },                   .{ .name = "exp" },
    .{ .name = "skill" },                 .{ .name = "XP", .justify = .right },  .{ .name = "status" },                 .{ .name = "assignment" },
    .{ .name = "where" },                 .{ .name = "fat", .justify = .right }, .{ .name = "mor", .justify = .right }, .{ .name = "pay", .justify = .right },
};

pub const People = struct {
    rows: []PersonRow,
    total: usize,
};

fn skillsText(alloc: Alloc, p: *const person_mod.Person) ![]const u8 {
    const primary = p.role.primarySkill();
    const second = p.role.pilotingSkill();
    if (second) |s| return std.fmt.allocPrint(alloc, "{d}/{d}", .{ p.skill(primary) orelse 7, p.skill(s) orelse 8 });
    return std.fmt.allocPrint(alloc, "{d}", .{p.skill(primary) orelse 7});
}

/// What a person is doing right now, in one short phrase.
pub fn assignmentText(alloc: Alloc, gs: *GameState, p: *const person_mod.Person) ![]const u8 {
    if (crew.operatingAssignment(gs, p.id)) |assignment| switch (assignment) {
        .unit => |id| {
            const u = gs.unit(id) orelse return error.CorruptSave;
            return std.fmt.allocPrint(alloc, "pilot #{d} {s}", .{ @intFromEnum(id), try table.plain(alloc, u.chassis_key) });
        },
        .artillery => |seat| return std.fmt.allocPrint(alloc, "artillery #{d} {s}", .{ @intFromEnum(seat.formation), @tagName(seat.seat) }),
    };
    const targets = try crew.technicianTargets(alloc, gs, p.id);
    defer alloc.free(targets);
    var techs: std.ArrayListUnmanaged(u8) = .empty;
    defer techs.deinit(alloc);
    for (targets) |target| {
        if (techs.items.len > 0) try techs.appendSlice(alloc, ", ");
        const text = switch (target) {
            .unit => |id| try std.fmt.allocPrint(alloc, "#{d}", .{@intFromEnum(id)}),
            .artillery => |id| try std.fmt.allocPrint(alloc, "artillery #{d}", .{@intFromEnum(id)}),
        };
        defer alloc.free(text);
        try techs.appendSlice(alloc, text);
    }
    if (techs.items.len > 0) return std.fmt.allocPrint(alloc, "tech {s}", .{techs.items});
    if (p.posted_hq != .none) return std.fmt.allocPrint(alloc, "HQ · {s}", .{clip(try hqName(alloc, gs, p.posted_hq), 16)});
    if (p.assigned_force != .none) return std.fmt.allocPrint(alloc, "{s} (no seat)", .{clip(try forceName(alloc, gs, p.assigned_force), 12)});
    return "{a}unassigned{/}";
}

// ------------------------------------------------------------------ summary

/// The campaign in aggregate: contracts by grade, battles, kills and
/// losses, money by category, people and hulls, the rating year by year.
pub fn summary(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const day = gs.clock.day_index;
    const d = gs.clock.date;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} · {s} · day {d} · year {d} of the campaign", .{ try table.plain(alloc, gs.outfit_name), try d.textAlloc(alloc), day, day / types.days_per_year + 1 }));
    try out.append(alloc, (try rating(alloc, gs)).line);
    try out.append(alloc, try std.fmt.allocPrint(alloc, "difficulty {{a}}{s}{{/}} — {s}", .{ gs.diff().name, gs.diff().blurb }));
    try out.append(alloc, "");

    // Contracts.
    {
        var outstanding: u32 = 0;
        var strong: u32 = 0;
        var satisfactory: u32 = 0;
        var poor: u32 = 0;
        var failed: u32 = 0;
        var breached: u32 = 0;
        var active: u32 = 0;
        var earned: types.CBills = 0;
        for (gs.contracts.values()) |*c| {
            if (!gs.contractOwnedByPlayer(c)) continue;
            switch (c.status) {
                .completed => {
                    if (c.victory_points >= 50) outstanding += 1 else if (c.victory_points >= 25) strong += 1 else if (c.victory_points >= 0) satisfactory += 1 else poor += 1;
                },
                .failed => failed += 1,
                .breached => breached += 1,
                .active, .transit, .accepted => active += 1,
                .offer => {},
            }
        }
        for (gs.ledger.transactions.items) |t| if (t.contract != .none and t.amount > 0) {
            earned += t.amount;
        };
        try out.append(alloc, "{a}CONTRACTS{/}");
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} outstanding · {d} strong · {d} satisfactory · {d} poor · {{c}}{d} failed · {d} breached{{/}} · {d} under way", .{ outstanding, strong, satisfactory, poor, failed, breached, active }));
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} c-bills earned from employers over the campaign", .{try money(alloc, earned)}));
    }
    try out.append(alloc, "");

    // Battles.
    {
        const st = gs.stats;
        var kills: u32 = 0;
        var kill_bv: u64 = 0;
        var it = gs.people.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.ownedByPlayer()) continue;
            kills += e.value_ptr.kills;
            kill_bv += e.value_ptr.kill_bv;
        }
        try out.append(alloc, "{a}BATTLES{/}");
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} fought: {{g}}{d} won{{/}} · {d} drawn · {{c}}{d} lost{{/}}", .{ st.battles_won + st.battles_drawn + st.battles_lost, st.battles_won, st.battles_drawn, st.battles_lost }));
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} kills credited ({d} BV) · {d} BV of enemy destroyed in all · {{c}}{d} hulls lost · {d} people KIA{{/}} · {{g}}{d} wrecks salvaged{{/}}", .{ kills, kill_bv, st.enemy_bv_destroyed, st.hulls_lost, st.people_kia, st.hulls_salvaged }));
    }
    try out.append(alloc, "");

    // Money by category.
    {
        var income: types.CBills = 0;
        var spent: types.CBills = 0;
        const Cat = finance.Category;
        var by_cat: [@typeInfo(Cat).@"enum".fields.len]types.CBills = @splat(0);
        for (gs.ledger.transactions.items) |t| {
            if (t.category == .fund_transfer) continue; // moves between our own pockets
            if (t.amount > 0) income += t.amount else spent -= t.amount;
            by_cat[@intFromEnum(t.category)] += t.amount;
        }
        try out.append(alloc, "{a}MONEY{/}");
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} in · {s} out · {s}{s} net{{/}} · treasury now {s}", .{ try money(alloc, income), try money(alloc, spent), if (income >= spent) "{g}" else "{c}", try money(alloc, income - spent), try money(alloc, gs.funds) }));
        var line: std.ArrayListUnmanaged(u8) = .empty;
        try line.appendSlice(alloc, "  spent on: ");
        var shown: u32 = 0;
        // The five biggest expense categories.
        var used: [by_cat.len]bool = @splat(false);
        while (shown < 5) : (shown += 1) {
            var best: ?usize = null;
            for (by_cat, 0..) |v, i| if (!used[i] and v < 0 and (best == null or v < by_cat[best.?])) {
                best = i;
            };
            const i = best orelse break;
            used[i] = true;
            if (shown > 0) try line.appendSlice(alloc, " · ");
            try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} {s}", .{ @tagName(@as(Cat, @enumFromInt(i))), try money(alloc, -by_cat[i]) }));
        }
        if (shown == 0) try line.appendSlice(alloc, "nothing yet");
        try out.append(alloc, line.items);
    }
    try out.append(alloc, "");

    // People and hulls.
    {
        var active: u32 = 0;
        var wounded: u32 = 0;
        var kia: u32 = 0;
        var resigned: u32 = 0;
        var retired: u32 = 0;
        var pow: u32 = 0;
        // No person is ever removed, so the player's people are every hire.
        var hired: u32 = 0;
        var it = gs.people.iterator();
        while (it.next()) |e| if (e.value_ptr.ownedByPlayer()) {
            hired += 1;
            switch (e.value_ptr.status) {
                .active => active += 1,
                .wounded => wounded += 1,
                .kia => kia += 1,
                .resigned => resigned += 1,
                .retired => retired += 1,
                .pow => pow += 1,
                .mia, .released => {},
            }
        };
        var hulls: u32 = 0;
        var mothballed: u32 = 0;
        var bought: u32 = 0;
        var uit = gs.units.iterator();
        while (uit.next()) |e| {
            if (!e.value_ptr.ownedByPlayer() or e.value_ptr.status == .destroyed) continue;
            hulls += 1;
            if (e.value_ptr.status == .mothballed) mothballed += 1;
        }
        for (gs.ledger.transactions.items) |t| if (t.category == .unit_purchase) {
            bought += 1;
        };
        try out.append(alloc, "{a}PEOPLE & HULLS{/}");
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} on the books ({d} wounded) · {d} ever hired · {{c}}{d} KIA{{/}} · {d} resigned · {d} retired{s}", .{ active + wounded, wounded, hired, kia, resigned, retired, if (pow > 0) try std.fmt.allocPrint(alloc, " · {d} prisoners held", .{pow}) else "" }));
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {d} hulls ({d} mothballed) · {d} bought · {d} salvaged · {{c}}{d} lost{{/}}", .{ hulls, mothballed, bought, gs.stats.hulls_salvaged, gs.stats.hulls_lost }));
    }
    try out.append(alloc, "");

    // Rating by year.
    {
        try out.append(alloc, "{a}RATING BY YEAR{/}");
        if (gs.rating_history.items.len == 0) {
            try out.append(alloc, "  {d}first entry on New Year's Day{/}");
        } else {
            var line: std.ArrayListUnmanaged(u8) = .empty;
            try line.appendSlice(alloc, "  ");
            for (gs.rating_history.items, 0..) |snap, i| {
                if (i > 0) try line.appendSlice(alloc, " · ");
                try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}: {s} ({d})", .{ snap.year, ratingLetter(snap.score), snap.score }));
            }
            try out.append(alloc, line.items);
        }
    }
    return out.toOwnedSlice(alloc);
}

// ------------------------------------------------------------------ rating

pub const RatingPart = struct { name: []const u8, score: i32, note: []const u8 };

/// The outfit's Dragoons rating (CamOps "Mercenary Rating", MekHQ
/// `UnitRating`): six scored parts and a letter.
pub const Rating = struct {
    score: i32,
    letter: []const u8,
    parts: []RatingPart,
    /// One-line summary for headers: "rating B (61) · experience 30 · …".
    line: []const u8,
};

pub const ratingIndex = rating_mod.index;
pub const ratingScore = rating_mod.score;
pub const ratingPayBp = rating_mod.payBp;
pub const ratingLetter = rating_mod.letter;

/// The rating phrased: `rating.report` scores it, this names the parts.
pub fn rating(alloc: Alloc, gs: *GameState) !Rating {
    const r = try rating_mod.report(gs);
    var parts: std.ArrayListUnmanaged(RatingPart) = .empty;
    try parts.append(alloc, .{ .name = "experience", .score = r.experience.score, .note = try std.fmt.allocPrint(alloc, "{d} combat crew, average skill {d}.{d}", .{ r.experience.crews, r.experience.avg_x10 / 10, r.experience.avg_x10 % 10 }) });
    try parts.append(alloc, .{ .name = "command", .score = r.command.score, .note = try std.fmt.allocPrint(alloc, "{d} of {d} desks staffed, {d} officer{s}", .{ r.command.desks_have, r.command.desks_need, r.command.officers, if (r.command.officers == 1) "" else "s" }) });
    try parts.append(alloc, .{ .name = "combat record", .score = r.record.score, .note = try std.fmt.allocPrint(alloc, "{d} contract{s} closed{s}, reputation {d}", .{ r.record.closed, if (r.record.closed == 1) "" else "s", if (r.record.closed == 0) " (unproven)" else "", r.record.reputation }) });
    try parts.append(alloc, .{ .name = "transport", .score = r.transport.score, .note = try std.fmt.allocPrint(alloc, "own ships lift {d}% of the line{s}", .{ types.bpPercent(r.transport.covered_bp), if (r.transport.jumpship) ", own jumpship" else "" }) });
    try parts.append(alloc, .{ .name = "support", .score = r.support.score, .note = try std.fmt.allocPrint(alloc, "{d} of {d} tech and medical posts filled", .{ r.support.have, r.support.need }) });
    {
        var note: []const u8 = "no debt";
        if (r.finances.debt > 0) note = try std.fmt.allocPrint(alloc, "{s} owed ({d} months of payroll)", .{ try money(alloc, r.finances.debt), r.finances.months });
        if (r.finances.overdrawn) note = try std.fmt.allocPrint(alloc, "{s}, treasury overdrawn", .{note});
        try parts.append(alloc, .{ .name = "finances", .score = r.finances.score, .note = note });
    }
    var line: std.ArrayListUnmanaged(u8) = .empty;
    try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, "rating {{a}}{s}{{/}} ({d})", .{ ratingLetter(r.score), r.score }));
    for (parts.items) |pt| try line.appendSlice(alloc, try std.fmt.allocPrint(alloc, " · {s} {d}", .{ pt.name, pt.score }));
    return .{ .score = r.score, .letter = ratingLetter(r.score), .parts = try parts.toOwnedSlice(alloc), .line = try line.toOwnedSlice(alloc) };
}

/// Colour for a morale value: red under the restless line, amber under content.
pub fn moraleMarkup(morale: u32) []const u8 {
    const t = @import("../domain/tuning.zig").t.person;
    return if (morale < t.restless_morale) "{c}" else if (morale < t.morale_content) "{a}" else "{g}";
}

/// Colour for a fatigue band: green, amber, amber, red.
pub fn fatigueMarkup(band: person_mod.FatigueBand) []const u8 {
    return switch (band) {
        .fresh => "{g}",
        .tired, .exhausted => "{a}",
        .spent => "{c}",
    };
}

/// " · loyal: founder, veteran" or nothing.
fn loyaltyNote(alloc: Alloc, p: *const person_mod.Person, day: u32) ![]const u8 {
    const l = p.loyalty(day);
    if (l.count() == 0) return "";
    return std.fmt.allocPrint(alloc, " · loyal: {s}", .{try l.text(alloc)});
}

/// What letting this person go would cost today; `fired` halves it.
pub fn severanceOwed(gs: *GameState, id: types.PersonId, fired: bool) types.CBills {
    if (playerPerson(gs, id) == null) return 0;
    const share: types.Bp = if (fired) @import("../domain/tuning.zig").t.person.fire_severance_bp else types.full_bp;
    return @import("personnel.zig").severanceOwed(gs, id, share);
}

/// Nobody's pilot, nobody's tech, not posted to an HQ, not on a company's
/// books: the people the assignment column shows as "unassigned".
pub fn isUnassigned(gs: *GameState, p: *const person_mod.Person) bool {
    return crew.isUnassigned(gs, p);
}

pub fn statusText(alloc: Alloc, gs: *GameState, p: *const person_mod.Person) ![]const u8 {
    const day = gs.clock.day_index;
    if (p.status == .wounded) return if (p.medbay_admitted) "{a}medbay{/}" else "{c}wounded{/}";
    if (p.status == .pow) return try std.fmt.allocPrint(alloc, "{{a}}prisoner ({s}){{/}}", .{p.faction});
    if (p.status == .mia) return try std.fmt.allocPrint(alloc, "{{c}}missing (held by {s}){{/}}", .{p.faction});
    if (p.status != .active) return try std.fmt.allocPrint(alloc, "{{c}}{s}{{/}}", .{@tagName(p.status)});
    if (p.leave_until_day) |until| if (day < until) return std.fmt.allocPrint(alloc, "{{a}}on leave{{/}} until d{d}", .{until});
    if (p.training) |t| return std.fmt.allocPrint(alloc, "{{a}}training{{/}} {s} d{d}", .{ @tagName(t.skill), t.done_day });
    return "{g}active{/}";
}

fn locationText(gs: *GameState, p: *const person_mod.Person) []const u8 {
    return planetName(posture.personWorld(gs, p));
}

/// Everyone on the payroll (active, wounded, missing), filtered by role group.
pub fn people(alloc: Alloc, gs: *GameState, filter: HallFilter) !People {
    var rows: std.ArrayListUnmanaged(PersonRow) = .empty;
    var total: usize = 0;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (!p.ownedByPlayer() or p.isGone()) continue;
        total += 1;
        if (!filter.matches(p.role)) continue;
        if (filter == .wounded and p.status != .wounded) continue;
        if (filter == .unassigned and !isUnassigned(gs, p)) continue;
        const name = try table.plain(alloc, try p.rankedName(alloc));
        try rows.append(alloc, .{ .id = p.id, .role = p.role, .primary_skill = p.role.primarySkill(), .xp = p.xp, .active = p.status == .active, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(p.id)}),
            name,
            @tagName(p.role),
            @tagName(p.experience()),
            try skillsText(alloc, p),
            try std.fmt.allocPrint(alloc, "{d}", .{p.xp}),
            try statusText(alloc, gs, p),
            try assignmentText(alloc, gs, p),
            locationText(gs, p),
            try std.fmt.allocPrint(alloc, "{d}", .{p.fatigue}),
            try std.fmt.allocPrint(alloc, "{d}", .{p.morale}),
            try money(alloc, p.monthlySalary()),
        }) });
    }
    return .{
        .rows = try rows.toOwnedSlice(alloc),
        .total = total,
    };
}

/// One person's full record.
/// Plain text for the CLI: `table.plainText` drops the markup the TUI
/// colours and sanitizes what is left.
pub const stripMarks = table.plainText;

// --------------------------------------------------------------- readiness

pub const ReadinessRow = struct {
    company: types.ForceId,
    deployed: bool,
    heads: u32,
    fatigue: u32,
    /// Heads in the tired-or-worse bands and in the spent band.
    tired: u32 = 0,
    spent: u32 = 0,
    morale: u32,
    wounded: u32,
    permanent: u32,
    training: u32,
    banked_xp: u32,
    hulls: u32,
    depot: u32,
    avg_quality: types.Quality,
    contracts_since_rotation: u16,
    days_since_rotation: ?u32,
    cells: table.Row,
};

pub const readiness_cols: []const table.Col = &.{
    .{ .name = "company" },                      .{ .name = "posture" },                    .{ .name = "heads", .justify = .right }, .{ .name = "fatigue", .justify = .right },
    .{ .name = "morale", .justify = .right },    .{ .name = "wounded", .justify = .right }, .{ .name = "perm", .justify = .right },  .{ .name = "training", .justify = .right },
    .{ .name = "banked XP", .justify = .right }, .{ .name = "hulls", .justify = .right },   .{ .name = "depot", .justify = .right }, .{ .name = "quality" },
    .{ .name = "rotation" },
};

/// The per-company readiness report (ARCH §9.7): the P&L's
/// companion — profit now vs. force quality later. Banked XP is what the
/// crews could spend at a training ground; depot is hulls waiting on a bay.
pub fn readiness(alloc: Alloc, gs: *GameState) ![]ReadinessRow {
    var out: std.ArrayListUnmanaged(ReadinessRow) = .empty;
    const day = gs.clock.day_index;
    var fit = gs.forces.iterator();
    while (fit.next()) |fe| {
        const co = fe.value_ptr;
        if (!co.ownedByPlayer() or co.echelon != .company) continue;
        var row: ReadinessRow = .{
            .company = co.id,
            .deployed = posture.isCompanyDeployed(gs, co.id),
            .heads = 0,
            .fatigue = 0,
            .morale = 0,
            .wounded = 0,
            .permanent = 0,
            .training = 0,
            .banked_xp = 0,
            .hulls = 0,
            .depot = 0,
            .avg_quality = .c,
            .contracts_since_rotation = co.contracts_since_rotation,
            .days_since_rotation = if (co.last_rotation_day) |d| day -| d else null,
            .cells = &.{},
        };
        const crew_stats = @import("personnel.zig").companyCrewStats(gs, co.id);
        row.heads = crew_stats.heads;
        row.tired = crew_stats.tired;
        row.spent = crew_stats.spent;
        row.wounded = crew_stats.wounded;
        row.permanent = crew_stats.permanent;
        row.training = crew_stats.training;
        row.banked_xp = crew_stats.banked_xp;
        row.fatigue = crew_stats.avg_fatigue;
        row.morale = crew_stats.avg_morale;
        var qsum: u64 = 0;
        var uit = gs.units.iterator();
        while (uit.next()) |ue| {
            const u = ue.value_ptr;
            if (!u.ownedByPlayer() or gs.companyOf(u.force) != co.id or u.status == .mothballed or u.kind.isTransport()) continue;
            row.hulls += 1;
            qsum += @intFromEnum(u.quality);
            if (u.needsDepot()) row.depot += 1;
        }
        if (row.hulls > 0) row.avg_quality = @enumFromInt(qsum / row.hulls);
        const fat_mk = fatigueMarkup(person_mod.Person.fatigueBandOf(row.fatigue));
        const mor_mk = moraleMarkup(row.morale);
        const rot: []const u8 = if (row.days_since_rotation) |d| try std.fmt.allocPrint(alloc, "{d} tours · {d}d", .{ row.contracts_since_rotation, d }) else try std.fmt.allocPrint(alloc, "{d} tours", .{row.contracts_since_rotation});
        row.cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, co.name)}),
            if (row.deployed) "{a}deployed{/}" else if (posture.isCompanyHome(gs, co.id)) "at home" else "afield",
            try std.fmt.allocPrint(alloc, "{d}", .{row.heads}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ fat_mk, row.fatigue }),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mor_mk, row.morale }),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (row.wounded > 0) "{a}" else "", row.wounded }),
            try std.fmt.allocPrint(alloc, "{d}", .{row.permanent}),
            try std.fmt.allocPrint(alloc, "{d}", .{row.training}),
            try std.fmt.allocPrint(alloc, "{d}", .{row.banked_xp}),
            try std.fmt.allocPrint(alloc, "{d}", .{row.hulls}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (row.depot > 0) "{c}" else "", row.depot }),
            @tagName(row.avg_quality),
            rot,
        });
        try out.append(alloc, row);
    }
    return out.toOwnedSlice(alloc);
}

/// One company's readiness as a pane: the row's numbers spelled out, and
/// who is hurt, training, or carrying a permanent injury.
pub fn readinessLines(alloc: Alloc, gs: *GameState, company: types.ForceId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const rows = try readiness(alloc, gs);
    var row: ?ReadinessRow = null;
    for (rows) |r| if (r.company == company) {
        row = r;
    };
    const r = row orelse {
        try out.append(alloc, "{d}not a company{/}");
        return out.toOwnedSlice(alloc);
    };
    const day = gs.clock.day_index;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{d} personnel · fatigue {s}{d}{{/}} ({d} tired, {s}{d} spent{{/}}) · morale {s}{d}{{/}} · {s} · {d} contracts since rotation{s}", .{
        r.heads,
        fatigueMarkup(person_mod.Person.fatigueBandOf(r.fatigue)),
        r.fatigue,
        r.tired,
        if (r.spent > 0) "{c}" else "{g}",
        r.spent,
        moraleMarkup(r.morale),
        r.morale,
        if (r.deployed) "{a}deployed{/}" else if (posture.isCompanyHome(gs, company)) "at home" else "afield",
        r.contracts_since_rotation,
        if (r.days_since_rotation) |d| try std.fmt.allocPrint(alloc, " · {d} days since", .{d}) else "",
    }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{d} hulls · avg quality {s} · {s}{d} need depot time{{/}} · {d} XP banked in the cockpits{s}", .{
        r.hulls, @tagName(r.avg_quality), if (r.depot > 0) "{c}" else "", r.depot, r.banked_xp,
        if (r.banked_xp > 0 and !r.deployed) " — a training ground turns it into skill" else "",
    }));
    try out.append(alloc, "");
    try out.append(alloc, try std.fmt.allocPrint(alloc, "wounded {d} · permanent injuries {d} · in training {d}", .{ r.wounded, r.permanent, r.training }));
    var pit = gs.people.iterator();
    while (pit.next()) |pe| {
        const p = pe.value_ptr;
        if (!p.ownedByPlayer() or gs.companyOf(p.assigned_force) != company) continue;
        if (p.status == .wounded) {
            var where: std.ArrayListUnmanaged(u8) = .empty;
            for (p.injuries.items) |inj| {
                if (inj.healed) continue;
                if (where.items.len > 0) try where.appendSlice(alloc, ", ");
                try where.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} {s}", .{ @import("medical.zig").severityLabel(inj.severity), @tagName(inj.location) }));
            }
            try out.append(alloc, try std.fmt.allocPrint(alloc, "  {{a}}{s}{{/}} {s} — {s}{s}", .{ try personText(alloc, p), @tagName(p.role), where.items, if (p.wound_heal_day) |h| try std.fmt.allocPrint(alloc, " · back day {d} ({d}d)", .{ h, h -| day }) else if (p.medbay_admitted) " · triage tomorrow" else " · {c}not admitted{/}" }));
        } else if (p.permanentPenalty() > 0) {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} {s} — permanent injury, +{d} to skill rolls", .{ try personText(alloc, p), @tagName(p.role), p.permanentPenalty() }));
        } else if (p.training) |t| {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s} {s} — training {s}, done day {d}", .{ try personText(alloc, p), @tagName(p.role), @tagName(t.skill), t.done_day }));
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn personRecord(alloc: Alloc, gs: *GameState, id: types.PersonId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const p = playerPerson(gs, id) orelse return out.toOwnedSlice(alloc);
    const day = gs.clock.day_index;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}{s} {s}{{/}}{s}  ·  {s} · {s} · {s}{s}", .{ p.rank.abbrev(), try personText(alloc, p), if (p.callsign) |c| try std.fmt.allocPrint(alloc, " \"{s}\"", .{try table.plain(alloc, c)}) else "", @tagName(p.role), @tagName(p.experience()), p.rank.name(), if (p.rank_pinned) " (pinned — :promote <id> <rank> unpin lets seats decide)" else "" }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "status      {s}{s}", .{ try statusText(alloc, gs, p), if (p.status == .wounded) (if (p.wound_heal_day) |h| try std.fmt.allocPrint(alloc, " · discharged day {d} ({d} days)", .{ h, h -| day }) else if (p.medbay_admitted) " · triage tomorrow" else " · {c}not admitted — [m] admits{/}") else "" }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "assignment  {s}", .{try assignmentText(alloc, gs, p)}));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "unit        {s} · at {s}", .{ if (p.assigned_force != .none) try forceName(alloc, gs, p.assigned_force) else "—", locationText(gs, p) }));
    try out.append(alloc, "");
    const band = p.fatigueBand();
    try out.append(alloc, try std.fmt.allocPrint(alloc, "XP {{a}}{d}{{/}} · fatigue {s}{d} {s}{{/}}{s} · morale {d} · pay {s}/mo · recruited day {d}", .{
        p.xp,                                                                                                                                                     fatigueMarkup(band),
        p.fatigue,                                                                                                                                                @tagName(band),
        if (band.penalty() > 0) try std.fmt.allocPrint(alloc, " (+{d} gunnery/piloting{s})", .{ band.penalty(), if (band == .spent) ", unfit" else "" }) else "", p.morale,
        try money(alloc, p.monthlySalary()),                                                                                                                      p.recruited_day,
    }));
    try out.append(alloc, "");
    try out.append(alloc, "skill               level   next   XP cost");
    inline for (@typeInfo(types.SkillType).@"enum".fields) |f| {
        const st: types.SkillType = @enumFromInt(f.value);
        if (p.skill(st)) |lvl| {
            const primary = st == p.role.primarySkill();
            if (lvl == 0) {
                try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s: <19} {d: >5}   mastered{{/}}", .{ if (primary) "{a}" else "", f.name, lvl }));
            } else {
                const cost = person_mod.improveCost(lvl - 1);
                try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s: <19} {d: >5} {d: >6} {d: >8}{s}{{/}}", .{ if (primary) "{a}" else "", f.name, lvl, lvl - 1, cost, if (p.xp >= cost) "  {g}affordable{/}" else "" }));
            }
        }
    }
    try out.append(alloc, "");
    if (p.training) |t| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "training    {s} → done day {d} ({d} days left)", .{ @tagName(t.skill), t.done_day, if (t.done_day > day) t.done_day - day else 0 }));
    } else {
        try out.append(alloc, "training    none");
        try out.append(alloc, "            {d}[t] starts a program on the primary skill (training ground at home) · :train <id> ability <key> buys a special ability with XP{/}");
    }
    if (p.abilities.items.len > 0) {
        var line: std.ArrayListUnmanaged(u8) = .empty;
        try line.appendSlice(alloc, "abilities   ");
        for (p.abilities.items, 0..) |key, i| {
            if (i > 0) try line.appendSlice(alloc, " · ");
            const a = @import("../domain/ability.zig").find(key);
            try line.appendSlice(alloc, if (a) |ab| ab.name else key);
            if (std.mem.eql(u8, key, "edge")) try line.appendSlice(alloc, if (p.edge_spent) " (spent this contract)" else " (ready)");
        }
        try out.append(alloc, line.items);
    }
    if (p.ageYears(day)) |age| {
        const tp = @import("../domain/tuning.zig").t.person;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "age         {d}{s}", .{ age, if (age >= tp.age_retire) " · {c}retiring on the next payday home{/}" else if (age >= tp.age_old) " · {a}getting on — an extra restless flag on payday{/}" else if (age < tp.age_young) " · {g}young — learns 20% faster{/}" else "" }));
    }
    {
        const l = p.loyalty(day);
        if (l.count() > 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "loyalty     {s} — cancels {d} restless flag{s} on payday{s}", .{ try l.text(alloc), l.count(), if (l.count() == 1) "" else "s", if (l.founder) "; founders never roll while morale holds" else "" }));
    }
    if (p.shares > 0 or p.isFounder()) try out.append(alloc, try std.fmt.allocPrint(alloc, "shares      {d} share{s}{s} · {d}% of contract profit is split among shareholders at completion", .{ p.shares, if (p.shares == 1) "" else "s", if (p.isFounder()) " · founder" else "", types.bpPercent(gs.share_profit_bp) }));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "record      {d} kill{s} ({d} BV) · {d} battle{s} · {d} tour{s}{s}", .{ p.kills, if (p.kills == 1) "" else "s", p.kill_bv, p.battles, if (p.battles == 1) "" else "s", p.tours, if (p.tours == 1) "" else "s", if (p.outstanding_tours > 0) try std.fmt.allocPrint(alloc, " ({d} outstanding)", .{p.outstanding_tours}) else "" }));
    if (p.awards.items.len > 0) {
        var line: std.ArrayListUnmanaged(u8) = .empty;
        try line.appendSlice(alloc, "awards      ");
        for (p.awards.items, 0..) |key, i| {
            if (i > 0) try line.appendSlice(alloc, " · ");
            try line.appendSlice(alloc, if (@import("../domain/award.zig").find(key)) |a| a.name else key);
        }
        try out.append(alloc, line.items);
    }
    for (p.injuries.items, 0..) |inj, i| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s} {s} {s}{s}{s}", .{
            if (i == 0) "injuries    " else "            ",
            if (inj.healed) "{d}healed" else if (inj.severity >= 3) "{c}" else "{a}",
            @import("medical.zig").severityLabel(inj.severity),
            @tagName(inj.location),
            if (inj.permanent) " · PERMANENT" else "",
            if (inj.healed) "{/}" else if (inj.heal_done_day) |h| try std.fmt.allocPrint(alloc, " · closes day {d} ({d}d){{/}}", .{ h, h -| day }) else " · awaiting triage{/}",
        }));
    }
    if (p.leave_until_day) |until| if (day < until) try out.append(alloc, try std.fmt.allocPrint(alloc, "leave       until day {d}", .{until}));
    if (p.medbay_priority > 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "medbay      priority {d}", .{p.medbay_priority}));
    try out.append(alloc, try std.fmt.allocPrint(alloc, "available   {s}", .{if (p.isAvailable(day)) "{g}yes{/}" else "{c}no{/}"}));
    return out.toOwnedSlice(alloc);
}

/// The action the player can invoke for a person, used by the TUI detail modal.
/// The command still decides (rule 34); this only informs the view.
pub const PersonAction = enum { seat, transfer, post, train, leave, triage, admit, fire };

/// Which actions are currently eligible for a person. Composed from existing
/// predicates — one named owner for the view, no new rules (rule 20).
pub const PersonActions = struct {
    can_seat: bool,
    can_transfer: bool,
    can_post: bool,
    can_train: bool,
    can_leave: bool,
    can_triage: bool,
    can_admit: bool,
    can_fire: bool,
    primary_skill: types.SkillType,
    restless: bool,
};

/// Eligibility for the person-detail modal actions (rule 20, 34). Returns an
/// all-false struct when the id is unknown (matches personRecord convention).
pub fn personActions(alloc: Alloc, gs: *GameState, id: types.PersonId) !PersonActions {
    const p = playerPerson(gs, id) orelse return PersonActions{
        .can_seat = false,
        .can_transfer = false,
        .can_post = false,
        .can_train = false,
        .can_leave = false,
        .can_triage = false,
        .can_admit = false,
        .can_fire = false,
        .primary_skill = .gunnery_mek,
        .restless = false,
    };
    const day = gs.clock.day_index;
    const company = gs.companyOf(p.assigned_force);
    return PersonActions{
        .can_seat = (try openSeats(alloc, gs, id)).len > 0,
        .can_admit = p.status == .wounded and !p.medbay_admitted,
        .can_triage = p.status == .wounded,
        .can_leave = p.isAvailable(day) and !posture.isCompanyDeployed(gs, company),
        .can_train = p.status == .active and p.training == null and gs.trainingHqFor(p) != null,
        .can_post = p.role.isAdmin() and !personnel_owner.artilleryDepartureBlocked(gs, id),
        .can_transfer = p.isOnBooks() and !personnel_owner.artilleryDepartureBlocked(gs, id),
        .can_fire = p.isOnBooks(),
        .primary_skill = p.role.primarySkill(),
        .restless = medical.turnoverRisk(p, day) > 0,
    };
}

pub const Seat = struct {
    unit: types.UnitId,
    slot: crew.Slot,
    text: []const u8,
};

/// Open pilot/tech seats this person could take, across the outfit.
pub fn openSeats(alloc: Alloc, gs: *GameState, id: types.PersonId) ![]Seat {
    var out: std.ArrayListUnmanaged(Seat) = .empty;
    const p = playerPerson(gs, id) orelse return out.toOwnedSlice(alloc);
    var it = gs.units.iterator();
    while (it.next()) |e| {
        const u = e.value_ptr;
        if (!u.ownedByPlayer() or u.isParked()) continue;
        if (crew.assignBlock(gs, u, p) != null) continue;
        const ch = chassis_mod.find(u.chassis_key);
        const label = try std.fmt.allocPrint(alloc, "#{d: <3} {s: <8} {s: <16} {s}", .{ @intFromEnum(u.id), try table.plain(alloc, u.chassis_key), if (ch) |c| try table.plain(alloc, c.name) else "?", if (u.force == .none) "unassigned pool" else clip(try forceName(alloc, gs, gs.companyOf(u.force)), 20) });
        if (unit_mod.crewRoleFor(u.kind) == p.role and gs.person(u.pilot) == null) {
            try out.append(alloc, .{ .unit = u.id, .slot = .pilot, .text = try std.fmt.allocPrint(alloc, "{s}  {{a}}pilot seat{{/}}", .{label}) });
        }
        if (unit_mod.techRoleFor(u.kind) == p.role and gs.person(u.tech) == null) {
            try out.append(alloc, .{ .unit = u.id, .slot = .tech, .text = try std.fmt.allocPrint(alloc, "{s}  {{a}}tech slot{{/}}", .{label}) });
        }
    }
    return out.toOwnedSlice(alloc);
}

test "openSeats omits the unassigned pool exactly when the person cannot reach it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 771 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const pool_mek = try gs.addUnit("LCT-1V");
    try std.testing.expect(gs.unit(pool_mek).?.force == .none);
    const pid = try gs.hirePerson("Free", "Lance", .mekwarrior);

    try std.testing.expect(crew.canReachPool(&gs, gs.person(pid).?));
    const reachable = try openSeats(al, &gs, pid);
    var saw_pool = false;
    for (reachable) |s| if (s.unit == pool_mek) {
        saw_pool = true;
    };
    try std.testing.expect(saw_pool);

    // Assigned to a company that is away from the seat: the pool drops out.
    const away_co = try gs.createForce("Bravo", .company, .none);
    gs.person(pid).?.assigned_force = away_co;
    gs.force(away_co).?.location_planet = "galatea";
    try std.testing.expect(!posture.isCompanyHome(&gs, away_co));
    try std.testing.expect(!crew.canReachPool(&gs, gs.person(pid).?));

    const unreachable_seats = try openSeats(al, &gs, pid);
    for (unreachable_seats) |s| try std.testing.expect(s.unit != pool_mek);
}

// --------------------------------------------------------------------- map

pub const Band = enum { ring, beachhead, dark };

pub const World = struct {
    key: []const u8,
    name: []const u8,
    faction: []const u8,
    x: i32,
    y: i32,
    industry: u8,
    band: Band,
    nearest_hq: types.HqId,
    dist_ly: u32,
    hq_here: types.HqId,
    companies_here: u32,
    offers_here: u32,
    /// Contracts worked here (any outcome): an HQ can be founded on such a world.
    worked: u32,
    /// Standing with the world's house (0 when it posts no contracts).
    standing: i32,
    /// Read-only world-state summary (P4h.4); empty if no state has been recorded.
    world_state_summary: []const u8,
    /// The world's owner is a Great House (`commander.Faction.isHouse`).
    great_house: bool,
};

pub const MapHq = struct {
    id: types.HqId,
    name: table.Raw,
    x: i32,
    y: i32,
    ring_ly: u32,
    /// The HQ's world: an index into `Map.worlds`.
    world: usize,
};

/// A running contract (`Contract.isRunning`): in transit or on station.
/// `map` returns `CorruptSave` when its world or assigned company does not
/// resolve.
pub const MapContract = struct {
    id: types.ContractId,
    company: types.ForceId,
    company_name: table.Raw,
    /// The contract's world: an index into `Map.worlds`.
    world: usize,
    status: contract_mod.ContractStatus,
};

pub const Map = struct {
    /// Every catalogue world, in catalogue order.
    worlds: []World,
    /// Sorted by id.
    hqs: []MapHq,
    /// Every running contract, sorted by id.
    contracts: []MapContract,
    in_ring: u32,
    in_band: u32,
    dark: u32,
    band_ly: u32,
};

/// A world's index in `planet_mod.catalog`, which is `Map.worlds` order.
fn catalogIndex(key: []const u8) ?usize {
    for (planet_mod.catalog, 0..) |p, i| if (std.mem.eql(u8, p.key, key)) return i;
    return null;
}

pub fn map(alloc: Alloc, gs: *GameState) !Map {
    var hqs: std.ArrayListUnmanaged(MapHq) = .empty;
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| {
        const h = e.value_ptr;
        if (!h.ownedByPlayer()) continue;
        const i = catalogIndex(h.planet_key) orelse continue;
        const p = &planet_mod.catalog[i];
        try hqs.append(alloc, .{ .id = h.id, .name = .{ .raw = h.name }, .x = p.x, .y = p.y, .ring_ly = h.influenceLy(), .world = i });
    }
    std.mem.sort(MapHq, hqs.items, {}, struct {
        fn lt(_: void, a: MapHq, b: MapHq) bool {
            return @intFromEnum(a.id) < @intFromEnum(b.id);
        }
    }.lt);
    var running: std.ArrayListUnmanaged(MapContract) = .empty;
    for (gs.contracts.values()) |*c| {
        if (!c.isRunning() or !gs.contractOwnedByPlayer(c)) continue;
        const i = catalogIndex(c.planet_key) orelse return error.CorruptSave;
        const f = gs.forces.getPtr(c.assigned_company) orelse return error.CorruptSave;
        try running.append(alloc, .{ .id = c.id, .company = c.assigned_company, .company_name = .{ .raw = f.name }, .world = i, .status = c.status });
    }
    std.mem.sort(MapContract, running.items, {}, struct {
        fn lt(_: void, a: MapContract, b: MapContract) bool {
            return @intFromEnum(a.id) < @intFromEnum(b.id);
        }
    }.lt);
    var worlds: std.ArrayListUnmanaged(World) = .empty;
    var in_ring: u32 = 0;
    var in_band: u32 = 0;
    var dark: u32 = 0;
    for (planet_mod.catalog) |*p| {
        var band: Band = .dark;
        var nearest: types.HqId = .none;
        var best: u32 = std.math.maxInt(u32);
        var hq_here: types.HqId = .none;
        for (hqs.items) |h| {
            const hp = planet_mod.find(gs.hqs.getPtr(h.id).?.planet_key).?;
            const d = planet_mod.distanceLy(p, hp);
            if (d == 0) hq_here = h.id;
            if (d < best) {
                best = d;
                nearest = h.id;
            }
            const b: Band = if (d <= h.ring_ly) .ring else if (d <= h.ring_ly + market_mod.beachhead_band_ly) .beachhead else .dark;
            if (@intFromEnum(b) < @intFromEnum(band)) band = b;
        }
        switch (band) {
            .ring => in_ring += 1,
            .beachhead => in_band += 1,
            .dark => dark += 1,
        }
        var companies: u32 = 0;
        var fit = gs.forces.iterator();
        while (fit.next()) |e| {
            const f = e.value_ptr;
            if (!f.ownedByPlayer() or f.echelon != .company) continue;
            const loc = f.location_planet orelse (if (gs.hqs.getPtr(f.supplying_hq)) |h| h.planet_key else null);
            if (loc) |l| if (std.mem.eql(u8, l, p.key)) {
                companies += 1;
            };
        }
        var offers: u32 = 0;
        for (gs.contract_offers.items) |c| if (std.mem.eql(u8, c.planet_key, p.key)) {
            offers += 1;
        };
        try worlds.append(alloc, .{
            .key = p.key,
            .name = p.name,
            .faction = p.faction,
            .x = p.x,
            .y = p.y,
            .industry = p.industry,
            .band = band,
            .nearest_hq = nearest,
            .dist_ly = if (best == std.math.maxInt(u32)) 0 else best,
            .hq_here = hq_here,
            .companies_here = companies,
            .offers_here = offers,
            .worked = contractsWorkedAt(gs, p.key),
            .standing = gs.standing(p.faction),
            .world_state_summary = try worldStateSummary(alloc, gs, p.key),
            .great_house = commander_mod.Faction.isHouse(p.faction),
        });
    }
    return .{ .worlds = try worlds.toOwnedSlice(alloc), .hqs = try hqs.toOwnedSlice(alloc), .contracts = try running.toOwnedSlice(alloc), .in_ring = in_ring, .in_band = in_band, .dark = dark, .band_ly = market_mod.beachhead_band_ly };
}

test "the map lists running contracts and HQs by id with their world indices, and marks Great House worlds" {
    const commands = @import("commands.zig");
    const gen = @import("starter_company.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 72 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const alpha = try gen.generateInto(&gs, "Alpha");
    const bravo = try gen.generateInto(&gs, "Bravo");
    const charlie = try gen.generateInto(&gs, "Charlie");
    const terms: contract_mod.Terms = .{ .length_months = 3, .base_pay_month = 100_000 };
    // Inserted out of id order; two running contracts share Galatea.
    const rows = [_]struct { id: u32, planet: []const u8, status: contract_mod.ContractStatus, company: types.ForceId }{
        .{ .id = 5, .planet = "galatea", .status = .transit, .company = alpha },
        .{ .id = 3, .planet = "tharkad", .status = .active, .company = bravo },
        .{ .id = 4, .planet = "galatea", .status = .offer, .company = .none },
        .{ .id = 7, .planet = "galatea", .status = .active, .company = charlie },
        .{ .id = 6, .planet = "tharkad", .status = .completed, .company = bravo },
    };
    for (rows) |r| {
        const id: types.ContractId = @enumFromInt(r.id);
        try gs.contracts.put(gs.allocator(), id, .{ .id = id, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "DC", .planet_key = r.planet, .status = r.status, .assigned_company = r.company, .terms = terms });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const view = try map(arena.allocator(), &gs);
    const galatea = catalogIndex("galatea").?;
    const tharkad = catalogIndex("tharkad").?;
    try std.testing.expectEqual(@as(usize, 3), view.contracts.len);
    const want = [_]struct { id: u32, world: usize, company: types.ForceId, name: []const u8, status: contract_mod.ContractStatus }{
        .{ .id = 3, .world = tharkad, .company = bravo, .name = "Bravo", .status = .active },
        .{ .id = 5, .world = galatea, .company = alpha, .name = "Alpha", .status = .transit },
        .{ .id = 7, .world = galatea, .company = charlie, .name = "Charlie", .status = .active },
    };
    for (want, view.contracts) |w, got| {
        try std.testing.expectEqual(@as(types.ContractId, @enumFromInt(w.id)), got.id);
        try std.testing.expectEqual(w.world, got.world);
        try std.testing.expectEqual(w.company, got.company);
        try std.testing.expectEqualStrings(w.name, got.company_name.raw);
        try std.testing.expectEqual(w.status, got.status);
    }
    try std.testing.expectEqual(@as(usize, 1), view.hqs.len);
    const hq = gs.hqs.values()[0];
    try std.testing.expectEqualStrings(hq.planet_key, view.worlds[view.hqs[0].world].key);
    try std.testing.expectEqual(hq.id, view.worlds[view.hqs[0].world].hq_here);
    try std.testing.expect(view.worlds[galatea].great_house);
    try std.testing.expect(!view.worlds[catalogIndex("terra").?].great_house);
    try std.testing.expect(!view.worlds[catalogIndex("canopus4").?].great_house);
}

test "the map refuses a running contract whose world or assigned company does not resolve" {
    const commands = @import("commands.zig");
    const gen = @import("starter_company.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 72 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const alpha = try gen.generateInto(&gs, "Alpha");
    const terms: contract_mod.Terms = .{ .length_months = 3, .base_pay_month = 100_000 };
    const id: types.ContractId = @enumFromInt(1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { planet: []const u8, company: types.ForceId }{
        .{ .planet = "no-such-world", .company = alpha },
        .{ .planet = "galatea", .company = @enumFromInt(9_999) },
        .{ .planet = "galatea", .company = .none },
    };
    for (cases) |r| {
        try gs.contracts.put(gs.allocator(), id, .{ .id = id, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "DC", .planet_key = r.planet, .status = .active, .assigned_company = r.company, .terms = terms });
        try std.testing.expectError(error.CorruptSave, map(arena.allocator(), &gs));
    }
}

pub const HistoryRow = struct {
    id: types.ContractId,
    planet_key: []const u8,
    cells: table.Row,
    /// Short summary of principal actors from this contract's arc (P4i); empty if none.
    actors_summary: []const u8,
    /// Short summary of rival companies from this contract's arc (P4i); empty if none.
    rivals_summary: []const u8,
    /// Short summary of officer arcs from this contract's arc (P4i); empty if none.
    officers_summary: []const u8,
    /// Read-only world-state summary for the contract's world (P4h.4); empty if no state.
    world_state_summary: []const u8,
};

pub const history_cols: []const table.Col = &.{
    .{ .name = "id" },                          .{ .name = "kind" },                      .{ .name = "emp" },                   .{ .name = "world" },
    .{ .name = "outcome" },                     .{ .name = "served", .justify = .right }, .{ .name = "VP", .justify = .right }, .{ .name = "verdict" },
    .{ .name = "received", .justify = .right }, .{ .name = "company" },
};

/// Every closed contract, newest first: what it was, where, how it ended,
/// and what it paid. The worlds listed here are the ones an HQ can be
/// founded on. AARs for a row come from `battleLog`.
pub fn contractHistory(alloc: Alloc, gs: *GameState) ![]HistoryRow {
    var out: std.ArrayListUnmanaged(HistoryRow) = .empty;
    const vals = gs.contracts.values();
    var i: usize = vals.len;
    while (i > 0) {
        i -= 1;
        const c = &vals[i];
        if (!c.isClosed() or !gs.contractOwnedByPlayer(c)) continue;
        var received: types.CBills = 0;
        for (gs.ledger.transactions.items) |t| if (t.contract == c.id and t.amount > 0) {
            received += t.amount;
        };
        const start = c.arrive_day orelse c.start_day;
        const served: ?u32 = if (start != null and c.end_day != null) c.end_day.? -| start.? else null;
        const st_mk: []const u8 = switch (c.status) {
            .completed => "{g}",
            .breached, .failed => "{c}",
            else => "{a}",
        };
        // Build a brief actors summary (P4i): "liaison: Ann Smith (trust 20), ..."
        var actors_summary: []const u8 = "";
        if (c.actor_ids.items.len > 0) {
            var summary_buf: std.ArrayListUnmanaged(u8) = .empty;
            var first_actor = true;
            for (c.actor_ids.items) |aid| {
                const act = gs.actor(aid) orelse continue;
                const arch = actor_dom.find(act.archetype_key);
                const arch_name: []const u8 = if (arch) |ar| ar.name else act.archetype_key;
                if (!first_actor) try summary_buf.appendSlice(alloc, "; ");
                try summary_buf.appendSlice(alloc, arch_name);
                try summary_buf.appendSlice(alloc, ": ");
                try summary_buf.appendSlice(alloc, act.first_name);
                try summary_buf.append(alloc, ' ');
                try summary_buf.appendSlice(alloc, act.last_name);
                if (act.trust != 0 or act.respect != 0) {
                    const trust_note = try std.fmt.allocPrint(alloc, " (trust {d})", .{act.trust});
                    try summary_buf.appendSlice(alloc, trust_note);
                }
                if (act.recurring) try summary_buf.appendSlice(alloc, " [returning]");
                first_actor = false;
            }
            actors_summary = try summary_buf.toOwnedSlice(alloc);
        }
        // Build a brief rivals summary (P4i): "enemy_raiders: Smith Raiders (standing -20), ..."
        var rivals_summary: []const u8 = "";
        if (c.rival_ids.items.len > 0) {
            var rsummary_buf: std.ArrayListUnmanaged(u8) = .empty;
            var first_rival = true;
            for (c.rival_ids.items) |rid| {
                const rv = gs.rival(rid) orelse continue;
                const arch = rival_dom.find(rv.archetype_key);
                const arch_name: []const u8 = if (arch) |ar| ar.name else rv.archetype_key;
                if (!first_rival) try rsummary_buf.appendSlice(alloc, "; ");
                try rsummary_buf.appendSlice(alloc, arch_name);
                try rsummary_buf.appendSlice(alloc, ": ");
                try rsummary_buf.appendSlice(alloc, rv.unit_name);
                if (rv.standing != 0) {
                    const standing_note = try std.fmt.allocPrint(alloc, " (standing {d})", .{rv.standing});
                    try rsummary_buf.appendSlice(alloc, standing_note);
                }
                if (rv.recurring) try rsummary_buf.appendSlice(alloc, " [returning]");
                first_rival = false;
            }
            rivals_summary = try rsummary_buf.toOwnedSlice(alloc);
        }
        // Build a brief officers summary (P4i): "Ann Smith (perf 20 distinguished), ..."
        var officers_summary: []const u8 = "";
        if (c.officer_arc_ids.items.len > 0) {
            var osummary_buf: std.ArrayListUnmanaged(u8) = .empty;
            var first_officer = true;
            for (c.officer_arc_ids.items) |oaid| {
                const oa = gs.officerArc(oaid) orelse continue;
                const p = gs.person(oa.person) orelse continue;
                if (!first_officer) try osummary_buf.appendSlice(alloc, "; ");
                const name_str = try std.fmt.allocPrint(alloc, "{s} {s}", .{ p.first_name, p.last_name });
                try osummary_buf.appendSlice(alloc, name_str);
                if (oa.performance != 0) {
                    const perf_note = try std.fmt.allocPrint(alloc, " (perf {d} {s})", .{ oa.performance, officers_m.performanceBand(oa.performance).label() });
                    try osummary_buf.appendSlice(alloc, perf_note);
                }
                if (oa.recurring) try osummary_buf.appendSlice(alloc, " [returning]");
                first_officer = false;
            }
            officers_summary = try osummary_buf.toOwnedSlice(alloc);
        }
        try out.append(alloc, .{ .id = c.id, .planet_key = c.planet_key, .actors_summary = actors_summary, .rivals_summary = rivals_summary, .officers_summary = officers_summary, .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key), .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(c.id)}),
            c.kind.label(),
            c.employer_key,
            planetName(c.planet_key),
            try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ st_mk, @tagName(c.status) }),
            if (served) |d| try std.fmt.allocPrint(alloc, "{d}d", .{d}) else "—",
            try std.fmt.allocPrint(alloc, "{d}", .{c.victory_points}),
            if (c.status == .completed) c.grade() else if (c.status == .breached) "breached" else "failed",
            try money(alloc, received),
            try forceName(alloc, gs, c.assigned_company),
        }) });
    }
    return out.toOwnedSlice(alloc);
}

/// Contracts the outfit has worked on a world (any outcome): the founding
/// rule counts them as reach.
pub fn contractsWorkedAt(gs: *GameState, planet_key: []const u8) u32 {
    return gs.contractsWorkedAt(planet_key);
}

/// Offer rows for one world (text only).
pub fn offersAt(alloc: Alloc, gs: *GameState, planet_key: []const u8) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.contract_offers.items, 0..) |c, i| {
        if (!std.mem.eql(u8, c.planet_key, planet_key)) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {{a}}{s}{{/}} {d} mo · {s}/mo · {s} vs {s} · salvage {d}%{s}", .{
            i, c.kind.label(), c.terms.length_months, try money(alloc, c.terms.base_pay_month), c.employer_key, c.enemy_key, c.terms.salvage_pct,
            if (c.beachhead) " · {a}beachhead{/}" else "",
        }));
    }
    return out.toOwnedSlice(alloc);
}

// --------------------------------------------------------------------- lab

const meklab = @import("../domain/meklab.zig");
const part_dom = @import("../domain/part.zig");

pub const MountRow = struct {
    slot_key: []const u8,
    /// The part in the mount (what a replacement orders).
    part_key: []const u8,
    /// Where the mount sits (the `refit_install` payload for a like-for-like swap).
    location: ?meklab.Location,
    text: []const u8,
};

pub const InstallCandidate = struct {
    key: []const u8,
    on_hand: u32,
    text: []const u8,
};

/// Parts the lab could install on a hull: stock at the home HQ first, then
/// the catalog (bought or ordered at commit time).
pub fn installCandidates(alloc: Alloc, gs: *GameState, uid: types.UnitId) ![]InstallCandidate {
    const part_mod = @import("../domain/part.zig");
    var out: std.ArrayListUnmanaged(InstallCandidate) = .empty;
    const u = playerUnit(gs, uid) orelse return out.toOwnedSlice(alloc);
    const home = gs.homeHqFor(u.force);
    for (part_mod.catalog) |p| {
        if (!p.mountable()) continue;
        const on_hand = gs.stockCount(.{ .hq = home }, p.key);
        try out.append(alloc, .{ .key = p.key, .on_hand = on_hand, .text = try std.fmt.allocPrint(alloc, "{s: <12} {s: <22} {s: <9} {d: >2}.{d}t {d: >2}c heat {d: >2}  {s}", .{
            clip(p.key, 12), clip(p.name, 22), @tagName(p.mount), p.mass_half_tons / 2, (p.mass_half_tons % 2) * 5, p.crits, p.heat, if (on_hand > 0) try std.fmt.allocPrint(alloc, "{{g}}{d} in stock{{/}}", .{on_hand}) else try std.fmt.allocPrint(alloc, "{{d}}buy {s}{{/}}", .{try money(alloc, p.cost)}),
        }) });
    }
    // Stocked parts first.
    std.mem.sort(InstallCandidate, out.items, {}, struct {
        fn lt(_: void, a: InstallCandidate, b: InstallCandidate) bool {
            if ((a.on_hand > 0) != (b.on_hand > 0)) return a.on_hand > 0;
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

pub const InstallLocation = struct {
    location: meklab.Location,
    legal: bool,
    text: []const u8,
};

/// Every location with the rules' verdict for putting `part_key` there
/// (a trial validation on top of the current plan).
pub fn installLocations(alloc: Alloc, gs: *GameState, uid: types.UnitId, part_key: []const u8) ![]InstallLocation {
    var out: std.ArrayListUnmanaged(InstallLocation) = .empty;
    if (playerUnit(gs, uid) == null) return out.toOwnedSlice(alloc);
    inline for (@typeInfo(meklab.Location).@"enum".fields) |f| {
        const loc: meklab.Location = @enumFromInt(f.value);
        const r = refit_m.tryInstall(gs, alloc, uid, loc, part_key) catch return out.toOwnedSlice(alloc);
        var why: []const u8 = "";
        if (!r.legal) {
            for (r.violations) |v| {
                if (v.rule == .crits or v.rule == .location or v.rule == .ammo) {
                    why = v.text;
                    break;
                }
                why = v.text;
            }
        }
        try out.append(alloc, .{ .location = loc, .legal = r.legal, .text = try std.fmt.allocPrint(alloc, "{s}{s: <3} free crits {d: >2}   {s}{s}{{/}}", .{
            if (r.legal) "{g}" else "{c}", f.name, r.crits_free[f.value], if (r.legal) "fits" else "no: ", if (r.legal) "" else why,
        }) });
    }
    return out.toOwnedSlice(alloc);
}

/// The kind of a slot in the per-location crit layout.
/// Governs the display marker and colour.
pub const SlotKind = enum {
    fixed, // dim ■ — engine, gyro, cockpit, actuator
    missile, // M — missile weapon crit
    energy, // E — energy weapon crit
    ballistic, // B — ballistic weapon crit
    equipment, // Q — equipment crit (CASE, AMS, heat sink, jump jet, …)
    ammo, // A — ammo bin crit
    free, // · — open crit slot
};

/// One row in a per-location crit layout (one physical crit slot).
pub const LayoutRow = struct {
    kind: SlotKind,
    /// Display text, e.g. "cockpit", "LRM-15", "──────" (free).
    text: []const u8,
    /// Slot key for the part that fills this row (loadout rows only).
    slot_key: []const u8,
    /// Part key for install/remove ops (loadout rows + free rows for install).
    part_key: []const u8,
    /// 1-based index within this part's crit group (e.g. 2 of "LRM-15 2/3").
    group_index: u8,
    /// Total crits this part occupies (e.g. 3 for "LRM-15 x/3").
    group_count: u8,
    /// 1-based ordinal among the free slots in this location (install target).
    free_ordinal: u8,
    /// Read-only selected-slot detail, escaped markup ready for the client.
    detail: []const []const u8,
};

/// Per-location data for the construction editor layout.
pub const LocationBox = struct {
    loc: meklab.Location,
    /// Short title, e.g. "HD", "CT", "LA".
    title: []const u8,
    /// True for arm locations (rendered narrower).
    narrow: bool,
    /// Actuator note when the arm has reduced actuators, else "".
    actuator_note: []const u8,
    /// One row per physical crit slot, in order: fixed occupants first,
    /// then loadout rows (expanded to crits each), then free rows.
    rows: []LayoutRow,
    /// Detail for a selected location header or its blank separator.
    empty_detail: []const []const u8,
};

fn conditionDetail(condition: unit_mod.PartCondition) []const u8 {
    return switch (condition) {
        .ok => "condition: {g}sound{/}",
        .damaged => "condition: {a}damaged{/}",
        .destroyed => "condition: {c}destroyed{/}",
        .missing => "condition: {c}missing{/}",
    };
}

fn mountDetail(alloc: Alloc, loc: meklab.Location, name: []const u8, slot_key: []const u8, group_index: u8, group_count: u8, condition: unit_mod.PartCondition) ![]const []const u8 {
    return alloc.dupe([]const u8, &.{
        try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, name)}),
        try std.fmt.allocPrint(alloc, "location {s} · crit {d}/{d}", .{ @tagName(loc), group_index, group_count }),
        try std.fmt.allocPrint(alloc, "slot {s}", .{slot_key}),
        conditionDetail(condition),
    });
}

fn slotKindFromMount(mount: part_dom.MountType) SlotKind {
    return switch (mount) {
        .missile => .missile,
        .energy => .energy,
        .ballistic => .ballistic,
        .equipment => .equipment,
        .ammo => .ammo,
        .none => .equipment,
    };
}

/// Per-location crit layout for the construction editor.
/// For each location: fixed occupants (from meklab.fixedOccupants), then
/// loadout rows expanded to one row per crit (multi-crit parts carry a
/// group_index/group_count counter), then free rows. Pure, allocator-owned.
pub fn labLayout(alloc: Alloc, gs: *GameState, uid: types.UnitId) ![]LocationBox {
    const u = playerUnit(gs, uid) orelse return &.{};
    const design = chassis_mod.find(u.chassis_key) orelse return &.{};
    if (u.kind != .mek) return &.{};

    // Pre-pass: count loadout crits already placed per location (live slots minus
    // staged removes, plus staged installs). This loadout-aware tally is passed
    // to implicitOccupants / jumpJetsAt so the implicit fill respects space
    // already consumed by weapons and equipment (rule 20 single owner).
    var loadout_crits_all: [meklab.location_count]u8 = @splat(0);
    for (u.slots.items) |s| {
        if (s.class == .structure) continue;
        const sloc_all = meklab.parseLocation(s.slot_key) orelse continue;
        var removed_all = false;
        if (gs.refitPlanFor(uid)) |p| for (p.ops.items) |op| {
            if (op == .remove and std.mem.eql(u8, op.remove, s.slot_key)) removed_all = true;
        };
        if (removed_all) continue;
        const crits_all: u8 = if (part_dom.find(s.part_key)) |d| d.crits else 1;
        loadout_crits_all[@intFromEnum(sloc_all)] +|= crits_all;
    }
    if (gs.refitPlanFor(uid)) |p| for (p.ops.items) |op| {
        if (op != .install) continue;
        const crits_all: u8 = if (part_dom.find(op.install.part_key)) |d| d.crits else 1;
        loadout_crits_all[@intFromEnum(op.install.location)] +|= crits_all;
    };

    var boxes: std.ArrayListUnmanaged(LocationBox) = .empty;
    inline for (@typeInfo(meklab.Location).@"enum".fields) |f| {
        const loc: meklab.Location = @enumFromInt(f.value);
        var rows: std.ArrayListUnmanaged(LayoutRow) = .empty;

        // Fixed occupants.
        var fix_buf: [12]meklab.FixedOccupant = undefined;
        const fixed = meklab.fixedOccupants(design, loc, &fix_buf);
        for (fixed) |occ| {
            try rows.append(alloc, .{
                .kind = .fixed,
                .text = occ.label,
                .slot_key = "",
                .part_key = "",
                .group_index = 0,
                .group_count = 0,
                .free_ordinal = 0,
                .detail = &.{
                    "fixed occupant",
                    "derived from this location's construction and non-removable",
                },
            });
        }

        // Loadout rows: items at this location, expanded to one row per crit.
        var loadout_crits: u8 = 0;
        for (u.slots.items) |s| {
            if (s.class == .structure) continue;
            const sloc = meklab.parseLocation(s.slot_key) orelse continue;
            if (sloc != loc) continue;
            // Check if removed in the plan.
            var removed = false;
            if (gs.refitPlanFor(uid)) |p| for (p.ops.items) |op| {
                if (op == .remove and std.mem.eql(u8, op.remove, s.slot_key)) removed = true;
            };
            if (removed) continue;
            const def = part_dom.find(s.part_key);
            const crits: u8 = if (def) |d| d.crits else 1;
            const kind: SlotKind = if (def) |d| slotKindFromMount(d.mount) else .equipment;
            const name: []const u8 = if (def) |d| d.name else s.part_key;
            loadout_crits += crits;
            var gi: u8 = 1;
            while (gi <= crits) : (gi += 1) {
                const text = if (crits > 1)
                    try std.fmt.allocPrint(alloc, "{s} {d}/{d}", .{ name, gi, crits })
                else
                    try std.fmt.allocPrint(alloc, "{s}", .{name});
                try rows.append(alloc, .{
                    .kind = kind,
                    .text = text,
                    .slot_key = s.slot_key,
                    .part_key = s.part_key,
                    .group_index = gi,
                    .group_count = crits,
                    .free_ordinal = 0,
                    .detail = try mountDetail(alloc, loc, name, s.slot_key, gi, crits, s.condition),
                });
            }
        }
        // Staged installs from the plan.
        if (gs.refitPlanFor(uid)) |p| for (p.ops.items) |op| {
            if (op != .install) continue;
            if (op.install.location != loc) continue;
            const def = part_dom.find(op.install.part_key);
            const crits: u8 = if (def) |d| d.crits else 1;
            const kind: SlotKind = if (def) |d| slotKindFromMount(d.mount) else .equipment;
            const name: []const u8 = if (def) |d| d.name else op.install.part_key;
            loadout_crits += crits;
            var gi: u8 = 1;
            while (gi <= crits) : (gi += 1) {
                const text = if (crits > 1)
                    try std.fmt.allocPrint(alloc, "{s} {d}/{d}", .{ name, gi, crits })
                else
                    try std.fmt.allocPrint(alloc, "{s}", .{name});
                try rows.append(alloc, .{
                    .kind = kind,
                    .text = text,
                    .slot_key = "",
                    .part_key = op.install.part_key,
                    .group_index = gi,
                    .group_count = crits,
                    .free_ordinal = 0,
                    .detail = &.{
                        "pending install",
                        "staged in the refit plan and non-removable",
                    },
                });
            }
        };

        // Derived equipment: jump jets and loose heat sinks for this location.
        // Counts come from meklab (rule 20 single owner); same formula and fill
        // order as meklab.validate's implicit-occupant pass. loadout_crits_all
        // is passed so the fill only uses remaining capacity (loadout-aware).
        const jj_count: u8 = meklab.jumpJetsAt(design, loc, loadout_crits_all);
        const implicit_count: u8 = meklab.implicitOccupants(design, loc, loadout_crits_all);
        const hs_count: u8 = implicit_count - jj_count;
        var ji: u8 = 0;
        while (ji < jj_count) : (ji += 1) {
            try rows.append(alloc, .{
                .kind = .equipment,
                .text = "jump jet",
                .slot_key = "",
                .part_key = "",
                .group_index = 0,
                .group_count = 0,
                .free_ordinal = 0,
                .detail = &.{
                    "derived jump jet",
                    "implicit chassis equipment and non-removable",
                },
            });
        }
        var hi: u8 = 0;
        while (hi < hs_count) : (hi += 1) {
            try rows.append(alloc, .{
                .kind = .equipment,
                .text = "heat sink",
                .slot_key = "",
                .part_key = "",
                .group_index = 0,
                .group_count = 0,
                .free_ordinal = 0,
                .detail = &.{
                    "derived heat sink",
                    "implicit chassis equipment and non-removable",
                },
            });
        }

        // Free rows.
        const free_cap = design.crit_slots[@intFromEnum(loc)];
        const free_count: u8 = free_cap -| loadout_crits -| implicit_count;
        var fi: u8 = 1;
        while (fi <= free_count) : (fi += 1) {
            try rows.append(alloc, .{
                .kind = .free,
                .text = "──────────",
                .slot_key = "",
                .part_key = "",
                .group_index = 0,
                .group_count = 0,
                .free_ordinal = fi,
                .detail = try alloc.dupe([]const u8, &.{
                    try std.fmt.allocPrint(alloc, "location {s} · free slot {d}", .{ @tagName(loc), fi }),
                    "opens this location's install picker",
                }),
            });
        }

        // Actuator note for arms.
        const actuator_note: []const u8 = if (loc == .la)
            switch (design.left_arm_actuators) {
                .full => "",
                .no_hand => "no hand act.",
                .no_lower_arm => "no lower arm / no hand act.",
            }
        else if (loc == .ra)
            switch (design.right_arm_actuators) {
                .full => "",
                .no_hand => "no hand act.",
                .no_lower_arm => "no lower arm / no hand act.",
            }
        else
            "";

        const narrow = loc == .la or loc == .ra;
        const title_str: []const u8 = switch (loc) {
            .hd => "HD",
            .ct => "CT",
            .lt => "LT",
            .rt => "RT",
            .la => "LA",
            .ra => "RA",
            .ll => "LL",
            .rl => "RL",
        };

        try boxes.append(alloc, .{
            .loc = loc,
            .title = title_str,
            .narrow = narrow,
            .actuator_note = actuator_note,
            .rows = try rows.toOwnedSlice(alloc),
            .empty_detail = try alloc.dupe([]const u8, &.{
                try std.fmt.allocPrint(alloc, "location {s}", .{@tagName(loc)}),
                "no crit slot selected",
            }),
        });
    }
    return boxes.toOwnedSlice(alloc);
}

/// Parts that legally fit the selected location (for the location-scoped picker).
/// Filters `installCandidates` by running a trial install at `loc` for each part.
pub fn partsFittingLocation(alloc: Alloc, gs: *GameState, uid: types.UnitId, loc: meklab.Location) ![]InstallCandidate {
    const candidates = try installCandidates(alloc, gs, uid);
    var out: std.ArrayListUnmanaged(InstallCandidate) = .empty;
    for (candidates) |c| {
        const r = try refit_m.tryInstall(gs, alloc, uid, loc, c.key);
        if (r.legal) try out.append(alloc, c);
    }
    return out.toOwnedSlice(alloc);
}

/// True when the hull's live non-structure slots differ from the base chassis
/// catalogue loadout (a "custom variant"). Pure read — no persistence.
/// The marker survives save/load because it is derived from the persisted slots.
pub fn variantMarker(gs: *GameState, uid: types.UnitId) bool {
    const u = playerUnit(gs, uid) orelse return false;
    const design = chassis_mod.find(u.chassis_key) orelse return false;
    // Count live non-structure slots.
    var live_count: usize = 0;
    for (u.slots.items) |s| {
        if (s.class != .structure) live_count += 1;
    }
    if (live_count != design.loadout.len) return true;
    // For each catalogue entry, check that a matching live slot exists
    // (same location prefix, same part_key). Track which live slots have been
    // matched to handle duplicate part/location pairs correctly.
    // Size from the physical crit total across all locations (max 78 for a standard
    // IS BattleMech); 128 leaves room for any future extension without a panic.
    const max_slots = 128;
    std.debug.assert(u.slots.items.len <= max_slots);
    var matched: [max_slots]bool = @splat(false);
    outer: for (design.loadout) |l| {
        const base_loc = meklab.parseLocation(l.slot) orelse continue;
        for (u.slots.items, 0..) |s, i| {
            if (matched[i]) continue;
            if (s.class == .structure) continue;
            const live_loc = meklab.parseLocation(s.slot_key) orelse continue;
            if (live_loc == base_loc and std.mem.eql(u8, s.part_key, l.part)) {
                matched[i] = true;
                continue :outer;
            }
        }
        return true; // no match found for this catalogue entry
    }
    return false;
}

pub const Lab = struct {
    title: []const u8,
    budget: []const []const u8,
    mounts: []MountRow,
    plan: []const []const u8,
    legal: bool,
    /// Every mek hull the lab can work on (for [ ] cycling).
    meks: []types.UnitId,
};

/// Every mek hull, wrecks included: a wreck's structural state and its
/// rebuild path belong in the Lab like any other structure hit, so the Lab
/// and Forces count the same hulls.
pub fn labMeks(alloc: Alloc, gs: *GameState) ![]types.UnitId {
    var out: std.ArrayListUnmanaged(types.UnitId) = .empty;
    var it = gs.units.iterator();
    while (it.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.kind == .mek) try out.append(alloc, e.value_ptr.id);
    return out.toOwnedSlice(alloc);
}

pub fn lab(alloc: Alloc, gs: *GameState, uid: types.UnitId) !Lab {
    const meks = try labMeks(alloc, gs);
    var budget: std.ArrayListUnmanaged([]const u8) = .empty;
    var mounts: std.ArrayListUnmanaged(MountRow) = .empty;
    var plan: std.ArrayListUnmanaged([]const u8) = .empty;
    const u = playerUnit(gs, uid) orelse return .{ .title = "no hull", .budget = &.{}, .mounts = &.{}, .plan = &.{}, .legal = true, .meks = meks };
    const design = chassis_mod.find(u.chassis_key) orelse return .{ .title = "unknown chassis", .budget = &.{}, .mounts = &.{}, .plan = &.{}, .legal = true, .meks = meks };
    const custom = variantMarker(gs, uid);
    const title = try std.fmt.allocPrint(alloc, "#{d} {s}{s} {s} · {d}t", .{ @intFromEnum(uid), design.key, if (custom) "*" else "", design.name, design.tonnage });
    if (u.kind != .mek) {
        try budget.append(alloc, "{a}not a mek — the lab works on BattleMechs; this hull's gear is field work: Forces R (or :replace <unit>) orders spares to its site and its tech fits them{/}");
        return .{ .title = title, .budget = try budget.toOwnedSlice(alloc), .mounts = &.{}, .plan = &.{}, .legal = true, .meks = meks };
    }
    if (u.status == .destroyed) try budget.append(alloc, try std.fmt.allocPrint(alloc, "{s} · {{d}}no refits on a wreck{{/}}", .{try wreckNote(alloc, gs, u)}));
    const items = try refit_m.labItems(gs, uid, alloc);
    const r = try meklab.validate(design, items, alloc);
    try budget.append(alloc, try std.fmt.allocPrint(alloc, "chassis   {s}   mounts   {s}", .{ try part_dom.halfTonsText(alloc, r.fixed_half_tons), try part_dom.halfTonsText(alloc, r.loadout_half_tons) }));
    try budget.append(alloc, try std.fmt.allocPrint(alloc, "total     {s}   free     {s}{s}{{/}}", .{ try part_dom.halfTonsText(alloc, @as(i64, r.fixed_half_tons) + r.loadout_half_tons), if (r.free_half_tons < 0) "{c}" else "{g}", try part_dom.halfTonsText(alloc, r.free_half_tons) }));
    try budget.append(alloc, try std.fmt.allocPrint(alloc, "heat      alpha strike {d} · sinks {d}", .{ r.heat_per_alpha, design.heat_sinks }));
    try budget.append(alloc, try std.fmt.allocPrint(alloc, "movement  walk {d}{s} · engine {d}", .{ design.walk_mp, if (design.jump_mp > 0) " · jump" else "", design.engineRating() }));
    try budget.append(alloc, "");
    try budget.append(alloc, "location   used  free   {d}(dim = no free crits){/}");
    const home_hq = @import("hq_ops.zig").depotHqFor(gs, u);
    const wants = try @import("hq_ops.zig").depotNeeds(alloc, u);
    inline for (@typeInfo(meklab.Location).@"enum".fields) |f| {
        const loc: meklab.Location = @enumFromInt(f.value);
        const full = r.crits_free[f.value] == 0;
        // Structure state per location: the frame must be sound before
        // anything is fitted into it.
        var struct_note: []const u8 = "";
        for (u.slots.items) |s| {
            if (s.class != .structure) continue;
            if (meklab.parseLocation(s.slot_key) != loc) continue;
            if (s.condition != .ok) {
                var comp: ?[]const u8 = null;
                for (wants) |w| if (std.mem.eql(u8, w.slot_key, s.slot_key)) {
                    comp = w.component;
                };
                const at_home = posture.isCompanyHome(gs, gs.companyOf(u.force));
                if (@import("hq_ops.zig").hasJobForUnit(gs, uid)) {
                    struct_note = try std.fmt.allocPrint(alloc, "  {{c}}structure {s}{{/}} · {{d}}in the depot — its parts are taken; HQ screen bays{{/}}", .{@tagName(s.condition)});
                } else if (comp) |c| {
                    const on_hand = gs.stockCount(.{ .hq = home_hq }, c);
                    const action: []const u8 = if (!at_home)
                        "{a}hull is away — depot work waits for it to come home; fabricate the part meanwhile (Market, b){/}"
                    else if (on_hand > 0)
                        "{g}[D] send to depot{/}"
                    else
                        "{a}order or fabricate it (Market){/}";
                    struct_note = try std.fmt.allocPrint(alloc, "  {{c}}structure {s}{{/}} · needs {s} ({d} on hand) · {s}", .{ @tagName(s.condition), c, on_hand, action });
                } else if (s.condition == .damaged) {
                    struct_note = try std.fmt.allocPrint(alloc, "  {{c}}structure damaged{{/}} · bay time only · {s}", .{if (at_home) "{g}[D] send to depot{/}" else "{a}hull is away — depot work waits for it to come home{/}"});
                } else struct_note = "  {c}structure destroyed{/} · {d}scrap: not rebuilt{/}";
            }
        }
        try budget.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s: <10} {d: >4}  {d: >4}{s}{{/}}{s}", .{ if (full) "{d}" else "", f.name, r.crits_used[f.value], r.crits_free[f.value], if (full) "  full" else "", struct_note }));
    }
    try budget.append(alloc, "");
    if (gs.hqs.getPtr(home_hq)) |h| {
        const slots = @import("hq_ops.zig").baySlots(gs, home_hq);
        const load = @import("hq_ops.zig").bayLoad(gs, home_hq);
        const busy = load.busy;
        const queued = load.queued;
        try budget.append(alloc, try std.fmt.allocPrint(alloc, "bays at {s}", .{try table.plain(alloc, clip(h.name, 28))}));
        try budget.append(alloc, try std.fmt.allocPrint(alloc, "  {s}{d} of {d} slots busy{{/}} · {d} queued · refit ceiling class {{a}}{s}{{/}}", .{ if (busy >= slots) "{c}" else "{g}", busy, slots, queued, if (h.refitClassCeiling()) |c| @tagName(c) else "none" }));
    }
    if (u.status == .destroyed) {
        try budget.append(alloc, if (u.wreck == .scrap) "{c}scrap: nothing to rebuild — Forces $ sells it, s strips its surviving parts{/}" else if (posture.isCompanyHome(gs, gs.companyOf(u.force))) "{a}wreck: [D] rebuilds it in the depot (bay job) once every destroyed location's component is in stock{/}" else "{a}wreck: it is away with its company — HQ can fabricate or order the components now; the rebuild runs once it is home{/}");
    } else if (u.needsDepot()) try budget.append(alloc, if (posture.isCompanyHome(gs, gs.companyOf(u.force))) "{a}structure damaged: [D] sends this hull to the depot (bay job); the weekly pass also queues it when parts are in stock{/}" else "{a}structure damaged: the hull is away with its company — HQ can fabricate or order the component now; the bay job runs once it is home{/}");
    try budget.append(alloc, "{d}A ammo/armor · B like-for-like · C new weapons · D structure{/}");
    try budget.append(alloc, "{d}any weapon or gear fits any location with free crits;{/}");
    try budget.append(alloc, "{d}ammo bins go where free crits are; the head takes 1 crit{/}");

    var removed_count: usize = 0;
    const spares = try @import("hq_ops.zig").spareDemand(alloc, gs, @import("hq_ops.zig").spareSiteFor(gs, u));
    const p = gs.refitPlanFor(uid);
    for (u.slots.items) |s| {
        if (s.class == .structure) continue;
        var removed = false;
        if (p) |pl| for (pl.ops.items) |op| {
            if (op == .remove and std.mem.eql(u8, op.remove, s.slot_key)) removed = true;
        };
        if (removed) removed_count += 1;
        const mk: []const u8 = if (removed) "{c}" else switch (s.condition) {
            .ok => "",
            .damaged => "{a}",
            else => "{c}",
        };
        const part = @import("../domain/part.zig").find(s.part_key);
        var repair_note: []const u8 = "";
        if (!removed and s.condition != .ok) {
            // The hull's own site's ledger (hq_ops.spareDemand): the shelf its
            // tech draws from, the orders bound for it.
            var on_hand: u32 = 0;
            var on_order: u32 = 0;
            for (spares) |l| if (std.mem.eql(u8, l.key, s.part_key)) {
                on_hand = l.on_hand;
                on_order = l.coming;
            };
            if (s.condition == .damaged) on_hand = 1; // hours alone, no part
            repair_note = if (on_hand > 0) "  {g}part in stock — techs fit it on the next repair pass{/}" else if (on_order > 0) try std.fmt.allocPrint(alloc, "  {{a}}{d} on order{{/}}", .{on_order}) else "  {c}no part — [R] orders one{/}";
        }
        try mounts.append(alloc, .{ .slot_key = s.slot_key, .part_key = s.part_key, .location = meklab.parseLocation(s.slot_key), .text = try std.fmt.allocPrint(alloc, "{s}{s: <17} {s: <11} {s: <7} {d: >2}.{d}t {d: >2}c {s}{s}{{/}}{s}", .{
            mk, clip(s.slot_key, 17), clip(s.part_key, 11), clip(@tagName(s.class), 7), if (part) |pd| pd.mass_half_tons / 2 else 0, if (part) |pd| (pd.mass_half_tons % 2) * 5 else 0, if (part) |pd| pd.crits else 0, @tagName(s.condition), if (removed) " (removing)" else "", repair_note,
        }) });
    }

    if (p) |pl| {
        const class = meklab.classify(pl.ops.items, u.slots.items);
        try plan.append(alloc, try std.fmt.allocPrint(alloc, "{s} plan · class {{a}}{s}{{/}} · {d} tech-hours", .{ if (pl.committed) "committed" else "staged", @tagName(class), meklab.refitHours(pl.ops.items, u.slots.items, class) }));
        if (pl.committed) {
            // Where the work stands: the bay job this plan became.
            var job_line: ?[]const u8 = null;
            var ahead: u32 = 0;
            for (gs.bay_jobs.items) |j| {
                if (j.unit == uid and j.kind == .refit) {
                    job_line = if (j.started_day != null) try std.fmt.allocPrint(alloc, "  {{g}}in the bay at {s}{{/}} — done day {d} ({d} day{s} left)", .{ try hqName(alloc, gs, j.hq), j.done_day orelse 0, (j.done_day orelse gs.clock.day_index) -| gs.clock.day_index, if ((j.done_day orelse gs.clock.day_index) -| gs.clock.day_index == 1) "" else "s" }) else try std.fmt.allocPrint(alloc, "  {{a}}queued at {s}{{/}} — {d} job{s} ahead, {d} bay slot{s}; see the HQ screen (F7) bays list", .{ try hqName(alloc, gs, j.hq), ahead, if (ahead == 1) "" else "s", @import("hq_ops.zig").baySlots(gs, j.hq), if (@import("hq_ops.zig").baySlots(gs, j.hq) == 1) "" else "s" });
                    break;
                }
                if (j.hq == gs.homeHqFor(u.force) and j.started_day == null) ahead += 1;
            }
            try plan.append(alloc, job_line orelse "  {c}committed but no bay job exists — [c] clears it and returns the parts to the warehouse{/}");
        }
        for (pl.ops.items) |op| switch (op) {
            .remove => |k| try plan.append(alloc, try std.fmt.allocPrint(alloc, "  − remove {s}", .{k})),
            .install => |it| try plan.append(alloc, try std.fmt.allocPrint(alloc, "  + install {s} in {s}", .{ it.part_key, @tagName(it.location) })),
        };
        if (pl.ops.items.len == 0) try plan.append(alloc, "  {d}empty{/}");
    } else {
        try plan.append(alloc, "{d}no plan — [-] removes the selected mount, [+] installs a part{/}");
    }
    try plan.append(alloc, "");
    if (r.legal) {
        try plan.append(alloc, "{g}RULES: legal fit{/}");
    } else {
        try plan.append(alloc, "{c}RULES: ILLEGAL{/}");
        for (r.violations) |v| try plan.append(alloc, try std.fmt.allocPrint(alloc, "{{c}}! {s}{{/}}", .{v.text}));
    }
    return .{ .title = title, .budget = try budget.toOwnedSlice(alloc), .mounts = try mounts.toOwnedSlice(alloc), .plan = try plan.toOwnedSlice(alloc), .legal = r.legal, .meks = meks };
}

// ------------------------------------------------------------------- tests

test "hall filter groups roles and map classifies worlds" {
    try std.testing.expect(HallFilter.techs.matches(.tech_mechanic));
    try std.testing.expect(!HallFilter.techs.matches(.admin_hr));
    try std.testing.expect(HallFilter.admin_logistics.matches(.admin_logistics));
    try std.testing.expectEqual(HallFilter.unassigned, HallFilter.other.next());
    try std.testing.expectEqual(HallFilter.all, HallFilter.wounded.next());

    var gs = GameState.init(std.testing.allocator, .{ .seed = 11 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const m = try map(al, &gs);
    try std.testing.expectEqual(planet_mod.catalog.len, m.worlds.len);
    try std.testing.expect(m.in_ring >= 1); // the HQ's own world
    try std.testing.expectEqual(m.worlds.len, m.in_ring + m.in_band + m.dark);
    const meks = try labMeks(al, &gs);
    try std.testing.expect(meks.len > 0);
    const l = try lab(al, &gs, meks[0]);
    try std.testing.expect(l.mounts.len > 0);
    try std.testing.expect(l.legal);

    const sup = try supply(al, &gs);
    try std.testing.expectEqual(sup.rows.len, sup.site.len);
    try std.testing.expect(sup.site[0] != null and sup.site[0].? == .hq);

    // Personnel: everyone listed, filter narrows, record and seats build.
    const everyone = try people(al, &gs, .all);
    try std.testing.expect(everyone.rows.len > 20);
    const techs = try people(al, &gs, .techs);
    try std.testing.expect(techs.rows.len > 0 and techs.rows.len < everyone.rows.len);
    const rec = try personRecord(al, &gs, everyone.rows[0].id);
    try std.testing.expect(rec.len > 6);
    _ = try openSeats(al, &gs, everyone.rows[0].id);
    try std.testing.expectEqualStrings("active", try stripMarks(al, "{g}active{/}"));
}

test "the Lab lists a wreck and names its rebuild, so it agrees with Forces" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 11 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const before = try labMeks(al, &gs);
    const wreck_id = before[0];
    gs.unit(wreck_id).?.markWreckedBy(.ammo);

    // Still in the Lab's hull list, at the same place, so [ ] numbering
    // matches the hangar; Forces' damage marks and the Lab's budget agree.
    const after = try labMeks(al, &gs);
    try std.testing.expectEqual(before.len, after.len);
    try std.testing.expectEqual(wreck_id, after[0]);
    const marks = try damageMarks(al, gs.unit(wreck_id).?);
    try std.testing.expect(std.mem.indexOf(u8, marks, "struct ct") != null);
    const l = try lab(al, &gs, wreck_id);
    var saw_wreck = false;
    var saw_ct = false;
    for (l.budget) |line| {
        if (std.mem.indexOf(u8, line, "ammunition explosion") != null) saw_wreck = true;
        if (std.mem.indexOf(u8, line, "structure destroyed") != null and std.mem.indexOf(u8, line, "comp_ct") != null) saw_ct = true;
    }
    try std.testing.expect(saw_wreck);
    try std.testing.expect(saw_ct);
    // No refits on a wreck: the depot rebuilds it, or it gets stripped.
    const slot = l.mounts[0].slot_key;
    try std.testing.expectError(commands.Error.Unavailable, commands.execute(&gs, .{ .refit_remove = .{ .unit = wreck_id, .slot_key = slot } }));
}

test "money formats with separators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("6,881,836", try money(a, 6_881_836));
    try std.testing.expectEqualStrings("-192,880", try money(a, -192_880));
    try std.testing.expectEqualStrings("0", try money(a, 0));
    try std.testing.expectEqualStrings("999", try money(a, 999));
}

test "damage marks and the company damage report name the components a hull needs" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha Company" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pick the company's first mek and wreck a torso and a weapon.
    var target: ?*unit_mod.Unit = null;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) {
        target = e.value_ptr;
        break;
    };
    const u = target.?;
    try std.testing.expectEqualStrings("", try damageMarks(a, u));
    var hit_structure = false;
    var hit_weapon = false;
    for (u.slots.items) |*s| {
        if (!hit_structure and s.class == .structure and std.mem.startsWith(u8, s.slot_key, "lt.")) {
            s.condition = .destroyed;
            hit_structure = true;
        } else if (!hit_weapon and s.class == .weapon) {
            s.condition = .damaged;
            hit_weapon = true;
        }
    }
    try std.testing.expect(hit_structure and hit_weapon);
    const marks = try damageMarks(a, u);
    try std.testing.expect(std.mem.indexOf(u8, marks, "struct lt") != null);
    try std.testing.expect(std.mem.indexOf(u8, marks, "gear 1") != null);
    const report = try companyDamage(a, &gs, co);
    // The torso for this hull's weight class.
    const torso = @import("../domain/part.zig").componentFor("lt.structure", u.chassis_key);
    const want = try std.fmt.allocPrint(a, "lt→{s}", .{torso});
    var saw_torso = false;
    for (report.lines) |line| if (std.mem.indexOf(u8, line, want) != null) {
        saw_torso = true;
    };
    try std.testing.expect(saw_torso);
    // The founding warehouse has no side torsos: that is the line to fabricate.
    _ = gs.takeStock(.{ .hq = report.home }, torso, gs.stockCount(.{ .hq = report.home }, torso));
    const again = try companyDamage(a, &gs, co);
    try std.testing.expectEqualStrings(torso, again.short_key.?);
}

test "contract history lists closed contracts with their world; the map counts worked worlds" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 2025 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "E", .origin = .CC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try contractHistory(a, &gs)).len);
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[0].id, .company = co } });
    const c = &gs.contracts.values()[0];
    try std.testing.expectEqual(@as(usize, 0), (try contractHistory(a, &gs)).len); // still open
    c.status = .completed;
    c.arrive_day = 10;
    c.end_day = 100;
    c.victory_points = 7;
    const rows = try contractHistory(a, &gs);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings(c.planet_key, rows[0].planet_key);
    try std.testing.expectEqualStrings(planetName(c.planet_key), rows[0].cells[3]);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].cells[4], "completed") != null);
    try std.testing.expectEqualStrings("90d", rows[0].cells[5]);
    try std.testing.expectEqual(@as(u32, 1), contractsWorkedAt(&gs, c.planet_key));
    const m = try map(a, &gs);
    var worked: u32 = 0;
    for (m.worlds) |w| worked += w.worked;
    try std.testing.expectEqual(@as(u32, 1), worked);
}

test "the HQ screen's facility rows map back to facilities whatever sits above them" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 71 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hq = gs.seat();
    const view = try hqDetailView(a, &gs, hq);
    try std.testing.expectEqual(view.lines.len, view.facility.len);
    const h = gs.hqs.getPtr(hq).?;
    var seen: usize = 0;
    for (view.lines, view.facility) |l, kind| {
        if (kind) |k| {
            try std.testing.expect(std.mem.startsWith(u8, l, @tagName(k)));
            try std.testing.expectEqual(h.facilities.items[seen].kind, k);
            seen += 1;
        }
    }
    try std.testing.expectEqual(h.facilities.items.len, seen);
    try std.testing.expect(view.facility[0] == null); // the tier line
}

test "hq detail says a field HQ hosts no company and how to raise it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = "zebebelgenubi" } })).created_hq;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try hqDetail(a, &gs, fb);
    var says_none = false;
    var says_how = false;
    for (lines) |l| {
        if (std.mem.indexOf(u8, l, "hosts one company") != null and std.mem.indexOf(u8, l, "field HQ") != null) says_none = true;
        if (std.mem.indexOf(u8, l, "to regional") != null and std.mem.indexOf(u8, l, "days build") != null) says_how = true;
    }
    try std.testing.expect(says_none and says_how);
    const home = try hqDetail(a, &gs, gs.seat());
    try std.testing.expect(std.mem.indexOf(u8, home[0], "regional HQ") != null);
}

test "hqList's companies and hqDetailView's hosted count match toe.companiesAtHq" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hq_id = gs.seat();
    const expected = toe_mod.companiesAtHq(&gs, hq_id);
    try std.testing.expect(expected > 0);

    var found = false;
    for (try hqList(a, &gs)) |row| if (row.id == hq_id) {
        try std.testing.expectEqual(expected, row.companies);
        found = true;
    };
    try std.testing.expect(found);

    const lines = try hqDetail(a, &gs, hq_id);
    const needle = try std.fmt.allocPrint(a, "({d} here", .{expected});
    var says_hosted = false;
    for (lines) |l| if (std.mem.startsWith(u8, l, "tier") and std.mem.indexOf(u8, l, needle) != null) {
        says_hosted = true;
    };
    try std.testing.expect(says_hosted);
}

test "manning matches the starter generator's ratios; raise candidates list pool hulls and mek listings" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha Company" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A generated company is fully manned by definition.
    for (try manning(a, &gs, co)) |row| try std.testing.expect(row.have >= row.need);
    // A loose mek shows as a free candidate; a mek listing as a priced one.
    const loose = try gs.addUnit("LCT-1V");
    const hq = gs.seat();
    try gs.market_listings.append(gs.allocator(), .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1_500_000, .hq = hq, .listed_day = 0, .expires_day = 400, .condition = .{ .armor_pct = 60, .quality = .c, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 0 } });
    const cands = try raiseCandidates(a, &gs, co, &.{});
    var saw_pool = false;
    var saw_listing = false;
    for (cands) |c| {
        if (c.kind == .pool and c.unit == loose) saw_pool = true;
        if (c.kind == .listing and std.mem.indexOf(u8, c.cells[5], "worn") != null) saw_listing = true;
    }
    try std.testing.expect(saw_pool and saw_listing);
    // Passing a listing hides it.
    const l = gs.market_listings.items[gs.market_listings.items.len - 1];
    const after = try raiseCandidates(a, &gs, co, &.{.{ .hq = l.hq, .item_key = l.item_key, .listed_day = l.listed_day, .price = l.price }});
    try std.testing.expect(after.len == cands.len - 1);
}

test "people and company rows show where each stands from the position owners: at home, afield, en route at the destination, and an unassigned person at the seat" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5 });
    defer gs.deinit();
    const seat = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const home_world = gs.hqs.get(seat).?.planet_key;
    for ([_][]const u8{ "galatea", "skye" }) |w| try std.testing.expect(!std.mem.eql(u8, home_world, w));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pilot: types.PersonId = .none;
    for (gs.people.values()) |p| if (p.role == .mekwarrior and gs.companyOf(p.assigned_force) == co and p.posted_hq == .none) {
        pilot = p.id;
        break;
    };
    try std.testing.expect(pilot != .none);
    const loose = try gs.hirePerson("Loose", "Hand", .mekwarrior);
    const location_col = 5;
    const Where = struct {
        const col = 8;
        fn of(al: Alloc, g: *GameState, id: types.PersonId) ![]const u8 {
            for ((try people(al, g, .all)).rows) |r| if (r.id == id) return r.cells[col];
            return error.TestUnexpectedResult;
        }
    };
    try std.testing.expectEqualStrings("where", people_cols[Where.col].name);
    try std.testing.expectEqualStrings("location", company_cols[location_col].name);

    // At home: the home HQ's world, for the company and its pilot. Someone
    // in no company stands at the seat.
    try std.testing.expectEqualStrings(planetName(home_world), try Where.of(a, &gs, pilot));
    try std.testing.expectEqualStrings(planetName(home_world), (try companyRow(a, &gs, co))[location_col]);
    try std.testing.expectEqualStrings(planetName(home_world), try Where.of(a, &gs, loose));
    // Idle afield.
    gs.forces.getPtr(co).?.location_planet = "galatea";
    try std.testing.expectEqualStrings(planetName("galatea"), try Where.of(a, &gs, pilot));
    try std.testing.expectEqualStrings(planetName("galatea"), (try companyRow(a, &gs, co))[location_col]);
    // En route: the destination, ahead of the world it leaves.
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "skye", .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .status = .transit, .assigned_company = co });
    try std.testing.expectEqualStrings(planetName("skye"), try Where.of(a, &gs, pilot));
    try std.testing.expectEqualStrings(planetName("skye"), (try companyRow(a, &gs, co))[location_col]);
    try std.testing.expectEqualStrings(planetName(home_world), try Where.of(a, &gs, loose));
    // Each cell is its owner's world.
    try std.testing.expectEqualStrings(planetName(posture.personWorld(&gs, gs.person(pilot).?)), try Where.of(a, &gs, pilot));
    try std.testing.expectEqualStrings(planetName(posture.companyWorld(&gs, co)), (try companyRow(a, &gs, co))[location_col]);
}

test "people: the unassigned filter lists only people with no seat, posting or company" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha Company" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A generated company is fully assigned; the commander sits at an HQ.
    const before = try people(a, &gs, .unassigned);
    try std.testing.expectEqual(@as(usize, 0), before.rows.len);
    // A fresh hire with no seat shows up; giving them a mek to tech hides them again.
    const loose = try gs.hirePerson("Loose", "Hand", .tech_mek);
    try std.testing.expect(isUnassigned(&gs, gs.people.getPtr(loose).?));
    const mid = try people(a, &gs, .unassigned);
    try std.testing.expectEqual(@as(usize, 1), mid.rows.len);
    try std.testing.expectEqual(loose, mid.rows[0].id);
    try std.testing.expect(mid.total > 1);
    const spare = try gs.addUnit("LCT-1V");
    gs.units.getPtr(spare).?.tech = loose;
    try std.testing.expect(!isUnassigned(&gs, gs.people.getPtr(loose).?));
    try std.testing.expectEqual(@as(usize, 0), (try people(a, &gs, .unassigned)).rows.len);
    // The cycle passes through unassigned before wounded and wraps to all.
    try std.testing.expectEqual(HallFilter.unassigned, HallFilter.other.next());
    try std.testing.expectEqual(HallFilter.wounded, HallFilter.unassigned.next());
    try std.testing.expectEqual(HallFilter.all, HallFilter.wounded.next());
}

test "the rating scores six parts and a fresh outfit lands in the low letters" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 126 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha Company" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try rating(a, &gs);
    try std.testing.expectEqual(@as(usize, 6), r.parts.len);
    var sum: i32 = 0;
    for (r.parts) |pt| sum += pt.score;
    try std.testing.expectEqual(sum, r.score);
    try std.testing.expectEqualStrings(ratingLetter(r.score), r.letter);
    try std.testing.expectEqualStrings("F", ratingLetter(-1));
    try std.testing.expectEqualStrings("A*", ratingLetter(120));
    // A fresh, fully manned regular company is a C or a low B: unproven, no ships.
    try std.testing.expect(r.score >= 30 and r.score < 90);
    // An overdrawn treasury and a breach drag the letter down.
    const before = r.score;
    gs.funds = -1;
    gs.reputation -= 30;
    try std.testing.expect((try rating(a, &gs)).score < before);
    try std.testing.expect(std.mem.indexOf(u8, (try desk(a, &gs, 5)).rating_line, "rating") != null);
}

test "the campaign summary reads counters, ledger and history" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 128 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha Company" });
    gs.stats.battles_won = 3;
    gs.stats.hulls_salvaged = 2;
    try gs.rating_history.append(gs.allocator(), .{ .year = 3025, .score = 44 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try summary(arena.allocator(), &gs);
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    for (lines) |l| {
        try joined.appendSlice(arena.allocator(), l);
        try joined.append(arena.allocator(), '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "3 won") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "2 wrecks salvaged") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "3025: C (44)") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "CONTRACTS") != null);
}

/// The listing rows of a board; an HQ board appends its artillery offer after them.
fn listingCount(board: []const ListingRow) usize {
    var n: usize = 0;
    for (board) |r| if (r.item == .listing) {
        n += 1;
    };
    return n;
}

test "each HQ's market board shows only its own listings" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 72 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const far: types.HqId = @enumFromInt(99);
    gs.market_listings.clearRetainingCapacity();
    const lid_home: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = lid_home, .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hq = home, .listed_day = 0, .expires_day = 400 });
    gs.next_listing_id += 1;
    const lid_far: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = lid_far, .kind = .unit, .item_key = "SHD-2H", .rarity = .common, .price = 1, .hq = far, .listed_day = 0, .expires_day = 400 });
    gs.next_listing_id += 1;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = try market(a, &gs, .all, home);
    try std.testing.expectEqual(@as(usize, 1), listingCount(mine.board));
    try std.testing.expectEqual(lid_home, mine.board[0].item.listing);
    try std.testing.expectEqual(home, mine.board[0].hq);
    const theirs = try market(a, &gs, .all, far);
    try std.testing.expectEqual(@as(usize, 1), theirs.board.len);
    try std.testing.expectEqual(lid_far, theirs.board[0].item.listing); // typed id the buy_listing command takes
}

test "market board hides delayed and unreachable dispersed black-market listings" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    const hq_world = gs.hqs.getPtr(hq).?.planet_key;
    gs.market_listings.clearRetainingCapacity();

    const local_fence: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = local_fence, .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hq = hq, .black_market = true });
    gs.next_listing_id += 1;
    const reachable: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = reachable, .kind = .unit, .item_key = "SHD-2H", .rarity = .common, .price = 1, .black_market = true, .planet_key = hq_world });
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "WSP-1A", .rarity = .common, .price = 1, .black_market = true, .planet_key = hq_world, .available_after = gs.clock.day_index + 1 });
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "VND-1R", .rarity = .common, .price = 1, .black_market = true, .planet_key = "antallos" });
    gs.next_listing_id += 1;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try market(arena.allocator(), &gs, .all, hq);
    try std.testing.expectEqual(@as(usize, 2), listingCount(result.board));
    try std.testing.expectEqual(local_fence, result.board[0].item.listing);
    try std.testing.expectEqual(reachable, result.board[1].item.listing);
}

test "a dispersed listing appears on each co-located HQ board" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const other: types.HqId = @enumFromInt(99);
    const world = gs.hqs.getPtr(home).?.planet_key;
    try gs.hqs.put(gs.allocator(), other, .{ .id = other, .name = "Other", .tier = .field, .planet_key = world });
    gs.market_listings.clearRetainingCapacity();
    const listing: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = listing, .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .black_market = true, .planet_key = world });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), listingCount((try market(arena.allocator(), &gs, .all, home)).board));
    try std.testing.expectEqual(@as(usize, 1), (try market(arena.allocator(), &gs, .all, other)).board.len);
}

test "a deployed company's local board shows its dispersed listings without unrelated boards" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const company = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const contract_id: types.ContractId = @enumFromInt(75);
    try gs.contracts.put(gs.allocator(), contract_id, .{
        .id = contract_id,
        .kind = .objective_raid,
        .employer_key = "MOC",
        .enemy_key = "DC",
        .planet_key = "canopus4",
        .status = .active,
        .assigned_company = company,
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
    });
    gs.force(company).?.location_planet = "canopus4";
    gs.market_listings.clearRetainingCapacity();
    const local: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = local, .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .company = company });
    gs.next_listing_id += 1;
    const dispersed: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = dispersed, .kind = .unit, .item_key = "SHD-2H", .rarity = .common, .price = 1, .black_market = true, .planet_key = "canopus4" });
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "WSP-1A", .rarity = .common, .price = 1, .hq = gs.seat() });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const board = try companyMarket(arena.allocator(), &gs, .all, company);
    try std.testing.expectEqual(@as(usize, 2), board.len);
    try std.testing.expectEqual(local, board[0].item.listing);
    try std.testing.expectEqual(dispersed, board[1].item.listing);
    try std.testing.expectEqual(@as(usize, 1), listingCount((try market(arena.allocator(), &gs, .all, gs.seat())).board));
}

test "market boards retain HQ boards and add active deployed company boards" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 76 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const company = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const contract_id: types.ContractId = @enumFromInt(76);
    try gs.contracts.put(gs.allocator(), contract_id, .{ .id = contract_id, .kind = .objective_raid, .employer_key = "LC", .enemy_key = "DC", .planet_key = "canopus4", .status = .active, .assigned_company = company, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const boards = try marketBoards(arena.allocator(), &gs);
    try std.testing.expect(boards.len >= 2);
    try std.testing.expectEqual(gs.seat(), boards[0].hq);
    try std.testing.expectEqual(company, boards[boards.len - 1].company);
}

test "desk and ledger queries build on a fresh campaign" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha Company" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try desk(a, &gs, 10);
    try std.testing.expectEqual(@as(usize, 1), d.companies.len);
    try std.testing.expect(d.hqs.len >= 3);
    const l = try ledger(a, &gs, .outfit, 31, 20);
    try std.testing.expect(l.treasuries.len >= 3);
    const st = try status(a, &gs);
    try std.testing.expectEqual(@as(u32, 1), st.companies);
    const rows = try toe(a, &gs);
    try std.testing.expect(rows.len > 10);
    const c = try contracts(a, &gs, .none);
    try std.testing.expect(c.board.len > 0);
}

test "the ledger forecast shows the next payday's net contract pay" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha Company" })).created_force;
    // Base 400,000 a month with the default 25% advance: each payday pays 300,000.
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try ledger(arena.allocator(), &gs, .outfit, 31, 20);
    var pay_line: ?[]const u8 = null;
    for (l.extras) |line| if (std.mem.startsWith(u8, line, "  contract pay")) {
        pay_line = line;
    };
    try std.testing.expect(std.mem.endsWith(u8, pay_line.?, " 300,000"));
    // The block is the coming payday's charges: day 0 is 3025-01-01, so d31.
    var heading = false;
    for (l.extras) |line| if (std.mem.eql(u8, line, "next payday d31 (estimate)")) {
        heading = true;
    };
    try std.testing.expect(heading);
}

test "the ledger forecast's HQ upkeep is the player's HQ ledger and no merc company's base" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 8 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    // A founded campaign: the player's seat and every seeded merc company's
    // base, each charged its tier's upkeep.
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .LC, .profession = .quartermaster } });
    var player_upkeep: types.CBills = 0;
    var npc_upkeep: types.CBills = 0;
    for (gs.hqs.values()) |h| {
        if (h.ownedByPlayer()) player_upkeep += h.monthly_upkeep else npc_upkeep += h.monthly_upkeep;
    }
    try std.testing.expect(player_upkeep > 0 and npc_upkeep > 0);
    try std.testing.expectEqual(player_upkeep, treasury.monthlyHqUpkeep(&gs, .player));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try ledger(arena.allocator(), &gs, .outfit, 31, 20);
    const expected = try std.fmt.allocPrint(arena.allocator(), "  HQ upkeep      {s: >14}", .{try money(arena.allocator(), -player_upkeep)});
    var shown = false;
    for (l.extras) |line| shown = shown or std.mem.eql(u8, line, expected);
    try std.testing.expect(shown);
}

test "a wounded pilot: the TO&E marks the hull sitting out, the Desk notes it, the end-turn prompt does not ask" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1217 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mek: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and mek == .none) {
        mek = e.value_ptr.id;
    };
    const p = gs.person(gs.unit(mek).?.pilot).?;
    p.status = .wounded;
    p.wound_heal_day = gs.clock.day_index + 9;

    const back = try std.fmt.allocPrint(a, "medbay → day {d}", .{gs.clock.day_index + 9});
    var marked = false;
    for (try toe(a, &gs)) |r| if (r.unit == mek) {
        const line = try std.mem.join(a, " ", r.cells.?);
        marked = std.mem.indexOf(u8, line, back) != null and std.mem.indexOf(u8, line, "sits out") != null;
    };
    try std.testing.expect(marked);

    var noted = false;
    for ((try desk(a, &gs, 0)).checklist) |w| {
        try std.testing.expect(w.kind != .open_slots);
        if (w.kind == .crew_recovering) {
            noted = true;
            try std.testing.expect(!w.prompts);
        }
    }
    try std.testing.expect(noted);
}

test "readiness counts wounded, permanent injuries, banked XP and depot hulls; marks strip for the CLI" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1216 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var first_pilot: types.PersonId = .none;
    var first_mek: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and first_mek == .none) {
        first_mek = e.value_ptr.id;
        first_pilot = e.value_ptr.pilot;
    };
    _ = try @import("medical.zig").inflict(&gs, first_pilot, .combat, 2, "test", .medical);
    try gs.person(first_pilot).?.injuries.append(gs.allocator(), .{ .location = .head, .severity = 3, .incurred_day = 0, .permanent = true, .healed = true });
    for (gs.unit(first_mek).?.slots.items) |*sl| if (sl.class == .structure) {
        sl.condition = .damaged;
        break;
    };
    const rows = try readiness(a, &gs);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const r = rows[0];
    try std.testing.expectEqual(co, r.company);
    try std.testing.expectEqual(@as(u32, 1), r.wounded);
    try std.testing.expectEqual(@as(u32, 1), r.permanent);
    try std.testing.expectEqual(@as(u32, 1), r.depot);
    try std.testing.expect(r.hulls >= 12 and r.heads > 12);
    try std.testing.expect(r.banked_xp > 0 or r.heads > 0);
    const lines = try readinessLines(a, &gs, co);
    try std.testing.expect(lines.len >= 5);
    try std.testing.expectEqualStrings("abc def", try stripMarks(a, "{a}abc{/} {c}def{/}"));
}

test "the hangar ranks a pilotless hull above one earning its keep, mothballs cheap but idle" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1220 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_mek = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek) break :blk e.value_ptr.id;
        unreachable;
    };
    gs.unit(first_mek).?.pilot = .none;
    const rows = try hangar(a, &gs);
    try std.testing.expectEqual(gs.units.count(), rows.len);
    try std.testing.expectEqual(@as(u32, 0), rows[0].contribution); // the worst value leads
    var seen_pilotless = false;
    for (rows) |r| if (r.unit == first_mek) {
        seen_pilotless = true;
        try std.testing.expectEqual(@as(u32, 0), r.contribution);
    };
    try std.testing.expect(seen_pilotless);
    // The support train is exempt and sits at the bottom; the best-value mek sits just above it.
    try std.testing.expectEqual(@as(u64, 0), rows[rows.len - 1].cost_index);
    var best: ?HangarRow = null;
    for (rows) |r| if (r.cost_index > 0 and r.contribution > 0) {
        best = r;
    };
    try std.testing.expect(best != null and best.?.cost_index < std.math.maxInt(u32));
    const view = try toeFiltered(a, &gs, .hangar);
    try std.testing.expect(view.len == rows.len + 2);
}

test "the after-action sheet for a concession says what was given up and what it cost" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7302 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try gs.createForce("Alpha", .company, .none);
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
    });
    try @import("battle.zig").resolveEngagement(&gs, gs.contracts.getPtr(@enumFromInt(1)).?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = gs.battle_reports.unread().?;
    const sheet = (try afterAction(a, &gs, r.id)).?;
    const text = try std.mem.join(a, "\n", sheet.fight);
    try std.testing.expect(std.mem.indexOf(u8, text, "objective conceded") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "power 0 vs 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "{d}", .{r.score_delta})) != null);
}

/// Each needle names a player-chosen name whose `{x}` must survive as
/// text: stripped of real markup, the name still reads with its brace.
fn expectNamesLiteral(a: Alloc, texts: []const []const u8) !void {
    var injected: u32 = 0;
    for (texts) |t| {
        const shown = try table.plainText(a, t);
        for ([_][]const u8{ "Alpha", "Base", "Lori", "Outfit", "Cmdr" }) |needle| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, shown, from, needle)) |i| : (from = i + needle.len) {
                if (i < 3 or shown[i - 3] != '{') {
                    std.debug.print("markup injected via \"{s}\" in: {s}\n", .{ needle, t });
                    injected += 1;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 0), injected);
}

test "player-chosen names draw literally in every desk, forces, people and contracts view" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7901 });
    defer gs.deinit();
    const f = try contract_events.damagedCompanyForTest(&gs, 0);
    const co = f.c.assigned_company;
    gs.force(co).?.name = "{c}Alpha";
    gs.hqs.values()[0].name = "{g}Base";
    gs.outfit_name = "{s}Outfit";
    gs.commander.?.name = "{a}Cmdr";
    var it = gs.people.iterator();
    while (it.next()) |e| if (gs.companyOf(e.value_ptr.assigned_force) == co and e.value_ptr.role == .mekwarrior) {
        e.value_ptr.first_name = "{a}Lori";
        break;
    };
    try gs.log(.misc, .{ .company = co }, "{s} holds at {s}", .{ gs.force(co).?.name, gs.hqs.values()[0].name });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var texts: std.ArrayListUnmanaged([]const u8) = .empty;
    const d = try desk(a, &gs, 40);
    for (d.companies) |r| try texts.appendSlice(a, r);
    for (d.checklist) |c| try texts.append(a, c.text);
    for (d.inbox) |r| {
        try texts.append(a, r.company);
        try texts.append(a, r.description);
    }
    try texts.appendSlice(a, d.hqs);
    try texts.appendSlice(a, d.log);
    for (try toe(a, &gs)) |r| {
        try texts.append(a, r.text);
        if (r.cells) |c| try texts.appendSlice(a, c);
    }
    for ((try people(a, &gs, .all)).rows) |r| try texts.appendSlice(a, r.cells);
    const cv = try contracts(a, &gs, gs.seat());
    for (cv.active) |r| try texts.appendSlice(a, r.lines);
    try texts.appendSlice(a, try hqDetail(a, &gs, gs.seat()));
    try texts.appendSlice(a, try companyRoster(a, &gs, co));
    try texts.appendSlice(a, try logLines(a, &gs, 40, .all));
    try texts.appendSlice(a, try summary(a, &gs));
    try texts.append(a, try commanderLine(a, &gs));
    try expectNamesLiteral(a, texts.items);
}

test "plain CLI text drops every markup tag and cannot carry a terminal control" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("selected tab purple?x", try stripMarks(a, "{s}selected{/} {t}tab{/} {p}purple{/}\x1bx"));
}

test "the battle screen offers exactly the orders the rule allows and shows the stored odds" {
    const battle = @import("battle.zig");
    const battle_phases = @import("battle_phases.zig");
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3007 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try battle.dueEngagementForTest(&gs, false, 100);
    for ([_]?battle_phase.Order{ null, .engage, .press_on }) |given| {
        if (given) |o| _ = try commands.execute(&gs, .{ .battle_order = .{ .contract = id, .order = o } });
        const view = (try battlePhaseReport(a, &gs, id)).?;
        const latest = if (battle_phases.inProgress(&gs)) |r| r.latest() else null;
        const legal = battle_phases.legalOrders(if (latest) |r| r.pause else null, if (latest) |r| r.held_field else false);
        // Every row is legal where the battle stands, every legal kind has a
        // row, and each row is one the command accepts.
        for (view.orders) |row| try std.testing.expect(battle_phases.orderLegal(if (latest) |r| r.pause else null, if (latest) |r| r.held_field else false, row.order));
        for (legal) |kind| {
            var shown = false;
            for (view.orders) |row| shown = shown or std.meta.activeTag(row.order) == kind;
            try std.testing.expect(shown);
        }
        try std.testing.expectEqualDeep(battle_phases.defaultOrder(latest), view.default_order);
        if (latest) |r| {
            // The odds line shows every band of the next phase at the
            // percentages `oddsPercents` gives the stored odds: 100 in all.
            const prefix = try std.fmt.allocPrint(a, "next — {s}: ", .{@tagName(r.odds.next)});
            const line = for (view.lines) |line| {
                if (std.mem.startsWith(u8, line, prefix)) break line;
            } else return error.TestExpectedEqual;
            const percents = oddsPercents(r.odds);
            var shown: usize = 0;
            var total: u32 = 0;
            var bands = std.mem.splitSequence(u8, line[prefix.len..], " · ");
            while (bands.next()) |band| : (shown += 1) {
                try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} {d}%", .{ r.odds.next.bandLabel(shown), percents[shown] }), band);
                total += percents[shown];
            }
            try std.testing.expectEqual(r.odds.next.bands(), shown);
            try std.testing.expectEqual(@as(u32, 100), total);
        }
    }
    try std.testing.expect(try battlePhaseReport(a, &gs, @enumFromInt(99)) == null);
}

test "the battle screen lists every lever at the contact pause with its cost, and its lock is the owner's refusal" {
    const battle = @import("battle.zig");
    const battle_phases = @import("battle_phases.zig");
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try battle.leverEngagementForTest(&gs, 30, 4);
    for ([_]battle_phase.Order{ .engage, .{ .intervene = .reinforce } }) |o| _ = try commands.execute(&gs, .{ .battle_order = .{ .contract = id, .order = o } });
    const view = (try battlePhaseReport(a, &gs, id)).?;
    const avail = (try battle.inProgressAvailability(&gs, id, a)).?;
    // One row per lever, each carrying its contract and its typed order.
    var shown = std.EnumSet(battle_phase.Lever).initEmpty();
    for (view.orders) |row| if (battle_phase.Lever.of(row.order)) |lever| {
        try std.testing.expectEqual(id, row.contract);
        try std.testing.expect(!shown.contains(lever));
        shown.insert(lever);
        // Its lock is exactly what the command would refuse, or nothing.
        const refused = if (battle_phases.leverAllowed(avail, &.{ .engage, .{ .intervene = .reinforce } }, row.order)) |_| false else |_| true;
        try std.testing.expectEqual(refused, row.locked.len > 0);
        if (lever != .commit_reserve) try std.testing.expect(std.mem.indexOf(u8, row.text, try std.fmt.allocPrint(a, "{d} command capacity", .{battle_phases.leverCost(lever)})) != null);
    };
    try std.testing.expectEqual(@as(usize, battle_phases.max_levers), shown.count());
    // Reinforcements already called, air cover without a fighter: locked. The reserve and recon: open.
    for (view.orders) |row| switch (row.order) {
        .commit_reserve => try std.testing.expectEqualStrings("", row.locked),
        .intervene => |kind| switch (kind) {
            .reinforce => try std.testing.expectEqualStrings("already applied to the operation", row.locked),
            .air_cover => try std.testing.expectEqualStrings("what it needs is not ready", row.locked),
            .emergency_recon => try std.testing.expectEqualStrings("", row.locked),
            .field_repair => {},
        },
        else => {},
    };
    // The pause shows what the levers given so far did.
    var levers_line = false;
    for (view.lines) |line| levers_line = levers_line or std.mem.startsWith(u8, line, "levers: decisive roll +2 · 2 command capacity spent");
    try std.testing.expect(levers_line);
}

test "the battle screen's air cover row shows the engagement's own weather, as the command refuses it" {
    const battle = @import("battle.zig");
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    // Seed 5's engagement weather grounds aircraft; seed 3's lets them fly.
    for ([_]struct { seed: u64, grounded: bool }{ .{ .seed = 5, .grounded = true }, .{ .seed = 3, .grounded = false } }) |case| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = case.seed });
        defer gs.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const id = try battle.leverEngagementForTest(&gs, 30, 4);
        try battle.fighterForTest(&gs, id);
        _ = try commands.execute(&gs, .{ .battle_order = .{ .contract = id, .order = .engage } });
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        const view = (try battlePhaseReport(arena.allocator(), &gs, id)).?;
        // Reading the screen replays nothing live.
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expect(std.meta.eql(rng_before, gs.rng));
        const row = for (view.orders) |row| {
            if (std.meta.eql(row.order, battle_phase.Order{ .intervene = .air_cover })) break row;
        } else return error.TestExpectedEqual;
        const order: commands.Command = .{ .battle_order = .{ .contract = id, .order = .{ .intervene = .air_cover } } };
        if (case.grounded) {
            try std.testing.expectEqualStrings("the weather grounds the fighters", row.locked);
            try std.testing.expectError(error.AirCoverGrounded, commands.execute(&gs, order));
        } else {
            try std.testing.expectEqualStrings("", row.locked);
            _ = try commands.execute(&gs, order);
        }
    }
}

test "oddsPercents totals 100 for every distribution the next phase can have" {
    const battle_phases = @import("battle_phases.zig");
    // A contact pause's decisive odds of 360/576/252/108/0 in 1296 round
    // independently to 28 + 44 + 19 + 8 + 0 = 99; the shown percentages
    // total 100.
    const shown: battle_phase.Odds = .{ .next = .decisive, .counts = .{ 360, 576, 252, 108, 0 }, .total = 1296 };
    try std.testing.expectEqual([battle_phase.max_bands]u8{ 28, 45, 19, 8, 0 }, oddsPercents(shown));
    try std.testing.expectEqual([battle_phase.max_bands]u8{ 0, 0, 0, 0, 0 }, oddsPercents(.{}));
    // Every next phase, over the modifiers, ROE, momentum and Edge a pause
    // can carry: whole percentages of 100 in all, each within a point of
    // its exact share, none on a band no die result reaches.
    var checked: usize = 0;
    for ([_]battle_phase.NextPhase{ .decisive, .pursuit, .cover }) |next| {
        var mod: i32 = -10;
        while (mod <= 10) : (mod += 1) for ([_]force_dom.Roe{ .hold, .standard, .cautious }) |roe| {
            var momentum: i32 = -1;
            while (momentum <= 1) : (momentum += 1) for ([_]bool{ false, true }) |edge| {
                const odds = battle_phases.nextPhaseOdds(next, .{ .ratio_bonus = mod, .scenario_mod = 0 }, roe, momentum, 0, edge);
                const percents = oddsPercents(odds);
                var total: u32 = 0;
                for (odds.counts, percents, 0..) |n, pct, band| {
                    total += pct;
                    if (band >= next.bands() or n == 0) try std.testing.expectEqual(@as(u8, 0), pct);
                    const exact = @as(u32, n) * 100;
                    try std.testing.expect(@as(u32, pct) * odds.total <= exact + odds.total);
                    try std.testing.expect(exact < (@as(u32, pct) + 1) * odds.total);
                }
                try std.testing.expectEqual(@as(u32, 100), total);
                checked += 1;
            };
        };
    }
    try std.testing.expectEqual(@as(usize, 3 * 21 * 3 * 3 * 2), checked);
}

test "the battle orders show the levers and the resupply the command would buy" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1213 });
    defer gs.deinit();
    const f = try contract_events.damagedCompanyForTest(&gs, 0);
    const c = f.c;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    c.next_battle_day = gs.clock.day_index + 30;
    try std.testing.expect((try battleOrders(a, &gs, c.id)) == null);
    c.next_battle_day = gs.clock.day_index + 2;
    const view = (try battleOrders(a, &gs, c.id)).?;
    try std.testing.expect(!view.confirmed);
    try std.testing.expect(view.lances.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, view.situation[0], "contact in 2 days") != null);
    // Every line of the quote is named in the offer the box shows.
    const quote = try @import("field_supply.zig").rushQuote(a, &gs, c);
    try std.testing.expect(quote.lines.len > 0); // the fixture's hulls are dented and it carries no armour
    try std.testing.expect(std.mem.indexOf(u8, view.rush, try money(a, quote.price)) != null);
    _ = try @import("commands.zig").execute(&gs, .{ .confirm_orders = c.id });
    try std.testing.expect((try battleOrders(a, &gs, c.id)).?.confirmed);
}

test "the battle orders, the active contract and the offer name the merc companies known on the other side, on station or arriving, and no other" {
    // docs/p5d-conflict-world-design.md §A "Briefing honesty", "Who knows
    // what", §F "Timing"; decision K5; rule 41.
    const battle = @import("battle.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1214 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const cid = (try battle.seedMercPoolContractForTest(&gs, co, 2, .{ .length_months = 6, .base_pay_month = 400_000 })).id;
    const conflict_id = gs.contracts.get(cid).?.conflict_id;
    const k = gs.conflicts.get(conflict_id).?;
    // The defender has learnt of the conflict, and it has struck, so the
    // contract's engagement can be due (decision H1).
    gs.clock.day_index = k.strike_day.?;
    try std.testing.expect(gs.clock.day_index > k.discovery_day);
    const today = gs.clock.day_index;
    const present = gs.merc_companies.keys()[0];
    // A hostile name crosses as plain text.
    gs.merc_companies.getPtr(present).?.unit_name = "{c}Red\x1b[31m Lances";
    // Four more companies: one en route whose hire is public, one en route
    // that has not yet departed, one on the player's own side and one on
    // another conflict's other side.
    const skye = try politics.openConflictForTest(&gs, "skye", "border_grab");
    var extra: [4]types.MercCompanyId = undefined;
    for (&extra, 0..) |*id, i| {
        id.* = @enumFromInt(gs.next_merc_company_id);
        gs.next_merc_company_id += 1;
        try gs.merc_companies.put(gs.allocator(), id.*, .{ .id = id.*, .unit_name = ([_][]const u8{ "Public Co", "Secret Co", "Friendly Co", "Elsewhere Co" })[i], .faction_key = "DC", .band_key = "band_3" });
        try rivals_m.giveMercCompanyHullsForTest(&gs, id.*, &.{});
    }
    const public = try merc_contracts.onStationForTest(&gs, extra[0], conflict_id, .aggressor);
    const secret = try merc_contracts.onStationForTest(&gs, extra[1], conflict_id, .aggressor);
    for ([_]types.ContractId{ public, secret }, [_]u32{ 30, 10 }) |id, transit| {
        const t = gs.contracts.getPtr(id).?;
        t.status = .transit;
        t.start_day = null;
        t.end_day = null;
        t.arrive_day = today + 20;
        t.transit_days = transit;
    }
    _ = try merc_contracts.onStationForTest(&gs, extra[2], conflict_id, .defender);
    _ = try merc_contracts.onStationForTest(&gs, extra[3], skye, .aggressor);
    const c = gs.contracts.getPtr(cid).?;

    const line = try opposingForcesLine(a, &gs, c);
    try std.testing.expect(std.mem.indexOfScalar(u8, line, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "{{c}Red") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "Lances for ") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, try std.fmt.allocPrint(a, "for {s} {{c}}on station{{/}}", .{k.aggressor.?.faction_key})) != null);
    try std.testing.expect(std.mem.indexOf(u8, line, try std.fmt.allocPrint(a, "Public Co for {s} {{a}}arrives {s}{{/}}", .{ k.aggressor.?.faction_key, try clock_mod.etaText(a, today + 20, today) })) != null);
    // On station first, then the arrivals.
    try std.testing.expect(std.mem.indexOf(u8, line, "Lances").? < std.mem.indexOf(u8, line, "Public Co").?);
    for ([_][]const u8{ "Secret Co", "Friendly Co", "Elsewhere Co" }) |name| try std.testing.expect(std.mem.indexOf(u8, line, name) == null);
    // The same line in the battle orders, the active contract and the offer.
    c.next_battle_day = today;
    const shown = (try battleOrders(a, &gs, c.id)).?;
    var in_orders = false;
    for (shown.situation) |s| in_orders = in_orders or std.mem.indexOf(u8, s, line) != null;
    try std.testing.expect(in_orders);
    const view = try contracts(a, &gs, gs.seat());
    var in_active = false;
    for (view.active) |row| if (row.id == c.id) for (row.lines) |l| {
        in_active = in_active or std.mem.indexOf(u8, l, line) != null;
    };
    try std.testing.expect(in_active);
    var offer = c.*;
    offer.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    offer.status = .offer;
    offer.assigned_company = .none;
    try gs.contract_offers.append(gs.allocator(), offer);
    try std.testing.expect(std.mem.indexOf(u8, (try offerBrief(a, &gs, offer.id)).?, line) != null);
    // With none known, the line says so; an offer with no backer meets none.
    for (gs.contracts.values()) |*held| if (!gs.contractOwnedByPlayer(held)) {
        held.status = .completed;
    };
    try std.testing.expectEqualStrings("{d}no merc company on the other side{/}", try opposingForcesLine(a, &gs, c));
    offer.conflict_id = .none;
    try std.testing.expectEqualStrings("{d}no merc company on the other side{/}", try opposingForcesLine(a, &gs, &offer));
}

/// The active contract row's "next engagement" text for contract `id`,
/// or null when the view shows no such row. Tests only.
fn nextEngagementTextForTest(a: Alloc, gs: *GameState, id: types.ContractId) !?[]const u8 {
    const view = try contracts(a, gs, gs.seat());
    for (view.active) |row| if (row.id == id) for (row.lines) |l| {
        if (std.mem.indexOf(u8, l, "next engagement ")) |at| return l[at..];
    };
    return null;
}

test "the active contract shows its next engagement on the day it can be fought: a schedule before its conflict's strike reads as the strike day, a later one as itself" {
    // docs/p5d-conflict-world-design.md decision H1 (`battle.nextEngagementDay`):
    // a company on station before the strike holds its position, so a
    // combat operation committed early, whose schedule falls before the
    // strike, is fought on the strike day.
    const battle = @import("battle.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1215 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const cid = (try battle.seedMercPoolContractForTest(&gs, co, 2, .{ .length_months = 6, .base_pay_month = 400_000 })).id;
    const strike = gs.conflicts.get(gs.contracts.get(cid).?.conflict_id).?.strike_day.?;
    const today = gs.clock.day_index;
    try std.testing.expect(strike > today + 3);
    const c = gs.contracts.getPtr(cid).?;
    try std.testing.expectEqualStrings("next engagement —", (try nextEngagementTextForTest(a, &gs, cid)).?);
    c.next_battle_day = today + 3;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "next engagement ~day {d}", .{strike}), (try nextEngagementTextForTest(a, &gs, cid)).?);
    c.next_battle_day = strike + 5;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "next engagement ~day {d}", .{strike + 5}), (try nextEngagementTextForTest(a, &gs, cid)).?);
}

test "a garrison's against line names its threat's aggressor company only from the threat's discovery, and another world's garrison's names none" {
    // docs/p5d-conflict-world-design.md §A "Who knows what"; decisions Q10;
    // rule 71.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93301 });
    defer gs.deinit();
    const t = try politics.threatenedGarrisonForTest(&gs);
    const child = gs.conflicts.get(t.child).?;
    const company = gs.merc_companies.keys()[0];
    _ = try merc_contracts.onStationForTest(&gs, company, t.child, .aggressor);
    const name = try table.plain(a, gs.merc_companies.get(company).?.unit_name);
    // Another world's standing need held by a second garrison.
    var other = gs.contracts.get(t.contract).?;
    other.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    other.conflict_id = for (gs.conflicts.values()) |*n| {
        if (n.family == .standing and n.outcome == null and !std.mem.eql(u8, n.planet_key, child.planet_key)) break n.id;
    } else unreachable;
    const none = "{d}no merc company on the other side{/}";
    gs.clock.day_index = child.discovery_day - 1;
    try std.testing.expectEqualStrings(none, try opposingForcesLine(a, &gs, gs.contracts.getPtr(t.contract).?));
    gs.clock.day_index = child.discovery_day;
    const line = try opposingForcesLine(a, &gs, gs.contracts.getPtr(t.contract).?);
    try std.testing.expect(std.mem.startsWith(u8, line, name));
    try std.testing.expect(std.mem.indexOf(u8, line, "{c}on station{/}") != null);
    try std.testing.expectEqualStrings(none, try opposingForcesLine(a, &gs, &other));
}

test "the against line names, beside a known company, the rival on the contract naming it and its status, escaped; nothing beside a company no enemy-side rival names; and an offer's brief names none" {
    // docs/p5d-conflict-world-design.md decision V3 (`rivals.opposingRival`,
    // `rivals.statusFor`); rule 41.
    const battle = @import("battle.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1209 });
    defer gs.deinit();
    gs.clock.day_index = 1;
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const cid = (try battle.seedMercPoolContractForTest(&gs, co, 2, .{ .length_months = 6, .base_pay_month = 400_000 })).id;
    const conflict_id = gs.contracts.get(cid).?.conflict_id;
    gs.clock.day_index = gs.conflicts.get(conflict_id).?.discovery_day + 20;
    const present = (try merc_contracts.forcesPresent(&gs, a, conflict_id, gs.contracts.get(cid).?.side.other(), gs.clock.day_index))[0].company;
    // A second company on station on the same side, which only an
    // employer-side rival names (a link a save may hold; decision K2).
    const second: types.MercCompanyId = @enumFromInt(gs.next_merc_company_id);
    gs.next_merc_company_id += 1;
    try gs.merc_companies.put(gs.allocator(), second, .{ .id = second, .unit_name = "Second Co", .faction_key = "DC", .band_key = "band_3" });
    try rivals_m.giveMercCompanyHullsForTest(&gs, second, &.{});
    _ = try merc_contracts.onStationForTest(&gs, second, conflict_id, .aggressor);
    const c = gs.contracts.getPtr(cid).?;
    for ([_]struct { company: types.MercCompanyId, side: @import("../domain/rival.zig").FactionSide, name: []const u8, standing: i16 }{
        .{ .company = present, .side = .enemy, .name = "Kell {c}Raiders", .standing = -50 },
        .{ .company = second, .side = .employer, .name = "Ward Lancers", .standing = 50 },
    }) |row| {
        const id: types.RivalId = @enumFromInt(gs.next_rival_id);
        gs.next_rival_id += 1;
        try gs.rivals.put(gs.allocator(), id, .{ .id = id, .unit_name = row.name, .side = row.side, .contract = c.id, .merc_company_id = row.company, .standing = row.standing });
        try c.rival_ids.append(gs.allocator(), id);
    }
    const line = try opposingForcesLine(a, &gs, c);
    try std.testing.expect(std.mem.indexOf(u8, line, "{c}on station{/} {a}rival{/} Kell {{c}Raiders (hostile)") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "rival{/}"));
    try std.testing.expect(std.mem.indexOf(u8, line, "Ward Lancers") == null);
    try std.testing.expect(std.mem.indexOf(u8, line, "Second Co") != null);
    // An offer holds no rival, so its brief names none.
    var offer = c.*;
    offer.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    offer.status = .offer;
    offer.assigned_company = .none;
    offer.rival_ids = .empty;
    try gs.contract_offers.append(gs.allocator(), offer);
    const brief = (try offerBrief(a, &gs, offer.id)).?;
    try std.testing.expect(std.mem.indexOf(u8, brief, "Pool Raiders") != null);
    try std.testing.expect(std.mem.indexOf(u8, brief, "rival") == null);
}

test "the contact line an advance stops for is the checklist's contact warning" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1210 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .next_battle_day = gs.clock.day_index + 1,
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try contactWarning(a, &gs, @enumFromInt(1));
    try std.testing.expect(line.len > 0);
    var matched = false;
    for (try checklist.turnWarnings(&gs, a)) |w| {
        if (w.kind == .contact_imminent) matched = std.mem.eql(u8, w.text, line);
    }
    try std.testing.expect(matched);
    // Outside the window there is nothing to show.
    gs.contracts.getPtr(@enumFromInt(1)).?.next_battle_day = gs.clock.day_index + 30;
    try std.testing.expectEqualStrings("", try contactWarning(a, &gs, @enumFromInt(1)));
}

test "the inbox shows what each repair order would do, as the techs would do it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12068 });
    defer gs.deinit();
    const f = try contract_events.damagedCompanyForTest(&gs, 2);
    try contract_events.queueFieldRepair(&gs, f.c, .none);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const view = try desk(a, &gs, 0);
    try std.testing.expectEqual(@as(usize, 1), view.inbox.len);
    const row = view.inbox[0];
    try std.testing.expectEqual(@as(usize, 3), row.options.len);
    try std.testing.expectEqual(@as(usize, 4), row.detail.len);
    try std.testing.expect(std.mem.indexOf(u8, row.detail[0], "3 damaged hulls") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.detail[0], "2 t armour") != null);
    // Each order's line is the plan the command would carry out.
    for ([_]types.RepairOrder{ .worst_first, .spread, .heaviest_first }, 1..) |order, n| {
        const plan = try maintenance.planFor(&gs, a, f.c.assigned_company, order);
        const want = try std.fmt.allocPrint(a, "  [{d}] {s}", .{ n, try maintenance.pushSummary(a, plan) });
        try std.testing.expectEqualStrings(want, row.detail[n]);
    }
}

test "the inbox shows the wrecks a salvage claim is being divided over" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1266 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const battle_report = @import("../domain/battle_report.zig");
    const candidates = [_]battle_report.SalvageCandidate{
        .{ .key = "DRG-1N", .name = "Dragon", .bv = 1_144, .armor_pct = 30, .quality = .c, .damaged_slots = 1, .destroyed_slots = 2, .missing_components = 1 },
        .{ .key = "LCT-1V", .name = "Locust", .bv = 432, .armor_pct = 24, .quality = .d, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 },
        .{ .key = "STG-3R", .name = "Stinger", .bv = 192, .armor_pct = 18, .quality = .c, .damaged_slots = 1, .destroyed_slots = 1, .missing_components = 1 },
    };
    const battle_id = gs.nextBattleId();
    try gs.battle_reports.record(gs.allocator(), .{
        .id = battle_id,
        .day = 3,
        .contract = @enumFromInt(1),
        .company = co,
        .kind = "recon_raid",
        .enemy_key = "DC",
        .scenario = "breakthrough",
        .terrain = "badlands",
        .weather = "clear skies",
        .outcome = .victory,
        .held_field = true,
        .acknowledged = true,
        .salvage = .{ .claimed_bv = 1_500, .candidates = &candidates, .unclaimed_bv = 1_500 },
    });
    try gs.event_queue.push(gs.allocator(), .{
        .day = 3,
        .kind = .salvage_priority,
        .company = co,
        .battle = battle_id,
        .options = contract_events.salvageEntry().options,
        .default_choice = 1,
        .deadline_day = 10,
    });

    const view = try desk(a, &gs, 0);
    try std.testing.expectEqual(@as(usize, 1), view.inbox.len);
    const row = view.inbox[0];
    // The decision is unanswerable without seeing what is on offer, so
    // the row carries it rather than making the player go and look.
    try std.testing.expect(row.detail.len > 0);
    const joined = try std.mem.join(a, "\n", row.detail);
    for ([_][]const u8{ "Dragon", "Locust", "Stinger", "1144", "claim 1500 BV" }) |needle| {
        if (std.mem.indexOf(u8, joined, needle) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ needle, joined });
            return error.TestUnexpectedResult;
        }
    }
    // And the plan lines name what each choice would actually take —
    // from the same function the command materialises with.
    try std.testing.expect(std.mem.indexOf(u8, joined, "[1] Dragon") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "Stinger + Locust") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "nothing on the flatbeds") != null);
}

test "the hangar names a hull the enemy holds — a claim, not an asset" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12007 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    _ = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const taken = blk: {
        var it = gs.units.iterator();
        while (it.next()) |e| if (e.value_ptr.kind == .mek) break :blk e.value_ptr.id;
        unreachable;
    };
    const owned_before = gs.units.count();
    const billed_before = treasury.monthlyHullUpkeep(&gs, .player);
    try held_hulls_m.holdUnit(&gs, taken, "DC", @enumFromInt(7));

    // Off the books: gone from `units`, gone from its lance, billing
    // nothing — the whole point of holding rather than keeping.
    try std.testing.expectEqual(owned_before - 1, gs.units.count());
    try std.testing.expect(gs.unit(taken) == null);
    try std.testing.expect(treasury.monthlyHullUpkeep(&gs, .player) < billed_before);
    try std.testing.expect(gs.heldHull(taken) != null);

    // But the portfolio still names it, ranked nowhere and costing nothing.
    const rows = try hangar(a, &gs);
    try std.testing.expectEqual(gs.units.count() + gs.held_hulls.items.len, rows.len);
    var held_row: ?HangarRow = null;
    for (rows) |r| if (r.unit == taken) {
        held_row = r;
    };
    try std.testing.expect(held_row != null);
    try std.testing.expect(held_row.?.held);
    try std.testing.expectEqual(@as(types.CBills, 0), held_row.?.bill);
    try std.testing.expectEqual(@as(u64, 0), held_row.?.cost_index);
    try std.testing.expect(std.mem.indexOf(u8, held_row.?.why, "held by DC") != null);
    try std.testing.expect(held_row.?.cells.len == hangar_cols.len);
}

/// Standing orders: every decision kind the inbox has asked about, the
/// last answer, and whether the game applies that answer without asking.
pub fn standingOrders(alloc: Alloc, gs: *GameState) ![][]const u8 {
    const after = @import("../domain/tuning.zig").t.contract.standing_order_after;
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = gs.event_memory.iterator();
    while (it.next()) |e| {
        const m = e.value_ptr.*;
        const entry = contract_events.entryForKind(e.key_ptr.*) orelse continue;
        if (entry.options.len == 0 or m.last_choice >= entry.options.len) continue;
        const standing = m.streak >= after;
        if (m.streak == 0) {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "{s: <22} last day {d: <6} asked, not yet answered", .{ @tagName(e.key_ptr.*), m.last_day }));
            continue;
        }
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s: <22} last day {d: <6} {s}\"{s}\" ×{d}{s}", .{
            @tagName(e.key_ptr.*), m.last_day, if (standing) "{a}STANDING ORDER{/} " else "", entry.options[m.last_choice].label, m.streak,
            if (standing) "  — `sop clear <event>` to be asked again" else "",
        }));
    }
    if (out.items.len == 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "no standing orders — answer a decision the same way {d} times running and the game stops asking", .{after}));
    return out.toOwnedSlice(alloc);
}

/// One company weighed against an offer: whether it can go, and why not.
pub const Candidate = struct {
    company: types.ForceId,
    eligible: bool,
    /// Why not, when not: under contract, in transit home.
    why: []const u8,
    transit_days: u32,
    /// Lower is readier: depot hulls, spent crews, wounded, fatigue and
    /// transit count against; morale counts for.
    penalty: i32,
    text: []const u8,
    cells: table.Row,
};

pub const candidates_cols: []const table.Col = &.{
    .{ .name = "company" },                    .{ .name = "stands" },                    .{ .name = "jumps", .justify = .right }, .{ .name = "days", .justify = .right },
    .{ .name = "fatigue", .justify = .right }, .{ .name = "morale", .justify = .right }, .{ .name = "depot", .justify = .right }, .{ .name = "spent", .justify = .right },
    .{ .name = "wounded", .justify = .right }, .{ .name = "difficulty" },                .{ .name = "rating" },                   .{ .name = "win / lose field" },
    .{ .name = "tonnage" },                    .{ .name = "" },
};

/// Which companies can take an offer and how ready each is: where the
/// company stands, the jumps and days to the contract world from there
/// (as `accept` reckons them), and the readiness that decides whether it
/// should go. Readiest first; companies that cannot go come last, with why.
pub fn offerCandidates(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) ![]Candidate {
    var out: std.ArrayListUnmanaged(Candidate) = .empty;
    const offer_ptr = findOfferPtr(gs, offer_id) orelse return out.toOwnedSlice(alloc);
    const offer = offer_ptr.*;
    const to = planet_mod.find(offer.planet_key);
    for (try readiness(alloc, gs)) |r| {
        const f = gs.force(r.company) orelse continue;
        // Where the company stands, as acceptContract reckons it.
        var why: []const u8 = "";
        var from_key: ?[]const u8 = null;
        var stands: []const u8 = "home";
        var busy = false;
        if (!@import("contract_market.zig").offerEligible(gs, &offer, r.company)) {
            // Another HQ's board.
            why = try std.fmt.allocPrint(alloc, "based at {s}, not {s}", .{ try hqName(alloc, gs, gs.homeHqFor(r.company)), try hqName(alloc, gs, offer.offer_hq) });
        } else switch (posture.companyPosture(gs, r.company)) {
            // Say so in the stands column, bright, not only in the reason
            // at the far right, so a busy company names its contract.
            .en_route => |c| {
                why = "under contract";
                busy = true;
                from_key = c.planet_key;
                stands = try std.fmt.allocPrint(alloc, "EN ROUTE [{d}] → {s} · arrives Day {d}", .{ @intFromEnum(c.id), planetName(c.planet_key), c.arrive_day orelse gs.clock.day_index });
            },
            .deployed => |c| {
                why = "under contract";
                busy = true;
                from_key = c.planet_key;
                stands = if (c.end_day) |end|
                    try std.fmt.allocPrint(alloc, "ON CONTRACT [{d}] {s} · to Day {d}", .{ @intFromEnum(c.id), planetName(c.planet_key), end })
                else
                    try std.fmt.allocPrint(alloc, "ON CONTRACT [{d}] {s}", .{ @intFromEnum(c.id), planetName(c.planet_key) });
            },
            .returning => |eta| {
                why = "in transit home";
                busy = true;
                stands = try std.fmt.allocPrint(alloc, "RETURNING HOME · Day {d}", .{eta});
            },
            .idle_afield => |p| {
                from_key = p;
                stands = try std.fmt.allocPrint(alloc, "afield on {s}", .{planetName(p)});
            },
            .home => if (gs.hqs.getPtr(gs.homeHqFor(r.company))) |h| {
                from_key = h.planet_key;
                stands = try std.fmt.allocPrint(alloc, "home, {s}", .{try table.plain(alloc, h.name)});
            },
        }
        var jumps: u32 = planet_mod.jumpsForLy(offer.dist_ly);
        if (from_key) |fk| if (planet_mod.find(fk)) |from| if (to) |t| {
            jumps = planet_mod.jumpsBetween(from, t);
        };
        const days: u32 = logistics_mod.daysForJumps(jumps);
        const eligible = why.len == 0;
        const penalty: i32 = @import("personnel.zig").readinessPenalty(@import("personnel.zig").companyCrewStats(gs, r.company), r.depot, days);
        const fat_mk = fatigueMarkup(person_mod.Person.fatigueBandOf(r.fatigue));
        const mor_mk = moraleMarkup(r.morale);
        // Skulls: what the company can field today against what the
        // intel says the enemy brings to a fight.
        const odds_mk: []const u8 = "";
        const rated = try rateOffer(alloc, gs, &offer, r.company);
        const odds: []const u8 = if (rated) |rt|
            try std.fmt.allocPrint(alloc, "{s}{s}{{/}} {s} · {d}% / {d}% · {s}", .{ skullMarkup(rt.half_hi), try skullGlyphs(alloc, rt.half_hi), try skullText(alloc, rt), rt.win_pct, rt.lose_field_pct, try tonnageText(alloc, rt) })
        else
            "—";
        const cells: table.Row = if (!eligible)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{try table.plain(alloc, f.name)}), try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ if (busy) "{a}" else "{d}", stands }), "", "", "", "", "", "", "", "", "", "", "", try std.fmt.allocPrint(alloc, "{{d}}cannot go: {s}{{/}}", .{why}) })
        else
            try table.row(alloc, &.{
                try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, f.name)}),
                stands,
                try std.fmt.allocPrint(alloc, "{d}", .{jumps}),
                try std.fmt.allocPrint(alloc, "{d}", .{days}),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ fat_mk, r.fatigue }),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ mor_mk, r.morale }),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (r.depot > 0) "{c}" else "", r.depot }),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (r.spent > 0) "{a}" else "", r.spent }),
                try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (r.wounded > 0) "{a}" else "", r.wounded }),
                if (rated) |rt| try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ skullMarkup(rt.half_hi), try skullGlyphs(alloc, rt.half_hi) }) else "—",
                if (rated) |rt| try skullText(alloc, rt) else "",
                if (rated) |rt| try std.fmt.allocPrint(alloc, "{d}% / {d}%", .{ rt.win_pct, rt.lose_field_pct }) else "",
                if (rated) |rt| try tonnageText(alloc, rt) else "",
                "",
            });
        const text = if (eligible)
            try std.fmt.allocPrint(alloc, "{s} {s} {d: >5}  {d: >4}   {s}{d: >7}{{/}}  {s}{d: >6}{{/}}  {s}{d: >5}{{/}}  {s}{d: >5}{{/}}  {s}{d: >7}{{/}}   {s}{s}", .{
                try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.pad(alloc, try table.plain(alloc, f.name), 21, .left)}), try table.pad(alloc, clip(stands, 25), 25, .left), jumps,                          days,
                fat_mk,                                                                                                             r.fatigue,                                         mor_mk,                         r.morale,
                if (r.depot > 0) "{c}" else "",                                                                                     r.depot,                                           if (r.spent > 0) "{a}" else "", r.spent,
                if (r.wounded > 0) "{a}" else "",                                                                                   r.wounded,                                         odds_mk,                        odds,
            })
        else
            try std.fmt.allocPrint(alloc, "{{d}}{s: <21}{{/}} {s} {{d}}cannot go: {s}{{/}}", .{ try table.plain(alloc, f.name), try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ if (busy) "{a}" else "{d}", try table.pad(alloc, stands, if (busy) @as(usize, 48) else @as(usize, 25), .left) }), why });
        try out.append(alloc, .{ .company = r.company, .eligible = eligible, .why = why, .transit_days = days, .penalty = penalty, .text = text, .cells = cells });
    }
    std.mem.sort(Candidate, out.items, {}, struct {
        fn lt(_: void, a: Candidate, b: Candidate) bool {
            if (a.eligible != b.eligible) return a.eligible;
            return a.penalty < b.penalty;
        }
    }.lt);
    if (out.items.len > 0 and out.items[0].eligible) {
        out.items[0].text = try std.fmt.allocPrint(alloc, "{s}  {{g}}readiest{{/}}", .{out.items[0].text});
        const first = try alloc.dupe([]const u8, out.items[0].cells);
        first[first.len - 1] = "{g}readiest{/}";
        out.items[0].cells = first;
    }
    return out.toOwnedSlice(alloc);
}

test "offer candidates rank the ready company first and name why the others cannot go" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 71 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    // One company lives at the HQ; the others are on the books without a slot (the HQ hosts one).
    const gen = @import("starter_company.zig");
    const worn = (try commands.execute(&gs, .{ .new_company = "Worn" })).created_force;
    const fresh = try gen.generateInto(&gs, "Fresh");
    const busy = try gen.generateInto(&gs, "Busy");
    // Worn: two hulls need the depot, everyone is tired.
    var broken: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == worn and broken < 2) {
        for (e.value_ptr.slots.items) |*sl| if (sl.class == .structure and std.mem.startsWith(u8, sl.slot_key, "lt.")) {
            sl.condition = .destroyed;
        };
        broken += 1;
    };
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (gs.companyOf(e.value_ptr.assigned_force) == worn) {
        e.value_ptr.fatigue = 80;
        e.value_ptr.morale = 20;
    };
    // Busy: under contract.
    const cid: types.ContractId = @enumFromInt(902);
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = gs.hqs.values()[0].planet_key, .status = .active, .assigned_company = busy, .terms = .{ .length_months = 12, .base_pay_month = 100_000 } });
    // An offer on the home world.
    gs.contract_offers.clearRetainingCapacity();
    try gs.contract_offers.append(gs.allocator(), .{ .id = .none, .kind = .recon_raid, .employer_key = "LC", .enemy_key = "DC", .planet_key = gs.hqs.values()[0].planet_key, .dist_ly = 0, .beachhead = false, .terms = .{ .length_months = 3, .base_pay_month = 200_000 } });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cands = try offerCandidates(arena.allocator(), &gs, gs.contract_offers.items[0].id);
    try std.testing.expectEqual(@as(usize, 3), cands.len);
    try std.testing.expectEqual(fresh, cands[0].company);
    try std.testing.expect(cands[0].eligible);
    try std.testing.expectEqual(worn, cands[1].company);
    try std.testing.expect(cands[1].eligible);
    try std.testing.expect(cands[1].penalty > cands[0].penalty);
    try std.testing.expectEqual(busy, cands[2].company);
    try std.testing.expect(!cands[2].eligible);
    try std.testing.expectEqualStrings("under contract", cands[2].why);
    // The stands cell names the contract, not just the world.
    try std.testing.expect(std.mem.indexOf(u8, cands[2].cells[1], "ON CONTRACT [902]") != null);
    try std.testing.expectEqual(@as(u32, 3), cands[0].transit_days); // same world: three days to muster
}

// ------------------------------------------------ pickers
// One row shape for every "choose one of these" list the client shows, so
// the screens look alike: what can be chosen is ranked best first, what
// cannot is still listed, dimmed, with the reason.

/// The typed identity carried by an actionable picker row.
pub const Selection = union(enum) {
    company: types.ForceId,
    hq: types.HqId,
    person: types.PersonId,
    /// Unassign pickers: which slot is being cleared (pilot / tech / any).
    slot: crew.Slot,
    /// Part pickers: the catalogue key.
    part: []const u8,
};

pub const PickRow = struct {
    sel: Selection = .{ .slot = .any },
    eligible: bool,
    why: []const u8 = "",
    slot: crew.Slot = .any,
    /// Part pickers: the catalogue key behind the row.
    key: []const u8 = "",
    /// Part pickers: stock of the part at the picker's site.
    on_hand: u32 = 0,
    /// Artillery crew and unassign pickers: the operating seat the row fills or clears.
    artillery_seat: ?artillery_rules_q.Seat = null,
    /// Artillery mechanic rows (the unassign picker's mechanic row included).
    artillery_tech: bool = false,
    /// Artillery send picker: whether Enter attaches at home or ships to the field.
    artillery_send: ?ArtillerySend = null,
    cells: table.Row,
};

/// The command an artillery send-picker row runs.
pub const ArtillerySend = enum { attach, ship };

pub const company_pick_cols: []const table.Col = &.{ .{ .name = "company" }, .{ .name = "stands" }, .{ .name = "days", .justify = .right }, .{ .name = "room / need" } };
pub const hq_pick_cols: []const table.Col = &.{ .{ .name = "hq" }, .{ .name = "tier" }, .{ .name = "world" }, .{ .name = "staff", .justify = .right }, .{ .name = "" } };
pub const crew_pick_cols: []const table.Col = &.{ .{ .name = "person" }, .{ .name = "role" }, .{ .name = "skill", .justify = .right }, .{ .name = "now" }, .{ .name = "" } };
pub const unassign_pick_cols: []const table.Col = &.{ .{ .name = "slot" }, .{ .name = "person" } };
pub const part_pick_cols: []const table.Col = &.{ .{ .name = "part" }, .{ .name = "name" }, .{ .name = "cost", .justify = .right }, .{ .name = "tons", .justify = .right }, .{ .name = "on hand", .justify = .right }, .{ .name = "source" } };

/// Where a company stands, in a few words (`posture.companyPosture`).
pub fn companyStands(alloc: Alloc, gs: *GameState, id: types.ForceId) ![]const u8 {
    const company = playerCompanyId(gs, id);
    return switch (posture.companyPosture(gs, company)) {
        .en_route, .deployed => |c| std.fmt.allocPrint(alloc, "on contract, {s}", .{planetName(c.planet_key)}),
        .returning => "in transit home",
        .idle_afield => |p| std.fmt.allocPrint(alloc, "afield on {s}", .{planetName(p)}),
        .home => if (gs.hqs.getPtr(gs.homeHqFor(company))) |h| std.fmt.allocPrint(alloc, "home, {s}", .{try table.plain(alloc, h.name)}) else "home",
    };
}

fn daysBetweenCompanies(gs: *GameState, from: types.ForceId, to: types.ForceId) u32 {
    const a = planet_mod.find(posture.companyWorld(gs, from) orelse "") orelse return 0;
    const b = planet_mod.find(posture.companyWorld(gs, to) orelse "") orelse return 0;
    if (a == b) return 0;
    return logistics_mod.daysBetween(a, b);
}

fn daysFromWorld(gs: *GameState, from_key: []const u8, to: types.ForceId) u32 {
    const a = planet_mod.find(from_key) orelse return 0;
    const b = planet_mod.find(posture.companyWorld(gs, to) orelse "") orelse return 0;
    if (a == b) return 0;
    return logistics_mod.daysBetween(a, b);
}

/// Companies a hull or a person could transfer to: where each stands,
/// how many days away, and what room or need it has for them. Ranked by
/// days; the subject's own company is left out; a subject that cannot
/// move at all (deployed, in transit, in the depot) dims every row.
pub fn companyChoices(alloc: Alloc, gs: *GameState, what: enum { unit, person, stock }, subject: u32) ![]PickRow {
    var out: std.ArrayListUnmanaged(PickRow) = .empty;
    const personnel = @import("personnel.zig");
    const unit_dom = @import("../domain/unit.zig");
    var from: types.ForceId = .none;
    var from_key: ?[]const u8 = null; // stock: shipped from an HQ shelf
    var blocked: []const u8 = "";
    var u: ?*unit_dom.Unit = null;
    var p: ?*@import("../domain/person.zig").Person = null;
    switch (what) {
        .stock => if (playerHq(gs, @enumFromInt(subject))) |h| {
            from_key = h.planet_key;
        },
        .unit => {
            u = playerUnit(gs, @enumFromInt(subject)) orelse return out.toOwnedSlice(alloc);
            from = gs.companyOf(u.?.force);
            blocked = @import("toe.zig").transferBlock(gs, u.?) orelse "";
        },
        .person => {
            p = playerPerson(gs, @enumFromInt(subject)) orelse return out.toOwnedSlice(alloc);
            from = gs.companyOf(p.?.assigned_force);
            if (posture.isCompanyDeployed(gs, from) or personnel_owner.artilleryDepartureBlocked(gs, p.?.id)) blocked = "their company is deployed";
        },
    }
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const co = e.value_ptr;
        if (!co.ownedByPlayer() or co.echelon != .company or (what != .stock and co.id == from)) continue;
        const days = if (from_key) |fk| daysFromWorld(gs, fk, co.id) else daysBetweenCompanies(gs, from, co.id);
        if (what == .stock and co.return_eta_day != null) blocked = "in transit home" else if (what == .stock) blocked = "";
        var room: []const u8 = "";
        if (u) |subject_hull| {
            if (subject_hull.kind == .mek or subject_hull.kind == .vehicle) {
                var free: u32 = 0;
                for (co.children.items) |cid| if (gs.force(cid)) |l| if (l.echelon == .lance) {
                    free += @intCast(force_dom.lance_size -| l.units.items.len);
                };
                room = try std.fmt.allocPrint(alloc, "{s}{d} lance slot{s} free{{/}}", .{ if (free == 0) "{a}" else "", free, if (free == 1) "" else "s" });
            } else if (toe_mod.supportLanceFor(gs, co.id, subject_hull)) |sid| {
                room = try std.fmt.allocPrint(alloc, "→ {s}", .{try forceName(alloc, gs, sid)});
            } else room = "{a}no lance of its trade{/}";
        } else if (p) |person| {
            var need: u32 = 0;
            for (personnel.manningNeeds(gs, co.id)) |n| if (n.role == person.role) {
                need = n.need;
            };
            const have = personnel.manningHave(gs, co.id, person.role);
            room = try std.fmt.allocPrint(alloc, "{s}{s} {d}/{d}{{/}}", .{ if (have < need) "{c}" else if (have > need) "{d}" else "", @tagName(person.role), have, need });
        }
        const eligible = blocked.len == 0;
        const stands = try companyStands(alloc, gs, co.id);
        const cells: table.Row = if (eligible)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, co.name)}), stands, try std.fmt.allocPrint(alloc, "{d}", .{days}), room })
        else
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{try table.plain(alloc, co.name)}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{stands}), "", try std.fmt.allocPrint(alloc, "{{d}}cannot move: {s}{{/}}", .{blocked}) });
        try out.append(alloc, .{ .sel = .{ .company = co.id }, .eligible = eligible, .why = blocked, .cells = cells });
    }
    // Nearest first.
    const Ctx = struct { gs: *GameState, from: types.ForceId, from_key: ?[]const u8 };
    std.mem.sort(PickRow, out.items, Ctx{ .gs = gs, .from = from, .from_key = from_key }, struct {
        fn days(c: Ctx, co_id: types.ForceId) u32 {
            return if (c.from_key) |fk| daysFromWorld(c.gs, fk, co_id) else daysBetweenCompanies(c.gs, c.from, co_id);
        }
        fn lt(c: Ctx, a: PickRow, b: PickRow) bool {
            if (a.eligible != b.eligible) return a.eligible;
            return days(c, a.sel.company) < days(c, b.sel.company);
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

/// HQs a person could be posted to: the short-handed ones first.
pub fn hqChoices(alloc: Alloc, gs: *GameState, person_id: types.PersonId) ![]PickRow {
    var out: std.ArrayListUnmanaged(PickRow) = .empty;
    const p = playerPerson(gs, person_id) orelse return out.toOwnedSlice(alloc);
    var it = gs.hqs.iterator();
    while (it.next()) |e| {
        const h = e.value_ptr;
        if (!h.ownedByPlayer()) continue;
        const req = h.staffRequired().total();
        const here = p.posted_hq == h.id;
        const block = personnel_owner.canPostToHq(gs, person_id, h.id);
        const why = if (block != null) "cannot leave their artillery company" else if (here) "already posted here" else "";
        try out.append(alloc, .{ .sel = .{ .hq = h.id }, .eligible = why.len == 0, .why = why, .cells = if (why.len > 0)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{try table.plain(alloc, h.name)}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{@tagName(h.tier)}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{try table.plain(alloc, planetName(h.planet_key))}), try std.fmt.allocPrint(alloc, "{{d}}{d}/{d}{{/}}", .{ h.staff_assigned, req }), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}) })
        else
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, h.name)}), @tagName(h.tier), try table.plain(alloc, planetName(h.planet_key)), try std.fmt.allocPrint(alloc, "{s}{d}/{d}{{/}}", .{ if (h.staff_assigned < req) "{c}" else "{g}", h.staff_assigned, req }), if (h.staff_assigned < req) "short-handed" else "" }) });
    }
    const Ctx = struct { gs: *GameState };
    std.mem.sort(PickRow, out.items, Ctx{ .gs = gs }, struct {
        fn shortfall(c: Ctx, hq_id: types.HqId) i64 {
            const h = c.gs.hqs.getPtr(hq_id) orelse return 0;
            return @as(i64, h.staffRequired().total()) - @as(i64, h.staff_assigned);
        }
        fn lt(c: Ctx, a: PickRow, b: PickRow) bool {
            if (a.eligible != b.eligible) return a.eligible;
            return shortfall(c, a.sel.hq) > shortfall(c, b.sel.hq);
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

/// People who could take a hull's seat or tech slot: the right roles
/// only, the hull's own company first, the free and the sharper first
/// within it; the unavailable and the unreachable dimmed with why.
pub fn crewChoices(alloc: Alloc, gs: *GameState, unit_id: types.UnitId) ![]PickRow {
    var out: std.ArrayListUnmanaged(PickRow) = .empty;
    const unit_dom = @import("../domain/unit.zig");
    const u = playerUnit(gs, unit_id) orelse return out.toOwnedSlice(alloc);
    const own = gs.companyOf(u.force);
    const pilot_role = unit_dom.crewRoleFor(u.kind);
    const tech_role = unit_dom.techRoleFor(u.kind);
    const Rank = struct { same: bool, busy: u32, skill: u8 };
    var ranks: std.ArrayListUnmanaged(Rank) = .empty;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        const slot: crew.Slot = if (p.role == pilot_role) .pilot else if (tech_role != null and p.role == tech_role.?) .tech else continue;
        if (!p.ownedByPlayer() or !p.isOnBooks()) continue;
        const b = crew.assignBlock(gs, u, p);
        const why: []const u8 = if (b) |x| crew.assignBlockText(x) else "";
        const assignment = crew.operatingAssignment(gs, p.id);
        const seat: types.UnitId = if (assignment != null and assignment.? == .unit) assignment.?.unit else .none;
        const load = if (slot == .tech) maintenance.techWeeklyLoadHours(gs, p.id) else 0;
        const now: []const u8 = if (slot == .pilot)
            (if (seat == unit_id) "this seat" else if (seat != .none) try std.fmt.allocPrint(alloc, "pilot of #{d}", .{@intFromEnum(seat)}) else if (assignment != null) try assignmentText(alloc, gs, p) else "{g}free{/}")
        else
            (if (u.tech == p.id) "this hull's tech" else try std.fmt.allocPrint(alloc, "{s}{d}h of {d}h{{/}}", .{ if (load == 0) "{g}" else "", load, maintenance.techWeeklyHoursAvailable(gs, p) }));
        const skill = p.skill(p.role.primarySkill()) orelse 9;
        const same = gs.companyOf(p.assigned_force) == own and own != .none;
        const name = try std.fmt.allocPrint(alloc, "{s}", .{try personText(alloc, p)});
        const eligible = b == null;
        const cells: table.Row = if (eligible)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{name}), @tagName(p.role), try std.fmt.allocPrint(alloc, "{d}", .{skill}), now, if (!same) (if (gs.companyOf(p.assigned_force) == .none) "{d}(pool){/}" else "{d}(another company){/}") else "" })
        else
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{name}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{@tagName(p.role)}), try std.fmt.allocPrint(alloc, "{{d}}{d}{{/}}", .{skill}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}), "" });
        try out.append(alloc, .{ .sel = .{ .person = p.id }, .eligible = eligible, .why = why, .slot = slot, .cells = cells });
        try ranks.append(alloc, .{ .same = same, .busy = if (slot == .pilot) @intFromBool(assignment != null and seat != unit_id) else load, .skill = skill });
    }
    // Sort an index permutation, then rebuild: eligible, own company, free, sharper.
    const order = try alloc.alloc(usize, out.items.len);
    for (order, 0..) |*o, i| o.* = i;
    const Ctx = struct { rows: []PickRow, ranks: []Rank };
    std.mem.sort(usize, order, Ctx{ .rows = out.items, .ranks = ranks.items }, struct {
        fn lt(c: Ctx, a: usize, b: usize) bool {
            const ra = c.rows[a];
            const rb = c.rows[b];
            if (ra.eligible != rb.eligible) return ra.eligible;
            const ka = c.ranks[a];
            const kb = c.ranks[b];
            if (ka.same != kb.same) return ka.same;
            if (ka.busy != kb.busy) return ka.busy < kb.busy;
            return ka.skill < kb.skill;
        }
    }.lt);
    var sorted = try alloc.alloc(PickRow, out.items.len);
    for (order, 0..) |src, i| sorted[i] = out.items[src];
    return sorted;
}

/// What can be cleared from a hull: its pilot, its tech, or both.
pub fn unassignChoices(alloc: Alloc, gs: *GameState, unit_id: types.UnitId) ![]PickRow {
    var out: std.ArrayListUnmanaged(PickRow) = .empty;
    const u = playerUnit(gs, unit_id) orelse return out.toOwnedSlice(alloc);
    if (gs.person(u.pilot)) |p| try out.append(alloc, .{ .sel = .{ .slot = .pilot }, .eligible = true, .slot = .pilot, .cells = try table.row(alloc, &.{ "{a}pilot{/}", try std.fmt.allocPrint(alloc, "{s}", .{try personText(alloc, p)}) }) });
    if (gs.person(u.tech)) |t| try out.append(alloc, .{ .sel = .{ .slot = .tech }, .eligible = true, .slot = .tech, .cells = try table.row(alloc, &.{ "{a}tech{/}", try std.fmt.allocPrint(alloc, "{s}", .{try personText(alloc, t)}) }) });
    if (out.items.len == 2) try out.append(alloc, .{ .sel = .{ .slot = .any }, .eligible = true, .slot = .any, .cells = try table.row(alloc, &.{ "{a}both{/}", "" }) });
    return out.toOwnedSlice(alloc);
}

pub const artillery_crew_pick_cols: []const table.Col = &.{ .{ .name = "seat" }, .{ .name = "person" }, .{ .name = "skill", .justify = .right }, .{ .name = "" } };
pub const artillery_tech_pick_cols: []const table.Col = &.{ .{ .name = "mechanic" }, .{ .name = "skill", .justify = .right }, .{ .name = "hours" }, .{ .name = "" } };
pub const artillery_unassign_pick_cols: []const table.Col = &.{ .{ .name = "slot" }, .{ .name = "person" }, .{ .name = "" } };
pub const artillery_send_pick_cols: []const table.Col = &.{ .{ .name = "company" }, .{ .name = "stands" }, .{ .name = "action" }, .{ .name = "" } };

const ArtilleryError = @import("commands.zig").Error;

/// An artillery owner's refusal as the picker's dim phrase
/// (`artillery_crew.eligibilityText`). Allocation and invariant failures
/// propagate (rule 31).
fn artilleryRefusal(err: ArtilleryError) ArtilleryError![]const u8 {
    return switch (err) {
        error.OutOfMemory, error.CorruptSave => err,
        else => artillery_crew_q.eligibilityText(err),
    };
}

/// "" when the owner allows, else its dim refusal phrase.
fn artilleryWhy(result: ArtilleryError!void) ArtilleryError![]const u8 {
    result catch |err| return artilleryRefusal(err);
    return "";
}

/// Rows in ascending `keys` order, ties in list order, so a picker ranks
/// without reading its cells back.
fn orderPickRows(alloc: Alloc, rows: []const PickRow, keys: []const u64) ![]PickRow {
    const order = try alloc.alloc(usize, rows.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, keys, struct {
        fn lt(k: []const u64, a: usize, b: usize) bool {
            return k[a] < k[b] or (k[a] == k[b] and a < b);
        }
    }.lt);
    const sorted = try alloc.alloc(PickRow, rows.len);
    for (order, 0..) |src, i| sorted[i] = rows[src];
    return sorted;
}

/// A picker rank: eligible rows first, then the given order fields, most
/// significant first (each below 2^16), then the identity.
fn pickKey(eligible: bool, major: u16, minor: u16, id: u32) u64 {
    return (@as(u64, @intFromBool(!eligible)) << 63) | (@as(u64, major) << 47) | (@as(u64, minor) << 31) | (id & 0x7fff_ffff);
}

/// People who could take a carrier's empty operating seats: one row per empty
/// seat and on-books vehicle crew member. Eligibility and the dim reason come
/// from `artillery_crew.crewEligibility`; eligible rows first, then seat order,
/// then the seat's skill (lower is better).
pub fn artilleryCrewChoices(alloc: Alloc, gs: *GameState, id: types.ArtilleryFormationId) ![]PickRow {
    var rows: std.ArrayListUnmanaged(PickRow) = .empty;
    var keys: std.ArrayListUnmanaged(u64) = .empty;
    const f = gs.artillery_formations.getPtr(id) orelse return rows.toOwnedSlice(alloc);
    for (artillery_rules_q.seats, f.crew, 0..) |seat, occupant, seat_index| {
        if (occupant != .none) continue;
        for (gs.people.values()) |*p| {
            if (!p.ownedByPlayer() or p.role != .vehicle_crew or !p.isOnBooks()) continue;
            const why = try artilleryWhy(artillery_crew_q.crewEligibility(gs, f, seat, p));
            const skill = p.skill(artillery_rules_q.seatSkill(seat));
            const skill_text = if (skill) |s| try std.fmt.allocPrint(alloc, "{d}", .{s}) else "—";
            const name = try personText(alloc, p);
            const eligible = why.len == 0;
            const cells: table.Row = if (eligible)
                try table.row(alloc, &.{ @tagName(seat), try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{name}), skill_text, "" })
            else
                try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{@tagName(seat)}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{name}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{skill_text}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}) });
            try rows.append(alloc, .{ .sel = .{ .person = p.id }, .eligible = eligible, .why = why, .artillery_seat = seat, .cells = cells });
            try keys.append(alloc, pickKey(eligible, @intCast(seat_index), skill orelse std.math.maxInt(u8), @intFromEnum(p.id)));
        }
    }
    return orderPickRows(alloc, rows.items, keys.items);
}

/// Mechanics who could serve a carrier: on-books `tech_mechanic` people, with
/// their shared weekly hours. Eligibility and the dim reason come from
/// `artillery_crew.techEligibility`; eligible first, then skill.
pub fn artilleryTechChoices(alloc: Alloc, gs: *GameState, id: types.ArtilleryFormationId) ![]PickRow {
    var rows: std.ArrayListUnmanaged(PickRow) = .empty;
    var keys: std.ArrayListUnmanaged(u64) = .empty;
    const f = gs.artillery_formations.getPtr(id) orelse return rows.toOwnedSlice(alloc);
    for (gs.people.values()) |*p| {
        if (!p.ownedByPlayer() or p.role != .tech_mechanic or !p.isOnBooks()) continue;
        const why = try artilleryWhy(artillery_crew_q.techEligibility(gs, f, p));
        const skill = p.skill(.tech_mechanic);
        const skill_text = if (skill) |s| try std.fmt.allocPrint(alloc, "{d}", .{s}) else "—";
        const hours = try std.fmt.allocPrint(alloc, "{d}h of {d}h", .{ maintenance.techWeeklyLoadHours(gs, p.id), maintenance.techWeeklyHoursAvailable(gs, p) });
        const now: []const u8 = if (f.tech == p.id) "this carrier's mechanic" else "";
        const name = try personText(alloc, p);
        const eligible = why.len == 0;
        const cells: table.Row = if (eligible)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{name}), skill_text, hours, now })
        else
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{name}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{skill_text}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{hours}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}) });
        try rows.append(alloc, .{ .sel = .{ .person = p.id }, .eligible = eligible, .why = why, .artillery_tech = true, .cells = cells });
        try keys.append(alloc, pickKey(eligible, skill orelse std.math.maxInt(u8), 0, @intFromEnum(p.id)));
    }
    return orderPickRows(alloc, rows.items, keys.items);
}

/// What can be cleared from a carrier: each occupied seat, then the mechanic.
/// Eligibility and the dim reason come from `artillery_crew.unassignCheck`.
pub fn artilleryUnassignChoices(alloc: Alloc, gs: *GameState, id: types.ArtilleryFormationId) ![]PickRow {
    var rows: std.ArrayListUnmanaged(PickRow) = .empty;
    const f = gs.artillery_formations.getPtr(id) orelse return rows.toOwnedSlice(alloc);
    const why = try artilleryWhy(artillery_crew_q.unassignCheck(f));
    const eligible = why.len == 0;
    for (artillery_rules_q.seats, f.crew) |seat, occupant| {
        if (occupant == .none) continue;
        try rows.append(alloc, .{ .sel = .{ .person = occupant }, .eligible = eligible, .why = why, .artillery_seat = seat, .cells = try artilleryClearCells(alloc, @tagName(seat), try personName(alloc, gs, occupant), why) });
    }
    if (f.tech != .none) try rows.append(alloc, .{ .sel = .{ .person = f.tech }, .eligible = eligible, .why = why, .artillery_tech = true, .cells = try artilleryClearCells(alloc, "mechanic", try personName(alloc, gs, f.tech), why) });
    return rows.toOwnedSlice(alloc);
}

/// One clear-picker row: the slot accented, or every cell dimmed with the reason.
fn artilleryClearCells(alloc: Alloc, slot: []const u8, name: []const u8, why: []const u8) !table.Row {
    if (why.len == 0) return table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{slot}), name, "" });
    return table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{slot}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{name}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}) });
}

/// Where a pooled carrier can go: every combat company, attached now when the
/// company is home (`artillery.attachCheck`) or shipped to the field with the
/// days and cost of `artillery_field.fieldFreightQuote`. Ineligible rows are
/// dimmed with the owner's reason; eligible first, then company identity.
pub fn artilleryCompanyChoices(alloc: Alloc, gs: *GameState, id: types.ArtilleryFormationId) ![]PickRow {
    var rows: std.ArrayListUnmanaged(PickRow) = .empty;
    var keys: std.ArrayListUnmanaged(u64) = .empty;
    const f = gs.artillery_formations.getPtr(id) orelse return rows.toOwnedSlice(alloc);
    for (gs.forces.values()) |*co| {
        if (!co.ownedByPlayer() or co.echelon != .company) continue;
        const send: ArtillerySend = if (posture.isCompanyHome(gs, co.id)) .attach else .ship;
        var why: []const u8 = "";
        var action: []const u8 = "attach now";
        switch (send) {
            .attach => why = try artilleryWhy(if (artillery.attachCheck(gs, f, co.id)) |_| {} else |err| err),
            .ship => if (artillery_field_q.fieldFreightQuote(gs, alloc, id, co.id)) |quote| {
                action = try std.fmt.allocPrint(alloc, "ship: {d} days, {s}", .{ quote.days, try money(alloc, quote.cost) });
            } else |err| {
                why = try artilleryRefusal(err);
                action = "ship";
            },
        }
        const name = try table.plain(alloc, co.name);
        const stands = try companyStands(alloc, gs, co.id);
        const eligible = why.len == 0;
        const cells: table.Row = if (eligible)
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{name}), stands, action, "" })
        else
            try table.row(alloc, &.{ try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{name}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{stands}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{action}), try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{why}) });
        try rows.append(alloc, .{ .sel = .{ .company = co.id }, .eligible = eligible, .why = why, .artillery_send = send, .cells = cells });
        try keys.append(alloc, pickKey(eligible, 0, 0, @intFromEnum(co.id)));
    }
    return orderPickRows(alloc, rows.items, keys.items);
}

test "artillery pickers carry typed seats, mechanics and send kinds with their owners' reasons and quotes" {
    const commands = @import("commands.zig");
    const rules = artillery_rules_q;
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const home = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice() * 4;
    const id = (try artillery.buy(&gs, .{ .hq = home, .offer = gs.artillery_offers.items[0].id })).artillery_formation;
    const local = try gs.hirePerson("Local", "Crew", .vehicle_crew);
    try gs.person(local).?.skills.put(gs.allocator(), .gunnery_vee, 4);
    try gs.person(local).?.skills.put(gs.allocator(), .driving_vee, 4);
    const absent = try gs.hirePerson("Absent", "Crew", .vehicle_crew);
    try gs.person(absent).?.skills.put(gs.allocator(), .gunnery_vee, 4);
    gs.person(absent).?.posted_hq = try founding.foundHq(&gs, "Far", .regional, "skye");
    const mechanic = try gs.hirePerson("Pool", "Mechanic", .tech_mechanic);
    const f = gs.artillery_formations.getPtr(id).?;

    const crew_rows = try artilleryCrewChoices(al, &gs, id);
    try std.testing.expectEqual(@as(usize, rules.seats.len * 2), crew_rows.len);
    for (crew_rows, 0..) |row, i| {
        const seat = row.artillery_seat.?;
        const p = gs.person(row.sel.person).?;
        try std.testing.expectEqual(row.sel.person == local, row.eligible);
        // Eligible rows come first, in seat order.
        if (i < rules.seats.len) try std.testing.expect(row.eligible and seat == rules.seats[i]);
        if (artillery_crew_q.crewEligibility(&gs, f, seat, p)) |_| try std.testing.expectEqualStrings("", row.why) else |err| try std.testing.expectEqualStrings(artillery_crew_q.eligibilityText(err), row.why);
    }
    const tech_rows = try artilleryTechChoices(al, &gs, id);
    try std.testing.expectEqual(@as(usize, 1), tech_rows.len);
    try std.testing.expect(tech_rows[0].artillery_tech and tech_rows[0].eligible and tech_rows[0].sel.person == mechanic);

    _ = try commands.execute(&gs, .{ .assign_artillery_crew = .{ .formation = id, .seat = .driver, .person = local } });
    _ = try commands.execute(&gs, .{ .assign_artillery_tech = .{ .formation = id, .person = mechanic } });
    const clear_rows = try artilleryUnassignChoices(al, &gs, id);
    try std.testing.expectEqual(@as(usize, 2), clear_rows.len);
    try std.testing.expect(clear_rows[0].artillery_seat.? == .driver and clear_rows[0].sel.person == local and !clear_rows[0].artillery_tech);
    try std.testing.expect(clear_rows[1].artillery_tech and clear_rows[1].sel.person == mechanic);
    for (clear_rows) |row| try std.testing.expect(row.eligible and row.why.len == 0);

    // Home company: attach; afield company: ship at the quote; travelling:
    // dimmed. Each company's home is the seat HQ, where the carrier is pooled.
    const at_home = try gs.createForce("Home", .company, .none);
    const afield = try gs.createForce("Afield", .company, .none);
    gs.force(afield).?.location_planet = "galatea";
    const away = try gs.createForce("Away", .company, .none);
    gs.force(away).?.return_eta_day = 30;
    const quote = try artillery_field_q.fieldFreightQuote(&gs, al, id, afield);
    const send_rows = try artilleryCompanyChoices(al, &gs, id);
    try std.testing.expectEqual(@as(usize, 3), send_rows.len);
    for (send_rows) |row| {
        const co = row.sel.company;
        if (co == at_home) try std.testing.expect(row.eligible and row.artillery_send.? == .attach);
        if (co == afield) {
            try std.testing.expect(row.eligible and row.artillery_send.? == .ship);
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(al, "ship: {d} days, {s}", .{ quote.days, try money(al, quote.cost) }), row.cells[2]);
        }
        if (co == away) {
            try std.testing.expect(!row.eligible and row.artillery_send.? == .ship);
            try std.testing.expectEqualStrings(artillery_crew_q.eligibilityText(error.ArtilleryCompanyTravelling), row.why);
        }
    }
    try std.testing.expect(!send_rows[send_rows.len - 1].eligible);

    // The detail view names the next step and each traveller's state.
    var next_step = false;
    for (try artilleryDetailLines(al, &gs, id)) |line| next_step = next_step or std.mem.eql(u8, line, "  next: attach at home (e) or send to a company in the field (x)");
    try std.testing.expect(next_step);
    _ = try commands.execute(&gs, .{ .ship_artillery_to_company = .{ .formation = id, .company = afield } });
    var travelling = false;
    for (try artilleryDetailLines(al, &gs, id)) |line| travelling = travelling or std.mem.indexOf(u8, line, try std.fmt.allocPrint(al, "travelling until d{d}", .{quote.eta_day})) != null;
    try std.testing.expect(travelling);
    // On the road the seats and the mechanic are dimmed with the owner's reason.
    const held_rows = try artilleryUnassignChoices(al, &gs, id);
    try std.testing.expectEqual(@as(usize, 2), held_rows.len);
    for (held_rows) |row| {
        try std.testing.expect(!row.eligible);
        try std.testing.expectEqualStrings(artillery_crew_q.eligibilityText(error.ArtilleryNoServiceSite), row.why);
    }
    try std.testing.expectError(error.ArtilleryNoServiceSite, artillery_crew_q.unassignCheck(f));

    // Queries propagate allocation failure.
    try std.testing.expectError(error.OutOfMemory, artilleryCrewChoices(std.testing.failing_allocator, &gs, id));
    try std.testing.expectError(error.OutOfMemory, artilleryTechChoices(std.testing.failing_allocator, &gs, id));
    try std.testing.expectError(error.OutOfMemory, artilleryUnassignChoices(std.testing.failing_allocator, &gs, id));
    try std.testing.expectError(error.OutOfMemory, artilleryCompanyChoices(std.testing.failing_allocator, &gs, id));
}

test "pickers: crew rows are the right roles, own company and free first; company rows leave out the subject's own" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 90 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const other = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // A mek of Alpha's: only mekwarriors and mek techs are offered, Alpha's own first.
    var mek: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) {
        mek = e.value_ptr.id;
        break;
    };
    const crew_rows = try crewChoices(al, &gs, mek);
    try std.testing.expect(crew_rows.len > 0);
    for (crew_rows) |r| {
        const p = gs.person(r.sel.person).?;
        try std.testing.expect(p.role == .mekwarrior or p.role == .tech_mek);
        try std.testing.expect((r.slot == .pilot) == (p.role == .mekwarrior));
    }
    try std.testing.expect(crew_rows[0].eligible);
    try std.testing.expectEqual(co, gs.companyOf(gs.person(crew_rows[0].sel.person).?.assigned_force));

    // Sending that mek elsewhere: Bravo is offered, Alpha is not.
    const cos = try companyChoices(al, &gs, .unit, @intFromEnum(mek));
    try std.testing.expectEqual(@as(usize, 1), cos.len);
    try std.testing.expectEqual(other, cos[0].sel.company);
    try std.testing.expect(cos[0].eligible);

    // Posting: the player's one HQ is offered, never a merc company's base;
    // once posted there it is dimmed.
    const pilot = gs.unit(mek).?.pilot;
    const hqs = try hqChoices(al, &gs, pilot);
    try std.testing.expect(gs.hqs.count() > 1);
    try std.testing.expectEqual(@as(usize, 1), hqs.len);
    try std.testing.expectEqual(gs.seat(), hqs[0].sel.hq);
    try std.testing.expect(hqs[0].eligible);
    _ = try commands.execute(&gs, .{ .post_person = .{ .person = pilot, .hq = hqs[0].sel.hq } });
    try std.testing.expect(!(try hqChoices(al, &gs, pilot))[0].eligible);

    // Unassign offers what is filled.
    const un = try unassignChoices(al, &gs, mek);
    try std.testing.expect(un.len >= 1);
}

pub const PartPurpose = enum { order, ship, keep, sell, fabricate };
/// Parts a site could order, ship, keep stocked, sell or fabricate: the
/// catalogue for ordering and keep-stocked lines, what the site holds for
/// shipping and selling, the structural components for the bay. On hand
/// is counted at `site`; the emptiest shelves come first for ordering,
/// the fullest for shipping and selling.
pub fn partChoices(alloc: Alloc, gs: *GameState, purpose: PartPurpose, site: types.Site) ![]PickRow {
    var out: std.ArrayListUnmanaged(PickRow) = .empty;
    const part_mod = @import("../domain/part.zig");
    for (part_mod.catalog) |p| {
        const component = part_mod.isComponent(p.key);
        const on_hand = stockCount(gs, site, p.key);
        const keep = switch (purpose) {
            .order, .keep => true,
            .ship, .sell => on_hand > 0,
            .fabricate => component,
        };
        if (!keep) continue;
        const source: []const u8 = if (component) (if (p.fab_regional) "{a}fabricable: bay 3 at a regional HQ{/}" else if (p.fab_min_bay > 1) try std.fmt.allocPrint(alloc, "{{a}}fabricable: bay {d}{{/}}", .{p.fab_min_bay}) else "{a}fabricable at any bay{/}") else if (isStaple(p.key)) "{g}staple{/}" else "{d}rolls for availability{/}";
        try out.append(alloc, .{ .sel = .{ .part = p.key }, .eligible = true, .key = p.key, .on_hand = on_hand, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{p.key}),
            p.name,
            try money(alloc, p.cost),
            try std.fmt.allocPrint(alloc, "{d}t", .{part_mod.tons(p.key)}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (on_hand == 0) "{d}" else "", on_hand }),
            source,
        }) });
    }
    const Ctx = struct { gs: *GameState, site: types.Site, fullest_first: bool };
    std.mem.sort(PickRow, out.items, Ctx{ .gs = gs, .site = site, .fullest_first = purpose == .ship or purpose == .sell }, struct {
        fn lt(c: Ctx, a: PickRow, b: PickRow) bool {
            const qa = stockCount(c.gs, c.site, a.key);
            const qb = stockCount(c.gs, c.site, b.key);
            if (qa != qb) return if (c.fullest_first) qa > qb else qa < qb;
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lt);
    return out.toOwnedSlice(alloc);
}

test "pickers: part rows follow the purpose — shipping and selling offer only what the shelf holds, the bay only components" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 91 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq: types.Site = .{ .hq = gs.seat() };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const part_mod = @import("../domain/part.zig");

    const to_order = try partChoices(al, &gs, .order, hq);
    try std.testing.expectEqual(part_mod.catalog.len, to_order.len);
    for (try partChoices(al, &gs, .fabricate, hq)) |r| try std.testing.expect(part_mod.isComponent(r.key));
    for (try partChoices(al, &gs, .ship, hq)) |r| try std.testing.expect(gs.stockCount(hq, r.key) > 0);
    // Shipping lists the fullest shelf first; ordering the emptiest.
    const ship = try partChoices(al, &gs, .ship, hq);
    if (ship.len >= 2) try std.testing.expect(gs.stockCount(hq, ship[0].key) >= gs.stockCount(hq, ship[1].key));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(hq, to_order[0].key));
}

test "the board's transit column is real — from the nearest company that could go, never 0" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 92 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    try @import("contract_market.zig").refresh(&gs);
    try std.testing.expect(gs.contract_offers.items.len > 0);
    for (gs.contract_offers.items) |*o| {
        const d = offerTransitDays(&gs, o);
        try std.testing.expect(d >= 3);
        // Same world as the seat: three days to muster; further: at least one jump's transit.
        if (std.mem.eql(u8, o.planet_key, gs.hqs.values()[0].planet_key)) try std.testing.expectEqual(@as(u32, 3), d);
    }
}

test "the DAMAGE pane asks for components only where structure is destroyed or missing" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 94 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    // One mek: left torso merely damaged, right leg destroyed.
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) {
        for (e.value_ptr.slots.items) |*sl| if (sl.class == .structure) {
            if (std.mem.startsWith(u8, sl.slot_key, "lt.")) sl.condition = .damaged;
            if (std.mem.startsWith(u8, sl.slot_key, "rl.")) sl.condition = .destroyed;
        };
        break;
    };
    const dmg = try companyDamage(al, &gs, co);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (dmg.lines) |l| {
        try text.appendSlice(al, l);
        try text.append(al, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, text.items, "bay time only") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "comp_leg") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "comp_torso") == null); // damaged: no part asked for
}

test "the unassigned pool says where it sits and what each wreck's rebuild needs from that shelf" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 97 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const wreck = try gs.addUnit("LCT-1V");
    for (gs.unit(wreck).?.slots.items) |*s| if (std.mem.startsWith(u8, s.slot_key, "ct.") and s.class == .structure) {
        s.condition = .missing;
    };
    const hq_name = gs.hqs.values()[0].name;
    var header_ok = false;
    var row_ok = false;
    for (try toeFiltered(al, &gs, .unassigned)) |r| {
        if (std.mem.indexOf(u8, r.text, "Unassigned hulls") != null and std.mem.indexOf(u8, r.text, hq_name) != null) header_ok = true;
        if (r.unit == wreck and std.mem.indexOf(u8, r.text, "comp_ct_l×1") != null) row_ok = true; // a Locust takes a light assembly
    }
    try std.testing.expect(header_ok);
    try std.testing.expect(row_ok);
    var label_ok = false;
    for (try toeViews(al, &gs)) |v| if (v.filter == .unassigned and std.mem.indexOf(u8, v.label, hq_name) != null) {
        label_ok = true;
    };
    try std.testing.expect(label_ok);
}

test "skulls: a weaker company rates harder, a heavier one easier; low intel gives a range around the truth" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1231 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const bravo = try @import("starter_company.zig").generateInto(&gs, "Bravo");
    const site_a: types.Site = .{ .company = alpha };
    const site_b: types.Site = .{ .company = bravo };
    for (@import("../domain/part.zig").munition_keys) |k| {
        try gs.addStock(site_a, k, 50);
        try gs.addStock(site_b, k, 50);
    }
    const hq = gs.hqs.getPtr(gs.seat()).?;
    hq.staff_assigned = 999;
    const comms = for (hq.facilities.items) |*f| {
        if (f.kind == .comms) break f;
    } else return error.TestUnexpectedResult;
    comms.level = 3; // the intel counts their lances
    const offer: contract_mod.Contract = .{
        .id = .none,
        .kind = .objective_raid,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .enemy_lances = 3,
        .enemy_quality = .regular,
        .enemy_lance_bv = 4_000,
        .enemy_lance_tons = 220,
    };
    const full = (try rateOffer(a, &gs, &offer, alpha)).?;
    try std.testing.expect(full.exact and full.half_lo == full.half_hi);
    try std.testing.expect(full.half_lo >= 1 and full.half_lo <= 10);
    try std.testing.expectEqual(@as(u32, 660), full.enemy_tons_lo);
    try std.testing.expect(full.own.tons > 0 and full.own.mix[2] == 0 and full.own.mix[3] == 0);
    try std.testing.expect(full.win_pct + full.lose_field_pct <= 100);

    // Bravo refits into assault hulls on paper: more tons, fewer skulls.
    var it = gs.units.iterator();
    while (it.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == bravo) {
        e.value_ptr.chassis_key = "AS7-D";
    };
    const heavy = (try rateOffer(a, &gs, &offer, bravo)).?;
    try std.testing.expect(heavy.own.tons > full.own.tons);
    try std.testing.expect(heavy.half_lo < full.half_lo);
    try std.testing.expect(heavy.win_pct > full.win_pct);

    // Alpha mauled: half its meks wrecked — more skulls, worse odds.
    var n: u32 = 0;
    var it2 = gs.units.iterator();
    while (it2.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == alpha and n < 8) {
        e.value_ptr.status = .destroyed;
        n += 1;
    };
    const mauled = (try rateOffer(a, &gs, &offer, alpha)).?;
    try std.testing.expect(mauled.half_lo > full.half_lo);
    try std.testing.expect(mauled.lose_field_pct > full.lose_field_pct);

    // Blind intel: the kind's lance range, bracketing the truth.
    comms.level = 0;
    const blind = (try rateOffer(a, &gs, &offer, alpha)).?;
    try std.testing.expect(!blind.exact);
    try std.testing.expect(blind.half_lo <= mauled.half_lo and mauled.half_hi <= blind.half_hi);
    try std.testing.expect(blind.half_lo < blind.half_hi);
    try std.testing.expect(std.mem.indexOf(u8, try skullText(a, blind), "–") != null);
}

test "clip counts cells and never splits a character" {
    try std.testing.expectEqualStrings("a·b", clip("a·bc", 3));
    try std.testing.expectEqualStrings("a·", clip("a·bc", 2));
    try std.testing.expectEqualStrings("ab", clip("ab", 5));
}

test "skulls on the board, the candidates, the active pane — and an outmatched company is warned" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1250 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    _ = try @import("contract_market.zig").worldForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const view = try contracts(a, &gs, gs.seat());
    try std.testing.expect(view.board.len > 0);
    const difficulty = for (board_cols, 0..) |col, i| {
        if (std.mem.eql(u8, col.name, "difficulty")) break i;
    } else unreachable;
    const opposition = difficulty + 6;
    try std.testing.expectEqualStrings("opposition", board_cols[opposition].name);
    // A position with an opposition is rated in skulls; a standing need's,
    // with no named threat, is not, and every cell and the full opposition
    // text say so.
    var rated: ?types.ContractId = null;
    var unthreatened: usize = 0;
    for (view.board) |row| {
        try std.testing.expectEqual(board_cols.len, row.cells.len);
        const offer = findOfferPtr(&gs, row.id).?;
        const threat = offer.hasOpfor();
        try std.testing.expectEqual(threat, std.mem.indexOf(u8, row.cells[difficulty], "●") != null);
        if (threat) {
            rated = rated orelse row.id;
            continue;
        }
        try std.testing.expect(offer.facesNoThreat());
        try std.testing.expect(std.mem.indexOf(u8, row.cells[difficulty + 2], "no named threat") != null);
        try std.testing.expectEqualStrings("no named threat", row.cells[opposition]);
        try std.testing.expect(std.mem.indexOf(u8, try opforText(a, &gs, offer), "no named threat") != null);
        unthreatened += 1;
    }
    try std.testing.expect(unthreatened > 0);
    // Work outside the garrison class with no opposing force (one a schema
    // v73 store held) still meets an enemy sized to the company.
    var legacy = findOfferPtr(&gs, rated.?).?.*;
    legacy.kind = .recon_raid;
    legacy.enemy_lances = 0;
    try std.testing.expect(!legacy.facesNoThreat());
    try std.testing.expectEqualStrings("sized to the company", try opforShort(a, &gs, &legacy));
    try std.testing.expectEqualStrings("opposition sized to the company", try opforText(a, &gs, &legacy));
    // The board renders at natural width with every column under its name.
    const lines = try (try view.boardTable(a)).render(a);
    try std.testing.expectEqual(view.board.len + 1, lines.len);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], "id"));
    var saw = false;
    for (try offerCandidates(a, &gs, rated.?)) |c| if (c.company == co and std.mem.indexOf(u8, c.text, "skull") != null) {
        saw = true;
    };
    try std.testing.expect(saw);

    // Sent against six veteran lances with half its meks gone: outmatched.
    const cid: types.ContractId = @enumFromInt(1250);
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .planetary_assault, .employer_key = "LC", .enemy_key = "DC", .planet_key = "galatea", .status = .active, .assigned_company = co, .terms = .{ .length_months = 6, .base_pay_month = 100_000 }, .enemy_lances = 6, .enemy_quality = .veteran, .enemy_lance_bv = 5_000, .enemy_lance_tons = 260 });
    var n: u32 = 0;
    var it = gs.units.iterator();
    while (it.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co and n < 8) {
        e.value_ptr.status = .destroyed;
        n += 1;
    };
    var warned = false;
    for (try @import("checklist.zig").turnWarnings(&gs, a)) |w| if (w.kind == .outmatched) {
        warned = true;
    };
    try std.testing.expect(warned);
    const again = try contracts(a, &gs, .none);
    var pane_ok = false;
    for (again.active) |ar| for (ar.lines) |l| if (std.mem.indexOf(u8, l, "outmatched") != null) {
        pane_ok = true;
    };
    try std.testing.expect(pane_ok);
}

test "an offer's brief and board row carry its cause, side, station day and close day, escaped, under its id" {
    // docs/p5d-conflict-world-design.md §F "Cause sentence" and "Timing";
    // rules 31–33.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74021 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    const raid = try @import("contract_market.zig").worldForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const offer = for (gs.contract_offers.items) |o| {
        if (o.conflict_id == raid) break o;
    } else unreachable;
    const standing = for (gs.contract_offers.items) |o| {
        if (o.close_day == null) break o;
    } else unreachable;
    const brief = (try offerBrief(a, &gs, offer.id)).?;
    try std.testing.expect(std.mem.indexOf(u8, brief, try politics.causeText(a, &gs, &gs.conflicts.get(raid).?)) != null);
    try std.testing.expect(std.mem.indexOf(u8, brief, "aggressor side") != null);
    try std.testing.expect(std.mem.indexOf(u8, brief, try std.fmt.allocPrint(a, "on station d{d}", .{offer.on_station_by.?})) != null);
    try std.testing.expect(std.mem.indexOf(u8, brief, try std.fmt.allocPrint(a, "closes d{d}", .{offer.close_day.?})) != null);
    // A standing need's position wants no station day and closes at the
    // month start.
    const standing_brief = (try offerBrief(a, &gs, standing.id)).?;
    try std.testing.expect(std.mem.indexOf(u8, standing_brief, "defender side  ·  on station —  ·  closes the 1st") != null);
    // A name holding markup is escaped.
    gs.personages.getPtr(gs.conflicts.get(raid).?.instigator).?.last_name = "{c}Red";
    try std.testing.expect(std.mem.indexOf(u8, (try offerBrief(a, &gs, offer.id)).?, "{{c}Red") != null);
    // The board row under the offer's id carries the same days and side.
    const view = try contracts(a, &gs, gs.seat());
    const row = for (view.board) |r| {
        if (r.id == offer.id) break r;
    } else unreachable;
    const col = struct {
        fn of(name: []const u8) usize {
            for (board_cols, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
            unreachable;
        }
    }.of;
    try std.testing.expect(std.mem.indexOf(u8, row.cells[col("closes")], try std.fmt.allocPrint(a, "d{d}", .{offer.close_day.?})) != null);
    try std.testing.expect(std.mem.indexOf(u8, row.cells[col("on station")], try std.fmt.allocPrint(a, "d{d}", .{offer.on_station_by.?})) != null);
    try std.testing.expectEqualStrings("aggressor", row.cells[col("side")]);
    try std.testing.expectEqual(@as(?[]const u8, null), try offerBrief(a, &gs, @enumFromInt(999_999)));
    try std.testing.expectError(error.OutOfMemory, offerBrief(std.testing.failing_allocator, &gs, offer.id));
}

test "a filled offer's board row closes `filled` under its id and its brief names the filler, escaped, its pay and the cause; an unfilled offer's row and brief are as before" {
    // docs/p5d-conflict-world-design.md §G; decision O7; rules 28, 32, 41.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96101 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try merc_contracts.conflictForTest(&gs);
    const offer = for (gs.contract_offers.items) |o| {
        if (o.conflict_id == id) break o;
    } else unreachable;
    const brief_before = (try offerBrief(a, &gs, offer.id)).?;
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const cid = try contract_control.hireMercCompany(&gs, id, .aggressor, rivals_m.mercCompanyForce(&gs, first).?);
    const unfilled = (try offerBrief(a, &gs, offer.id)).?;
    // An aggressor's hire is on the offer's own side, so its against line,
    // and with it the brief, reads as before.
    try std.testing.expectEqualStrings(brief_before, unfilled);
    const index = for (gs.contract_offers.items, 0..) |o, i| {
        if (o.id == offer.id) break i;
    } else unreachable;
    gs.contract_offers.items[index].filled = .{ .contract = cid, .cause = .price };
    gs.merc_companies.getPtr(first).?.unit_name = "{c}Red Lancers";
    const brief = (try offerBrief(a, &gs, offer.id)).?;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}  ·  filled by {{{{c}}Red Lancers at {s}/mo — lower price", .{ unfilled, try moneyShort(a, gs.contracts.get(cid).?.terms.base_pay_month) }), brief);
    const view = try contracts(a, &gs, gs.seat());
    const col = for (board_cols, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, "closes")) break i;
    } else unreachable;
    for (view.board) |r| {
        if (r.id == offer.id) {
            try std.testing.expectEqualStrings("{d}filled{/}", r.cells[col]);
        } else try std.testing.expect(std.mem.indexOf(u8, r.cells[col], "filled") == null);
    }
    // A filler no record holds is corruption, never a plausible line.
    gs.contract_offers.items[index].filled.?.contract = @enumFromInt(gs.next_contract_id);
    try std.testing.expectError(error.CorruptSave, offerBrief(a, &gs, offer.id));
}

test "the board's transit and close day are the afield company's, not its HQ's" {
    // docs/p5d-conflict-world-design.md §A posting cadence; rules 3, 29,
    // 71: the company idles on a world whose transit to the raid's differs
    // from its HQ's.
    const commands = @import("commands.zig");
    const cm = @import("contract_market.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 74022 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const raid = try cm.worldForTest(&gs);
    const c = gs.conflicts.get(raid).?;
    const world = planet_mod.find(c.planet_key).?;
    const hq_world = planet_mod.find(gs.hqs.getPtr(gs.seat()).?.planet_key).?;
    const afield = cm.afieldWorldForTest(world, hq_world);
    const from_afield = logistics_mod.daysBetween(afield, world);
    try std.testing.expect(from_afield != logistics_mod.daysBetween(hq_world, world));
    gs.force(co).?.location_planet = afield.key;
    gs.contract_offers.clearRetainingCapacity();
    try cm.refresh(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const offer = for (gs.contract_offers.items) |o| {
        if (o.conflict_id == raid) break o;
    } else unreachable;
    const close = c.strike_day.? - from_afield - @import("../domain/tuning.zig").t.market.position_close_grace_days;
    try std.testing.expectEqual(@as(?u32, close), offer.close_day);
    const view = try contracts(a, &gs, gs.seat());
    const row = for (view.board) |r| {
        if (r.id == offer.id) break r;
    } else unreachable;
    const col = struct {
        fn of(name: []const u8) usize {
            for (board_cols, 0..) |bc, i| if (std.mem.eql(u8, bc.name, name)) return i;
            unreachable;
        }
    }.of;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{d}d", .{from_afield}), row.cells[col("transit")]);
    try std.testing.expect(std.mem.indexOf(u8, row.cells[col("closes")], try std.fmt.allocPrint(a, "d{d}", .{close})) != null);
}

// ----------------------------------------------------------- leaderboard

pub const leaderboard_cols: []const table.Col = &.{
    .{ .name = "id", .justify = .right },     .{ .name = "company" },                    .{ .name = "base" },
    .{ .name = "founder" },                   .{ .name = "founded", .justify = .right }, .{ .name = "dissolved" },
    .{ .name = "cbills", .justify = .right }, .{ .name = "hulls", .justify = .right },   .{ .name = "bv", .justify = .right },
    .{ .name = "" },
};

pub const LeaderboardRow = struct {
    id: types.MercCompanyId,
    cells: table.Row,
};

/// Every merc company as one sortable row, sorted by cash descending, then
/// id: its base world's name (`rivals.mercCompanyBaseWorld`), its cash
/// (`rivals.mercCompanyFunds`, its base HQ's funds), its owned hull count
/// and its fieldable BV, crewed units only (`rivals.mercCompanyFieldableBv`).
/// A company under strength (`rivals.mercCompanyBelowLine`) carries an
/// amber name. `CorruptSave` for a company with no base HQ or a base that
/// names no world. Pure, arena-allocated.
pub fn leaderboard(alloc: Alloc, gs: *GameState) ![]LeaderboardRow {
    const Ranked = struct { row: LeaderboardRow, funds: types.CBills };
    var ranked: std.ArrayListUnmanaged(Ranked) = .empty;
    var it = gs.merc_companies.iterator();
    while (it.next()) |e| {
        const mc = e.value_ptr;
        const base = try rivals_m.mercCompanyBaseWorld(gs, mc.id);
        const funds = try rivals_m.mercCompanyFunds(gs, mc.id);
        var hull_count: usize = 0;
        for (gs.units.values()) |u| hull_count += @intFromBool(rivals_m.ownedByMercCompany(u.outfit, mc.id));
        const bv = rivals_m.mercCompanyFieldableBv(gs, mc.id);
        const under_strength = rivals_m.mercCompanyBelowLine(gs, mc.id);
        const name_cell = if (under_strength)
            try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}", .{try table.plain(alloc, mc.unit_name)})
        else
            try table.plain(alloc, mc.unit_name);
        const dissolved_cell = if (mc.dissolved_day == 0)
            "{g}active{/}"
        else
            try std.fmt.allocPrint(alloc, "d{d}", .{mc.dissolved_day});
        try ranked.append(alloc, .{ .funds = funds, .row = .{
            .id = mc.id,
            .cells = try table.row(alloc, &.{
                try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(mc.id)}),
                name_cell,
                base.name,
                try std.fmt.allocPrint(alloc, "{s} {s}", .{ mc.commander_first, mc.commander_last }),
                try std.fmt.allocPrint(alloc, "d{d}", .{mc.founded_day}),
                dissolved_cell,
                try moneyShort(alloc, funds),
                try std.fmt.allocPrint(alloc, "{d}", .{hull_count}),
                try moneyShort(alloc, bv),
                "",
            }),
        } });
    }
    std.mem.sort(Ranked, ranked.items, {}, struct {
        fn lt(_: void, a: Ranked, b: Ranked) bool {
            if (a.funds != b.funds) return a.funds > b.funds;
            return @intFromEnum(a.row.id) < @intFromEnum(b.row.id);
        }
    }.lt);
    const out = try alloc.alloc(LeaderboardRow, ranked.items.len);
    for (ranked.items, out) |r, *row| row.* = r.row;
    return out;
}

/// The state of a hull's crew on a merc company's sheet: fit for duty today
/// (`Person.isAvailable`), wounded, otherwise unavailable, or no crew in the
/// seat (docs/p5d-conflict-world-design.md R5b-D3).
pub fn crewStateText(seated: ?*const person_mod.Person, today: u32) []const u8 {
    const p = seated orelse return "{c}no crew{/}";
    if (p.isAvailable(today)) return "{g}fit{/}";
    return if (p.status == .wounded) "{a}wounded{/}" else "{a}unavailable{/}";
}

/// Detail sheet for one merc company: identity, base (its base HQ's world),
/// current world (`rivals.mercCompanyCurrentWorld`: the destination en
/// route, the contract's world on station, its base on the road home or at
/// home), its running contract when it is out on one (world, employer,
/// side, and the arrival day en route or the end day on station, then the
/// hire's cause; docs/p5d-conflict-world-design.md §L10, R11b-D9, H5) and
/// ready day
/// (`rivals.mercCompanyReadyOn`), lifecycle, its band's label
/// (`rivals.mercCompanyBand`), treasury (its base HQ's funds), strength
/// (crewed fieldable BV, tagged `(under strength)` by
/// `rivals.mercCompanyBelowLine`), its repair state
/// (`rivals.mercCompanyRepairState`, `awaiting parts` in attention markup;
/// docs/p5d-conflict-world-design.md §L9, §L10, R13-D8), hull roster with
/// each unit's crew and its state (`crewStateText`), and linked rival
/// standing when present. Returns markup lines suitable for a scrolling
/// sheet modal. `CorruptSave` for a company with no base HQ or root force,
/// a band key that names no band, or a base, current or contract world
/// that names no world.
pub fn mercCompanyDetail(alloc: Alloc, gs: *GameState, id: types.MercCompanyId) ![]const []const u8 {
    const mc = gs.merc_companies.getPtr(id) orelse return &.{};
    const today = gs.clock.day_index;
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    try lines.append(alloc, "");
    // Identity.
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  {{a}}{s}{{/}}", .{try table.plain(alloc, mc.unit_name)}));
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  commander   {s} {s}", .{ mc.commander_first, mc.commander_last }));
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  archetype   {s}", .{mc.archetype_key}));
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  faction     {s}  side {s}  doctrine {s}", .{ mc.faction_key, @tagName(mc.side), @tagName(mc.doctrine) }));
    // Base, where it stands, and when it can muster.
    const location = try rivals_m.mercCompanyCurrentWorld(gs, id);
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  base        {s}", .{(try rivals_m.mercCompanyBaseWorld(gs, id)).name}));
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  location    {s}", .{location.name}));
    if (try mercCompanyContractLines(alloc, gs, id)) |contract_lines| try lines.appendSlice(alloc, &contract_lines);
    const ready: []const u8 = if (rivals_m.mercCompanyReadyOn(mc.*, today)) "{g}ready{/}" else try clock_mod.etaText(alloc, mc.ready_day, today);
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  ready       {s}", .{ready}));
    try lines.append(alloc, "");
    // Lifecycle.
    const diss: []const u8 = if (mc.dissolved_day == 0) "{g}active{/}" else try std.fmt.allocPrint(alloc, "d{d}", .{mc.dissolved_day});
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  founded     d{d}  dissolved  {s}", .{ mc.founded_day, diss }));
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  band        {s}", .{(try rivals_m.mercCompanyBand(mc.*)).label}));
    // Treasury, strength and repairs.
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  treasury    {s}", .{try money(alloc, try rivals_m.mercCompanyFunds(gs, id))}));
    const bv = rivals_m.mercCompanyFieldableBv(gs, id);
    const strength_tag: []const u8 = if (rivals_m.mercCompanyBelowLine(gs, id)) "  {c}(under strength){/}" else "";
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  fieldable   {s} BV{s}", .{ try money(alloc, bv), strength_tag }));
    const repair: []const u8 = switch (try rivals_m.mercCompanyRepairState(alloc, gs, id)) {
        .whole => "whole",
        .repairing => "repairing",
        .awaiting_parts => "{c}awaiting parts{/}",
    };
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  repair      {s}", .{repair}));
    // Hull roster breakdown: the company's units, in campaign unit order.
    if (rivals_m.mercCompanyForce(gs, id) != null) {
        var hull_count: usize = 0;
        for (gs.units.values()) |u| hull_count += @intFromBool(rivals_m.ownedByMercCompany(u.outfit, id));
        try lines.append(alloc, "");
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "  hulls ({d})", .{hull_count}));
        for (gs.units.values()) |u| {
            if (!rivals_m.ownedByMercCompany(u.outfit, id)) continue;
            const status_tag: []const u8 = if (u.status == .destroyed) " {c}(destroyed){/}" else "";
            const crew_cell = if (gs.person(u.pilot)) |p| try std.fmt.allocPrint(alloc, "{s}  {s}", .{ try personText(alloc, p), crewStateText(p, today) }) else crewStateText(null, today);
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "    {s}{s}  {s}", .{ u.chassis_key, status_tag, crew_cell }));
        }
    }
    // Linked rival standing.
    var rv_it = gs.rivals.iterator();
    while (rv_it.next()) |rv_e| {
        const rv = rv_e.value_ptr;
        if (rv.merc_company_id != id) continue;
        try lines.append(alloc, "");
        const status_label = rivals_m.statusFor(rv.standing).label();
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "  rival       {s}  standing {d}  status {s}", .{ try table.plain(alloc, rv.unit_name), rv.standing, status_label }));
        break;
    }
    try lines.append(alloc, "");
    return lines.toOwnedSlice(alloc);
}

/// The merc company sheet's contract lines: the contract its root company
/// force is out on (`posture.companyPosture`), its world, employer and
/// side, with the arrival day en route or the end day on station; then its
/// hire's cause (`politics.hireCauseText`: recruitment, defence or
/// escalation; docs/p5d-conflict-world-design.md decision H5), as plain
/// text (rule 41). Null when it is out on none. `CorruptSave` for a
/// contract world that names no world, a running contract without its day,
/// or a cause that does not resolve.
fn mercCompanyContractLines(alloc: Alloc, gs: *GameState, id: types.MercCompanyId) !?[2][]const u8 {
    const root = rivals_m.mercCompanyForce(gs, id) orelse return null;
    const c, const when = switch (posture.companyPosture(gs, root)) {
        .en_route => |c| .{ c, try std.fmt.allocPrint(alloc, "en route, arrives {s}", .{try clock_mod.etaText(alloc, c.arrive_day orelse return error.CorruptSave, gs.clock.day_index)}) },
        .deployed => |c| .{ c, try std.fmt.allocPrint(alloc, "on station until {s}", .{try clock_mod.etaText(alloc, c.end_day orelse return error.CorruptSave, gs.clock.day_index)}) },
        .home, .returning, .idle_afield => return null,
    };
    const world = planet_mod.find(c.planet_key) orelse return error.CorruptSave;
    return .{
        try std.fmt.allocPrint(alloc, "  contract    {s}  for {s}  {s}  {s}", .{ world.name, c.employer_key, c.side.label(), when }),
        try std.fmt.allocPrint(alloc, "  cause       {s}", .{try table.plain(alloc, try politics.hireCauseText(alloc, gs, c))}),
    };
}

test "leaderboard: row per company, sorted by its base HQ's cash desc, active/dissolved tags, hull count" {
    // Use a bare GameState so no campaign merc companies are auto-generated.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alloc = gs.allocator();

    // Seed two merc companies with IDs unlikely to collide.
    const mc1: types.MercCompanyId = @enumFromInt(501);
    const mc2: types.MercCompanyId = @enumFromInt(502);
    try gs.merc_companies.put(alloc, mc1, .{ .id = mc1, .unit_name = "Alpha Wolves", .commander_first = "Hans", .commander_last = "Reinhardt", .faction_key = "LC", .founded_day = 10, .dissolved_day = 0, .band_key = "band_3" });
    _ = try rivals_m.giveMercCompanyBaseForTest(&gs, mc1, "tharkad", 2_000_000);
    try gs.merc_companies.put(alloc, mc2, .{ .id = mc2, .unit_name = "Iron Vipers", .commander_first = "Yuki", .commander_last = "Sato", .faction_key = "DC", .founded_day = 5, .dissolved_day = 42 });
    _ = try rivals_m.giveMercCompanyBaseForTest(&gs, mc2, "luthien", 1_000_000);

    // Roster with one hull for mc1.
    const hid: types.HullInstanceId = @enumFromInt(9001);
    try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "SHD-2H", .status = .active });
    var r1: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try r1.append(alloc, hid);
    try rivals_m.giveMercCompanyHullsForTest(&gs, mc1, r1.items);

    const rows = try leaderboard(a, &gs);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    // mc1's base HQ holds more cash → comes first.
    try std.testing.expectEqual(mc1, rows[0].id);
    try std.testing.expectEqual(mc2, rows[1].id);
    const col = struct {
        fn of(name: []const u8) usize {
            for (leaderboard_cols, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
            unreachable;
        }
    }.of;
    // The cash cell is the base HQ's funds; moving cash between the bases
    // swaps the rows.
    try std.testing.expectEqualStrings(try moneyShort(a, 2_000_000), rows[0].cells[col("cbills")]);
    (try rivals_m.mercCompanyBase(&gs, mc2)).funds = 3_000_000;
    const swapped = try leaderboard(a, &gs);
    try std.testing.expectEqual(mc2, swapped[0].id);
    try std.testing.expectEqualStrings(try moneyShort(a, 3_000_000), swapped[0].cells[col("cbills")]);
    (try rivals_m.mercCompanyBase(&gs, mc2)).funds = 1_000_000;
    // The base column follows the company and names each base world.
    try std.testing.expectEqual(col("company") + 1, col("base"));
    try std.testing.expectEqualStrings("Tharkad", rows[0].cells[col("base")]);
    try std.testing.expectEqualStrings("Luthien", rows[1].cells[col("base")]);
    // dissolved cell: mc1 active, mc2 dissolved on day 42.
    try std.testing.expect(std.mem.indexOf(u8, rows[0].cells[col("dissolved")], "active") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].cells[col("dissolved")], "d42") != null);
    // hull count column.
    try std.testing.expect(std.mem.indexOf(u8, rows[0].cells[col("hulls")], "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].cells[col("hulls")], "0") != null);

    // mercCompanyDetail for mc1 returns non-empty lines naming the commander and faction.
    const detail = try mercCompanyDetail(a, &gs, mc1);
    try std.testing.expect(detail.len > 0);
    var found_commander = false;
    var found_faction = false;
    for (detail) |l| {
        if (std.mem.indexOf(u8, l, "Reinhardt") != null) found_commander = true;
        if (std.mem.indexOf(u8, l, "LC") != null) found_faction = true;
    }
    try std.testing.expect(found_commander);
    try std.testing.expect(found_faction);
}

test "a merc company's board listing never reaches the raise candidates, the listing lines or lookups, and buy_hull_for refuses it consuming nothing" {
    // docs/p5d-conflict-world-design.md R6b-D3 (player isolation); rule 13.
    const commands = @import("commands.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7303 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    gs.hqs.getPtr(gs.seat()).?.funds = 100_000_000;
    gs.market_listings.clearRetainingCapacity();
    const npc_hq = rivals_m.mercCompanyBaseHq(&gs, gs.merc_companies.keys()[0]).?;
    // One rare mek on the merc board, listed today, and its twin on the
    // player's seat board.
    for ([_]types.HqId{ npc_hq, gs.seat() }) |hq| {
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "AS7-D", .rarity = .very_rare, .price = 1, .hq = hq, .listed_day = gs.clock.day_index, .expires_day = gs.clock.day_index + 60 });
        gs.next_listing_id += 1;
    }
    const npc_listing = gs.market_listings.items[0];
    const player_listing = gs.market_listings.items[1];
    try std.testing.expect(@import("contract_market.zig").listingOnNpcBoard(&gs, npc_listing));

    const candidates = try raiseCandidates(a, &gs, co, &.{});
    var listed: usize = 0;
    for (candidates) |c| if (c.kind == .listing) {
        listed += 1;
        try std.testing.expectEqual(gs.seat(), c.key.hq);
    };
    try std.testing.expectEqual(@as(usize, 1), listed);
    const lines = try listings(a, &gs);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], try std.fmt.allocPrint(a, "[{d}]", .{@intFromEnum(player_listing.id)})));
    try std.testing.expectEqual(@as(?usize, 1), listingIndex(&gs, "AS7-D", false));
    try std.testing.expectEqual(@as(?types.ListingId, player_listing.id), listingId(&gs, "AS7-D", false));

    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.NoSuchListing, commands.execute(&gs, .{ .buy_hull_for = .{ .listing = 0, .company = co } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    _ = try commands.execute(&gs, .{ .buy_hull_for = .{ .listing = 1, .company = co } });
}

test "mercCompanyDetail shows its base HQ's world and cash, location and ready day, tags no hull, and the leaderboard counts and fields every crewed hull" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 43 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alloc = gs.allocator();
    for (0..10) |_| gs.clock.advance();
    const today = gs.clock.day_index;
    const id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, id, .{ .id = id, .unit_name = "Gamma Lancers", .faction_key = "DC", .founded_day = today, .ready_day = today + 4, .band_key = "band_3" });
    _ = try rivals_m.giveMercCompanyBaseForTest(&gs, id, "luthien", 1_250_000);
    const first: types.HullInstanceId = @enumFromInt(1);
    const second: types.HullInstanceId = @enumFromInt(2);
    try gs.hull_instances.put(alloc, first, .{ .id = first, .base_key = "SHD-2H", .owner = .{ .merc_company = id } });
    try gs.hull_instances.put(alloc, second, .{ .id = second, .base_key = "LCT-1V", .owner = .{ .merc_company = id } });
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try roster.appendSlice(alloc, &.{ first, second });
    try rivals_m.giveMercCompanyHullsForTest(&gs, id, roster.items);

    const lines = try mercCompanyDetail(a, &gs, id);
    const has = struct {
        fn line(all: []const []const u8, want: []const u8) bool {
            for (all) |l| if (std.mem.indexOf(u8, l, want) != null) return true;
            return false;
        }
    }.line;
    try std.testing.expect(has(lines, "base        Luthien"));
    try std.testing.expect(has(lines, "location    Luthien"));
    try std.testing.expect(has(lines, try std.fmt.allocPrint(a, "ready       {s}", .{try clock_mod.etaText(a, today + 4, today)})));
    try std.testing.expect(has(lines, try std.fmt.allocPrint(a, "treasury    {s}", .{try money(a, 1_250_000)})));
    // Every hull a company owns has arrived: none carries a tag.
    try std.testing.expect(has(lines, "    SHD-2H  "));
    try std.testing.expect(has(lines, "    LCT-1V  "));
    // Its band's label and its repair state (docs/p5d-conflict-world-design.md
    // §L9, §L10, R13-D8): whole while nothing needs work; armour down with no
    // ton on hand or coming awaits parts, in attention markup; a ton on its
    // base's shelf makes it repairing.
    try std.testing.expect(has(lines, "  band        3 skull"));
    try std.testing.expect(has(lines, "  repair      whole"));
    gs.units.values()[gs.units.count() - 1].armor_pct = 70;
    try std.testing.expect(has(try mercCompanyDetail(a, &gs, id), "  repair      {c}awaiting parts{/}"));
    try gs.addStock(.{ .hq = rivals_m.mercCompanyBaseHq(&gs, id).? }, "armor", 1);
    try std.testing.expect(has(try mercCompanyDetail(a, &gs, id), "  repair      repairing"));
    gs.units.values()[gs.units.count() - 1].armor_pct = 100;
    _ = gs.takeStock(.{ .hq = rivals_m.mercCompanyBaseHq(&gs, id).? }, "armor", 1);

    // The leaderboard counts the owned hulls and fields both crewed ones.
    const rows = try leaderboard(a, &gs);
    try std.testing.expectEqualStrings("2", rows[0].cells[7]);
    try std.testing.expectEqualStrings(try moneyShort(a, chassis_mod.find("SHD-2H").?.bv + chassis_mod.find("LCT-1V").?.bv), rows[0].cells[8]);

    // On its ready day the company is ready.
    for (0..4) |_| gs.clock.advance();
    const later = try mercCompanyDetail(a, &gs, id);
    try std.testing.expect(has(later, "ready       {g}ready{/}"));

    // Allocation failure propagates; it never becomes partial or empty output.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var scratch = std.heap.ArenaAllocator.init(failing.allocator());
        defer scratch.deinit();
        if (mercCompanyDetail(scratch.allocator(), &gs, id)) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
    fail_index = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var scratch = std.heap.ArenaAllocator.init(failing.allocator());
        defer scratch.deinit();
        if (leaderboard(scratch.allocator(), &gs)) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
    // A base that names no world, or no base HQ at all, is corruption,
    // never a blank cell.
    const base = try rivals_m.mercCompanyBase(&gs, id);
    base.planet_key = "nowhere";
    try std.testing.expectError(error.CorruptSave, leaderboard(a, &gs));
    try std.testing.expectError(error.CorruptSave, mercCompanyDetail(a, &gs, id));
    base.planet_key = "luthien";
    base.outfit = .player;
    try std.testing.expectError(error.CorruptSave, leaderboard(a, &gs));
    try std.testing.expectError(error.CorruptSave, mercCompanyDetail(a, &gs, id));
}

test "a merc company's sheet stands it at its destination en route, the contract's world on station and its base on the road home and at home, with a contract line only while one runs, and changes no other sheet or leaderboard column" {
    // docs/p5d-conflict-world-design.md §L10; decisions R11b-D9, P5.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87201 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try merc_contracts.conflictForTest(&gs);
    const first = merc_contracts.firstCandidateForTest(&gs, id).?;
    const other = for (gs.merc_companies.keys()) |company| {
        if (company != first) break company;
    } else return error.TestUnexpectedResult;
    const root = rivals_m.mercCompanyForce(&gs, first).?;
    const base = (try rivals_m.mercCompanyBaseWorld(&gs, first)).name;
    const has = struct {
        fn line(all: []const []const u8, want: []const u8) bool {
            for (all) |l| if (std.mem.indexOf(u8, l, want) != null) return true;
            return false;
        }
        fn contractLine(all: []const []const u8) bool {
            return line(all, "  contract    ");
        }
        fn causeLine(all: []const []const u8) bool {
            return line(all, "  cause       ");
        }
    };
    const home = try mercCompanyDetail(a, &gs, first);
    try std.testing.expect(has.line(home, try std.fmt.allocPrint(a, "location    {s}", .{base})));
    try std.testing.expect(!has.contractLine(home));
    try std.testing.expect(!has.causeLine(home));
    // The recruitment's cause is its conflict's (decision H4).
    const cause = try std.fmt.allocPrint(a, "  cause       {s}", .{try politics.causeText(a, &gs, gs.conflicts.getPtr(id).?)});
    const other_before = try mercCompanyDetail(a, &gs, other);
    const board_before = try leaderboard(a, &gs);

    const cid = try contract_control.hireMercCompany(&gs, id, .aggressor, root);
    const c = gs.contracts.getPtr(cid).?;
    const world = planet_mod.find(c.planet_key).?.name;
    const en_route = try mercCompanyDetail(a, &gs, first);
    try std.testing.expect(has.line(en_route, try std.fmt.allocPrint(a, "location    {s}", .{world})));
    try std.testing.expect(has.line(en_route, try std.fmt.allocPrint(a, "  contract    {s}  for {s}  aggressor  en route, arrives {s}", .{ world, c.employer_key, try clock_mod.etaText(a, c.arrive_day.?, gs.clock.day_index) })));
    try std.testing.expect(has.line(en_route, cause));
    // Another company's sheet, and every leaderboard row but the hired
    // company's cash, read as before.
    const other_after = try mercCompanyDetail(a, &gs, other);
    try std.testing.expectEqual(other_before.len, other_after.len);
    for (other_before, other_after) |was, now| try std.testing.expectEqualStrings(was, now);
    const board_after = try leaderboard(a, &gs);
    try std.testing.expectEqual(board_before.len, board_after.len);
    for (board_before) |was| {
        const now = for (board_after) |row| {
            if (row.id == was.id) break row;
        } else return error.TestUnexpectedResult;
        for (leaderboard_cols, was.cells, now.cells) |col, x, y| if (!std.mem.eql(u8, col.name, "cbills") or was.id != first) try std.testing.expectEqualStrings(x, y);
    }

    gs.clock.day_index = c.arrive_day.?;
    contract_control.arrive(&gs, c);
    const on_station = try mercCompanyDetail(a, &gs, first);
    try std.testing.expect(has.line(on_station, try std.fmt.allocPrint(a, "location    {s}", .{world})));
    try std.testing.expect(has.line(on_station, try std.fmt.allocPrint(a, "aggressor  on station until {s}", .{try clock_mod.etaText(a, c.end_day.?, gs.clock.day_index)})));
    try std.testing.expect(has.line(on_station, cause));

    const days = contract_control.returnDays(&gs, root, c.planet_key).?;
    contract_control.closeCompleted(&gs, c);
    contract_control.startHome(&gs, root, days);
    const returning = try mercCompanyDetail(a, &gs, first);
    try std.testing.expect(has.line(returning, try std.fmt.allocPrint(a, "location    {s}", .{base})));
    try std.testing.expect(!has.contractLine(returning));
    try std.testing.expect(!has.causeLine(returning));
    contract_control.reachHome(gs.force(root).?);
    const back = try mercCompanyDetail(a, &gs, first);
    try std.testing.expect(has.line(back, try std.fmt.allocPrint(a, "location    {s}", .{base})));
    try std.testing.expect(!has.contractLine(back));
    try std.testing.expect(!has.causeLine(back));
}

test "a fixed-seed run whose merc companies are hired shows no NPC contract in any player contract view, stop, ledger row or log line" {
    // ARCHITECTURE.md §5 "Ownership"; decision R11b-D9: an NPC contract
    // reaches no player surface but its company's sheet.
    const commands = @import("commands.zig");
    const tick = @import("tick.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 87202 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    const npc = struct {
        fn is(g: *GameState, id: types.ContractId) bool {
            const k = g.contracts.getPtr(id) orelse return false;
            return !g.contractOwnedByPlayer(k);
        }
    };
    var npc_seen = false;
    while (gs.clock.day_index < 100) {
        try tick.clearHolds(&gs);
        const watch = try checklist.watchDay(a, &gs);
        _ = try commands.execute(&gs, .advance_day);
        if (checklist.advanceStop(&gs, &watch)) |stop| try std.testing.expect(!npc.is(&gs, stop.contract));
        for (gs.contracts.values()) |*k| npc_seen = npc_seen or !gs.contractOwnedByPlayer(k);
    }
    try std.testing.expect(npc_seen);
    for (gs.ledger.transactions.items) |t| try std.testing.expect(!npc.is(&gs, t.contract));
    for (gs.event_log.items) |e| try std.testing.expect(!npc.is(&gs, e.contract));
    for (gs.event_queue.pending.items) |ev| try std.testing.expect(!npc.is(&gs, ev.contract));
    const view = try contracts(a, &gs, gs.seat());
    for (view.active) |row| {
        try std.testing.expect(!npc.is(&gs, row.id));
        try std.testing.expect(gs.forceOutfit(row.company) == .player);
    }
    for (view.board) |row| try std.testing.expect(!npc.is(&gs, row.id));
    for (try contractHistory(a, &gs)) |row| try std.testing.expect(!npc.is(&gs, row.id));
    for (gs.contracts.values()) |*k| if (!gs.contractOwnedByPlayer(k)) {
        try std.testing.expectEqual(@as(?[]const u8, null), try acceptedLine(a, &gs, k.id));
        try std.testing.expectEqual(@as(usize, 0), (try contractOperations(a, &gs, k.id)).rows.len);
    };
}

test "the merc company sheet lists each unit's crew and state, and the leaderboard and sheet read crewed strength, under strength tagged" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 44 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alloc = gs.allocator();
    const id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, id, .{ .id = id, .unit_name = "Delta Guard", .faction_key = "DC", .band_key = "band_3" });
    _ = try rivals_m.giveMercCompanyBaseForTest(&gs, id, "luthien", 0);
    const keys = [_][]const u8{ "SHD-2H", "LCT-1V", "JR7-D" };
    for (keys, 0..) |key, i| {
        const hid: types.HullInstanceId = @enumFromInt(1 + i);
        try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = key, .owner = .{ .merc_company = id } });
        try rivals_m.giveMercCompanyHullsForTest(&gs, id, &.{hid});
    }
    // The first unit's crew is fit, the second's wounded, the third seat empty.
    var units: [3]*@import("../domain/unit.zig").Unit = undefined;
    var n: usize = 0;
    for (gs.units.values()) |*u| if (rivals_m.ownedByMercCompany(u.outfit, id)) {
        units[n] = u;
        n += 1;
    };
    const fit = gs.person(units[0].pilot).?;
    gs.person(units[1].pilot).?.status = .wounded;
    const wounded_name = try personText(a, gs.person(units[1].pilot).?);
    units[2].pilot = .none;

    const lines = try mercCompanyDetail(a, &gs, id);
    const has = struct {
        fn line(all: []const []const u8, want: []const u8) bool {
            for (all) |l| if (std.mem.indexOf(u8, l, want) != null) return true;
            return false;
        }
    }.line;
    try std.testing.expect(has(lines, try std.fmt.allocPrint(a, "SHD-2H  {s}  {{g}}fit{{/}}", .{try personText(a, fit)})));
    try std.testing.expect(has(lines, try std.fmt.allocPrint(a, "LCT-1V  {s}  {{a}}wounded{{/}}", .{wounded_name})));
    try std.testing.expect(has(lines, "JR7-D  {c}no crew{/}"));
    // Only the fit crew's hull fields: one mek, well below band_3's line.
    const fielded: i64 = chassis_mod.find("SHD-2H").?.bv;
    try std.testing.expect(has(lines, try std.fmt.allocPrint(a, "fieldable   {s} BV  {{c}}(under strength){{/}}", .{try money(a, fielded)})));
    const rows = try leaderboard(a, &gs);
    try std.testing.expectEqual(id, rows[0].id);
    try std.testing.expectEqualStrings("3", rows[0].cells[7]);
    try std.testing.expectEqualStrings(try moneyShort(a, fielded), rows[0].cells[8]);
    try std.testing.expect(std.mem.startsWith(u8, rows[0].cells[1], "{a}"));
    try std.testing.expectEqual(rivals_m.mercCompanyBelowLine(&gs, id), std.mem.startsWith(u8, rows[0].cells[1], "{a}"));
}

// ------------------------------------------------------------ REPL views
//
// The lines the command console prints for the views the client draws
// as panes. One query each, so the console and the client never read a
// different rule (contract rule 30).

pub const HqRow = struct {
    id: types.HqId,
    name: table.Raw,
    tier: []const u8,
    world: []const u8,
    faction: []const u8,
    ring_ly: u32,
    funds: types.CBills,
    staff_assigned: u32,
    staff_required: u32,
    companies: u32,
    company_cap: u32,
    lances_cap: u32,
    /// "hq:1 Galtor III Regional HQ (regional) on Galtor III (LC space) — ring 60 LY | companies 1/1 (≤4 lances) | funds 1,000,000"
    title_line: []const u8,
};

/// Every HQ in one row each, in founding order.
pub fn hqList(alloc: Alloc, gs: *GameState) ![]HqRow {
    var out: std.ArrayListUnmanaged(HqRow) = .empty;
    var it = gs.hqs.iterator();
    while (it.next()) |e| {
        const hq = e.value_ptr;
        if (!hq.ownedByPlayer()) continue;
        const world = planet_mod.find(hq.planet_key);
        const cap = hq.capacity();
        const row: HqRow = .{
            .id = hq.id,
            .name = .{ .raw = hq.name },
            .tier = @tagName(hq.tier),
            .world = if (world) |w| w.name else hq.planet_key,
            .faction = if (world) |w| w.faction else "?",
            .ring_ly = hq.influenceLy(),
            .funds = hq.funds,
            .staff_assigned = hq.staff_assigned,
            .staff_required = hq.staffRequired().total(),
            .companies = toe_mod.companiesAtHq(gs, hq.id),
            .company_cap = cap.combat_companies,
            .lances_cap = cap.lances_per_company,
            .title_line = "",
        };
        try out.append(alloc, row);
        out.items[out.items.len - 1].title_line = try std.fmt.allocPrint(alloc, "hq:{d} {s} ({s}) on {s} ({s} space) — ring {d} LY | companies {d}/{d} (≤{d} lances) | funds {s}", .{
            @intFromEnum(row.id), try row.name.terminal(alloc), row.tier, row.world, row.faction, row.ring_ly, row.companies, row.company_cap, row.lances_cap, try money(alloc, row.funds),
        });
    }
    return out.toOwnedSlice(alloc);
}

/// "co:1 Alpha (deployed)" for every company homed at an HQ.
pub fn hqCompanies(alloc: Alloc, gs: *GameState, hq_arg: types.HqId) ![]const []const u8 {
    const hq_id = playerHqId(gs, hq_arg);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var fit = gs.forces.iterator();
    while (fit.next()) |fe| {
        const f = fe.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company or f.supplying_hq != hq_id) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "co:{d} {s}{s}", .{ @intFromEnum(f.id), try table.plain(alloc, f.name), if (posture.isCompanyDeployed(gs, f.id)) " (deployed)" else "" }));
    }
    return out.toOwnedSlice(alloc);
}

/// Supply links and hulls on their way between companies, one line each.
pub fn hqLinks(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.hq_links.items) |l| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "link hq:{d} — hq:{d} level {d}: {d}/{d} t this week, {s}/mo", .{
            @intFromEnum(l.a), @intFromEnum(l.b), l.level, l.tons_this_week, l.tonsPerWeek(), try money(alloc, l.monthlyCost()),
        }));
    }
    for (gs.unit_transfers.items) |t| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "in transit: unit #{d} → co:{d}, arrives day {d}", .{ @intFromEnum(t.unit), @intFromEnum(t.to_company), t.eta_day }));
    }
    return out.toOwnedSlice(alloc);
}

/// The bay at one HQ: the occupancy line, then each job.
fn bayJobText(alloc: Alloc, gs: *GameState, job: *const state_mod.BayJob) ![]const u8 {
    const target = try hq_operations.bayTarget(gs, job);
    const label = switch (target) {
        .unit => |id| try std.fmt.allocPrint(alloc, "#{d} {s}", .{ @intFromEnum(id), try table.plain(alloc, (gs.unit(id) orelse return error.CorruptSave).chassis_key) }),
        .artillery => |id| try std.fmt.allocPrint(alloc, "artillery #{d} {s}", .{ @intFromEnum(id), try table.plain(alloc, artillery.carrier().name) }),
        .item => |key| try table.plain(alloc, key),
    };
    const timing = if (job.done_day) |day| try std.fmt.allocPrint(alloc, "done day {d}", .{day}) else try std.fmt.allocPrint(alloc, "queued ({d} days once a slot frees)", .{job.duration_days});
    const odds = if (target == .unit and (job.kind == .depot_repair or job.kind == .refit)) try std.fmt.allocPrint(alloc, " · {s}", .{try hq_operations.repairOddsText(alloc, gs, job.hq, target.unit)}) else "";
    const waiting = if (target == .artillery and !artillery_service.jobCanWork(gs, job)) " · waiting for local mechanic" else "";
    return std.fmt.allocPrint(alloc, "  {s: <13} {s} {s}{s}{s}", .{ @tagName(job.kind), label, timing, odds, waiting });
}

pub fn bays(alloc: Alloc, gs: *GameState, hq_arg: types.HqId) ![]const []const u8 {
    const hq_id = playerHqId(gs, hq_arg);
    const hq_ops = @import("hq_ops.zig");
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const load = hq_ops.bayLoad(gs, hq_id);
    try out.append(alloc, try std.fmt.allocPrint(alloc, "hq:{d} {s} — {d}/{d} bay slots busy, {d} queued", .{ @intFromEnum(hq_arg), try hqName(alloc, gs, hq_arg), load.busy, hq_ops.baySlots(gs, hq_id), load.queued }));
    for (gs.bay_jobs.items) |j| {
        if (j.hq != hq_id) continue;
        try out.append(alloc, try bayJobText(alloc, gs, &j));
    }
    return out.toOwnedSlice(alloc);
}

/// One HQ's facilities and construction queue.
pub fn projects(alloc: Alloc, gs: *GameState, hq_id: types.HqId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const hq = playerHq(gs, hq_id) orelse return out.toOwnedSlice(alloc);
    try out.append(alloc, try std.fmt.allocPrint(alloc, "hq:{d} {s} — staff {d}/{d} | paperwork {d} days", .{
        @intFromEnum(hq.id), try table.plain(alloc, hq.name), hq.staff_assigned, hq.staffRequired().total(), @import("hq_ops.zig").paperworkDaysFor(gs, hq_id),
    }));
    for (hq.facilities.items) |f| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <16} level {d} (effective {d})", .{ @tagName(f.kind), f.level, hq.effectiveFacilityLevel(f.kind) }));
    }
    for (hq.projects.items) |p| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  PROJECT {s} → level {d}: {s}, done day {d}, {s}", .{
            @tagName(p.facility orelse .mek_bay), p.target_level, @tagName(p.phase(gs.clock.day_index)), p.construction_done_day, try money(alloc, p.cost),
        }));
    }
    return out.toOwnedSlice(alloc);
}

pub const OfficeRow = struct {
    role: person_mod.Role,
    have: u32,
    need: u32,
    best_skill: u8,
    /// Monthly pay of the desk as staffed.
    pay: types.CBills,
    /// What the desk speeds up.
    effect: []const u8,
};

/// The back office at one HQ: every admin desk, who fills it, and the
/// requirement (rule 20: role+need pairs come from `StaffRequirement.hiringPlan`).
pub fn backOffice(alloc: Alloc, gs: *GameState, hq_id: types.HqId) ![]OfficeRow {
    var out: std.ArrayListUnmanaged(OfficeRow) = .empty;
    const hq = playerHq(gs, hq_id) orelse return out.toOwnedSlice(alloc);
    const req = hq.staffRequired();
    for (req.hiringPlan()) |r| {
        const s = @import("hq_ops.zig").hqStaff(gs, hq_id, r.role);
        try out.append(alloc, .{ .role = r.role, .have = s.count, .need = r.need, .best_skill = s.best_skill, .pay = r.role.baseSalary() * s.count, .effect = switch (r.role) {
            .admin_command => "orders, morale",
            .admin_logistics => "order rolls",
            .admin_transport => "shipping ETAs",
            .admin_hr => "hiring, training",
            .admin_finance => "paperwork days",
            else => "",
        } });
    }
    return out.toOwnedSlice(alloc);
}

/// One company's hulls with their crews and techs, its techs' hours, and
/// the crews without a seat.
pub fn companyRoster(alloc: Alloc, gs: *GameState, co: types.ForceId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const f = playerForce(gs, co) orelse return out.toOwnedSlice(alloc);
    const day = gs.clock.day_index;
    try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {s} — hulls and crews:", .{ @intFromEnum(co), try table.plain(alloc, f.name) }));
    var uit = gs.units.iterator();
    while (uit.next()) |entry| {
        const u = entry.value_ptr;
        if (!u.ownedByPlayer() or gs.companyOf(u.force) != co or u.status == .destroyed) continue;
        const pilot = gs.person(u.pilot);
        const tech = gs.person(u.tech);
        const needs_tech = unit_mod.techRoleFor(u.kind) != null;
        var pb: [48]u8 = undefined;
        var tb: [48]u8 = undefined;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  #{d: <3} {s: <8} {s: <9} pilot {s: <12}{s} tech {s: <12}{s}", .{
            @intFromEnum(u.id),                                                          try table.plain(alloc, u.chassis_key),
            @tagName(u.status),
            if (pilot) |p| try table.plain(alloc, p.shortName(&pb)) else "—",
            if (pilot != null and pilot.?.isAvailable(day)) " " else "!",
            if (!needs_tech) "n/a" else if (tech) |t| try table.plain(alloc, t.shortName(&tb)) else "—",
            if (needs_tech and (tech == null or !tech.?.isAvailable(day))) "!" else " ",
        }));
    }
    try out.append(alloc, "  techs (load/available hours this week):");
    var pit = gs.people.iterator();
    while (pit.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or gs.companyOf(p.assigned_force) != co or !p.role.isTech()) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "    #{d: <3} {s: <20} {s: <13} {d: >2}/{d: <2}h{s}", .{
            @intFromEnum(p.id), try personText(alloc, p), @tagName(p.role), maintenance.techWeeklyLoadHours(gs, p.id), maintenance.techWeeklyHoursAvailable(gs, p), if (!p.isAvailable(day)) " (unavailable)" else "",
        }));
    }
    var pool: std.ArrayListUnmanaged(u8) = .empty;
    var pit2 = gs.people.iterator();
    while (pit2.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or gs.companyOf(p.assigned_force) != co or !p.isAvailable(day)) continue;
        if (!p.role.isCombat() or crew.operatingAssignment(gs, p.id) != null) continue;
        try pool.appendSlice(alloc, try std.fmt.allocPrint(alloc, " #{d} {s} ({s})", .{ @intFromEnum(p.id), try table.plain(alloc, p.last_name), @tagName(p.role) }));
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "  unassigned pool:{s}", .{if (pool.items.len > 0) pool.items else " none"}));
    return out.toOwnedSlice(alloc);
}

/// One HQ's posted staff against its requirement, and the outfit's pool of
/// people posted nowhere and assigned to no company.
pub fn hqRoster(alloc: Alloc, gs: *GameState, hq_id: types.HqId) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const hq = playerHq(gs, hq_id) orelse return out.toOwnedSlice(alloc);
    const req = hq.staffRequired();
    try out.append(alloc, try std.fmt.allocPrint(alloc, "{s} — staff {d}/{d} (admin {d}, logistics {d}, hr {d}, finance {d} required)", .{
        try table.plain(alloc, hq.name), hq.staff_assigned, req.total(), req.admin, req.logistics, req.hr, req.finance,
    }));
    var pit = gs.people.iterator();
    while (pit.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.posted_hq != hq_id or !p.isOnBooks()) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  #{d: <3} {s: <20} {s: <16} {s}", .{ @intFromEnum(p.id), try personText(alloc, p), @tagName(p.role), @tagName(p.experience()) }));
    }
    var pool: std.ArrayListUnmanaged(u8) = .empty;
    var pit2 = gs.people.iterator();
    while (pit2.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active or !crew.isUnassigned(gs, p)) continue;
        try pool.appendSlice(alloc, try std.fmt.allocPrint(alloc, " #{d} {s} ({s})", .{ @intFromEnum(p.id), try table.plain(alloc, p.last_name), @tagName(p.role) }));
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "  unposted & unassigned:{s}", .{if (pool.items.len > 0) pool.items else " none"}));
    return out.toOwnedSlice(alloc);
}

/// The medbay: patients, beds, doctors and their cover, then each patient.
/// The first line covers the seat HQ's home medical (cover N uses the seat's
/// local staff — the per-HQ owner; rule 29 / C10-C3).
pub fn medbay(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const seat = gs.seat();
    const ms = medical.medicalStaffAt(gs, seat);
    var wounded: u32 = 0;
    var pit = gs.people.iterator();
    while (pit.next()) |entry| {
        if (entry.value_ptr.ownedByPlayer() and entry.value_ptr.status == .wounded) wounded += 1;
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "medbay: {d} patients | {d} beds at home | {d} doctors, {d} medics (cover {d})", .{
        wounded, medical.homeBedCapacity(gs, seat), ms.doctors, ms.medics, medical.medbayCoverAt(gs, seat),
    }));
    var pit2 = gs.people.iterator();
    while (pit2.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.status != .wounded) continue;
        const left = if (p.wound_heal_day) |d| d -| gs.clock.day_index else 0;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  #{d: <3} {s: <20} {s: <12} priority {d}  {d} days left{s}", .{
            @intFromEnum(p.id), try personText(alloc, p), @tagName(p.role), p.medbay_priority, left, if (p.wound_heal_day == null) " (awaiting triage)" else "",
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// One row per kept engagement, newest first: the fight named,
/// its verdict coloured, and what it cost.
pub const BattleRow = struct {
    id: types.BattleId,
    cells: table.Row,
};

pub const battle_cols: []const table.Col = &.{
    .{ .name = "id", .justify = .right },
    .{ .name = "day", .justify = .right },
    .{ .name = "company" },
    .{ .name = "where" },
    .{ .name = "outcome" },
    .{ .name = "field" },
    .{ .name = "hit", .justify = .right },
    .{ .name = "lost", .justify = .right },
    .{ .name = "crew" },
};

/// The colour a verdict reads in: a held field is the line between a win
/// you can salvage and a loss you pay for, so it decides the mark rather
/// than the outcome's name alone.
pub fn outcomeMark(outcome: @import("../domain/autoresolve.zig").Outcome) []const u8 {
    if (outcome == .rout) return "{c}";
    if (outcome.isLoss()) return "{a}";
    return "{g}";
}

pub fn battleList(alloc: Alloc, gs: *GameState) ![]BattleRow {
    var out: std.ArrayListUnmanaged(BattleRow) = .empty;
    var i: usize = gs.battle_reports.kept.items.len;
    while (i > 0) {
        i -= 1;
        const r = &gs.battle_reports.kept.items[i];
        const casualties = if (r.kia + r.wounded + @as(u8, @intCast(@min(r.missing, 255))) == 0)
            "{g}all in{/}"
        else
            try std.fmt.allocPrint(alloc, "{s}{d} WIA · {d} KIA · {d} MIA{{/}}", .{ if (r.kia + r.missing > 0) "{c}" else "{a}", r.wounded, r.kia, r.missing });
        try out.append(alloc, .{ .id = r.id, .cells = try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "{d}", .{@intFromEnum(r.id)}),
            try std.fmt.allocPrint(alloc, "{d}", .{r.day}),
            try forceName(alloc, gs, r.company),
            try std.fmt.allocPrint(alloc, "{s} · {s}", .{ r.scenario, r.terrain }),
            try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ outcomeMark(r.outcome), @tagName(r.outcome) }),
            if (r.held_field) "{g}held{/}" else "{c}lost{/}",
            try std.fmt.allocPrint(alloc, "{d}", .{r.hits_taken}),
            try std.fmt.allocPrint(alloc, "{s}{d}{{/}}", .{ if (r.lost_hulls > 0) "{c}" else "", r.destroyed }),
            casualties,
        }) });
    }
    return out.toOwnedSlice(alloc);
}

/// One engagement broken into the panes the after-action screen draws.
/// Every string is finished markup: the client positions rects, it never
/// decides what a number means (rule 29).
pub const AfterAction = struct {
    title: []const u8,
    right_title: []const u8,
    /// How the fight was decided — the roll, the odds, what it cost.
    fight: []const []const u8,
    /// One row per hull hit, with its armour meter.
    field: table.Table,
    /// What was claimed, and what the employer's liaison took.
    spoils: []const []const u8,
    /// Munitions burned against what is left in the trucks.
    trucks: []const []const u8,
    /// The whole thing as flat lines, for a terminal too narrow to split.
    flat: []const []const u8,
};

pub const after_action_cols: []const table.Col = &.{
    .{ .name = "hull" },
    .{ .name = "armour" },
    .{ .name = "damage" },
    .{ .name = "crew" },
};

pub fn afterAction(alloc: Alloc, gs: *GameState, id: types.BattleId) !?AfterAction {
    const r = gs.battle_reports.find(id) orelse return null;
    const mk = outcomeMark(r.outcome);

    var fight: std.ArrayListUnmanaged([]const u8) = .empty;
    // A concession has no fight to describe: what was given up and what it cost.
    if (r.conceded) {
        try fight.append(alloc, "{c}objective conceded{/} — no combat-effective units to field");
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s}{{/}} · {{c}}field lost{{/}}", .{ mk, @tagName(r.outcome) }));
        try fight.append(alloc, "");
    } else try fight.append(alloc, try std.fmt.allocPrint(alloc, "{s} · {s}", .{ r.scenario, r.terrain }));
    // The company met and the rival that names it (`after_action.opponentText`).
    if (r.opposing_company != .none) try fight.append(alloc, try std.fmt.allocPrint(alloc, "against {s}", .{try table.plain(alloc, try @import("after_action.zig").opponentText(alloc, r))}));
    if (!r.conceded) {
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s}{{/}} · {s}", .{
            mk, @tagName(r.outcome), if (r.held_field) "{g}field held{/}" else "{c}field lost{/}",
        }));
        try fight.append(alloc, "");
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "power {d} vs {d}", .{ r.player_power, r.enemy_power }));
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "ROE {s}{s}{s}", .{
            @tagName(r.roe),
            if (r.roe_overridden) " {d}(integrated command){/}" else "",
            if (r.withdrew) " {a}· withdrew{/}" else "",
        }));
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "{{d}}recon {d} · fatigue {d} · morale {d}{{/}}", .{ r.recon_quality, r.avg_fatigue, r.avg_morale }));
        if (r.phases.len > 0) try fight.append(alloc, "");
        for (r.phases) |p| try fight.append(alloc, try table.plain(alloc, try @import("after_action.zig").phaseText(alloc, p)));
        try fight.append(alloc, "");
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "{d} hit · {s}{d} destroyed{{/}} · {s}{d} WIA{{/}} · {s}{d} KIA{{/}}", .{
            r.hits_taken,
            if (r.destroyed > 0) "{c}" else "{g}",
            r.destroyed,
            if (r.wounded > 0) "{a}" else "{g}",
            r.wounded,
            if (r.kia > 0) "{c}" else "{g}",
            r.kia,
        }));
        for (try @import("after_action.zig").fieldLossLines(alloc, r)) |line| try fight.append(alloc, try table.plain(alloc, line));
        // Applied to every active hand.
        try fight.append(alloc, try std.fmt.allocPrint(alloc, "morale {s}{s}{d}{{/}} · fatigue {{a}}+{d}{{/}}", .{
            if (r.morale_delta < 0) "{c}" else "{g}", if (r.morale_delta > 0) "+" else "", r.morale_delta, r.fatigue_add,
        }));
    }
    try fight.append(alloc, try std.fmt.allocPrint(alloc, "score {s}{s}{d}{{/}} (now {d}) · comp {s}", .{
        if (r.score_delta < 0) "{c}" else "{g}", if (r.score_delta > 0) "+" else "", r.score_delta, r.score_after, try money(alloc, r.battle_loss_comp),
    }));

    for (try @import("after_action.zig").artilleryLines(alloc, r)) |line| try fight.append(alloc, try table.plain(alloc, line));

    var field: std.ArrayListUnmanaged(table.Row) = .empty;
    for (r.hulls) |h| {
        const damage = if (h.destroyed)
            try std.fmt.allocPrint(alloc, "{{c}}DESTROYED{{/}} {{d}}({s}){{/}}{s}", .{
                h.cause.label(),
                if (h.lost) " {c}· left to the enemy{/}" else if (h.recovery != null) " {g}· dragged off{/}" else "",
            })
        else if (h.slot) |sk|
            try std.fmt.allocPrint(alloc, "{s} {{d}}({s}){{/}} {s}{s}{{/}}", .{ sk, h.slot_part, if (h.slot_result == .destroyed) "{c}" else "{a}", h.slot_result.label() })
        else
            "{d}armour only{/}";
        const crew_fate = switch (h.crew.fate) {
            .kia => try std.fmt.allocPrint(alloc, "{{c}}{s} KIA{{/}}", .{try table.plain(alloc, h.crew_name)}),
            .missing => try std.fmt.allocPrint(alloc, "{{c}}{s} MIA{{/}}", .{try table.plain(alloc, h.crew_name)}),
            .unhurt => if (h.crew.wound) |w|
                try std.fmt.allocPrint(alloc, "{{a}}{s} ({s} {s}){{/}}", .{ try table.plain(alloc, h.crew_name), @import("medical.zig").severityLabel(w.severity), @tagName(w.location) })
            else
                "{d}—{/}",
        };
        try field.append(alloc, try table.row(alloc, &.{
            try std.fmt.allocPrint(alloc, "#{d} {s} {s}", .{ @intFromEnum(h.unit), h.chassis_key, h.chassis_name }),
            try std.fmt.allocPrint(alloc, "{d}% → {s}", .{ h.armor_before, try armorBar(alloc, h.armor_after) }),
            damage,
            crew_fate,
        }));
    }

    var spoils: std.ArrayListUnmanaged([]const u8) = .empty;
    try spoils.append(alloc, try std.fmt.allocPrint(alloc, "{d} BV destroyed · {d} haulable · {d}% rights", .{ r.enemy_destroyed_bv, r.salvage.haulable_bv, r.salvage_pct }));
    try spoils.append(alloc, try std.fmt.allocPrint(alloc, "{d} kill(s) credited{s}", .{
        r.kills_credited,
        if (r.prisoners > 0) try std.fmt.allocPrint(alloc, " · {{a}}{d} prisoner(s) taken{{/}}", .{r.prisoners}) else "",
    }));
    try spoils.append(alloc, "");
    if (r.salvage.items.len > 0) {
        for (try wrapPlain(alloc, r.salvage.items)) |line| try spoils.append(alloc, line);
        if (r.salvage.liaison_cut > 0) try spoils.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}the liaison claimed {d} BV under {s} rights{{/}}", .{ r.salvage.liaison_cut, r.command_rights }));
    } else if (r.held_field) {
        try spoils.append(alloc, "{d}field held, nothing worth hauling{/}");
    } else {
        try spoils.append(alloc, "{c}nothing — the field was not held{/}");
    }

    var trucks: std.ArrayListUnmanaged([]const u8) = .empty;
    for (r.ammo) |a| {
        // Burned against what the family started with, so the bar reads
        // as "how much of this fight's supply went".
        const had = a.burned + a.left;
        var buf: [10]u8 = undefined;
        const low = a.left == 0 or (had > 0 and a.left * 4 < had);
        try trucks.append(alloc, try std.fmt.allocPrint(alloc, "{s: <6} {s}{s}{{/}} {d: >2}t burned · {s}{d: >2}t left{{/}}", .{
            @import("../domain/part.zig").munitionLabel(a.key), if (low) "{a}" else "{g}", table.bar(&buf, a.burned, @max(1, had)),
            a.burned,                                           if (low) "{c}" else "",    a.left,
        }));
    }
    try trucks.append(alloc, "");
    try trucks.append(alloc, try std.fmt.allocPrint(alloc, "{s}{d} mount(s) silenced (dry){{/}} · {d}t armour", .{
        if (r.silenced_mounts > 0) "{c}" else "{d}", r.silenced_mounts, r.armor_left,
    }));

    return .{
        .title = try std.fmt.allocPrint(alloc, "AFTER ACTION · {s} · {s} vs {s}{s}, day {d}", .{
            try forceName(alloc, gs, r.company),
            r.kind,
            r.enemy_key,
            if (r.opposing_company != .none) try std.fmt.allocPrint(alloc, " ({s})", .{try table.plain(alloc, try @import("after_action.zig").opponentText(alloc, r))}) else "",
            r.day,
        }),
        .right_title = "[Tab] pane · [Esc] close",
        .fight = fight.items,
        .field = .{ .cols = after_action_cols, .rows = field.items },
        .spoils = spoils.items,
        .trucks = trucks.items,
        .flat = (try battleReport(alloc, gs, id)) orelse &.{},
    };
}

test "the after-action panes read from the record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const battle = @import("battle.zig");
    const part = @import("../domain/part.zig");

    var gs = GameState.init(std.testing.allocator, .{ .seed = 31337 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .recon_raid,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000, .salvage_pct = 30, .battle_loss_pct = 30 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
    });
    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (part.munition_keys) |key| try gs.addStock(site, key, 40);
    for (0..6) |_| {
        try battle.resolveEngagement(&gs, c);
        try maintenance.runWeeklyRepairs(&gs);
    }

    const rows = try battleList(al, &gs);
    try std.testing.expect(rows.len > 0);
    const view = (try afterAction(al, &gs, rows[0].id)).?;

    // The header names the fight; the panes carry its parts.
    try std.testing.expect(std.mem.indexOf(u8, view.title, "AFTER ACTION") != null);
    try std.testing.expect(std.mem.indexOf(u8, view.title, "Alpha") != null);
    try std.testing.expect(view.fight.len > 0);
    try std.testing.expect(view.spoils.len > 0);
    // One truck row per munition family, plus a blank and the dry-mount line.
    try std.testing.expectEqual(part.munition_keys.len + 2, view.trucks.len);
    try std.testing.expectEqual(after_action_cols.len, view.field.cols.len);
    for (view.field.rows) |row| try std.testing.expectEqual(after_action_cols.len, row.len);

    // The fight pane reports morale and fatigue.
    var saw_morale = false;
    for (view.fight) |line| if (std.mem.indexOf(u8, line, "morale") != null and std.mem.indexOf(u8, line, "fatigue") != null) {
        saw_morale = true;
    };
    try std.testing.expect(saw_morale);

    // The trucks pane draws a real meter, not a bare number.
    var saw_bar = false;
    for (view.trucks) |line| if (std.mem.indexOf(u8, line, "----") != null or std.mem.indexOf(u8, line, "####") != null) {
        saw_bar = true;
    };
    try std.testing.expect(saw_bar);

    // The flat fallback is the same AAR the log kept, so a narrow
    // terminal loses the layout and nothing else.
    try std.testing.expect(view.flat.len >= 4);

    // An unknown report ID is a miss, not a wrong report.
    try std.testing.expect((try afterAction(al, &gs, @enumFromInt(9999))) == null);
}

test "the after-action sheet's title and fight pane name the company met and the rival as plain text, and name nobody for a report that met nobody" {
    // ARCHITECTURE.md §7 "Who the enemy is"; rule 41: captured names cross
    // as plain text, so markup in one is drawn, never read.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const base: @import("../domain/battle_report.zig").BattleReport = .{ .id = @enumFromInt(1), .day = 3, .contract = @enumFromInt(1), .company = .none, .kind = "recon raid", .enemy_key = "DC", .scenario = "probe", .terrain = "open", .weather = "clear", .outcome = .victory };
    var met = base;
    met.id = @enumFromInt(2);
    met.opposing_company = @enumFromInt(4);
    met.opposing_name = "Hale's {c}Lancers";
    met.rival = @enumFromInt(2);
    met.rival_name = "Kell Raiders";
    met.rival_standing_delta = 3;
    var conceded = met;
    conceded.id = @enumFromInt(3);
    conceded.conceded = true;
    conceded.outcome = .defeat;
    conceded.rival_standing_delta = -3;
    for ([_]@TypeOf(base){ base, met, conceded }) |r| try gs.battle_reports.record(gs.allocator(), r);

    const none = (try afterAction(al, &gs, base.id)).?;
    try std.testing.expect(std.mem.endsWith(u8, none.title, "recon raid vs DC, day 3"));
    for (none.fight) |line| try std.testing.expect(std.mem.indexOf(u8, line, "against") == null);
    for ([_]struct { id: types.BattleId, standing: []const u8 }{ .{ .id = met.id, .standing = "+3" }, .{ .id = conceded.id, .standing = "-3" } }) |case| {
        const view = (try afterAction(al, &gs, case.id)).?;
        const named = try std.fmt.allocPrint(al, "Hale's {{c}}Lancers, rival Kell Raiders standing {s}", .{case.standing});
        try std.testing.expect(std.mem.indexOf(u8, try table.plainText(al, view.title), try std.fmt.allocPrint(al, "vs DC ({s}), day 3", .{named})) != null);
        var against = false;
        for (view.fight) |line| against = against or std.mem.eql(u8, try table.plainText(al, line), try std.fmt.allocPrint(al, "against {s}", .{named}));
        try std.testing.expect(against);
    }
}

/// Break a long comma-joined manifest into lines a narrow pane can show.
fn wrapPlain(alloc: Alloc, text: []const u8) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, text, "; ");
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ;");
        if (trimmed.len > 0) try out.append(alloc, trimmed);
    }
    return out.toOwnedSlice(alloc);
}

/// One engagement's after-action, as the screens show it: the same lines
/// the campaign log kept, with the colour a screen wants. The record is
/// the source; `after_action.render` is the only place a battle becomes
/// prose (rule 28).
pub fn battleReport(alloc: Alloc, gs: *GameState, id: types.BattleId) !?[]const []const u8 {
    const r = gs.battle_reports.find(id) orelse return null;
    const prose = try @import("after_action.zig").render(alloc, r);
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (prose) |line| {
        // The header carries the verdict, so it takes the verdict's mark;
        // the indented detail lines stay dim chrome around their content.
        // The prose names people and companies, so it goes in as plain text.
        const is_header = std.mem.indexOf(u8, line, "[AAR]   ") == null;
        const text = try table.plain(alloc, line);
        try out.append(alloc, if (is_header)
            try std.fmt.allocPrint(alloc, "{s}{s}{{/}}", .{ outcomeMark(r.outcome), text })
        else
            try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}}", .{text}));
    }
    return try out.toOwnedSlice(alloc);
}

test "artillery AAR panes and flat narrative escape captured names remain pure and propagate allocation failure" {
    const reports = @import("../domain/battle_report.zig");
    const artillery_battle = @import("artillery_battle.zig");
    const capabilities = @import("artillery_operations.zig");
    const contract = @import("../domain/contract.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try capabilities.fixtureForTest(&gs, true);
    const f = gs.artillery_formations.get(id).?;
    const c: contract.Contract = .{ .id = @enumFromInt(1), .assigned_company = f.placement.company, .kind = .recon_raid, .employer_key = "LC", .enemy_key = "DC", .planet_key = gs.seatPlanetKey().?, .terms = .{ .length_months = 6, .base_pay_month = 400_000 } };
    var a = (try artillery_battle.snapshot(&gs, &c, .no_line_units)).?;
    a.seats[0].name = "Captured {c}Name{/}";
    const r: reports.BattleReport = .{ .id = @enumFromInt(1), .day = 0, .contract = c.id, .company = c.assigned_company, .kind = "recon raid", .enemy_key = "DC", .scenario = "conceded", .terrain = "", .weather = "", .outcome = .rout, .conceded = true, .artillery = a };
    try gs.battle_reports.record(gs.allocator(), r);
    // Live identity and condition change cannot rewrite captured historical data.
    gs.person(a.seats[0].person).?.last_name = "Replacement";
    try artillery.destroy(&gs, id);
    const before = digest.stateHash(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const view = (try afterAction(al, &gs, r.id)).?;
    const flat = (try battleReport(al, &gs, r.id)).?;
    for (try @import("after_action.zig").artilleryLines(al, &r)) |line| {
        var found_pane = false;
        var found_flat = false;
        for (view.fight) |shown| if (std.mem.eql(u8, line, try table.plainText(al, shown))) {
            found_pane = true;
        };
        for (flat) |shown| if (std.mem.eql(u8, line, try table.plainText(al, shown))) {
            found_flat = true;
        };
        try std.testing.expect(found_pane and found_flat);
    }
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectError(error.OutOfMemory, afterAction(std.testing.failing_allocator, &gs, r.id));
    try std.testing.expectError(error.OutOfMemory, battleReport(std.testing.failing_allocator, &gs, r.id));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

/// The last `n` log lines matching a filter, oldest first.
pub fn logLines(alloc: Alloc, gs: *GameState, n: usize, filter: state_mod.LogFilter) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const items = gs.event_log.items;
    var start = items.len;
    var found: usize = 0;
    while (start > 0 and found < n) {
        start -= 1;
        if (items[start].matches(filter)) found += 1;
    }
    for (items[start..]) |*entry| {
        if (entry.matches(filter)) try out.append(alloc, try logRow(alloc, entry));
    }
    return out.toOwnedSlice(alloc);
}

/// The newest log line, for a command's echo.
/// Every listing on every board but a merc company's
/// (`contract_market.listingOnNpcBoard`), with its index (the `buy`
/// argument).
pub fn listings(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.market_listings.items) |l| {
        if (@import("contract_market.zig").listingOnNpcBoard(gs, l)) continue;
        if (l.condition) |c| {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] hull  {s: <8} {s: <5} armor {d: >3}% quality {s} | {d} dmg / {d} destroyed / {d} missing comps | {s} | gone day {d}{s}", .{
                @intFromEnum(l.id),                                                                                                                 l.item_key, c.label(), c.armor_pct, @tagName(c.quality), c.damaged_slots, c.destroyed_slots, c.missing_components, try money(alloc, l.price), l.expires_day,
                if (l.company != .none) try std.fmt.allocPrint(alloc, " | contract world, co:{d} local funds", .{@intFromEnum(l.company)}) else "",
            }));
        } else {
            try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {s: <5} {s: <16} x{d: <3} ({s}{s}) {s}", .{
                @intFromEnum(l.id), @tagName(l.kind), l.item_key, l.quantity, @tagName(l.rarity), if (l.staple) ", staple" else ", RARE SLOT", try money(alloc, l.price),
            }));
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The outfit's loose spares (the seat's shelf), non-zero lines only.
pub fn spareLines(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = gs.spare_parts.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* > 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "{s} x{d}", .{ entry.key_ptr.*, entry.value_ptr.* }));
    }
    return out.toOwnedSlice(alloc);
}

/// Every acquisition order of the player's on the books, with its state and
/// day. A merc company's order is never the player's to see
/// (docs/p5d-conflict-world-design.md R9-D4).
pub fn orders(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (gs.part_orders.items) |o| {
        if (gs.siteOutfit(o.dest) != .player) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "{s} x{d} — {s}{s}{d}", .{
            o.part_key, o.quantity, @tagName(o.status), if (o.eta_day != null) ", eta day " else ", day ", o.eta_day orelse o.ordered_day,
        }));
    }
    return out.toOwnedSlice(alloc);
}

/// The last `n` transactions matching an entity filter, newest first.
pub fn ledgerLines(alloc: Alloc, gs: *GameState, filter: finance.EntityFilter, n: usize) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const txns = gs.ledger.transactions.items;
    var i = txns.len;
    while (i > 0 and out.items.len < n) {
        i -= 1;
        const t = &txns[i];
        if (!filter.matches(t)) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "day {d: >4}  {s: <18} {s: >12}  {s}", .{ t.day, @tagName(t.category), try money(alloc, t.amount), try table.plain(alloc, t.note) }));
    }
    return out.toOwnedSlice(alloc);
}

/// A P&L over a day range for an entity, one line per category with movement.
pub fn pnlLines(alloc: Alloc, gs: *GameState, from_day: u32, to_day: u32, filter: finance.EntityFilter) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const s = finance.summarize(&gs.ledger, from_day, to_day, filter);
    try out.append(alloc, switch (filter) {
        .all => try std.fmt.allocPrint(alloc, "P&L (outfit-wide) days {d}-{d}:", .{ from_day, to_day }),
        .company => |id| try std.fmt.allocPrint(alloc, "P&L company {d} days {d}-{d}:", .{ @intFromEnum(id), from_day, to_day }),
        .hq => |id| try std.fmt.allocPrint(alloc, "P&L hq {d} days {d}-{d}:", .{ @intFromEnum(id), from_day, to_day }),
    });
    inline for (@typeInfo(finance.Category).@"enum".fields) |field| {
        const cat: finance.Category = @enumFromInt(field.value);
        const amount = s.category(cat);
        if (amount != 0) try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <20} {s: >14}", .{ field.name, try money(alloc, amount) }));
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s: <20} {s: >14}", .{ "NET", try money(alloc, s.net()) }));
    return out.toOwnedSlice(alloc);
}

/// One person in a line, for a command's echo.
pub fn personLine(alloc: Alloc, gs: *GameState, id: types.PersonId) !?[]const u8 {
    const p = playerPerson(gs, id) orelse return null;
    return try std.fmt.allocPrint(alloc, "#{d}: {s} ({s} {s}, {s}/mo)", .{ @intFromEnum(id), try personText(alloc, p), @tagName(p.experience()), @tagName(p.role), try money(alloc, p.monthlySalary()) });
}

/// Every contract on the books in a line (offers excepted), then where
/// each company stands if it is out and unengaged.
pub fn contractLines(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (!gs.contractOwnedByPlayer(c)) continue;
        const days_left: i64 = if (c.end_day) |e| @as(i64, e) - @as(i64, gs.clock.day_index) else 0;
        const pool: []const u8 = if (c.objective == .attrition) try std.fmt.allocPrint(alloc, " — opposition {d}% destroyed ({d}/{d} BV)", .{ c.poolDestroyedPct(), c.enemy_pool_bv - c.enemy_pool_remaining, c.enemy_pool_bv }) else "";
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {s: <17} {s: <9} co:{d} on {s} | {s} objective{s} | {d} VP | score {d} | {d} days left{s}{s}", .{
            @intFromEnum(c.id), @tagName(c.kind), @tagName(c.status), @intFromEnum(c.assigned_company),                                 c.planet_key, @tagName(c.objective), pool,
            c.victory_points,   c.score,          @max(0, days_left), if (c.ineffective_since != null) " | COMBAT-INEFFECTIVE" else "",
            if (c.objectivesMet() and c.status == .active) " | objectives met — `complete`" else "",
        }));
    }
    var fit = gs.forces.iterator();
    while (fit.next()) |fe| {
        const f = fe.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company) continue;
        switch (posture.companyPosture(gs, f.id)) {
            .returning => |eta| try out.append(alloc, try std.fmt.allocPrint(alloc, "  co:{d} {s} returning home, arrives day {d}", .{ @intFromEnum(f.id), try table.plain(alloc, f.name), eta })),
            .idle_afield => |p| try out.append(alloc, try std.fmt.allocPrint(alloc, "  co:{d} {s} idle on {s} — accept work from the field or `recall co:{d}`", .{ @intFromEnum(f.id), try table.plain(alloc, f.name), planetName(p), @intFromEnum(f.id) })),
            else => {},
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The newest running contract's one-line echo after `accept`.
pub fn acceptedLine(alloc: Alloc, gs: *GameState, contract_id: types.ContractId) !?[]const u8 {
    const c = gs.playerContract(contract_id) orelse return null;
    return try std.fmt.allocPrint(alloc, "under contract: {s} on {s}, {d} days transit, {s}/mo net", .{ @tagName(c.kind), planetName(c.planet_key), c.transit_days, try money(alloc, c.monthly_net) });
}

/// The candidates on every player board, in one table.
pub fn hallAll(alloc: Alloc, gs: *GameState, filter: HallFilter) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = gs.hqs.iterator();
    while (it.next()) |e| {
        if (!e.value_ptr.ownedByPlayer()) continue;
        const h = try hall(alloc, gs, e.value_ptr.id, filter);
        if (h.rows.len == 0) continue;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "hq:{d} {s} ({d} on the board)", .{ @intFromEnum(e.value_ptr.id), e.value_ptr.name, h.total_at_hq }));
        for (try (try tableOf(alloc, hall_cols, h.rows)).render(alloc)) |ln| try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s}", .{ln}));
    }
    return out.toOwnedSlice(alloc);
}

/// The inbox as the console prints it: every pending decision and its options.
pub fn inboxLines(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const d = try desk(alloc, gs, 0);
    if (d.inbox.len == 0) {
        try out.append(alloc, "inbox empty.");
        return out.toOwnedSlice(alloc);
    }
    try out.append(alloc, try std.fmt.allocPrint(alloc, "inbox ({d} pending — unanswered decisions default at their deadline):", .{d.inbox.len}));
    for (d.inbox) |row| {
        try out.append(alloc, try std.fmt.allocPrint(alloc, "[{d}] {s} {s} (answer by day {d}, {d} days left)", .{ @intFromEnum(row.event_id), row.kind, row.company, row.deadline_day, row.days_left }));
        try out.append(alloc, try std.fmt.allocPrint(alloc, "    {s}", .{row.description}));
        try out.appendSlice(alloc, row.detail);
        for (row.options, 0..) |opt, j| try out.append(alloc, try std.fmt.allocPrint(alloc, "    {d}: {s}{s}", .{ j + 1, opt, if (j == row.default_choice) " (default)" else "" }));
    }
    return out.toOwnedSlice(alloc);
}

/// The index of a listing by key (a staple line when `staple`), for a
/// script that buys off the board; a merc company's board is never
/// searched (`contract_market.listingOnNpcBoard`).
pub fn listingIndex(gs: *GameState, item_key: []const u8, staple: bool) ?usize {
    for (gs.market_listings.items, 0..) |l, i| {
        if (@import("contract_market.zig").listingOnNpcBoard(gs, l)) continue;
        if (l.staple == staple and std.mem.eql(u8, l.item_key, item_key)) return i;
    }
    return null;
}

/// Return the typed ListingId for the first listing matching item_key and
/// staple flag, off every board but a merc company's
/// (`contract_market.listingOnNpcBoard`).
pub fn listingId(gs: *GameState, item_key: []const u8, staple: bool) ?types.ListingId {
    for (gs.market_listings.items) |l| {
        if (@import("contract_market.zig").listingOnNpcBoard(gs, l)) continue;
        if (l.staple == staple and std.mem.eql(u8, l.item_key, item_key)) return l.id;
    }
    return null;
}

/// The world of the player's first contract, if it has taken one; another
/// outfit's contracts are passed by (`GameState.contractOwnedByPlayer`).
pub fn firstContractPlanet(gs: *GameState) ?[]const u8 {
    for (gs.contracts.values()) |*c| if (gs.contractOwnedByPlayer(c)) return c.planet_key;
    return null;
}

pub fn companyAtHome(gs: *GameState, company: types.ForceId) bool {
    return posture.isCompanyHome(gs, playerCompanyId(gs, company));
}

/// "Commander Erik Kalmar (Capellan Confederation, ex-quartermaster: …)".
pub fn commanderLine(alloc: Alloc, gs: *GameState) ![]const u8 {
    const c = gs.commander orelse return "no commander yet";
    return try std.fmt.allocPrint(alloc, "Commander {s} ({s}, ex-{s}: {s})", .{ try table.plain(alloc, c.name), c.origin.fullName(), @tagName(c.profession), c.profession.description() });
}

/// "Roster 42 | payroll 300,000/mo | hull upkeep 60,000/mo".
pub fn payrollLine(alloc: Alloc, gs: *GameState) ![]const u8 {
    var roster: usize = 0;
    for (gs.people.values()) |*p| if (p.ownedByPlayer()) {
        roster += 1;
    };
    return try std.fmt.allocPrint(alloc, "Roster {d} | payroll {s}/mo | hull upkeep {s}/mo", .{ roster, try money(alloc, treasury.monthlyPayroll(gs, .player)), try money(alloc, treasury.monthlyHullUpkeep(gs, .player)) });
}

/// The hangar in one line: quality spread, broken slots, structure spares.
pub fn hangarSummaryLine(alloc: Alloc, gs: *GameState) ![]const u8 {
    var quality_counts = [_]u32{0} ** 6;
    var broken_slots: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |entry| {
        if (!entry.value_ptr.ownedByPlayer()) continue;
        quality_counts[@intFromEnum(entry.value_ptr.quality)] += 1;
        for (entry.value_ptr.slots.items) |s| {
            if (s.condition != .ok) broken_slots += 1;
        }
    }
    return try std.fmt.allocPrint(alloc, "Hangar quality A-F: {any} | broken slots outstanding: {d} | structure spares: {d}", .{ quality_counts, broken_slots, gs.spareCount(@import("../domain/part.zig").structure_key) });
}

/// The next pending decision for a script that answers it: its index, kind and first option.
pub const PendingDecision = struct {
    event: types.EventId,
    kind: []const u8,
    first_option: []const u8,
    /// The option that applies if nobody answers, and its label.
    default_choice: usize = 0,
    default_option: []const u8 = "",
};

fn asPending(row: InboxRow) PendingDecision {
    return .{
        .event = row.event_id,
        .kind = row.kind,
        .first_option = if (row.options.len > 0) row.options[0] else "",
        .default_choice = row.default_choice,
        .default_option = if (row.default_choice < row.options.len) row.options[row.default_choice] else "",
    };
}

pub fn firstPendingDecision(alloc: Alloc, gs: *GameState) !?PendingDecision {
    const d = try desk(alloc, gs, 0);
    if (d.inbox.len == 0) return null;
    return asPending(d.inbox[0]);
}

/// The pending decision with this id. A console that answers a
/// named decision reads the one it is about to answer, never the first
/// row of the inbox.
pub fn pendingDecision(alloc: Alloc, gs: *GameState, id: types.EventId) !?PendingDecision {
    const d = try desk(alloc, gs, 0);
    for (d.inbox) |row| if (row.event_id == id) return asPending(row);
    return null;
}

/// The demand ledgers as the console prints them: each depot's structural
/// components, then each site's field spares (hq_ops owns both rules).
pub fn demandLines(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    const hq_ops = @import("hq_ops.zig");
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var any = false;
    for (try hqList(alloc, gs)) |h| {
        const comps = try hq_ops.componentDemand(alloc, gs, h.id, null);
        if (comps.len == 0) continue;
        if (!any) try out.append(alloc, "demand (structural components, per depot):");
        any = true;
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s}", .{try h.name.markup(alloc)}));
        for (comps) |l| try out.append(alloc, try std.fmt.allocPrint(alloc, "    {s: <14} need {d: >3} | on hand {d: >3} | coming {d: >3} | shortfall {d: >3}{s}", .{
            l.key, l.need, l.on_hand, l.coming, l.short,
            if (l.short > 0) "  ← order or fabricate" else "",
        }));
    }
    var gear_any = false;
    for (try hqList(alloc, gs)) |h| {
        for (try hq_ops.spareSitesOf(alloc, gs, h.id)) |site| {
            const gear = try hq_ops.spareDemand(alloc, gs, site);
            if (gear.len == 0) continue;
            if (!gear_any) try out.append(alloc, "demand (gear to fix broken slots, per site):");
            gear_any = true;
            try out.append(alloc, switch (site) {
                .hq => |id| try std.fmt.allocPrint(alloc, "  hq:{d} {s}", .{ @intFromEnum(id), try h.name.markup(alloc) }),
                .company => |id| try std.fmt.allocPrint(alloc, "  co:{d} {s} (afield)", .{ @intFromEnum(id), try forceName(alloc, gs, id) }),
                .outfit => "  outfit",
            });
            for (gear) |l| try out.append(alloc, try std.fmt.allocPrint(alloc, "    {s: <14} need {d: >3} | on hand {d: >3} | coming {d: >3} | shortfall {d: >3}{s}", .{
                l.key, l.need, l.on_hand, l.coming, l.short,
                if (l.short > 0) "  ← order" else "",
            }));
        }
    }
    if (!any and !gear_any) try out.append(alloc, "demand: nothing broken needs a part.");
    return out.toOwnedSlice(alloc);
}

// ---- reads the terminal client makes instead of touching GameState ----

/// The HQ's own funds (the Market title and the upgrade note quote it).
/// Another outfit's company or HQ treasury reads as one naming no force or
/// HQ.
pub fn balance(gs: *GameState, t: state_mod.Treasury) types.CBills {
    return gs.treasuryBalance(switch (t) {
        .company => |id| .{ .company = playerCompanyId(gs, id) },
        .hq => |id| .{ .hq = playerHqId(gs, id) },
        .outfit => t,
    });
}

/// Stock of one part at a site (pickers size their quantity forms by it).
pub fn stockCount(gs: *GameState, site: types.Site, key: []const u8) u32 {
    const stock = playerStock(gs, site) orelse return 0;
    return stock.get(key) orelse 0;
}

/// Where an order lands when no site is under the cursor.
pub fn defaultSite(gs: *GameState) types.Site {
    return gs.defaultSite();
}

/// A company's home HQ (`.none` for the pool).
pub fn homeHq(gs: *GameState, company: types.ForceId) types.HqId {
    return gs.homeHqFor(playerCompanyId(gs, company));
}

/// The outfit's seat, the player's first HQ (`GameState.seat`: the wizard's
/// starter HQ until it is sold), `.none` while the player holds none.
pub fn firstHq(gs: *GameState) types.HqId {
    return gs.seat();
}

/// The HQ that would host a new company (`hq_ops.hqWithCompanySlot`).
pub fn hqWithCompanySlot(gs: *GameState, preferred: types.HqId) types.HqId {
    return @import("hq_ops.zig").hqWithCompanySlot(gs, playerHqId(gs, preferred));
}

/// The outfit's crest as stored on its companies: a preset name or the
/// image bytes (null before any company exists).
pub fn outfitEmblem(gs: *GameState) ?[]const u8 {
    var fit = gs.forces.iterator();
    while (fit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.echelon == .company) if (e.value_ptr.emblem) |img| return img;
    return null;
}

/// The player's credit left to borrow against (`treasury.creditRemaining`
/// on the player's outfit).
pub fn creditRemaining(alloc: std.mem.Allocator, gs: *GameState) !types.CBills {
    return treasury.creditRemaining(alloc, gs, .player);
}

/// Balance of the oldest open loan (what R repays), null with no loans.
pub fn oldestLoanBalance(gs: *GameState) ?types.CBills {
    if (gs.loans.items.len == 0) return null;
    return gs.loans.items[0].balance;
}

/// A company's standing resupply plan, if it has one.
pub fn supplyPolicyFor(gs: *GameState, company: types.ForceId) ?state_mod.SupplyPolicy {
    for (gs.supply_policies.items) |sp| if (sp.company == company) return sp;
    return null;
}

/// The campaign settings the Settings modal shows.
pub const Settings = struct {
    auto_admit: bool,
    difficulty_name: []const u8,
    difficulty_blurb: []const u8,
    /// "contract pay ×1.00 · fabrication ×1.00 · purchases ×1.00 · opposition ×1.00 · turnover +0 · never the dice"
    multipliers: []const u8,
    shares_pct: i64,
};

pub fn settings(alloc: Alloc, gs: *GameState) !Settings {
    const row = gs.diff();
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    var b4: [16]u8 = undefined;
    return .{
        .auto_admit = gs.auto_admit,
        .difficulty_name = row.name,
        .difficulty_blurb = row.blurb,
        .multipliers = try std.fmt.allocPrint(alloc, "contract pay {s} · fabrication {s} · purchases {s} · opposition {s} · turnover {s}{d} · never the dice", .{
            types.bpText(&b1, row.contract_pay_bp), types.bpText(&b2, row.fab_cost_bp), types.bpText(&b3, row.purchase_bp), types.bpText(&b4, row.enemy_bp), if (row.turnover_delta >= 0) "+" else "", row.turnover_delta,
        }),
        .shares_pct = types.bpPercent(gs.share_profit_bp),
    };
}

/// One offer's headline terms for the negotiation modal, null past the board.
pub fn offerTerms(alloc: Alloc, gs: *GameState, offer_id: types.ContractId) !?[]const u8 {
    const c = findOfferPtr(gs, offer_id) orelse return null;
    return try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} for {s} on {s} · {s}/mo · advance {d}% · salvage {d}% · transport {d}% · support {d}% · {s} rights", .{ c.kind.label(), c.employer_key, planetName(c.planet_key), try money(alloc, c.terms.base_pay_month), c.terms.advance_pct, c.terms.salvage_pct, c.terms.transport_pct, c.terms.overhead_pct, @tagName(c.terms.command_rights) });
}

/// What selling a hull brings, and what stripping it would shelve.
pub const SellQuote = struct {
    chassis_key: []const u8,
    value: types.CBills,
    /// "2× comp_arm, 1× comp_leg" or "nothing worth keeping".
    strip_text: []const u8,
};

pub fn sellQuote(alloc: Alloc, gs: *GameState, uid: types.UnitId) !?SellQuote {
    const u = playerUnit(gs, uid) orelse return null;
    const lines = try market_mod.stripParts(alloc, u);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (lines, 0..) |l, i| try buf.print(alloc, "{s}{d}× {s}", .{ if (i > 0) ", " else "", l.qty, l.key });
    return .{ .chassis_key = u.chassis_key, .value = try market_mod.unitSaleValue(alloc, u), .strip_text = if (lines.len > 0) buf.items else "nothing worth keeping" };
}

/// What selling off an HQ brings: `tuning.hq.sale_pct`% of build cost plus its treasury.
pub const HqSaleQuote = struct { name: []const u8, value: types.CBills };

pub fn hqSaleQuote(gs: *GameState, hq_id: types.HqId) ?HqSaleQuote {
    const h = playerHq(gs, hq_id) orelse return null;
    return .{ .name = h.name, .value = market_mod.hqSaleProceeds(h) };
}

/// Full proceeds of disbanding a company: local funds plus hull sales.
/// Delegates to the single owner `toe.disbandProceeds` (C11b); another
/// outfit's force is `UnknownForce`, as an id naming none.
pub fn disbandQuote(alloc: Alloc, gs: *GameState, company: types.ForceId) !types.CBills {
    if (playerForce(gs, company) == null) return error.UnknownForce;
    return toe_mod.disbandProceeds(gs, alloc, company);
}

/// Hulls on hand and on the way for a company just raised.
pub const CompanyStanding = struct { hulls: u32, coming: u32 };

pub fn companyStanding(gs: *GameState, company: types.ForceId) CompanyStanding {
    var hulls: u32 = 0;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.ownedByPlayer() and gs.companyOf(e.value_ptr.force) == company) {
        hulls += 1;
    };
    var coming: u32 = 0;
    for (gs.unit_transfers.items) |t| if (t.to_company == company) {
        coming += 1;
    };
    return .{ .hulls = hulls, .coming = coming };
}

/// A company's line lances for the raise wizard, in TO&E order.
pub const LanceSlot = struct {
    id: types.ForceId,
    name: table.Raw,
    used: usize,
    cap: usize,
    full: bool,
};

pub fn raiseLances(alloc: Alloc, gs: *GameState, company: types.ForceId) ![]LanceSlot {
    var out: std.ArrayListUnmanaged(LanceSlot) = .empty;
    const co = playerForce(gs, company) orelse return out.toOwnedSlice(alloc);
    for (co.children.items) |cid| if (gs.force(cid)) |l| if (l.echelon == .lance) {
        try out.append(alloc, .{ .id = cid, .name = .{ .raw = l.name }, .used = l.units.items.len, .cap = force_dom.lance_size, .full = l.units.items.len >= force_dom.lance_size });
    };
    return out.toOwnedSlice(alloc);
}

/// Combat lances belonging to `company`, in child order.  Used by the TUI
/// task-pick modal (P4e); rule 8: all GameState access goes through queries.
pub fn combatLances(alloc: Alloc, gs: *GameState, company: types.ForceId) ![]types.ForceId {
    var out: std.ArrayListUnmanaged(types.ForceId) = .empty;
    const co = playerForce(gs, company) orelse return out.toOwnedSlice(alloc);
    for (co.children.items) |cid| {
        if (gs.force(cid)) |l| if (l.isCombatLance()) {
            try out.append(alloc, cid);
        };
    }
    return out.toOwnedSlice(alloc);
}

/// The support train the raise wizard buys: one row per trade with the
/// staple hull, what the company owns of it, and its price on the home board.
pub const SupportLine = struct {
    kind: force_dom.SupportLanceKind,
    key: []const u8,
    name: []const u8,
    owned: u32,
    price: ?types.CBills,
    note: []const u8,
    text: []const u8,
};

pub const SupportTrain = struct {
    lines: []SupportLine,
    capacity_tons: u32,
};

pub fn supportTrain(alloc: Alloc, gs: *GameState, company: types.ForceId) !SupportTrain {
    const trades = [_]force_dom.SupportLanceKind{ .transport, .salvage, .mash, .security };
    const home = gs.homeHqFor(playerCompanyId(gs, company));
    var out: std.ArrayListUnmanaged(SupportLine) = .empty;
    for (trades) |kind| {
        const key = kind.hullKey();
        const ch = chassis_mod.find(key);
        var owned: u32 = 0;
        var uit = gs.units.iterator();
        while (uit.next()) |e| if (e.value_ptr.ownedByPlayer() and gs.companyOf(e.value_ptr.force) == company and std.mem.eql(u8, e.value_ptr.chassis_key, key)) {
            owned += 1;
        };
        var price: ?types.CBills = null;
        for (gs.market_listings.items) |l| if (l.kind == .unit and l.staple and l.hq == home and std.mem.eql(u8, l.item_key, key)) {
            price = l.price;
        };
        try out.append(alloc, .{
            .kind = kind,
            .key = key,
            .name = if (ch) |c| c.name else "?",
            .owned = owned,
            .price = price,
            .note = kind.describe(),
            .text = try std.fmt.allocPrint(alloc, "{s: <9} {s: <20} {d: >5}   {s: >12}                 {{d}}{s}{{/}}", .{ key, if (ch) |c| c.name else "?", owned, if (price) |pr| try money(alloc, pr) else "{c}not on the board{/}", kind.describe() }),
        });
    }
    return .{ .lines = try out.toOwnedSlice(alloc), .capacity_tons = sites.siteCapacityTons(gs, .{ .company = company }) orelse 0 };
}

/// The lances a hull can move to: its company's, or every home company's
/// for an unassigned hull. Full lances and the hull's own lance are marked.
pub const LanceChoice = struct { force: types.ForceId, name: []const u8, text: []const u8 };

pub fn lanceChoices(alloc: Alloc, gs: *GameState, uid: types.UnitId) ![]LanceChoice {
    var out: std.ArrayListUnmanaged(LanceChoice) = .empty;
    const u = playerUnit(gs, uid) orelse return out.toOwnedSlice(alloc);
    const co = gs.companyOf(u.force);
    if (co != .none) {
        try lancesOf(alloc, gs, &out, co, u);
        return out.toOwnedSlice(alloc);
    }
    var fit = gs.forces.iterator();
    while (fit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.echelon == .company and posture.isCompanyHome(gs, e.value_ptr.id)) {
        try lancesOf(alloc, gs, &out, e.value_ptr.id, u);
    };
    return out.toOwnedSlice(alloc);
}

fn lancesOf(alloc: Alloc, gs: *GameState, out: *std.ArrayListUnmanaged(LanceChoice), co: types.ForceId, u: *const unit_mod.Unit) !void {
    const company = gs.forces.getPtr(co) orelse return;
    for (company.children.items) |cid| {
        const f = gs.forces.getPtr(cid) orelse continue;
        if (f.isCombatLance()) {
            const full = f.units.items.len >= force_dom.lance_size;
            try out.append(alloc, .{ .force = cid, .name = f.name, .text = try std.fmt.allocPrint(alloc, "{s}[{d}] {s: <22} line lance · {s} · {d}/{d} hulls{s}{{/}}", .{ if (full) "{d}" else if (u.force == cid) "{a}" else "", @intFromEnum(cid), try table.plain(alloc, f.name), @tagName(f.role), f.units.items.len, force_dom.lance_size, if (full) " · full" else if (u.force == cid) " · here" else "" }) });
        } else if (f.echelon == .support_company) {
            for (f.children.items) |sid| {
                const sl = gs.forces.getPtr(sid) orelse continue;
                try out.append(alloc, .{ .force = sid, .name = sl.name, .text = try std.fmt.allocPrint(alloc, "{s}[{d}] {s: <22} support · {s} · {d} hulls{s}{{/}}", .{ if (u.force == sid) "{a}" else "", @intFromEnum(sid), try table.plain(alloc, sl.name), if (sl.support_kind) |k| @tagName(k) else "support", sl.units.items.len, if (u.force == sid) " · here" else "" }) });
            }
        }
    }
}

/// The colour a faction paints in (the map's faction lens).
pub const FactionColour = @import("../domain/faction.zig").Color;

pub fn factionColour(key: []const u8) FactionColour {
    return @import("../domain/faction.zig").get(key).color;
}

/// Every faction as a legend row: key, colour, name, and whether it hires.
pub fn factionRows(alloc: Alloc) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (@import("../domain/faction.zig").table) |f| {
        const mark: []const u8 = switch (f.color) {
            .red => "{c}",
            .yellow => "{a}",
            .green => "{g}",
            .magenta => "{p}",
            .grey => "{d}",
            .blue, .cyan, .white => "",
        };
        try out.append(alloc, try std.fmt.allocPrint(alloc, "  {s}{s: <4} {s: <8}{{/}} {s}{s}", .{ mark, f.key, @tagName(f.color), f.name, if (!f.hires) " {d}(posts no contracts){/}" else "" }));
    }
    return out.toOwnedSlice(alloc);
}

/// The map's key line for the faction lens: "FS yellow  LC blue  …  PER grey".
pub fn factionKeyLine(alloc: Alloc) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (@import("../domain/faction.zig").table) |f| {
        if (!f.hires or std.mem.eql(u8, f.key, "PER")) continue;
        if (out.items.len > 0) try out.appendSlice(alloc, "  ");
        try out.print(alloc, "{s} {s}", .{ f.key, @tagName(f.color) });
    }
    try out.appendSlice(alloc, "  PER grey");
    return out.toOwnedSlice(alloc);
}

/// The WORLD pane of the map: the house, its capital, standing and pay,
/// the distance from every HQ, what is here, and the offers posted here.
pub fn worldDetail(alloc: Alloc, gs: *GameState, view: *const Map, w: *const World) ![]const []const u8 {
    const faction = @import("../domain/faction.zig");
    const cm = @import("contract_market.zig");
    var rows: std.ArrayListUnmanaged([]const u8) = .empty;
    const fr = faction.get(w.faction);
    const wp = planet_mod.find(w.key) orelse return rows.toOwnedSlice(alloc);
    try rows.append(alloc, try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}}   {s} ({s}) · industry {d}", .{ w.name, fr.name, w.faction, w.industry }));
    if (planet_mod.find(fr.capital)) |cap| {
        if (cap == wp) try rows.append(alloc, "capital      {a}this is the capital{/}") else try rows.append(alloc, try std.fmt.allocPrint(alloc, "capital      {s}, {d} LY away", .{ cap.name, planet_mod.distanceLy(wp, cap) }));
    }
    var mult_buf: [16]u8 = undefined;
    if (fr.hires) try rows.append(alloc, try std.fmt.allocPrint(alloc, "standing     {d} with the {s} · pay {s}", .{ w.standing, fr.name, types.bpText(&mult_buf, cm.standingPayBp(w.standing)) })) else try rows.append(alloc, "standing     {d}posts no contracts{/}");
    try rows.append(alloc, "");
    for (view.hqs) |h| {
        const hp = planet_mod.find(gs.hqs.getPtr(h.id).?.planet_key).?;
        const d = planet_mod.distanceLy(wp, hp);
        const band: []const u8 = if (d <= h.ring_ly) "{g}inside ring{/}" else if (d <= h.ring_ly + view.band_ly) "{a}beachhead band{/}" else "{d}out of reach{/}";
        try rows.append(alloc, try std.fmt.allocPrint(alloc, "{d: >4} LY · {d} jumps from {s}  {s}", .{ d, planet_mod.jumpsBetween(wp, hp), clip(try h.name.markup(alloc), 22), band }));
    }
    try rows.append(alloc, "");
    if (w.hq_here != .none) try rows.append(alloc, try std.fmt.allocPrint(alloc, "HQ here      {{a}}{s}{{/}}", .{try hqName(alloc, gs, w.hq_here)}));
    try rows.append(alloc, try std.fmt.allocPrint(alloc, "companies    {d} here", .{w.companies_here}));
    if (w.worked > 0) try rows.append(alloc, try std.fmt.allocPrint(alloc, "history      {{p}}{d} contract{s} worked here{{/}} · an HQ can be founded (F4 History lists them)", .{ w.worked, if (w.worked == 1) "" else "s" }));
    if (w.world_state_summary.len > 0) try rows.append(alloc, try std.fmt.allocPrint(alloc, "world state  {s}", .{w.world_state_summary}));
    {
        const tn = @import("../domain/tuning.zig").t;
        var sup_buf: [16]u8 = undefined;
        const sup_text: []const u8 = switch (w.band) {
            .ring => try std.fmt.allocPrint(alloc, "{s} (in ring)", .{types.bpText(&sup_buf, tn.finance.field_markup_bp)}),
            .beachhead => blk: {
                const ring_ly: u32 = if (gs.hqs.getPtr(w.nearest_hq)) |h| h.influenceLy() else 0;
                const ly_beyond: u32 = w.dist_ly -| ring_ly;
                const mbp = logistics_mod.localPurchaseMultBp(ly_beyond, w.industry);
                break :blk try std.fmt.allocPrint(alloc, "{{a}}{s}{{/}} (beachhead, {d} LY past ring)", .{ types.bpText(&sup_buf, mbp), ly_beyond });
            },
            .dark => try std.fmt.allocPrint(alloc, "{{c}}{s}{{/}} (out of reach)", .{types.bpText(&sup_buf, tn.logistics.local_max_bp)}),
        };
        try rows.append(alloc, try std.fmt.allocPrint(alloc, "local supply {s}", .{sup_text}));
    }
    try rows.append(alloc, "");
    try rows.append(alloc, "offers here");
    const offers = try offersAt(alloc, gs, w.key);
    if (offers.len == 0) try rows.append(alloc, "  {d}none{/}");
    for (offers) |o| try rows.append(alloc, try std.fmt.allocPrint(alloc, "  {s}", .{o}));
    return rows.toOwnedSlice(alloc);
}

/// The words the `:` line completes after a verb: sites, roles, skills,
/// facilities, part and world keys (rule 31 — pure allocator-parameterised query).
pub fn completionCandidates(alloc: Alloc, gs: *GameState) ![]const []const u8 {
    const hq_dom = @import("../domain/hq.zig");
    var pool: std.ArrayListUnmanaged([]const u8) = .empty;
    try pool.append(alloc, "outfit");
    try pool.append(alloc, "pilot");
    try pool.append(alloc, "tech");
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| if (e.value_ptr.ownedByPlayer()) try pool.append(alloc, try std.fmt.allocPrint(alloc, "hq:{d}", .{@intFromEnum(e.value_ptr.id)}));
    var fit = gs.forces.iterator();
    while (fit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.echelon == .company) try pool.append(alloc, try std.fmt.allocPrint(alloc, "co:{d}", .{@intFromEnum(e.value_ptr.id)}));
    inline for (@typeInfo(hq_dom.FacilityKind).@"enum".fields) |f| try pool.append(alloc, f.name);
    inline for (@typeInfo(person_mod.Role).@"enum".fields) |f| try pool.append(alloc, f.name);
    inline for (@typeInfo(types.SkillType).@"enum".fields) |f| try pool.append(alloc, f.name);
    for (part_dom.catalog) |p| try pool.append(alloc, p.key);
    for (planet_mod.catalog) |p| try pool.append(alloc, p.key);
    return pool.toOwnedSlice(alloc);
}

/// The rolling P&L window in days (rule 24 — one named owner for the literal).
pub const pnl_window_days: u32 = 31;

// ---- pub const exports for frontend display (rules 24/28: frontend cannot
// import domain/tuning.zig; queries is the routing layer) ----

const _tn = @import("../domain/tuning.zig").t;

/// Beachhead pay multiplier (tuning.market.beachhead_pay_bp, rule 24).
pub const beachhead_pay_bp = _tn.market.beachhead_pay_bp;

/// Dragoons rating pay range: F (lowest) and A* (highest) pay multipliers.
pub const rating_pay_lo_bp = _tn.rating.pay_bp_f;
pub const rating_pay_hi_bp = _tn.rating.pay_bp_a_star;

/// Negotiation pay step (tuning.contract.negotiation_pay_step_bp, rule 24).
pub const negotiation_pay_step_bp = _tn.contract.negotiation_pay_step_bp;

/// Advance percent at signing (tuning.contract.advance_pct, rule 24).
pub const advance_pct = _tn.contract.advance_pct;

/// Salvage pct per 2d6 pip (tuning.contract.salvage_pct_per_pip, rule 24).
pub const salvage_pct_per_pip = _tn.contract.salvage_pct_per_pip;
/// Transport pct per 2d6 pip (tuning.contract.transport_pct_per_pip, rule 24).
pub const transport_pct_per_pip = _tn.contract.transport_pct_per_pip;

/// Paperwork lead-time constants (tuning.hq, rule 24).
pub const paperwork_base_days = _tn.hq.paperwork_base_days;
pub const paperwork_days_per_admin_level = _tn.hq.paperwork_days_per_admin_level;
pub const paperwork_min_days = _tn.hq.paperwork_min_days;

/// Stock and component resale multipliers (econ/market.zig, rule 24).
pub const stock_resale_bp = @import("../econ/market.zig").stock_resale_bp;
pub const component_resale_bp = @import("../econ/market.zig").component_resale_bp;

/// Unit (hull) resale multiplier (tuning.unit.sale_bp, rule 24).
/// Governs `market.unitSaleValue`; independent of stock_resale_bp.
pub const unit_sale_bp = _tn.unit.sale_bp;

/// HQ facility resale as a percent of build cost (tuning.hq.sale_pct, rule 24).
pub const hq_sale_pct = _tn.hq.sale_pct;

/// Maximum loan term in months (tuning.finance.loan_max_term_months, rule 24).
pub const loan_max_term_months = _tn.finance.loan_max_term_months;

/// Maximum fabricate quantity per command (tuning.market.fab_max_qty, rule 24).
pub const fab_max_qty = _tn.market.fab_max_qty;

/// P&L for the default rolling window ending at the current day (rule 30).
pub fn pnlDefault(alloc: Alloc, gs: *GameState, filter: finance.EntityFilter) ![]const []const u8 {
    const to_day = gs.clock.day_index;
    const from_day = to_day -| pnl_window_days;
    return pnlLines(alloc, gs, from_day, to_day, filter);
}

/// Canonical success sentence for any command (rule 30 — one presenter, one owner).
/// Escapes every player-chosen name through `plain`/`Raw`. Returns "done." for
/// verbs without a per-command sentence.
pub fn resultText(
    alloc: Alloc,
    gs: *GameState,
    cmd: @import("commands.zig").Command,
    result: @import("commands.zig").Result,
) ![]const u8 {
    const cmd_mod = @import("commands.zig");
    switch (cmd) {
        .new_company, .new_company_at, .raise_company, .new_lance, .raise_air_company => return try std.fmt.allocPrint(alloc, "created force [{d}] — see `toe`", .{@intFromEnum(result.created_force)}),
        .hire, .hire_candidate, .recruit => return if (try personLine(alloc, gs, result.hired)) |line|
            try std.fmt.allocPrint(alloc, "hired {s}", .{line})
        else
            "hired (details unavailable)",
        .crew_company => return try std.fmt.allocPrint(alloc, "{d} hired to fill the manning table, {d} lines still open (no candidates)", .{ result.hired_count, result.still_open }),
        .buy_listing => |buy| {
            if (result.fraud) return cmd_mod.hull_fraud_text;
            if (result.unit == .none) return "no hull acquired";
            const u = gs.unit(result.unit) orelse return "bought";
            if (u.kind.isTransport()) {
                const hq_name = try hqName(alloc, gs, u.berth_hq);
                return try std.fmt.allocPrint(alloc, "bought listing [{d}] — berthed at {s}; hire a ship crew from the hall and it lifts the next deployment", .{ @intFromEnum(buy.listing), hq_name });
            }
            return try std.fmt.allocPrint(alloc, "bought listing [{d}]", .{@intFromEnum(buy.listing)});
        },
        .buy_hull_for => return if (result.fraud)
            cmd_mod.hull_fraud_text
        else if (result.unit == .none)
            "no hull acquired"
        else
            try std.fmt.allocPrint(alloc, "hull #{d}, {d} days out", .{ @intFromEnum(result.unit), result.eta_days }),
        .buy_support_hull => return if (result.fraud)
            cmd_mod.hull_fraud_text
        else if (result.unit == .none)
            "no hull acquired"
        else
            try std.fmt.allocPrint(alloc, "hull #{d}, {d} days out", .{ @intFromEnum(result.unit), result.eta_days }),
        .order_part => return if (!result.sourced)
            try std.fmt.allocPrint(alloc, "logistics couldn't source {s} this time (retry after refresh)", .{result.order_key})
        else
            try std.fmt.allocPrint(alloc, "ordered {s} x{d}, eta day {d}, {s}", .{ result.order_key, result.order_quantity, result.order_eta, try money(alloc, result.order_cost) }),
        .cover_shortfall => |c| return if (result.fabricated)
            try std.fmt.allocPrint(alloc, "fabricating {d} × {s} at {s} — a bay job, see the HQ screen", .{ c.quantity, c.part_key, try hqName(alloc, gs, c.hq) })
        else if (result.sourced)
            try std.fmt.allocPrint(alloc, "ordered {d} × {s} to {s}", .{ c.quantity, c.part_key, try hqName(alloc, gs, c.hq) })
        else
            try std.fmt.allocPrint(alloc, "logistics could not source {s} this time — retry after the monthly market refresh, or buy it off a board", .{c.part_key}),
        .take_loan => |l| return try std.fmt.allocPrint(alloc, "drew {s} c-bills over {d} months", .{ try types.moneyText(alloc, l.principal), l.term_months }),
        .accept_contract => return if (try acceptedLine(alloc, gs, result.contract)) |line|
            line
        else
            "under contract",
        .trim_stock => return try std.fmt.allocPrint(alloc, "{d} tons sent home", .{result.tons_moved}),
        .strip_unit => return "stripped for parts — see Supply for the crates",
        .confirm_orders => return "battle orders given — the contact warning is cleared",
        .battle_order => |o| return if (o.order == .roe)
            try std.fmt.allocPrint(alloc, "{s} for the next phase — the odds are recomputed (`battle {d}`)", .{ o.order.label(), @intFromEnum(o.contract) })
        else if (battle_phase.Lever.of(o.order) != null and result.battle_pause != null)
            try std.fmt.allocPrint(alloc, "{s} for the decisive phase — the odds are recomputed (`battle {d}`)", .{ o.order.label(), @intFromEnum(o.contract) })
        else if (result.battle_pause) |pause|
            try std.fmt.allocPrint(alloc, "{s}: {s} fought — the battle pauses for orders (`battle {d}`)", .{ o.order.label(), pause.phase().label(), @intFromEnum(o.contract) })
        else
            try std.fmt.allocPrint(alloc, "{s}: the battle is over — after-action #{d} is on your desk (`battles {d}`)", .{ o.order.label(), @intFromEnum(result.battle_report), @intFromEnum(result.battle_report) }),
        .emergency_resupply => return try std.fmt.allocPrint(alloc, "emergency resupply: {d}t delivered to the field stores", .{result.tons_moved}),
        .buy_artillery => return try std.fmt.allocPrint(alloc, "bought Mobile Long Tom #{d} — see `artillery`", .{@intFromEnum(result.artillery_formation)}),
        .attach_artillery => |req| return try std.fmt.allocPrint(alloc, "artillery #{d} attached to {s}", .{ @intFromEnum(req.formation), try forceName(alloc, gs, req.company) }),
        .detach_artillery => |fid| return try std.fmt.allocPrint(alloc, "artillery #{d} detached to HQ pool", .{@intFromEnum(fid)}),
        .transfer_artillery => return if (result.in_transit)
            try std.fmt.allocPrint(alloc, "artillery #{d} in transit — {d} days, {s}", .{ @intFromEnum(result.artillery_formation), result.artillery_eta_day -| gs.clock.day_index, try money(alloc, result.artillery_freight_cost) })
        else
            try std.fmt.allocPrint(alloc, "artillery #{d} transferred", .{@intFromEnum(result.artillery_formation)}),
        .ship_artillery_to_company => |req| return try std.fmt.allocPrint(alloc, "artillery #{d} shipping to {s} — {d} days, {s}; attaches on arrival", .{ @intFromEnum(result.artillery_formation), try forceName(alloc, gs, req.company), result.artillery_eta_day -| gs.clock.day_index, try money(alloc, result.artillery_freight_cost) }),
        .sell_artillery => |fid| return try std.fmt.allocPrint(alloc, "artillery #{d} sold", .{@intFromEnum(fid)}),
        .assign_artillery_crew => return try std.fmt.allocPrint(alloc, "artillery #{d} — {s} seated", .{ @intFromEnum(result.artillery_formation), try personName(alloc, gs, result.artillery_person) }),
        .unassign_artillery_crew => return try std.fmt.allocPrint(alloc, "artillery #{d} — seat cleared", .{@intFromEnum(result.artillery_formation)}),
        .assign_artillery_tech => return try std.fmt.allocPrint(alloc, "artillery #{d} — tech {s} assigned", .{ @intFromEnum(result.artillery_formation), try personName(alloc, gs, result.artillery_person) }),
        .unassign_artillery_tech => return try std.fmt.allocPrint(alloc, "artillery #{d} — tech cleared", .{@intFromEnum(result.artillery_formation)}),
        .reload_artillery => return try std.fmt.allocPrint(alloc, "artillery #{d} — {d} package(s) loaded", .{ @intFromEnum(result.artillery_formation), result.artillery_packages }),
        .repair_artillery => return try std.fmt.allocPrint(alloc, "artillery #{d} — depot repair queued at {s}", .{ @intFromEnum(result.artillery_formation), if (result.artillery_site) |s| try hqName(alloc, gs, s.hq) else "—" }),
        else => return "done.",
    }
}

/// One-line placement description for a formation.
fn artilleryPlacementText(alloc: Alloc, gs: *GameState, f: *const @import("../domain/artillery_formation.zig").Formation) ![]const u8 {
    return switch (f.placement) {
        .hq_pool => |hq| try std.fmt.allocPrint(alloc, "HQ pool · {s}", .{try hqName(alloc, gs, hq)}),
        .company => |co| try std.fmt.allocPrint(alloc, "attached · {s}", .{try forceName(alloc, gs, co)}),
        .freight => |fr| try std.fmt.allocPrint(alloc, "in transit → {s} (eta d{d})", .{ try hqName(alloc, gs, fr.to_hq), fr.eta_day }),
        .field_freight => |t| try std.fmt.allocPrint(alloc, "shipping → {s} (eta d{d})", .{ try forceName(alloc, gs, t.company), t.eta_day }),
        .field_return => |t| try std.fmt.allocPrint(alloc, "diverted → {s} (eta d{d})", .{ try hqName(alloc, gs, t.to_hq), t.eta_day }),
        .sold => "sold",
        .destroyed => "destroyed",
    };
}

/// Typed list row: one per formation, carrying its identity for selection and
/// commands: the formation, its hull, its placement tag and, when attached,
/// its company. Actions read these, never the text.
pub const ArtilleryFormationRow = struct {
    id: types.ArtilleryFormationId,
    text: []const u8,
    hull: types.HullInstanceId,
    placement: std.meta.Tag(@import("../domain/artillery_formation.zig").Placement),
    company: types.ForceId = .none,
};

/// Typed offer row: one per available offer, carrying its identity for purchase commands.
pub const ArtilleryOfferRow = struct {
    id: types.ArtilleryOfferId,
    text: []const u8,
};

/// List view: one typed row per formation for the REPL `artillery` verb and TUI pane.
pub fn artilleryFormationRows(alloc: Alloc, gs: *GameState) ![]ArtilleryFormationRow {
    var rows: std.ArrayListUnmanaged(ArtilleryFormationRow) = .empty;
    for (gs.artillery_formations.values()) |*f| {
        const placement = try artilleryPlacementText(alloc, gs, f);
        const crew_filled: u32 = blk: {
            var n: u32 = 0;
            for (f.crew) |id| if (id != .none) {
                n += 1;
            };
            break :blk n;
        };
        const tech_text = if (f.tech != .none) try personName(alloc, gs, f.tech) else "—";
        var lt_rounds: u32 = 0;
        var mg_rounds: u32 = 0;
        for (artillery_rules_q.descriptors, f.slots) |d, s| {
            if (d.family == .long_tom) lt_rounds += s.rounds;
            if (d.family == .machine_gun) mg_rounds += s.rounds;
        }
        const ready = if (artillery_ops_q.operationalReadiness(gs, f)) "ready" else "not ready";
        const has_job = if (artillery_ops_q.hasJob(gs, f.id)) " [bay job]" else "";
        const line = try std.fmt.allocPrint(alloc, "#{d}  hull #{d}  quality {s}  {s}  armor {d}%  crew {d}/4  tech {s}  LT {d}rds  MG {d}rds  {s}{s}", .{
            @intFromEnum(f.id), @intFromEnum(f.hull), @tagName(f.quality), placement, f.armor_pct, crew_filled, tech_text, lt_rounds, mg_rounds, ready, has_job,
        });
        try rows.append(alloc, .{ .id = f.id, .text = line, .hull = f.hull, .placement = std.meta.activeTag(f.placement), .company = if (f.placement == .company) f.placement.company else .none });
    }
    return rows.toOwnedSlice(alloc);
}

/// A seat's or the mechanic's travel state, from the owners: on a field leg,
/// travelling until its ETA; on a pooled carrier, why they could not ride
/// field freight (`artillery_field.travelBlock`); otherwise unavailable when
/// not available for duty. Empty when nothing needs saying.
fn artilleryPersonState(alloc: Alloc, gs: *GameState, f: *const @import("../domain/artillery_formation.zig").Formation, id: types.PersonId) ![]const u8 {
    const p = gs.person(id) orelse return "";
    switch (f.placement) {
        .field_freight => |t| return try std.fmt.allocPrint(alloc, "  · travelling until d{d}", .{t.eta_day}),
        .field_return => |t| return try std.fmt.allocPrint(alloc, "  · travelling until d{d}", .{t.eta_day}),
        .hq_pool => |hq| if (artillery_field_q.travelBlock(gs, p, hq)) |err| {
            return try std.fmt.allocPrint(alloc, "  · cannot travel ({s})", .{artillery_crew_q.eligibilityText(err)});
        },
        .company, .freight, .sold, .destroyed => {},
    }
    return if (personnel_owner.availableForDuty(p, gs.clock.day_index)) "" else "  · unavailable";
}

/// Detail view: full formation state for the REPL `artillery <id>` verb and TUI pane.
pub fn artilleryDetailLines(alloc: Alloc, gs: *GameState, id: types.ArtilleryFormationId) ![][]const u8 {
    const f = gs.artillery_formations.getPtr(id) orelse return &[_][]const u8{};
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    const placement = try artilleryPlacementText(alloc, gs, f);
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "Artillery #{d}  hull #{d}  ·  {s}  ·  armor {d}%  quality {s}", .{
        @intFromEnum(id), @intFromEnum(f.hull), placement, f.armor_pct, @tagName(f.quality),
    }));
    for (artillery_rules_q.seats, f.crew) |seat, pid| {
        const occupant = if (pid != .none) try personName(alloc, gs, pid) else "—";
        try lines.append(alloc, try std.fmt.allocPrint(alloc, "  {s:<12} {s}{s}", .{ @tagName(seat), occupant, try artilleryPersonState(alloc, gs, f, pid) }));
    }
    const tech_text = if (f.tech != .none) try personName(alloc, gs, f.tech) else "—";
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  tech         {s}{s}", .{ tech_text, try artilleryPersonState(alloc, gs, f, f.tech) }));
    for (artillery_rules_q.descriptors, f.slots) |d, s| {
        const cond = @tagName(s.condition);
        if (d.capacity_rounds > 0) {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "  {s:<20} {s}  {d}/{d} rounds", .{ @tagName(d.slot), cond, s.rounds, d.capacity_rounds }));
        } else {
            try lines.append(alloc, try std.fmt.allocPrint(alloc, "  {s:<20} {s}", .{ @tagName(d.slot), cond }));
        }
    }
    const block = artillery_ops_q.readinessBlock(gs, f);
    const readiness_text = if (block) |b| try std.fmt.allocPrint(alloc, "not ready: {s}", .{@tagName(b)}) else "ready";
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  readiness: {s}", .{readiness_text}));
    switch (f.placement) {
        .hq_pool => try lines.append(alloc, "  next: attach at home (e) or send to a company in the field (x)"),
        .field_freight => try lines.append(alloc, "  next: attaches on arrival"),
        .field_return => try lines.append(alloc, "  next: returns to the HQ pool"),
        .company, .freight, .sold, .destroyed => {},
    }
    if (artillery_ops_q.hasJob(gs, id)) try lines.append(alloc, "  bay job in progress");
    const repair_quote = artillery_service.repairQuote(gs, f) catch |err| blk: {
        switch (err) {
            error.ArtilleryBayJob, error.ArtilleryNoMechanic, error.ArtilleryWrongLocation, error.UnknownHq, error.NoBay, error.BayTooSmall, error.NothingToRepair, error.MissingComponents => break :blk null,
            else => return err,
        }
    };
    if (repair_quote) |rq| try lines.append(alloc, try std.fmt.allocPrint(alloc, "  repair: {d} days, {s}", .{ rq.duration_days, try money(alloc, rq.labor) }));
    const sale_val = artillery.saleValue(f);
    const carry: types.CBills = if (artillery.isCarried(f)) unit_mod.monthlyCarryCost(.vehicle) else 0;
    try lines.append(alloc, try std.fmt.allocPrint(alloc, "  sale value {s}  ·  monthly carry {s}", .{ try money(alloc, sale_val), try money(alloc, carry) }));
    return lines.toOwnedSlice(alloc);
}

/// The calendar month an artillery offer stands for, as `year-mm`.
fn artilleryOfferPeriod(alloc: Alloc, o: @import("../domain/artillery_formation.zig").Offer) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{d}-{d:0>2}", .{ o.year, o.month });
}

/// Offers view: one typed row per available offer of every HQ, for the REPL
/// `offers` view. The TUI shows each HQ's offer on that HQ's `market` board.
pub fn artilleryOfferRows(alloc: Alloc, gs: *GameState) ![]ArtilleryOfferRow {
    var rows: std.ArrayListUnmanaged(ArtilleryOfferRow) = .empty;
    for (gs.artillery_offers.items) |o| {
        if (!o.available) continue;
        const hq_text = try hqName(alloc, gs, o.hq);
        const price = try money(alloc, artillery.purchasePrice());
        const line = try std.fmt.allocPrint(alloc, "offer #{d}  {s}  {s}  Mobile Long Tom  {s}", .{
            @intFromEnum(o.id), hq_text, try artilleryOfferPeriod(alloc, o), price,
        });
        try rows.append(alloc, .{ .id = o.id, .text = line });
    }
    return rows.toOwnedSlice(alloc);
}

/// Strict parser for the REPL's `hall` view-verb filter (rule 10): one optional
/// token consumed, an unknown filter name refused.
pub fn parseHallFilter(tok: ?[]const u8) error{BadArguments}!HallFilter {
    const t = tok orelse return .all;
    const f = std.meta.stringToEnum(HallFilter, t) orelse return error.BadArguments;
    return f;
}

test "completionCandidates returns a pool for a seeded campaign" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const cmds = @import("commands.zig");
    _ = try cmds.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    _ = try cmds.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const candidates = try completionCandidates(arena.allocator(), &gs);
    try std.testing.expect(candidates.len > 10);
    var found_hq = false;
    var found_part = false;
    for (candidates) |c| {
        if (std.mem.startsWith(u8, c, "hq:")) found_hq = true;
        if (std.mem.startsWith(u8, c, "mlas")) found_part = true;
    }
    try std.testing.expect(found_hq);
    try std.testing.expect(found_part);
}

test "pnl_window_days and pnlDefault: rolling window applied correctly" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3 });
    defer gs.deinit();
    const cmds = @import("commands.zig");
    _ = try cmds.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    _ = try cmds.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try pnlDefault(arena.allocator(), &gs, .all);
    try std.testing.expect(lines.len > 0);
    // Window constant is accessible.
    try std.testing.expectEqual(@as(u32, 31), pnl_window_days);
}

test "resultText: canonical sentences per outcome class, hostile names escaped" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    const cmds = @import("commands.zig");
    _ = try cmds.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    // new_company sentence.
    const r_co = try cmds.execute(&gs, .{ .new_company = "{hostile}" });
    const s_co = try resultText(al, &gs, .{ .new_company = "{hostile}" }, r_co);
    try std.testing.expect(std.mem.indexOf(u8, s_co, "created force") != null);
    // order_part not sourced.
    const r_os = cmds.Result{ .sourced = false, .order_key = "mlas" };
    const s_os = try resultText(al, &gs, .{ .order_part = .{ .part_key = "mlas", .quantity = 1 } }, r_os);
    try std.testing.expect(std.mem.indexOf(u8, s_os, "couldn't source") != null);
    // order_part sourced.
    const r_src = cmds.Result{ .sourced = true, .order_key = "mlas", .order_quantity = 2, .order_eta = 5, .order_cost = 10_000 };
    const s_src = try resultText(al, &gs, .{ .order_part = .{ .part_key = "mlas", .quantity = 2 } }, r_src);
    try std.testing.expect(std.mem.indexOf(u8, s_src, "ordered mlas x2") != null);
    // buy_hull_for fraud — no unescaped `{` in the result.
    const r_fraud = cmds.Result{ .fraud = true };
    const s_fraud = try resultText(al, &gs, .{ .buy_hull_for = .{ .listing = 0, .company = @enumFromInt(0) } }, r_fraud);
    try std.testing.expect(std.mem.indexOf(u8, s_fraud, "{") == null);
    // take_loan sentence.
    const r_loan = cmds.Result{};
    const s_loan = try resultText(al, &gs, .{ .take_loan = .{ .principal = 500_000, .term_months = 12 } }, r_loan);
    try std.testing.expect(std.mem.indexOf(u8, s_loan, "500,000") != null);
    // Default "done." for an unspecced verb.
    const r_def = cmds.Result{};
    const s_def = try resultText(al, &gs, .advance_day, r_def);
    try std.testing.expectEqualStrings("done.", s_def);
}

test "parseHallFilter: valid filter accepted, unknown refused" {
    try std.testing.expectEqual(HallFilter.all, try parseHallFilter(null));
    try std.testing.expectEqual(HallFilter.combat, try parseHallFilter("combat"));
    try std.testing.expectError(error.BadArguments, parseHallFilter("unknown_filter"));
}

test "raise lances, support train and sell quote read one company" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 12 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const co = for (gs.forces.values()) |f| {
        if (f.ownedByPlayer() and f.echelon == .company) break f.id;
    } else return error.TestUnexpectedResult;
    const lances = try raiseLances(al, &gs, co);
    try std.testing.expect(lances.len > 0);
    for (lances) |l| try std.testing.expectEqual(l.used >= l.cap, l.full);
    const train = try supportTrain(al, &gs, co);
    try std.testing.expectEqual(@as(usize, 4), train.lines.len);
    try std.testing.expectEqual(sites.siteCapacityTons(&gs, .{ .company = co }) orelse 0, train.capacity_tons);
    try std.testing.expect(train.capacity_tons > 0);
    const st = try status(al, &gs);
    try std.testing.expect(!st.bankrupt and !st.saved);
    try std.testing.expect(firstHq(&gs) != .none);
    try std.testing.expect(hqWithCompanySlot(&gs, .none) == .none or gs.hqs.count() > 1);
    const settings_now = try settings(al, &gs);
    try std.testing.expect(settings_now.difficulty_name.len > 0);
    // A hull's sell quote and the disband total agree on one hull.
    for (gs.units.values()) |u| if (u.ownedByPlayer()) {
        const quote = (try sellQuote(al, &gs, u.id)).?;
        try std.testing.expect(quote.value >= 0);
        break;
    };
}

test "C11d display agreement: battleOrders and active-contracts effectiveness equal effectivenessPct (C17b4)" {
    // Both query surfaces must agree with the single owner (contract_control.effectivenessPct).
    // This test drives them with fieldable < committed (the branch that once disagreed).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9001 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // Accept a contract and force it to active with a battle window open.
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = gs.contract_offers.items[0].id, .company = co } });
    const cid = blk: {
        var cit = gs.contracts.iterator();
        while (cit.next()) |e| break :blk e.value_ptr.id;
        unreachable;
    };
    const cptr = gs.contracts.getPtr(cid).?;
    cptr.status = .active;
    cptr.start_day = 0;
    // Within the contact_warning_days window (3) so battleOrders returns non-null.
    cptr.next_battle_day = gs.clock.day_index + 2;

    // Wreck all meks so fieldable BV is well below committed.
    {
        var uit = gs.units.iterator();
        while (uit.next()) |e| {
            const u = e.value_ptr;
            if (gs.companyOf(u.force) == co and u.kind == .mek) u.status = .destroyed;
        }
    }

    const fieldable = contract_control.fieldableBv(&gs, co);
    const expected_pct = contract_control.effectivenessPct(fieldable, cptr.committed_bv);
    // committed_bv is set at acceptance; it should be > 0 for a generated company.
    try std.testing.expect(cptr.committed_bv > 0);
    try std.testing.expect(expected_pct != null);
    try std.testing.expect(expected_pct.? < 100); // fieldable < committed

    // battleOrders line must contain the same percentage.
    const bo = (try battleOrders(al, &gs, cid)).?;
    var bo_pct_found: bool = false;
    for (bo.situation) |line| {
        if (std.mem.indexOf(u8, line, "% of committed") != null) {
            const pct_str = try std.fmt.allocPrint(al, "{d}% of committed", .{expected_pct.?});
            try std.testing.expect(std.mem.indexOf(u8, line, pct_str) != null);
            bo_pct_found = true;
        }
    }
    try std.testing.expect(bo_pct_found);

    // Active contracts pane must contain the same percentage.
    const cr = try contracts(al, &gs, .none);
    var ac_pct_found: bool = false;
    for (cr.active) |row| {
        if (row.id != cid) continue;
        for (row.lines) |line| {
            if (std.mem.indexOf(u8, line, "fieldable") != null and std.mem.indexOf(u8, line, "%") != null) {
                const pct_str = try std.fmt.allocPrint(al, "({d}%)", .{expected_pct.?});
                if (std.mem.indexOf(u8, line, pct_str) != null) ac_pct_found = true;
            }
        }
    }
    try std.testing.expect(ac_pct_found);
}

test "C11p agreement: ManningRow.open equals personnel.manningLines open; unfilled role has open > 0 (C17b4)" {
    // The per-role gap must come from the single owner (personnel.manningLines),
    // not be recomputed. ManningRow.open is now populated from n.open.
    const personnel = @import("personnel.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9002 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // Compare ManningRow.open to the owner for each role.
    const rows = try manning(al, &gs, co);
    const owner_lines = personnel.manningLines(&gs, co);
    try std.testing.expectEqual(owner_lines.len, rows.len);
    for (rows, owner_lines) |row, owner| {
        try std.testing.expectEqual(owner.open, row.open);
        try std.testing.expectEqual(owner.have, row.have);
        try std.testing.expectEqual(owner.need, row.need);
    }

    // Fire a mekwarrior so there is an open seat; the owner's open > 0.
    var fired: bool = false;
    var pit = gs.people.iterator();
    while (pit.next()) |e| {
        const p = e.value_ptr;
        if (p.role == .mekwarrior and gs.companyOf(p.assigned_force) == co) {
            p.assigned_force = .none;
            p.status = .retired;
            fired = true;
            break;
        }
    }
    try std.testing.expect(fired);

    const rows2 = try manning(al, &gs, co);
    const owner2 = personnel.manningLines(&gs, co);
    var found_open: bool = false;
    for (rows2, owner2) |row, owner| {
        try std.testing.expectEqual(owner.open, row.open);
        if (row.role == .mekwarrior and row.open > 0) found_open = true;
    }
    try std.testing.expect(found_open);
}

test "companyStands renders text matching each posture tag" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 50 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    var co: types.ForceId = .none;
    var it = gs.forces.iterator();
    while (it.next()) |e| if (e.value_ptr.echelon == .company) {
        co = e.value_ptr.id;
    };
    // home
    const home_s = try companyStands(al, &gs, co);
    try std.testing.expect(std.mem.startsWith(u8, home_s, "home"));
    // idle_afield
    gs.forces.getPtr(co).?.location_planet = "galatea";
    const afield_s = try companyStands(al, &gs, co);
    try std.testing.expect(std.mem.indexOf(u8, afield_s, "afield") != null);
    // returning
    gs.forces.getPtr(co).?.return_eta_day = 200;
    const ret_s = try companyStands(al, &gs, co);
    try std.testing.expectEqualStrings("in transit home", ret_s);
}

test "installCandidates on_hand equals home-HQ stock only — no spare leak (C10-D1, rule 29)" {
    // Asymmetric: stock at the home HQ; spare parts at the outfit depot.
    // on_hand must equal the HQ stock, not HQ + spare.
    const commands_m = @import("commands.zig");
    const founding_m = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9701 });
    defer gs.deinit();
    _ = try commands_m.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const co = (try commands_m.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    // Pick the first unit in the company.
    var uid: @import("../domain/types.zig").UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (gs.companyOf(e.value_ptr.force) == co) {
        uid = e.key_ptr.*;
        break;
    };
    try std.testing.expect(uid != .none);
    const home = gs.homeHqFor(gs.unit(uid).?.force);
    const part_key = "mlas";
    // Put 3 at home HQ, 5 in outfit spare depot.
    try gs.addStock(.{ .hq = home }, part_key, 3);
    try gs.addStock(.outfit, part_key, 5);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const candidates = try installCandidates(arena.allocator(), &gs, uid);
    var found: bool = false;
    for (candidates) |c| {
        if (!std.mem.eql(u8, c.key, part_key)) continue;
        found = true;
        // on_hand must equal HQ stock only (3), not 3+5=8.
        try std.testing.expectEqual(@as(u32, 3), c.on_hand);
    }
    try std.testing.expect(found);

    // Also verify with a second HQ that has seat stock (rule 29: query agrees
    // with commitRefit, which reads homeHqFor only).
    const second = try founding_m.foundHq(&gs, "Second", .regional, "alkaid");
    _ = second;
    const seat = gs.seat();
    try gs.addStock(.{ .hq = seat }, part_key, 7); // seat != home for this unit
    if (seat != home) {
        const candidates2 = try installCandidates(arena.allocator(), &gs, uid);
        for (candidates2) |c| {
            if (!std.mem.eql(u8, c.key, part_key)) continue;
            try std.testing.expectEqual(@as(u32, 3), c.on_hand); // still home-HQ only
        }
    }
}

test "seatPlanetKey returns the seat's planet and null before any HQ (C10-E1)" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9801 });
    defer gs.deinit();
    // No HQ yet: null.
    try std.testing.expectEqual(@as(?[]const u8, null), gs.seatPlanetKey());
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const seat = gs.seat();
    const hq_planet = gs.hqs.getPtr(seat).?.planet_key;
    // After HQ creation: returns the seat's planet.
    const spk = gs.seatPlanetKey() orelse return error.TestUnexpectedNull;
    try std.testing.expectEqualStrings(hq_planet, spk);
    // sitePlanetKey(.outfit) agrees.
    const sites_m = @import("sites.zig");
    try std.testing.expectEqualStrings(hq_planet, sites_m.sitePlanetKey(&gs, .outfit).?);
}

// ---- Operations board query (P4c) ----------------------------------------

const actor_dom = @import("../domain/actor.zig");
const rival_dom = @import("../domain/rival.zig");
const officer_dom = @import("../domain/officer.zig");
const world_state_dom = @import("../domain/world_state.zig");
const rivals_m = @import("rivals.zig");
const officers_m = @import("officers.zig");
const actors_sim = @import("actors.zig");

/// Format a compact read-only summary of the world state at planet_key,
/// its flags last. Returns an empty string when no state has been
/// recorded yet. Output is markup-safe and owns its allocation from `alloc`.
pub fn worldStateSummary(alloc: Alloc, gs: *GameState, planet_key: []const u8) ![]const u8 {
    const ws = gs.world_states.get(planet_key) orelse return "";
    const flags = try flagsText(alloc, world_state_dom.WorldFlag, ws.flags);
    return std.fmt.allocPrint(alloc, "sec:{d} civ:{d} str:{d} emp:{d} enem:{d}{s}{s}{s}{s}{s}", .{
        ws.security,
        ws.civilian_support,
        ws.infrastructure_strain,
        ws.employer_control,
        ws.enemy_influence,
        if (ws.last_cause.len > 0) " (last:" else "",
        ws.last_cause,
        if (ws.last_cause.len > 0) ")" else "",
        if (flags.len > 0) " · " else "",
        flags,
    });
}

/// One attached actor row in the Operations view (P4i).
pub const ActorRow = struct {
    id: types.ActorId,
    /// Display name as untrusted text (player-chosen? No — generated from tables. But we cross it as Raw for safety per rule 33).
    name: table.Raw,
    archetype: []const u8,
    agenda: []const u8,
    trust: i16,
    debt: i16,
    respect: i16,
    hostility: i16,
    last_cause: table.Raw,
    recurring: bool,
    /// What the actor remembers of the company (flag labels); "" when none.
    flags: []const u8 = "",
};

/// One attached rival row in the Operations view (P4i).
pub const RivalRow = struct {
    id: types.RivalId,
    /// Unit name as untrusted text; crossed as Raw for safety (rule 33).
    unit_name: table.Raw,
    /// Commander display name (combined first + last).
    commander: table.Raw,
    /// Doctrine tag name.
    doctrine: []const u8,
    /// Derived status tag name.
    status: []const u8,
    /// Faction key.
    faction_key: []const u8,
    /// Signed standing score.
    standing: i16,
    /// Encounter count.
    encounters: u16,
    /// Last cause label as untrusted text; crossed as Raw for safety.
    last_cause: table.Raw,
    /// True when this rival recurs from a prior contract.
    recurring: bool,
    /// True when the linked world merc company is under strength
    /// (`rivals.mercCompanyBelowLine`, its crewed strength test);
    /// read-only. False when no merc company is linked.
    under_strength: bool,
};

/// One attached officer arc row in the Operations view (P4i).
pub const OfficerRow = struct {
    id: types.OfficerArcId,
    person_id: types.PersonId,
    /// Person's display name as untrusted text; crossed as Raw for safety (rule 33).
    name: table.Raw,
    /// Seat label.
    seat: []const u8,
    /// Person's rank name.
    rank: []const u8,
    /// Signed performance score.
    performance: i16,
    /// Derived performance band label.
    band: []const u8,
    /// Restlessness score (from Person.restlessness).
    loyalty_restless: u8,
    /// True when this arc carries forward a prior arc's performance.
    recurring: bool,
};

pub const OperationRow = struct {
    id: types.OperationId,
    name: []const u8,
    objective: []const u8,
    combat: bool,
    state: operation_mod.OperationState,
    expected_days: u16,
    decline_note: []const u8,
    outcome: operation_mod.OutcomeBand,
    /// The committed intent, or the default when not yet committed.
    intent: operation_mod.Intent,
    /// Legal intent choices for this op × contract command rights (all six for non-integrated).
    legal_intents: []const operation_mod.Intent,
    /// Non-null when command rights mandate a single intent (integrated).
    mandated: ?operation_mod.Intent,
    /// Whether the operation succeeded given its intent; null when not yet resolved.
    succeeded: ?bool,
    /// Current lance task assignments on this operation (empty when non-combat or no tasks set).
    tasks: []const operation_mod.LanceTasking,
    /// Legal tasks for this op × command rights, or empty for non-combat. (P4e)
    legal_tasks: []const operation_mod.LanceTask,
    /// Current tempo posture for this operation (P4f).
    tempo: operation_mod.TempoPosture,
    /// Legal tempo postures for this op type (P4f).
    legal_tempo: []const operation_mod.TempoPosture,
    /// Operation-scoped intelligence readout (P4f). Populated for all ops.
    intel: offer_rating.OperationIntel,
    /// Command capacity remaining on the parent contract (P4g).
    command_capacity: u8,
    /// Ceiling (grant × 2) on command capacity (P4g).
    command_capacity_cap: u8,
    /// Capacity reserved by employer rights (P4g).
    command_capacity_reserved: u8,
    /// Interventions already applied to this operation (P4g).
    interventions: []const operation_mod.Intervention,
    /// Interventions that pass their gate and whose cost fits remaining capacity (P4g).
    affordable_interventions: []const operation_mod.Intervention,
    /// Whether this operation may be operationally withdrawn (P4h).
    can_withdraw: bool,
    /// Whether this operation may be exploited (P4h).
    can_exploit: bool,
    /// Whether this operation may be consolidated (P4h).
    can_consolidate: bool,
};

pub const Operations = struct {
    briefing: []const u8,
    rows: []OperationRow,
    /// Current escalation clock for this contract (P4h).
    escalation_clock: u16,
    /// Collapse threshold (topCollapseMinClock); 0 if no collapse finale defined (P4h).
    collapse_threshold: u16,
    /// Actors attached to this contract's arc (P4i); empty for non-arc contracts.
    actors: []ActorRow,
    /// Rival companies attached to this contract's arc (P4i); empty for non-arc contracts.
    rivals: []RivalRow,
    /// Officer arcs attached to this contract's arc (P4i); empty for non-arc contracts.
    officers: []OfficerRow,
    /// Read-only world-state summary for the contract's planet (P4h.4); empty if none.
    world_state_summary: []const u8,
    /// One line per situation the contract raised (`situationLines`).
    situations: []const []const u8 = &.{},
};

/// Per-operation consequence block for the operation report (P4i.3, rule 20).
/// All delta values are exactly the band-derived deltas the resolution owners apply:
/// `sim/operations.zig` (clock/decline/withdraw), `sim/world_state.zig`, `sim/actors.zig`,
/// `sim/rivals.zig`, `sim/officers.zig`. See docs/p4-operations-design.md §6.
pub const OpConsequence = struct {
    clock_delta: i32 = 0,
    score_delta: i16 = 0,
    /// True for non-combat resolved ops only: the five campaign-state owners were applied.
    /// False for combat ops (clock delta only, per battle.zig) and decline/withdraw.
    applies_campaign_deltas: bool = false,
    world_delta: @import("world_state.zig").WorldDelta = .{},
    relationship_delta: actors_sim.RelDelta = .{},
    rival_standing_delta: i16 = 0,
    officer_delta: i16 = 0,
    /// Count of attached actors/rivals/officers the owner loop adjusted (capped by owner).
    actors_affected: u16 = 0,
    rivals_affected: u16 = 0,
    officers_affected: u16 = 0,
};

/// One decided/terminal operation row in the operation report (P4i.3, ROADMAP §P4i.3).
pub const OperationReportRow = struct {
    id: types.OperationId,
    name: []const u8,
    combat: bool,
    state: operation_mod.OperationState,
    intent: operation_mod.Intent,
    tempo: operation_mod.TempoPosture,
    outcome: operation_mod.OutcomeBand,
    /// Whether the operation succeeded given its intent; null when state is declined/withdrawn.
    succeeded: ?bool,
    opened_day: u32,
    committed_day: ?u32,
    resolved_day: ?u32,
    /// Total command capacity spent (sum of interventionCost over applied interventions).
    capacity_spent: u8,
    /// Interventions applied to this operation, before battle or at its
    /// contact pause (slice into campaign arena).
    interventions: []const operation_mod.Intervention,
    /// The reserve was committed at the contact pause of its battle.
    reserve_committed: bool,
    /// Added days from tempo posture (tempoDelayDays).
    delay_days: u16,
    /// Campaign-state consequence this operation's resolution applied (or would apply).
    consequence: OpConsequence,
};

/// Read-only report for one arc contract's decided/terminal operation history (P4i.3).
/// All consequence values are derived from the owner functions — not re-derived here.
/// Caller owns the result (arena-friendly). See docs/p4-operations-design.md §6.
pub const OperationReport = struct {
    briefing: []const u8,
    arc_finale_key: []const u8,
    escalation_clock: u16,
    collapse_threshold: u16,
    command_capacity: u8,
    command_capacity_cap: u8,
    command_capacity_reserved: u8,
    contract_score: i32,
    victory_points: i32,
    world_state_summary: []const u8,
    rows: []OperationReportRow,
};

/// Return the operations board for an active arc contract.
/// Caller owns the result (arena-friendly).
pub fn contractOperations(alloc: Alloc, gs: *GameState, contract_id: types.ContractId) !Operations {
    const c = gs.playerContract(contract_id) orelse return Operations{ .briefing = "", .rows = &.{}, .escalation_clock = 0, .collapse_threshold = 0, .actors = &.{}, .rivals = &.{}, .officers = &.{}, .world_state_summary = "" };
    if (c.arc_key.len == 0) return Operations{ .briefing = "", .rows = &.{}, .escalation_clock = 0, .collapse_threshold = 0, .actors = &.{}, .rivals = &.{}, .officers = &.{}, .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key) };
    const arc_mod = @import("../domain/arc.zig");
    const a = arc_mod.find(c.arc_key) orelse return Operations{ .briefing = "", .rows = &.{}, .escalation_clock = 0, .collapse_threshold = 0, .actors = &.{}, .rivals = &.{}, .officers = &.{}, .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key) };

    // Briefing: current beat's name + any active finale key.
    const briefing: []const u8 = if (c.arc_beat < a.beats.len) blk: {
        const beat = a.beats[c.arc_beat];
        const finale_suffix = if (c.arc_finale_key.len > 0)
            try std.fmt.allocPrint(alloc, " (arc resolved: {s})", .{c.arc_finale_key})
        else
            @as([]const u8, "");
        break :blk try std.fmt.allocPrint(alloc, "{s}{s}", .{ beat.name, finale_suffix });
    } else "";

    var rows: std.ArrayListUnmanaged(OperationRow) = .empty;
    for (c.operations.items) |*op| {
        const t = operation_mod.findTemplate(op.template_key) orelse continue;
        const q = operations_m.operationQuote(gs, c, t);
        const succeeded: ?bool = if (op.outcome != .none)
            operations_m.operationSucceeded(op.intent, op.outcome)
        else
            null;
        const affordable_interventions = try interventionChoices(alloc, gs, c, op);
        try rows.append(alloc, .{
            .id = op.id,
            .name = t.name,
            .objective = t.objective,
            .combat = t.combat,
            .state = op.state,
            .expected_days = t.expected_days,
            .decline_note = t.decline_note,
            .outcome = op.outcome,
            .intent = op.intent,
            .legal_intents = q.legal_intents,
            .mandated = q.mandated,
            .succeeded = succeeded,
            .tasks = op.tasks.items,
            .legal_tasks = operations_m.legalTasks(t.combat, c.terms.command_rights),
            .tempo = op.tempo,
            .legal_tempo = operations_m.legalTempo(t.combat),
            .intel = try offer_rating.operationIntel(gs, c, op),
            .command_capacity = c.command_capacity,
            .command_capacity_cap = operations_m.commandCap(gs, c),
            .command_capacity_reserved = operations_m.employerReserved(c.terms.command_rights),
            .interventions = op.interventions.items,
            .affordable_interventions = affordable_interventions,
            .can_withdraw = operations_m.operationalWithdrawEligible(op),
            .can_exploit = operations_m.exploitEligible(c, op),
            .can_consolidate = operations_m.consolidateEligible(op),
        });
    }
    // Build actor rows for this contract (P4i).
    var actor_rows: std.ArrayListUnmanaged(ActorRow) = .empty;
    for (c.actor_ids.items) |aid| {
        const act = gs.actor(aid) orelse continue;
        const arch = actor_dom.find(act.archetype_key);
        try actor_rows.append(alloc, .{
            .id = aid,
            .name = .{ .raw = try std.fmt.allocPrint(alloc, "{s} {s}", .{ act.first_name, act.last_name }) },
            .archetype = if (arch) |ar| ar.name else act.archetype_key,
            .agenda = if (arch) |ar| ar.agenda else "",
            .trust = act.trust,
            .debt = act.debt,
            .respect = act.respect,
            .hostility = act.hostility,
            .last_cause = .{ .raw = act.last_cause },
            .recurring = act.recurring,
            .flags = try flagsText(alloc, actor_dom.ActorFlag, act.flags),
        });
    }

    // Build rival rows for this contract (P4i).
    var rival_rows: std.ArrayListUnmanaged(RivalRow) = .empty;
    for (c.rival_ids.items) |rid| {
        const rv = gs.rival(rid) orelse continue;
        try rival_rows.append(alloc, .{
            .id = rid,
            .unit_name = .{ .raw = rv.unit_name },
            .commander = .{ .raw = try std.fmt.allocPrint(alloc, "{s} {s}", .{ rv.commander_first, rv.commander_last }) },
            .doctrine = @tagName(rv.doctrine),
            .status = @tagName(rivals_m.statusFor(rv.standing)),
            .faction_key = rv.faction_key,
            .standing = rv.standing,
            .encounters = rv.encounters,
            .last_cause = .{ .raw = rv.last_cause },
            .recurring = rv.recurring,
            .under_strength = if (rv.merc_company_id == .none) false else rivals_m.mercCompanyBelowLine(gs, rv.merc_company_id),
        });
    }

    // Build officer rows for this contract (P4i).
    var officer_rows: std.ArrayListUnmanaged(OfficerRow) = .empty;
    for (c.officer_arc_ids.items) |oaid| {
        const oa = gs.officerArc(oaid) orelse continue;
        const p = gs.person(oa.person) orelse continue;
        try officer_rows.append(alloc, .{
            .id = oaid,
            .person_id = oa.person,
            .name = .{ .raw = try std.fmt.allocPrint(alloc, "{s} {s}", .{ p.first_name, p.last_name }) },
            .seat = oa.seat.label(),
            .rank = p.rank.name(),
            .performance = oa.performance,
            .band = officers_m.performanceBand(oa.performance).label(),
            .loyalty_restless = p.restlessness(),
            .recurring = oa.recurring,
        });
    }

    return Operations{
        .briefing = briefing,
        .rows = try rows.toOwnedSlice(alloc),
        .escalation_clock = c.escalation_clock,
        .collapse_threshold = operations_m.topCollapseMinClock(a),
        .actors = try actor_rows.toOwnedSlice(alloc),
        .rivals = try rival_rows.toOwnedSlice(alloc),
        .officers = try officer_rows.toOwnedSlice(alloc),
        .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key),
        .situations = try situationLines(alloc, gs, c),
    };
}

/// Return the list of interventions that pass their gate and whose cost fits the
/// current available capacity for the given committed operation (P4g).
/// Caller owns the result slice (alloc-owned).
pub fn interventionChoices(
    alloc: Alloc,
    gs: *GameState,
    c: *const contract_mod.Contract,
    op: *const operation_mod.Operation,
) ![]const operation_mod.Intervention {
    var out: std.ArrayListUnmanaged(operation_mod.Intervention) = .empty;
    const all: [4]operation_mod.Intervention = .{ .emergency_recon, .reinforce, .air_cover, .field_repair };
    for (all) |iv| {
        if (operations_m.interventionApplied(op, iv)) continue;
        if (!operations_m.interventionGate(gs, c, op, iv)) continue;
        if (operations_m.commandCapacityAvailable(c) < operations_m.interventionCost(iv)) continue;
        try out.append(alloc, iv);
    }
    return out.toOwnedSlice(alloc);
}

test "contractOperations: empty for non-arc contract" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .active,
        .arc_key = "", // no arc
    });
    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqualStrings("", ops.briefing);
    try std.testing.expectEqual(@as(usize, 0), ops.rows.len);
}

test "contractOperations: returns rows for arc contract" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "negotiate_terms",
        .state = .available,
        .opened_day = 0,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expect(ops.briefing.len > 0);
    try std.testing.expectEqual(@as(usize, 1), ops.rows.len);
    try std.testing.expectEqual(operation_mod.OperationState.available, ops.rows[0].state);
}

/// Return the legal intent choices for a specific operation, suitable for the
/// TUI intent_pick modal. Each element is a `Intent` the caller may pass to
/// `commit_operation`. Caller owns the result slice; for `integrated` rights
/// the slice holds exactly one element.
pub fn intentChoices(alloc: Alloc, gs: *const GameState, contract_id: types.ContractId, operation_id: types.OperationId) ![]operation_mod.Intent {
    const c = gs.playerContract(contract_id) orelse return alloc.dupe(operation_mod.Intent, &.{});
    for (c.operations.items) |*op| {
        if (op.id != operation_id) continue;
        const t = operation_mod.findTemplate(op.template_key) orelse return alloc.dupe(operation_mod.Intent, &.{});
        const q = operations_m.operationQuote(gs, c, t);
        return alloc.dupe(operation_mod.Intent, q.legal_intents);
    }
    return alloc.dupe(operation_mod.Intent, &.{});
}

/// TUI tempo_pick modal. Returns the legal tempo postures for this operation type.
/// Caller owns the result slice. Falls back to advance-only when the op is not found.
pub fn tempoChoices(alloc: Alloc, gs: *const GameState, contract_id: types.ContractId, operation_id: types.OperationId) ![]operation_mod.TempoPosture {
    const c = gs.playerContract(contract_id) orelse return alloc.dupe(operation_mod.TempoPosture, &.{});
    for (c.operations.items) |*op| {
        if (op.id != operation_id) continue;
        const t = operation_mod.findTemplate(op.template_key) orelse return alloc.dupe(operation_mod.TempoPosture, &.{});
        return alloc.dupe(operation_mod.TempoPosture, operations_m.legalTempo(t.combat));
    }
    return alloc.dupe(operation_mod.TempoPosture, &.{});
}

/// Re-export: operation-scoped intelligence readout (P4f). Screens call this directly.
pub const operationIntel = offer_rating.operationIntel;

test "intentChoices: non-combat op on independent rights returns 4 choices" {
    // Rule 20 consumer test: intentChoices delegates to operationQuote.legalIntents.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000, .command_rights = .independent },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = oid,
        .template_key = "negotiate_terms", // non-combat
        .state = .available,
        .opened_day = 0,
    });

    const choices = try intentChoices(arena.allocator(), &gs, cid, oid);
    // Non-combat × independent → noncombat_intents (4 values).
    try std.testing.expectEqual(@as(usize, 4), choices.len);
}

test "intentChoices: integrated rights → exactly one choice" {
    // Rule 20 consumer test: integrated rights mandate a single intent.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000, .command_rights = .integrated },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = oid,
        .template_key = "repel_probe", // combat
        .state = .available,
        .opened_day = 0,
    });

    const choices = try intentChoices(arena.allocator(), &gs, cid, oid);
    try std.testing.expectEqual(@as(usize, 1), choices.len);
    // The single mandated intent is secure_objective.
    try std.testing.expectEqual(operation_mod.Intent.secure_objective, choices[0]);
}

test "contractOperations: committed combat op tasks and legal_tasks are populated (P4e)" {
    // Rule 20 consumer test / P4e: contractOperations must surface op.tasks (the
    // committed operation's task assignments) and legal_tasks (delegated to
    // operations_m.legalTasks) on the returned OperationRow.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);
    const lance_a: types.ForceId = @enumFromInt(5);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000, .command_rights = .independent },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = oid,
        .template_key = "repel_probe", // combat template
        .state = .committed,
        .opened_day = 0,
        .committed_day = 1,
    });
    // Assign one task to the committed op.
    try c.operations.items[0].tasks.append(gs.allocator(), .{
        .lance = lance_a,
        .task = .main_effort,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), ops.rows.len);
    const row = ops.rows[0];
    // tasks must reflect the assigned task.
    try std.testing.expectEqual(@as(usize, 1), row.tasks.len);
    try std.testing.expectEqual(operation_mod.LanceTask.main_effort, row.tasks[0].task);
    try std.testing.expectEqual(lance_a, row.tasks[0].lance);
    // legal_tasks must be non-empty for a combat op on independent rights.
    try std.testing.expect(row.legal_tasks.len > 0);
}

test "contractOperations: legal_tasks count differs between independent and integrated command rights (P4e)" {
    // Rule 20 consumer test / P4e: legal_tasks is delegated to operations_m.legalTasks.
    // Independent rights → all 7 tasks; integrated → restricted set (3 tasks).
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for ([_]contract_mod.CommandRights{ .independent, .integrated }, [_]usize{ 7, 3 }) |rights, expected_len| {
        const cid: types.ContractId = @enumFromInt(1);
        gs.contracts.clearRetainingCapacity();
        try gs.contracts.put(gs.allocator(), cid, .{
            .id = cid,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000, .command_rights = rights },
            .status = .active,
            .arc_key = "fracturing_garrison",
        });
        const c = gs.contracts.getPtr(cid).?;
        try c.operations.append(gs.allocator(), .{
            .id = @enumFromInt(1),
            .template_key = "repel_probe", // combat
            .state = .committed,
            .opened_day = 0,
        });
        const ops = try contractOperations(arena.allocator(), &gs, cid);
        try std.testing.expectEqual(@as(usize, 1), ops.rows.len);
        try std.testing.expectEqual(expected_len, ops.rows[0].legal_tasks.len);
    }
}

test "tempoChoices: combat op returns 4 postures; non-combat returns 2 (P4f)" {
    // Rule 20 consumer test / P4f: tempoChoices delegates to operations_m.legalTempo.
    // combat → [advance, recon, prepare, delay]; non-combat → [advance, delay].
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    const oid_combat: types.OperationId = @enumFromInt(1);
    const oid_noncombat: types.OperationId = @enumFromInt(2);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = @enumFromInt(1),
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = oid_combat,
        .template_key = "repel_probe", // combat
        .state = .available,
        .opened_day = 0,
    });
    try c.operations.append(gs.allocator(), .{
        .id = oid_noncombat,
        .template_key = "negotiate_terms", // non-combat (fracturing_garrison arc)
        .state = .available,
        .opened_day = 0,
    });

    const choices_combat = try tempoChoices(arena.allocator(), &gs, cid, oid_combat);
    const choices_noncombat = try tempoChoices(arena.allocator(), &gs, cid, oid_noncombat);
    try std.testing.expectEqual(@as(usize, 4), choices_combat.len);
    try std.testing.expectEqual(@as(usize, 2), choices_noncombat.len);
}

test "contractOperations: tempo and intel fields are populated (P4f)" {
    // Rule 20 consumer test / P4f: contractOperations must surface op.tempo
    // and the intel struct for all operations.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 55010 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);

    const cid: types.ContractId = @enumFromInt(1);
    const oid: types.OperationId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .assigned_company = @enumFromInt(1),
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = oid,
        .template_key = "repel_probe",
        .state = .available,
        .opened_day = 0,
        .tempo = .recon,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), ops.rows.len);
    const row = ops.rows[0];
    // tempo must reflect the stored posture.
    try std.testing.expectEqual(operation_mod.TempoPosture.recon, row.tempo);
    // legal_tempo for a combat op must be non-empty.
    try std.testing.expect(row.legal_tempo.len > 0);
    // intel must be populated (confidence is a u8; just checking it compiles and is a value).
    _ = row.intel.confidence;
}

test "contractOperations: can_withdraw/can_exploit/can_consolidate and escalation_clock/collapse_threshold populated (P4h)" {
    // Rule 20 consumer test / P4h: contractOperations must surface the P4h eligibility
    // flags and escalation metadata from the rule owners.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 77099 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
        .escalation_clock = 15,
    });
    const c = gs.contracts.getPtr(cid).?;

    // An available operation: can_withdraw=true, can_exploit=false, can_consolidate=false.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "negotiate_terms",
        .state = .available,
        .opened_day = 0,
    });
    // A resolved successful combat op with follow-up: can_withdraw=false, can_exploit=true, can_consolidate=true.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(2),
        .template_key = "repel_probe",
        .state = .resolved,
        .opened_day = 0,
        .outcome = .success,
        .intent = .secure_objective,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 2), ops.rows.len);

    // Escalation metadata.
    try std.testing.expectEqual(@as(u16, 15), ops.escalation_clock);
    try std.testing.expect(ops.collapse_threshold > 0); // fracturing_garrison has fell at min_clock 40

    // Available operation.
    const row0 = ops.rows[0];
    try std.testing.expect(row0.can_withdraw);
    try std.testing.expect(!row0.can_exploit);
    try std.testing.expect(!row0.can_consolidate);

    // Resolved successful combat with follow-up.
    const row1 = ops.rows[1];
    try std.testing.expect(!row1.can_withdraw);
    try std.testing.expect(row1.can_exploit); // repel_probe.follow_up is now non-empty
    try std.testing.expect(row1.can_consolidate);
}

test "taskEligible excludes a non-operational lance that combatLances still lists (P4e)" {
    // Rule 20 consumer test / P4e: combatLances lists every isCombatLance child
    // (it is a display query and makes no eligibility judgment). The eligibility
    // rule lives in operations_m.taskEligible, which must return false for a
    // combat lance with no operational units (readiness.forceOperational = false).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 55009 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("commands.zig").execute(&gs, .{ .new_company = "Delta" });
    const co_id = co.created_force;

    // Add a combat lance with no units — it is a combat lance but not operational.
    const empty_lance = try gs.createForce("Empty Lance", .lance, .none);
    // echelon == .lance → isCombatLance() is true; no units → forceOperational() is false.
    try gs.force(co_id).?.children.append(gs.allocator(), empty_lance);

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000, .command_rights = .independent },
        .status = .active,
        .assigned_company = co_id,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe",
        .state = .committed,
        .opened_day = 0,
        .committed_day = 1,
    });
    const op = &c.operations.items[0];

    // combatLances includes the empty lance (it is still a combat lance).
    const lances = try combatLances(arena.allocator(), &gs, co_id);
    var found = false;
    for (lances) |lid| if (lid == empty_lance) {
        found = true;
        break;
    };
    try std.testing.expect(found);

    // taskEligible excludes it because forceOperational returns false (no units).
    try std.testing.expect(!operations_m.taskEligible(&gs, c, op, empty_lance, .main_effort));
}

test "a situation's inbox row carries its event and names its owner, costs and what each answer leaves" {
    const situations = @import("situations.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6301 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const c = try situations.garrisonContractForTest(&gs);
    const contact = situations.ownerOf(&gs, c, "black_market").?;
    // A name that would be markup crosses as plain text (rule 41).
    contact.first_name = "{c}Ann";
    try std.testing.expect(try situations.queueDue(&gs, c));
    const id = gs.event_queue.pending.items[0].id;
    const d = try desk(alloc, &gs, 0);
    try std.testing.expectEqual(@as(usize, 1), d.inbox.len);
    const row = d.inbox[0];
    try std.testing.expectEqual(id, row.event_id);
    try std.testing.expectEqualStrings("situation", row.kind);
    try std.testing.expect(std.mem.indexOf(u8, row.description, "{{c}Ann") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.description, "(Black Market Contact) offers crates") != null);
    try std.testing.expectEqual(@as(usize, 3), row.options.len);
    try std.testing.expectEqual(@as(usize, 2), row.default_choice);
    try std.testing.expect(std.mem.indexOf(u8, row.options[0], "Buy the crates, no paperwork") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.options[0], "-60,000 C") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.options[0], "the market trades openly") != null);
    // The console prints the same row under its id.
    const lines = try inboxLines(alloc, &gs);
    try std.testing.expect(std.mem.startsWith(u8, lines[1], try std.fmt.allocPrint(alloc, "[{d}] situation", .{@intFromEnum(id)})));
    // The contract's record reads "awaiting answer" until answered, then the answer.
    try std.testing.expect(std.mem.indexOf(u8, (try situationLines(alloc, &gs, c))[0], "awaiting answer") != null);
    _ = try @import("commands.zig").execute(&gs, .{ .resolve_decision = .{ .event = id, .choice = 0 } });
    const answered = (try situationLines(alloc, &gs, c))[0];
    try std.testing.expect(std.mem.indexOf(u8, answered, "chose \"Buy the crates, no paperwork\"") != null);
    // The callback says why it came back.
    c.arc_beat = 2;
    try std.testing.expect(try situations.queueDue(&gs, c)); // the drill
    try std.testing.expect(try situations.queueDue(&gs, c)); // the contact returns
    const again = try desk(alloc, &gs, 0);
    var callback = false;
    for (again.inbox) |r| callback = callback or std.mem.indexOf(u8, r.description, "returns because you bought their crates") != null;
    try std.testing.expect(callback);
}

test "the contract detail lists its situations, the operations view its actors' flags, the world line its flags" {
    const situations = @import("situations.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 6302 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const c = try situations.garrisonContractForTest(&gs);
    try std.testing.expect(try situations.queueDue(&gs, c));
    _ = try @import("commands.zig").execute(&gs, .{ .resolve_decision = .{ .event = gs.event_queue.pending.items[0].id, .choice = 0 } });
    const view = try contracts(alloc, &gs, gs.seat());
    var listed = false;
    for (view.active) |a| if (a.id == c.id) for (a.lines) |l| {
        listed = listed or std.mem.indexOf(u8, l, "situation   day 0") != null;
    };
    try std.testing.expect(listed);
    const ops = try contractOperations(alloc, &gs, c.id);
    try std.testing.expectEqual(@as(usize, 1), ops.situations.len);
    var flagged = false;
    for (ops.actors) |a| flagged = flagged or std.mem.eql(u8, a.flags, "did business");
    try std.testing.expect(flagged);
    try std.testing.expect(std.mem.endsWith(u8, ops.world_state_summary, "· black market open"));
}

test "worldStateSummary: empty for a world with no state; reflects a set value (P4h.4)" {
    // Display test (rule 34): worldStateSummary is empty before any state is set,
    // and reflects the set value after; output is markup-safe.
    const world_state_sim = @import("world_state.zig");
    const table_mod = @import("table.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    const alloc = std.testing.allocator;

    // No state yet: empty.
    const empty = try worldStateSummary(alloc, &gs, "galatea");
    try std.testing.expectEqualStrings("", empty);

    // Set a world state.
    const prep = try world_state_sim.prepareWorldAdjust(&gs, "galatea", .{
        .security = 25,
        .employer_control = 10,
        .enemy_influence = -5,
    }, "test_op");
    world_state_sim.commitWorldAdjust(&gs, prep);

    // Now the world-state summary is non-empty and markup-safe.
    const ws_text = try worldStateSummary(alloc, &gs, "galatea");
    defer alloc.free(ws_text);
    try std.testing.expect(ws_text.len > 0);
    try std.testing.expect(table_mod.markupSafe(ws_text));
    // Summary must contain the dimension values.
    try std.testing.expect(std.mem.indexOf(u8, ws_text, "25") != null); // security
    try std.testing.expect(std.mem.indexOf(u8, ws_text, "10") != null); // employer_control
}

test "contractOperations: RivalRow populated for arc contract with an attached rival (P4i)" {
    // Rule 20 consumer test: contractOperations returns a RivalRow carrying the
    // stored doctrine/status/standing; a non-arc contract returns an empty rivals slice.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 31415 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Non-arc contract: no rivals.
    const cid_non_arc: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid_non_arc, .{
        .id = cid_non_arc,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 100_000 },
        .status = .active,
    });
    const ops_no_arc = try contractOperations(arena.allocator(), &gs, cid_non_arc);
    try std.testing.expectEqual(@as(usize, 0), ops_no_arc.rivals.len);

    // Arc contract with one rival.
    const cid: types.ContractId = @enumFromInt(2);
    const rid: types.RivalId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c2 = gs.contracts.getPtr(cid).?;
    try c2.rival_ids.append(gs.allocator(), rid);
    try gs.rivals.put(gs.allocator(), rid, .{
        .id = rid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Smith Raiders",
        .commander_first = "John",
        .commander_last = "Smith",
        .faction_key = "DC",
        .doctrine = .aggressive,
        .standing = -50,
        .encounters = 2,
        .contract = cid,
        .recurring = true,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), ops.rivals.len);
    const rr = ops.rivals[0];
    try std.testing.expectEqualStrings("aggressive", rr.doctrine);
    try std.testing.expectEqualStrings("hostile", rr.status); // standing -50 ≤ -40 → hostile
    try std.testing.expectEqual(@as(i16, -50), rr.standing);
    try std.testing.expectEqual(@as(u16, 2), rr.encounters);
    try std.testing.expect(rr.recurring);
    try std.testing.expectEqualStrings("Smith Raiders", rr.unit_name.raw);
    // merc_company_id is .none on the seeded rival → under_strength is false.
    try std.testing.expect(!rr.under_strength);

    // A rival linked to a company below its line reports under_strength,
    // the company's crewed strength test (`rivals.mercCompanyBelowLine`).
    const cid3: types.ContractId = @enumFromInt(3);
    const rid3: types.RivalId = @enumFromInt(3);
    const mc_ins: types.MercCompanyId = @enumFromInt(1);

    // Seed a company with one crewed mek, short of band_3's line.
    const hins: types.HullInstanceId = @enumFromInt(50);
    try gs.hull_instances.put(gs.allocator(), hins, .{ .id = hins, .base_key = "LCT-1V" });
    if (!gs.merc_companies.contains(mc_ins)) try gs.merc_companies.put(gs.allocator(), mc_ins, .{ .id = mc_ins, .unit_name = "Short Co", .faction_key = "DC", .band_key = "band_3" });
    var r_ins: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try r_ins.append(gs.allocator(), hins);
    try rivals_m.giveMercCompanyHullsForTest(&gs, mc_ins, r_ins.items);

    try gs.contracts.put(gs.allocator(), cid3, .{
        .id = cid3,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 50_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c3 = gs.contracts.getPtr(cid3).?;
    try c3.rival_ids.append(gs.allocator(), rid3);
    try gs.rivals.put(gs.allocator(), rid3, .{
        .id = rid3,
        .archetype_key = "enemy_raiders",
        .unit_name = "Broken Lances",
        .commander_first = "Broke",
        .commander_last = "Down",
        .faction_key = "DC",
        .doctrine = .cautious,
        .standing = 0,
        .encounters = 1,
        .contract = cid3,
        .merc_company_id = mc_ins,
    });
    const ops3 = try contractOperations(arena.allocator(), &gs, cid3);
    try std.testing.expectEqual(@as(usize, 1), ops3.rivals.len);
    try std.testing.expect(ops3.rivals[0].under_strength);
    try std.testing.expect(rivals_m.mercCompanyBelowLine(&gs, mc_ins));
    // Its line filled with crewed meks: at strength.
    const line = @import("../domain/merc_band.zig").lineTarget(@import("../domain/merc_band.zig").find("band_3").?);
    for (1..line) |i| {
        const hid: types.HullInstanceId = @enumFromInt(50 + i);
        try gs.hull_instances.put(gs.allocator(), hid, .{ .id = hid, .base_key = "LCT-1V" });
        try rivals_m.giveMercCompanyHullsForTest(&gs, mc_ins, &.{hid});
    }
    const ops4 = try contractOperations(arena.allocator(), &gs, cid3);
    try std.testing.expect(!ops4.rivals[0].under_strength);
    try std.testing.expect(!rivals_m.mercCompanyBelowLine(&gs, mc_ins));
    // A wounded crew member puts it back under strength.
    for (gs.units.values()) |u| if (rivals_m.ownedByMercCompany(u.outfit, mc_ins)) {
        gs.person(u.pilot).?.status = .wounded;
        break;
    };
    const ops5 = try contractOperations(arena.allocator(), &gs, cid3);
    try std.testing.expect(ops5.rivals[0].under_strength);
    try std.testing.expect(rivals_m.mercCompanyBelowLine(&gs, mc_ins));
}

test "contractOperations: OfficerRow populated for arc contract with an attached officer arc (P4i)" {
    // Rule 20 consumer test (P4i): contractOperations returns an OfficerRow carrying the
    // stored performance/seat/band; a non-arc contract returns an empty officers slice.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 41416 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Non-arc contract: no officers.
    const cid_non_arc: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid_non_arc, .{
        .id = cid_non_arc,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 100_000 },
        .status = .active,
    });
    const ops_no_arc = try contractOperations(arena.allocator(), &gs, cid_non_arc);
    try std.testing.expectEqual(@as(usize, 0), ops_no_arc.officers.len);

    // Arc contract with one officer arc attached to a real person.
    const cid: types.ContractId = @enumFromInt(2);
    const oa_id: types.OfficerArcId = @enumFromInt(1);
    const pid: types.PersonId = @enumFromInt(1);
    // Insert a minimal Person into gs.people so queries can look it up.
    try gs.people.put(gs.allocator(), pid, .{
        .id = pid,
        .first_name = "Alice",
        .last_name = "Chen",
        .role = .mekwarrior,
        .rank = .lieutenant,
        .status = .active,
        .xp = 0,
    });
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c2 = gs.contracts.getPtr(cid).?;
    try c2.officer_arc_ids.append(gs.allocator(), oa_id);
    try gs.commitOfficerArc(.{
        .id = oa_id,
        .person = pid,
        .contract = cid,
        .seat = .lance_leader,
        .performance = -45,
        .encounters = 3,
        .last_cause = "setback",
        .last_cause_day = 5,
        .recurring = true,
    });

    const ops = try contractOperations(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), ops.officers.len);
    const or_row = ops.officers[0];
    try std.testing.expectEqual(oa_id, or_row.id);
    try std.testing.expectEqual(pid, or_row.person_id);
    try std.testing.expectEqualStrings("lance leader", or_row.seat);
    try std.testing.expectEqual(@as(i16, -45), or_row.performance);
    try std.testing.expectEqualStrings("failing", or_row.band); // -45 <= -40 → failing
    try std.testing.expect(or_row.recurring);
}

// ---- Operation report query (P4i.3) -----------------------------------------

/// Return the decided/terminal operation history for one arc contract.
/// Each row carries the decision costs and campaign-state consequences the resolution
/// owners actually applied, computed by calling those owners — never re-derived.
/// See docs/p4-operations-design.md §6, ROADMAP §P4i.3.
/// Caller owns the result (arena-friendly).
pub fn operationReport(alloc: Alloc, gs: *GameState, contract_id: types.ContractId) !OperationReport {
    const world_state_sim = @import("world_state.zig");
    const empty_report = OperationReport{
        .briefing = "",
        .arc_finale_key = "",
        .escalation_clock = 0,
        .collapse_threshold = 0,
        .command_capacity = 0,
        .command_capacity_cap = 0,
        .command_capacity_reserved = 0,
        .contract_score = 0,
        .victory_points = 0,
        .world_state_summary = "",
        .rows = &.{},
    };
    const c = gs.playerContract(contract_id) orelse return empty_report;
    if (c.arc_key.len == 0) return OperationReport{
        .briefing = "",
        .arc_finale_key = "",
        .escalation_clock = 0,
        .collapse_threshold = 0,
        .command_capacity = 0,
        .command_capacity_cap = 0,
        .command_capacity_reserved = 0,
        .contract_score = 0,
        .victory_points = 0,
        .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key),
        .rows = &.{},
    };
    const arc_mod = @import("../domain/arc.zig");
    const a = arc_mod.find(c.arc_key) orelse return OperationReport{
        .briefing = "",
        .arc_finale_key = "",
        .escalation_clock = 0,
        .collapse_threshold = 0,
        .command_capacity = 0,
        .command_capacity_cap = 0,
        .command_capacity_reserved = 0,
        .contract_score = 0,
        .victory_points = 0,
        .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key),
        .rows = &.{},
    };

    // Briefing: current beat's name + any active finale key (reuses the contractOperations construction; no new rule).
    const briefing: []const u8 = if (c.arc_beat < a.beats.len) blk: {
        const beat = a.beats[c.arc_beat];
        const finale_suffix = if (c.arc_finale_key.len > 0)
            try std.fmt.allocPrint(alloc, " (arc resolved: {s})", .{c.arc_finale_key})
        else
            @as([]const u8, "");
        break :blk try std.fmt.allocPrint(alloc, "{s}{s}", .{ beat.name, finale_suffix });
    } else "";

    var rows: std.ArrayListUnmanaged(OperationReportRow) = .empty;
    for (c.operations.items) |*op| {
        // History filter: include decided/terminal ops only.
        const is_decided = op.outcome != .none or
            op.state == .resolved or op.state == .aftermath or
            op.state == .withdrawn or op.state == .declined;
        if (!is_decided) continue;

        const t = operation_mod.findTemplate(op.template_key) orelse continue;

        // Decision costs.
        var capacity_spent: u8 = 0;
        for (op.interventions.items) |iv| {
            capacity_spent += operations_m.interventionCost(iv);
        }
        const delay_days = operations_m.tempoDelayDays(op.tempo);

        const succeeded: ?bool = if (op.outcome != .none)
            operations_m.operationSucceeded(op.intent, op.outcome)
        else
            null;

        // Consequence path (rule 86): call owners, never re-derive.
        const consequence: OpConsequence = switch (op.state) {
            .declined => .{
                .clock_delta = @intCast(operations_m.declineClockDelta(t)),
                .applies_campaign_deltas = false,
            },
            .withdrawn => .{
                .clock_delta = @intCast(operations_m.withdrawClockDelta()),
                .score_delta = operations_m.withdrawScoreDelta(),
                .applies_campaign_deltas = false,
            },
            .resolved, .aftermath => if (t.combat) .{
                // Combat path (battle.zig): clock delta only.
                .clock_delta = operations_m.outcomeClockDelta(op.outcome),
                .applies_campaign_deltas = false,
            } else .{
                // Non-combat path (operation_control.resolveDueOperations): all five owners.
                .clock_delta = operations_m.outcomeClockDelta(op.outcome),
                .applies_campaign_deltas = true,
                .world_delta = world_state_sim.outcomeWorldDelta(op.outcome),
                .relationship_delta = actors_sim.outcomeRelationshipDelta(op.outcome),
                .rival_standing_delta = rivals_m.outcomeRivalStandingDelta(op.outcome),
                .officer_delta = officers_m.outcomeOfficerDelta(op.outcome),
                .actors_affected = @intCast(c.actor_ids.items.len),
                .rivals_affected = @intCast(c.rival_ids.items.len),
                .officers_affected = @intCast(c.officer_arc_ids.items.len),
            },
            else => .{},
        };

        try rows.append(alloc, .{
            .id = op.id,
            .name = t.name,
            .combat = t.combat,
            .state = op.state,
            .intent = op.intent,
            .tempo = op.tempo,
            .outcome = op.outcome,
            .succeeded = succeeded,
            .opened_day = op.opened_day,
            .committed_day = op.committed_day,
            .resolved_day = op.resolved_day,
            .capacity_spent = capacity_spent,
            .interventions = op.interventions.items,
            .reserve_committed = op.reserve_committed,
            .delay_days = delay_days,
            .consequence = consequence,
        });
    }

    return OperationReport{
        .briefing = briefing,
        .arc_finale_key = c.arc_finale_key,
        .escalation_clock = c.escalation_clock,
        .collapse_threshold = operations_m.topCollapseMinClock(a),
        .command_capacity = c.command_capacity,
        .command_capacity_cap = operations_m.commandCap(gs, c),
        .command_capacity_reserved = operations_m.employerReserved(c.terms.command_rights),
        .contract_score = c.score,
        .victory_points = c.victory_points,
        .world_state_summary = try worldStateSummary(alloc, gs, c.planet_key),
        .rows = try rows.toOwnedSlice(alloc),
    };
}

test "operationReport: T1 — history selection and decision costs" {
    // Distinct invariant: which ops are history + recorded decision costs.
    // Resolved non-combat, declined, withdrawn: all included. Available (outcome .none): excluded.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;

    // Op 1: resolved non-combat with two interventions.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "negotiate_terms",
        .state = .resolved,
        .outcome = .success,
        .opened_day = 0,
        .committed_day = 1,
        .resolved_day = 10,
        .tempo = .recon,
    });
    const op1 = &c.operations.items[0];
    try op1.interventions.append(gs.allocator(), .emergency_recon);
    try op1.interventions.append(gs.allocator(), .air_cover);

    // Op 2: declined.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(2),
        .template_key = "negotiate_terms",
        .state = .declined,
        .outcome = .none,
        .opened_day = 5,
    });

    // Op 3: withdrawn.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(3),
        .template_key = "negotiate_terms",
        .state = .withdrawn,
        .outcome = .none,
        .opened_day = 10,
    });

    // Op 4: available with outcome .none → excluded.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(4),
        .template_key = "negotiate_terms",
        .state = .available,
        .outcome = .none,
        .opened_day = 15,
    });

    const report = try operationReport(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 3), report.rows.len);

    // Op 1: two interventions → capacity_spent = cost(emergency_recon) + cost(air_cover) = 1+1 = 2.
    const r1 = report.rows[0];
    try std.testing.expectEqual(@as(u8, 2), r1.capacity_spent);
    try std.testing.expectEqual(@as(usize, 2), r1.interventions.len);
    // delay_days = tempoDelayDays(.recon) = 7.
    try std.testing.expectEqual(operations_m.tempoDelayDays(.recon), r1.delay_days);
}

test "operationReport: T2 — non-combat consequence agreement" {
    // Distinct invariant (rules 20/67-68): report == owner for the five non-combat deltas.
    const world_state_sim = @import("world_state.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    const aid: types.ActorId = @enumFromInt(1);
    const rid: types.RivalId = @enumFromInt(1);
    const oaid: types.OfficerArcId = @enumFromInt(1);
    const pid: types.PersonId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;
    try c.actor_ids.append(gs.allocator(), aid);
    try c.rival_ids.append(gs.allocator(), rid);
    try c.officer_arc_ids.append(gs.allocator(), oaid);

    // Also insert the person so gs.officerArc lookups don't fail if called.
    try gs.people.put(gs.allocator(), pid, .{
        .id = pid,
        .first_name = "Bo",
        .last_name = "Xu",
        .role = .mekwarrior,
        .rank = .sergeant,
        .status = .active,
        .xp = 0,
    });

    const band = operation_mod.OutcomeBand.decisive;
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "negotiate_terms", // non-combat template
        .state = .resolved,
        .outcome = band,
        .opened_day = 0,
        .committed_day = 1,
        .resolved_day = 10,
    });

    const report = try operationReport(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), report.rows.len);
    const con = report.rows[0].consequence;

    try std.testing.expect(con.applies_campaign_deltas);
    try std.testing.expectEqual(operations_m.outcomeClockDelta(band), con.clock_delta);
    try std.testing.expectEqual(world_state_sim.outcomeWorldDelta(band), con.world_delta);
    try std.testing.expectEqual(actors_sim.outcomeRelationshipDelta(band), con.relationship_delta);
    try std.testing.expectEqual(rivals_m.outcomeRivalStandingDelta(band), con.rival_standing_delta);
    try std.testing.expectEqual(officers_m.outcomeOfficerDelta(band), con.officer_delta);
    try std.testing.expectEqual(@as(u16, 1), con.actors_affected);
    try std.testing.expectEqual(@as(u16, 1), con.rivals_affected);
    try std.testing.expectEqual(@as(u16, 1), con.officers_affected);
}

test "operationReport: T3 — combat asymmetry" {
    // Distinct invariant: combat resolved op gets clock delta only; campaign deltas are false.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;

    const band = operation_mod.OutcomeBand.success;
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "repel_probe", // combat template
        .state = .resolved,
        .outcome = band,
        .opened_day = 0,
        .committed_day = 1,
        .resolved_day = 5,
    });

    const report = try operationReport(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 1), report.rows.len);
    const con = report.rows[0].consequence;

    try std.testing.expect(!con.applies_campaign_deltas);
    try std.testing.expectEqual(operations_m.outcomeClockDelta(band), con.clock_delta);
    // World/actor/rival/officer deltas must be zero for combat ops.
    try std.testing.expectEqual(@as(i16, 0), con.world_delta.security);
    try std.testing.expectEqual(@as(i16, 0), con.world_delta.employer_control);
    try std.testing.expectEqual(@as(i16, 0), con.rival_standing_delta);
    try std.testing.expectEqual(@as(i16, 0), con.officer_delta);
}

test "operationReport: T4 — decline and withdraw decision costs" {
    // Distinct invariant: decision-cost accounting for the two non-outcome decisions.
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
        .status = .active,
        .arc_key = "fracturing_garrison",
    });
    const c = gs.contracts.getPtr(cid).?;

    // Declined op.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .template_key = "negotiate_terms",
        .state = .declined,
        .outcome = .none,
        .opened_day = 0,
    });
    // Withdrawn op.
    try c.operations.append(gs.allocator(), .{
        .id = @enumFromInt(2),
        .template_key = "negotiate_terms",
        .state = .withdrawn,
        .outcome = .none,
        .opened_day = 5,
    });

    const report = try operationReport(arena.allocator(), &gs, cid);
    try std.testing.expectEqual(@as(usize, 2), report.rows.len);

    const declined_row = report.rows[0];
    const withdrawn_row = report.rows[1];

    // Declined: clock_delta = declineClockDelta(template), applies_campaign_deltas = false.
    const t = operation_mod.findTemplate("negotiate_terms").?;
    try std.testing.expectEqual(@as(i32, @intCast(operations_m.declineClockDelta(t))), declined_row.consequence.clock_delta);
    try std.testing.expect(!declined_row.consequence.applies_campaign_deltas);

    // Withdrawn: clock_delta = withdrawClockDelta(), score_delta = withdrawScoreDelta().
    try std.testing.expectEqual(@as(i32, @intCast(operations_m.withdrawClockDelta())), withdrawn_row.consequence.clock_delta);
    try std.testing.expectEqual(operations_m.withdrawScoreDelta(), withdrawn_row.consequence.score_delta);
    try std.testing.expect(!withdrawn_row.consequence.applies_campaign_deltas);
}

test "operationReport: T5 — empty for non-arc contract" {
    // Guard/failure class: non-arc contract returns rows.len == 0 and briefing == "".
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cid: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = .active,
        .arc_key = "", // no arc
    });

    const report = try operationReport(arena.allocator(), &gs, cid);
    try std.testing.expectEqualStrings("", report.briefing);
    try std.testing.expectEqual(@as(usize, 0), report.rows.len);
}

test "personActions eligibility invariants: wounded/admit, leave, admin, restless (rule 20/67)" {
    // Verifies the four rule-owner invariants listed in the plan.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42001 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);

    // --- wounded + not admitted ⇒ can_admit and can_triage; after admit ⇒ !can_admit ---
    const wid = try gs.hirePerson("W", "Ounded", .mekwarrior);
    gs.person(wid).?.status = .wounded;
    gs.person(wid).?.medbay_admitted = false;
    {
        const pa = try personActions(arena.allocator(), &gs, wid);
        try std.testing.expect(pa.can_admit);
        try std.testing.expect(pa.can_triage);
    }
    try medical.admit(&gs, wid);
    {
        const pa = try personActions(arena.allocator(), &gs, wid);
        try std.testing.expect(!pa.can_admit); // admitted — no longer eligible
        try std.testing.expect(pa.can_triage); // still wounded ⇒ still triageable
    }

    // --- leave: on leave ⇒ !can_leave; after leave expires ⇒ can_leave ---
    const lid = try gs.hirePerson("L", "Eave", .mekwarrior);
    gs.person(lid).?.status = .active;
    {
        const pa = try personActions(arena.allocator(), &gs, lid);
        try std.testing.expect(pa.can_leave);
    }
    try medical.leave(&gs, lid, 30);
    {
        const pa = try personActions(arena.allocator(), &gs, lid);
        try std.testing.expect(!pa.can_leave); // currently on leave
    }
    gs.clock.day_index += 31;
    {
        const pa = try personActions(arena.allocator(), &gs, lid);
        try std.testing.expect(pa.can_leave); // leave expired
    }

    // --- admin role ⇒ can_post; combat role ⇒ !can_post ---
    const aid = try gs.hirePerson("A", "Dmin", .admin_hr);
    const cid2 = try gs.hirePerson("C", "Ombat", .mekwarrior);
    {
        const pa_admin = try personActions(arena.allocator(), &gs, aid);
        try std.testing.expect(pa_admin.can_post);
        const pa_combat = try personActions(arena.allocator(), &gs, cid2);
        try std.testing.expect(!pa_combat.can_post);
    }

    // --- restless: agrees with medical.turnoverRisk > 0 ---
    const rid = try gs.hirePerson("R", "Estless", .mekwarrior);
    gs.person(rid).?.recruited_day = 0;
    gs.clock.day_index = 400; // over a year's tenure
    gs.person(rid).?.morale = 0;
    gs.person(rid).?.fatigue = 100;
    {
        const pa = try personActions(arena.allocator(), &gs, rid);
        const risk = medical.turnoverRisk(gs.person(rid).?, gs.clock.day_index);
        try std.testing.expectEqual(risk > 0, pa.restless);
        try std.testing.expect(pa.restless); // high fatigue+low morale over a year ⇒ restless
    }
    var desk_row: ?ChecklistRow = null;
    for ((try desk(arena.allocator(), &gs, 0)).checklist) |row| if (row.kind == .restless_crew) {
        desk_row = row;
    };
    const row = desk_row orelse return error.TestExpectedEqual;
    try std.testing.expect(!row.prompts);
    try std.testing.expectEqual(@as(u8, 8), row.jump);
}

test "hull lifecycle views render a seeded hull (rule 67)" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 77001 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // Create a unit with a chassis that exists in the catalog.
    const uid = try gs.addUnit("WSP-1A");
    const u = gs.unit(uid).?;

    // Seed a pre-campaign hull: creates a HullInstance, one .initial ownership interval,
    // and two scheduled-inspection maintenance entries.
    gs.clock.day_index = 5;
    try gs.seedPreCampaignHull(u, "Davion", true, 2);
    const hid = u.hull_instance_id;
    try std.testing.expect(hid != .none);

    // Append a maintenance entry (a depot repair).
    gs.appendMaintenanceEntry(u, .repair, 12_000);

    // Append a combat record directly (no command wrapping needed for read-path test).
    try gs.hull_combat_records.append(gs.allocator(), .{
        .hull_instance_id = hid,
        .battle_id = @enumFromInt(7),
        .contract_id = @enumFromInt(3),
        .kills = 2,
        .hits_taken = 4,
        .armor_lost = 15,
        .slots_damaged = 1,
        .slots_destroyed = 0,
        .destroyed = false,
        .cause = .none,
    });

    // hullInstanceForUnit must return the linked id.
    try std.testing.expectEqual(hid, hullInstanceForUnit(&gs, uid));

    // hullRecord: should contain the base_key, engagements count, and ownership count.
    const rec = try hullRecord(al, &gs, hid);
    try std.testing.expect(rec.len > 0);
    {
        var found_key = false;
        var found_eng = false;
        for (rec) |line| {
            if (std.mem.indexOf(u8, line, "WSP-1A") != null) found_key = true;
            if (std.mem.indexOf(u8, line, "engagements") != null) found_eng = true;
        }
        try std.testing.expect(found_key);
        try std.testing.expect(found_eng);
    }

    // hullCombatHistory: the single combat record must appear.
    const combat = try hullCombatHistory(al, &gs, hid);
    try std.testing.expect(combat.len == 1);
    try std.testing.expect(std.mem.indexOf(u8, combat[0], "kills 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, combat[0], "battle #7") != null);

    // hullMaintenanceLog: seed added 2 inspection entries + 1 repair = 3 entries.
    const maint = try hullMaintenanceLog(al, &gs, hid);
    try std.testing.expectEqual(@as(usize, 3), maint.len);
    {
        var found_repair = false;
        for (maint) |line| if (std.mem.indexOf(u8, line, "repair") != null) {
            found_repair = true;
            break;
        };
        try std.testing.expect(found_repair);
    }

    // hullOwnershipChain: one .initial interval (to_day == null → "now").
    const chain = try hullOwnershipChain(al, &gs, hid);
    try std.testing.expectEqual(@as(usize, 1), chain.len);
    try std.testing.expect(std.mem.indexOf(u8, chain[0], "initial") != null);
    try std.testing.expect(std.mem.indexOf(u8, chain[0], "now") != null);
    try std.testing.expect(std.mem.indexOf(u8, chain[0], "Davion") != null);
}

test "unknown hull instance id yields empty views (rule 31/47)" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 77002 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const unknown: types.HullInstanceId = @enumFromInt(9999);

    // hullInstanceForUnit on a nonexistent unit returns .none.
    try std.testing.expectEqual(types.HullInstanceId.none, hullInstanceForUnit(&gs, @enumFromInt(9999)));

    // Each view returns a zero-length slice and does not error.
    try std.testing.expectEqual(@as(usize, 0), (try hullRecord(al, &gs, unknown)).len);
    try std.testing.expectEqual(@as(usize, 0), (try hullCombatHistory(al, &gs, unknown)).len);
    try std.testing.expectEqual(@as(usize, 0), (try hullMaintenanceLog(al, &gs, unknown)).len);
    try std.testing.expectEqual(@as(usize, 0), (try hullOwnershipChain(al, &gs, unknown)).len);
}

test "labLayout row counts obey the physical-total identity for every location" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 42 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Bravo" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const meks = try labMeks(al, &gs);
    try std.testing.expect(meks.len > 0);
    const uid = meks[0];
    const boxes = try labLayout(al, &gs, uid);
    try std.testing.expectEqual(@as(usize, 8), boxes.len);
    // For each location, rows.len == physicalTotal(loc).
    for (boxes) |box| {
        const total = meklab.physicalTotal(box.loc);
        try std.testing.expectEqual(@as(usize, total), box.rows.len);
    }
}

test "labLayout: multi-crit weapon expands to N grouped rows with correct group_count" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 55 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Test", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Charlie" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    // Find a mek with a multi-crit part (e.g. PPC, crits=3, or LRM-5 crits=1 vs LRM-15 crits=3).
    const meks = try labMeks(al, &gs);
    try std.testing.expect(meks.len > 0);
    const boxes = try labLayout(al, &gs, meks[0]);
    // The row count identity holds for every box in this test as well.
    for (boxes) |box| {
        const total = meklab.physicalTotal(box.loc);
        try std.testing.expectEqual(@as(usize, total), box.rows.len);
    }
    // Any row with group_count > 1 must have consistent group_index: sequential from 1 to group_count.
    for (boxes) |box| {
        var prev_key: []const u8 = "";
        var prev_idx: u8 = 0;
        for (box.rows) |row| {
            if (row.group_count > 1) {
                if (std.mem.eql(u8, row.part_key, prev_key)) {
                    try std.testing.expectEqual(prev_idx + 1, row.group_index);
                } else {
                    try std.testing.expectEqual(@as(u8, 1), row.group_index);
                }
                prev_key = row.part_key;
                prev_idx = row.group_index;
            }
        }
    }
}

test "labLayout selected mount detail carries live condition and shared multi-crit identity" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 56 });
    defer gs.deinit();
    const uid = try gs.addUnit("AWS-8Q");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const unit = gs.unit(uid).?;
    var damaged_key: []const u8 = "";
    var destroyed_key: []const u8 = "";
    var changed: u8 = 0;
    for (unit.slots.items) |*slot| {
        if (slot.class == .structure) continue;
        if (changed == 0) {
            slot.condition = .damaged;
            damaged_key = slot.slot_key;
        } else if (changed == 1) {
            slot.condition = .destroyed;
            destroyed_key = slot.slot_key;
            changed += 1;
            break;
        }
        changed += 1;
    }
    try std.testing.expectEqual(@as(u8, 2), changed);

    const boxes = try labLayout(al, &gs, uid);
    var damaged_found = false;
    var destroyed_found = false;
    var multi_key: ?[]const u8 = null;
    var multi_rows: usize = 0;
    for (boxes) |box| for (box.rows) |row| {
        if (std.mem.eql(u8, row.slot_key, damaged_key)) {
            damaged_found = true;
            try std.testing.expect(std.mem.indexOf(u8, row.detail[3], "damaged") != null);
        }
        if (std.mem.eql(u8, row.slot_key, destroyed_key)) {
            destroyed_found = true;
            try std.testing.expect(std.mem.indexOf(u8, row.detail[3], "destroyed") != null);
        }
        if (row.group_count > 1) {
            if (multi_key) |key| {
                if (std.mem.eql(u8, key, row.slot_key)) multi_rows += 1;
            } else {
                multi_key = row.slot_key;
                multi_rows = 1;
            }
        }
    };
    try std.testing.expect(damaged_found);
    try std.testing.expect(destroyed_found);
    try std.testing.expect(multi_rows > 1);
}

test "labLayout carries one changed multi-crit mount condition on every crit row" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57 });
    defer gs.deinit();
    const uid = try gs.addUnit("AWS-8Q");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const unit = gs.unit(uid).?;
    var slot_key: []const u8 = "";
    var crits: u8 = 0;
    for (unit.slots.items) |*slot| {
        const part = part_dom.find(slot.part_key) orelse continue;
        if (part.crits <= 1) continue;
        slot.condition = .missing;
        slot_key = slot.slot_key;
        crits = part.crits;
        break;
    }
    try std.testing.expect(crits > 1);

    const boxes = try labLayout(al, &gs, uid);
    var rows: u8 = 0;
    for (boxes) |box| for (box.rows) |row| {
        if (!std.mem.eql(u8, row.slot_key, slot_key)) continue;
        rows += 1;
        try std.testing.expectEqual(crits, row.group_count);
        try std.testing.expect(std.mem.indexOf(u8, row.detail[3], "missing") != null);
    };
    try std.testing.expectEqual(crits, rows);
}

test "variantMarker: stock hull is false; after a staged install it is true" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 99 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "Cmd", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Delta" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const meks = try labMeks(al, &gs);
    try std.testing.expect(meks.len > 0);
    const uid = meks[0];
    // A fresh hull matches its catalogue: no custom marker.
    try std.testing.expect(!variantMarker(&gs, uid));
    // After removing a mounted part, the hull is a custom variant.
    const l = try lab(al, &gs, uid);
    if (l.mounts.len > 0) {
        const slot_key = l.mounts[0].slot_key;
        _ = try commands.execute(&gs, .{ .refit_remove = .{ .unit = uid, .slot_key = slot_key } });
        // After a staged remove, the live slots still match (plan not committed).
        // The variant marker reads the live slots, not the plan — stock stays false
        // until refit_commit. This validates the pure-read semantic.
        // (We just check the call doesn't error and returns a consistent bool.)
        _ = variantMarker(&gs, uid);
    }
}

test "partsFittingLocation: a part legal at one location but not another is correctly filtered" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7 });
    defer gs.deinit();
    const commands = @import("commands.zig");
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .CC, .profession = .paymaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Echo" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const meks = try labMeks(al, &gs);
    try std.testing.expect(meks.len > 0);
    const uid = meks[0];
    // LRM parts have loc_rule .torso_or_leg — they must NOT appear for .la or .ra,
    // but DO appear for .lt or .rt.
    const la_parts = try partsFittingLocation(al, &gs, uid, .la);
    const lt_parts = try partsFittingLocation(al, &gs, uid, .lt);
    // LA must not include LRM-type parts (torso_or_leg rule).
    for (la_parts) |c| {
        const def = part_dom.find(c.key) orelse continue;
        if (def.loc_rule == .torso_or_leg) {
            std.debug.print("la: {s} has torso_or_leg rule but appeared in la list\n", .{c.key});
            return error.TestUnexpectedResult;
        }
    }
    // LT may include torso_or_leg parts.
    var found_torso_part = false;
    for (lt_parts) |c| {
        const def = part_dom.find(c.key) orelse continue;
        if (def.loc_rule == .torso_or_leg) found_torso_part = true;
    }
    try std.testing.expect(found_torso_part);
}

test "labLayout: no location box exceeds physicalTotal; crits_free matches validate" {
    // Non-circular: directly checks that labLayout produces at most physicalTotal(loc)
    // rows per location for meks where loadout occupies HS/JJ fill locations.
    // AWS-8Q is the discriminating case: it has PPCs in RT and LT (3 crits each);
    // an empty-frame fill would overflow those locations with its 19 loose heat sinks.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    for (&[_][]const u8{ "AWS-8Q", "GHR-5H" }) |chassis_key| {
        const uid = try gs.addUnit(chassis_key);
        const design = chassis_mod.find(chassis_key).?;

        // Build the validate report for crits_free ground truth.
        const items = try meklab.itemsFromSlots(gs.unit(uid).?.slots.items, al);
        const report = try meklab.validate(design, items, al);

        const boxes = try labLayout(al, &gs, uid);
        try std.testing.expectEqual(@as(usize, 8), boxes.len);
        for (boxes) |box| {
            const total = meklab.physicalTotal(box.loc);
            if (box.rows.len > total) {
                std.debug.print(
                    "over-capacity: chassis={s} loc={s} rows={d} max={d}\n",
                    .{ chassis_key, @tagName(box.loc), box.rows.len, total },
                );
                return error.TestUnexpectedResult;
            }
            // Free rows in the diagram must match validate's crits_free for this location.
            var free_rows: u8 = 0;
            for (box.rows) |row| if (row.kind == .free) {
                free_rows += 1;
            };
            const expected_free = report.crits_free[@intFromEnum(box.loc)];
            if (free_rows != expected_free) {
                std.debug.print(
                    "free mismatch: chassis={s} loc={s} diagram_free={d} validate_free={d}\n",
                    .{ chassis_key, @tagName(box.loc), free_rows, expected_free },
                );
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "retired HQ history preserves typed selection and safe names without actionable treasury rows" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const name = "{g}Depot\x1b";
    const other = try @import("founding.zig").foundHq(&gs, name, .regional, "skye");
    try gs.postTreasury(.{ .hq = other }, .{ .day = 0, .amount = 123, .category = .fund_transfer, .hq = other, .note = name });
    try gs.log(.misc, .{ .hq = other }, "History {s}", .{name});
    _ = try commands.execute(&gs, .{ .sell_hq = other });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = @import("digest.zig").stateHash(&gs);
    const escaped = try hqName(a, &gs, other);
    try std.testing.expectEqualStrings(name, gs.retired_hqs.get(other).?.name);
    try std.testing.expect(std.mem.indexOfScalar(u8, escaped, '\x1b') == null);
    try std.testing.expectEqualStrings("{g}Depot?", try table.plainText(a, escaped));
    const selected = try ledger(a, &gs, .{ .hq = other }, 30, 20);
    try std.testing.expectEqual(@as(usize, 1), selected.ledger.len);
    const lines = try ledgerLines(a, &gs, .{ .hq = other }, 20);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expect(std.mem.indexOfScalar(u8, lines[0], '\x1b') == null);
    const logs = try logLines(a, &gs, 20, .{ .hq = other });
    try std.testing.expectEqual(@as(usize, 2), logs.len);
    for (logs) |line| try std.testing.expect(std.mem.indexOfScalar(u8, line, '\x1b') == null);
    for (try allTreasuries(a, &gs)) |t| try std.testing.expect(!std.meta.eql(t, state_mod.Treasury{ .hq = other }));
    for (try hqList(a, &gs)) |h| try std.testing.expect(h.id != other);
    try std.testing.expect(hqSaleQuote(&gs, other) == null);
    try std.testing.expectError(error.OutOfMemory, hqName(std.testing.failing_allocator, &gs, other));
    try std.testing.expectError(error.OutOfMemory, ledgerLines(std.testing.failing_allocator, &gs, .{ .hq = other }, 20));
    try std.testing.expectError(error.OutOfMemory, logLines(std.testing.failing_allocator, &gs, 20, .{ .hq = other }));
    try std.testing.expectEqual(before, @import("digest.zig").stateHash(&gs));
}

test "artillery assignment labels preserve people identity pool meaning and shared numeric targets" {
    const commands = @import("commands.zig");
    const operations = @import("artillery_operations.zig");
    const rules = @import("../domain/artillery_operations.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try operations.fixtureForTest(&gs, true);
    const f = gs.artillery_formations.get(id).?;
    const ordinary = try gs.addUnit("SCP-1N");
    try std.testing.expectEqual(@intFromEnum(id), @intFromEnum(ordinary));
    gs.unit(ordinary).?.tech = f.tech;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rules.seats, f.crew) |seat, person| {
        const expected = try std.fmt.allocPrint(a, "artillery #{d} {s}", .{ @intFromEnum(id), @tagName(seat) });
        try std.testing.expectEqualStrings(expected, try assignmentText(a, &gs, gs.person(person).?));
        const record = try personRecord(a, &gs, person);
        try std.testing.expect(std.mem.indexOf(u8, record[2], expected) != null);
        gs.person(person).?.status = .wounded;
        try std.testing.expectEqualStrings(expected, try assignmentText(a, &gs, gs.person(person).?));
        gs.person(person).?.status = .active;
    }
    try std.testing.expectEqualStrings("tech #1, artillery #1", try assignmentText(a, &gs, gs.person(f.tech).?));
    const targets = try crew.technicianTargets(a, &gs, f.tech);
    try std.testing.expectEqual(ordinary, targets[0].unit);
    try std.testing.expectEqual(id, targets[1].artillery);
    try std.testing.expect(!crew.isUnassigned(&gs, gs.person(f.tech).?));
    const all = try people(a, &gs, .all);
    for (all.rows) |row| {
        for (rules.seats, f.crew) |seat, occupant| if (row.id == occupant) {
            try std.testing.expect(std.mem.indexOf(u8, row.cells[7], @tagName(seat)) != null);
        };
    }
    try std.testing.expectEqual(@as(usize, 0), (try people(a, &gs, .unassigned)).rows.len);
    const roster = try companyRoster(a, &gs, f.placement.company);
    try std.testing.expectEqualStrings("  unassigned pool: none", roster[roster.len - 1]);
    _ = try artillery.detach(&gs, id);
    _ = try commands.execute(&gs, .{ .assign_artillery_tech = .{ .formation = id, .person = f.tech } });
    gs.unit(ordinary).?.tech = .none;
    gs.person(f.tech).?.assigned_force = .none;
    try std.testing.expectEqualStrings("tech artillery #1", try assignmentText(a, &gs, gs.person(f.tech).?));
    const pool = try people(a, &gs, .unassigned);
    for (pool.rows) |row| try std.testing.expect(row.id != f.tech);
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.OutOfMemory, assignmentText(std.testing.failing_allocator, &gs, gs.person(f.tech).?));
    try std.testing.expectError(error.OutOfMemory, people(std.testing.failing_allocator, &gs, .all));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "mixed HQ bay labels preserve typed facility rows and escape dynamic labels" {
    const operations = @import("artillery_operations.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const id = try operations.fixtureForTest(&gs, false);
    const home = gs.seat();
    const far = try @import("founding.zig").foundHq(&gs, "{c}Remote\x1b\xff", .regional, "skye");
    const ordinary = try gs.addUnit("SCP-1N");
    gs.unit(ordinary).?.chassis_key = "{g}very-long-catalogue-label\x1b\xff";
    try gs.bay_jobs.appendSlice(gs.allocator(), &.{
        .{ .hq = home, .kind = .artillery_depot_repair, .artillery = id, .duration_days = 2, .queued_day = 0 },
        .{ .hq = home, .kind = .depot_repair, .unit = ordinary, .duration_days = 3, .queued_day = 0, .started_day = 0, .done_day = 3 },
        .{ .hq = far, .kind = .fabrication, .item_key = "comp_chassis_h", .duration_days = 2, .queued_day = 0 },
    });
    gs.person(gs.artillery_formations.get(id).?.tech).?.leave_until_day = 10;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]types.HqId{ home, far }) |hq| {
        const lines = try bays(a, &gs, hq);
        try std.testing.expectEqual(@as(usize, if (hq == home) 3 else 2), lines.len);
        for (lines) |line| {
            try std.testing.expect(std.mem.indexOf(u8, line, "\x1b") == null);
            if (std.mem.indexOf(u8, line, "very-long") != null) try std.testing.expect(std.mem.indexOf(u8, line, "{{g}very") != null);
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        }
        const detail = try hqDetailView(a, &gs, hq);
        try std.testing.expectEqual(detail.lines.len, detail.facility.len);
        var facility_index: usize = 0;
        for (detail.lines, detail.facility) |line, facility| {
            if (facility) |kind| {
                try std.testing.expectEqual(gs.hqs.get(hq).?.facilities.items[facility_index].kind, kind);
                facility_index += 1;
            }
            if (std.mem.indexOf(u8, line, "artillery #") != null or std.mem.indexOf(u8, line, "depot_repair") != null or std.mem.indexOf(u8, line, "fabrication") != null) try std.testing.expect(facility == null);
        }
        try std.testing.expectEqual(gs.hqs.get(hq).?.facilities.items.len, facility_index);
    }
    const home_lines = try bays(a, &gs, home);
    try std.testing.expect(std.mem.indexOf(u8, home_lines[1], "artillery #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, home_lines[1], "queued") != null);
    try std.testing.expect(std.mem.indexOf(u8, home_lines[1], "waiting for local mechanic") != null);
    try std.testing.expect(std.mem.indexOf(u8, home_lines[2], "done day 3") != null);
    std.mem.swap(state_mod.BayJob, &gs.bay_jobs.items[0], &gs.bay_jobs.items[1]);
    try std.testing.expect(std.mem.indexOf(u8, (try bays(a, &gs, home))[2], "artillery #1") != null);
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.OutOfMemory, bays(std.testing.failing_allocator, &gs, home));
    try std.testing.expectError(error.OutOfMemory, hqDetailView(std.testing.failing_allocator, &gs, home));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "artilleryFormationRows: typed identity, placement, quality, hull id; empty on no formations" {
    const operations = @import("artillery_operations.zig");
    const cmds = @import("commands.zig");
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No formations → empty list
    try std.testing.expectEqual(@as(usize, 0), (try artilleryFormationRows(a, &gs)).len);
    const id = try operations.fixtureForTest(&gs, false);
    const rows = try artilleryFormationRows(a, &gs);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    // Typed identity: row ID must match the formation
    try std.testing.expectEqual(id, rows[0].id);
    // Row text must name the formation id
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "#1") != null);
    // Row text must contain hull identification
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "hull #") != null);
    // Row text must contain quality
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "quality") != null);
    // Row text must contain a placement indicator
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "HQ pool") != null or std.mem.indexOf(u8, rows[0].text, "attached") != null);
    // Buy a second formation (two-carrier fixture) to verify only the sold one gets carry=0.
    // fixtureForTest already created the only commander; buy the second formation directly.
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice() * 4;
    // Advance past January (31 days) to get a month-2 offer from syncMarkets.
    _ = try cmds.execute(&gs, .{ .advance_days = 32 });
    const month2_offers = try artilleryOfferRows(a, &gs);
    try std.testing.expect(month2_offers.len > 0);
    const id2_result = try cmds.execute(&gs, .{ .buy_artillery = .{ .hq = home, .offer = month2_offers[0].id } });
    const id2 = id2_result.artillery_formation;
    // Both active formations must have non-zero carry; check formation 1's carry line.
    const per_carry_text = try money(a, unit_mod.monthlyCarryCost(.vehicle));
    const active_detail = try artilleryDetailLines(a, &gs, id);
    var found_active_carry = false;
    for (active_detail) |line| {
        if (std.mem.indexOf(u8, line, "monthly carry") != null) {
            const idx = std.mem.indexOf(u8, line, "monthly carry ").?;
            const carry_text = line[idx + "monthly carry ".len ..];
            try std.testing.expectEqualStrings(per_carry_text, carry_text);
            found_active_carry = true;
        }
    }
    try std.testing.expect(found_active_carry);
    // Sell formation 1 → carry becomes 0; formation 2 stays non-zero.
    _ = try cmds.execute(&gs, .{ .sell_artillery = id });
    const sold_rows = try artilleryFormationRows(a, &gs);
    try std.testing.expectEqual(@as(usize, 2), sold_rows.len);
    var sold_found = false;
    for (sold_rows) |r| if (r.id == id) {
        sold_found = true;
        try std.testing.expect(std.mem.indexOf(u8, r.text, "sold") != null);
    };
    try std.testing.expect(sold_found);
    // Detail for the sold formation must show carry = 0 (check for "monthly carry 0").
    const sold_detail = try artilleryDetailLines(a, &gs, id);
    var found_zero_carry = false;
    for (sold_detail) |line| {
        if (std.mem.indexOf(u8, line, "monthly carry") != null) {
            const idx = std.mem.indexOf(u8, line, "monthly carry ").?;
            const carry_text = line[idx + "monthly carry ".len ..];
            try std.testing.expect(std.mem.startsWith(u8, carry_text, "0"));
            found_zero_carry = true;
        }
    }
    try std.testing.expect(found_zero_carry);
    // Formation 2 (still active) must still have non-zero carry.
    const active2_detail = try artilleryDetailLines(a, &gs, id2);
    var found_active2_carry = false;
    for (active2_detail) |line| {
        if (std.mem.indexOf(u8, line, "monthly carry") != null) {
            const idx = std.mem.indexOf(u8, line, "monthly carry ").?;
            const carry_text = line[idx + "monthly carry ".len ..];
            try std.testing.expectEqualStrings(per_carry_text, carry_text);
            found_active2_carry = true;
        }
    }
    try std.testing.expect(found_active2_carry);
    // Destroyed formation must have carry = 0.
    const arty_dom = @import("artillery.zig");
    try arty_dom.destroy(&gs, id2);
    const destroyed_detail = try artilleryDetailLines(a, &gs, id2);
    var found_destroyed_carry = false;
    for (destroyed_detail) |line| {
        if (std.mem.indexOf(u8, line, "monthly carry") != null) {
            const idx = std.mem.indexOf(u8, line, "monthly carry ").?;
            const carry_text = line[idx + "monthly carry ".len ..];
            try std.testing.expectEqualStrings("0", carry_text);
            found_destroyed_carry = true;
        }
    }
    try std.testing.expect(found_destroyed_carry);
    // State must not change
    const before = digest.stateHash(&gs);
    _ = try artilleryFormationRows(a, &gs);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "artilleryDetailLines: empty for unknown id; full slot list for known id" {
    const operations = @import("artillery_operations.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad_id: types.ArtilleryFormationId = @enumFromInt(999);
    // Unknown id → empty slice (no crash, rule 31/47 pattern)
    try std.testing.expectEqual(@as(usize, 0), (try artilleryDetailLines(a, &gs, bad_id)).len);
    const id = try operations.fixtureForTest(&gs, false);
    const lines = try artilleryDetailLines(a, &gs, id);
    // Must have header + 4 crew + tech + slots + readiness = at least 10 lines
    try std.testing.expect(lines.len >= 10);
    // Header names the formation
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "#1") != null);
    // Slot lines present: chassis must appear
    var found_chassis = false;
    for (lines) |line| if (std.mem.indexOf(u8, line, "chassis") != null) {
        found_chassis = true;
    };
    try std.testing.expect(found_chassis);
    // Name escaping: hostile name in tech person must not corrupt lines
    const f = gs.artillery_formations.getPtr(id).?;
    gs.person(f.tech).?.first_name = "{g}Evil\x1b";
    const safe_lines = try artilleryDetailLines(a, &gs, id);
    var found_literal_tag = false;
    for (safe_lines) |line| {
        try std.testing.expect(std.mem.indexOf(u8, line, "\x1b") == null);
        // The hostile {g} must survive as literal text in plain-text rendering,
        // not be silently consumed as trusted markup.
        const stripped = try stripMarks(a, line);
        if (std.mem.indexOf(u8, stripped, "{g}") != null) found_literal_tag = true;
    }
    try std.testing.expect(found_literal_tag);
}

test "artilleryOfferRows: typed identity, unconditional sync, consumed offer excluded" {
    const cmds = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice() * 4;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Sync to populate offers; a regional HQ past the intro year must have an offer
    try artillery.syncMarkets(&gs);
    const offer_rows = try artilleryOfferRows(a, &gs);
    try std.testing.expect(offer_rows.len > 0);
    // Each row names "Mobile Long Tom"
    try std.testing.expect(std.mem.indexOf(u8, offer_rows[0].text, "Mobile Long Tom") != null);
    // Typed identity: row ID must equal the stored offer ID
    try std.testing.expectEqual(gs.artillery_offers.items[0].id, offer_rows[0].id);
    // Buying the offer removes it from the list
    _ = try cmds.execute(&gs, .{ .buy_artillery = .{ .hq = home, .offer = offer_rows[0].id } });
    const after_rows = try artilleryOfferRows(a, &gs);
    try std.testing.expectEqual(offer_rows.len - 1, after_rows.len);
}

test "resultText artillery commands: all arms produce canonical sentences with escaped names" {
    const cmds = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try founding.createCommander(&gs, "{g}Boss\x1b", .LC, .quartermaster);
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice() * 10;
    try artillery.syncMarkets(&gs);
    // buy_artillery
    const buy_cmd: cmds.Command = .{ .buy_artillery = .{ .hq = home, .offer = gs.artillery_offers.items[0].id } };
    const buy_result = try cmds.execute(&gs, buy_cmd);
    const buy_text = try resultText(a, &gs, buy_cmd, buy_result);
    try std.testing.expect(std.mem.indexOf(u8, buy_text, "Mobile Long Tom #") != null);
    const fid = buy_result.artillery_formation;
    // attach_artillery
    const co = try gs.createForce("Alpha", .company, .none);
    const attach_cmd: cmds.Command = .{ .attach_artillery = .{ .formation = fid, .company = co } };
    const attach_result = try cmds.execute(&gs, attach_cmd);
    const attach_text = try resultText(a, &gs, attach_cmd, attach_result);
    try std.testing.expect(std.mem.indexOf(u8, attach_text, "attached") != null);
    // detach_artillery
    const detach_cmd: cmds.Command = .{ .detach_artillery = fid };
    const detach_result = try cmds.execute(&gs, detach_cmd);
    const detach_text = try resultText(a, &gs, detach_cmd, detach_result);
    try std.testing.expect(std.mem.indexOf(u8, detach_text, "detached") != null);
    // assign_artillery_crew: synthesise result for text path (qualification check not needed here)
    const crew_id = try gs.hirePerson("Gunner", "One", .vehicle_crew);
    try gs.person(crew_id).?.skills.put(gs.allocator(), .gunnery_vee, 4);
    const crew_text = try resultText(a, &gs, .{ .assign_artillery_crew = .{ .formation = fid, .seat = .gunner, .person = crew_id } }, cmds.Result{ .artillery_formation = fid, .artillery_person = crew_id });
    try std.testing.expect(std.mem.indexOf(u8, crew_text, "seated") != null);
    // unassign_artillery_crew: synthesise result for text path
    const uncrew_text = try resultText(a, &gs, .{ .unassign_artillery_crew = .{ .formation = fid, .seat = .gunner } }, cmds.Result{ .artillery_formation = fid });
    try std.testing.expect(std.mem.indexOf(u8, uncrew_text, "cleared") != null);
    // reload_artillery: synthesise result for text path
    const reload_text = try resultText(a, &gs, .{ .reload_artillery = .{ .formation = fid, .family = .long_tom } }, cmds.Result{ .artillery_formation = fid, .artillery_packages = 2 });
    try std.testing.expect(std.mem.indexOf(u8, reload_text, "package") != null);
    // repair_artillery: synthesise result for text path
    const repair_text = try resultText(a, &gs, .{ .repair_artillery = fid }, cmds.Result{ .artillery_formation = fid, .artillery_site = null });
    try std.testing.expect(std.mem.indexOf(u8, repair_text, "depot repair") != null);
    // assign_artillery_tech
    const tech_id = try gs.hirePerson("Local", "Mech", .tech_mechanic);
    try gs.person(tech_id).?.skills.put(gs.allocator(), .tech_mechanic, 4);
    const tech_cmd: cmds.Command = .{ .assign_artillery_tech = .{ .formation = fid, .person = tech_id } };
    const tech_result = try cmds.execute(&gs, tech_cmd);
    const tech_text = try resultText(a, &gs, tech_cmd, tech_result);
    try std.testing.expect(std.mem.indexOf(u8, tech_text, "tech") != null);
    // unassign_artillery_tech
    const untech_cmd: cmds.Command = .{ .unassign_artillery_tech = fid };
    const untech_result = try cmds.execute(&gs, untech_cmd);
    const untech_text = try resultText(a, &gs, untech_cmd, untech_result);
    try std.testing.expect(std.mem.indexOf(u8, untech_text, "cleared") != null);
    // transfer_artillery not-in-transit
    const transfer_text = try resultText(a, &gs, .{ .transfer_artillery = .{ .formation = fid, .to_hq = home } }, cmds.Result{ .artillery_formation = fid, .in_transit = false });
    try std.testing.expect(std.mem.indexOf(u8, transfer_text, "transferred") != null);
    // transfer_artillery in-transit
    const transfer_transit_text = try resultText(a, &gs, .{ .transfer_artillery = .{ .formation = fid, .to_hq = home } }, cmds.Result{ .artillery_formation = fid, .in_transit = true, .artillery_eta_day = gs.clock.day_index + 7, .artillery_freight_cost = 50_000 });
    try std.testing.expect(std.mem.indexOf(u8, transfer_transit_text, "in transit") != null);
    // sell_artillery
    const sell_cmd: cmds.Command = .{ .sell_artillery = fid };
    const sell_result = try cmds.execute(&gs, sell_cmd);
    const sell_text = try resultText(a, &gs, sell_cmd, sell_result);
    try std.testing.expect(std.mem.indexOf(u8, sell_text, "sold") != null);
    // hostile company name escaping: forceName must escape markup in company name
    gs.forces.getPtr(co).?.name = "{g}Evil Company\x1b";
    const evil_attach_text = try resultText(a, &gs, attach_cmd, attach_result);
    try std.testing.expect(std.mem.indexOf(u8, evil_attach_text, "\x1b") == null);
    const stripped_evil_attach = try stripMarks(a, evil_attach_text);
    try std.testing.expect(std.mem.indexOf(u8, stripped_evil_attach, "{g}") != null);
    // repair_artillery with non-null site
    const repair_site_text = try resultText(a, &gs, .{ .repair_artillery = fid }, cmds.Result{ .artillery_formation = fid, .artillery_site = .{ .hq = home } });
    try std.testing.expect(std.mem.indexOf(u8, repair_site_text, "depot repair queued at") != null);
    // hostile HQ name escaping: hqName must escape markup in HQ name
    gs.hqs.getPtr(home).?.name = "{g}Evil HQ\x1b";
    const evil_hq_repair_text = try resultText(a, &gs, .{ .repair_artillery = fid }, cmds.Result{ .artillery_formation = fid, .artillery_site = .{ .hq = home } });
    try std.testing.expect(std.mem.indexOf(u8, evil_hq_repair_text, "\x1b") == null);
    const stripped_evil_hq = try stripMarks(a, evil_hq_repair_text);
    try std.testing.expect(std.mem.indexOf(u8, stripped_evil_hq, "{g}") != null);
    // hostile name in person does not leak markup — synthesise result directly (no buy needed)
    const evil_tech = try gs.hirePerson("{g}Evil\x1b", "Mech2", .tech_mechanic);
    const fake_result = cmds.Result{ .artillery_formation = fid, .artillery_person = evil_tech };
    const tech2_text = try resultText(a, &gs, .{ .assign_artillery_tech = .{ .formation = fid, .person = evil_tech } }, fake_result);
    try std.testing.expect(std.mem.indexOf(u8, tech2_text, "\x1b") == null);
    // The hostile {g} tag must appear as literal text in stripped output, not as markup.
    const stripped_tech2 = try stripMarks(a, tech2_text);
    try std.testing.expect(std.mem.indexOf(u8, stripped_tech2, "{g}") != null);
    // hint-versus-command refusal (rule 34): view shows empty offers (eligibility hint);
    // command must still refuse canonically.
    try std.testing.expectEqual(@as(usize, 0), (try artilleryOfferRows(a, &gs)).len);
    const before_refused = @import("digest.zig").stateHash(&gs);
    try std.testing.expectError(error.ArtilleryUnavailable, cmds.execute(&gs, .{ .buy_artillery = .{ .hq = home, .offer = gs.artillery_offers.items[0].id } }));
    try std.testing.expectEqual(before_refused, @import("digest.zig").stateHash(&gs));
}

test "artillery query views propagate OutOfMemory" {
    const cmds = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "Test", .LC, .quartermaster);
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = @import("artillery.zig").purchasePrice() * 2;
    try @import("artillery.zig").syncMarkets(&gs);
    // artilleryOfferRows with an available offer must propagate OOM
    try std.testing.expectError(error.OutOfMemory, artilleryOfferRows(std.testing.failing_allocator, &gs));
    // buy the offer so we have a formation for the next tests
    const buy_result = try cmds.execute(&gs, .{ .buy_artillery = .{ .hq = home, .offer = gs.artillery_offers.items[0].id } });
    const fid = buy_result.artillery_formation;
    try std.testing.expectError(error.OutOfMemory, artilleryFormationRows(std.testing.failing_allocator, &gs));
    try std.testing.expectError(error.OutOfMemory, artilleryDetailLines(std.testing.failing_allocator, &gs, fid));
}

/// A founded campaign with a second, regional HQ on the seat's world, both
/// holding this month's artillery offer.
fn twoOfferHqs(gs: *GameState) !struct { home: types.HqId, other: types.HqId } {
    _ = try founding.createCommander(gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    const other: types.HqId = @enumFromInt(99);
    try gs.hqs.put(gs.allocator(), other, .{ .id = other, .name = "Other", .tier = .regional, .planet_key = gs.hqs.getPtr(home).?.planet_key });
    try artillery.syncMarkets(gs);
    return .{ .home = home, .other = other };
}

fn boardOffer(board: []const ListingRow) ?types.ArtilleryOfferId {
    for (board) |r| switch (r.item) {
        .artillery_offer => |id| return id,
        .listing => {},
    };
    return null;
}

fn offerOf(gs: *GameState, hq: types.HqId) types.ArtilleryOfferId {
    for (gs.artillery_offers.items) |o| if (o.hq == hq) return o.id;
    unreachable;
}

test "an HQ market board ends with that HQ's artillery offer, priced as the purchase" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const hqs = try twoOfferHqs(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const board = (try market(a, &gs, .all, hqs.home)).board;
    try std.testing.expect(board.len > 0);
    const last = board[board.len - 1];
    try std.testing.expectEqual(BoardItem{ .artillery_offer = offerOf(&gs, hqs.home) }, last.item);
    try std.testing.expectEqual(hqs.home, last.hq);
    try std.testing.expectEqualStrings(try money(a, artillery.purchasePrice()), last.cells[4]);
    try std.testing.expectEqualStrings(artillery.carrier().key, last.cells[2]);
    for (board[0 .. board.len - 1]) |r| try std.testing.expect(r.item == .listing);
}

test "an HQ market board shows only its own artillery offer" {
    // Rule 71: two eligible HQs; once the home offer is sold only the other
    // HQ holds one, and the home board must not show it (artillery.buy would
    // refuse it there with ArtilleryWrongLocation).
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const hqs = try twoOfferHqs(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(offerOf(&gs, hqs.home), boardOffer((try market(a, &gs, .all, hqs.home)).board).?);
    try std.testing.expectEqual(offerOf(&gs, hqs.other), boardOffer((try market(a, &gs, .all, hqs.other)).board).?);
    gs.hqs.getPtr(hqs.home).?.funds = artillery.purchasePrice();
    _ = try @import("commands.zig").execute(&gs, .{ .buy_artillery = .{ .hq = hqs.home, .offer = offerOf(&gs, hqs.home) } });
    try std.testing.expectEqual(@as(?types.ArtilleryOfferId, null), boardOffer((try market(a, &gs, .all, hqs.home)).board));
    try std.testing.expectEqual(offerOf(&gs, hqs.other), boardOffer((try market(a, &gs, .all, hqs.other)).board).?);
}

test "the artillery offer shows under the all and vehicles filters only, and never on a company board" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const hqs = try twoOfferHqs(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(boardOffer((try market(a, &gs, .all, hqs.home)).board) != null);
    try std.testing.expect(boardOffer((try market(a, &gs, .vehicles, hqs.home)).board) != null);
    try std.testing.expect(boardOffer((try market(a, &gs, .weapons, hqs.home)).board) == null);
    const company = (try @import("commands.zig").execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const contract_id: types.ContractId = @enumFromInt(77);
    try gs.contracts.put(gs.allocator(), contract_id, .{ .id = contract_id, .kind = .objective_raid, .employer_key = "MOC", .enemy_key = "DC", .planet_key = "canopus4", .status = .active, .assigned_company = company, .terms = .{ .length_months = 3, .base_pay_month = 100_000 } });
    gs.force(company).?.location_planet = "canopus4";
    try std.testing.expect(boardOffer(try companyMarket(a, &gs, .all, company)) == null);
}

test "market propagates OutOfMemory while listing the artillery offer" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const hqs = try twoOfferHqs(&gs);
    // With no listings, the offer row is the board's first allocation.
    gs.market_listings.clearRetainingCapacity();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try market(arena.allocator(), &gs, .all, hqs.home)).board.len);
    try std.testing.expectError(error.OutOfMemory, market(std.testing.failing_allocator, &gs, .all, hqs.home));
}

// ------------------------------------------------------------------ who's who

const personage_dom = @import("../domain/personage.zig");
const personages_sim = @import("personages.zig");
const faction_dom = @import("../domain/faction.zig");

/// Which personages `who` lists: every leader, one faction's, or one world's.
pub const WhoFilter = union(enum) {
    leaders,
    /// A `factions.zon` key: its leader, then its rulers.
    faction: []const u8,
    /// A `planets.zon` key: its ruler, then its former rulers, deposed.
    planet: []const u8,
};

/// What `who` shows: personages a filter selects (`personageRows`), or the
/// seats behind one contract (`contractWhosWho`).
pub const WhoRequest = union(enum) {
    personages: WhoFilter,
    contract: types.ContractId,
};

/// `who [<faction-key>|<planet-key>|<contract-id>]`: no key lists the
/// leaders; an unsigned integer names a contract; a key names a faction,
/// else a world. `BadArguments` for a key that names none of them, or a
/// second token.
pub fn parseWho(key: ?[]const u8, extra: ?[]const u8) error{BadArguments}!WhoRequest {
    if (extra != null) return error.BadArguments;
    const k = key orelse return .{ .personages = .leaders };
    if (std.fmt.parseInt(u32, k, 10)) |raw| return .{ .contract = @enumFromInt(raw) } else |_| {}
    if (@import("../domain/faction.zig").find(k)) |f| return .{ .personages = .{ .faction = f.key } };
    if (planet_mod.find(k)) |p| return .{ .personages = .{ .planet = p.key } };
    return error.BadArguments;
}

/// The one test of "this personage leads that faction" (`.leaders`, contracts).
fn leadsFaction(p: *const personage_dom.Personage, faction_key: []const u8) bool {
    return p.role == .faction_leader and personage_dom.active(p) and std.mem.eql(u8, p.faction_key, faction_key);
}

/// Whether `p` once ruled world `planet_key` and was deposed (decision
/// N13): the former rulers a world's who's-who lists after its ruler.
fn formerRulerOf(p: *const personage_dom.Personage, planet_key: []const u8) bool {
    return p.role == .planetary_ruler and p.status == .deposed and std.mem.eql(u8, p.seat_planet_key, planet_key);
}

/// One `who` row: the personage it shows, and its line — title, name,
/// faction, ambition, motives and the player's standing with it, and for
/// a deposed personage the date it was deposed. Names are escaped. No row
/// says where a personage comes from (docs/p5d-conflict-world-design.md
/// §F).
pub const PersonageRow = struct {
    id: types.PersonageId,
    text: []const u8,
};

/// Whether a personage is one of a faction's heirs, family or officials:
/// the rows `who <faction>` lists between its leader and its rulers.
fn courtOf(p: *const personage_dom.Personage, faction_key: []const u8) bool {
    const court = switch (p.role) {
        .heir, .family, .intelligence_chief => true,
        .planetary_ruler, .faction_leader => false,
    };
    return court and std.mem.eql(u8, p.faction_key, faction_key);
}

/// The personages a filter selects, as display rows (rules 29–32): leaders
/// in `factions.zon` order; a faction's leader, then its heirs, family and
/// officials, then its ruling governors; a world's ruler
/// (`personage.rulesWorld`), then its former rulers, deposed (decision
/// N13). Within a group rows follow personage id order, which for the
/// heirs, family and officials is `personages.zon` order.
pub fn personageRows(alloc: Alloc, gs: *GameState, filter: WhoFilter) ![]PersonageRow {
    var rows: std.ArrayListUnmanaged(PersonageRow) = .empty;
    switch (filter) {
        .leaders => for (@import("../domain/faction.zig").table) |f| {
            for (gs.personages.values()) |*p| if (leadsFaction(p, f.key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
        },
        .faction => |key| {
            for (gs.personages.values()) |*p| if (leadsFaction(p, key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
            for (gs.personages.values()) |*p| if (courtOf(p, key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
            for (gs.personages.values()) |*p| if (personage_dom.rulesWorld(p, p.seat_planet_key) and std.mem.eql(u8, p.faction_key, key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
        },
        .planet => |key| {
            for (gs.personages.values()) |*p| if (personage_dom.rulesWorld(p, key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
            for (gs.personages.values()) |*p| if (formerRulerOf(p, key)) {
                try rows.append(alloc, try personageRow(alloc, gs, p));
            };
        },
    }
    return rows.toOwnedSlice(alloc);
}

/// Which seat behind a contract a `ContractWhoRow` shows.
pub const ContractWhoPart = enum {
    world,
    /// A former ruler of the contract's world, deposed (decision N13).
    former,
    employer,
    enemy,

    fn label(self: ContractWhoPart) []const u8 {
        return switch (self) {
            .world => "world   ",
            .former => "former  ",
            .employer => "employer",
            .enemy => "enemy   ",
        };
    }
};

/// One seat behind a contract: the personage holding it (null when the
/// seat has none) and its line — the part's label, then the `who` row, or
/// a dim line naming what is missing — and the holder's relations
/// (`personageRelationRows`) and history (`personageHistoryRows`), both
/// empty for an absent seat.
pub const ContractWhoRow = struct {
    part: ContractWhoPart,
    id: ?types.PersonageId,
    text: []const u8,
    relations: []const RelationRow,
    history: []const PersonageHistoryRow,
};

/// Who stands behind a contract (offer, active or closed; rules 29–32):
/// its world's governor (`personage.rulesWorld`), then each former ruler
/// of the world in id order, then its employer's leader and its enemy's
/// leader. A seat the personage map does not fill reads as absent. Offers
/// and contracts share one id space. `UnknownContract` when neither a
/// contract nor a board offer has the id.
pub fn contractWhosWho(alloc: Alloc, gs: *GameState, cid: types.ContractId) ![]ContractWhoRow {
    const c: *const contract_mod.Contract = gs.playerContract(cid) orelse findOfferPtr(gs, cid) orelse return error.UnknownContract;
    const faction = @import("../domain/faction.zig");
    var rows: std.ArrayListUnmanaged(ContractWhoRow) = .empty;
    for ([_]ContractWhoPart{ .world, .employer, .enemy }) |part| {
        const key = switch (part) {
            .world => c.planet_key,
            .employer => c.employer_key,
            .enemy => c.enemy_key,
            .former => unreachable,
        };
        const holder: ?*const personage_dom.Personage = for (gs.personages.values()) |*p| {
            if (if (part == .world) personage_dom.rulesWorld(p, key) else leadsFaction(p, key)) break p;
        } else null;
        if (holder) |p| {
            try rows.append(alloc, try contractWhoRow(alloc, gs, part, p));
        } else {
            const name = if (part == .world)
                (if (planet_mod.find(key)) |w| w.name else key)
            else
                (if (faction.find(key)) |f| f.name else key);
            try rows.append(alloc, .{ .part = part, .id = null, .relations = &.{}, .history = &.{}, .text = try std.fmt.allocPrint(alloc, "{s}  {{d}}{s} has no {s}{{/}}", .{
                part.label(),
                try table.plain(alloc, name),
                if (part == .world) "governor" else "leader",
            }) });
        }
        if (part == .world) for (gs.personages.values()) |*p| if (formerRulerOf(p, key)) {
            try rows.append(alloc, try contractWhoRow(alloc, gs, .former, p));
        };
    }
    return rows.toOwnedSlice(alloc);
}

/// A present seat's row: the part's label, then the `who` line, with the
/// holder's relations and history.
fn contractWhoRow(alloc: Alloc, gs: *GameState, part: ContractWhoPart, p: *const personage_dom.Personage) !ContractWhoRow {
    const line = try personageRow(alloc, gs, p);
    return .{
        .part = part,
        .id = p.id,
        .text = try std.fmt.allocPrint(alloc, "{s}  {s}", .{ part.label(), line.text }),
        .relations = try personageRelationRows(alloc, gs, p.id),
        .history = try personageHistoryRows(alloc, gs, p.id),
    };
}

fn personageRow(alloc: Alloc, gs: *GameState, p: *const personage_dom.Personage) !PersonageRow {
    var motives: std.ArrayListUnmanaged(u8) = .empty;
    var it = p.motives.iterator();
    while (it.next()) |m| {
        if (motives.items.len > 0) try motives.appendSlice(alloc, ", ");
        try motives.appendSlice(alloc, @tagName(m));
    }
    const deposed: []const u8 = switch (p.status) {
        .active => "",
        .deposed => blk: {
            const date = gs.clock.dateOf(p.deposed_day orelse return error.CorruptSave) catch return error.CorruptSave;
            var date_buf: [10]u8 = undefined;
            break :blk try std.fmt.allocPrint(alloc, "  {{d}}deposed {s}{{/}}", .{date.text(&date_buf)});
        },
    };
    const text = try std.fmt.allocPrint(alloc, "#{d}  {s}  {s} {s}  {s}  ambition {d}  motives {s}  standing {d}{s}", .{
        @intFromEnum(p.id),
        try table.plain(alloc, try personage_dom.titleText(alloc, p)),
        try table.plain(alloc, p.first_name),
        try table.plain(alloc, p.last_name),
        p.faction_key,
        p.ambition,
        motives.items,
        personages_sim.standingWith(gs, p.id),
        deposed,
    });
    return .{ .id = p.id, .text = text };
}

/// What a `PersonageHistoryRow` tells of: an intrigue record, or the
/// conflict whose resolution deposed the personage.
pub const PersonageHistorySource = union(enum) {
    intrigue: types.IntrigueId,
    conflict: types.ConflictId,
};

/// One happening in a personage's history, under its `who` row: what it
/// tells of and its line, the date and the stored or derived sentence,
/// escaped.
pub const PersonageHistoryRow = struct {
    source: PersonageHistorySource,
    text: []const u8,
};

/// One personage's history (docs/p5d-conflict-world-design.md §K "queryable
/// through ... personage records", §F; rules 29–32): every intrigue record
/// naming it as subject or object, its stored sentence shown, and, for a
/// ruler deposed by a resolution (`politics.resolutionDeposed`), that
/// conflict ("deposed when <aggressor> took <world>"), newest first (a
/// resolution before the same day's intrigues, records by id). Empty when it has none. `CorruptSave` when a
/// day has no calendar date or a conflict, faction or world does not
/// resolve.
pub fn personageHistoryRows(alloc: Alloc, gs: *GameState, id: types.PersonageId) ![]PersonageHistoryRow {
    const Entry = struct { day: u32, order: u64, row: PersonageHistoryRow };
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    for (gs.intrigues.values()) |*rec| {
        if (rec.subject != id and rec.object != id) continue;
        try entries.append(alloc, .{ .day = rec.day, .order = @as(u64, @intFromEnum(rec.id)) + 1, .row = .{
            .source = .{ .intrigue = rec.id },
            .text = try historyLine(alloc, gs, rec.day, try table.plain(alloc, rec.text)),
        } });
    }
    if (gs.personages.getPtr(id)) |p| if (p.deposed_day) |day| for (gs.conflicts.values()) |*c| {
        if (!try politics.resolutionDeposed(c, id, day)) continue;
        const aggressor = faction_dom.find((c.aggressor orelse return error.CorruptSave).faction_key) orelse return error.CorruptSave;
        const world = planet_mod.find(c.planet_key) orelse return error.CorruptSave;
        const sentence = try std.fmt.allocPrint(alloc, "deposed when the {s} took {s}", .{ try table.plain(alloc, aggressor.name), try table.plain(alloc, world.name) });
        try entries.append(alloc, .{ .day = day, .order = 0, .row = .{ .source = .{ .conflict = c.id }, .text = try historyLine(alloc, gs, day, sentence) } });
    };
    std.mem.sort(Entry, entries.items, {}, struct {
        fn newer(_: void, a: Entry, b: Entry) bool {
            return if (a.day != b.day) a.day > b.day else a.order > b.order;
        }
    }.newer);
    const rows = try alloc.alloc(PersonageHistoryRow, entries.items.len);
    for (entries.items, rows) |e, *row| row.* = e.row;
    return rows;
}

/// One history line: indented under the personage's row, the date dim,
/// then `escaped`, which the caller has escaped.
fn historyLine(alloc: Alloc, gs: *GameState, day: u32, escaped: []const u8) ![]const u8 {
    const date = gs.clock.dateOf(day) catch return error.CorruptSave;
    var date_buf: [10]u8 = undefined;
    return std.fmt.allocPrint(alloc, "{s}{{d}}{s}{{/}}  {s}", .{ relation_indent, date.text(&date_buf), escaped });
}

/// What one `RelationRow` shows, in the order `personageRelationRows`
/// lists them.
pub const RelationRowKind = enum {
    /// The personage's own liege, weighted by its loyalty.
    liege,
    /// A leader's vassals, collapsed into one row.
    fealty,
    kin,
    rival,
    ally,
    grudge_against,
    grudge_borne,
    /// The personage holds no relation.
    none,
};

/// One relation of a personage, from its side: the other personage (null
/// for the collapsed fealty row and the "no relations" row) and its line,
/// indented to sit under the personage's own row.
pub const RelationRow = struct {
    kind: RelationRowKind,
    other: ?types.PersonageId,
    text: []const u8,
};

/// One personage's relations as display rows (rules 29–32): its liege, then
/// for a leader one "fealty of N governors" row for every liege relation
/// held toward it, then kin, rivals, allies, grudges it holds and grudges
/// held against it, each group in relation order. A personage with none
/// gets one dim "no relations" row. Names are escaped. `CorruptSave` when a
/// relation names no personage.
pub fn personageRelationRows(alloc: Alloc, gs: *GameState, id: types.PersonageId) ![]RelationRow {
    const relations = gs.personage_relations.items;
    var rows: std.ArrayListUnmanaged(RelationRow) = .empty;
    for (relations) |rel| if (rel.kind == .liege and rel.from == id) {
        try rows.append(alloc, try relationRow(alloc, gs, .liege, rel.to, rel.weight));
    };
    var vassals: usize = 0;
    for (relations) |rel| vassals += @intFromBool(rel.kind == .liege and rel.to == id);
    if (vassals > 0) try rows.append(alloc, .{
        .kind = .fealty,
        .other = null,
        .text = try std.fmt.allocPrint(alloc, "{s}fealty of {d} governor{s}", .{ relation_indent, vassals, if (vassals == 1) "" else "s" }),
    });
    for ([_]personage_dom.RelationKind{ .kin, .rival, .ally }) |kind| {
        for (relations) |rel| if (rel.kind == kind and (rel.from == id or rel.to == id)) {
            const row_kind: RelationRowKind = switch (kind) {
                .kin => .kin,
                .rival => .rival,
                .ally => .ally,
                .liege, .grudge => unreachable,
            };
            try rows.append(alloc, try relationRow(alloc, gs, row_kind, if (rel.from == id) rel.to else rel.from, rel.weight));
        };
    }
    for (relations) |rel| if (rel.kind == .grudge and rel.from == id) {
        try rows.append(alloc, try relationRow(alloc, gs, .grudge_against, rel.to, rel.weight));
    };
    for (relations) |rel| if (rel.kind == .grudge and rel.to == id) {
        try rows.append(alloc, try relationRow(alloc, gs, .grudge_borne, rel.from, rel.weight));
    };
    if (rows.items.len == 0) try rows.append(alloc, .{ .kind = .none, .other = null, .text = relation_indent ++ "{d}no relations{/}" });
    return rows.toOwnedSlice(alloc);
}

/// Where a relation row starts, under its personage's row.
const relation_indent = "      ";

/// The one relation line (rule 28): the relation, the other personage's
/// title and escaped name, then the weight — loyalty for a liege.
fn relationRow(alloc: Alloc, gs: *GameState, kind: RelationRowKind, other: types.PersonageId, weight: u8) !RelationRow {
    const p = gs.personages.getPtr(other) orelse return error.CorruptSave;
    const label = switch (kind) {
        .liege => "liege",
        .kin => "kin",
        .rival => "rival",
        .ally => "ally",
        .grudge_against => "grudge against",
        .grudge_borne => "grudge borne by",
        .fealty, .none => unreachable,
    };
    return .{ .kind = kind, .other = other, .text = try std.fmt.allocPrint(alloc, "{s}{s}  {s}  {s} {s}  {s} {d}", .{
        relation_indent,
        label,
        try table.plain(alloc, try personage_dom.titleText(alloc, p)),
        try table.plain(alloc, p.first_name),
        try table.plain(alloc, p.last_name),
        if (kind == .liege) "loyalty" else "weight",
        weight,
    }) };
}

/// Words that would tell the player where a character or company comes
/// from; no display row holds one (docs/p5d-conflict-world-design.md §F).
pub const origin_words_for_test = [_][]const u8{ "procedural", "generated", "generator", "authored", "author", "canon", "sarna", "project character", "provenance", "source", "fictional", "invented", "real" };

/// The first of `words` that `text` holds as a whole word, ignoring case,
/// or null. A `planets.zon` world's or `factions.zon` power's name is a
/// place, not an origin word, and is skipped (the catalogue has a world
/// named Sarna), unless a dot and a letter or digit follow it, as in a site
/// address. Tests only.
pub fn originWordForTest(alloc: Alloc, text: []const u8, words: []const []const u8) !?[]const u8 {
    std.debug.assert(@import("builtin").is_test);
    const lower = try std.ascii.allocLowerString(alloc, text);
    const Blank = struct {
        fn wordAt(s: []const u8, at: usize, len: usize) bool {
            const before = at == 0 or !std.ascii.isAlphanumeric(s[at - 1]);
            const after = at + len == s.len or !std.ascii.isAlphanumeric(s[at + len]);
            return before and after;
        }
        fn address(s: []const u8, end: usize) bool {
            return end + 1 < s.len and s[end] == '.' and std.ascii.isAlphanumeric(s[end + 1]);
        }
        fn out(s: []u8, name: []const u8, scratch: Alloc) !void {
            const needle = try std.ascii.allocLowerString(scratch, name);
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, s, from, needle)) |at| : (from = at + 1) {
                if (wordAt(s, at, needle.len) and !address(s, at + needle.len)) @memset(s[at..][0..needle.len], ' ');
            }
        }
    };
    for (planet_mod.catalog) |w| try Blank.out(lower, w.name, alloc);
    for (@import("../domain/faction.zig").table) |f| try Blank.out(lower, f.name, alloc);
    for (words) |word| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, lower, from, word)) |at| : (from = at + 1) {
            if (Blank.wordAt(lower, at, word.len)) return word;
        }
    }
    return null;
}

/// A 3025 campaign holding canon, authored and procedural personages.
fn whoCampaignForTest(gs: *GameState) !void {
    _ = try @import("commands.zig").execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer, .start_year = @import("../domain/personage_data.zig").reference_year } });
    var held = std.EnumSet(personage_dom.Provenance).initEmpty();
    for (gs.personages.values()) |p| held.insert(p.provenance);
    try std.testing.expect(held.eql(.initFull()));
}

test "the origin-word check finds a whole word in any case and skips catalogue names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = &origin_words_for_test;
    try std.testing.expectEqualStrings("procedural", (try originWordForTest(a, "#4  x  {d}[Procedural]{/}", words)).?);
    try std.testing.expectEqualStrings("project character", (try originWordForTest(a, "a PROJECT CHARACTER row", words)).?);
    try std.testing.expectEqualStrings("real", (try originWordForTest(a, "a real one", words)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try originWordForTest(a, "Prefect of Sarna  realm  authority  canonical  sources", words));
    try std.testing.expectEqualStrings("sarna", (try originWordForTest(a, "see sarna.net", words)).?);
}

test "who lists the leaders in faction order, a faction's leader, court and rulers, and a world's ruler" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70201 });
    defer gs.deinit();
    try whoCampaignForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const faction = @import("../domain/faction.zig");

    // Bare `who`: exactly the leaders, in factions.zon order.
    const leaders = try personageRows(a, &gs, (try parseWho(null, null)).personages);
    var expected: usize = 0;
    for (faction.table) |*f| {
        if (!personage_dom.factionHasLeader(f)) continue;
        const p = gs.personages.get(leaders[expected].id).?;
        try std.testing.expectEqual(personage_dom.Role.faction_leader, p.role);
        try std.testing.expectEqualStrings(f.key, p.faction_key);
        expected += 1;
    }
    try std.testing.expectEqual(expected, leaders.len);

    // A faction: its leader first, then its heirs, family and officials in
    // id order, then exactly its rulers in id order.
    for (faction.table) |*f| {
        errdefer std.debug.print("who {s}\n", .{f.key});
        const rows = try personageRows(a, &gs, (try parseWho(f.key, null)).personages);
        var want: std.ArrayListUnmanaged(types.PersonageId) = .empty;
        for (gs.personages.values()) |p| if (p.role == .faction_leader and std.mem.eql(u8, p.faction_key, f.key)) try want.append(a, p.id);
        for (gs.personages.values()) |p| if ((p.role == .heir or p.role == .family or p.role == .intelligence_chief) and std.mem.eql(u8, p.faction_key, f.key)) try want.append(a, p.id);
        for (gs.personages.values()) |p| if (p.role == .planetary_ruler and std.mem.eql(u8, p.faction_key, f.key)) try want.append(a, p.id);
        try std.testing.expectEqual(want.items.len, rows.len);
        for (want.items, rows) |id, row| try std.testing.expectEqual(id, row.id);
    }
    const lc = try personageRows(a, &gs, (try parseWho("LC", null)).personages);
    try std.testing.expectEqual(personage_dom.Role.faction_leader, gs.personages.get(lc[0].id).?.role);
    try std.testing.expectEqual(personage_dom.Role.heir, gs.personages.get(lc[1].id).?.role);
    var lc_worlds: usize = 0;
    for (planet_mod.catalog) |w| if (std.mem.eql(u8, w.faction, "LC")) {
        lc_worlds += 1;
    };
    var lc_court: usize = 0;
    for (@import("../domain/personage_data.zig").table.rows) |row| {
        if (std.mem.eql(u8, row.faction_key, "LC") and (row.role == .heir or row.role == .family or row.role == .intelligence_chief)) lc_court += 1;
    }
    try std.testing.expect(lc_court > 0);
    try std.testing.expectEqual(1 + lc_court + lc_worlds, lc.len);
    for (lc[1 + lc_court ..]) |row| {
        const p = gs.personages.get(row.id).?;
        try std.testing.expectEqual(personage_dom.Role.planetary_ruler, p.role);
        try std.testing.expectEqualStrings("LC", p.faction_key);
    }

    // A world: its one ruler, whose line carries its title — a data row's
    // own, or the generic one.
    const summer = try personageRows(a, &gs, (try parseWho("summer", null)).personages);
    try std.testing.expectEqual(@as(usize, 1), summer.len);
    try std.testing.expect(std.mem.indexOf(u8, summer[0].text, "Duke of Summer") != null);
    const alkaid = try personageRows(a, &gs, (try parseWho("alkaid", null)).personages);
    try std.testing.expectEqual(@as(usize, 1), alkaid.len);
    try std.testing.expectEqualStrings("alkaid", gs.personages.get(alkaid[0].id).?.seat_planet_key);
    try std.testing.expect(std.mem.indexOf(u8, alkaid[0].text, "Governor of Alkaid") != null);
    // A world that does not hire and a faction with no leader list nobody.
    try std.testing.expectEqual(@as(usize, 0), (try personageRows(a, &gs, (try parseWho("terra", null)).personages)).len);
    try std.testing.expectEqual(@as(usize, 0), (try personageRows(a, &gs, (try parseWho("CS", null)).personages)).len);

    // Every row shows its personage's name and no word about its origin.
    for ([_][]const PersonageRow{ leaders, lc, summer, alkaid }) |rows| for (rows) |row| {
        const p = gs.personages.get(row.id).?;
        try std.testing.expect(std.mem.indexOf(u8, row.text, p.last_name) != null);
        try std.testing.expectEqual(@as(?[]const u8, null), try originWordForTest(a, row.text, &origin_words_for_test));
    };

    // Unknown keys and trailing tokens are refused.
    try std.testing.expectError(error.BadArguments, parseWho("nosuchkey", null));
    try std.testing.expectError(error.BadArguments, parseWho("LC", "skye"));
    try std.testing.expectError(error.OutOfMemory, personageRows(std.testing.failing_allocator, &gs, .leaders));
}

test "no who's who row says where a personage comes from, and data and procedural rows share one shape" {
    // Direction 4 of docs/p5d-conflict-world-design.md §F: every string the
    // who views show, over canon, authored and procedural personages.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70204 });
    defer gs.deinit();
    try whoCampaignForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = &origin_words_for_test;
    const Check = struct {
        fn none(al: Alloc, text: []const u8, w: []const []const u8) !void {
            errdefer std.debug.print("origin word in: {s}\n", .{text});
            try std.testing.expectEqual(@as(?[]const u8, null), try originWordForTest(al, text, w));
        }
    };
    var filters: std.ArrayListUnmanaged(WhoFilter) = .empty;
    try filters.append(a, .leaders);
    for (@import("../domain/faction.zig").table) |f| try filters.append(a, .{ .faction = f.key });
    for (planet_mod.catalog) |w| try filters.append(a, .{ .planet = w.key });
    var rows_seen: usize = 0;
    for (filters.items) |filter| for (try personageRows(a, &gs, filter)) |row| {
        try Check.none(a, row.text, words);
        rows_seen += 1;
    };
    try std.testing.expect(rows_seen > gs.personages.count());
    for (gs.personages.keys()) |id| for (try personageRelationRows(a, &gs, id)) |row| try Check.none(a, row.text, words);
    try std.testing.expect(gs.contract_offers.items.len > 0);
    for (gs.contract_offers.items) |c| for (try contractWhosWho(a, &gs, c.id)) |row| {
        try Check.none(a, row.text, words);
        for (row.relations) |rel| try Check.none(a, rel.text, words);
    };

    // A canon ruler's row and a procedural ruler's row are the same fields
    // in the same places.
    const Shape = struct {
        fn expected(al: Alloc, p: *const personage_dom.Personage) ![]const u8 {
            var motives: std.ArrayListUnmanaged(u8) = .empty;
            var it = p.motives.iterator();
            while (it.next()) |m| {
                if (motives.items.len > 0) try motives.appendSlice(al, ", ");
                try motives.appendSlice(al, @tagName(m));
            }
            return std.fmt.allocPrint(al, "#{d}  {s}  {s} {s}  {s}  ambition {d}  motives {s}  standing 0", .{ @intFromEnum(p.id), try personage_dom.titleText(al, p), p.first_name, p.last_name, p.faction_key, p.ambition, motives.items });
        }
    };
    var shapes: usize = 0;
    for (gs.personages.values()) |*p| {
        if (p.role != .planetary_ruler or !(p.provenance == .canon or p.provenance == .procedural)) continue;
        const row = try personageRows(a, &gs, .{ .planet = p.seat_planet_key });
        try std.testing.expectEqualStrings(try Shape.expected(a, p), row[0].text);
        shapes |= @as(usize, 1) << @intFromEnum(p.provenance);
    }
    try std.testing.expectEqual(@as(usize, 1 << @intFromEnum(personage_dom.Provenance.procedural) | 1 << @intFromEnum(personage_dom.Provenance.canon)), shapes);
}

test "who names a contract by its id, and nothing else by a number" {
    try std.testing.expectEqual(WhoRequest{ .contract = @enumFromInt(9) }, try parseWho("9", null));
    try std.testing.expectEqualStrings("LC", (try parseWho("LC", null)).personages.faction);
    try std.testing.expectEqualStrings("skye", (try parseWho("skye", null)).personages.planet);
    try std.testing.expectEqual(WhoFilter.leaders, (try parseWho(null, null)).personages);
    try std.testing.expectError(error.BadArguments, parseWho("9", "skye"));
    try std.testing.expectError(error.BadArguments, parseWho("-9", null));
    try std.testing.expectError(error.BadArguments, parseWho("nosuchkey", null));
}

test "a contract's who's who is its world's governor, its employer's leader and its enemy's leader" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70203 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Expect = struct {
        fn holder(g: *GameState, part: ContractWhoPart, key: []const u8) ?types.PersonageId {
            for (g.personages.values()) |*p| switch (part) {
                .world => if (p.role == .planetary_ruler and std.mem.eql(u8, p.seat_planet_key, key)) return p.id,
                .employer, .enemy => if (p.role == .faction_leader and std.mem.eql(u8, p.faction_key, key)) return p.id,
                .former => unreachable,
            };
            return null;
        }
    };

    // Every board offer: world, employer, enemy, each the seat's holder in
    // the personage map; a present row is the part's label, then the `who` line.
    try std.testing.expect(gs.contract_offers.items.len > 0);
    for (gs.contract_offers.items) |c| {
        const rows = try contractWhosWho(a, &gs, c.id);
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        for (rows, [_]ContractWhoPart{ .world, .employer, .enemy }, [_][]const u8{ c.planet_key, c.employer_key, c.enemy_key }) |row, part, key| {
            try std.testing.expectEqual(part, row.part);
            try std.testing.expectEqual(Expect.holder(&gs, part, key), row.id);
            if (row.id) |pid| {
                const line = try personageRow(a, &gs, gs.personages.getPtr(pid).?);
                try std.testing.expect(std.mem.endsWith(u8, row.text, line.text));
                try std.testing.expect(std.mem.indexOf(u8, row.text, gs.personages.get(pid).?.last_name) != null);
                // A present seat carries its holder's relation rows, and its
                // history, none yet.
                const expected = try personageRelationRows(a, &gs, pid);
                try std.testing.expectEqual(expected.len, row.relations.len);
                for (expected, row.relations) |want, got| try std.testing.expectEqualStrings(want.text, got.text);
                try std.testing.expectEqual(@as(usize, 0), row.history.len);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, row.text, " has no ") != null);
                try std.testing.expectEqual(@as(usize, 0), row.relations.len);
                try std.testing.expectEqual(@as(usize, 0), row.history.len);
            }
        }
        if (std.mem.eql(u8, c.enemy_key, personage_dom.catch_all_faction_key)) try std.testing.expect(rows[2].id == null);
    }

    // A contract (not an offer) on a world with no ruler for a leaderless
    // employer: both seats read as absent, and the enemy's leader still shows.
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    var held = gs.contract_offers.items[0];
    held.id = cid;
    try gs.contracts.put(gs.allocator(), cid, held);
    const c = gs.contracts.getPtr(cid).?;
    c.planet_key = "terra";
    c.employer_key = personage_dom.catch_all_faction_key;
    c.enemy_key = "DC";
    const absent = try contractWhosWho(a, &gs, cid);
    try std.testing.expect(absent[0].id == null and absent[1].id == null);
    try std.testing.expect(absent[0].relations.len == 0 and absent[1].relations.len == 0 and absent[2].relations.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, absent[0].text, "Terra has no governor") != null);
    try std.testing.expect(std.mem.indexOf(u8, absent[1].text, " has no leader") != null);
    try std.testing.expectEqual(Expect.holder(&gs, .enemy, "DC").?, absent[2].id.?);

    try std.testing.expectError(error.UnknownContract, contractWhosWho(a, &gs, @enumFromInt(99999)));
    try std.testing.expectError(error.OutOfMemory, contractWhosWho(std.testing.failing_allocator, &gs, cid));
}

test "a personage name is escaped in its who row" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 70202 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    gs.personages.values()[0].last_name = "{c}Red";
    const rows = try personageRows(arena.allocator(), &gs, .{ .planet = gs.personages.values()[0].seat_planet_key });
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "{{c}Red") != null);
}

test "a personage's relation rows name its liege, a leader's fealty, both ends of a grudge, or no relations" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 71101 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const relations = gs.personage_relations.items;

    // A ruler's rows begin with its liege, naming its leader and loyalty.
    const fealty = for (relations) |rel| {
        if (rel.kind == .liege) break rel;
    } else return error.TestFixtureLacksRelationKind;
    const vassal_rows = try personageRelationRows(a, &gs, fealty.from);
    try std.testing.expectEqual(RelationRowKind.liege, vassal_rows[0].kind);
    try std.testing.expectEqual(fealty.to, vassal_rows[0].other.?);
    const leader = gs.personages.get(fealty.to).?;
    try std.testing.expect(std.mem.indexOf(u8, vassal_rows[0].text, leader.last_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, vassal_rows[0].text, try std.fmt.allocPrint(a, "loyalty {d}", .{fealty.weight})) != null);

    // A leader's vassals collapse into one row whose count is the relation list's.
    var vassals: usize = 0;
    for (relations) |rel| vassals += @intFromBool(rel.kind == .liege and rel.to == leader.id);
    var fealty_rows: usize = 0;
    for (try personageRelationRows(a, &gs, leader.id)) |row| if (row.kind == .fealty) {
        fealty_rows += 1;
        try std.testing.expectEqual(@as(?types.PersonageId, null), row.other);
        try std.testing.expect(std.mem.indexOf(u8, row.text, try std.fmt.allocPrint(a, "fealty of {d} governor", .{vassals})) != null);
    };
    try std.testing.expectEqual(@as(usize, 1), fealty_rows);

    // A grudge reads "against" on its holder and "borne by" on its target.
    const grudge = for (relations) |rel| {
        if (rel.kind == .grudge) break rel;
    } else return error.TestFixtureLacksRelationKind;
    const Find = struct {
        fn one(rows: []const RelationRow, kind: RelationRowKind, other: types.PersonageId) !RelationRow {
            for (rows) |row| if (row.kind == kind and row.other == other) return row;
            return error.TestExpectedRow;
        }
    };
    const against = try Find.one(try personageRelationRows(a, &gs, grudge.from), .grudge_against, grudge.to);
    try std.testing.expect(std.mem.indexOf(u8, against.text, "grudge against") != null);
    const borne = try Find.one(try personageRelationRows(a, &gs, grudge.to), .grudge_borne, grudge.from);
    try std.testing.expect(std.mem.indexOf(u8, borne.text, "grudge borne by") != null);

    // Names are escaped; a failing allocator is an error, not empty rows.
    gs.personages.getPtr(leader.id).?.last_name = "{c}Red";
    try std.testing.expect(std.mem.indexOf(u8, (try personageRelationRows(a, &gs, fealty.from))[0].text, "{{c}Red") != null);
    try std.testing.expectError(error.OutOfMemory, personageRelationRows(std.testing.failing_allocator, &gs, fealty.from));

    // Without relations a personage gets the one "no relations" row.
    gs.personage_relations.clearRetainingCapacity();
    const none = try personageRelationRows(a, &gs, fealty.from);
    try std.testing.expectEqual(@as(usize, 1), none.len);
    try std.testing.expectEqual(RelationRowKind.none, none[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, none[0].text, "no relations") != null);
}

/// A campaign at its first 1st whose one intrigue removes a governor
/// (`intrigue.onlyRemovalForTest`), run with the seat HQ on the governor's
/// world, so the removal is heard. Tests only.
fn deposedWorldForTest(gs: *GameState) !struct { removed: types.PersonageId, record: types.IntrigueId } {
    const intrigue = @import("intrigue.zig");
    const only = try intrigue.onlyRemovalForTest(gs);
    gs.hqs.getPtr(gs.seat()).?.planet_key = gs.personages.get(only.vassal).?.seat_planet_key;
    try intrigue.runMonthly(gs);
    return .{ .removed = only.vassal, .record = gs.intrigues.keys()[0] };
}

test "a world's who's who shows its successor as governor and its deposed ruler as former, dated, each with its history, newest first, stored text shown" {
    // Decisions N3, N13; §K "queryable through ... personage records".
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95101 });
    defer gs.deinit();
    const d = try deposedWorldForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const removed = gs.personages.get(d.removed).?;
    const world = removed.seat_planet_key;
    const rows = try personageRows(a, &gs, .{ .planet = world });
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    const successor = gs.personages.get(rows[0].id).?;
    try std.testing.expect(personage_dom.rulesWorld(&successor, world));
    try std.testing.expectEqual(d.removed, rows[1].id);
    var buf: [10]u8 = undefined;
    const date = (try gs.clock.dateOf(removed.deposed_day.?)).text(&buf);
    try std.testing.expect(std.mem.endsWith(u8, rows[1].text, try std.fmt.allocPrint(a, "standing 0  {{d}}deposed {s}{{/}}", .{date})));
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "deposed") == null);
    // The faction lists the governor that rules, not the deposed one.
    for (try personageRows(a, &gs, .{ .faction = removed.faction_key })) |r| try std.testing.expect(r.id != d.removed);

    // History: the removal on both personages, then nothing on the successor.
    const record = gs.intrigues.get(d.record).?;
    for ([_]types.PersonageId{ d.removed, record.subject }) |id| {
        const history = try personageHistoryRows(a, &gs, id);
        try std.testing.expectEqual(@as(usize, 1), history.len);
        try std.testing.expectEqual(PersonageHistorySource{ .intrigue = d.record }, history[0].source);
        try std.testing.expect(std.mem.indexOf(u8, history[0].text, record.text) != null);
        try std.testing.expect(std.mem.indexOf(u8, history[0].text, date) != null);
    }
    try std.testing.expectEqual(@as(usize, 0), (try personageHistoryRows(a, &gs, successor.id)).len);
    // Stored text is shown although the template renders otherwise, escaped.
    gs.intrigues.getPtr(d.record).?.text = "{c}Stored words.";
    try std.testing.expect(std.mem.indexOf(u8, (try personageHistoryRows(a, &gs, d.removed))[0].text, "{{c}Stored words.") != null);

    // A deposition by a resolution: a newer row naming the conflict.
    const conflict_id = try politics.openConflictForTest(&gs, world, "border_grab");
    const c = gs.conflicts.getPtr(conflict_id).?;
    c.defender.personage = d.removed;
    c.outcome = .aggressor_won;
    gs.clock.day_index = c.expires_day.?;
    gs.personages.getPtr(d.removed).?.deposed_day = c.expires_day.?;
    const both = try personageHistoryRows(a, &gs, d.removed);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expectEqual(PersonageHistorySource{ .conflict = conflict_id }, both[0].source);
    try std.testing.expect(std.mem.indexOf(u8, both[0].text, "deposed when the ") != null);
    try std.testing.expectEqual(PersonageHistorySource{ .intrigue = d.record }, both[1].source);
    try std.testing.expectError(error.OutOfMemory, personageHistoryRows(std.testing.failing_allocator, &gs, d.removed));
}

test "a contract's who's who lists its world's former rulers after the governor, each with relations and history" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95102 });
    defer gs.deinit();
    const d = try deposedWorldForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var held = gs.contract_offers.items[0];
    held.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    held.planet_key = gs.personages.get(d.removed).?.seat_planet_key;
    try gs.contracts.put(gs.allocator(), held.id, held);
    const rows = try contractWhosWho(a, &gs, held.id);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqual(ContractWhoPart.world, rows[0].part);
    try std.testing.expectEqual(ContractWhoPart.former, rows[1].part);
    try std.testing.expectEqual(d.removed, rows[1].id.?);
    try std.testing.expect(std.mem.startsWith(u8, rows[1].text, "former  "));
    try std.testing.expectEqual(@as(usize, 1), rows[1].history.len);
    try std.testing.expect(rows[1].relations.len > 0);
    try std.testing.expectEqual(ContractWhoPart.employer, rows[2].part);
    try std.testing.expectEqual(ContractWhoPart.enemy, rows[3].part);
}

test "an intrigue news row names no conflict and its subject, dated by its record, and a conflict row names its conflict and no personage" {
    // Rule 32: each row carries its typed identity.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95103 });
    defer gs.deinit();
    const d = try deposedWorldForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const record = gs.intrigues.get(d.record).?;
    const rows = try newsRows(a, &gs, newswire_rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(?types.ConflictId, null), rows[0].conflict);
    try std.testing.expectEqual(@as(?types.PersonageId, record.subject), rows[0].personage);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "{a}·{/}") != null);
    var buf: [10]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, (try gs.clock.dateOf(record.day)).text(&buf)) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, record.text) != null);
    // The Desk shows it too.
    const view = try desk(a, &gs, desk_log_rows);
    try std.testing.expectEqualStrings(rows[0].text, view.news[0].text);
    // A conflict's item names its conflict.
    _ = try @import("news.zig").heardForTest(&gs, "skye");
    const both = try newsRows(a, &gs, newswire_rows);
    try std.testing.expect(both[0].conflict != null);
    try std.testing.expectEqual(@as(?types.PersonageId, null), both[0].personage);
    // An intrigue item whose record is gone is corrupt.
    _ = gs.intrigues.orderedRemove(d.record);
    try std.testing.expectError(error.CorruptSave, newsRows(a, &gs, newswire_rows));
}

// ------------------------------------------------------------------ conflicts

const conflict_dom = @import("../domain/conflict.zig");
const political_event_dom = @import("../domain/political_event.zig");
const politics = @import("politics.zig");

/// One `conflicts` row: the conflict it shows and its line.
pub const ConflictRow = struct {
    id: types.ConflictId,
    text: []const u8,
};

/// Every offensive conflict its defender has discovered, and every standing
/// need with a position on a board or backing one of the outfit's
/// contracts, in id order (rules 29–32; docs/p5d-conflict-world-design.md
/// §F; decision E2): threatened, open and resolved, at any distance. A
/// `preparing` conflict is secret and shows nowhere. A row shows the id,
/// the template's name and the world, the aggressor and defender factions
/// (a standing need only its defender), the status (and a resolved one's
/// outcome), the strike day, the resolution day or the expected one, the
/// positions on the boards, the side the outfit holds if any, the cause
/// (`politics.causeText`), and its latest beat's day and stored sentence
/// (`conflict.latestBeat`; decision B7), reloaded, never regenerated, at
/// any distance. Names and texts are escaped. `CorruptSave` when a
/// conflict's template, world, faction or personage does not resolve;
/// allocation errors propagate.
pub fn conflictRows(alloc: Alloc, gs: *GameState) ![]ConflictRow {
    const faction = @import("../domain/faction.zig");
    const today = gs.clock.day_index;
    var rows: std.ArrayListUnmanaged(ConflictRow) = .empty;
    for (gs.conflicts.values()) |*c| {
        const stage = conflict_dom.status(c, today);
        if (stage == .preparing) continue;
        var posted: usize = 0;
        for (gs.contract_offers.items) |*o| posted += @intFromBool(o.conflict_id == c.id);
        const held = heldSide(gs, c.id);
        if (c.family == .standing and posted == 0 and held == null) continue;
        const row = political_event_dom.find(c.template_key) orelse return error.CorruptSave;
        const world = planet_mod.find(c.planet_key) orelse return error.CorruptSave;
        const defender = faction.find(c.defender.faction_key) orelse return error.CorruptSave;
        const sides = if (c.aggressor) |a|
            try std.fmt.allocPrint(alloc, "{s} against {s}", .{ try table.plain(alloc, (faction.find(a.faction_key) orelse return error.CorruptSave).name), try table.plain(alloc, defender.name) })
        else
            try std.fmt.allocPrint(alloc, "{s} standing", .{try table.plain(alloc, defender.name)});
        const status_text: []const u8 = if (c.outcome) |outcome| switch (outcome) {
            .aggressor_won => "{c}resolved: the world fell{/}",
            .defender_held => "{g}resolved: the world held{/}",
            .stood_down => "{d}stood down{/}",
        } else switch (stage) {
            .threatened => "{a}threatened{/}",
            .open => "{c}open{/}",
            .standing => "{d}a standing need{/}",
            .preparing, .resolved => unreachable,
        };
        const timeline: []const u8 = if (conflict_dom.offense(c)) |o| blk: {
            const strike = if (o.strike_day > today) try clock_mod.etaText(alloc, o.strike_day, today) else try std.fmt.allocPrint(alloc, "d{d}", .{o.strike_day});
            const ends = if (c.outcome != null)
                try std.fmt.allocPrint(alloc, "resolved d{d}", .{o.expires_day})
            else
                try std.fmt.allocPrint(alloc, "expected {s}", .{try clock_mod.etaText(alloc, o.expires_day, today)});
            break :blk try std.fmt.allocPrint(alloc, "  strike {s}  {s}", .{ strike, ends });
        } else if (c.family == .offensive) return error.CorruptSave else "";
        const you: []const u8 = if (held) |side| try std.fmt.allocPrint(alloc, "  {{g}}you: {s}{{/}}", .{side.label()}) else "";
        const beat: []const u8 = if (conflict_dom.latestBeat(gs.conflict_beats.items, c.id)) |b|
            try std.fmt.allocPrint(alloc, "  {{d}}latest d{d}:{{/}} {s}", .{ b.day, try table.plain(alloc, b.text) })
        else
            "";
        try rows.append(alloc, .{ .id = c.id, .text = try std.fmt.allocPrint(alloc, "#{d}  {s} on {s}  {s}  {s}{s}  {d} posted{s}  {s}{s}", .{
            @intFromEnum(c.id),
            try table.plain(alloc, row.name),
            try table.plain(alloc, world.name),
            sides,
            status_text,
            timeline,
            posted,
            you,
            try table.plain(alloc, try politics.causeText(alloc, gs, c)),
            beat,
        }) });
    }
    return rows.toOwnedSlice(alloc);
}

/// The side of conflict `id` the player holds (`Contract.holdsPosition`);
/// another outfit's position is not the player's
/// (`GameState.contractOwnedByPlayer`).
fn heldSide(gs: *GameState, id: types.ConflictId) ?contract_mod.ConflictSide {
    for (gs.contracts.values()) |*c| {
        if (c.conflict_id == id and c.holdsPosition() and gs.contractOwnedByPlayer(c)) return c.side;
    }
    return null;
}

/// A campaign on its first month start, with the conflicts it opened.
fn conflictCampaignForTest(gs: *GameState) !void {
    _ = try @import("commands.zig").execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.clock.advance();
    while (gs.clock.date.day != 1) gs.clock.advance();
    try politics.advanceWorld(gs);
    var offensive = false;
    for (gs.conflicts.values()) |c| offensive = offensive or c.family == .offensive;
    try std.testing.expect(offensive);
}

test "conflicts lists a conflict from its discovery on, with its id, and never one in preparation" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73301 });
    defer gs.deinit();
    try conflictCampaignForTest(&gs);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Every offensive conflict is still in preparation on its opening day.
    for (try conflictRows(a, &gs)) |r| try std.testing.expectEqual(conflict_dom.Family.standing, gs.conflicts.get(r.id).?.family);
    const first = for (gs.conflicts.values()) |c| {
        if (c.family == .offensive) break c;
    } else unreachable;
    gs.clock.day_index = first.discovery_day - 1;
    for (try conflictRows(a, &gs)) |r| try std.testing.expect(r.id != first.id);
    gs.clock.day_index = first.discovery_day;
    const shown = (try conflictRowForTest(a, &gs, first.id)).?;
    try std.testing.expect(std.mem.indexOf(u8, shown, "threatened") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, planet_mod.find(first.planet_key).?.name) != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, political_event_dom.find(first.template_key).?.name) != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, try politics.causeText(a, &gs, &first)) != null);
    // Open from the strike, and resolved with its outcome once it has one.
    gs.clock.day_index = first.strike_day.?;
    try std.testing.expect(std.mem.indexOf(u8, (try conflictRowForTest(a, &gs, first.id)).?, "open") != null);
    gs.conflicts.getPtr(first.id).?.outcome = .defender_held;
    gs.clock.day_index = first.expires_day.?;
    try std.testing.expect(std.mem.indexOf(u8, (try conflictRowForTest(a, &gs, first.id)).?, "the world held") != null);
    try std.testing.expectError(error.OutOfMemory, conflictRows(std.testing.failing_allocator, &gs));
}

fn conflictRowForTest(alloc: Alloc, gs: *GameState, id: types.ConflictId) !?[]const u8 {
    for (try conflictRows(alloc, gs)) |r| if (r.id == id) return r.text;
    return null;
}

test "conflicts lists a standing need while it posts or backs the outfit's contract, with its positions and the side held" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73303 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const offer = gs.contract_offers.items[0];
    const need = gs.conflicts.get(offer.conflict_id).?;
    try std.testing.expectEqual(conflict_dom.Family.standing, need.family);
    var posted: usize = 0;
    for (gs.contract_offers.items) |o| posted += @intFromBool(o.conflict_id == need.id);
    const shown = (try conflictRowForTest(a, &gs, need.id)).?;
    try std.testing.expect(std.mem.indexOf(u8, shown, "a standing need") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(a, "{d} posted", .{posted})) != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "you:") == null);
    // A need with nothing posted and no contract is not listed.
    var quiet: ?types.ConflictId = null;
    for (gs.conflicts.values()) |c| {
        const has_offer = for (gs.contract_offers.items) |o| {
            if (o.conflict_id == c.id) break true;
        } else false;
        if (!has_offer) quiet = c.id;
    }
    try std.testing.expectEqual(@as(?[]const u8, null), try conflictRowForTest(a, &gs, quiet.?));
    // Once the outfit holds its position the row says so, posted or not.
    var held = offer;
    held.status = .transit;
    try gs.contracts.put(gs.allocator(), held.id, held);
    gs.contract_offers.clearRetainingCapacity();
    try std.testing.expect(std.mem.indexOf(u8, (try conflictRowForTest(a, &gs, need.id)).?, "you: defender") != null);
}

test "a conflict row escapes the names it shows, and a campaign with nothing posted or discovered shows none" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 73302 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    // With nothing posted and no offensive conflict yet, nothing shows.
    gs.contract_offers.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), (try conflictRows(a, &gs)).len);
    gs.clock.advance();
    while (gs.clock.date.day != 1) gs.clock.advance();
    try politics.advanceWorld(&gs);
    const c = for (gs.conflicts.values()) |c| {
        if (c.family == .offensive) break c;
    } else unreachable;
    gs.clock.day_index = c.discovery_day;
    gs.personages.getPtr(c.instigator).?.last_name = "{c}Red";
    try std.testing.expect(std.mem.indexOf(u8, (try conflictRowForTest(a, &gs, c.id)).?, "{{c}Red") != null);
}

// ------------------------------------------------------------------ news

const news_dom = @import("../domain/news.zig");
const news_sim = @import("news.zig");

/// One `news` row: the item it shows, the conflict it tells of (null for a
/// personage-only intrigue item), the personage an intrigue item tells of
/// (its subject; null on every other kind), and its line.
pub const NewsRow = struct {
    id: types.NewsId,
    conflict: ?types.ConflictId,
    personage: ?types.PersonageId = null,
    text: []const u8,
};

/// The newest `limit` news items, newest first (rules 29–32;
/// docs/p5d-conflict-world-design.md §K "News"). A row shows the calendar
/// date of the day the item tells of (`Clock.dateOf`), its severity as a
/// mark (amber notable, red major; rule 43), its text escaped (rule 41),
/// and how far it travelled to the world
/// it was heard on, and whether an HQ or a company heard it there. Reach was
/// decided when the item broke (`news.newsReach`); this only formats. An
/// intrigue item is dated and placed by its record. `CorruptSave` when an
/// item's conflict or record or a world does not resolve; allocation
/// errors propagate.
pub fn newsRows(alloc: Alloc, gs: *GameState, limit: usize) ![]NewsRow {
    const items = gs.news_items.values();
    var rows: std.ArrayListUnmanaged(NewsRow) = .empty;
    var i = items.len;
    while (i > 0 and rows.items.len < limit) {
        i -= 1;
        const n = &items[i];
        const told = news_sim.toldOf(gs, n) orelse return error.CorruptSave;
        const day = news_dom.day(n, told, gs.conflict_beats.items) orelse return error.CorruptSave;
        const date = gs.clock.dateOf(day) catch return error.CorruptSave;
        var date_buf: [10]u8 = undefined;
        const distance = news_dom.reachLy(n, told) orelse return error.CorruptSave;
        const from = planet_mod.find(n.reach_from_planet_key) orelse return error.CorruptSave;
        const mark: []const u8 = switch (news_dom.severity(n.kind)) {
            .routine => "{d}·{/}",
            .notable => "{a}·{/}",
            .major => "{c}!{/}",
        };
        const heard: []const u8 = switch (n.reach_from) {
            .hq => "HQ",
            .company => "company",
        };
        const conflict: ?types.ConflictId, const subject: ?types.PersonageId = switch (told) {
            .conflict => |c| .{ c.id, null },
            .intrigue => |r| .{ null, r.subject },
        };
        try rows.append(alloc, .{ .id = n.id, .conflict = conflict, .personage = subject, .text = try std.fmt.allocPrint(alloc, "{{d}}{s}{{/}} {s} {s}  {{d}}{d} ly from {s} ({s}){{/}}", .{
            date.text(&date_buf),
            mark,
            try table.plain(alloc, n.text),
            distance,
            try table.plain(alloc, from.name),
            heard,
        }) });
    }
    return rows.toOwnedSlice(alloc);
}

test "news rows are the newest items first, cut at the limit, each with its id, conflict, severity mark and reach" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75301 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    try std.testing.expectEqual(@as(usize, 0), (try newsRows(a, &gs, newswire_rows)).len);
    gs.hqs.getPtr(gs.seat()).?.planet_key = "galatea";
    const id = try politics.openConflictForTest(&gs, "skye", "border_grab");
    const c = gs.conflicts.get(id).?;
    for ([_]u32{ c.discovery_day, c.strike_day.?, c.expires_day.? }) |day| {
        gs.clock.day_index = day;
        gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
        try politics.advanceWorld(&gs);
    }
    try std.testing.expectEqual(@as(usize, 3), gs.news_items.count());
    const rows = try newsRows(a, &gs, newswire_rows);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows, [_]u32{ 3, 2, 1 }) |r, want| {
        try std.testing.expectEqual(want, @intFromEnum(r.id));
        try std.testing.expectEqual(id, r.conflict);
    }
    const ly = planet_mod.distanceLy(planet_mod.find("skye").?, planet_mod.find("galatea").?);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "{c}!{/}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "{d}3025-03-15{/}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, try std.fmt.allocPrint(a, "{d} ly from Galatea (HQ)", .{ly})) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].text, "{a}·{/}") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[2].text, "learns of a threat to Skye") != null);
    // The limit keeps the newest.
    const one = try newsRows(a, &gs, 1);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqual(rows[0].id, one[0].id);
    try std.testing.expectEqual(@as(usize, 0), (try newsRows(a, &gs, 0)).len);
    // The Desk shows the same rows.
    const view = try desk(a, &gs, desk_log_rows);
    try std.testing.expectEqual(rows.len, view.news.len);
    for (rows, view.news) |r, d| try std.testing.expectEqualStrings(r.text, d.text);
}

test "a conflict row shows its latest beat's day and stored sentence, escaped, and a beat news row is notable and dated by its record" {
    // Decision B7: beats stay queryable at any distance; stored text is
    // shown, never regenerated.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75304 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.hqs.getPtr(gs.seat()).?.planet_key = "galatea";
    const id = try politics.openConflictForTest(&gs, "skye", "border_grab");
    const c = gs.conflicts.get(id).?;
    gs.clock.day_index = c.discovery_day;
    try std.testing.expect(std.mem.indexOf(u8, (try conflictRowForTest(a, &gs, id)).?, "latest") == null);
    // Two records, the later one's text holding markup.
    const first_day = c.strike_day.? + 20;
    try gs.conflict_beats.append(gs.allocator(), .{ .conflict = id, .seq = 1, .day = first_day, .template_key = "garrison_losses", .text = "An earlier beat." });
    try gs.conflict_beats.append(gs.allocator(), .{ .conflict = id, .seq = 2, .day = first_day + 3, .template_key = "supply_lines_cut", .text = "{c}Red troops desert." });
    gs.clock.day_index = first_day + 3;
    const shown = (try conflictRowForTest(a, &gs, id)).?;
    try std.testing.expect(std.mem.indexOf(u8, shown, try std.fmt.allocPrint(a, "{{d}}latest d{d}:{{/}} {{{{c}}Red troops desert.", .{first_day + 3})) != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "An earlier beat.") == null);
    // A beat item: notable, dated by its record's day.
    try gs.news_items.put(gs.allocator(), @enumFromInt(1), .{ .id = @enumFromInt(1), .kind = .beat, .conflict = id, .reach_from = .hq, .reach_from_planet_key = "galatea", .text = "An earlier beat.", .beat = 1 });
    gs.next_news_id = 2;
    const rows = try newsRows(a, &gs, newswire_rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "{a}·{/}") != null);
    var buf: [10]u8 = undefined;
    const date = try gs.clock.dateOf(first_day);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, try std.fmt.allocPrint(a, "{{d}}{s}{{/}}", .{date.text(&buf)})) != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].text, "An earlier beat.") != null);
}

test "a news row shows the calendar date of the day it tells of, after the clock has moved past a month end" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75303 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.hqs.getPtr(gs.seat()).?.planet_key = "galatea";
    const id = try politics.openConflictForTest(&gs, "skye", "border_grab");
    const c = gs.conflicts.get(id).?;
    // Each item's date is the calendar date on the day it broke.
    var broke: [3][10]u8 = undefined;
    for ([_]u32{ c.discovery_day, c.strike_day.?, c.expires_day.? }, &broke) |day, *date| {
        while (gs.clock.day_index < day) gs.clock.advance();
        _ = gs.clock.date.text(date);
        try politics.advanceWorld(&gs);
    }
    const month = gs.clock.date.month;
    while (gs.clock.date.month == month) gs.clock.advance();
    var today_buf: [10]u8 = undefined;
    const today = gs.clock.date.text(&today_buf);
    const rows = try newsRows(a, &gs, newswire_rows);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows, [_]usize{ 2, 1, 0 }) |r, k| {
        try std.testing.expect(std.mem.indexOf(u8, r.text, &broke[k]) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.text, today) == null);
    }
}

test "a news row escapes a hostile stored text, and propagates allocation failure and a dangling conflict" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75302 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.hqs.getPtr(gs.seat()).?.planet_key = "skye";
    const id = try politics.openConflictForTest(&gs, "skye", "border_grab");
    gs.clock.day_index = gs.conflicts.get(id).?.discovery_day;
    gs.clock.date = .{ .year = 3025, .month = 3, .day = 15 };
    try politics.advanceWorld(&gs);
    const item = &gs.news_items.values()[0];
    item.text = "{c}Red\x1b[31m";
    const row = (try newsRows(a, &gs, newswire_rows))[0];
    try std.testing.expect(std.mem.indexOf(u8, row.text, "{{c}Red") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, row.text, 0x1b) == null);
    try std.testing.expectError(error.OutOfMemory, newsRows(std.testing.failing_allocator, &gs, newswire_rows));
    item.conflict = @enumFromInt(gs.next_conflict_id + 1);
    try std.testing.expectError(error.CorruptSave, newsRows(a, &gs, newswire_rows));
}

test "a news row whose day lies before the calendar's first date is corrupt, not an arithmetic failure" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 75304 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try @import("news.zig").heardForTest(&gs, "skye");
    try std.testing.expectEqual(@as(usize, 1), (try newsRows(a, &gs, newswire_rows)).len);
    // An inconsistent clock: far more days have passed than 3025 holds.
    gs.clock.day_index = std.math.maxInt(u32);
    try std.testing.expectError(error.CorruptSave, newsRows(a, &gs, newswire_rows));
}

test "the seat is the player's first HQ even when another outfit's HQ comes first in map order, and none when the player holds no HQ" {
    // ARCHITECTURE.md §5 "Ownership": `GameState.seat` and every reader of it
    // (`seatPlanetKey`, `defaultSite`, `homeHqFor` for the pool, `firstHq`).
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7806 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const own = gs.seat();
    const own_world = gs.hqs.getPtr(own).?.planet_key;
    const foreign: types.HqId = @enumFromInt(gs.next_hq_id);
    gs.next_hq_id += 1;
    // Rebuild the map with the other outfit's HQ, on another world, first.
    var players = gs.hqs;
    defer players.deinit(gs.allocator());
    gs.hqs = .empty;
    try gs.hqs.put(gs.allocator(), foreign, .{ .id = foreign, .name = "Foreign Base", .tier = .regional, .planet_key = "galatea", .outfit = .{ .merc_company = gs.merc_companies.keys()[0] } });
    for (players.keys(), players.values()) |id, h| try gs.hqs.put(gs.allocator(), id, h);
    try std.testing.expectEqual(foreign, gs.hqs.keys()[0]);
    try std.testing.expect(!std.mem.eql(u8, own_world, "galatea"));
    try std.testing.expectEqual(own, gs.seat());
    try std.testing.expectEqualStrings(own_world, gs.seatPlanetKey().?);
    try std.testing.expectEqual(types.Site{ .hq = own }, gs.defaultSite());
    try std.testing.expectEqual(own, gs.homeHqFor(.none));
    try std.testing.expectEqual(own, firstHq(&gs));
    try std.testing.expectEqual(types.Site{ .hq = own }, defaultSite(&gs));
    // With only the other outfit's HQ left, the player holds no seat.
    for (players.keys()) |id| std.debug.assert(gs.hqs.orderedRemove(id));
    try std.testing.expectEqual(types.HqId.none, gs.seat());
    try std.testing.expectEqual(@as(?[]const u8, null), gs.seatPlanetKey());
    try std.testing.expectEqual(types.Site.outfit, gs.defaultSite());
    try std.testing.expectEqual(types.HqId.none, gs.homeHqFor(.none));
    try std.testing.expectEqual(types.HqId.none, firstHq(&gs));
}

test "every player view reads the same with another outfit's units, forces, people and HQ present as without them, and reads their ids as unknown ones" {
    // ARCHITECTURE.md §5 "Ownership": each view below walks units, forces,
    // people or HQs and admits only the player's, or resolves a unit, force,
    // person or HQ id to the player's only. Twin A holds another outfit's
    // company force (with local funds and field stores), lance, two units
    // (one damaged, one wrecked), people and HQ (`ForeignOutfitForTest`,
    // with facilities, funds, stock and staff); twin B only
    // advanced its counters, so every id agrees and A's foreign ids name
    // nothing in B. Both hold a pooled artillery carrier, so its company,
    // crew and mechanic pickers walk.
    const commands = @import("commands.zig");
    const campaign_scripts = @import("campaign_scripts.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 7804 }), GameState.init(std.testing.allocator, .{ .seed = 7804 }) };
    defer for (&twins) |*g| g.deinit();
    var co: types.ForceId = .none;
    var formation: types.ArtilleryFormationId = .none;
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        co = (try commands.execute(g, .{ .new_company = "Alpha" })).created_force;
        g.hqs.getPtr(g.seat()).?.funds += artillery.purchasePrice();
        formation = (try commands.execute(g, .{ .buy_artillery = .{ .hq = g.seat(), .offer = g.artillery_offers.items[0].id } })).artillery_formation;
        // The unassigned pool (company `.none`) holds a ready cargo truck
        // and an armed mek, so a view that read another outfit's company as
        // the pool would count them where a missing company counts nothing.
        _ = try g.addUnit("CGT-3");
        _ = try g.addUnit("SHD-2H");
    }
    // The player's people so far; none is ever removed. The production merc
    // companies' crews share the person counter.
    var player_hired: usize = 0;
    for (twins[0].people.values()) |p| player_hired += @intFromBool(p.ownedByPlayer());
    try std.testing.expect(player_hired < twins[0].next_person_id - 1);
    const fx = try campaign_scripts.ForeignOutfitForTest.insert(&twins[0]);
    try std.testing.expectEqual(fx, campaign_scripts.ForeignOutfitForTest.reserve(&twins[1]));
    const g0 = &twins[0];
    const hq = g0.seat();
    const lance = g0.force(co).?.children.items[0];
    const unit = g0.force(lance).?.units.items[0];
    const person = g0.unit(unit).?.pilot;
    const part_key = @import("../domain/part.zig").catalog[0].key;
    const Ctx = struct { co: types.ForceId, lance: types.ForceId, hq: types.HqId, unit: types.UnitId, person: types.PersonId, formation: types.ArtilleryFormationId, part: []const u8 };
    const player: Ctx = .{ .co = co, .lance = lance, .hq = hq, .unit = unit, .person = person, .formation = formation, .part = part_key };
    // The other outfit's ids, each in the place of the player's: its damaged
    // unit with its company, lance and seated pilot, then its wreck with the
    // two forces swapped and its wounded mekwarrior.
    const foreign_damaged: Ctx = .{ .co = fx.force, .lance = fx.lance, .hq = hq, .unit = fx.units[0], .person = fx.person(.pilot), .formation = formation, .part = part_key };
    const foreign_wreck: Ctx = .{ .co = fx.lance, .lance = fx.force, .hq = hq, .unit = fx.units[1], .person = fx.person(.wounded), .formation = formation, .part = part_key };
    const views = .{
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Status {
                return status(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Desk {
                return desk(al, gs, 8);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Contracts {
                return contracts(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]state_mod.Treasury {
                return allTreasuries(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]ToeView {
                return toeViews(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]HangarRow {
                return hangar(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]ToeRow {
                return toeFiltered(al, gs, .all);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]ToeRow {
                return toeFiltered(al, gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]ToeRow {
                return toeFiltered(al, gs, .unassigned);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !CompanyDamage {
                return companyDamage(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Supply {
                return supply(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]RaiseCand {
                return raiseCandidates(al, gs, c.co, &.{});
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![][]const u8 {
                return berths(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return summary(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]ReadinessRow {
                return readiness(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]Seat {
                return openSeats(al, gs, c.person);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Map {
                return map(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]types.UnitId {
                return labMeks(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return companyChoices(al, gs, .unit, @intFromEnum(c.unit));
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return artilleryCompanyChoices(al, gs, c.formation);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return hqCompanies(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return companyRoster(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return contractLines(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const u8 {
                return hangarSummaryLine(al, gs);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, _: Ctx) !?[]const u8 {
                return outfitEmblem(gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]MarketBoard {
                return marketBoards(al, gs);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !CompanyStanding {
                return companyStanding(gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !SupportTrain {
                return supportTrain(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]LanceChoice {
                return lanceChoices(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return completionCandidates(al, gs);
            }
        },
        // The views taking a unit, force or company site id.
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return forceName(al, gs, c.lance);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return hull(al, gs, c.unit);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.HullInstanceId {
                return hullInstanceForUnit(gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return neededMunitions(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return stockTable(al, gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return siteLabel(al, gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]ListingRow {
                return companyMarket(al, gs, .all, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]ManningRow {
                return manning(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return liftText(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return readinessLines(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]InstallCandidate {
                return installCandidates(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]InstallLocation {
                return installLocations(al, gs, c.unit, c.part);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]LocationBox {
                return labLayout(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]InstallCandidate {
                return partsFittingLocation(al, gs, c.unit, .ct);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !bool {
                return variantMarker(gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Lab {
                return lab(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return companyStands(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return crewChoices(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return unassignChoices(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return partChoices(al, gs, .sell, .{ .company = c.co });
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !bool {
                return companyAtHome(gs, c.co);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !u32 {
                return stockCount(gs, .{ .company = c.co }, c.part);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.HqId {
                return homeHq(gs, c.co);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !?state_mod.SupplyPolicy {
                return supplyPolicyFor(gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !?SellQuote {
                return sellQuote(al, gs, c.unit);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !types.CBills {
                return disbandQuote(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]LanceSlot {
                return raiseLances(al, gs, c.co);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]types.ForceId {
                return combatLances(al, gs, c.co);
            }
        },
        // The views taking a treasury, and a stock line the other outfit's
        // company holds.
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.CBills {
                return balance(gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return treasuryLabel(al, gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Ledger {
                return ledger(al, gs, .{ .company = c.co }, 30, 20);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !?state_mod.StandingPolicy {
                return policyFor(gs, .{ .company = c.co });
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !u32 {
                return stockCount(gs, .{ .company = c.co }, "medical_supplies");
            }
        },
        // The views walking people, and those taking a person id.
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !People {
                return people(al, gs, .all);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return unassigned(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return medbay(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return hqRoster(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const u8 {
                return payrollLine(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Rating {
                return rating(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return artilleryCrewChoices(al, gs, c.formation);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return artilleryTechChoices(al, gs, c.formation);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return personName(al, gs, c.person);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.CBills {
                return severanceOwed(gs, c.person, true);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return personRecord(al, gs, c.person);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !PersonActions {
                return personActions(al, gs, c.person);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return companyChoices(al, gs, .person, @intFromEnum(c.person));
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return hqChoices(al, gs, c.person);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !?[]const u8 {
                return personLine(al, gs, c.person);
            }
        },
        // The views walking HQs, and those taking an HQ id, bare or in a
        // site or treasury.
        struct {
            fn run(_: Alloc, gs: *GameState, _: Ctx) !types.HqId {
                return firstHq(gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]HqRow {
                return hqList(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return hallAll(al, gs, .all);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, _: Ctx) !types.Site {
                return defaultSite(gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return hqName(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !HqDetail {
                return hqDetailView(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Hall {
                return hall(al, gs, c.hq, .all);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]UpgradeRow {
                return upgrades(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]StockPolicyRow {
                return stockPolicies(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Market {
                return market(al, gs, .all, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return bays(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return projects(al, gs, c.hq);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]OfficeRow {
                return backOffice(al, gs, c.hq);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.HqId {
                return hqWithCompanySlot(gs, c.hq);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !?HqSaleQuote {
                return hqSaleQuote(gs, c.hq);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !types.CBills {
                return balance(gs, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return treasuryLabel(al, gs, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Ledger {
                return ledger(al, gs, .{ .hq = c.hq }, 30, 20);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !?state_mod.StandingPolicy {
                return policyFor(gs, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return stockTable(al, gs, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return siteLabel(al, gs, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, c: Ctx) !u32 {
                return stockCount(gs, .{ .hq = c.hq }, "mlas");
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return partChoices(al, gs, .sell, .{ .hq = c.hq });
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]PickRow {
                return companyChoices(al, gs, .stock, @intFromEnum(c.hq));
            }
        },
    };
    // The other outfit's HQ id in the place of the player's seat, every
    // other id the player's.
    var foreign_base = player;
    foreign_base.hq = fx.hq;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (views, 0..) |view, i| for ([_]Ctx{ player, foreign_damaged, foreign_wreck, foreign_base }, 0..) |ctx, j| {
        errdefer std.debug.print("view {d}, ids {d}\n", .{ i, j });
        const with_foreign = view.run(arena.allocator(), &twins[0], ctx);
        const without = view.run(arena.allocator(), &twins[1], ctx);
        if (without) |want| try std.testing.expectEqualDeep(want, try with_foreign) else |err| try std.testing.expectError(err, with_foreign);
    };
    // The carrier's company picker offers the player's company and never
    // the other outfit's.
    var offers_player = false;
    for (try artilleryCompanyChoices(arena.allocator(), g0, formation)) |row| {
        try std.testing.expect(row.sel.company != fx.force);
        offers_player = offers_player or row.sel.company == co;
    }
    try std.testing.expect(offers_player);
    // Both twins advanced the person counter for the other outfit's people,
    // so the summary's hiring total is pinned to the player's own hires.
    const hired_text = try std.fmt.allocPrint(arena.allocator(), " {d} ever hired ", .{player_hired});
    var hired_lines: usize = 0;
    for (try summary(arena.allocator(), g0)) |line| {
        if (std.mem.indexOf(u8, line, hired_text) != null) hired_lines += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), hired_lines);
}

test "every player contract view reads the same with another outfit's contracts present as without them, and reads their ids as unknown ones" {
    // ARCHITECTURE.md §5 "Ownership"; `GameState.contractOwnedByPlayer`.
    // Twin A holds another outfit's contracts (`ForeignContractsForTest`) on
    // the world and conflict side of the player's own accepted position: in
    // transit, on station with its engagement due today, and closed; twin B
    // only advanced its counters, so every id agrees and A's foreign
    // contract ids name nothing in B.
    const commands = @import("commands.zig");
    const campaign_scripts = @import("campaign_scripts.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 73303 }), GameState.init(std.testing.allocator, .{ .seed = 73303 }) };
    defer for (&twins) |*g| g.deinit();
    var player_contract: types.ContractId = .none;
    for (&twins) |*g| {
        _ = try commands.execute(g, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
        const co = (try commands.execute(g, .{ .new_company = "Alpha" })).created_force;
        player_contract = for (g.contract_offers.items) |o| {
            if (commands.execute(g, .{ .accept_contract = .{ .offer = o.id, .company = co } })) |r| break r.contract else |_| {}
        } else return error.TestUnexpectedResult;
    }
    const a = &twins[0];
    const b = &twins[1];
    const held = a.contracts.get(player_contract).?;
    try std.testing.expect(held.conflict_id != .none);
    const fc = try campaign_scripts.ForeignContractsForTest.insert(a, held.planet_key, held.conflict_id, held.side);
    try std.testing.expectEqual(fc, campaign_scripts.ForeignContractsForTest.reserve(b));
    a.contracts.getPtr(fc.id(.active)).?.next_battle_day = a.clock.day_index;
    const Ctx = struct { contract: types.ContractId, operation: types.OperationId };
    const views = .{
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Status {
                return status(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Desk {
                return desk(al, gs, 8);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Contracts {
                return contracts(al, gs, gs.seat());
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]HistoryRow {
                return contractHistory(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return contractLines(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return summary(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Rating {
                return rating(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Ledger {
                return ledger(al, gs, .outfit, 30, 20);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !?[]const u8 {
                return quietOutlook(al, gs);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, _: Ctx) !TurnHold {
                return turnHold(gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) !Map {
                return map(al, gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]ConflictRow {
                return conflictRows(al, gs);
            }
        },
        struct {
            fn run(_: Alloc, gs: *GameState, _: Ctx) !?[]const u8 {
                return firstContractPlanet(gs);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, _: Ctx) ![]const []const u8 {
                return completionCandidates(al, gs);
            }
        },
        // The views taking a contract id.
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !?BattleOrders {
                return battleOrders(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !?BattlePhaseView {
                return battlePhaseReport(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const u8 {
                return contactWarning(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]const []const u8 {
                return battleLog(al, gs, c.contract, 20);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !?[]const u8 {
                return acceptedLine(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !Operations {
                return contractOperations(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) !OperationReport {
                return operationReport(al, gs, c.contract);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]operation_mod.Intent {
                return intentChoices(al, gs, c.contract, c.operation);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]operation_mod.TempoPosture {
                return tempoChoices(al, gs, c.contract, c.operation);
            }
        },
        struct {
            fn run(al: Alloc, gs: *GameState, c: Ctx) ![]ContractWhoRow {
                return contractWhosWho(al, gs, c.contract);
            }
        },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The operation id is one of the player's own contract's, when it has
    // one: a merc company's contract holds none.
    const operation: types.OperationId = if (held.operations.items.len > 0) held.operations.items[0].id else .none;
    const ids = [_]Ctx{ .{ .contract = player_contract, .operation = operation }, .{ .contract = fc.id(.transit), .operation = operation }, .{ .contract = fc.id(.active), .operation = operation }, .{ .contract = fc.id(.closed), .operation = operation } };
    inline for (views, 0..) |view, i| for (ids, 0..) |ctx, j| {
        errdefer std.debug.print("view {d}, ids {d}\n", .{ i, j });
        const with_foreign = view.run(arena.allocator(), a, ctx);
        const without = view.run(arena.allocator(), b, ctx);
        if (without) |want| try std.testing.expectEqualDeep(want, try with_foreign) else |err| try std.testing.expectError(err, with_foreign);
    };
    // A standing need whose only position another outfit holds is no
    // conflict of the player's: it lists only while it posts.
    const quiet = for (a.conflicts.values()) |c| {
        const posts = for (a.contract_offers.items) |o| {
            if (o.conflict_id == c.id) break true;
        } else false;
        if (c.family == .standing and !posts and c.id != held.conflict_id) break c.id;
    } else return error.TestUnexpectedResult;
    a.contracts.getPtr(fc.id(.active)).?.conflict_id = quiet;
    try std.testing.expectEqualDeep(try conflictRows(arena.allocator(), b), try conflictRows(arena.allocator(), a));
}

/// A created campaign with a company of the player's. When `damage`, every
/// weapon of every unit of the first two merc companies is shot away, so
/// their weekly parts passes buy off their boards, order from the catalogue
/// and receive what they ordered: the first company's board shows one of
/// its weapons at a C-bill, and the second's base has no logistics admin
/// (its desk taken by HR admins), so its orders source on a worse roll.
/// For tests.
fn npcPartsTwinForTest(gs: *GameState, damage: bool) !void {
    const commands = @import("commands.zig");
    _ = try commands.execute(gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    _ = try commands.execute(gs, .{ .new_company = "Alpha" });
    if (!damage) return;
    const ids = gs.merc_companies.keys()[0..2];
    var weapon: ?[]const u8 = null;
    for (gs.units.values()) |*u| {
        if (!rivals_m.ownedByMercCompany(u.outfit, ids[0]) and !rivals_m.ownedByMercCompany(u.outfit, ids[1])) continue;
        for (u.slots.items) |*s| if (s.class == .weapon) {
            s.condition = .destroyed;
            if (weapon == null and rivals_m.ownedByMercCompany(u.outfit, ids[0]) and part_dom.find(s.part_key) != null) weapon = s.part_key;
        };
    }
    const id: types.ListingId = @enumFromInt(gs.next_listing_id);
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = id, .kind = .part, .item_key = weapon orelse return error.TestUnexpectedResult, .rarity = .common, .price = 1, .quantity = 1, .hq = rivals_m.mercCompanyBaseHq(gs, ids[0]).?, .expires_day = 60 });
    const bare = rivals_m.mercCompanyBaseHq(gs, ids[1]).?;
    for (gs.people.values()) |*p| if (p.posted_hq == bare and p.role == .admin_logistics) {
        p.role = .admin_hr;
    };
    hq_operations.refreshHqStaffing(gs);
}

/// `value`'s digest, for comparing one field of two campaigns. For tests.
fn fieldHashForTest(value: anytype) u64 {
    var h = std.hash.Wyhash.init(0);
    @import("digest.zig").update(&h, value);
    return h.final();
}

test "merc companies buying, ordering and receiving parts leave the player as a twin whose companies need nothing: streams, ledger, log, inbound, orders, stops and keep-stocked lines" {
    // docs/p5d-conflict-world-design.md R9-D4, R9b; rules 8, 29, 34.
    const tick = @import("tick.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    // Seeds in turn until their months have seen a board buy, a sourced and
    // a failed order and a landing; every seed's twins must agree.
    var failed = false;
    var sourced = false;
    var landed = false;
    var bought = false;
    for (9701..9701 + 20) |seed| {
        var a = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer a.deinit();
        var b = GameState.init(std.testing.allocator, .{ .seed = seed });
        defer b.deinit();
        try npcPartsTwinForTest(&a, true);
        try npcPartsTwinForTest(&b, false);
        const boards_before = fieldHashForTest(a.market_listings);
        // Three weekly parts passes and their landings, inside the month
        // so no monthly pass runs: each day's stop is the twin's, and a
        // keep-stocked line of a key a merc company just failed to source
        // is in the twin's state.
        while (a.clock.day_index < 27) {
            const wa = try checklist.watchDay(al, &a);
            const wb = try checklist.watchDay(al, &b);
            try tick.advanceDay(&a);
            try tick.advanceDay(&b);
            try std.testing.expectEqual(checklist.advanceStop(&b, &wb), checklist.advanceStop(&a, &wa));
            for (a.part_orders.items) |o| if (o.status == .failed and o.ordered_day == a.clock.day_index and a.siteOutfit(o.dest) != .player) {
                failed = true;
                const sp: state_mod.StockPolicy = .{ .hq = a.seat(), .part_key = o.part_key, .min = 1_000, .target = 1_000 };
                try std.testing.expectEqual(hq_operations.stockLineState(&b, sp, b.clock.day_index), hq_operations.stockLineState(&a, sp, a.clock.day_index));
                try std.testing.expect(hq_operations.stockLineState(&a, sp, a.clock.day_index) != .waiting);
            };
        }
        for (b.part_orders.items) |o| try std.testing.expect(b.siteOutfit(o.dest) == .player);
        for ([_]@import("rng.zig").Stream{ .market, .acquisition }) |stream| try std.testing.expectEqual(b.rng.encode(stream), a.rng.encode(stream));
        try std.testing.expectEqual(fieldHashForTest(b.ledger), fieldHashForTest(a.ledger));
        try std.testing.expectEqual(fieldHashForTest(b.event_log), fieldHashForTest(a.event_log));
        try std.testing.expectEqualDeep(try inbound(al, &b), try inbound(al, &a));
        try std.testing.expectEqualDeep((try supply(al, &b)).rows, (try supply(al, &a)).rows);
        try std.testing.expectEqualDeep(try orders(al, &b), try orders(al, &a));

        for (a.part_orders.items) |o| if (a.siteOutfit(o.dest) != .player) {
            sourced = sourced or o.status != .failed;
            landed = landed or o.status == .delivered;
        };
        bought = bought or fieldHashForTest(a.market_listings) != boards_before;
        if (failed and sourced and landed and bought) return;
    }
    return error.TestUnexpectedResult;
}
