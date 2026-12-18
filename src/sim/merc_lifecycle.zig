//! Merc-company lifecycle: the monthly bill by the player's owners, the
//! monthly fold of companies the player's solvency rule finds bankrupt, the
//! cash-pressure ladder, hull-buy toward full strength and earned air,
//! upgrades, band changes (the policy in `merc_growth`), and replacement
//! spawn.
//! Design: docs/p3f-faction-loop-design.md §5; docs/p5d-conflict-world-design.md §L7, §L8, R12, R13.
//! No MekHQ counterpart (docs/mekhq-map.md).
//! Pure: no I/O, no wall clock, no global state (ARCH rule 2).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const rng_mod = @import("rng.zig");
const market = @import("../econ/market.zig");
const chassis_mod = @import("../domain/chassis.zig");
const force = @import("../domain/force.zig");
const unit = @import("../domain/unit.zig");
const hull_instance_mod = @import("../domain/hull_instance.zig");
const rivals = @import("rivals.zig");
const roster_gen = @import("../gen/roster_gen.zig");
const rival_mod = @import("../domain/rival.zig");
const faction_mod = @import("../domain/faction.zig");
const black_market = @import("black_market.zig");
const merc_company_mod = @import("../domain/merc_company.zig");
const merc_band = @import("../domain/merc_band.zig");
const logo = @import("../domain/logo.zig");
const merc_identity = @import("merc_identity.zig");
const logo_name = @import("../gen/logo_name.zig");
const planet = @import("../domain/planet.zig");
const contract_market = @import("contract_market.zig");
const contract_control = @import("contract_control.zig");
const treasury = @import("treasury.zig");
const toe = @import("toe.zig");
const person_mod = @import("../domain/person.zig");
const person_gen = @import("../gen/person_gen.zig");
const personnel = @import("personnel.zig");
const crew = @import("crew.zig");
const hq_mod = @import("../domain/hq.zig");
const hq_ops = @import("hq_ops.zig");
const held_hulls = @import("held_hulls.zig");
const merc_growth = @import("merc_growth.zig");
const campaign_backup = @import("campaign_backup.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;

/// Single owner of merc-company liquidation (rule 20/76). Its
/// `dissolutionCause` is judged first, `liquidated` when that rule does not
/// hold, so the sale proceeds never undo a dissolution. Then its running
/// contract, if any, is breached by the player's recall rule with the
/// player's own effects omitted
/// (`contract_control.breachMercCompanyContract`;
/// docs/p5d-conflict-world-design.md R12-D4). Then every unit of
/// the company, intact or wreck, in campaign unit order, is sold by the
/// player's sale owner (`sellCompanyUnits`; docs/p5d-conflict-world-design.md
/// R10, R10-D1–D4): its `market.unitSaleValue` credited quietly to its base
/// HQ's funds, which stay with the dissolved company, inert (R6b-D5); an
/// intact hull passed to the market in its faction's name, reaching no
/// board, and a wreck's hull finalized. No listing is created. Then every
/// listing on its base HQ's board and every bay job at the base goes, so a
/// dissolved company has no board; the company keeps its empty skeleton.
/// Every person on its books is released (`prepareCrews`), with no
/// severance. Logs the dissolution with its cause. The campaign day
/// (`gs.clock.day_index`) is the liquidation's one date (rule 55): it is the
/// company's `dissolved_day`, closes and opens each sold hull's ownership
/// interval and finalizes each wreck. Draws no RNG. An unknown company does
/// nothing.
///
/// Failure-atomic (rules 7, 11-13): a failure restores the campaign from a
/// backup taken before the breach and the first sale (`campaign_backup`),
/// so nothing changes.
pub fn liquidateMercCompany(
    gs: *GameState,
    _: std.mem.Allocator,
    company_id: types.MercCompanyId,
) !void {
    if (!gs.merc_companies.contains(company_id)) return;
    const cause = (try dissolutionCause(gs, company_id)) orelse .liquidated;
    var backup = try campaign_backup.take(gs);
    sellAndDissolve(gs, company_id, cause) catch |err| {
        campaign_backup.restore(gs, backup);
        return err;
    };
    campaign_backup.discard(&backup);
}

/// `liquidateMercCompany` after its cause is judged: the breach and the
/// sales (`vacateCompany`), then the staged dissolution in one commit. A
/// failure after the breach or a sale leaves them committed for the
/// caller's backup to restore.
fn sellAndDissolve(gs: *GameState, company_id: types.MercCompanyId, cause: DissolutionCause) !void {
    try vacateCompany(gs, company_id);
    const transaction_arena = try gs.lifecycleArena();
    errdefer gs.discardLifecycleArena(transaction_arena);
    const transaction_alloc = transaction_arena.arena.allocator();
    const actions = [_]LifecycleAction{.{ .liquidate = .{
        .company_id = company_id,
        .cause = cause,
    } }};
    const stage = try stageLifecycleCommit(gs, transaction_alloc, &actions, campaignCounters(gs), gs.clock.day_index);
    var crew_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer crew_arena.deinit();
    // No company is crewed, so the copy draws nothing.
    var unused_rng = gs.rng;
    const crews = try prepareCrews(gs, crew_arena.allocator(), transaction_alloc, stagedHoldings(&stage), &unused_rng, &.{}, &.{company_id});
    const people = try stagePeople(gs, transaction_alloc, crews.hires.len);
    const log = try prepareLifecycleLog(gs, transaction_alloc, &actions);
    gs.people = people;
    gs.replaceLifecycleArena(transaction_arena);
    commitLifecycleStage(gs, stage);
    commitCrews(gs, crews);
    gs.commitLogBatch(log);
}

/// Single owner of "buy a merc company's hulls toward full strength"
/// outside the monthly pass (rule 20/76), on the campaign day: its buys
/// through the player's buy owner (`buyCompanyHulls`), then, when it bought
/// any, its crew pass (`prepareCrews`: it hires to its manning table and
/// its base HQ's desks and reseats). Commits its draws to `gs.rng`; with
/// nothing to buy it draws nothing and changes nothing. An unknown company
/// does nothing. Failure-atomic (rules 11-13): a failure restores the
/// campaign from a backup taken first (`campaign_backup`), so nothing
/// changes.
pub fn buyHullsForCompany(gs: *GameState, company_id: types.MercCompanyId) !void {
    if (!gs.merc_companies.contains(company_id)) return;
    var backup = try campaign_backup.take(gs);
    buyAndCrew(gs, company_id) catch |err| {
        campaign_backup.restore(gs, backup);
        return err;
    };
    campaign_backup.discard(&backup);
}

fn buyAndCrew(gs: *GameState, company_id: types.MercCompanyId) !void {
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const day = gs.clock.day_index;
    if (try buyCompanyHulls(gs, company_id, day) == 0) return;
    try commitCrewPass(gs, scratch_arena.allocator(), day, .{ .crewed = &.{company_id} });
}

/// Single owner of replacement merc company spawn (rule 20/76) outside the
/// monthly pass, on the campaign day: its founding (`planReplacement`),
/// committed with its log line, then its founding buy (`buyCompanyHulls`),
/// then its crew pass (`commitCrewPass`). Returns its id.
/// Commits its draws to `gs.rng`. Planning uses an arena over
/// `gs.scratch()`, released on return (rule 78). Failure-atomic (rules
/// 11-13): a failure restores the campaign from a backup taken first
/// (`campaign_backup`), so no company, HQ or id is left behind.
pub fn spawnReplacementCompany(gs: *GameState) !types.MercCompanyId {
    var backup = try campaign_backup.take(gs);
    const id = foundAndBuy(gs) catch |err| {
        campaign_backup.restore(gs, backup);
        return err;
    };
    campaign_backup.discard(&backup);
    return id;
}

fn foundAndBuy(gs: *GameState) !types.MercCompanyId {
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const day = gs.clock.day_index;
    var held = try heldLogos(scratch, gs);
    var rng = gs.rng;
    var next = campaignCounters(gs);
    var actions = [_]LifecycleAction{.{ .spawn = try planReplacement(scratch, gs, &held, day, &rng, &next) }};
    try commitLifecycle(gs, scratch, &actions, next, day, rng, null);
    const id = actions[0].spawn.company.id;
    _ = try buyCompanyHulls(gs, id, day);
    try commitCrewPass(gs, scratch, day, .{ .crewed = &.{id} });
    return id;
}

/// Every company's logo key, dissolved ones included, into `alloc`: the
/// keys a replacement's logo must avoid (`merc_identity.firstUnusedLogo`).
fn heldLogos(alloc: std.mem.Allocator, gs: *const GameState) !std.ArrayListUnmanaged([]const u8) {
    var held: std.ArrayListUnmanaged([]const u8) = .empty;
    try held.ensureTotalCapacity(alloc, gs.merc_companies.count());
    for (gs.merc_companies.values()) |company| held.appendAssumeCapacity(company.logo_key);
    return held;
}

/// A dissolving company leaves the field: its running contract, if any, is
/// breached (`contract_control.breachMercCompanyContract`;
/// docs/p5d-conflict-world-design.md §D "Release", R12-D4), so the
/// dissolved company holds no running contract, then its units are sold
/// (`sellCompanyUnits`). The breach comes first: the sale owner refuses a
/// unit of a company out on a running contract (`posture.isCompanyDeployed`).
/// Both commit before the staged dissolution, whose
/// staged forces carry the breached company's road home. Draws no RNG. A
/// failure leaves the earlier changes committed and returns its error.
fn vacateCompany(gs: *GameState, company_id: types.MercCompanyId) !void {
    try contract_control.breachMercCompanyContract(gs, company_id);
    try sellCompanyUnits(gs, company_id);
}

/// Sell every unit of merc company `company_id`, intact or wreck, in
/// campaign unit order, through the player's sale owner
/// (`held_hulls.prepareSale` / `commitSale`; docs/p5d-conflict-world-design.md
/// R10): each at its `market.unitSaleValue`, one quiet credit to its base
/// HQ's funds, its intact hull passed to the market in the company's
/// faction's name and a wreck's finalized. Draws no RNG. Each sale prepares
/// before it commits; a failure leaves the earlier sales committed and
/// returns its error.
fn sellCompanyUnits(gs: *GameState, company_id: types.MercCompanyId) !void {
    var units = std.ArrayListUnmanaged(types.UnitId).empty;
    defer units.deinit(gs.scratch());
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, company_id)) try units.append(gs.scratch(), u.id);
    for (units.items) |id| held_hulls.commitSale(gs, try held_hulls.prepareSale(gs, id));
}

/// The id counters a lifecycle operation stages: each the next id its
/// creations take.
const Counters = struct { merc_company: u32, hq: u32 };

/// The campaign's counters as they stand.
fn campaignCounters(gs: *const GameState) Counters {
    return .{ .merc_company = gs.next_merc_company_id, .hq = gs.next_hq_id };
}

const ReplacementPlan = struct {
    company: merc_company_mod.MercCompany,
    unit_name_parts: struct { last: []const u8, noun: []const u8 },
    /// Its base world and the id its base HQ takes.
    base: *const planet.Planet,
    hq: types.HqId,
};

const LifecycleStage = struct {
    merc_companies: std.AutoArrayHashMapUnmanaged(types.MercCompanyId, merc_company_mod.MercCompany),
    market_listings: std.ArrayListUnmanaged(market.Listing),
    next: Counters,
    /// The campaign's HQs, staged like `merc_companies`
    /// (`stageLifecycleHqs`), each replacement's base HQ added under its
    /// id, in action order.
    hqs: std.AutoArrayHashMapUnmanaged(types.HqId, hq_mod.Hq) = .empty,
    /// The liquidated companies' base HQs, whose bay jobs the commit strikes
    /// off (docs/p5d-conflict-world-design.md R8), in action order.
    liquidated_bases: std.ArrayListUnmanaged(types.HqId) = .empty,
    /// Replacements whose skeleton is created, in action order.
    skeletons: std.ArrayListUnmanaged(Skeleton) = .empty,
    /// The campaign's units and forces, staged in the transaction arena like
    /// `merc_companies` (`prepareLifecycleHoldings`), with room for the new
    /// forces.
    units: std.AutoArrayHashMapUnmanaged(types.UnitId, unit.Unit) = .empty,
    forces: std.AutoArrayHashMapUnmanaged(types.ForceId, force.Force) = .empty,
    /// The new skeletons' forces, prepared under the next ids, in order.
    new_forces: []const force.Force = &.{},
};

/// A replacement company whose force skeleton this stage creates.
const Skeleton = struct { company: types.MercCompanyId, name: []const u8, band: *const merc_band.Band };

const LifecycleAction = union(enum) {
    /// A dissolution whose units are already sold (`sellCompanyUnits`).
    liquidate: struct {
        company_id: types.MercCompanyId,
        cause: DissolutionCause,
    },
    spawn: ReplacementPlan,
    /// A dissolution, its units already sold, and its replacement.
    replace: struct {
        dissolved_id: types.MercCompanyId,
        cause: DissolutionCause,
        replacement: ReplacementPlan,
    },
};

/// Why a merc company dissolved, as its campaign-log line names it.
pub const DissolutionCause = enum {
    /// Bankrupt by the player's solvency rule on its own outfit
    /// (`dissolutionCause`).
    bankrupt,
    /// Liquidated directly while that rule did not hold.
    liquidated,
};

/// Single owner of the dissolution rule (docs/p5d-conflict-world-design.md §L7
/// "Dissolution", decision P6, R12-D3; rule 20): a company dissolves when
/// the player's solvency rule finds its outfit `bankrupt`
/// (`treasury.solvency`): its cash (its base HQ's funds), the liquidation
/// value of its own units and base stock and its credit line together below
/// zero. Cash below zero that its assets and credit still cover keeps it.
/// Its strength, its own contract and an overlay rival naming it keep no
/// company. Null keeps it, and an unknown company. Reads the campaign day's
/// state; changes nothing and draws nothing. `CorruptSave` for no base HQ
/// (rule 1).
pub fn dissolutionCause(gs: *GameState, company_id: types.MercCompanyId) !?DissolutionCause {
    if (!gs.merc_companies.contains(company_id)) return null;
    return switch (try treasury.solvency(gs.scratch(), gs, .{ .merc_company = company_id })) {
        .bankrupt => .bankrupt,
        .solvent, .insolvent => null,
    };
}

/// The campaign-log body of a merc company's founding (rule 28): its unit
/// name, commander and faction key. The log adds the date.
pub fn foundingLine(alloc: std.mem.Allocator, company: merc_company_mod.MercCompany) ![]const u8 {
    return std.fmt.allocPrint(alloc, "[merc] {s} founded: commander {s} {s}, faction {s}", .{ company.unit_name, company.commander_first, company.commander_last, company.faction_key });
}

/// The campaign-log body of a merc company's dissolution (rule 28): its unit
/// name and cause, `bankrupt` or `liquidated`. The log adds the date.
pub fn dissolutionLine(alloc: std.mem.Allocator, company: merc_company_mod.MercCompany, cause: DissolutionCause) ![]const u8 {
    return std.fmt.allocPrint(alloc, "[merc] {s} dissolved: {s}", .{ company.unit_name, @tagName(cause) });
}

/// The campaign-log body of a merc company's band change (rule 28;
/// docs/p5d-conflict-world-design.md R13-D9): its unit name, `promoted` or
/// `demoted`, and the label of the band it moves to. The log adds the date.
pub fn bandChangeLine(alloc: std.mem.Allocator, company: merc_company_mod.MercCompany, step: merc_growth.BandStep) ![]const u8 {
    return std.fmt.allocPrint(alloc, "[merc] {s} {s}: {s}", .{ company.unit_name, @tagName(step.direction), step.band.label });
}

/// Prepare the lifecycle lines of `actions` in action order: a dissolution
/// before its replacement's founding. Bodies are formatted in `alloc` and
/// copied into the campaign arena by the final allocation, so call this
/// last, after staging (rule 12).
fn prepareLifecycleLog(gs: *GameState, alloc: std.mem.Allocator, actions: []const LifecycleAction) !GameState.PreparedLogBatch {
    var bodies = std.ArrayListUnmanaged([]const u8).empty;
    for (actions) |action| switch (action) {
        .liquidate => |liquidation| try bodies.append(alloc, try dissolutionLine(alloc, gs.merc_companies.get(liquidation.company_id).?, liquidation.cause)),
        .spawn => |replacement| try bodies.append(alloc, try foundingLine(alloc, replacement.company)),
        .replace => |replace| {
            try bodies.append(alloc, try dissolutionLine(alloc, gs.merc_companies.get(replace.dissolved_id).?, replace.cause));
            try bodies.append(alloc, try foundingLine(alloc, replace.replacement.company));
        },
    };
    return gs.prepareLogBatch(.market, .{}, bodies.items);
}

/// Monthly lifecycle pass (docs/p3f-faction-loop-design.md §5;
/// docs/p5d-conflict-world-design.md §L7, §L8, R9a, R12, R13), in six
/// steps:
/// 1. On payday, the bill (`billCompanies`): every company undissolved at
///    the pass's start, in id order, pays its monthly bill
///    (`rivals.mercCompanyMonthlyBill`) from its base HQ's funds, quietly
///    (R12-D1, R12-D2). A replacement founded in step 2 is first billed
///    the next payday. On another day nothing is billed.
/// 2. Dissolutions and foundings (`commitDissolutions`): each company
///    active at the pass's start, in id order, that dissolves under
///    `dissolutionCause`, judged after the bill, breaches its running
///    contract and sells its units through the player's sale owner, then
///    is liquidated and replaced, in one commit. No sold hull reaches any
///    board, so no buyer in step 4 sees one (R10-D1).
/// 3. The cash-pressure ladder (`merc_growth.runLadder`): every company now
///    active, in id order, that is below zero and not out on its own
///    contract (`rivals.mercCompanyOnContract`) sells through the player's
///    sale owner until its funds are back at zero (R13-D3). The
///    fold was judged in step 2, so no ladder sale undoes or causes one
///    this pass.
/// 4. Buys: every company now active, replacements included, in id order,
///    buys its line, vehicles and earned air through the player's buy owner
///    above its reserve floor (`buyCompanyHulls`; R13-D2, R13-D5), then
///    makes its upgrades (`merc_growth.upgradeCompany`; R13-D4), so a
///    replacement buys after every survivor and each spends only what its
///    bill left.
/// 5. The crew pass (`commitCrewPass`), in one commit: every dissolved
///    company's people released, then every active company hired to its
///    manning table and reseated, then its base HQ's desks hired, in id
///    order (R5b-D2, R6b-D2), so every hull bought in step 4 is crewed and
///    every seat a sale or an upgrade emptied is filled. A step whose only
///    change is a hire or a seat still commits.
/// 6. Band changes (`commitBandChanges`): every company now active, in id
///    order, is demoted when its ladder sold a line unit in step 3, else
///    promoted when `merc_growth.bandChange` allows, all in one commit with
///    their `[merc]` lines (R13-D6, R13-D9).
/// Each step prepares before it mutates; an error in a later step leaves
/// the earlier steps committed, and the daily tick's campaign backup
/// restores the whole day (`tick.advance`; rule 17).
pub fn runMercLifecycle(gs: *GameState) !void {
    var scratch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const day = gs.clock.day_index;
    if (gs.clock.date.isPayday()) try billCompanies(gs, try activeCompanies(scratch, &gs.merc_companies));
    const dissolved = try commitDissolutions(gs, scratch, day);
    const active = try activeCompanies(scratch, &gs.merc_companies);
    const sold_line = try scratch.alloc(bool, active.len);
    for (active, sold_line) |id, *sold| sold.* = (try merc_growth.runLadder(gs, id)).sold_line;
    for (active) |id| {
        _ = try buyCompanyHulls(gs, id, day);
        _ = try merc_growth.upgradeCompany(gs, id, day);
    }
    try commitCrewPass(gs, scratch, day, .{ .dissolved = dissolved, .crewed = active });
    try commitBandChanges(gs, scratch, day, active, sold_line);
}

/// Step 6 of the monthly pass (`runMercLifecycle`): each company of
/// `companies`, in order, whose `merc_growth.bandChange` (its ladder having
/// sold a line unit when `sold_line` says so, by index) names a band, takes
/// it: its `band_key` set and its `band_since_day` set to `day`, with its
/// `[merc] <name> promoted: <label>` or `demoted` line (`bandChangeLine`),
/// all in one commit. Its base HQ, its tier and its facilities stay as built
/// (P3). Every rule and line is prepared before the first change; with no
/// change, nothing changes. Draws nothing.
fn commitBandChanges(gs: *GameState, scratch: std.mem.Allocator, day: u32, companies: []const types.MercCompanyId, sold_line: []const bool) !void {
    const Change = struct { id: types.MercCompanyId, step: merc_growth.BandStep };
    var changes = std.ArrayListUnmanaged(Change).empty;
    for (companies, sold_line) |id, sold| {
        if (try merc_growth.bandChange(gs, id, sold)) |step| try changes.append(scratch, .{ .id = id, .step = step });
    }
    if (changes.items.len == 0) return;
    const bodies = try scratch.alloc([]const u8, changes.items.len);
    for (changes.items, bodies) |change, *body| body.* = try bandChangeLine(scratch, gs.merc_companies.get(change.id).?, change.step);
    const log = try gs.prepareLogBatch(.market, .{}, bodies);
    for (changes.items) |change| {
        const company = gs.merc_companies.getPtr(change.id).?;
        company.band_key = change.step.band.key;
        company.band_since_day = day;
    }
    gs.commitLogBatch(log);
}

/// Step 1 of the monthly pass (`runMercLifecycle`): each company of
/// `companies`, in order, pays its monthly bill
/// (`rivals.mercCompanyMonthlyBill`) through
/// `rivals.chargeMercCompanyFunds`: one debit of its base HQ's funds at the
/// full rate, which may go below zero, with no ledger row, line, stop or
/// draw (docs/p5d-conflict-world-design.md R12-D1, R12-D2, R12-D6). Every
/// bill is reckoned, and every base found, before the first debit, and a
/// bill reads no funds, so one company's debit moves no other's bill.
/// Allocates nothing. `CorruptSave` for a company with no base HQ, no
/// company debited.
fn billCompanies(gs: *GameState, companies: []const types.MercCompanyId) error{CorruptSave}!void {
    for (companies) |id| _ = try rivals.mercCompanyMonthlyBill(gs, id);
    for (companies) |id| try rivals.chargeMercCompanyFunds(gs, id, try rivals.mercCompanyMonthlyBill(gs, id));
}

/// Step 2 of the monthly pass (`runMercLifecycle`): every company active at
/// its start is judged under `dissolutionCause`, in id order, before any
/// breach or sale, so the clawbacks and proceeds never undo a dissolution.
/// Then each dissolving company, in id order, breaches its running
/// contract and sells its units into its base HQ's funds
/// (`vacateCompany`). Then each is replaced (`planReplacement`), in the
/// same order, and the dissolutions and foundings commit in one commit with
/// their dissolution and founding lines and the replacements' `.rivals`
/// draws; the breaches and sales draw nothing, so the draws are those the
/// replacements alone make. Returns the dissolved ids in that order, in
/// `scratch`; with none, nothing changes. An error after a breach or a sale
/// leaves them committed, for the daily tick's campaign backup to restore
/// (`tick.advance`; rule 17).
fn commitDissolutions(gs: *GameState, scratch: std.mem.Allocator, day: u32) ![]const types.MercCompanyId {
    const Dissolution = struct { id: types.MercCompanyId, cause: DissolutionCause };
    var dissolving = std.ArrayListUnmanaged(Dissolution).empty;
    for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, company| {
        if (company.dissolved_day != 0) continue;
        const cause = (try dissolutionCause(gs, id)) orelse continue;
        try dissolving.append(scratch, .{ .id = id, .cause = cause });
    }
    if (dissolving.items.len == 0) return &.{};
    for (dissolving.items) |dissolution| try vacateCompany(gs, dissolution.id);

    var held = try heldLogos(scratch, gs);
    var actions = std.ArrayListUnmanaged(LifecycleAction).empty;
    const dissolved = try scratch.alloc(types.MercCompanyId, dissolving.items.len);
    var rng = gs.rng;
    var next = campaignCounters(gs);
    for (dissolving.items, dissolved) |dissolution, *id| {
        try actions.append(scratch, .{ .replace = .{
            .dissolved_id = dissolution.id,
            .cause = dissolution.cause,
            .replacement = try planReplacement(scratch, gs, &held, day, &rng, &next),
        } });
        id.* = dissolution.id;
    }
    try commitLifecycle(gs, scratch, actions.items, next, day, rng, null);
    return dissolved;
}

/// Step 4's buys for merc company `id` (`runMercLifecycle`), and every
/// direct buy: while its pick (`rivals.mercCompanyHullPick`, above its
/// reserve floor) is not empty, one `.market` draw over it
/// chooses a listing, and the player's buy owner buys it for the company's
/// force (`contract_market.buyHullFor`, no lance) in its outfit's scope:
/// paid from its base HQ, the listing removed, the hull acquired or moved
/// to it, its condition and the fence's fraud rolled on `.rivals`, and the
/// unit placed (`toe.placeUnitInCompany`), quietly. Each pick reads the
/// state the last buy left; every buy adds a hull it needs or, defrauded,
/// takes its listing, so the loop ends. An empty pick draws nothing.
/// Returns the buys made, frauds included. A buy that fails leaves its
/// draw unconsumed and returns its error, the earlier buys committed.
/// `CorruptSave` for a company with no company force.
fn buyCompanyHulls(gs: *GameState, id: types.MercCompanyId, day: u32) !usize {
    var arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer arena.deinit();
    var bought: usize = 0;
    while (true) : (bought += 1) {
        _ = arena.reset(.retain_capacity);
        const candidates = try rivals.mercCompanyHullPick(arena.allocator(), gs, id, day);
        if (candidates.len == 0) return bought;
        const company_force = rivals.mercCompanyForce(gs, id) orelse return error.CorruptSave;
        const before = gs.rng;
        const listing = candidates[gs.rng.random(.market).uintLessThan(usize, candidates.len)];
        _ = contract_market.buyHullFor(gs, listing, company_force, .none) catch |err| {
            gs.rng = before;
            return err;
        };
    }
}

/// The companies a crew pass releases and crews (`commitCrewPass`).
const CrewPass = struct {
    /// Companies whose people are released, in this order.
    dissolved: []const types.MercCompanyId = &.{},
    /// Companies hired for and reseated, then their desks hired, in this
    /// order.
    crewed: []const types.MercCompanyId,
};

/// Step 5 of a pass (`runMercLifecycle`): the crew pass releases
/// `pass.dissolved` and crews `pass.crewed` (`prepareCrews`), in one commit
/// with its `.rivals` draws. It commits only when the crew pass, probed on
/// a copy of the stream with its storage in `scratch`, would change
/// something.
fn commitCrewPass(gs: *GameState, scratch: std.mem.Allocator, day: u32, pass: CrewPass) !void {
    var probe_rng = gs.rng;
    const probe = try prepareCrews(gs, scratch, scratch, .{ .units = &gs.units, .forces = &gs.forces }, &probe_rng, pass.crewed, pass.dissolved);
    if (!probe.changes()) return;
    try commitLifecycle(gs, scratch, &.{}, campaignCounters(gs), day, gs.rng, pass);
}

/// Stage `actions` in a new lifecycle transaction arena
/// (`stageLifecycleCommit`, replacements named first), then, given `crews`,
/// the crew pass on the holdings they leave (`prepareCrews`, drawing on
/// `rng`), and the people map, then commit everything with the actions'
/// campaign-log lines and `rng`, the staged stream state. `next` is the
/// counters the actions leave. Fails with the campaign unchanged.
fn commitLifecycle(gs: *GameState, scratch: std.mem.Allocator, actions: []LifecycleAction, next: Counters, day: u32, rng: rng_mod.Rng, crews: ?CrewPass) !void {
    var rng_copy = rng;
    const transaction_arena = try gs.lifecycleArena();
    errdefer gs.discardLifecycleArena(transaction_arena);
    const transaction_alloc = transaction_arena.arena.allocator();
    try allocateReplacementNames(transaction_alloc, scratch, gs, actions);
    const stage = try stageLifecycleCommit(gs, transaction_alloc, actions, next, day);
    const prepared_crews: ?PreparedCrews = if (crews) |pass|
        try prepareCrews(gs, scratch, transaction_alloc, stagedHoldings(&stage), &rng_copy, pass.crewed, pass.dissolved)
    else
        null;
    const people = try stagePeople(gs, transaction_alloc, if (prepared_crews) |prepared| prepared.hires.len else 0);
    const log = try prepareLifecycleLog(gs, transaction_alloc, actions);
    // The staged people map is installed before the arena that may own the
    // live one is released.
    gs.people = people;
    gs.replaceLifecycleArena(transaction_arena);
    commitLifecycleStage(gs, stage);
    if (prepared_crews) |prepared| commitCrews(gs, prepared);
    gs.commitLogBatch(log);
    gs.rng = rng_copy;
}

/// The ids of `companies` still active (`dissolved_day == 0`), in id order,
/// into `alloc`.
fn activeCompanies(alloc: std.mem.Allocator, companies: *const std.AutoArrayHashMapUnmanaged(types.MercCompanyId, merc_company_mod.MercCompany)) ![]const types.MercCompanyId {
    var ids = std.ArrayListUnmanaged(types.MercCompanyId).empty;
    for (companies.keys(), companies.values()) |id, company| if (company.dissolved_day == 0) try ids.append(alloc, id);
    std.mem.sort(types.MercCompanyId, ids.items, {}, struct {
        fn lt(_: void, a: types.MercCompanyId, b: types.MercCompanyId) bool {
            return @intFromEnum(a) < @intFromEnum(b);
        }
    }.lt);
    return ids.items;
}

/// The holdings a staged pass leaves (`PendingHoldings`).
fn stagedHoldings(stage: *const LifecycleStage) PendingHoldings {
    return .{
        .units = &stage.units,
        .forces = &stage.forces,
        .new_forces = stage.new_forces,
        .hqs = &stage.hqs,
    };
}

/// Plan one replacement company: its identity and base world, drawn on
/// `.rivals` in the seeding order, its logo (the first key `held` does not
/// hold, which it then joins), its id and its base HQ's from `next`.
/// `HqIdExhausted` when no HQ id is left; `CorruptSave` for a broken HQ
/// counter or a faction with no world.
fn planReplacement(scratch: std.mem.Allocator, gs: *GameState, held: *std.ArrayListUnmanaged([]const u8), day: u32, rng: *rng_mod.Rng, next: *Counters) !ReplacementPlan {
    var hiring_faction_idx: [32]usize = undefined;
    var num_hiring: usize = 0;
    for (faction_mod.table, 0..) |*f, i| if (f.hires) {
        hiring_faction_idx[num_hiring] = i;
        num_hiring += 1;
    };
    std.debug.assert(num_hiring > 0);

    const archetype = &rival_mod.table.archetypes[rng.random(.rivals).uintLessThan(usize, rival_mod.table.archetypes.len)];
    const faction = &faction_mod.table[hiring_faction_idx[rng.random(.rivals).uintLessThan(usize, num_hiring)]];
    const identity = roster_gen.rollMercCompanyIdentity(rng, .rivals, archetype, faction.key);
    const base = rivals.drawMercCompanyBase(rng, faction.key) orelse return error.CorruptSave;
    // `held` holds every company's key, dissolved ones and this pass's
    // earlier replacements included, so no key is ever handed out twice.
    const logo_key = merc_identity.firstUnusedLogo(gs.player_logo_key, held.items);
    try held.append(scratch, logo_key);

    const id: types.MercCompanyId = @enumFromInt(next.merc_company);
    next.merc_company += 1;
    // The staged HQ counter runs on from the campaign's, so every id it
    // hands out is free of every HQ, live or retired.
    try gs.checkNextHqId();
    if (next.hq == std.math.maxInt(u32)) return error.HqIdExhausted;
    const hq: types.HqId = @enumFromInt(next.hq);
    next.hq += 1;
    const band = merc_band.replacementBand();
    return .{
        .company = .{ .id = id, .archetype_key = archetype.key, .commander_first = identity.first, .commander_last = identity.last, .faction_key = faction.key, .side = identity.side, .doctrine = identity.doctrine, .founded_day = day, .logo_key = logo_key, .band_key = band.key, .band_since_day = day, .ready_day = day },
        .unit_name_parts = .{ .last = identity.last, .noun = archetype.unit_noun },
        .base = base,
        .hq = hq,
    };
}

/// Name every replacement in `actions`, in action order, through
/// `merc_identity.unitName` against every existing company name and the names
/// given to earlier replacements in the same pass. Names live in `alloc`, the
/// transaction arena; the taken list lives in the operation's `scratch` and is
/// released on return (rule 78).
fn allocateReplacementNames(alloc: std.mem.Allocator, scratch: std.mem.Allocator, gs: *const GameState, actions: []LifecycleAction) !void {
    var taken = std.ArrayListUnmanaged([]const u8).empty;
    defer taken.deinit(scratch);
    var taken_listed = false;
    for (actions) |*action| {
        const replacement: *ReplacementPlan = switch (action.*) {
            .spawn => |*replacement| replacement,
            .replace => |*replace| &replace.replacement,
            .liquidate => continue,
        };
        if (!taken_listed) {
            try taken.ensureTotalCapacity(scratch, gs.merc_companies.count() + actions.len);
            for (gs.merc_companies.values()) |company| taken.appendAssumeCapacity(company.unit_name);
            taken_listed = true;
        }
        const parts = replacement.unit_name_parts;
        replacement.company.unit_name = try merc_identity.unitName(alloc, taken.items, parts.last, parts.noun);
        taken.appendAssumeCapacity(replacement.company.unit_name);
    }
}

/// Stage `actions` in `alloc`, the transaction arena, with `next` the
/// counters they leave.
fn stageLifecycleCommit(
    gs: *GameState,
    alloc: std.mem.Allocator,
    actions: []const LifecycleAction,
    next: Counters,
    day: u32,
) !LifecycleStage {
    var stage = LifecycleStage{
        .merc_companies = .empty,
        .market_listings = .empty,
        .next = next,
    };
    try stage.merc_companies.ensureTotalCapacity(alloc, gs.merc_companies.count());
    for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, source| {
        var company = source;
        // A prior lifecycle transaction can own this name; each replacement
        // stage must own its copy before its predecessor is released.
        company.unit_name = try alloc.dupe(u8, source.unit_name);
        stage.merc_companies.putAssumeCapacity(id, company);
    }
    try stage.market_listings.appendSlice(alloc, gs.market_listings.items);
    try stageLifecycleHqs(gs, alloc, &stage.hqs);

    for (actions) |action| switch (action) {
        .liquidate => |liquidation| try stageLiquidation(gs, &stage, alloc, liquidation.company_id, day),
        .spawn => |replacement| try stageReplacement(&stage, alloc, replacement),
        .replace => |replace| {
            try stageLiquidation(gs, &stage, alloc, replace.dissolved_id, day);
            try stageReplacement(&stage, alloc, replace.replacement);
        },
    };
    try prepareLifecycleHoldings(gs, alloc, &stage);
    return stage;
}

/// The company's board goes: every listing on its base HQ's board is struck
/// off (docs/p5d-conflict-world-design.md R6b-D5). Its base's bay goes
/// quiet: every job there, a fabrication, is struck off at commit (R8). It
/// is dissolved on `day`. The company keeps its skeleton and its base HQ,
/// and the base its stock and cash, its units' sale proceeds included. Its
/// units are sold before staging (`sellCompanyUnits`): `CorruptSave` when it
/// still holds one, or holds no base HQ.
fn stageLiquidation(gs: *const GameState, stage: *LifecycleStage, alloc: std.mem.Allocator, company_id: types.MercCompanyId, day: u32) !void {
    const base_hq = rivals.mercCompanyBaseHq(gs, company_id) orelse return error.CorruptSave;
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, company_id)) return error.CorruptSave;
    try stage.liquidated_bases.append(alloc, base_hq);
    var board: usize = 0;
    while (board < stage.market_listings.items.len) {
        const listing = stage.market_listings.items[board];
        if (listing.hq != base_hq) {
            board += 1;
            continue;
        }
        // A board's own listings carry no hull instance, so none is left
        // market-owned without its listing.
        std.debug.assert(listing.hull_instance_id == .none);
        _ = stage.market_listings.orderedRemove(board);
    }
    stage.merc_companies.getPtr(company_id).?.dissolved_day = day;
}

/// Stage the campaign's HQs map in `alloc`, the transaction arena, as
/// `merc_companies` is staged: a prior pass's arena may own a merc company
/// HQ's name, facilities, projects or stock, so each is copied before that
/// arena is released. The player's HQs keep their own storage. Nothing in
/// the campaign changes.
fn stageLifecycleHqs(gs: *const GameState, alloc: std.mem.Allocator, hqs: *std.AutoArrayHashMapUnmanaged(types.HqId, hq_mod.Hq)) !void {
    hqs.* = try gs.hqs.clone(alloc);
    for (hqs.values()) |*h| if (!h.ownedByPlayer()) {
        h.name = try alloc.dupe(u8, h.name);
        h.facilities = try listWithRoom(hq_mod.Facility, alloc, h.facilities.items, 0);
        h.projects = try listWithRoom(hq_mod.Project, alloc, h.projects.items, 0);
        h.stock = try h.stock.clone(alloc);
    };
}

/// A replacement joins with its skeleton and its base HQ
/// (`rivals.prepareMercCompanyBaseHq`) under its planned id, holding its
/// band's capital. Its founding buy follows the commit (`buyCompanyHulls`).
fn stageReplacement(stage: *LifecycleStage, alloc: std.mem.Allocator, replacement: ReplacementPlan) !void {
    try stage.merc_companies.put(alloc, replacement.company.id, replacement.company);
    // A company holds its skeleton and its base from spawn, even with
    // nothing bought.
    const band = merc_band.find(replacement.company.band_key).?;
    try stage.skeletons.append(alloc, .{ .company = replacement.company.id, .name = replacement.company.unit_name, .band = band });
    var hq = try rivals.prepareMercCompanyBaseHq(alloc, replacement.company.id, band, replacement.base, band.capital_cbills);
    hq.id = replacement.hq;
    try stage.hqs.put(alloc, hq.id, hq);
}

/// Stage the campaign's units and forces maps in `alloc`, the transaction
/// arena, as `merc_companies` is staged: a prior pass's arena may own an NPC
/// unit's slots or an NPC force's name and lists, so each is copied before
/// that arena is released. Then prepare the stage's skeletons
/// (`toe.npcCompanySkeleton`) under the next force ids, with room for them
/// in the staged forces map. Nothing in the campaign changes, and the
/// campaign arena is not touched.
fn prepareLifecycleHoldings(gs: *GameState, alloc: std.mem.Allocator, stage: *LifecycleStage) !void {
    stage.units = try gs.units.clone(alloc);
    for (stage.units.values()) |*u| if (!u.ownedByPlayer()) {
        u.slots = .empty;
        try u.slots.appendSlice(alloc, gs.units.get(u.id).?.slots.items);
    };
    stage.forces = try gs.forces.clone(alloc);
    for (stage.forces.values()) |*f| if (!f.ownedByPlayer()) {
        const source = gs.forces.get(f.id).?;
        f.name = try alloc.dupe(u8, source.name);
        f.units = .empty;
        try f.units.appendSlice(alloc, source.units.items);
        f.children = .empty;
        try f.children.appendSlice(alloc, source.children.items);
    };

    const specs = try alloc.alloc(GameState.ForceSpec, stage.skeletons.items.len * toe.max_npc_skeleton_forces);
    var spec_len: usize = 0;
    for (stage.skeletons.items) |skeleton| {
        spec_len += toe.npcCompanySkeleton(specs, spec_len, skeleton.company, skeleton.name, skeleton.band).len;
    }
    const new_forces = (try gs.newForces(alloc, alloc, specs[0..spec_len])).forces;
    try stage.forces.ensureUnusedCapacity(alloc, new_forces.len);
    stage.new_forces = new_forces;
}

/// Install the stage: its maps, the staged units and forces included, then
/// the liquidated companies' bases' bay jobs struck off, then the new
/// skeletons. Cannot fail.
fn commitLifecycleStage(gs: *GameState, stage: LifecycleStage) void {
    gs.merc_companies = stage.merc_companies;
    gs.market_listings = stage.market_listings;
    gs.next_merc_company_id = stage.next.merc_company;
    gs.hqs = stage.hqs;
    gs.next_hq_id = stage.next.hq;
    gs.units = stage.units;
    gs.forces = stage.forces;
    for (stage.liquidated_bases.items) |hq| {
        var i: usize = 0;
        while (i < gs.bay_jobs.items.len) {
            if (gs.bay_jobs.items[i].hq == hq) _ = gs.bay_jobs.orderedRemove(i) else i += 1;
        }
    }
    for (stage.new_forces) |f| gs.forces.putAssumeCapacity(f.id, f);
    gs.next_force_id += @intCast(stage.new_forces.len);
}

// ---- NPC crews (docs/p5d-conflict-world-design.md R5b) ----------------------

/// Whether a merc company hires `role` to its manning table
/// (docs/p5d-conflict-world-design.md R5b-D4, R7): its crews
/// (`unit.crewRoleFor`), its techs and the astechs whose teams set their
/// hours (`maintenance.techWeeklyHoursAvailable`), and its doctors and
/// medics. Admins are hired to its base HQ's desks, not its manning table
/// (`prepareHiring`, R6b-D2).
pub fn npcHiresRole(role: person_mod.Role) bool {
    return role.isCombat() or role.isTech() or role == .astech or role == .doctor or role == .medic;
}

/// Which manning-table roles a hiring pass fills (`npcHiresRole` for every
/// live pass).
pub const RoleSet = *const fn (role: person_mod.Role) bool;

/// The campaign's units, forces and HQs as they stand once a pending commit
/// lands: `units` and `forces`, plus `new_forces` and
/// `new_units`, each new unit placed in its company (`unit_companies`, by
/// index) by `toe.commitPlacementInCompany` in order, as the commit places
/// it, and `hqs`, the HQs map the commit installs, when it installs one.
pub const PendingHoldings = struct {
    units: *const std.AutoArrayHashMapUnmanaged(types.UnitId, unit.Unit),
    forces: *const std.AutoArrayHashMapUnmanaged(types.ForceId, force.Force),
    new_forces: []const force.Force = &.{},
    new_units: []const unit.Unit = &.{},
    unit_companies: []const types.ForceId = &.{},
    hqs: ?*const std.AutoArrayHashMapUnmanaged(types.HqId, hq_mod.Hq) = null,
};

/// Merc companies' crew writes, prepared by `prepareHiring` and installed by
/// `commitCrews`: the people released, the people hired (each under its
/// id and owner, a crew on its company force's books, an admin posted to
/// its base HQ), every seat the seating pass changed, and every person it
/// moved to a new force.
pub const PreparedCrews = struct {
    releases: []const types.PersonId = &.{},
    hires: []const person_mod.Person = &.{},
    seats: []const Seat = &.{},
    moves: []const Move = &.{},
    next_person_id: u32,

    pub const Seat = struct { unit: types.UnitId, pilot: types.PersonId, tech: types.PersonId };
    pub const Move = struct { person: types.PersonId, assigned_force: types.ForceId };

    /// Whether committing changes anything.
    pub fn changes(self: PreparedCrews) bool {
        return self.releases.len + self.hires.len + self.seats.len + self.moves.len > 0;
    }
};

/// The NPC crew pass (docs/p5d-conflict-world-design.md R5b-D2, R6b-D2):
/// `prepareHiring` releasing every company of `dissolved`, then crewing
/// every company of `companies` and then staffing each one's base HQ desks.
/// Seeding, founding, buying and the monthly lifecycle pass hire through
/// it.
pub fn prepareCrews(
    gs: *GameState,
    scratch: std.mem.Allocator,
    persist: std.mem.Allocator,
    pending: PendingHoldings,
    rng: *rng_mod.Rng,
    companies: []const types.MercCompanyId,
    dissolved: []const types.MercCompanyId,
) !PreparedCrews {
    return prepareHiring(gs, scratch, persist, pending, rng, .{ .released = dissolved, .crews = companies, .desks = companies });
}

/// Which companies a hiring pass releases, crews and staffs, each list in
/// the order the pass takes it, and the manning roles its crews fill.
pub const Hiring = struct {
    released: []const types.MercCompanyId = &.{},
    crews: []const types.MercCompanyId = &.{},
    desks: []const types.MercCompanyId = &.{},
    crew_roles: RoleSet = npcHiresRole,
};

/// Single owner of NPC hiring (docs/p5d-conflict-world-design.md R5b,
/// R5b-D2, R5b-D4, R5b-D5, R6b-D2): on the holdings `pending` leaves,
/// release every person on the books of each company of `hiring.released`;
/// then for each company of `hiring.crews`, in that order, hire its open
/// manning rows of the roles `hiring.crew_roles` names by the player's
/// owners (`personnel.manningNeeds` / `manningHave`, which count the
/// wounded, so only the dead and departed are replaced) and seat its units
/// by the player's auto-assign rule (`crew.autoAssignOrdinary`); then for
/// each company of `hiring.desks`, in that order, hire its base HQ's open
/// desks (`hq_mod.StaffRequirement.hiringPlan` of the HQ, against its
/// active posted admins, `hq_ops.hqStaff`), each posted to that HQ, all on
/// its own outfit. Each hire is the player's walk-in roll with no bonus
/// (`person_gen.generateWithBonus(rng, .rivals, role, 0)`), drawn in table
/// row order, a crew put on the company force's books and an admin posted,
/// with no signing bonus or cost; seating draws nothing. Ids come from
/// `next_person_id` in hire order. Works on a scratch view of the campaign
/// and changes nothing in it: each hire's storage is allocated in
/// `persist`, which must outlive the hire. `rng` is the caller's copy.
/// `PersonIdExhausted` when the counter runs out; `CorruptSave` for a
/// company with no company force or, for its desks, no base HQ.
pub fn prepareHiring(
    gs: *GameState,
    scratch: std.mem.Allocator,
    persist: std.mem.Allocator,
    pending: PendingHoldings,
    rng: *rng_mod.Rng,
    hiring: Hiring,
) !PreparedCrews {
    var view = try crewView(gs, scratch, pending);
    const seated = try scratch.alloc(PreparedCrews.Seat, view.units.count());
    for (view.units.values(), seated) |u, *seat| seat.* = .{ .unit = u.id, .pilot = u.pilot, .tech = u.tech };
    const books = gs.people.count();

    var releases: std.ArrayListUnmanaged(types.PersonId) = .empty;
    for (hiring.released) |id| for (view.people.values()) |*p| {
        if (!rivals.ownedByMercCompany(p.outfit, id) or !p.isOnBooks()) continue;
        p.status = .released;
        try releases.append(scratch, p.id);
    };
    for (hiring.crews) |id| try hireAndSeat(&view, scratch, persist, rng, id, hiring.crew_roles);
    for (hiring.desks) |id| try hireDesks(&view, scratch, persist, rng, id);

    var seats: std.ArrayListUnmanaged(PreparedCrews.Seat) = .empty;
    for (view.units.values(), seated) |u, before| {
        if (u.pilot != before.pilot or u.tech != before.tech) try seats.append(scratch, .{ .unit = u.id, .pilot = u.pilot, .tech = u.tech });
    }
    var moves: std.ArrayListUnmanaged(PreparedCrews.Move) = .empty;
    for (view.people.values()[0..books], gs.people.values()) |p, before| {
        if (p.assigned_force != before.assigned_force) try moves.append(scratch, .{ .person = p.id, .assigned_force = p.assigned_force });
    }
    return .{ .releases = releases.items, .hires = view.people.values()[books..], .seats = seats.items, .moves = moves.items, .next_person_id = view.next_person_id };
}

/// Install prepared crews: the releases (`personnel.commitDeparture`), the
/// hires, the moves, the seats and `next_person_id`, then refresh every
/// HQ's staffing (`hq_ops.refreshHqStaffing`). The caller has reserved room
/// in the people map for the hires and committed every HQ an admin is
/// posted to. Cannot fail.
pub fn commitCrews(gs: *GameState, prepared: PreparedCrews) void {
    for (prepared.releases) |id| personnel.commitDeparture(gs, id, .released);
    for (prepared.hires) |p| gs.people.putAssumeCapacity(p.id, p);
    for (prepared.moves) |move| gs.person(move.person).?.assigned_force = move.assigned_force;
    for (prepared.seats) |seat| {
        const u = gs.unit(seat.unit).?;
        u.pilot = seat.pilot;
        u.tech = seat.tech;
    }
    gs.next_person_id = prepared.next_person_id;
    hq_ops.refreshHqStaffing(gs);
}

const PeopleMap = std.AutoArrayHashMapUnmanaged(types.PersonId, person_mod.Person);

/// The campaign's people map staged in `alloc`, a lifecycle transaction's
/// arena, as `prepareLifecycleHoldings` stages units and forces: a prior
/// pass's arena may own the map or a merc company person's names, skills
/// and lists, so each is copied before that arena is released, with room
/// for `hires` more. The player's people keep their own storage. Nothing in
/// the campaign changes.
fn stagePeople(gs: *GameState, alloc: std.mem.Allocator, hires: usize) !PeopleMap {
    var people = try gs.people.clone(alloc);
    try people.ensureUnusedCapacity(alloc, hires);
    for (people.values()) |*p| if (!p.ownedByPlayer()) {
        p.first_name = try alloc.dupe(u8, p.first_name);
        p.last_name = try alloc.dupe(u8, p.last_name);
        if (p.callsign) |callsign| p.callsign = try alloc.dupe(u8, callsign);
        p.faction = try alloc.dupe(u8, p.faction);
        p.skills = try p.skills.clone(alloc);
        p.awards = try listWithRoom([]const u8, alloc, p.awards.items, 0);
        p.abilities = try listWithRoom([]const u8, alloc, p.abilities.items, 0);
        p.injuries = try listWithRoom(person_mod.Injury, alloc, p.injuries.items, 0);
    };
    return people;
}

/// A scratch view of the campaign with the holdings `pending` leaves: its
/// units, forces and people are copies in `scratch`, and its HQs are
/// `pending.hqs` when given; every other field is the campaign's own. The
/// HQs and every field but the copies are only read. Nothing allocates
/// through the view's arena.
fn crewView(gs: *GameState, scratch: std.mem.Allocator, pending: PendingHoldings) !GameState {
    var view = gs.*;
    if (pending.hqs) |hqs| view.hqs = hqs.*;
    // People first: placing a unit writes its pilot's force through the view.
    view.people = try gs.people.clone(scratch);
    const room = pending.new_units.len;
    view.forces = try pending.forces.clone(scratch);
    for (view.forces.values()) |*f| f.units = try listWithRoom(types.UnitId, scratch, f.units.items, room);
    try view.forces.ensureUnusedCapacity(scratch, pending.new_forces.len);
    for (pending.new_forces) |source| {
        var f = source;
        f.units = try listWithRoom(types.UnitId, scratch, source.units.items, room);
        view.forces.putAssumeCapacity(f.id, f);
    }
    view.units = try pending.units.clone(scratch);
    try view.units.ensureUnusedCapacity(scratch, pending.new_units.len);
    for (pending.new_units, pending.unit_companies) |u, company| {
        view.units.putAssumeCapacity(u.id, u);
        toe.commitPlacementInCompany(&view, u.id, company);
    }
    return view;
}

fn listWithRoom(comptime T: type, alloc: std.mem.Allocator, items: []const T, room: usize) !std.ArrayListUnmanaged(T) {
    var list: std.ArrayListUnmanaged(T) = .empty;
    try list.ensureTotalCapacityPrecise(alloc, items.len + room);
    list.appendSliceAssumeCapacity(items);
    return list;
}

/// Hire merc company `id`'s open rows of the roles `roles` names on `view`
/// and seat its units (`prepareHiring`). Records are allocated in `persist`.
fn hireAndSeat(view: *GameState, scratch: std.mem.Allocator, persist: std.mem.Allocator, rng: *rng_mod.Rng, id: types.MercCompanyId, roles: RoleSet) !void {
    const company = rivals.mercCompanyForce(view, id) orelse return error.CorruptSave;
    for (personnel.manningNeeds(view, company)) |row| {
        if (!roles(row.role)) continue;
        var have = personnel.manningHave(view, company, row.role);
        while (have < row.need) : (have += 1) {
            if (view.next_person_id == 0 or view.next_person_id == std.math.maxInt(u32)) return error.PersonIdExhausted;
            var p = try personnel.prepareHireIn(persist, view.clock.day_index, person_gen.generateWithBonus(rng, .rivals, row.role, 0));
            p.id = @enumFromInt(view.next_person_id);
            p.outfit = .{ .merc_company = id };
            p.assigned_force = company;
            try view.people.put(scratch, p.id, p);
            view.next_person_id += 1;
        }
    }
    _ = try crew.autoAssignOrdinary(view, company);
}

/// Hire merc company `id`'s base HQ's open desks on `view`, each admin
/// posted there (`prepareHiring`). Records are allocated in `persist`.
fn hireDesks(view: *GameState, scratch: std.mem.Allocator, persist: std.mem.Allocator, rng: *rng_mod.Rng, id: types.MercCompanyId) !void {
    const hq = try rivals.mercCompanyBase(view, id);
    for (hq.staffRequired().hiringPlan()) |desk| {
        var have = hq_ops.hqStaff(view, hq.id, desk.role).count;
        while (have < desk.need) : (have += 1) {
            if (view.next_person_id == 0 or view.next_person_id == std.math.maxInt(u32)) return error.PersonIdExhausted;
            var p = try personnel.prepareHireIn(persist, view.clock.day_index, person_gen.generateWithBonus(rng, .rivals, desk.role, 0));
            p.id = @enumFromInt(view.next_person_id);
            p.outfit = .{ .merc_company = id };
            p.posted_hq = hq.id;
            try view.people.put(scratch, p.id, p);
            view.next_person_id += 1;
        }
    }
}

// ---- Tests -----------------------------------------------------------------

const digest = @import("digest.zig");
const founding = @import("founding.zig");
const sites_mod = @import("sites.zig");
const contract_mod = @import("../domain/contract.zig");

/// The band of the fixture companies below: one whose line takes vehicles, so
/// vehicle substitution applies to them.
const test_band = "band_3";

fn testLineTarget() usize {
    return merc_band.lineTarget(merc_band.find(test_band).?);
}

/// The base of the fixture companies below, all of faction DC: the DC
/// capital.
const test_base = "luthien";

/// Make a market hull a DC-sold wholesale listing's hull: its one open
/// ownership interval names DC.
fn sellAsDcSurplusForTest(gs: *GameState, hull_id: types.HullInstanceId) !void {
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull_id, .acquisition_type = .initial, .prior_owner_key = "DC" });
}

/// Company `id`'s base HQ, whose board carries the fixtures' listings it
/// buys.
fn baseBoardForTest(gs: *GameState, id: types.MercCompanyId) !types.HqId {
    return rivals.mercCompanyBaseHq(gs, id) orelse error.TestUnexpectedResult;
}

/// A player field HQ on `world`, whose board stands there.
fn boardOnForTest(gs: *GameState, world: []const u8) !types.HqId {
    const id: types.HqId = @enumFromInt(gs.next_hq_id);
    gs.next_hq_id += 1;
    try gs.hqs.put(gs.allocator(), id, .{ .id = id, .name = "Board", .tier = .field, .planet_key = world });
    return id;
}

/// A market LCT-1V on `board`'s board at `price`, its listing on that world.
fn listMekOnBoardForTest(gs: *GameState, board: types.HqId, price: types.CBills) !types.HullInstanceId {
    const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .market });
    try sellAsDcSurplusForTest(gs, hull_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = price, .hq = board, .hull_instance_id = hull_id });
    gs.next_listing_id += 1;
    return hull_id;
}

/// A DC-sold world-less LCT-1V at `price`: wholesale from Luthien.
fn listDcSurplusMekForTest(gs: *GameState, price: types.CBills) !types.HullInstanceId {
    const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .market });
    try sellAsDcSurplusForTest(gs, hull_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = price, .hull_instance_id = hull_id });
    gs.next_listing_id += 1;
    return hull_id;
}

/// The first catalog world of `faction_key` (any faction when null) other
/// than `from` whose distance from it is within `min_ly`..`max_ly`,
/// inclusive.
fn worldAtForTest(faction_key: ?[]const u8, from: []const u8, min_ly: u32, max_ly: u32) !*const planet.Planet {
    const origin = planet.find(from).?;
    for (planet.catalog) |*p| {
        if (p == origin) continue;
        if (faction_key) |key| if (!std.mem.eql(u8, p.faction, key)) continue;
        const ly = planet.distanceLy(origin, p);
        if (ly >= min_ly and ly <= max_ly) return p;
    }
    return error.TestUnexpectedResult;
}

test "liquidateMercCompany sells every unit at its real condition into its base, passes each hull to the market in its faction's name, lists nothing, keeps its skeleton and sets dissolved_day" {
    // docs/p5d-conflict-world-design.md R10, R10-D1, R10-D2, R10-D4: the
    // design's evidence, "sale price equals `unitSaleValue`", for a unit
    // with real damage (armour below 100, a destroyed slot, a non-F
    // quality), with no listing, ledger row, player line or draw.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 1001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    for (0..30) |_| gs.clock.advance();
    const day = gs.clock.day_index;
    const alloc = gs.allocator();

    const mcid: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, mcid, merc_company_mod.MercCompany{
        .id = mcid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Doomed Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 0,
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, mcid, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &.{});

    const N: usize = 3;
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    for (0..N) |i| {
        const hid: types.HullInstanceId = @enumFromInt(1 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(alloc, hid, .{
            .id = hid,
            .base_key = "LCT-1V",
            .status = .active,
            .owner = .{ .merc_company = mcid },
        });
        gs.hull_ownership_history.append(alloc, .{
            .hull_instance_id = hid,
            .from_day = 0,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = "DC",
        }) catch @panic("OOM");
        try roster.append(alloc, hid);
    }
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, roster.items);
    gs.next_merc_company_id = 2;
    gs.next_hull_instance_id = @intCast(N + 1);
    // The first unit is worn: armour at 60%, a weapon destroyed, quality B.
    const worn = for (gs.units.values()) |*u| {
        if (u.hull_instance_id == roster.items[0]) break u;
    } else return error.TestUnexpectedResult;
    worn.armor_pct = 60;
    worn.quality = .b;
    for (worn.slots.items) |*s| if (s.class == .weapon) {
        s.condition = .destroyed;
        break;
    };
    // Each unit's value, quoted before the sale.
    var proceeds: types.CBills = 0;
    var worn_value: types.CBills = 0;
    var whole_value: types.CBills = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, mcid)) {
        const value = try market.unitSaleValue(a, u);
        proceeds += value;
        if (u == worn) worn_value = value else whole_value = value;
    };
    // Real condition: the worn unit fetches less than a whole one.
    try std.testing.expect(0 < worn_value and worn_value < whole_value);

    const base = rivals.mercCompanyBaseHq(&gs, mcid).?;
    const before_lid = gs.next_listing_id;
    const listings = gs.market_listings.items.len;
    const player_funds = gs.funds;
    const ledger = gs.ledger.transactions.items.len;
    const log = gs.event_log.items.len;
    const rng = gs.rng;
    try liquidateMercCompany(&gs, alloc, mcid);

    try std.testing.expectEqual(day, gs.merc_companies.getPtr(mcid).?.dissolved_day);
    // Every unit is struck off; the empty skeleton stays.
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), mcid)).len);
    try std.testing.expect(rivals.mercCompanyForce(&gs, mcid) != null);
    // The proceeds are its base's, quietly: no ledger row, no line but the
    // dissolution's, no draw.
    try std.testing.expectEqual(proceeds, try rivals.mercCompanyFunds(&gs, mcid));
    try std.testing.expectEqual(base, rivals.mercCompanyBaseHq(&gs, mcid).?);
    try std.testing.expectEqual(player_funds, gs.funds);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(log + 1, gs.event_log.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[log].text, "[merc] Doomed Co dissolved: liquidated"));
    try std.testing.expectEqual(rng, gs.rng);
    // Nothing is listed.
    try std.testing.expectEqual(before_lid, gs.next_listing_id);
    try std.testing.expectEqual(listings, gs.market_listings.items.len);
    // Every hull is the market's, its company's interval closed today and a
    // transfer opened naming the company's faction.
    for (roster.items) |hid| {
        try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
        try std.testing.expect(findListingByHull(gs.market_listings.items, hid) == null);
        var open: usize = 0;
        for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == hid) {
            if (h.isOpen()) {
                open += 1;
                try std.testing.expectEqual(hull_instance_mod.AcquisitionType.transfer, h.acquisition_type);
                try std.testing.expectEqualStrings("DC", h.prior_owner_key);
                try std.testing.expectEqual(day, h.from_day);
            } else try std.testing.expectEqual(@as(?u32, day), h.to_day);
        };
        try std.testing.expectEqual(@as(usize, 1), open);
    }
    try @import("battle.zig").expectMercUnitMirror(&gs);
}

test "liquidateMercCompany: OOM atomicity — stateHash unchanged on failure" {
    // Rules 11, 69: the liquidation runs against a campaign backup, so a
    // failure at any allocation, a sale already committed included,
    // restores the whole campaign.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 1002 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    for (0..30) |_| gs.clock.advance();
    const day = gs.clock.day_index;
    const alloc = gs.allocator();

    const mcid: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, mcid, merc_company_mod.MercCompany{
        .id = mcid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Doomed Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 0,
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, mcid, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &.{});
    const hid: types.HullInstanceId = @enumFromInt(1);
    try gs.hull_instances.put(alloc, hid, .{ .id = hid, .base_key = "LCT-1V", .owner = .{ .merc_company = mcid } });
    try gs.hull_ownership_history.append(alloc, .{
        .hull_instance_id = hid,
        .from_day = 0,
        .to_day = null,
        .acquisition_type = .initial,
        .prior_owner_key = "DC",
    });
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    try roster.append(alloc, hid);
    // A wreck the company kept from a field it held, sold after the intact
    // unit, so a failure in its sale comes after a committed one.
    const wreck_hid: types.HullInstanceId = @enumFromInt(2);
    try gs.hull_instances.put(alloc, wreck_hid, .{ .id = wreck_hid, .base_key = "LCT-1V", .owner = .{ .merc_company = mcid } });
    try gs.hull_ownership_history.append(alloc, .{ .hull_instance_id = wreck_hid, .acquisition_type = .initial, .prior_owner_key = "DC" });
    try roster.append(alloc, wreck_hid);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, roster.items);
    for (gs.units.values()) |*u| if (u.hull_instance_id == wreck_hid) u.markWreckedBy(.cored);
    gs.next_hull_instance_id = 3;
    var proceeds: types.CBills = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, mcid)) {
        proceeds += try market.unitSaleValue(a, u);
    };
    // On station on its own contract, which the liquidation breaches before
    // its sales (decision R12-D4).
    const cid = try npcContractForTest(&gs, mcid, .active);
    const clawback = contract_control.breachClawback(&gs, gs.contracts.getPtr(cid).?);
    try std.testing.expect(clawback > 0);

    const hash_before = digest.stateHash(&gs);
    const child = gs.arena.child_allocator;
    // The allocations of the backup alone, which come first.
    var counting = std.testing.FailingAllocator.init(a, .{});
    gs.arena.child_allocator = counting.allocator();
    var probe = try campaign_backup.take(&gs);
    campaign_backup.discard(&probe);
    gs.arena.child_allocator = child;
    try std.testing.expectEqual(hash_before, digest.stateHash(&gs));
    // Fail the backup's first allocation, then each later one in turn until
    // the liquidation succeeds. Every restored campaign is a fresh copy of
    // the same campaign, so each run allocates alike, and the last index
    // that fails is the run's last allocation: the dissolution's staging,
    // after every sale has committed.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        gs.arena.child_allocator = failing.allocator();
        if (liquidateMercCompany(&gs, alloc, mcid)) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // State must be unchanged.
            try std.testing.expectEqual(hash_before, digest.stateHash(&gs));
        }
    }
    gs.arena.child_allocator = child;
    try std.testing.expect(fail_index > counting.allocations + 1);
    try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    try std.testing.expectEqual(proceeds - clawback, try rivals.mercCompanyFunds(&gs, mcid));
    try std.testing.expectEqual(contract_mod.ContractStatus.breached, gs.contracts.get(cid).?.status);
    try std.testing.expect(gs.force(rivals.mercCompanyForce(&gs, mcid).?).?.return_eta_day != null);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
    try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, gs.hull_instances.get(wreck_hid).?.status);
    try std.testing.expectEqual(day, gs.merc_companies.get(mcid).?.dissolved_day);
    for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == wreck_hid) {
        try std.testing.expectEqual(@as(?u32, day), h.to_day);
    };
}

test "liquidating a company sells each wreck it kept at its strip value and finalizes its hull, its intact units sold beside it, every change dated by the campaign day" {
    // docs/p5d-conflict-world-design.md R10-D3: a kept wreck is sold like
    // any unit, at its strip value (`market.unitSaleValue`), and its hull
    // takes the disposition of the player's sold wreck; no wreck is listed
    // as whole (rule 1). Rules 1, 3, 55: the campaign day is the one date of
    // the liquidation, so the dissolution, each sold hull's closed and
    // opened intervals and the wreck's finalization all carry it.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 1003 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const alloc = gs.allocator();
    for (0..12) |_| gs.clock.advance();
    const day = gs.clock.day_index;
    try std.testing.expectEqual(@as(u32, 12), day);

    const mcid: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, mcid, .{ .id = mcid, .archetype_key = "enemy_raiders", .unit_name = "Doomed Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, mcid, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &.{});
    var hulls: [3]types.HullInstanceId = undefined;
    for (&hulls, 0..) |*hid, i| {
        hid.* = @enumFromInt(1 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(alloc, hid.*, .{ .id = hid.*, .base_key = "LCT-1V", .owner = .{ .merc_company = mcid } });
        try gs.hull_ownership_history.append(alloc, .{ .hull_instance_id = hid.*, .acquisition_type = .initial, .prior_owner_key = "DC" });
    }
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &hulls);
    gs.next_merc_company_id = 2;
    gs.next_hull_instance_id = 4;
    const wreck = hulls[1];
    var wreck_value: types.CBills = 0;
    var proceeds: types.CBills = 0;
    for (gs.units.values()) |*u| if (u.hull_instance_id == wreck) {
        u.markWreckedBy(.ammo);
        wreck_value = try market.stripValue(a, u);
        try std.testing.expectEqual(wreck_value, try market.unitSaleValue(a, u));
    };
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, mcid)) {
        proceeds += try market.unitSaleValue(a, u);
    };
    try std.testing.expect(wreck_value > 0);

    const before_lid = gs.next_listing_id;
    try liquidateMercCompany(&gs, alloc, mcid);

    try std.testing.expectEqual(day, gs.merc_companies.get(mcid).?.dissolved_day);
    // Every unit is struck off, the wreck's included, and each is paid for.
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), mcid)).len);
    for (gs.units.values()) |u| try std.testing.expect(u.hull_instance_id != wreck);
    try std.testing.expectEqual(proceeds, try rivals.mercCompanyFunds(&gs, mcid));
    // Nothing is listed; the whole hulls are the market's.
    try std.testing.expectEqual(before_lid, gs.next_listing_id);
    try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    for ([_]types.HullInstanceId{ hulls[0], hulls[2] }) |hid| {
        try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hid).?.owner);
        var open: usize = 0;
        for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == hid) {
            if (h.isOpen()) {
                open += 1;
                try std.testing.expectEqual(day, h.from_day);
            } else try std.testing.expectEqual(@as(?u32, day), h.to_day);
        };
        try std.testing.expectEqual(@as(usize, 1), open);
    }
    // The wreck's hull is permanently destroyed, owned by no one, its
    // ownership interval closed on the day and no transfer opened.
    const inst = gs.hull_instances.get(wreck).?;
    try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, inst.status);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.destroyed, inst.owner);
    var rows: usize = 0;
    for (gs.hull_ownership_history.items) |h| if (h.hull_instance_id == wreck) {
        rows += 1;
        try std.testing.expectEqual(@as(?u32, day), h.to_day);
    };
    try std.testing.expectEqual(@as(usize, 1), rows);
}

test "buyHullsForCompany: buys affordable+eligible hulls, spends cbills, asset-safe" {
    // Rule 67: buys only affordable+eligible hulls, spends cbills exactly,
    // leaves company under strength if market is thin, touches no player assets.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const alloc = gs.allocator();

    const mcid: types.MercCompanyId = @enumFromInt(1);
    const cbills_start: types.CBills = 10_000_000;
    try gs.merc_companies.put(alloc, mcid, merc_company_mod.MercCompany{
        .id = mcid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Buying Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 0,
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, mcid, test_base, cbills_start);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &.{});

    // Add 2 affordable regular listings (< cbills) and 1 unaffordable.
    const h1: types.HullInstanceId = @enumFromInt(1);
    const h2: types.HullInstanceId = @enumFromInt(2);
    const h3: types.HullInstanceId = @enumFromInt(3);
    try gs.hull_instances.put(alloc, h1, .{ .id = h1, .base_key = "LCT-1V", .owner = .market });
    try gs.hull_instances.put(alloc, h2, .{ .id = h2, .base_key = "LCT-1V", .owner = .market });
    try gs.hull_instances.put(alloc, h3, .{ .id = h3, .base_key = "JR7-D", .owner = .market });
    for ([_]types.HullInstanceId{ h1, h2, h3 }) |h| try sellAsDcSurplusForTest(&gs, h);
    const cheap_price: types.CBills = 500_000;
    const expensive_price: types.CBills = 50_000_000; // unaffordable
    try gs.market_listings.append(alloc, .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = cheap_price, .id = @enumFromInt(1), .hull_instance_id = h1, .black_market = false });
    try gs.market_listings.append(alloc, .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = cheap_price, .id = @enumFromInt(2), .hull_instance_id = h2, .black_market = false });
    try gs.market_listings.append(alloc, .{ .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = expensive_price, .id = @enumFromInt(3), .hull_instance_id = h3, .black_market = false });
    gs.next_listing_id = 4;

    const initial_funds = gs.funds;
    try buyHullsForCompany(&gs, mcid);

    // Bought the two affordable hulls; player funds unchanged.
    const mc = gs.merc_companies.getPtr(mcid).?;
    const hulls = try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), mcid);
    try std.testing.expectEqual(@as(usize, 2), hulls.len);
    for (hulls) |hull| try std.testing.expect(hull == h1 or hull == h2);
    try std.testing.expectEqual(cbills_start - 2 * cheap_price, try rivals.mercCompanyFunds(&gs, mc.id));
    try std.testing.expectEqual(initial_funds, gs.funds);
    // Company is still under its band's line target.
    try std.testing.expect(hulls.len < testLineTarget());
}

test "a merc company's hull buy: affordable mek beats affordable vehicle" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2026 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Procurement Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 10);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    const board = try baseBoardForTest(&gs, company_id);
    var roster = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    for (0..testLineTarget() - 1) |_| {
        const id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), id, .{ .id = id, .base_key = "LCT-1V", .owner = .{ .merc_company = company_id } });
        try roster.append(gs.allocator(), id);
    }
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, roster.items);
    try fundAboveFloorForTest(&gs, company_id, 10);
    const backed_mek: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), backed_mek, .{ .id = backed_mek, .base_key = "LCT-1V", .owner = .market });
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = backed_mek, .acquisition_type = .initial, .prior_owner_key = "DC" });
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(1), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hull_instance_id = backed_mek });
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(2), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = board });
    try buyHullsForCompany(&gs, company_id);
    const counts = rivals.mercCompanyHullCounts(&gs, company_id);
    try std.testing.expectEqual(@as(usize, testLineTarget()), counts.meks);
    try std.testing.expectEqual(@as(usize, 0), counts.vehicles);
    try std.testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try std.testing.expectEqualStrings("SCP-1N", gs.market_listings.items[0].item_key);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = company_id }, gs.hull_instances.get(backed_mek).?.owner);
    // The player's buy owner moves the instance on the campaign day with its
    // market transfer row.
    try std.testing.expectEqual(@as(?u32, gs.clock.day_index), gs.hull_ownership_history.items[0].to_day);
    try std.testing.expectEqual(hull_instance_mod.AcquisitionType.salvage, gs.hull_ownership_history.items[1].acquisition_type);
    try std.testing.expectEqualStrings("market", gs.hull_ownership_history.items[1].prior_owner_key);
}

test "a merc company's hull buy: a later mek remains eligible after vehicle substitution" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2027 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Substitution Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 10);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    const board = try baseBoardForTest(&gs, company_id);
    const mek: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    const later_mek: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), mek, .{ .id = mek, .base_key = "LCT-1V", .owner = .market });
    try gs.hull_instances.put(gs.allocator(), later_mek, .{ .id = later_mek, .base_key = "LCT-1V", .owner = .market });
    try sellAsDcSurplusForTest(&gs, mek);
    try sellAsDcSurplusForTest(&gs, later_mek);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(1), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 11, .hull_instance_id = mek });
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(2), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = board });
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(3), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hull_instance_id = later_mek, .available_after = 2 });
    // Ten C-bills above its floor: the first mek costs eleven.
    try fundAboveFloorForTest(&gs, company_id, 10);
    try buyHullsForCompany(&gs, company_id);
    try std.testing.expectEqual(@as(usize, 0), rivals.mercCompanyHullCounts(&gs, company_id).meks);
    try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, company_id).vehicles);
    try std.testing.expectEqual(@as(usize, 2), gs.market_listings.items.len);
    try std.testing.expectEqual(mek, gs.market_listings.items[0].hull_instance_id);

    gs.clock.day_index = 2;
    // The vehicle and its crew raised the floor; ten above it again.
    try fundAboveFloorForTest(&gs, company_id, 10);
    try buyHullsForCompany(&gs, company_id);
    try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, company_id).meks);
    try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, company_id).vehicles);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = company_id }, gs.hull_instances.get(later_mek).?.owner);
}

/// Set merc company `id`'s base HQ's funds `above` C-bills over its reserve
/// floor as it stands (`rivals.mercCompanyReserveFloor`).
fn fundAboveFloorForTest(gs: *GameState, id: types.MercCompanyId, above: types.CBills) !void {
    (try rivals.mercCompanyBase(gs, id)).funds = try rivals.mercCompanyReserveFloor(gs, id) + above;
}

/// A company of `band_key` holding `meks` LCT-1Vs and `fighters` TR-7s,
/// based at `test_base`, its board listing `offered` TR-7s at `fighter_price`.
fn seedEarnedAirFixture(gs: *GameState, band_key: []const u8, meks: usize, fighters: usize, offered: usize, fighter_price: types.CBills) !types.MercCompanyId {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Air Co", .faction_key = "DC", .band_key = band_key });
    _ = try rivals.giveMercCompanyBaseForTest(gs, company_id, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(gs, company_id, &.{});
    const board = try baseBoardForTest(gs, company_id);
    var roster = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    for (0..meks + fighters) |i| {
        const id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), id, .{ .id = id, .base_key = if (i < meks) "LCT-1V" else "TR-7", .owner = .{ .merc_company = company_id } });
        try roster.append(gs.allocator(), id);
    }
    try rivals.giveMercCompanyHullsForTest(gs, company_id, roster.items);
    for (0..offered) |_| {
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "TR-7", .rarity = .common, .price = fighter_price, .hq = board });
        gs.next_listing_id += 1;
    }
    return company_id;
}

test "earned air: a full line of a band with air buys fighters to its earned lances once its funds cover the price, its floor and the air margin, none a C-bill short" {
    // docs/p5d-conflict-world-design.md D26, R13-D5. band_4 earns one lance.
    const band = merc_band.find("band_4").?;
    const air_target = merc_band.airTarget(band);
    try std.testing.expectEqual(@as(usize, force.lance_size), air_target);
    const price: types.CBills = 1_000;
    // A C-bill short of price + floor + margin: nothing bought, nothing drawn.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20271 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, band.key, merc_band.lineTarget(band), 0, air_target + 1, price);
        try fundAboveFloorForTest(&gs, id, price + tuning.generation.npc_air_margin_cbills - 1);
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        try buyHullsForCompany(&gs, id);
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(rng_before, gs.rng);
    }
    // Rich enough for every listing: it stops at its earned lance, one
    // listing left on the board.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20271 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, band.key, merc_band.lineTarget(band), 0, air_target + 1, price);
        try fundAboveFloorForTest(&gs, id, 100 * (price + tuning.generation.npc_air_margin_cbills));
        try buyHullsForCompany(&gs, id);
        const counts = rivals.mercCompanyHullCounts(&gs, id);
        try std.testing.expectEqual(merc_band.lineTarget(band), counts.meks);
        try std.testing.expectEqual(air_target, counts.aerospace);
        try std.testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    }
    // Exactly at price + floor + margin: the one fighter it can pay for.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20271 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, band.key, merc_band.lineTarget(band), 0, 1, price);
        try fundAboveFloorForTest(&gs, id, price + tuning.generation.npc_air_margin_cbills);
        try buyHullsForCompany(&gs, id);
        try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, id).aerospace);
        try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    }
}

test "earned air: a band with no air buys no fighter at any funds and keeps the fighters it holds; a company below its line never falls through to one" {
    // docs/p5d-conflict-world-design.md D26, R13-D5: band_3 earns no air.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20273 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, "band_3", testLineTarget(), 2, 4, 1);
        try fundAboveFloorForTest(&gs, id, 1_000_000_000);
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        try buyHullsForCompany(&gs, id);
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(rng_before, gs.rng);
        // The two it holds stay: no rule sells a fighter a company can pay for.
        try std.testing.expectEqual(@as(usize, 2), rivals.mercCompanyHullCounts(&gs, id).aerospace);
    }
    // band_4 earns a lance, but fifteen meks are below its line and no mek
    // is listed: the pick does not fall through to the fighters.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20274 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, "band_4", testLineTarget() - 1, 0, 4, 1);
        try fundAboveFloorForTest(&gs, id, 1_000_000_000);
        const before = digest.stateHash(&gs);
        try buyHullsForCompany(&gs, id);
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(@as(usize, 0), rivals.mercCompanyHullCounts(&gs, id).aerospace);
    }
}

test "a merc company's hull buy keeps its funds at or above its reserve floor: a C-bill short of a listing it buys nothing and draws nothing, at exactly the price it buys" {
    // docs/p5d-conflict-world-design.md R13-D2. The floor is
    // `npc_reserve_months` of the company's monthly bill.
    const price: types.CBills = 500_000;
    for ([_]types.CBills{ price - 1, price }) |above| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20275 });
        defer gs.deinit();
        const id = try seedEarnedAirFixture(&gs, test_band, testLineTarget() - 1, 0, 0, 1);
        const listed = try listMekOnBoardForTest(&gs, try baseBoardForTest(&gs, id), price);
        const floor = try rivals.mercCompanyReserveFloor(&gs, id);
        try std.testing.expectEqual(@as(types.CBills, tuning.generation.npc_reserve_months) * try rivals.mercCompanyMonthlyBill(&gs, id), floor);
        try std.testing.expect(floor > 0);
        try fundAboveFloorForTest(&gs, id, above);
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        try buyHullsForCompany(&gs, id);
        if (above < price) {
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            try std.testing.expectEqual(rng_before, gs.rng);
        } else {
            try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = id }, gs.hull_instances.get(listed).?.owner);
            try std.testing.expectEqual(floor, try rivals.mercCompanyFunds(&gs, id));
        }
    }
}

/// A company of `band_key` one mek short of its line target, its funds a
/// million over its reserve floor, facing a market of one affordable minted
/// vehicle and no mek.
fn seedBandProcurementFixture(gs: *GameState, band_key: []const u8) !types.MercCompanyId {
    const meks = merc_band.lineTarget(merc_band.find(band_key).?) - 1;
    const company_id = try seedEarnedAirFixture(gs, band_key, meks, 0, 0, 1);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = try baseBoardForTest(gs, company_id) });
    gs.next_listing_id += 1;
    try fundAboveFloorForTest(gs, company_id, 1_000_000);
    return company_id;
}

/// Each new unit of `company_id` from `units_before` on is a pristine,
/// ready unit of its hull's chassis, crewed by a fit member of its own of
/// its role, standing in the force that lists it.
fn expectPristineCrewedForTest(gs: *GameState, company_id: types.MercCompanyId, units_before: usize) !void {
    for (gs.units.values()[units_before..]) |u| {
        try std.testing.expectEqual(types.Outfit{ .merc_company = company_id }, u.outfit);
        try std.testing.expectEqual(unit.UnitStatus.ready, u.status);
        try std.testing.expectEqual(gs.hull_instances.get(u.hull_instance_id).?.base_key, u.chassis_key);
        // The buyer hires and seats a fit crew for each new hull.
        const crew_member = gs.person(u.pilot).?;
        try std.testing.expectEqual(unit.crewRoleFor(u.kind), crew_member.role);
        try std.testing.expectEqual(types.Outfit{ .merc_company = company_id }, crew_member.outfit);
        try std.testing.expect(crew_member.isAvailable(gs.clock.day_index));
        try std.testing.expect(std.mem.indexOfScalar(types.UnitId, gs.force(u.force).?.units.items, u.id) != null);
    }
}

test "a lifecycle buy of listings with no condition makes each hull a pristine unit placed by the TO&E rule: a vehicle in the first free lance seat, a fighter in the company's pool" {
    // A band_3 company one mek short takes the vehicle into the fourth
    // lance's free seat.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20275 });
        defer gs.deinit();
        const company_id = try seedBandProcurementFixture(&gs, "band_3");
        const company = rivals.mercCompanyForce(&gs, company_id).?;
        const lances = gs.force(company).?.children.items;
        // Fifteen meks fill three lances and three seats of the fourth.
        try std.testing.expectEqual(@as(usize, 3), gs.force(lances[3]).?.units.items.len);
        const units_before = gs.units.count();
        try buyHullsForCompany(&gs, company_id);
        try std.testing.expectEqual(units_before + 1, gs.units.count());
        try expectPristineCrewedForTest(&gs, company_id, units_before);
        try std.testing.expectEqual(unit.UnitKind.vehicle, gs.units.values()[units_before].kind);
        try std.testing.expectEqual(lances[3], gs.units.values()[units_before].force);
        try std.testing.expectEqual(@as(usize, 4), gs.force(lances[3]).?.units.items.len);
    }
    // A band_4 company at its line earns a fighter, which joins its pool.
    {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 20276 });
        defer gs.deinit();
        const company_id = try seedEarnedAirFixture(&gs, "band_4", testLineTarget(), 0, 1, 1);
        try fundAboveFloorForTest(&gs, company_id, 1 + tuning.generation.npc_air_margin_cbills);
        const company = rivals.mercCompanyForce(&gs, company_id).?;
        const units_before = gs.units.count();
        try buyHullsForCompany(&gs, company_id);
        try std.testing.expectEqual(units_before + 1, gs.units.count());
        try expectPristineCrewedForTest(&gs, company_id, units_before);
        try std.testing.expectEqual(unit.UnitKind.aerospace, gs.units.values()[units_before].kind);
        try std.testing.expectEqual(company, gs.units.values()[units_before].force);
    }
}

test "a merc company's hull buy: a band that fills its line with meks only never buys a vehicle" {
    const a = std.testing.allocator;
    // band_4 under target: nothing to buy, no RNG draw.
    {
        var gs = GameState.init(a, .{ .seed = 2031 });
        defer gs.deinit();
        const company_id = try seedBandProcurementFixture(&gs, "band_4");
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        try buyHullsForCompany(&gs, company_id);
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(rng_before, gs.rng);
        try std.testing.expectEqual(@as(usize, 0), rivals.mercCompanyHullCounts(&gs, company_id).vehicles);
    }
    // band_3 in the same market: it buys the vehicle.
    {
        var gs = GameState.init(a, .{ .seed = 2031 });
        defer gs.deinit();
        const company_id = try seedBandProcurementFixture(&gs, "band_3");
        try buyHullsForCompany(&gs, company_id);
        try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, company_id).vehicles);
        try std.testing.expectEqual(@as(usize, 0), gs.market_listings.items.len);
    }
}

test "a merc company's hull buy: a full vehicle line does not block a later mek" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 20272 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Ground Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 100);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    const board = try baseBoardForTest(&gs, company_id);
    var roster = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    for (0..testLineTarget()) |i| {
        const id: types.HullInstanceId = @enumFromInt(1 + @as(u32, @intCast(i)));
        try gs.hull_instances.put(gs.allocator(), id, .{ .id = id, .base_key = "SCP-1N", .owner = .{ .merc_company = company_id } });
        try roster.append(gs.allocator(), id);
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(1 + @as(u32, @intCast(i))), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = board });
    }
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, roster.items);
    gs.next_hull_instance_id = @intCast(testLineTarget() + 1);
    const later_mek: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), later_mek, .{ .id = later_mek, .base_key = "LCT-1V", .owner = .market });
    try sellAsDcSurplusForTest(&gs, later_mek);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(testLineTarget() + 1), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hull_instance_id = later_mek });
    try fundAboveFloorForTest(&gs, company_id, 100);

    try buyHullsForCompany(&gs, company_id);

    const counts = rivals.mercCompanyHullCounts(&gs, company_id);
    try std.testing.expectEqual(@as(usize, 1), counts.meks);
    try std.testing.expectEqual(@as(usize, testLineTarget()), counts.vehicles);
    try std.testing.expectEqual(@as(usize, 0), counts.aerospace);
    try std.testing.expectEqual(@as(usize, testLineTarget()), gs.market_listings.items.len);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = company_id }, gs.hull_instances.get(later_mek).?.owner);
}

test "a merc company's hull buy: an own-lot vehicle is minted as the player's buy mints it, owned by the company" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2028 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Mint Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 10);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    const minted_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(1), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = try baseBoardForTest(&gs, company_id) });
    try fundAboveFloorForTest(&gs, company_id, 10);
    try buyHullsForCompany(&gs, company_id);
    const hull = gs.hull_instances.get(minted_id).?;
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = company_id }, hull.owner);
    // The player's buy owner mints it from the bought unit's slots, with its
    // purchase row.
    const bought = for (gs.units.values()) |u| {
        if (u.hull_instance_id == minted_id) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(bought.slots.items.len, hull.loadout.items.len);
    for (bought.slots.items, hull.loadout.items) |slot, design| try std.testing.expectEqualStrings(slot.part_key, design.part_key);
    try std.testing.expectEqual(hull_instance_mod.AcquisitionType.purchase, gs.hull_ownership_history.items[0].acquisition_type);
    try std.testing.expectEqualStrings("unknown", gs.hull_ownership_history.items[0].prior_owner_key);
}

test "buyHullsForCompany: saturated minted hull ID refuses without mutation or RNG draw" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2030 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{
        .id = company_id,
        .archetype_key = "enemy_raiders",
        .unit_name = "Saturated Co",
        .faction_key = "DC",
        .band_key = test_band,
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 10);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    try gs.market_listings.append(gs.allocator(), .{
        .id = @enumFromInt(1),
        .kind = .unit,
        .item_key = "SCP-1N",
        .rarity = .common,
        .price = 1,
        .hq = try baseBoardForTest(&gs, company_id),
    });
    gs.next_hull_instance_id = std.math.maxInt(u32);
    try fundAboveFloorForTest(&gs, company_id, 10);

    const state_before = digest.stateHash(&gs);
    const id_before = gs.next_hull_instance_id;
    const rng_before = gs.rng;
    try std.testing.expectError(error.HullInstanceIdExhausted, buyHullsForCompany(&gs, company_id));
    try std.testing.expectEqual(state_before, digest.stateHash(&gs));
    try std.testing.expectEqual(id_before, gs.next_hull_instance_id);
    try std.testing.expectEqual(rng_before, gs.rng);
}

test "a merc company's hull buy: future listing admits no candidate, mutation, or RNG draw" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2029 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Waiting Co", .faction_key = "DC", .band_key = test_band });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 10);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(1), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .available_after = 2, .hq = try baseBoardForTest(&gs, company_id) });
    const before = digest.stateHash(&gs);
    const rng_before = gs.rng;
    try buyHullsForCompany(&gs, company_id);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(rng_before, gs.rng);
}

test "buyHullsForCompany: every allocation failure leaves the campaign unchanged" {
    // Rule 69: the buy and its crew pass run against a campaign backup, so a
    // failure at any allocation restores the whole campaign.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2002 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const alloc = gs.allocator();

    const mcid: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, mcid, merc_company_mod.MercCompany{
        .id = mcid,
        .archetype_key = "enemy_raiders",
        .unit_name = "Buying Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 0,
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, mcid, test_base, 10_000_000);
    try rivals.giveMercCompanyHullsForTest(&gs, mcid, &.{});
    const h1: types.HullInstanceId = @enumFromInt(1);
    try gs.hull_instances.put(alloc, h1, .{ .id = h1, .base_key = "LCT-1V", .owner = .market });
    try sellAsDcSurplusForTest(&gs, h1);
    try gs.market_listings.append(alloc, .{ .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 500_000, .id = @enumFromInt(1), .hull_instance_id = h1, .black_market = false });

    const hash_before = digest.stateHash(&gs);
    // Fail each allocation in turn, the backup's first, until the buy lands.
    const child = gs.arena.child_allocator;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        gs.arena.child_allocator = failing.allocator();
        if (buyHullsForCompany(&gs, mcid)) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(hash_before, digest.stateHash(&gs));
        }
    }
    gs.arena.child_allocator = child;
    try std.testing.expect(fail_index > 0);
    try std.testing.expectEqual(@as(usize, 1), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), mcid)).len);
}

test "spawnReplacementCompany: unique id, founded_day, dissolved_day==0, lowest band and its capital, logo distinct from active" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const alloc = gs.allocator();
    // An empty market: the replacement buys nothing, so it keeps its founding capital.
    gs.market_listings.clearRetainingCapacity();

    // Seed one active company with the first logo key to verify the spawn picks a different one.
    const existing_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(alloc, existing_id, merc_company_mod.MercCompany{
        .id = existing_id,
        .archetype_key = "enemy_raiders",
        .unit_name = "Existing Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 0,
        .logo_key = logo.all_keys[0],
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, existing_id, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, existing_id, &.{});
    gs.next_merc_company_id = 2;

    const log_before = gs.event_log.items.len;
    gs.clock.day_index = 60;
    const new_id = try spawnReplacementCompany(&gs);

    // Exactly one founding line, naming the new company.
    try std.testing.expectEqual(log_before + 1, gs.event_log.items.len);
    const expected_line = try foundingLine(a, gs.merc_companies.get(new_id).?);
    defer a.free(expected_line);
    try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[log_before].text, expected_line));
    // Its skeleton exists from spawn: a company force named for it with the
    // replacement band's line lances, the last the Recon Lance, and no unit.
    const company = gs.force(rivals.mercCompanyForce(&gs, new_id).?).?;
    try std.testing.expectEqualStrings(gs.merc_companies.get(new_id).?.unit_name, company.name);
    try std.testing.expectEqual(@as(usize, merc_band.replacementBand().line_lances), company.children.items.len);
    try std.testing.expectEqualStrings("Recon Lance", gs.force(company.children.items[company.children.items.len - 1]).?.name);
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), new_id)).len);

    // A new company was added.
    try std.testing.expectEqual(@as(usize, 2), gs.merc_companies.count());
    try std.testing.expectEqual(@as(types.MercCompanyId, @enumFromInt(2)), new_id);
    const spawned = gs.merc_companies.getPtr(new_id) orelse return error.TestFailed;
    try std.testing.expectEqual(@as(u32, 60), spawned.founded_day);
    try std.testing.expectEqual(@as(u32, 0), spawned.dissolved_day);
    const band = merc_band.replacementBand();
    try std.testing.expectEqual(&merc_band.table.bands[0], band);
    try std.testing.expectEqualStrings(band.key, spawned.band_key);
    try std.testing.expectEqual(band.capital_cbills, try rivals.mercCompanyFunds(&gs, new_id));
    // Logo is not the one held by the existing active company.
    try std.testing.expect(!std.mem.eql(u8, spawned.logo_key, logo.all_keys[0]));
    // next_merc_company_id advanced.
    try std.testing.expectEqual(@as(u32, 3), gs.next_merc_company_id);
}

test "spawnReplacementCompany: never picks the player's reserved logo_key" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3002 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);

    // Reserve the first catalog key for the player (not held by any active company).
    gs.player_logo_key = logo.all_keys[0];
    gs.next_merc_company_id = 1;

    gs.clock.day_index = 10;
    const new_id = try spawnReplacementCompany(&gs);

    try std.testing.expectEqual(@as(types.MercCompanyId, @enumFromInt(1)), new_id);
    const spawned = gs.merc_companies.getPtr(new_id) orelse return error.TestFailed;
    // Spawned company must not use the player's reserved logo.
    try std.testing.expect(!std.mem.eql(u8, spawned.logo_key, logo.all_keys[0]));
}

test "spawnReplacementCompany never reuses a logo a dissolved company held" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3004 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    const dissolved: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), dissolved, .{
        .id = dissolved,
        .archetype_key = "enemy_raiders",
        .unit_name = "Dissolved Co",
        .faction_key = "DC",
        .band_key = test_band,
        .dissolved_day = 5,
        .logo_key = logo.all_keys[0],
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, dissolved, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, dissolved, &.{});
    gs.next_merc_company_id = 2;

    gs.clock.day_index = 10;
    const new_id = try spawnReplacementCompany(&gs);
    try std.testing.expectEqualStrings(logo.all_keys[1], gs.merc_companies.get(new_id).?.logo_key);
}

test "spawnReplacementCompany founds logo-less companies under distinct names once the catalog is used up" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3005 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    // The player reserves the first key; active and dissolved companies hold the rest.
    gs.player_logo_key = logo.all_keys[0];
    for (logo.all_keys[1..], 1..) |key, i| {
        const id: types.MercCompanyId = @enumFromInt(@as(u32, @intCast(i)));
        try gs.merc_companies.put(gs.allocator(), id, .{
            .id = id,
            .archetype_key = "enemy_raiders",
            .unit_name = try std.fmt.allocPrint(gs.allocator(), "Holder {d}", .{i}),
            .faction_key = "DC",
            .band_key = test_band,
            .dissolved_day = if (i % 2 == 0) 5 else 0,
            .logo_key = key,
        });
        _ = try rivals.giveMercCompanyBaseForTest(&gs, id, test_base, 0);
        try rivals.giveMercCompanyHullsForTest(&gs, id, &.{});
    }
    gs.next_merc_company_id = @intCast(logo.all_keys.len);

    var spawned: [2]types.MercCompanyId = undefined;
    for (&spawned) |*id| {
        const log_before = gs.event_log.items.len;
        gs.clock.day_index = 10;
        id.* = try spawnReplacementCompany(&gs);
        const company = gs.merc_companies.get(id.*).?;
        try std.testing.expectEqualStrings("", company.logo_key);
        try std.testing.expect(rivals.mercCompanyForce(&gs, id.*) != null);
        try std.testing.expectEqual(log_before + 1, gs.event_log.items.len);
        const line = try foundingLine(a, company);
        defer a.free(line);
        try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[log_before].text, line));
        for (gs.merc_companies.values()) |other| {
            if (other.id != id.*) try std.testing.expect(!std.ascii.eqlIgnoreCase(other.unit_name, company.unit_name));
        }
    }
    try std.testing.expect(spawned[0] != spawned[1]);
}

test "replacements named in one pass from the same parts take the base name, then II" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3006 });
    defer gs.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const parts: @FieldType(ReplacementPlan, "unit_name_parts") = .{ .last = "Baxter", .noun = "Guard" };
    var actions = [_]LifecycleAction{
        .{ .spawn = .{ .company = .{}, .unit_name_parts = parts, .base = planet.find(test_base).?, .hq = .none } },
        .{ .spawn = .{ .company = .{}, .unit_name_parts = parts, .base = planet.find(test_base).?, .hq = .none } },
    };
    try allocateReplacementNames(arena.allocator(), a, &gs, &actions);
    try std.testing.expectEqualStrings("Baxter Guard", actions[0].spawn.company.unit_name);
    try std.testing.expectEqualStrings("Baxter Guard II", actions[1].spawn.company.unit_name);

    // A dissolved company still holds its name.
    const dissolved: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), dissolved, .{ .id = dissolved, .unit_name = "Baxter Guard", .dissolved_day = 5 });
    try rivals.giveMercCompanyHullsForTest(&gs, dissolved, &.{});
    try allocateReplacementNames(arena.allocator(), a, &gs, &actions);
    try std.testing.expectEqualStrings("Baxter Guard II", actions[0].spawn.company.unit_name);
    try std.testing.expectEqualStrings("Baxter Guard III", actions[1].spawn.company.unit_name);
}

test "allocateReplacementNames: the taken list is scratch, released on every exit" {
    // Rule 78: the leak-checking testing allocator backs scratch, so a taken
    // list that outlived the call, on success or on failure, fails the test.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3006 });
    defer gs.deinit();
    const parts: @FieldType(ReplacementPlan, "unit_name_parts") = .{ .last = "Baxter", .noun = "Guard" };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var names = std.heap.ArenaAllocator.init(a);
        defer names.deinit();
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var actions = [_]LifecycleAction{
            .{ .spawn = .{ .company = .{}, .unit_name_parts = parts, .base = planet.find(test_base).?, .hq = .none } },
            .{ .spawn = .{ .company = .{}, .unit_name_parts = parts, .base = planet.find(test_base).?, .hq = .none } },
        };
        if (allocateReplacementNames(names.allocator(), failing.allocator(), &gs, &actions)) |_| {
            try std.testing.expectEqualStrings("Baxter Guard II", actions[1].spawn.company.unit_name);
            try std.testing.expect(failing.allocations > 0);
            try std.testing.expectEqual(failing.allocations, failing.deallocations);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocations, failing.deallocations);
        }
    }
}

test "runMercLifecycle gives each replacement in a pass its own never-held logo" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4010 });
    defer gs.deinit();
    try seedLifecycleAtomicityFixture(&gs);
    // Companies 1 (all_keys[0]) and 3 (all_keys[2]) dissolve; 2 keeps all_keys[1].
    try runMercLifecycle(&gs);
    try std.testing.expectEqualStrings(logo.all_keys[3], gs.merc_companies.get(@enumFromInt(4)).?.logo_key);
    try std.testing.expectEqualStrings(logo.all_keys[4], gs.merc_companies.get(@enumFromInt(5)).?.logo_key);
}

test "spawnReplacementCompany: every allocation failure leaves no company, HQ, id advance or draw" {
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var gs = GameState.init(outer.allocator(), .{ .seed = 3003 });
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index });
        gs.arena.child_allocator = failing.allocator();
        if (spawnReplacementCompany(&gs)) |new_id| {
            try std.testing.expectEqual(@as(types.MercCompanyId, @enumFromInt(1)), new_id);
            try std.testing.expectEqual(@as(usize, 1), gs.merc_companies.count());
            try std.testing.expectEqual(@as(u32, 2), gs.next_merc_company_id);
            gs.deinit();
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            try std.testing.expectEqual(rng_before, gs.rng);
            gs.deinit();
        }
    }
}

test "a replacement founds its base HQ under the next HQ id with its capital and staffed desks, and an HQ counter that cannot found one refuses the founding unchanged" {
    // docs/p5d-conflict-world-design.md R6b-D1, D2, D4; rules 11, 13.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3008 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    // An exhausted HQ counter, and one an HQ already holds.
    for ([_]struct { counter: u32, err: anyerror }{
        .{ .counter = std.math.maxInt(u32), .err = error.HqIdExhausted },
        .{ .counter = 1, .err = error.CorruptSave },
    }) |case| {
        const kept = gs.next_hq_id;
        gs.next_hq_id = case.counter;
        const before = digest.stateHash(&gs);
        const rng_before = gs.rng;
        try std.testing.expectError(case.err, spawnReplacementCompany(&gs));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(rng_before, gs.rng);
        gs.next_hq_id = kept;
    }
    const hq_id: types.HqId = @enumFromInt(gs.next_hq_id);
    const id = try spawnReplacementCompany(&gs);
    try std.testing.expectEqual(hq_id, rivals.mercCompanyBaseHq(&gs, id).?);
    try std.testing.expectEqual(@intFromEnum(hq_id) + 1, gs.next_hq_id);
    const base = gs.hqs.getPtr(hq_id).?;
    const band = merc_band.replacementBand();
    try std.testing.expectEqual(band.capital_cbills, base.funds);
    try std.testing.expectEqual(band.base_tier, base.tier);
    try std.testing.expect(base.staff_assigned > 0);
    try std.testing.expectEqual(base.staffRequired().total(), base.staff_assigned);
    try std.testing.expectEqualStrings(gs.merc_companies.get(id).?.faction_key, planet.find(base.planet_key).?.faction);
    try std.testing.expect(gs.seat() != hq_id);
}

test "spawnReplacementCompany: planning scratch comes from gs.scratch() and is released" {
    // Rule 78: a scratch arena over the campaign arena carves its chunks from
    // campaign storage and frees nothing through gs.scratch(). With no prior
    // lifecycle arena to release, every byte freed there is operation scratch.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 3007 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    for (1..17) |i| {
        const id: types.MercCompanyId = @enumFromInt(@as(u32, @intCast(i)));
        try gs.merc_companies.put(gs.allocator(), id, .{
            .id = id,
            .archetype_key = "enemy_raiders",
            .unit_name = try std.fmt.allocPrint(gs.allocator(), "Holder {d}", .{i}),
            .faction_key = "DC",
            .band_key = test_band,
            .logo_key = logo.all_keys[i],
        });
        _ = try rivals.giveMercCompanyBaseForTest(&gs, id, test_base, 0);
        try rivals.giveMercCompanyHullsForTest(&gs, id, &.{});
    }
    gs.next_merc_company_id = 17;
    try std.testing.expect(gs.lifecycle_arena == null);
    const planned_bytes = (gs.merc_companies.count() + 1) * @sizeOf([]const u8);
    var counting = std.testing.FailingAllocator.init(a, .{});
    gs.arena.child_allocator = counting.allocator();
    gs.clock.day_index = 10;
    _ = try spawnReplacementCompany(&gs);
    try std.testing.expect(counting.freed_bytes >= planned_bytes);
}

/// Advance `gs` day by day through `months` paydays, so the clock stands on
/// the 1st of a month as the monthly pass does.
fn advancePaydays(gs: *GameState, months: u32) void {
    var seen: u32 = 0;
    while (seen < months) {
        gs.clock.advance();
        if (gs.clock.date.isPayday()) seen += 1;
    }
}

/// Put a `test_band` company with `meks` crewed LCT-1V hulls (BV 432 each)
/// and `cbills` into `gs` under `id`, with a roster entry.
fn putLifecycleCompany(gs: *GameState, id: u32, name: []const u8, meks: usize, cbills: types.CBills) !types.MercCompanyId {
    const alloc = gs.allocator();
    const company_id: types.MercCompanyId = @enumFromInt(id);
    try gs.merc_companies.put(alloc, company_id, .{
        .id = company_id,
        .archetype_key = "enemy_raiders",
        .unit_name = name,
        .faction_key = "DC",
        .band_key = test_band,
        .logo_key = logo.all_keys[id - 1],
    });
    _ = try rivals.giveMercCompanyBaseForTest(gs, company_id, test_base, cbills);
    try rivals.giveMercCompanyHullsForTest(gs, company_id, &.{});
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    for (0..meks) |_| {
        const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(alloc, hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .{ .merc_company = company_id } });
        try gs.hull_ownership_history.append(alloc, .{ .hull_instance_id = hull_id, .acquisition_type = .initial, .prior_owner_key = "DC" });
        try roster.append(alloc, hull_id);
    }
    try rivals.giveMercCompanyHullsForTest(gs, company_id, roster.items);
    gs.next_merc_company_id = @max(gs.next_merc_company_id, id + 1);
    return company_id;
}

/// The cash a company's base must hold before a payday pass for its outfit
/// to stand, after that day's bill, exactly `margin` C-bills from the
/// player's solvency line: its bill (`rivals.mercCompanyMonthlyBill`) less
/// its liquidation value and credit line (`treasury.isInsolvent`'s terms).
/// A negative `margin` is past the line.
fn fundsAtSolvencyLineForTest(gs: *GameState, id: types.MercCompanyId, margin: types.CBills) !types.CBills {
    const outfit: types.Outfit = .{ .merc_company = id };
    const cover = try treasury.liquidationValue(std.testing.allocator, gs, outfit) + try treasury.creditRemaining(std.testing.allocator, gs, outfit);
    return try rivals.mercCompanyMonthlyBill(gs, id) - cover + margin;
}

/// A rival on a running player contract naming `company_id`: the rival
/// overlay's link, which commits no company (`rivals.mercCompanyOnContract`
/// stays false).
fn commitLifecycleCompany(gs: *GameState, company_id: types.MercCompanyId) !void {
    const alloc = gs.allocator();
    const contract_id: types.ContractId = @enumFromInt(1);
    try gs.contracts.put(alloc, contract_id, .{
        .id = contract_id,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "DC",
        .planet_key = "galatea",
        .terms = .{ .length_months = 3, .base_pay_month = 100_000 },
        .status = .active,
    });
    try gs.rivals.put(alloc, @enumFromInt(1), .{ .id = @enumFromInt(1), .contract = contract_id, .merc_company_id = company_id });
}

fn findListingByHull(listings: []const market.Listing, hull_id: types.HullInstanceId) ?market.Listing {
    for (listings) |listing| if (listing.hull_instance_id == hull_id) return listing;
    return null;
}

fn activeMercCompanies(gs: *const GameState) usize {
    var active: usize = 0;
    for (gs.merc_companies.values()) |company| {
        if (company.dissolved_day == 0) active += 1;
    }
    return active;
}

test "runMercLifecycle: a company under strength with cash survives and still buys with what its bill leaves above its reserve floor" {
    // §L7, decisions P6, R13-D2: being under strength never dissolves a
    // company that can pay, and it buys down to its floor.
    const a = std.testing.allocator;
    for ([_]usize{ 0, 1 }, 0..) |meks, case| {
        var gs = GameState.init(a, .{ .seed = 4001 + @as(u64, @intCast(case)) });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        gs.market_listings.clearRetainingCapacity();
        advancePaydays(&gs, 13);
        const id = try putLifecycleCompany(&gs, 1, "Thin Co", meks, 0);
        // One C-bill above its floor after the payday's bill.
        const floor = try rivals.mercCompanyReserveFloor(&gs, id);
        (try rivals.mercCompanyBase(&gs, id)).funds = try rivals.mercCompanyMonthlyBill(&gs, id) + floor + 1;
        try std.testing.expect(rivals.mercCompanyBelowLine(&gs, id));
        // One affordable mek on the board: the company still tries its buy.
        const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(gs.allocator(), hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .market });
        try sellAsDcSurplusForTest(&gs, hull_id);
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = 1, .hull_instance_id = hull_id });
        gs.next_listing_id += 1;
        const log_before = gs.event_log.items.len;

        try runMercLifecycle(&gs);

        const company = gs.merc_companies.get(id).?;
        try std.testing.expectEqual(@as(u32, 0), company.dissolved_day);
        try std.testing.expectEqual(meks + 1, rivals.mercCompanyHullCounts(&gs, id).meks);
        try std.testing.expectEqual(floor, try rivals.mercCompanyFunds(&gs, id));
        try std.testing.expectEqual(@as(usize, 1), gs.merc_companies.count());
        try std.testing.expectEqual(log_before, gs.event_log.items.len);
    }
}

test "runMercLifecycle folds a company exactly when, after its bill, the player's solvency rule finds it bankrupt, whatever its strength or commitments" {
    // Decisions P6, R12-D3, R12-D5: cash, liquidation value and credit line
    // together at exactly zero keep a company; one C-bill lower folds it at
    // that pass. Under strength, at full strength, and named by an overlay
    // rival on a running player contract alike.
    const a = std.testing.allocator;
    const Case = struct { name: []const u8, meks: usize, margin: types.CBills, overlay: bool, dissolves: bool };
    const target = testLineTarget();
    for ([_]Case{
        .{ .name = "at the line", .meks = 1, .margin = 0, .overlay = false, .dissolves = false },
        .{ .name = "one C-bill past", .meks = 1, .margin = -1, .overlay = false, .dissolves = true },
        .{ .name = "full strength past", .meks = target, .margin = -1, .overlay = false, .dissolves = true },
        .{ .name = "overlay rival past", .meks = 1, .margin = -1, .overlay = true, .dissolves = true },
        .{ .name = "under strength with cash", .meks = 0, .margin = 1_000_000, .overlay = false, .dissolves = false },
    }, 0..) |case, i| {
        errdefer std.debug.print("fold case: {s}\n", .{case.name});
        var gs = GameState.init(a, .{ .seed = 4100 + @as(u64, @intCast(i)) });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        gs.market_listings.clearRetainingCapacity();
        advancePaydays(&gs, 14);
        const id = try putLifecycleCompany(&gs, 1, "Edge Co", case.meks, 0);
        if (case.overlay) {
            try commitLifecycleCompany(&gs, id);
            try std.testing.expect(!rivals.mercCompanyOnContract(&gs, id));
        }
        (try rivals.mercCompanyBase(&gs, id)).funds = try fundsAtSolvencyLineForTest(&gs, id, case.margin);
        const log_before = gs.event_log.items.len;

        try runMercLifecycle(&gs);

        const company = gs.merc_companies.get(id).?;
        if (case.dissolves) {
            try std.testing.expectEqual(gs.clock.day_index, company.dissolved_day);
            try std.testing.expectEqual(@as(usize, 2), gs.merc_companies.count());
            try std.testing.expectEqual(@as(usize, 1), activeMercCompanies(&gs));
            const lines = gs.event_log.items[log_before..];
            try std.testing.expectEqual(@as(usize, 2), lines.len);
            try std.testing.expect(std.mem.endsWith(u8, lines[0].text, "[merc] Edge Co dissolved: bankrupt"));
        } else {
            try std.testing.expectEqual(@as(u32, 0), company.dissolved_day);
            try std.testing.expectEqual(@as(usize, 1), gs.merc_companies.count());
            try std.testing.expectEqual(log_before, gs.event_log.items.len);
        }
    }
}

test "a company whose cash is below zero but covered keeps operating and buys nothing its funds cannot pay for" {
    // Decision R12-D3: the player's insolvent middle state has no NPC
    // effect; a discretionary buy still refuses what the funds cannot cover.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4120 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const id = try putLifecycleCompany(&gs, 1, "Stretched Co", 3, 0);
    (try rivals.mercCompanyBase(&gs, id)).funds = try rivals.mercCompanyMonthlyBill(&gs, id) - 10_000;
    const hull = try listDcSurplusMekForTest(&gs, 1);
    const market_before = gs.rng.encode(.market);

    try runMercLifecycle(&gs);

    try std.testing.expectEqual(@as(u32, 0), gs.merc_companies.get(id).?.dissolved_day);
    try std.testing.expectEqual(treasury.Solvency.insolvent, try treasury.solvency(a, &gs, .{ .merc_company = id }));
    try std.testing.expectEqual(@as(types.CBills, -10_000), try rivals.mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hull).?.owner);
    try std.testing.expectEqual(market_before, gs.rng.encode(.market));
}

test "runMercLifecycle: a bankrupt company dissolves, sells its units into its base and is replaced, with or without a roster" {
    // docs/p5d-conflict-world-design.md §L7, P6, R10, R10-D1: the cause is
    // judged after the bill and before the sales, so proceeds never undo the
    // dissolution.
    const a = std.testing.allocator;
    for ([_]usize{ 5, 0 }, 0..) |meks, case| {
        var gs = GameState.init(a, .{ .seed = 4002 + @as(u64, @intCast(case)) });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        gs.market_listings.clearRetainingCapacity();
        advancePaydays(&gs, 13);
        const id = try putLifecycleCompany(&gs, 1, "Spent Co", meks, 0);
        const funds = try fundsAtSolvencyLineForTest(&gs, id, -1);
        (try rivals.mercCompanyBase(&gs, id)).funds = funds;
        const bill = try rivals.mercCompanyMonthlyBill(&gs, id);
        const hulls = try a.dupe(types.HullInstanceId, (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), id)));
        defer a.free(hulls);
        var proceeds: types.CBills = 0;
        for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, id)) {
            proceeds += try market.unitSaleValue(a, u);
        };
        const log_before = gs.event_log.items.len;
        const next_listing = gs.next_listing_id;

        try runMercLifecycle(&gs);

        const company = gs.merc_companies.get(id).?;
        try std.testing.expectEqual(gs.clock.day_index, company.dissolved_day);
        try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), id)).len);
        // Its base paid its bill, then kept the proceeds.
        try std.testing.expectEqual(funds - bill + proceeds, try rivals.mercCompanyFunds(&gs, id));
        // One replacement is founded and the active count is held.
        try std.testing.expectEqual(@as(usize, 2), gs.merc_companies.count());
        try std.testing.expectEqual(@as(usize, 1), activeMercCompanies(&gs));
        const replacement_id: types.MercCompanyId = @enumFromInt(2);
        const replacement = gs.merc_companies.get(replacement_id).?;
        // Every hull it held went to the market in its faction's name and to
        // no board, so the replacement's founding buy never takes it.
        try std.testing.expectEqual(next_listing, gs.next_listing_id);
        for (hulls) |hull_id| {
            try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hull_id).?.owner);
            try std.testing.expect(findListingByHull(gs.market_listings.items, hull_id) == null);
            var sold_by_company = false;
            for (gs.hull_ownership_history.items) |entry| {
                if (entry.hull_instance_id == hull_id and entry.isOpen() and entry.from_day == gs.clock.day_index and std.mem.eql(u8, entry.prior_owner_key, "DC")) sold_by_company = true;
            }
            try std.testing.expect(sold_by_company);
        }
        try std.testing.expectEqual(@as(u32, 0), replacement.dissolved_day);
        // The dissolution line, naming its cause, precedes the founding line.
        const lines = gs.event_log.items[log_before..];
        try std.testing.expectEqual(@as(usize, 2), lines.len);
        try std.testing.expect(std.mem.endsWith(u8, lines[0].text, "[merc] Spent Co dissolved: bankrupt"));
        const founded = try foundingLine(a, replacement);
        defer a.free(founded);
        try std.testing.expect(std.mem.endsWith(u8, lines[1].text, founded));
    }
}

test "an idle merc company's payday bill equals what the player's payday posts for the same assets" {
    // docs/p5d-conflict-world-design.md R12 (its evidence: "an idle
    // company's burn equals the player owners' for the same assets"),
    // R12-D1: the same chassis in the same condition (a wreck and a hull
    // on the bench among them), people of the same roles and salaries, an
    // HQ of the same tier, and no commander (so no payroll discount),
    // artillery, loan or link. The day after Jan 31 is a payday.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4011 });
    defer gs.deinit();
    for (0..30) |_| gs.clock.advance();
    const player_hq: types.HqId = @enumFromInt(gs.next_hq_id);
    gs.next_hq_id += 1;
    try gs.hqs.put(gs.allocator(), player_hq, .{ .id = player_hq, .name = "Home", .tier = .regional, .planet_key = "galatea", .monthly_upkeep = hq_mod.HqTier.regional.monthlyUpkeep() });
    const id = try putLifecycleCompany(&gs, 1, "Idle Co", 3, 0);
    try std.testing.expectEqual(gs.hqs.get(player_hq).?.tier, (try rivals.mercCompanyBase(&gs, id)).tier);
    // The player's twin of each hull and its crew.
    var npc_units: [3]types.UnitId = undefined;
    var n: usize = 0;
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id)) {
        npc_units[n] = u.id;
        n += 1;
    };
    try std.testing.expectEqual(npc_units.len, n);
    var player_units: [3]types.UnitId = undefined;
    for (npc_units, &player_units) |npc, *player| {
        player.* = try gs.addUnit(gs.unit(npc).?.chassis_key);
        _ = try gs.hirePerson("Twin", "Crew", gs.person(gs.unit(npc).?.pilot).?.role);
    }
    // One wreck and one hull on the bench on each side.
    for ([_][3]types.UnitId{ npc_units, player_units }) |units| {
        gs.unit(units[0]).?.markWreckedBy(.cored);
        gs.unit(units[1]).?.status = .repairing;
    }
    // Every person on the same fixed salary, so the player's payday rank and
    // experience refresh moves nothing.
    for (gs.people.values()) |*p| p.salary_override = 2_000;
    const outfit: types.Outfit = .{ .merc_company = id };
    try std.testing.expectEqual(treasury.monthlyPayroll(&gs, .player), treasury.monthlyPayroll(&gs, outfit));
    try std.testing.expectEqual(treasury.monthlyHullUpkeep(&gs, .player), treasury.monthlyHullUpkeep(&gs, outfit));
    try std.testing.expectEqual(treasury.monthlyHqUpkeep(&gs, .player), treasury.monthlyHqUpkeep(&gs, outfit));
    const bill = try rivals.mercCompanyMonthlyBill(&gs, id);
    try std.testing.expectEqual(treasury.monthlyPayroll(&gs, outfit) + treasury.monthlyHullUpkeep(&gs, outfit) + treasury.monthlyHqUpkeep(&gs, outfit), bill);
    // Exactly the bill on hand, so the company buys nothing after it.
    (try rivals.mercCompanyBase(&gs, id)).funds = bill;
    const from = gs.ledger.transactions.items.len;

    try @import("tick.zig").advanceDay(&gs);

    try std.testing.expect(gs.clock.date.isPayday());
    var posted: types.CBills = 0;
    for (gs.ledger.transactions.items[from..]) |t| switch (t.category) {
        .payroll, .hull_upkeep, .hq_upkeep => posted -= t.amount,
        else => {},
    };
    try std.testing.expectEqual(bill, posted);
    try std.testing.expectEqual(@as(types.CBills, 0), try rivals.mercCompanyFunds(&gs, id));
    try std.testing.expectEqual(@as(u32, 0), gs.merc_companies.get(id).?.dissolved_day);
}

test "each merc company pays its own bill from its own base on payday, the same away on contract as at home, and nothing else moves" {
    // Decisions R12-D1, R12-D2, R12-D6; rules 23, 71: two companies on
    // unequal bases (band_3 on Luthien with three meks, band_4 on New
    // Samarkand with one, out on its own contract) and a dissolved one.
    // Each base pays its own bill; the dissolved company's funds stay; the
    // player, the ledger, the log, every stream and everything else are
    // untouched, so restoring the two bases' funds restores the hash. On a
    // day that is not payday nothing is billed.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4012 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const near = try putLifecycleCompany(&gs, 1, "Near Co", 3, 0);
    const far = try putBandCompanyForTest(&gs, 2, "Far Co", "band_4", "new_samarkand", 0);
    const far_hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), far_hull, .{ .id = far_hull, .base_key = "LCT-1V", .owner = .{ .merc_company = far } });
    try rivals.giveMercCompanyHullsForTest(&gs, far, &.{far_hull});
    const gone = try putLifecycleCompany(&gs, 3, "Gone Co", 0, 777);
    gs.merc_companies.getPtr(gone).?.dissolved_day = gs.clock.day_index - 1;
    try crewCompaniesForTest(&gs);
    const at_home = try rivals.mercCompanyMonthlyBill(&gs, far);
    _ = try npcContractForTest(&gs, far, .active);
    try std.testing.expect(rivals.mercCompanyOnContract(&gs, far));
    const bills = [2]types.CBills{ try rivals.mercCompanyMonthlyBill(&gs, near), try rivals.mercCompanyMonthlyBill(&gs, far) };
    try std.testing.expectEqual(at_home, bills[1]);
    try std.testing.expect(bills[0] != bills[1]);
    const funds = [2]types.CBills{ bills[0] + 1_000, bills[1] + 5_000 };
    (try rivals.mercCompanyBase(&gs, near)).funds = funds[0];
    (try rivals.mercCompanyBase(&gs, far)).funds = funds[1];
    const hash_before = digest.stateHash(&gs);

    try runMercLifecycle(&gs);

    try std.testing.expectEqual(funds[0] - bills[0], try rivals.mercCompanyFunds(&gs, near));
    try std.testing.expectEqual(funds[1] - bills[1], try rivals.mercCompanyFunds(&gs, far));
    try std.testing.expectEqual(@as(types.CBills, 777), try rivals.mercCompanyFunds(&gs, gone));
    (try rivals.mercCompanyBase(&gs, near)).funds = funds[0];
    (try rivals.mercCompanyBase(&gs, far)).funds = funds[1];
    try std.testing.expectEqual(hash_before, digest.stateHash(&gs));

    // The next day is not payday: the pass bills nothing.
    gs.clock.advance();
    try std.testing.expect(!gs.clock.date.isPayday());
    const off_day = digest.stateHash(&gs);
    try runMercLifecycle(&gs);
    try std.testing.expectEqual(off_day, digest.stateHash(&gs));
}

test "a company with no base fails the payday bill with every company's funds unchanged" {
    // Rules 11, 17, 69: every bill is reckoned before the first debit, so
    // the earlier company in id order is not debited either.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4013 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    _ = try putLifecycleCompany(&gs, 1, "Based Co", 3, 1_000_000);
    const baseless: types.MercCompanyId = @enumFromInt(2);
    try gs.merc_companies.put(gs.allocator(), baseless, .{ .id = baseless, .archetype_key = "enemy_raiders", .unit_name = "Baseless Co", .faction_key = "DC", .band_key = test_band, .logo_key = logo.all_keys[1] });
    gs.next_merc_company_id = 3;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(error.CorruptSave, runMercLifecycle(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

/// A running contract of merc company `id`'s root company force, in
/// `status`, on Galatea: six months at 100,000 a month with the default
/// advance, a month into its term when `.active` (its company on that
/// world), arriving in a month when `.transit`. Returns its id.
fn npcContractForTest(gs: *GameState, id: types.MercCompanyId, status: contract_mod.ContractStatus) !types.ContractId {
    const root = rivals.mercCompanyForce(gs, id).?;
    const today = gs.clock.day_index;
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 100_000 },
        .status = status,
        .assigned_company = root,
        .start_day = if (status == .active) today - types.days_per_month else null,
        .end_day = if (status == .active) today + 5 * types.days_per_month else null,
        .arrive_day = if (status == .transit) today + types.days_per_month else null,
        .monthly_net = 75_000,
    });
    if (status == .active) gs.force(root).?.location_planet = "galatea";
    return cid;
}

/// Hire and seat every active company's crews as the monthly crew pass
/// does (`prepareCrews`), committing the draws.
fn crewCompaniesForTest(gs: *GameState) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rng = gs.rng;
    const crews = try prepareCrews(gs, arena.allocator(), gs.allocator(), .{ .units = &gs.units, .forces = &gs.forces }, &rng, try activeCompanies(arena.allocator(), &gs.merc_companies), &.{});
    try gs.people.ensureUnusedCapacity(gs.allocator(), crews.hires.len);
    commitCrews(gs, crews);
    gs.rng = rng;
}

test "runMercLifecycle: (c) determinism — two same-seed campaigns hash equal after lifecycle" {
    const a = std.testing.allocator;
    var gs1 = GameState.init(a, .{ .seed = 4003 });
    defer gs1.deinit();
    var gs2 = GameState.init(a, .{ .seed = 4003 });
    defer gs2.deinit();

    // Build identical states on both.
    for ([_]*GameState{ &gs1, &gs2 }) |gs| {
        _ = try founding.createCommander(gs, "T", .LC, .line_officer);
        const alloc2 = gs.allocator();
        gs.clock.advance();

        const mc1: types.MercCompanyId = @enumFromInt(1);
        try gs.merc_companies.put(alloc2, mc1, merc_company_mod.MercCompany{
            .id = mc1,
            .archetype_key = "enemy_raiders",
            .unit_name = "Insolvent Raiders",
            .faction_key = "DC",
            .band_key = test_band,
            .dissolved_day = 0,
            .logo_key = logo.all_keys[0],
        });
        _ = try rivals.giveMercCompanyBaseForTest(gs, mc1, test_base, 0);
        try rivals.giveMercCompanyHullsForTest(gs, mc1, &.{});
        const h_bad: types.HullInstanceId = @enumFromInt(1);
        try gs.hull_instances.put(alloc2, h_bad, .{ .id = h_bad, .base_key = "LCT-1V", .owner = .{ .merc_company = mc1 } });
        try gs.hull_ownership_history.append(alloc2, .{ .hull_instance_id = h_bad, .from_day = 0, .to_day = null, .acquisition_type = .initial, .prior_owner_key = "DC" });
        var r: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        try r.append(alloc2, h_bad);
        try rivals.giveMercCompanyHullsForTest(gs, mc1, r.items);
        gs.next_merc_company_id = 2;
        gs.next_hull_instance_id = 2;
    }

    try runMercLifecycle(&gs1);
    try runMercLifecycle(&gs2);

    try std.testing.expectEqual(digest.stateHash(&gs1), digest.stateHash(&gs2));
}

/// Debts no sale or credit line covers: a company holding them is bankrupt
/// by the solvency rule (`treasury.solvency`) whatever its fixture holds.
const ruinous_debt: types.CBills = -1_000_000_000;

/// Three `test_band` companies on the 1st of the 14th campaign month, all
/// below their line. Companies 1 and 3 owe `ruinous_debt`, so both are
/// bankrupt and dissolve; company 2 has cash and a market deep enough to
/// reach its line. Company 3 also holds a cored wreck, so its liquidation
/// sells an intact unit and a wreck, and is on station on its own contract
/// (`npcContractForTest`), so its dissolution breaches it. The meks are DC
/// wholesale, and a lance of fighters is on company 2's own board, which it
/// buys only in a band that earns air (`seedNpcBuyDayForTest`).
/// Company 1 also holds a hull it bought through `buyHullsForCompany`,
/// whose open ownership interval names the market, and two listings on its
/// own board, which its liquidation strikes.
fn seedLifecycleAtomicityFixture(gs: *GameState) !void {
    const alloc = gs.allocator();
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    advancePaydays(gs, 13);

    const bankrupt: types.MercCompanyId = @enumFromInt(1);
    const under_strength: types.MercCompanyId = @enumFromInt(2);
    const drained: types.MercCompanyId = @enumFromInt(3);
    try gs.merc_companies.put(alloc, bankrupt, .{
        .id = bankrupt,
        .archetype_key = "enemy_raiders",
        .unit_name = "Bankrupt Co",
        .faction_key = "DC",
        .band_key = test_band,
        .logo_key = logo.all_keys[0],
    });
    _ = try rivals.giveMercCompanyBaseForTest(gs, bankrupt, test_base, ruinous_debt);
    try rivals.giveMercCompanyHullsForTest(gs, bankrupt, &.{});
    try gs.merc_companies.put(alloc, under_strength, .{
        .id = under_strength,
        .archetype_key = "enemy_raiders",
        .unit_name = "Buying Co",
        .faction_key = "DC",
        .band_key = test_band,
        .logo_key = logo.all_keys[1],
    });
    _ = try rivals.giveMercCompanyBaseForTest(gs, under_strength, test_base, 10_000_000);
    try rivals.giveMercCompanyHullsForTest(gs, under_strength, &.{});
    try gs.merc_companies.put(alloc, drained, .{
        .id = drained,
        .archetype_key = "enemy_raiders",
        .unit_name = "Drained Co",
        .faction_key = "DC",
        .band_key = test_band,
        .logo_key = logo.all_keys[2],
    });
    _ = try rivals.giveMercCompanyBaseForTest(gs, drained, test_base, ruinous_debt);
    try rivals.giveMercCompanyHullsForTest(gs, drained, &.{});

    // Companies 1 and 2 hold five LCT-1V, company 3 two, the second a
    // cored wreck: all below the line.
    for ([_]types.MercCompanyId{ bankrupt, under_strength, drained }) |company_id| {
        var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
        for (0..@as(usize, if (company_id == drained) 2 else 5)) |_| {
            const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
            gs.next_hull_instance_id += 1;
            try gs.hull_instances.put(alloc, hull_id, .{
                .id = hull_id,
                .base_key = "LCT-1V",
                .owner = .{ .merc_company = company_id },
            });
            try gs.hull_ownership_history.append(alloc, .{
                .hull_instance_id = hull_id,
                .from_day = 0,
                .acquisition_type = .initial,
                .prior_owner_key = "DC",
            });
            try roster.append(alloc, hull_id);
        }
        try rivals.giveMercCompanyHullsForTest(gs, company_id, roster.items);
    }
    var drained_units: usize = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, drained)) {
        drained_units += 1;
        if (drained_units == 2) u.markWreckedBy(.cored);
    };
    _ = try npcContractForTest(gs, drained, .active);
    // Company 1's one C-bill above its floor buys the only mek it can
    // afford, then its debts leave it bankrupt.
    try fundAboveFloorForTest(gs, bankrupt, 1);
    const bought = try listDcSurplusMekForTest(gs, 1);
    try buyHullsForCompany(gs, bankrupt);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = bankrupt }, gs.hull_instances.get(bought).?.owner);
    (try rivals.mercCompanyBase(gs, bankrupt)).funds = ruinous_debt;
    for (0..2) |_| {
        try gs.market_listings.append(alloc, .{ .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .id = @enumFromInt(gs.next_listing_id), .hq = try baseBoardForTest(gs, bankrupt) });
        gs.next_listing_id += 1;
    }
    // Enough DC surplus meks for the first replacement's line and company
    // 2's top-up.
    for (0..48) |_| {
        const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(alloc, hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .market });
        try sellAsDcSurplusForTest(gs, hull_id);
        try gs.market_listings.append(alloc, .{
            .kind = .unit,
            .item_key = "LCT-1V",
            .rarity = .common,
            .price = 1,
            .id = @enumFromInt(gs.next_listing_id),
            .hull_instance_id = hull_id,
        });
        gs.next_listing_id += 1;
    }
    const board = try baseBoardForTest(gs, under_strength);
    for (0..force.lance_size) |_| {
        try gs.market_listings.append(alloc, .{
            .kind = .unit,
            .item_key = "TR-7",
            .rarity = .common,
            .price = 1,
            .id = @enumFromInt(gs.next_listing_id),
            .hq = board,
        });
        gs.next_listing_id += 1;
    }
    gs.next_merc_company_id = 4;
}

test "runMercLifecycle logs each dissolution with its cause, then its replacement's founding" {
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4007 });
    defer gs.deinit();
    try seedLifecycleAtomicityFixture(&gs);
    const bankrupt: DissolutionCause = .bankrupt;
    try std.testing.expectEqual(bankrupt, (try dissolutionCause(&gs, @enumFromInt(1))).?);
    try std.testing.expectEqual(@as(?DissolutionCause, null), try dissolutionCause(&gs, @enumFromInt(2)));
    try std.testing.expectEqual(bankrupt, (try dissolutionCause(&gs, @enumFromInt(3))).?);
    const log_before = gs.event_log.items.len;

    try runMercLifecycle(&gs);

    // Companies 1 and 3 dissolve in id order, replaced by 4 and 5; the
    // buying company 2 adds no line.
    const lines = gs.event_log.items[log_before..];
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    const expected = [_][]const u8{
        try dissolutionLine(a, gs.merc_companies.get(@enumFromInt(1)).?, bankrupt),
        try foundingLine(a, gs.merc_companies.get(@enumFromInt(4)).?),
        try dissolutionLine(a, gs.merc_companies.get(@enumFromInt(3)).?, bankrupt),
        try foundingLine(a, gs.merc_companies.get(@enumFromInt(5)).?),
    };
    defer for (expected) |line| a.free(line);
    for (lines, expected) |entry, line| {
        try std.testing.expect(std.mem.endsWith(u8, entry.text, line));
        try std.testing.expectEqual(gs.clock.day_index, entry.day);
        try std.testing.expectEqual(state_mod.LogCategory.market, entry.category);
    }
    try std.testing.expect(std.mem.endsWith(u8, lines[0].text, "[merc] Bankrupt Co dissolved: bankrupt"));
    try std.testing.expect(std.mem.endsWith(u8, lines[2].text, "[merc] Drained Co dissolved: bankrupt"));
    // Every company, dissolved or new, holds a roster entry.
    for (gs.merc_companies.keys()) |id| try std.testing.expect(rivals.mercCompanyForce(&gs, id) != null);
}

test "liquidateMercCompany logs its dissolution as bankrupt when the solvency rule holds, else as liquidated" {
    const a = std.testing.allocator;
    for ([_]types.MercCompanyId{ @enumFromInt(1), @enumFromInt(2) }) |id| {
        var gs = GameState.init(a, .{ .seed = 4008 });
        defer gs.deinit();
        try seedLifecycleAtomicityFixture(&gs);
        const log_before = gs.event_log.items.len;
        try liquidateMercCompany(&gs, gs.allocator(), id);
        try std.testing.expectEqual(log_before + 1, gs.event_log.items.len);
        const line: []const u8 = if (id == @as(types.MercCompanyId, @enumFromInt(1))) "[merc] Bankrupt Co dissolved: bankrupt" else "[merc] Buying Co dissolved: liquidated";
        try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[log_before].text, line));
    }
}

test "a replacement that bought nothing is under strength, unbilled on its founding day, and pays its first bill and survives the next month" {
    // Decision R12-D1: a replacement founded in a pass is first billed the
    // next payday.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 4009 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 13);
    _ = try putLifecycleCompany(&gs, 1, "Empty Bankrupt Co", 0, ruinous_debt);

    try runMercLifecycle(&gs);
    const replacement: types.MercCompanyId = @enumFromInt(2);
    const capital = merc_band.replacementBand().capital_cbills;
    try std.testing.expectEqual(capital, try rivals.mercCompanyFunds(&gs, replacement));
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), replacement)).len);
    try std.testing.expect(rivals.mercCompanyBelowLine(&gs, replacement));

    advancePaydays(&gs, 1);
    const bill = try rivals.mercCompanyMonthlyBill(&gs, replacement);
    try std.testing.expect(bill > 0);
    const log_before = gs.event_log.items.len;
    try runMercLifecycle(&gs);
    const kept = gs.merc_companies.get(replacement).?;
    try std.testing.expectEqual(@as(u32, 0), kept.dissolved_day);
    try std.testing.expectEqual(capital - bill, try rivals.mercCompanyFunds(&gs, replacement));
    try std.testing.expectEqual(@as(usize, 2), gs.merc_companies.count());
    try std.testing.expectEqual(log_before, gs.event_log.items.len);
}

/// The listings `seedNpcBuyDayForTest` adds for company 2's buys, and the
/// holdings its growth and pressure policy moves, to find after the day.
const NpcBuyDay = struct {
    /// The two own-lot TR-7 abstraction listings company 2 mints from.
    own_lot: [2]types.ListingId,
    /// The dispersed TR-7 on Luthien and its market hull.
    dispersed: types.ListingId,
    dispersed_hull: types.HullInstanceId,
    /// Company 2's five LCT-1V hulls before the day, the first of which its
    /// upgrade sells.
    buyer_hulls: [5]types.HullInstanceId,
    /// The company below zero whose ladder sells a step of each kind.
    pressed: types.MercCompanyId,
    /// Its fighter, its kept wreck and the line unit its ladder sells.
    pressed_fighter: types.HullInstanceId,
    pressed_wreck: types.HullInstanceId,
    pressed_line: types.HullInstanceId,
};

/// `seedLifecycleAtomicityFixture` on the eve of its 1st, set so company 2
/// buys every NPC hull path that day and grows, and a fourth company presses
/// its ladder. Company 2 is made `band_4`, which earns a fighter lance
/// (docs/p5d-conflict-world-design.md R13-D5), held 180 days, with two of
/// its own contracts completed in that time (R13-D6), and its funds are far
/// above its reserve floor. Every world-less listing outlasts the 1st's
/// refresh, as do two of the TR-7s on company 2's own board and two JR7-Ds
/// beside them, which fill its board's lot so the refresh posts no hull
/// there; a dispersed TR-7 on Luthien, company 2's base world, joins them.
/// The three TR-7s fit company 2's earned lance, so it buys all of them once
/// its line is full; then it upgrades its weakest LCT-1V for a JR7-D
/// (R13-D4), and after the crew pass is promoted to `band_5`. The fourth
/// company, `band_3` on Luthien, holds ten LCT-1Vs, a fighter and a kept
/// wreck, and stands, after the 1st's bill, below zero by its fighter's and
/// wreck's sale values and all but a C-bill of a line unit's, which its
/// assets cover: its ladder sells the fighter, the wreck and one line unit
/// (R13-D3), leaving it one C-bill, below its reserve floor, so it buys
/// nothing back, and it is demoted to `band_1_2`. The dispersed hull was
/// sold by DC, whose roster a seeded campaign always holds
/// (`roster_seed.seedFactionRosters`), so it is given one. `rivals_burn`
/// `.rivals` draws steer the fence's roll.
fn seedNpcBuyDayForTest(gs: *GameState, rivals_burn: usize) !NpcBuyDay {
    const alloc = gs.allocator();
    try seedLifecycleAtomicityFixture(gs);
    gs.clock = clockOnEveForTest(gs.clock);
    const buyer: types.MercCompanyId = @enumFromInt(2);
    const board = try baseBoardForTest(gs, buyer);
    var own_lot: [2]types.ListingId = undefined;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < gs.market_listings.items.len) {
        const l = &gs.market_listings.items[i];
        if (l.hq == board and std.mem.eql(u8, l.item_key, "TR-7")) {
            if (kept == own_lot.len) {
                _ = gs.market_listings.orderedRemove(i);
                continue;
            }
            own_lot[kept] = l.id;
            kept += 1;
            l.expires_day = std.math.maxInt(u32);
        } else if (l.hq == .none) l.expires_day = std.math.maxInt(u32);
        i += 1;
    }
    try std.testing.expectEqual(own_lot.len, kept);
    try gs.faction_rosters.put(alloc, "DC", .empty);
    const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(alloc, hull_id, .{ .id = hull_id, .base_key = "TR-7", .owner = .market });
    try sellAsDcSurplusForTest(gs, hull_id);
    const dispersed: types.ListingId = @enumFromInt(gs.next_listing_id);
    gs.next_listing_id += 1;
    try gs.market_listings.append(alloc, .{
        .id = dispersed,
        .kind = .unit,
        .item_key = "TR-7",
        .rarity = .common,
        .price = 1,
        .black_market = true,
        .planet_key = test_base,
        .hull_instance_id = hull_id,
        .expires_day = std.math.maxInt(u32),
    });

    // Company 2's growth: earned air, an upgrade and a promotion.
    var buyer_hulls: [5]types.HullInstanceId = undefined;
    {
        var n: usize = 0;
        for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, buyer)) {
            buyer_hulls[n] = u.hull_instance_id;
            n += 1;
        };
        try std.testing.expectEqual(buyer_hulls.len, n);
    }
    gs.merc_companies.getPtr(buyer).?.band_key = "band_4";
    try std.testing.expect(gs.clock.day_index + 1 >= tuning.generation.npc_promotion_min_days);
    for (0..tuning.generation.npc_promotion_contracts) |_| {
        const done = try npcContractForTest(gs, buyer, .completed);
        gs.contracts.getPtr(done).?.end_day = gs.clock.day_index - types.days_per_month;
    }
    for (0..2) |_| {
        try gs.market_listings.append(alloc, .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = 1, .hq = board, .expires_day = std.math.maxInt(u32) });
        gs.next_listing_id += 1;
    }
    try fundAboveFloorForTest(gs, buyer, 100_000_000);

    // The pressed company: ten line meks, a fighter and a kept wreck, its
    // base's desks staffed by its own admins so its bay works.
    const pressed = try putLifecycleCompany(gs, 4, "Pressed Co", 11, 0);
    {
        const pressed_base = rivals.mercCompanyBaseHq(gs, pressed).?;
        for (gs.hqs.getPtr(pressed_base).?.staffRequired().hiringPlan()) |desk| for (0..desk.need) |_| {
            const admin = try gs.hirePerson("Npc", "Admin", desk.role);
            gs.person(admin).?.outfit = .{ .merc_company = pressed };
            gs.person(admin).?.posted_hq = pressed_base;
        };
        hq_ops.refreshHqStaffing(gs);
    }
    var pressed_wreck: types.HullInstanceId = .none;
    var pressed_line: types.HullInstanceId = .none;
    var wreck_value: types.CBills = 0;
    var line_value: types.CBills = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, pressed)) {
        if (pressed_wreck == .none) {
            u.markWrecked();
            try gs.addStock(.{ .hq = rivals.mercCompanyBaseHq(gs, pressed).? }, @import("../domain/part.zig").componentFor("ct.structure", u.chassis_key), 1);
            try std.testing.expect(rivals.mercCompanyKeepsWreck(gs, u));
            pressed_wreck = u.hull_instance_id;
            wreck_value = try market.unitSaleValue(gs.scratch(), u);
        } else if (pressed_line == .none) {
            // The cheapest line units tie, so the first in unit order sells.
            pressed_line = u.hull_instance_id;
            line_value = try market.unitSaleValue(gs.scratch(), u);
        }
    };
    const fighter_hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(alloc, fighter_hull, .{ .id = fighter_hull, .base_key = "TR-7", .owner = .{ .merc_company = pressed } });
    try gs.hull_ownership_history.append(alloc, .{ .hull_instance_id = fighter_hull, .acquisition_type = .initial, .prior_owner_key = "DC" });
    try rivals.giveMercCompanyHullsForTest(gs, pressed, &.{fighter_hull});
    const fighter_value = for (gs.units.values()) |*u| {
        if (u.hull_instance_id == fighter_hull) break try market.unitSaleValue(gs.scratch(), u);
    } else return error.TestUnexpectedResult;
    (try rivals.mercCompanyBase(gs, pressed)).funds = try rivals.mercCompanyMonthlyBill(gs, pressed) - fighter_value - wreck_value - (line_value - 1);
    try std.testing.expect(fighter_value > 0 and wreck_value > 0 and line_value > 0);

    for (0..rivals_burn) |_| _ = gs.rng.random(.rivals).int(u32);
    return .{
        .own_lot = own_lot,
        .dispersed = dispersed,
        .dispersed_hull = hull_id,
        .buyer_hulls = buyer_hulls,
        .pressed = pressed,
        .pressed_fighter = fighter_hull,
        .pressed_wreck = pressed_wreck,
        .pressed_line = pressed_line,
    };
}

test "a monthly pass bills, folds, sells down the ladder, buys and upgrades, crews and changes bands in that order, companies in id order, and two same-seed campaigns hash equal after it" {
    // docs/p5d-conflict-world-design.md R13 (the monthly pass's six steps),
    // R13-D3 to R13-D6. On `seedNpcBuyDayForTest`'s 1st: companies 1 and 3
    // fold and are replaced (step 2) before any band line; company 4's ladder
    // (step 3) leaves it at or above zero and below its floor, so it buys
    // nothing (step 4); company 2 upgrades only because its line buys of
    // the same step filled its line first; it is promoted (step 6) only
    // because the crew pass (step 5) crewed the meks it bought; and the band
    // lines follow company id order, company 2's before company 4's.
    const commands = @import("commands.zig");
    var twins: [2]GameState = .{ GameState.init(std.testing.allocator, .{ .seed = 4004 }), GameState.init(std.testing.allocator, .{ .seed = 4004 }) };
    defer for (&twins) |*g| g.deinit();
    var days: [2]NpcBuyDay = undefined;
    for (&twins, &days) |*g, *d| d.* = try seedNpcBuyDayForTest(g, 0);
    const gs = &twins[0];
    const day = days[0];
    const buyer: types.MercCompanyId = @enumFromInt(2);
    const log_before = gs.event_log.items.len;
    const pressed_units = rivals.mercCompanyHullCounts(gs, day.pressed);
    for (&twins) |*g| _ = try commands.execute(g, .advance_day);
    try std.testing.expectEqual(digest.stateHash(&twins[0]), digest.stateHash(&twins[1]));
    const today = gs.clock.day_index;

    var merc_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer merc_lines.deinit(std.testing.allocator);
    for (gs.event_log.items[log_before..]) |entry| {
        if (std.mem.indexOf(u8, entry.text, "[merc] ") != null) try merc_lines.append(std.testing.allocator, entry.text);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_replacement: types.MercCompanyId = @enumFromInt(@intFromEnum(day.pressed) + 1);
    const second_replacement: types.MercCompanyId = @enumFromInt(@intFromEnum(day.pressed) + 2);
    const expected = [_][]const u8{
        try dissolutionLine(a, gs.merc_companies.get(@enumFromInt(1)).?, .bankrupt),
        try foundingLine(a, gs.merc_companies.get(first_replacement).?),
        try dissolutionLine(a, gs.merc_companies.get(@enumFromInt(3)).?, .bankrupt),
        try foundingLine(a, gs.merc_companies.get(second_replacement).?),
        "[merc] Buying Co promoted: 5 skull",
        "[merc] Pressed Co demoted: 1-2 skull",
    };
    try std.testing.expectEqual(expected.len, merc_lines.items.len);
    for (merc_lines.items, expected) |text, want| try std.testing.expect(std.mem.endsWith(u8, text, want));

    // Company 2's ladder had nothing to do; its line buys filled its line,
    // its earned fighters followed, then its upgrade sold its weakest
    // LCT-1V, the first in unit order, for a JR7-D, and the crew pass crewed
    // all of it.
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.buyer_hulls[0]).?.owner);
    for (day.buyer_hulls[1..]) |hid| try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = buyer }, gs.hull_instances.get(hid).?.owner);
    const counts = rivals.mercCompanyHullCounts(gs, buyer);
    try std.testing.expectEqual(testLineTarget(), counts.meks);
    try std.testing.expect(counts.aerospace >= day.own_lot.len);
    try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyFieldableCounts(gs, buyer).meks);
    const upgraded = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, buyer) and std.mem.eql(u8, u.chassis_key, "JR7-D")) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(rivals.countsTowardStrength(gs, &upgraded));
    const promoted = gs.merc_companies.get(buyer).?;
    try std.testing.expectEqualStrings("band_5", promoted.band_key);
    try std.testing.expectEqual(today, promoted.band_since_day);
    // Its base stays as built (P3).
    const base = try rivals.mercCompanyBase(gs, buyer);
    try std.testing.expectEqual(merc_band.find("band_3").?.base_tier, base.tier);
    for (merc_band.baseFacilities(merc_band.find("band_3").?)) |built| try std.testing.expectEqual(built.level, base.facilityLevel(built.kind));

    // Company 4's ladder sold its fighter, its wreck and one line unit,
    // nothing bought it back, and it was demoted.
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.pressed_fighter).?.owner);
    try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, gs.hull_instances.get(day.pressed_wreck).?.status);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.pressed_line).?.owner);
    const pressed_now = rivals.mercCompanyHullCounts(gs, day.pressed);
    try std.testing.expectEqual(pressed_units.meks - 2, pressed_now.meks);
    try std.testing.expectEqual(@as(usize, 0), pressed_now.aerospace);
    const pressed_funds = try rivals.mercCompanyFunds(gs, day.pressed);
    try std.testing.expect(pressed_funds >= 0 and pressed_funds < try rivals.mercCompanyReserveFloor(gs, day.pressed));
    const demoted = gs.merc_companies.get(day.pressed).?;
    try std.testing.expectEqualStrings("band_1_2", demoted.band_key);
    try std.testing.expectEqual(today, demoted.band_since_day);
}

test "a promoted company writes its one [merc] line, keeps its base as built and then buys by its new band's air rule" {
    // docs/p5d-conflict-world-design.md §L8, R13-D5, R13-D6, R13-D9, P3. A
    // band_3 company at its line earns no fighter; promoted to band_4 at a
    // pass, it buys one at the next. A demotion's band and line are the
    // monthly pass-order test's (its pressed company).
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 13301 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 13);
    try std.testing.expect(gs.clock.day_index >= tuning.generation.npc_promotion_min_days);
    const id = try putLifecycleCompany(&gs, 1, "Rising Co", testLineTarget(), 0);
    for (0..tuning.generation.npc_promotion_contracts) |_| {
        const done = try npcContractForTest(&gs, id, .completed);
        gs.contracts.getPtr(done).?.end_day = gs.clock.day_index - 1;
    }
    try fundAboveFloorForTest(&gs, id, 1_000_000_000);
    const fighter = try seedEarnedAirListingForTest(&gs, id);
    const tier_before = (try rivals.mercCompanyBase(&gs, id)).tier;
    var levels_before: [merc_band.base_facility_kinds.len]u8 = undefined;
    for (merc_band.base_facility_kinds, &levels_before) |kind, *level| level.* = (try rivals.mercCompanyBase(&gs, id)).facilityLevel(kind);
    const log_before = gs.event_log.items.len;

    try runMercLifecycle(&gs);

    const company = gs.merc_companies.get(id).?;
    try std.testing.expectEqualStrings("band_4", company.band_key);
    try std.testing.expectEqual(gs.clock.day_index, company.band_since_day);
    try std.testing.expectEqual(log_before + 1, gs.event_log.items.len);
    try std.testing.expect(std.mem.endsWith(u8, gs.event_log.items[log_before].text, "[merc] Rising Co promoted: 4 skull"));
    // As band_3 it bought no fighter that pass.
    try std.testing.expect(!listingGoneForTest(&gs, fighter));
    const base = try rivals.mercCompanyBase(&gs, id);
    try std.testing.expectEqual(tier_before, base.tier);
    for (merc_band.base_facility_kinds, levels_before) |kind, level| try std.testing.expectEqual(level, base.facilityLevel(kind));

    // The next pass, as band_4, it buys its earned fighter.
    advancePaydays(&gs, 1);
    try fundAboveFloorForTest(&gs, id, 1_000_000_000);
    try runMercLifecycle(&gs);
    try std.testing.expect(listingGoneForTest(&gs, fighter));
    try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, id).aerospace);
    try std.testing.expectEqualStrings("band_4", gs.merc_companies.get(id).?.band_key);
}

/// A TR-7 at one C-bill on company `id`'s own board, listed for a year.
/// Returns its id.
fn seedEarnedAirListingForTest(gs: *GameState, id: types.MercCompanyId) !types.ListingId {
    const listing: types.ListingId = @enumFromInt(gs.next_listing_id);
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), .{ .id = listing, .kind = .unit, .item_key = "TR-7", .rarity = .common, .price = 1, .hq = try baseBoardForTest(gs, id), .expires_day = gs.clock.day_index + 365 });
    return listing;
}

test "a seeded company took its band on day 0 and a replacement on its founding day" {
    // docs/p5d-conflict-world-design.md R13-D6: `band_since_day`.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13302 });
    defer gs.deinit();
    _ = try @import("commands.zig").execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    try std.testing.expect(gs.merc_companies.count() > 0);
    for (gs.merc_companies.values()) |company| try std.testing.expectEqual(@as(u32, 0), company.band_since_day);
    for (0..20) |_| gs.clock.advance();
    const id = try spawnReplacementCompany(&gs);
    const founded = gs.merc_companies.get(id).?;
    try std.testing.expectEqual(gs.clock.day_index, founded.founded_day);
    try std.testing.expectEqual(founded.founded_day, founded.band_since_day);
}

test "the crew pass seats the pilot an upgrade unseated in the mek that replaced theirs" {
    // docs/p5d-conflict-world-design.md R13-D4, R5b-D2.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13303 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 13);
    const id = try putLifecycleCompany(&gs, 1, "Upgrading Co", testLineTarget(), 0);
    try crewCompaniesForTest(&gs);
    try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "JR7-D", .rarity = .uncommon, .price = 1, .hq = try baseBoardForTest(&gs, id) });
    gs.next_listing_id += 1;
    try fundAboveFloorForTest(&gs, id, try rivals.mercCompanyMonthlyBill(&gs, id) + tuning.generation.npc_upgrade_margin_cbills + 1);
    const weakest = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, id)) break u;
    } else return error.TestUnexpectedResult;
    const pilot = weakest.pilot;
    try std.testing.expect(pilot != .none);

    try runMercLifecycle(&gs);

    try std.testing.expect(gs.unit(weakest.id) == null);
    const upgraded = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, id) and std.mem.eql(u8, u.chassis_key, "JR7-D")) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(pilot, upgraded.pilot);
    try std.testing.expectEqual(upgraded.force, gs.person(pilot).?.assigned_force);
    try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyFieldableCounts(&gs, id).meks);
}

/// A band_3 company of sixteen KGC-0000s, the catalogue's highest-BV mek, so
/// no listing is an upgrade for it, on the world keyed `world_key`, its
/// funds far beyond its bills, and held back from hire past any test window
/// (its ready day; `merc_contracts.hireCandidate`), damaged as a fight
/// leaves it: its first two meks wrecked (centre torso cored), the
/// component each rebuild takes on its base's shelf; its next two with an
/// AC/20 shot away; and every mek's armour at 40 per cent.
fn recoveryCompanyForTest(gs: *GameState, id: u32, name: []const u8, world_key: []const u8) !types.MercCompanyId {
    const alloc = gs.allocator();
    const company_id = try putBandCompanyForTest(gs, id, name, test_band, world_key, 2_000_000_000);
    gs.merc_companies.getPtr(company_id).?.ready_day = std.math.maxInt(u32);
    var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
    for (0..testLineTarget()) |_| {
        const hull_id: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
        gs.next_hull_instance_id += 1;
        try gs.hull_instances.put(alloc, hull_id, .{ .id = hull_id, .base_key = "KGC-0000", .owner = .{ .merc_company = company_id } });
        try gs.hull_ownership_history.append(alloc, .{ .hull_instance_id = hull_id, .acquisition_type = .initial, .prior_owner_key = "DC" });
        try roster.append(alloc, hull_id);
    }
    try rivals.giveMercCompanyHullsForTest(gs, company_id, roster.items);
    const base: types.Site = .{ .hq = rivals.mercCompanyBaseHq(gs, company_id).? };
    var n: usize = 0;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, company_id)) {
        u.armor_pct = 40;
        if (n < 2) {
            u.markWrecked();
            try gs.addStock(base, @import("../domain/part.zig").componentFor("ct.structure", u.chassis_key), 1);
        } else if (n < 4) {
            for (u.slots.items) |*s| if (std.mem.eql(u8, s.slot_key, "rt.ac20.1")) {
                s.condition = .destroyed;
            };
        }
        n += 1;
    };
    return company_id;
}

/// The two companies of the §L9 recovery fixture and the twin's base site.
const RecoveryPair = struct { supplied: types.MercCompanyId, twin: types.MercCompanyId, twin_site: types.Site };

/// The §L9 recovery fixture, built on `gs`: a commander and two
/// `recoveryCompanyForTest` companies on unequal bases, the supplied one
/// (id 1) on Luthien, its warehouse with room, and its twin (id 2) on
/// Dieron, its warehouse filled past capacity with PPCs, a part no KGC-0000
/// carries, so no catalogue order can be placed to it (`sites.orderRoom`).
/// Both are crewed, teched and staffed as the monthly crew pass leaves them,
/// so their bays and repairs work from the first week.
fn recoveryPairForTest(gs: *GameState) !RecoveryPair {
    _ = try founding.createCommander(gs, "T", .LC, .line_officer);
    const supplied = try recoveryCompanyForTest(gs, 1, "Supplied Co", test_base);
    const twin = try recoveryCompanyForTest(gs, 2, "Stranded Co", "dieron");
    try crewCompaniesForTest(gs);
    const twin_site: types.Site = .{ .hq = rivals.mercCompanyBaseHq(gs, twin).? };
    while (sites_mod.orderRoom(gs, twin_site, "ac20") != null) try gs.addStock(twin_site, "ppc", 50);
    return .{ .supplied = supplied, .twin = twin, .twin_site = twin_site };
}

test "a damaged solvent company with supply is back at its line, crewed, whole and at full armour within six months and stays whole six more, while its twin with no reachable supply waits on its parts, undissolved and holding its units, and neither's money reaches the other or the player" {
    // docs/p5d-conflict-world-design.md §L9 (the recovery invariant and its
    // proof obligation), R13-D7, R13-D8; rule 71. Two band_3 companies of
    // sixteen KGC-0000s, damaged alike, on unequal bases
    // (`recoveryPairForTest`); an AC/20 is no staple, so only an order could
    // bring the twin one. Neither has any battle. Both are held from hire by
    // their ready day and are rich beyond their bills, so no ladder sale,
    // fold or band change moves them; a KGC-0000 has no higher-BV mek to
    // upgrade to and band_3 earns no fighter, so nothing they buy can damage
    // them again. The bound is six months.
    const commands = @import("commands.zig");
    const tick = @import("tick.zig");
    const bound_months = 6;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 13304 });
    defer gs.deinit();
    const pair = try recoveryPairForTest(&gs);
    const supplied = pair.supplied;
    const twin = pair.twin;
    const twin_site = pair.twin_site;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for ([_]types.MercCompanyId{ supplied, twin }) |id| try std.testing.expectEqual(rivals.RepairState.awaiting_parts, try rivals.mercCompanyRepairState(scratch.allocator(), &gs, id));
    const log_before = gs.event_log.items.len;

    var whole_month: ?usize = null;
    var month: usize = 0;
    while (month < bound_months + 6) : (month += 1) {
        // One month, to the next 1st.
        while (true) {
            try tick.clearHolds(&gs);
            _ = try commands.execute(&gs, .advance_day);
            _ = scratch.reset(.retain_capacity);
            const state = try rivals.mercCompanyRepairState(scratch.allocator(), &gs, supplied);
            // Once whole it stays whole, every day.
            if (whole_month != null) try std.testing.expectEqual(rivals.RepairState.whole, state);
            if (gs.clock.date.day == 1) break;
        }
        _ = scratch.reset(.retain_capacity);
        if (whole_month == null and try rivals.mercCompanyRepairState(scratch.allocator(), &gs, supplied) == .whole) whole_month = month + 1;
        if (month + 1 == bound_months) {
            // The supplied company is back by the bound.
            try std.testing.expect(whole_month != null);
            try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyHullCounts(&gs, supplied).meks);
            try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyFieldableCounts(&gs, supplied).meks);
            for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, supplied)) try std.testing.expectEqual(@as(u8, 100), u.armor_pct);
            // The twin waits on what no supply can reach, with its cause.
            try std.testing.expectEqual(rivals.RepairState.awaiting_parts, try rivals.mercCompanyRepairState(scratch.allocator(), &gs, twin));
            try std.testing.expectEqual(@as(u32, 0), gs.merc_companies.get(twin).?.dissolved_day);
            try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyHullCounts(&gs, twin).meks);
            const ac20 = for (try hq_ops.spareDemand(scratch.allocator(), &gs, twin_site)) |line| {
                if (std.mem.eql(u8, line.key, "ac20")) break line;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, 2), ac20.short);
        }
    }
    try std.testing.expect(whole_month.? <= bound_months);
    // No order was ever placed to the twin's base: no supply could reach it.
    for (gs.part_orders.items) |o| try std.testing.expect(!std.meta.eql(o.dest, twin_site));
    for ([_]types.MercCompanyId{ supplied, twin }) |id| try std.testing.expectEqual(@as(u32, 0), gs.merc_companies.get(id).?.dissolved_day);
    try std.testing.expectEqualStrings(test_band, gs.merc_companies.get(supplied).?.band_key);
    // Recovery is quiet: no `[merc]` line in the whole run.
    for (gs.event_log.items[log_before..]) |entry| try std.testing.expect(std.mem.indexOf(u8, entry.text, "[merc] ") == null);

    // Neither company's money reaches the other or the player: the same run
    // with each company's funds raised by its own unequal sum (bills, depot
    // work, repairs, the parts and armour lines and the crew pass all spend
    // alike, both far above every price) ends with each company's funds
    // exactly its own sum above the first run's, and with those sums taken
    // back, every hashed value, the player's included, equal to it.
    const raised = [2]types.CBills{ 1_000_000, 3_000_000 };
    var other = GameState.init(std.testing.allocator, .{ .seed = 13304 });
    defer other.deinit();
    const other_pair = try recoveryPairForTest(&other);
    for ([_]types.MercCompanyId{ other_pair.supplied, other_pair.twin }, raised) |id, sum| (try rivals.mercCompanyBase(&other, id)).funds += sum;
    while (other.clock.day_index < gs.clock.day_index) {
        try tick.clearHolds(&other);
        _ = try commands.execute(&other, .advance_day);
    }
    for ([_]types.MercCompanyId{ supplied, twin }, raised) |id, sum| {
        try std.testing.expectEqual(try rivals.mercCompanyFunds(&gs, id) + sum, try rivals.mercCompanyFunds(&other, id));
        (try rivals.mercCompanyBase(&other, id)).funds -= sum;
    }
    var difference: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", digest.firstStateDifference(&gs, &other, &difference) orelse "");
    try std.testing.expectEqual(digest.stateHash(&gs), digest.stateHash(&other));
}

/// No listing on any board has id `id`.
fn listingGoneForTest(gs: *const GameState, id: types.ListingId) bool {
    for (gs.market_listings.items) |l| if (l.id == id) return false;
    return true;
}

/// The fence defrauded company 2 of the dispersed TR-7: its listing is gone
/// and its hull is back on DC's roster.
fn npcFraudForTest(gs: *const GameState, day: NpcBuyDay) bool {
    const owner = gs.hull_instances.get(day.dispersed_hull).?.owner;
    return listingGoneForTest(gs, day.dispersed) and owner == .faction and std.mem.eql(u8, owner.faction, "DC");
}

test "advance_day over a 1st with bills, dissolutions with a contract breach, foundings, a ladder sale of each step, every NPC buy path, an earned fighter, an NPC fraud, an upgrade, the crew pass, a promotion and a demotion leaves the campaign unchanged at every allocation failure" {
    // Rules 11, 17, 69. The day bills every company; executes two
    // bankruptcy dissolutions with their founded replacements, one striking
    // its board's listings and one breaching its own contract on station
    // (its clawback, its close and its road home); a pressed company's
    // ladder sales of a fighter, a kept wreck and a line unit; an
    // under-strength company's buys of world-less surplus meks (hull
    // transfers), then, its line full, of its earned own-lot TR-7s (minted
    // hulls) and of a dispersed TR-7 the fence takes as a fraud (its price
    // and listing gone, its hull back on DC's roster), then its upgrade (a
    // JR7-D minted, its weakest mek sold and the new one seated); the
    // replacements' founding buys; the crew pass's releases and hires; and
    // the promotion and the demotion with their lines
    // (docs/p5d-conflict-world-design.md R13-D3 to R13-D6). The pass commits
    // step by step, so the day's campaign backup is what restores it. Every
    // failure leaves `stateHash` as it was, and the hash covers each thing a
    // bill, a breach, a sale, a buy or a band change changes: base HQ funds
    // (`hqs`), `contracts`, `forces`, `market_listings`, `hull_instances`,
    // `hull_ownership_history`, `faction_rosters`, `units`,
    // `merc_companies`, `event_log` and `rng`. The retry is the unfailed day.
    const commands = @import("commands.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    // Steer the fence: the fewest `.rivals` draws ahead of the day that make
    // its roll on company 2's dispersed buy a fraud (2d6 <= 4, 1 in 6).
    const rivals_burn = for (0..64) |burn| {
        var probe = GameState.init(outer.allocator(), .{ .seed = 4004 });
        const day = try seedNpcBuyDayForTest(&probe, burn);
        _ = try commands.execute(&probe, .advance_day);
        if (npcFraudForTest(&probe, day)) break burn;
    } else return error.TestUnexpectedResult;

    var gs = GameState.init(outer.allocator(), .{ .seed = 4004 });
    const day = try seedNpcBuyDayForTest(&gs, rivals_burn);
    const buyer: types.MercCompanyId = @enumFromInt(2);
    const struck_board = rivals.mercCompanyBaseHq(&gs, @enumFromInt(1)).?;
    // Company 3's intact unit and its wreck, each quoted before the day: its
    // liquidation sells both, so its base gains exactly their sum.
    const drained: types.MercCompanyId = @enumFromInt(3);
    var drained_hulls: [2]types.HullInstanceId = undefined;
    var drained_wreck: types.HullInstanceId = .none;
    var drained_proceeds: types.CBills = 0;
    {
        var n: usize = 0;
        for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, drained)) {
            drained_hulls[n] = u.hull_instance_id;
            n += 1;
            drained_proceeds += try market.unitSaleValue(outer.allocator(), u);
            if (u.status == .destroyed) drained_wreck = u.hull_instance_id;
        };
        try std.testing.expectEqual(drained_hulls.len, n);
    }
    try std.testing.expect(drained_wreck != .none);
    const drained_funds = try rivals.mercCompanyFunds(&gs, drained);
    // Its bill and its contract's payday pay, both reckoned before the day.
    const drained_bill = try rivals.mercCompanyMonthlyBill(&gs, drained);
    const drained_root = rivals.mercCompanyForce(&gs, drained).?;
    const drained_contract = gs.deploymentContract(drained_root).?.id;
    try std.testing.expectEqual(contract_mod.ContractStatus.active, gs.contracts.get(drained_contract).?.status);
    const drained_pay = gs.contracts.get(drained_contract).?.monthly_net;
    const next_person_before = gs.next_person_id;
    const next_company_before = gs.next_merc_company_id;
    const funds_before = try rivals.mercCompanyFunds(&gs, buyer);
    // What its upgrade's sale of its weakest mek credits it.
    const upgrade_sale = for (gs.units.values()) |*u| {
        if (u.hull_instance_id == day.buyer_hulls[0]) break try market.unitSaleValue(outer.allocator(), u);
    } else return error.TestUnexpectedResult;
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .advance_day);
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| {
            const today = gs.clock.day_index;
            try std.testing.expectEqual(@as(u8, 1), gs.clock.date.day);
            try std.testing.expect(gs.merc_companies.getPtr(@enumFromInt(1)).?.dissolved_day != 0);
            try std.testing.expect(gs.merc_companies.getPtr(@enumFromInt(3)).?.dissolved_day != 0);
            // Two foundings, each today.
            try std.testing.expectEqual(next_company_before + 2, gs.next_merc_company_id);
            for (next_company_before..gs.next_merc_company_id) |id| {
                try std.testing.expectEqual(today, gs.merc_companies.get(@enumFromInt(id)).?.founded_day);
            }
            try std.testing.expect(rivals.mercCompanyHullCounts(&gs, buyer).meks >= testLineTarget());
            // Each path ran. Surplus: a hull instance moved from the market
            // to an NPC company, the first replacement's founding buy among
            // them. Own lot: both TR-7 listings gone, each a hull minted
            // today for company 2 with its purchase row. Black market: the
            // fraud, paid from company 2's base.
            var transferred: usize = 0;
            var founding_bought = false;
            var minted: usize = 0;
            for (gs.hull_ownership_history.items) |h| {
                if (h.from_day != today or !h.isOpen()) continue;
                const owner = gs.hull_instances.get(h.hull_instance_id).?.owner;
                if (owner != .merc_company) continue;
                if (h.acquisition_type == .salvage and std.mem.eql(u8, h.prior_owner_key, "market")) {
                    transferred += 1;
                    if (@intFromEnum(owner.merc_company) == next_company_before) founding_bought = true;
                }
                if (h.acquisition_type == .purchase and owner.merc_company == buyer and std.mem.eql(u8, gs.hull_instances.get(h.hull_instance_id).?.base_key, "TR-7")) minted += 1;
            }
            try std.testing.expect(transferred > 0);
            try std.testing.expect(founding_bought);
            for (day.own_lot) |id| try std.testing.expect(listingGoneForTest(&gs, id));
            try std.testing.expect(minted >= day.own_lot.len);
            try std.testing.expect(npcFraudForTest(&gs, day));
            try std.testing.expect(std.mem.indexOfScalar(types.HullInstanceId, gs.faction_rosters.get("DC").?.items, day.dispersed_hull) != null);
            // Its buys spent from its base, beside its upgrade's sale credit.
            try std.testing.expect(try rivals.mercCompanyFunds(&gs, buyer) < funds_before + upgrade_sale);
            // The dissolved company's board is struck.
            for (gs.market_listings.items) |l| try std.testing.expect(l.hq != struck_board);
            // Company 3's units were sold, the wreck with the intact one: its
            // intact hull to the market with no listing, its wreck's
            // finalized, its base credited with both sale values.
            for (drained_hulls) |hid| {
                const inst = gs.hull_instances.get(hid).?;
                if (hid == drained_wreck) {
                    try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, inst.status);
                } else try std.testing.expectEqual(hull_instance_mod.HullOwner.market, inst.owner);
                for (gs.market_listings.items) |l| try std.testing.expect(l.hull_instance_id != hid);
            }
            // Its contract walked out on: breached today, the clawback owed
            // that day, its skeleton on the road home from the contract's
            // world. Its base was paid the month's net, paid its bill and the
            // clawback, then took both sale values.
            const breached = gs.contracts.getPtr(drained_contract).?;
            try std.testing.expectEqual(contract_mod.ContractStatus.breached, breached.status);
            try std.testing.expectEqual(@as(?u32, today), breached.breach_day);
            const clawback = contract_control.breachClawback(&gs, breached);
            try std.testing.expect(clawback > 0);
            try std.testing.expectEqual(@as(?u32, today + contract_control.returnDays(&gs, drained_root, breached.planet_key).?), gs.force(drained_root).?.return_eta_day);
            try std.testing.expectEqual(drained_funds + drained_pay - drained_bill - clawback + drained_proceeds, try rivals.mercCompanyFunds(&gs, drained));
            // The crew pass hired for the bought hulls and the replacements.
            try std.testing.expect(gs.next_person_id > next_person_before);
            for (gs.people.values()) |p| if (@intFromEnum(p.id) >= next_person_before) try std.testing.expect(!p.ownedByPlayer());
            try rivals.validateMercCompanyReadyDays(&gs);
            // Company 2 upgraded its weakest LCT-1V, the first in unit order,
            // for a JR7-D, its line still full, and was promoted.
            try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.buyer_hulls[0]).?.owner);
            for (day.buyer_hulls[1..]) |hid| try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = buyer }, gs.hull_instances.get(hid).?.owner);
            try std.testing.expectEqual(testLineTarget(), rivals.mercCompanyHullCounts(&gs, buyer).meks);
            const upgraded = for (gs.units.values()) |u| {
                if (rivals.ownedByMercCompany(u.outfit, buyer) and std.mem.eql(u8, u.chassis_key, "JR7-D")) break true;
            } else false;
            try std.testing.expect(upgraded);
            const promoted = gs.merc_companies.get(buyer).?;
            try std.testing.expectEqualStrings("band_5", promoted.band_key);
            try std.testing.expectEqual(today, promoted.band_since_day);
            // The pressed company's ladder sold its fighter, its wreck and
            // one line unit, and it was demoted.
            try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.pressed_fighter).?.owner);
            try std.testing.expectEqual(hull_instance_mod.HullStatus.permanently_destroyed, gs.hull_instances.get(day.pressed_wreck).?.status);
            try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(day.pressed_line).?.owner);
            try std.testing.expectEqual(@as(usize, 9), rivals.mercCompanyHullCounts(&gs, day.pressed).meks);
            try std.testing.expect(try rivals.mercCompanyFunds(&gs, day.pressed) >= 0);
            const demoted = gs.merc_companies.get(day.pressed).?;
            try std.testing.expectEqualStrings("band_1_2", demoted.band_key);
            try std.testing.expectEqual(today, demoted.band_since_day);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
}

/// The clock one day before `clock` (`Date.prev`). For tests that build a
/// fixture on a 1st and then advance into it.
fn clockOnEveForTest(clock: @import("../domain/clock.zig").Clock) @import("../domain/clock.zig").Clock {
    return .{ .date = clock.date.prev(), .day_index = clock.day_index - 1 };
}

test "runMercLifecycle: repeated active monthly passes retain bounded staging memory" {
    var debug_alloc = std.heap.DebugAllocator(.{ .enable_memory_limit = true }){};
    defer std.testing.expect(debug_alloc.deinit() == .ok) catch @panic("leak");
    var gs = GameState.init(debug_alloc.allocator(), .{ .seed = 4006 });
    defer gs.deinit();
    gs.clock.advance();

    const company_id: types.MercCompanyId = @enumFromInt(1);
    const hull_id: types.HullInstanceId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{
        .id = company_id,
        .archetype_key = "enemy_raiders",
        .unit_name = "Under Strength Co",
        .faction_key = "DC",
        .band_key = test_band,
        .logo_key = logo.all_keys[0],
    });
    _ = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, 0);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    try fundAboveFloorForTest(&gs, company_id, 1);
    gs.next_merc_company_id = 2;
    try gs.hull_instances.put(gs.allocator(), hull_id, .{
        .id = hull_id,
        .base_key = "LCT-1V",
        .owner = .market,
    });
    try sellAsDcSurplusForTest(&gs, hull_id);
    const listing = market.Listing{
        .kind = .unit,
        .item_key = "LCT-1V",
        .rarity = .common,
        .price = 1,
        .id = @enumFromInt(1),
        .hull_instance_id = hull_id,
    };
    try gs.market_listings.append(gs.allocator(), listing);

    try runMercLifecycle(&gs);
    const bytes_after_first_pass = debug_alloc.total_requested_bytes;

    // The first pass hires the company's crew and its base HQ's desks,
    // building each record in place; every later pass copies them compactly
    // into its own storage, so the steady state starts at the second pass
    // and never exceeds the first.
    var steady: ?usize = null;
    for (0..4) |_| {
        try rivals.takeMercCompanyHullForTest(&gs, company_id, hull_id);
        try fundAboveFloorForTest(&gs, company_id, 1);
        gs.hull_instances.getPtr(hull_id).?.owner = .market;
        _ = gs.hull_ownership_history.pop();
        // Reopen the DC interval, so the listing is DC surplus again.
        gs.hull_ownership_history.items[gs.hull_ownership_history.items.len - 1].to_day = null;
        try gs.market_listings.append(gs.allocator(), listing);
        gs.clock.advance();
        try runMercLifecycle(&gs);
        const bytes = debug_alloc.total_requested_bytes;
        try std.testing.expect(bytes <= bytes_after_first_pass);
        if (steady) |held| try std.testing.expectEqual(held, bytes) else steady = bytes;
    }
}

/// A merc company of faction DC and band `band_key` with no hull, based at
/// its band's base HQ on the world keyed `world_key` holding `cbills`, under
/// `id`.
fn putBandCompanyForTest(gs: *GameState, id: u32, name: []const u8, band_key: []const u8, world_key: []const u8, cbills: types.CBills) !types.MercCompanyId {
    const company_id: types.MercCompanyId = @enumFromInt(id);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = name, .faction_key = "DC", .band_key = band_key, .logo_key = logo.all_keys[id - 1] });
    _ = try rivals.giveMercCompanyBaseForTest(gs, company_id, world_key, cbills);
    try rivals.giveMercCompanyHullsForTest(gs, company_id, &.{});
    gs.next_merc_company_id = @max(gs.next_merc_company_id, id + 1);
    return company_id;
}

test "two companies on unequal bases each buy only their own board's listings and world-less ones, never another's or a player's board within 60 ly" {
    // docs/p5d-conflict-world-design.md R6b-D3 (the R6b.2 row's evidence);
    // rule 71: a band_1_2 company on Luthien and a band_4 company on a DC
    // world within 60 ly of it (decision D21's ring), unequal bases with
    // equal cash and need. A mek on a player's board on Luthien, inside that
    // ring, goes to neither.
    const ring_ly: u32 = 60;
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 7621 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const near_world = try worldAtForTest("DC", test_base, 1, ring_ly);
    const first = try putBandCompanyForTest(&gs, 1, "First Co", "band_1_2", test_base, 1_000);
    const second = try putBandCompanyForTest(&gs, 2, "Second Co", "band_4", near_world.key, 1_000);
    // Each holds 1,000 above its reserve floor once the payday's bill is paid.
    var floors: [2]types.CBills = undefined;
    for ([_]types.MercCompanyId{ first, second }, &floors) |id, *floor| {
        floor.* = try rivals.mercCompanyReserveFloor(&gs, id);
        (try rivals.mercCompanyBase(&gs, id)).funds += try rivals.mercCompanyMonthlyBill(&gs, id) + floor.*;
    }
    try std.testing.expect((try rivals.mercCompanyBase(&gs, first)).facilityLevel(.warehouse) < (try rivals.mercCompanyBase(&gs, second)).facilityLevel(.warehouse));
    const first_mek = try listMekOnBoardForTest(&gs, try baseBoardForTest(&gs, first), 1);
    const second_mek = try listMekOnBoardForTest(&gs, try baseBoardForTest(&gs, second), 1);
    const player_mek = try listMekOnBoardForTest(&gs, try boardOnForTest(&gs, test_base), 1);

    try runMercLifecycle(&gs);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = first }, gs.hull_instances.get(first_mek).?.owner);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = second }, gs.hull_instances.get(second_mek).?.owner);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(player_mek).?.owner);
    for ([_]types.MercCompanyId{ first, second }, floors) |id, floor| {
        try std.testing.expectEqual(@as(usize, 1), rivals.mercCompanyHullCounts(&gs, id).meks);
        try std.testing.expectEqual(floor + 999, try rivals.mercCompanyFunds(&gs, id));
    }

    // With nothing on its board, a company draws nothing, its neighbour's
    // board and the player's board stocked.
    _ = try listMekOnBoardForTest(&gs, try baseBoardForTest(&gs, second), 1);
    const before = digest.stateHash(&gs);
    const rng_before = gs.rng;
    try buyHullsForCompany(&gs, first);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(rng_before, gs.rng);

    // Either can buy a world-less listing: each takes the one it is offered.
    for ([_]types.MercCompanyId{ first, second }) |id| {
        const surplus = try listDcSurplusMekForTest(&gs, 1);
        // Its first mek and crew raised its floor; a thousand above it again.
        try fundAboveFloorForTest(&gs, id, 1_000);
        try buyHullsForCompany(&gs, id);
        try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = id }, gs.hull_instances.get(surplus).?.owner);
    }
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(player_mek).?.owner);
}

test "a merc company's buy joins its line as a ready unit on the buy day and counts toward its fieldable strength and its line that day, the player's zero-day delivery to its home HQ, its base" {
    // docs/p5d-conflict-world-design.md R6b-D3.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 7622 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const id = try putLifecycleCompany(&gs, 1, "Arriving Co", testLineTarget() - 1, 0);
    try fundAboveFloorForTest(&gs, id, 1_000);
    const board = try baseBoardForTest(&gs, id);
    const hull = try listMekOnBoardForTest(&gs, board, 1);
    const target = testLineTarget();
    try std.testing.expect(rivals.mercCompanyBelowLine(&gs, id));

    // Its home HQ is its base: the player's delivery from its board there
    // takes no day. A player force's home HQ is the player's seat.
    const company_force = rivals.mercCompanyForce(&gs, id).?;
    try std.testing.expectEqual(board, gs.homeHqFor(company_force));
    const base_world = planet.find(gs.hqs.get(board).?.planet_key).?;
    try std.testing.expectEqual(@as(u32, 0), contract_market.hullDeliveryDays(planet.find(gs.hqs.get(gs.homeHqFor(company_force)).?.planet_key).?, base_world));
    const player_company = (try @import("commands.zig").execute(&gs, .{ .new_company = "Alpha" })).created_force;
    try std.testing.expectEqual(gs.seat(), gs.homeHqFor(player_company));

    const day = gs.clock.day_index;
    try buyHullsForCompany(&gs, id);
    try std.testing.expectEqual(day, gs.clock.day_index);
    const bought = for (gs.units.values()) |*u| {
        if (u.hull_instance_id == hull) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(rivals.ownedByMercCompany(bought.outfit, id));
    try std.testing.expectEqual(unit.UnitStatus.ready, bought.status);
    try std.testing.expect(bought.standsInLine());
    try std.testing.expect(rivals.countsTowardStrength(&gs, bought));
    try std.testing.expectEqual(target, rivals.mercCompanyFieldableCounts(&gs, id).meks);
    try std.testing.expectEqual(@as(i64, @intCast(target)) * @as(i64, chassis_mod.find("LCT-1V").?.bv), rivals.mercCompanyFieldableBv(&gs, id));
    try std.testing.expect(!rivals.mercCompanyBelowLine(&gs, id));
    // No player transfer row carries it: nothing of an NPC is in transit.
    for (gs.unit_transfers.items) |t| try std.testing.expect(t.unit != bought.id);
}

test "liquidating a company strikes every listing on its own board and no other board's" {
    // docs/p5d-conflict-world-design.md R6b-D5: a dissolved company has no
    // board.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 7624 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    const id = try putLifecycleCompany(&gs, 1, "Folding Co", 3, 1_000);
    const other = try putLifecycleCompany(&gs, 2, "Standing Co", 3, 1_000);
    const own_board = try baseBoardForTest(&gs, id);
    const other_board = try baseBoardForTest(&gs, other);
    const player_board = gs.seat();
    for ([_]types.HqId{ own_board, own_board, other_board, player_board }) |hq| {
        try gs.market_listings.append(gs.allocator(), .{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "SCP-1N", .rarity = .common, .price = 1, .hq = hq });
        gs.next_listing_id += 1;
    }

    try liquidateMercCompany(&gs, gs.allocator(), id);
    var on = [_]usize{ 0, 0, 0 };
    var wholesale: usize = 0;
    for (gs.market_listings.items) |l| {
        if (l.hq == own_board) on[0] += 1;
        if (l.hq == other_board) on[1] += 1;
        if (l.hq == player_board) on[2] += 1;
        wholesale += @intFromBool(l.hq == .none);
    }
    try std.testing.expectEqual([_]usize{ 0, 1, 1 }, on);
    // Its three hulls are sold to no board (R10-D1), its base HQ kept.
    try std.testing.expectEqual(@as(usize, 0), wholesale);
    try std.testing.expectEqual(own_board, rivals.mercCompanyBaseHq(&gs, id).?);
}

test "liquidating one of two companies on unequal bases credits only its own base, and leaves the other company and the player exactly as a twin without it" {
    // docs/p5d-conflict-world-design.md R10-D4, R6b-D4; rules 23, 71: two
    // companies on unequal bases (band_1_2 on Luthien, band_4 on a DC world
    // within 60 ly) with unequal units and funds. The liquidation's sales
    // reach only the liquidated company's base; the other company's base
    // funds, units, hulls and board, and the player's funds, ledger, event
    // log (but the `[merc]` line), standings and every RNG stream, are as
    // in a twin that liquidates nothing.
    const a = std.testing.allocator;
    var twins: [2]GameState = .{ GameState.init(a, .{ .seed = 7628 }), GameState.init(a, .{ .seed = 7628 }) };
    defer for (&twins) |*g| g.deinit();
    const near_world = try worldAtForTest("DC", test_base, 1, 60);
    var folding: types.MercCompanyId = undefined;
    var standing: types.MercCompanyId = undefined;
    for (&twins) |*g| {
        _ = try founding.createCommander(g, "T", .LC, .line_officer);
        g.market_listings.clearRetainingCapacity();
        folding = try putBandCompanyForTest(g, 1, "Folding Co", "band_1_2", test_base, 5_000);
        standing = try putBandCompanyForTest(g, 2, "Standing Co", "band_4", near_world.key, 70_000);
        for ([_]struct { id: types.MercCompanyId, meks: usize }{ .{ .id = folding, .meks = 3 }, .{ .id = standing, .meks = 2 } }) |company| {
            var roster: std.ArrayListUnmanaged(types.HullInstanceId) = .empty;
            defer roster.deinit(a);
            for (0..company.meks) |_| {
                const hull_id: types.HullInstanceId = @enumFromInt(g.next_hull_instance_id);
                g.next_hull_instance_id += 1;
                try g.hull_instances.put(g.allocator(), hull_id, .{ .id = hull_id, .base_key = "LCT-1V", .owner = .{ .merc_company = company.id } });
                try g.hull_ownership_history.append(g.allocator(), .{ .hull_instance_id = hull_id, .acquisition_type = .initial, .prior_owner_key = "DC" });
                try roster.append(a, hull_id);
            }
            try rivals.giveMercCompanyHullsForTest(g, company.id, roster.items);
        }
        _ = try listMekOnBoardForTest(g, try baseBoardForTest(g, standing), 1);
    }
    const liquidated = &twins[0];
    const twin = &twins[1];
    try std.testing.expect((try rivals.mercCompanyBase(liquidated, folding)).facilityLevel(.warehouse) != (try rivals.mercCompanyBase(liquidated, standing)).facilityLevel(.warehouse));
    var proceeds: types.CBills = 0;
    for (liquidated.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, folding)) {
        proceeds += try market.unitSaleValue(a, u);
    };
    const log_len = liquidated.event_log.items.len;

    try liquidateMercCompany(liquidated, liquidated.allocator(), folding);

    try std.testing.expectEqual(5_000 + proceeds, try rivals.mercCompanyFunds(liquidated, folding));
    try std.testing.expectEqual(try rivals.mercCompanyFunds(twin, standing), try rivals.mercCompanyFunds(liquidated, standing));
    const standing_hulls = try rivals.mercCompanyHullsForTest(liquidated, a, standing);
    defer a.free(standing_hulls);
    const twin_hulls = try rivals.mercCompanyHullsForTest(twin, a, standing);
    defer a.free(twin_hulls);
    try std.testing.expectEqualSlices(types.HullInstanceId, twin_hulls, standing_hulls);
    for (standing_hulls) |hid| try std.testing.expectEqual(twin.hull_instances.get(hid).?.owner, liquidated.hull_instances.get(hid).?.owner);
    const standing_board = try baseBoardForTest(liquidated, standing);
    var on_board: [2]usize = .{ 0, 0 };
    for (&twins, &on_board) |*g, *n| for (g.market_listings.items) |l| {
        n.* += @intFromBool(l.hq == standing_board);
    };
    try std.testing.expectEqual(on_board[1], on_board[0]);
    try std.testing.expect(on_board[0] > 0);
    // The player's side, field by field.
    try std.testing.expectEqual(twin.funds, liquidated.funds);
    try std.testing.expectEqual(twin.rng, liquidated.rng);
    var hashes: [2][2]u64 = undefined;
    for (&twins, &hashes) |*g, *h| {
        var ledger = std.hash.Wyhash.init(0);
        digest.update(&ledger, g.ledger);
        var standings = std.hash.Wyhash.init(0);
        digest.update(&standings, g.faction_standing);
        h.* = .{ ledger.final(), standings.final() };
    }
    try std.testing.expectEqual(hashes[1], hashes[0]);
    try std.testing.expectEqual(twin.event_log.items.len + 1, liquidated.event_log.items.len);
    for (twin.event_log.items, liquidated.event_log.items[0..log_len]) |t, l| try std.testing.expectEqualStrings(t.text, l.text);
    try std.testing.expect(std.mem.endsWith(u8, liquidated.event_log.items[log_len].text, "[merc] Folding Co dissolved: liquidated"));
}

test "a dissolving company's sold hulls reach no board: no buyer later in the same pass, the player included, sees one" {
    // docs/p5d-conflict-world-design.md R10-D1: a sold hull, the player's or
    // an NPC's, goes to no board. An LC company based on its capital
    // dissolves holding a hull first sold by DC and, in one case, a hull it
    // bought through `buyHullsForCompany` (open interval: the market). Step
    // 2 of the pass sells both, each hull's open interval naming LC as
    // seller; step 3's buyers, its replacement and a rich DC company one mek
    // short, find no listing for either, nor does the player's seat board.
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |bought_one| {
        errdefer std.debug.print("with a bought hull: {}\n", .{bought_one});
        var gs = GameState.init(a, .{ .seed = 7627 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        gs.market_listings.clearRetainingCapacity();
        const lc_capital = planet.find(faction_mod.find("LC").?.capital).?;
        const folding = try putLifecycleCompany(&gs, 1, "Folding Co", 1, 1);
        gs.merc_companies.getPtr(folding).?.faction_key = "LC";
        (try rivals.mercCompanyBase(&gs, folding)).planet_key = lc_capital.key;
        if (bought_one) {
            const bought = try listDcSurplusMekForTest(&gs, 1);
            try fundAboveFloorForTest(&gs, folding, 1);
            try buyHullsForCompany(&gs, folding);
            try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = folding }, gs.hull_instances.get(bought).?.owner);
        }
        const hulls = try a.dupe(types.HullInstanceId, (try rivals.mercCompanyHullsForTest(&gs, gs.allocator(), folding)));
        defer a.free(hulls);
        advancePaydays(&gs, 13);
        (try rivals.mercCompanyBase(&gs, folding)).funds = ruinous_debt;
        const buyer = try putLifecycleCompany(&gs, 2, "Buyer Co", testLineTarget() - 1, 1_000_000_000);
        try std.testing.expectEqualStrings(test_base, faction_mod.find("DC").?.capital);
        const day = gs.clock.day_index;
        // What the buyer holds after its bill.
        const buyer_funds = try rivals.mercCompanyFunds(&gs, buyer) - try rivals.mercCompanyMonthlyBill(&gs, buyer);

        try runMercLifecycle(&gs);

        try std.testing.expectEqual(day, gs.merc_companies.get(folding).?.dissolved_day);
        try std.testing.expectEqual(@as(usize, if (bought_one) 2 else 1), hulls.len);
        for (hulls) |hull_id| {
            try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(hull_id).?.owner);
            for (gs.units.values()) |u| try std.testing.expect(u.hull_instance_id != hull_id);
            // No listing anywhere carries it, so no board, the player's
            // seat board included, shows it.
            for (gs.market_listings.items) |l| try std.testing.expect(l.hull_instance_id != hull_id);
            var sold_by_lc = false;
            for (gs.hull_ownership_history.items) |entry| {
                if (entry.hull_instance_id == hull_id and entry.isOpen()) sold_by_lc = std.mem.eql(u8, entry.prior_owner_key, "LC") and entry.acquisition_type == .transfer;
            }
            try std.testing.expect(sold_by_lc);
        }
        // The buyer found nothing to buy.
        try std.testing.expectEqual(testLineTarget() - 1, rivals.mercCompanyHullCounts(&gs, buyer).meks);
        try std.testing.expectEqual(buyer_funds, try rivals.mercCompanyFunds(&gs, buyer));
        try rivals.validateMercCompanyReadyDays(&gs);
    }
}

test "a replacement is based on a world of its own faction, ready on its founding day, and its founding buy takes world-less listings, never an HQ board's" {
    // docs/p5d-conflict-world-design.md §L1, R6b-D3; decision M3. Its base
    // HQ is committed with its founding before it buys, but no refresh has
    // posted that board yet, so it holds nothing: the founding buy finds
    // only world-less listings, never a board's on its world.
    const a = std.testing.allocator;
    // A dry run on an empty market finds the base: it is drawn before the
    // founding buy, so the market a same-seed campaign holds cannot move it.
    var probe = GameState.init(a, .{ .seed = 7626 });
    defer probe.deinit();
    _ = try founding.createCommander(&probe, "T", .LC, .line_officer);
    probe.market_listings.clearRetainingCapacity();
    probe.clock.day_index = 30;
    const spawned_id = try spawnReplacementCompany(&probe);
    const spawned = probe.merc_companies.get(spawned_id).?;
    const base = try rivals.mercCompanyBaseWorld(&probe, spawned_id);
    try std.testing.expectEqualStrings(spawned.faction_key, base.faction);
    try std.testing.expectEqual(@as(u32, 30), spawned.founded_day);
    try std.testing.expectEqual(@as(u32, 30), spawned.ready_day);
    try rivals.validateMercCompanyReadyDays(&probe);

    var gs = GameState.init(a, .{ .seed = 7626 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    const at_base = try listMekOnBoardForTest(&gs, try boardOnForTest(&gs, base.key), 1);
    const surplus = try listDcSurplusMekForTest(&gs, 1);
    gs.clock.day_index = 30;
    const id = try spawnReplacementCompany(&gs);
    try std.testing.expectEqualStrings(base.key, (try rivals.mercCompanyBase(&gs, id)).planet_key);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = id }, gs.hull_instances.get(surplus).?.owner);
    try std.testing.expectEqual(hull_instance_mod.HullOwner.market, gs.hull_instances.get(at_base).?.owner);
    try rivals.validateMercCompanyReadyDays(&gs);
}

/// The hulls a merc company owns, in the order its draws see them.
fn trajectoryHullsForTest(gs: *const GameState, id: types.MercCompanyId, out: *std.ArrayListUnmanaged(types.HullInstanceId), a: std.mem.Allocator) !void {
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id)) try out.append(a, u.hull_instance_id);
}

/// Take a merc company's last `n` hulls off it: their units are struck off.
fn takeHullsForTest(gs: *GameState, id: types.MercCompanyId, n: usize, out: []types.HullInstanceId) !void {
    const hulls = try rivals.mercCompanyHullsForTest(gs, std.testing.allocator, id);
    defer std.testing.allocator.free(hulls);
    for (0..n) |i| out[i] = hulls[hulls.len - n + i];
    for (out[0..n]) |hid| try rivals.takeMercCompanyHullForTest(gs, id, hid);
}

/// A fingerprint of every NPC outcome that holds no unit or force id: per
/// company in id order its id, cash, dissolution day, band and hulls (id
/// and chassis, in the order its draws see them); the faction rosters; the
/// market listings' ids and hulls; and the `[merc]` log lines.
fn npcTrajectoryForTest(gs: *const GameState) !u64 {
    const a = std.testing.allocator;
    var h = std.hash.Wyhash.init(0);
    var hulls = std.ArrayListUnmanaged(types.HullInstanceId).empty;
    defer hulls.deinit(a);
    for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, company| {
        h.update(std.mem.asBytes(&@intFromEnum(id)));
        const funds = try rivals.mercCompanyFunds(gs, id);
        h.update(std.mem.asBytes(&funds));
        h.update(std.mem.asBytes(&company.dissolved_day));
        h.update(company.band_key);
        hulls.clearRetainingCapacity();
        try trajectoryHullsForTest(gs, id, &hulls, a);
        h.update(std.mem.asBytes(&hulls.items.len));
        for (hulls.items) |hid| {
            h.update(std.mem.asBytes(&@intFromEnum(hid)));
            h.update(gs.hull_instances.get(hid).?.base_key);
        }
    }
    for (gs.faction_rosters.keys(), gs.faction_rosters.values()) |key, roster| {
        h.update(key);
        h.update(std.mem.sliceAsBytes(roster.items));
    }
    for (gs.market_listings.items) |listing| {
        h.update(std.mem.asBytes(&@intFromEnum(listing.id)));
        h.update(std.mem.asBytes(&@intFromEnum(listing.hull_instance_id)));
    }
    for (gs.event_log.items) |entry| if (std.mem.indexOf(u8, entry.text, "[merc]") != null) h.update(entry.text);
    return h.final();
}

/// NPC churn through paths that hold no unit or force id: a liquidation,
/// struck hulls, two overdrawn companies, faction lost-field wrecks, and
/// wrecks a merc company kept from a field it held: its last three units,
/// `.destroyed` in their lance seats.
fn churnNpcsForTest(gs: *GameState) !void {
    const a = gs.allocator();
    const day = gs.clock.day_index;
    try liquidateMercCompany(gs, a, @enumFromInt(1));
    var taken: [8]types.HullInstanceId = undefined;
    for ([_]u32{ 2, 3 }) |raw| {
        try takeHullsForTest(gs, @enumFromInt(raw), 6, &taken);
        for (taken[0..6]) |hid| gs.finalizeDestroyedWreck(hid, day);
    }
    (try rivals.mercCompanyBase(gs, @enumFromInt(3))).funds = -1;
    (try rivals.mercCompanyBase(gs, @enumFromInt(5))).funds = -1;
    var rng = gs.rng;
    const lc = gs.faction_rosters.getPtr("LC").?;
    @memcpy(&taken, lc.items[0..8]);
    for (0..8) |_| _ = lc.orderedRemove(0);
    try black_market.disperseEnemyWrecks(gs, a, &taken, "LC", day, "tharkad", &rng, .battle);
    gs.rng = rng;
    const kept = try rivals.mercCompanyHullsForTest(gs, std.testing.allocator, @enumFromInt(4));
    defer std.testing.allocator.free(kept);
    for (gs.units.values()) |*u| {
        if (std.mem.indexOfScalar(types.HullInstanceId, kept[kept.len - 3 ..], u.hull_instance_id) != null) u.markWreckedBy(.cored);
    }
}

test "a fixed-seed campaign's NPC trajectory over thirteen monthly passes is pinned" {
    // The pinned value is the projection after `churnNpcsForTest`, whose
    // cored wrecks stay units of their company until its weekly depot pass
    // rebuilds or writes them off (docs/p5d-conflict-world-design.md R8): a
    // kept wreck counts toward the owned line and a written-off one is
    // replaced by a lifecycle buy through the player's buy owner, whose
    // condition and fence rolls draw on `.rivals`, and every lifecycle buy,
    // liquidation and replacement draws in unit order. A fabrication job
    // covers its company's demand until its part lands
    // (`hq_ops.comingToHq`), so a pass never fabricates or pays twice. Each
    // weekly parts pass then buys its base's short spares and components off
    // its own board and orders the rest, its order rolls on `.rivals`
    // (R9b): the funds it spends and the board listings whose last unit it
    // takes are in the projection, and every later `.rivals` draw follows
    // its rolls. The churn's liquidation sells company 1's units into its
    // base through the player's sale owner and lists none of its hulls
    // (R10, R10-D1): its proceeds are in the projection, no later buy can
    // take a sold hull, and no listing id goes to one. Each month's new
    // offensive conflicts hire merc companies as contracts (R11b), each
    // defender side from discovery and each losing side by escalation on a
    // 1st (decisions H2, H3), every hire's terms and every escalation draw
    // on `.politics`: a hire's money and monthly pay are in their bases'
    // funds. The first hires are on day 31, the first month start
    // (conflicts 234 and 235 hire companies 7 and 11), and the run makes
    // eight: seven recruitments and one defence. Each hiring side draws its
    // NPC bid on `.politics` on its posting day, after the day's hires
    // (docs/p5d-conflict-world-design.md §G, decisions O1, O2). Each 1st's
    // intrigues draw on
    // `.politics` after its schemes and threats, before the day's hires
    // draw their terms. Each hire on station
    // fights its own engagements from its conflict's strike, every draw on
    // `.rivals` (ARCHITECTURE.md §7 "NPC engagements"; decision H1): its
    // units destroyed and struck off, the house
    // roster hulls it destroys and the wrecks a house that holds the field
    // disperses to the black market are in the projection. Each payday from
    // day 31 bills every undissolved company (R12-D1, R12-D2): the bills are in
    // the funds and leave less for every later buy. Every hull buy keeps its
    // company's reserve floor, fighters are earned by band at a full line,
    // a company below zero sells down its ladder after the fold, a whole one
    // at its line upgrades, bands change by the growth rule with their
    // `[merc]` lines, and each weekly parts pass buys armour (R13-D2 to
    // R13-D7): sales, buys and band keys are in the projection.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4242 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    _ = try commands.execute(&gs, .{ .advance_days = 10 });
    try churnNpcsForTest(&gs);
    _ = try commands.execute(&gs, .{ .advance_days = 410 });
    try std.testing.expectEqual(@as(u32, 420), gs.clock.day_index);
    try std.testing.expectEqual(@as(u64, 8276671637682557486), try npcTrajectoryForTest(&gs));
}

/// Every unit of merc company `id` in the line is seated by a fit crew
/// member of its own outfit in its crew role, every manning row of the
/// roles it hires is filled, it hires no other role to its manning table,
/// each of its people is on its company force's books or an admin posted to
/// its base HQ, and that HQ's every desk is filled, so its facilities run at
/// their built levels.
fn expectCrewedForTest(gs: *GameState, id: types.MercCompanyId) !void {
    const force_id = rivals.mercCompanyForce(gs, id).?;
    for (gs.units.values()) |*u| if (rivals.ownedByMercCompany(u.outfit, id) and u.standsInLine()) {
        const crew_member = gs.person(u.pilot) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(unit.crewRoleFor(u.kind), crew_member.role);
        try std.testing.expect(rivals.ownedByMercCompany(crew_member.outfit, id));
        try std.testing.expect(crew_member.isAvailable(gs.clock.day_index));
    };
    for (personnel.manningNeeds(gs, force_id)) |row| {
        const have = personnel.manningHave(gs, force_id, row.role);
        if (npcHiresRole(row.role)) try std.testing.expect(have >= row.need) else try std.testing.expectEqual(@as(u32, 0), have);
    }
    const base = try rivals.mercCompanyBase(gs, id);
    for (gs.people.values()) |p| if (rivals.ownedByMercCompany(p.outfit, id) and p.isOnBooks()) {
        if (p.posted_hq == .none) {
            try std.testing.expectEqual(force_id, gs.companyOf(p.assigned_force));
        } else {
            try std.testing.expectEqual(base.id, p.posted_hq);
            try std.testing.expectEqual(types.ForceId.none, p.assigned_force);
        }
    };
    for (base.staffRequired().hiringPlan()) |desk| try std.testing.expectEqual(desk.need, hq_ops.hqStaff(gs, base.id, desk.role).count);
    try std.testing.expectEqual(base.staffRequired().total(), base.staff_assigned);
    for (base.facilities.items) |f| try std.testing.expectEqual(f.level, base.effectiveFacilityLevel(f.kind));
}

test "every seeded merc company is crewed: each unit in its line by a fit crew of its role, its crew, tech, astech and medical rows filled, its techs at the full-team rate, and its base HQ's desks staffed by its own admins" {
    const commands = @import("commands.zig");
    const maintenance = @import("maintenance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5101 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    var at_line: usize = 0;
    var astechs: usize = 0;
    for (gs.merc_companies.keys()) |id| {
        try expectCrewedForTest(&gs, id);
        at_line += @intFromBool(!rivals.mercCompanyBelowLine(&gs, id));
        astechs += personnel.manningHave(&gs, rivals.mercCompanyForce(&gs, id).?, .astech);
    }
    try std.testing.expect(at_line > 0);
    try std.testing.expect(astechs > 0);
    // A full astech team gives every NPC tech their whole week.
    for (gs.people.values()) |*p| if (!p.ownedByPlayer() and p.role.isTech()) {
        try std.testing.expectEqual(@as(u32, p.weekly_hours), maintenance.techWeeklyHoursAvailable(&gs, p));
    };
    // Seeded crews are walk-ins on the seed day, with no signing bonus or
    // payroll: the outfit's treasury and ledger hold nothing of theirs.
    for (gs.people.values()) |p| if (!p.ownedByPlayer()) try std.testing.expectEqual(@as(u32, 0), p.recruited_day);
    for (gs.ledger.transactions.items) |txn| try std.testing.expect(!std.mem.eql(u8, txn.note, "signing bonuses"));
}

test "a dead NPC admin's desk stands empty until the next monthly pass hires a replacement posted there" {
    // docs/p5d-conflict-world-design.md R6b-D2: the crew pass hires each
    // active company's open desks after its crews, on .rivals.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5104 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.market_listings.clearRetainingCapacity();
    const id = gs.merc_companies.keys()[0];
    const base = rivals.mercCompanyBaseHq(&gs, id).?;
    const full = gs.hqs.getPtr(base).?.staffRequired().total();
    try std.testing.expectEqual(full, gs.hqs.getPtr(base).?.staff_assigned);
    const admin = for (gs.people.values()) |p| {
        if (p.posted_hq == base) break p;
    } else return error.TestUnexpectedResult;
    _ = try personnel.depart(&gs, admin.id, .kia, 0, "");
    try std.testing.expectEqual(full - 1, gs.hqs.getPtr(base).?.staff_assigned);
    const need = for (gs.hqs.getPtr(base).?.staffRequired().hiringPlan()) |desk| {
        if (desk.role == admin.role) break desk.need;
    } else unreachable;
    try std.testing.expectEqual(need - 1, hq_ops.hqStaff(&gs, base, admin.role).count);
    const next_person = gs.next_person_id;
    try runMercLifecycle(&gs);
    try std.testing.expectEqual(full, gs.hqs.getPtr(base).?.staff_assigned);
    const replacement = gs.people.get(@enumFromInt(next_person)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(admin.role, replacement.role);
    try std.testing.expectEqual(base, replacement.posted_hq);
    try std.testing.expectEqual(types.Outfit{ .merc_company = id }, replacement.outfit);
    try expectCrewedForTest(&gs, id);
}

test "a dead NPC astech is replaced by the next monthly pass, and the company's tech hours come back with them" {
    // docs/p5d-conflict-world-design.md R7: astechs are a manning role every
    // live crew pass hires.
    const commands = @import("commands.zig");
    const maintenance = @import("maintenance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5106 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.market_listings.clearRetainingCapacity();
    const id = gs.merc_companies.keys()[0];
    const company = rivals.mercCompanyForce(&gs, id).?;
    const need = personnel.manningHave(&gs, company, .astech);
    try std.testing.expect(need > 0);
    const tech = for (gs.people.values()) |*p| {
        if (rivals.ownedByMercCompany(p.outfit, id) and p.role.isTech()) break p.id;
    } else return error.TestUnexpectedResult;
    const full = maintenance.techWeeklyHoursAvailable(&gs, gs.person(tech).?);
    for (gs.people.values()) |p| if (rivals.ownedByMercCompany(p.outfit, id) and p.role == .astech) {
        _ = try personnel.depart(&gs, p.id, .kia, 0, "");
    };
    try std.testing.expectEqual(@as(u32, 0), personnel.manningHave(&gs, company, .astech));
    try std.testing.expect(maintenance.techWeeklyHoursAvailable(&gs, gs.person(tech).?) < full);
    try runMercLifecycle(&gs);
    try std.testing.expectEqual(need, personnel.manningHave(&gs, company, .astech));
    try std.testing.expectEqual(full, maintenance.techWeeklyHoursAvailable(&gs, gs.person(tech).?));
    try expectCrewedForTest(&gs, id);
}

test "NPC buys and black-market draws spend base HQ funds and write no ledger line" {
    // docs/p5d-conflict-world-design.md R6b-D4: the one ledger stays the
    // player's; NPC spend changes only its buyer's base HQ funds.
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5105 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    // One company short a mek, and a mek it can reach for 1 C-bill.
    const buyer = gs.merc_companies.keys()[0];
    const lost = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, buyer) and u.kind == .mek) break u.hull_instance_id;
    } else return error.TestUnexpectedResult;
    try rivals.takeMercCompanyHullForTest(&gs, buyer, lost);
    _ = try listDcSurplusMekForTest(&gs, 1);
    var ledger_before = std.hash.Wyhash.init(0);
    digest.update(&ledger_before, gs.ledger);
    const funds_before = gs.funds;
    var bases_before: std.ArrayListUnmanaged(types.CBills) = .empty;
    defer bases_before.deinit(std.testing.allocator);
    for (gs.merc_companies.keys()) |id| try bases_before.append(std.testing.allocator, try rivals.mercCompanyFunds(&gs, id));
    try black_market.runNpcBlackMarketDraw(&gs);
    try runMercLifecycle(&gs);
    var ledger_after = std.hash.Wyhash.init(0);
    digest.update(&ledger_after, gs.ledger);
    try std.testing.expectEqual(ledger_before.final(), ledger_after.final());
    try std.testing.expectEqual(funds_before, gs.funds);
    for (gs.merc_companies.keys(), bases_before.items) |id, before| {
        const after = try rivals.mercCompanyFunds(&gs, id);
        try std.testing.expect(after <= before);
        if (id == buyer) try std.testing.expect(after < before);
    }
}

test "the monthly crew pass replaces the dead and crews a newly bought hull, never replaces the wounded, and draws only .rivals and .market" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5102 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const id = gs.merc_companies.keys()[0];
    const force_id = rivals.mercCompanyForce(&gs, id).?;
    var line: [2]types.UnitId = undefined;
    var n: usize = 0;
    for (gs.units.values()) |u| if (rivals.ownedByMercCompany(u.outfit, id) and u.kind == .mek and n < 2) {
        line[n] = u.id;
        n += 1;
    };
    const dead = gs.unit(line[0]).?.pilot;
    _ = try personnel.depart(&gs, dead, .kia, 0, "");
    // A hull that joins with no crew: its seat is empty.
    const hull: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hull, .{ .id = hull, .base_key = "LCT-1V", .owner = .{ .merc_company = id } });
    try gs.hull_ownership_history.append(gs.allocator(), .{ .hull_instance_id = hull, .from_day = gs.clock.day_index, .acquisition_type = .purchase, .prior_owner_key = "market" });
    try rivals.giveMercCompanyHullsForTest(&gs, id, &.{hull});
    const bought = for (gs.units.values()) |u| {
        if (u.hull_instance_id == hull) break u.id;
    } else unreachable;
    personnel.commitDeparture(&gs, gs.unit(bought).?.pilot, .released);
    try std.testing.expectEqual(types.PersonId.none, gs.unit(bought).?.pilot);
    const mekwarriors_before = personnel.manningHave(&gs, force_id, .mekwarrior);
    const before = gs.rng;
    const next_person = gs.next_person_id;

    try runMercLifecycle(&gs);

    // The dead pilot's seat and the new hull's are filled by new hires.
    for ([_]types.UnitId{ line[0], bought }) |uid| {
        const seated = gs.person(gs.unit(uid).?.pilot).?;
        try std.testing.expect(@intFromEnum(seated.id) >= next_person);
        try std.testing.expect(rivals.ownedByMercCompany(seated.outfit, id));
        try std.testing.expect(seated.isAvailable(gs.clock.day_index));
    }
    try std.testing.expectEqual(mekwarriors_before + 2, personnel.manningHave(&gs, force_id, .mekwarrior));
    try std.testing.expectEqual(personnel.manningNeeds(&gs, force_id)[0].need, personnel.manningHave(&gs, force_id, .mekwarrior));
    // The hires drew `.rivals`; no stream but `.rivals` and the buys'
    // `.market` moved.
    try std.testing.expect(!std.mem.eql(u8, &before.encode(.rivals), &gs.rng.encode(.rivals)));
    for (std.enums.values(rng_mod.Stream)) |stream| {
        if (stream == .rivals or stream == .market) continue;
        try std.testing.expectEqualSlices(u8, &before.encode(stream), &gs.rng.encode(stream));
    }

    // A wounded pilot holds the row: the next pass hires no mekwarrior, and
    // with no free pilot the wounded one keeps the seat.
    const wounded = gs.unit(line[1]).?.pilot;
    gs.person(wounded).?.status = .wounded;
    const mekwarriors = personnel.manningHave(&gs, force_id, .mekwarrior);
    try runMercLifecycle(&gs);
    try std.testing.expectEqual(mekwarriors, personnel.manningHave(&gs, force_id, .mekwarrior));
    try std.testing.expectEqual(wounded, gs.unit(line[1]).?.pilot);
    for (gs.people.values()) |p| if (@intFromEnum(p.id) >= next_person + 2 and rivals.ownedByMercCompany(p.outfit, id)) {
        try std.testing.expect(p.role != .mekwarrior);
    };
}

test "a liquidated company's people are all released with no seat and no treasury posting" {
    const commands = @import("commands.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 5103 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    const id = gs.merc_companies.keys()[0];
    var people: usize = 0;
    for (gs.people.values()) |p| people += @intFromBool(rivals.ownedByMercCompany(p.outfit, id));
    try std.testing.expect(people > 0);
    const funds = gs.funds;
    const ledger = gs.ledger.transactions.items.len;
    try liquidateMercCompany(&gs, gs.allocator(), id);
    for (gs.people.values()) |p| if (rivals.ownedByMercCompany(p.outfit, id)) {
        try std.testing.expectEqual(person_mod.Status.released, p.status);
        try std.testing.expectEqual(@as(?u32, gs.clock.day_index), p.departed_day);
        try std.testing.expect(gs.pilotSeat(p.id) == .none);
    };
    for (gs.units.values()) |u| try std.testing.expect(!rivals.ownedByMercCompany(u.outfit, id));
    try std.testing.expectEqual(funds, gs.funds);
    try std.testing.expectEqual(ledger, gs.ledger.transactions.items.len);
}

/// A damaged LCT-1V listing's condition: some armour gone, weapons damaged
/// and destroyed, so a roll places each hit.
const worn_condition: market.HullCondition = .{ .armor_pct = 60, .quality = .c, .damaged_slots = 2, .destroyed_slots = 1, .missing_components = 0 };

test "a merc company buys a mek off its own lot at the listing price, in the condition the player's buy of the same listing under the same roll gets, while the player pays the difficulty's price" {
    // docs/p5d-conflict-world-design.md R9-D1, R9-D2; rule 26. The player's
    // roll draws on `.market`, the company's on `.rivals`, so the player's
    // stream is set to the company's state to roll the same hull.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2041 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.difficulty = .veteran;
    gs.market_listings.clearRetainingCapacity();
    const price: types.CBills = 1_000_000;
    const funds: types.CBills = 10_000_000;
    const company_id: types.MercCompanyId = @enumFromInt(1);
    try gs.merc_companies.put(gs.allocator(), company_id, .{ .id = company_id, .archetype_key = "enemy_raiders", .unit_name = "Lot Co", .faction_key = "DC", .band_key = test_band });
    const base = try rivals.giveMercCompanyBaseForTest(&gs, company_id, test_base, funds);
    try rivals.giveMercCompanyHullsForTest(&gs, company_id, &.{});
    gs.next_merc_company_id = 2;
    const lot = market.Listing{ .id = @enumFromInt(gs.next_listing_id), .kind = .unit, .item_key = "LCT-1V", .rarity = .common, .price = price, .hq = base, .condition = worn_condition };
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), lot);
    try std.testing.expectEqual(@as(usize, 1), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, company_id, gs.clock.day_index)).len);
    const roll_state = gs.rng.prngs[@intFromEnum(rng_mod.Stream.rivals)];
    const ledger_before = gs.ledger.transactions.items.len;

    try buyHullsForCompany(&gs, company_id);

    const npc = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, company_id)) break u;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(funds - price, try rivals.mercCompanyFunds(&gs, company_id));
    try std.testing.expectEqual(ledger_before, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = company_id }, gs.hull_instances.get(npc.hull_instance_id).?.owner);
    try std.testing.expect(npc.armor_pct < 100);

    // The player's buy of the same listing on its seat's board, its stream
    // where the company's stood.
    const seat = gs.seat();
    var player_lot = lot;
    player_lot.id = @enumFromInt(gs.next_listing_id);
    player_lot.hq = seat;
    gs.next_listing_id += 1;
    try gs.market_listings.append(gs.allocator(), player_lot);
    gs.hqs.getPtr(seat).?.funds = funds;
    gs.rng.prngs[@intFromEnum(rng_mod.Stream.market)] = roll_state;
    const bought = try contract_market.buyListing(&gs, gs.market_listings.items.len - 1, .{ .hq = seat });
    const player = gs.unit(bought.unit).?;
    try std.testing.expectEqual(funds - types.applyBp(price, gs.diff().purchase_bp), gs.hqs.getPtr(seat).?.funds);
    try std.testing.expect(gs.diff().purchase_bp != 10_000);
    try std.testing.expectEqual(contract_market.listingPrice(&gs, lot, .player), types.applyBp(price, gs.diff().purchase_bp));
    try std.testing.expectEqual(contract_market.listingPrice(&gs, lot, .{ .merc_company = company_id }), price);
    try std.testing.expectEqual(player.armor_pct, npc.armor_pct);
    try std.testing.expectEqual(player.quality, npc.quality);
    try std.testing.expectEqual(player.slots.items.len, npc.slots.items.len);
    for (player.slots.items, npc.slots.items) |p, n| try std.testing.expectEqual(p.condition, n.condition);
}

test "a company one C-bill short of its only candidate after its bill buys nothing and draws nothing" {
    // Rule 13 and docs/p5d-conflict-world-design.md R9 ("refusal consumes
    // nothing"), R12-D2, R13-D2: the month's buys spend only what the bill
    // left above the reserve floor.
    const a = std.testing.allocator;
    var gs = GameState.init(a, .{ .seed = 2042 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
    gs.market_listings.clearRetainingCapacity();
    advancePaydays(&gs, 1);
    const price: types.CBills = 1_000_000;
    const id = try putLifecycleCompany(&gs, 1, "Short Co", 3, 0);
    const floor = try rivals.mercCompanyReserveFloor(&gs, id);
    try fundAboveFloorForTest(&gs, id, price - 1);
    _ = try listDcSurplusMekForTest(&gs, price);
    try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, id, gs.clock.day_index)).len);
    const before = digest.stateHash(&gs);
    try buyHullsForCompany(&gs, id);
    try std.testing.expectEqual(before, digest.stateHash(&gs));

    // Before its bill it could pay; after it, it is a C-bill short.
    const bill = try rivals.mercCompanyMonthlyBill(&gs, id);
    (try rivals.mercCompanyBase(&gs, id)).funds = floor + price - 1 + bill;
    try std.testing.expectEqual(@as(usize, 1), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, id, gs.clock.day_index)).len);
    const market_before = gs.rng.encode(.market);
    try runMercLifecycle(&gs);
    try std.testing.expectEqual(market_before, gs.rng.encode(.market));
    try std.testing.expectEqual(@as(usize, 1), gs.market_listings.items.len);
    try std.testing.expectEqual(floor + price - 1, try rivals.mercCompanyFunds(&gs, id));
}

test "the world-less surplus is one market: a listing a merc company buys is gone for the player, and one the player buys is gone for the company" {
    // docs/p5d-conflict-world-design.md R9 ("shared market").
    const commands = @import("commands.zig");
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |company_first| {
        var gs = GameState.init(a, .{ .seed = 2043 });
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .line_officer);
        gs.market_listings.clearRetainingCapacity();
        const id = try putLifecycleCompany(&gs, 1, "Surplus Co", 0, 10_000_000);
        const hull = try listDcSurplusMekForTest(&gs, 1);
        const listing_id = gs.market_listings.items[0].id;
        // On both the player's seat board and the company's.
        try std.testing.expect(contract_market.listingOnBoard(&gs, gs.market_listings.items[0], .{ .hq = gs.seat() }));
        try std.testing.expectEqual(@as(usize, 1), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, id, gs.clock.day_index)).len);
        gs.hqs.getPtr(gs.seat()).?.funds = 10_000_000;
        if (company_first) {
            try buyHullsForCompany(&gs, id);
            try std.testing.expectEqual(hull_instance_mod.HullOwner{ .merc_company = id }, gs.hull_instances.get(hull).?.owner);
            const before = digest.stateHash(&gs);
            try std.testing.expectError(error.NoSuchListing, commands.execute(&gs, .{ .buy_listing = .{ .listing = listing_id, .buyer = .{ .hq = gs.seat() } } }));
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        } else {
            _ = try commands.execute(&gs, .{ .buy_listing = .{ .listing = listing_id, .buyer = .{ .hq = gs.seat() } } });
            try std.testing.expectEqual(hull_instance_mod.HullOwner.player, gs.hull_instances.get(hull).?.owner);
            try std.testing.expectEqual(@as(usize, 0), (try rivals.mercCompanyHullPick(gs.allocator(), &gs, id, gs.clock.day_index)).len);
            const before = digest.stateHash(&gs);
            try buyHullsForCompany(&gs, id);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
}
